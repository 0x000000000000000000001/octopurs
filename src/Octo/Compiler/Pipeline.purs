-- | End-to-end compilation, container deployment codegen, and PID 1 supervision pipeline for octopurs.
-- |
-- | 1. Runs embedded `mu` ONCE in memory on the unified PureScript codebase (with Spago discovery).
-- | 2. Runs `Octo.Split` + `Octo.CodecGen` on the typed `Mu.CoreFn.Module` IR.
-- | 3. Emits diff-aware TAST `corefn.json` per active runtime target.
-- | 4. Compiles Go (`gopurs`), JS (`purjs`), Rust (`purust`), and PHP (`phpurs`) in parallel.
-- | 5. Writes `.octopurs/build-manifest.json` and supervises runtimes (UDS / TCP / PHP pool / /healthz).
module Octo.Compiler.Pipeline
  ( ProjectConfig
  , BuildOptions
  , loadConfig
  , runInspect
  , runBuild
  , runApp
  , runDev
  , runServe
  , runTest
  , runHealthcheck
  , runDoctor
  , runInit
  , runEmitDocker
  , runEmitK8s
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String (Pattern(..))
import Data.String as String
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Mu.Api as MuApi
import Mu.CoreFn.Types (Module, ModuleName)
import Mu.Diagnostic (formatDiagnosticText)
import Mu.FFI.Host as MuHost
import Mu.Host.Default as MuDefault
import Mu.Host.Default.ToJson as FastToJson
import Octo.Compiler.Host as Host
import Octo.Compiler.Split (SplitResult, TargetSlice, formatInspectReport, splitModulesFull)
import Octo.Compiler.Target (Target(..), canServePublicGateway, parseTarget, publicGatewayWhitelistLabel, targetEnvSuffix, targetName)

type WgslKernelSpec =
  { mod :: String
  , fn :: String
  }

type ProjectConfig =
  { entryModule :: ModuleName
  , entryTarget :: Target
  , entryIsServer :: Boolean
  , serverTarget :: Target
  , serverTargetRaw :: String
  , trace :: Boolean
  , phpPoolSize :: Int
  , phpMaxRequests :: Int
  , healthzAddr :: String
  , httpAddr :: String
  , cliDaemonTtl :: String
  , startup :: String
  , pushBroker :: String
  , wgslKernels :: Array WgslKernelSpec
  , extraSources :: Array String
  , jsMode :: String
  }

type BuildOptions =
  { projectDir :: String
  , devMode :: Boolean
  , distMode :: Boolean
  , cliMode :: Boolean
  , startupOverride :: String
  , outPath :: String
  , passArgs :: Array String
  , mainOverride :: String
  , targetOverride :: String
  , serverOverride :: String
  , extraSourcesOverride :: Array String
  , traceOverride :: Maybe Boolean
  , healthzOverride :: String
  , quiet :: Boolean
  }

defaultConfig :: ProjectConfig
defaultConfig =
  { entryModule: [ "Main" ]
  , entryTarget: TargetGo
  , entryIsServer: false
  , serverTarget: TargetGo
  , serverTargetRaw: ""
  , trace: true
  , phpPoolSize: 1
  , phpMaxRequests: 500
  , healthzAddr: ""
  , httpAddr: "127.0.0.1:8080"
  , cliDaemonTtl: ""
  , startup: ""
  , pushBroker: ""
  , wgslKernels: []
  , extraSources: []
  , jsMode: "bundle"
  }

loadConfig :: String -> Effect ProjectConfig
loadConfig projectDir = do
  let cfgPath = projectDir <> "/octopurs.toml"
  exists <- Host.fileExists cfgPath
  if not exists then pure defaultConfig
  else do
    raw <- Host.readFileUtf8 cfgPath
    pure (parseSimpleToml raw defaultConfig)

loadEffectiveConfig :: BuildOptions -> String -> Effect ProjectConfig
loadEffectiveConfig opts projectDir = do
  cfg0 <- loadConfig projectDir
  let
    cfg1 =
      if opts.mainOverride /= "" then
        let segs = Array.filter (_ /= "") (String.split (Pattern ".") opts.mainOverride)
        in if Array.null segs then cfg0 else cfg0 { entryModule = segs }
      else cfg0
    cfg2 =
      if opts.serverOverride /= "" then
        case parseTarget opts.serverOverride of
          Just t -> cfg1 { serverTarget = t, serverTargetRaw = opts.serverOverride }
          Nothing -> cfg1 { serverTargetRaw = opts.serverOverride }
      else cfg1
    cfg3 =
      if opts.targetOverride /= "" then
        let lower = String.toLower (String.trim opts.targetOverride)
        in if lower == "server" then cfg2 { entryIsServer = true, entryTarget = cfg2.serverTarget }
        else case parseTarget lower of
          Just t -> cfg2 { entryIsServer = false, entryTarget = t }
          Nothing -> cfg2
      else if cfg2.entryIsServer then
        cfg2 { entryTarget = cfg2.serverTarget }
      else cfg2
    cfg4 =
      if Array.null opts.extraSourcesOverride then cfg3
      else cfg3 { extraSources = cfg3.extraSources <> opts.extraSourcesOverride }
  pure cfg4

parseSimpleToml :: String -> ProjectConfig -> ProjectConfig
parseSimpleToml content cfg0 =
  foldl applyLine cfg0 (String.split (Pattern "\n") content)
  where
  applyLine cfg rawLine =
    let
      noComment = case String.split (Pattern "#") rawLine of
        parts -> case Array.index parts 0 of
          Just s -> String.trim s
          Nothing -> ""
    in case String.split (Pattern "=") noComment of
      [ kRaw, vRaw ] ->
        let
          k = String.trim kRaw
          v = stripQuotes (String.trim vRaw)
        in case k of
          "entry" ->
            let segs = Array.filter (_ /= "") (String.split (Pattern ".") v)
            in if Array.null segs then cfg else cfg { entryModule = segs }
          "target" ->
            let lower = String.toLower v
            in if lower == "server" then cfg { entryIsServer = true, entryTarget = cfg.serverTarget }
            else case parseTarget lower of
              Just t -> cfg { entryIsServer = false, entryTarget = t }
              Nothing -> cfg
          "server" ->
            case parseTarget v of
              Just t -> cfg { serverTarget = t, serverTargetRaw = v, entryTarget = if cfg.entryIsServer then t else cfg.entryTarget }
              Nothing -> cfg { serverTargetRaw = v }
          "trace" -> cfg { trace = v == "true" || v == "1" }
          "php_pool_size" -> case parseSimpleInt v of
            Just n | n >= 1 -> cfg { phpPoolSize = n }
            _ -> cfg
          "php_max_requests" -> case parseSimpleInt v of
            Just n -> cfg { phpMaxRequests = n }
            Nothing -> cfg
          "healthz_addr" -> cfg { healthzAddr = v }
          "http_addr" -> cfg { httpAddr = v }
          "cli_daemon_ttl" -> cfg { cliDaemonTtl = v }
          "startup" ->
            let s = String.toLower v
            in if s == "eager" || s == "lazy" then cfg { startup = s } else cfg
          "push_broker" -> cfg { pushBroker = v }
          "wgsl_kernels" -> cfg { wgslKernels = parseWgslKernels v }
          "extra_sources" ->
            let xs = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v))
            in cfg { extraSources = cfg.extraSources <> xs }
          "js_mode" -> cfg { jsMode = if v == "modular" then "modular" else "bundle" }
          _ -> cfg
      _ -> cfg

parseWgslKernels :: String -> Array WgslKernelSpec
parseWgslKernels raw =
  Array.mapMaybe parseOne (String.split (Pattern ",") raw)
  where
  parseOne item =
    case String.split (Pattern ":") (String.trim item) of
      [ m, f ] ->
        let mt = String.trim m
            ft = String.trim f
        in if mt /= "" && ft /= "" then Just { mod: mt, fn: ft } else Nothing
      _ -> Nothing

stripQuotes :: String -> String
stripQuotes s =
  let
    s1 = case String.stripPrefix (Pattern "\"") s of
      Just r -> r
      Nothing -> s
    s2 = case String.stripSuffix (Pattern "\"") s1 of
      Just r -> r
      Nothing -> s1
  in s2

parseSimpleInt :: String -> Maybe Int
parseSimpleInt s = go 0 0 (String.length s)
  where
  go i acc len
    | len == 0 = Nothing
    | i >= len = Just acc
    | otherwise = case String.take 1 (String.drop i s) of
        "0" -> go (i + 1) (acc * 10 + 0) len
        "1" -> go (i + 1) (acc * 10 + 1) len
        "2" -> go (i + 1) (acc * 10 + 2) len
        "3" -> go (i + 1) (acc * 10 + 3) len
        "4" -> go (i + 1) (acc * 10 + 4) len
        "5" -> go (i + 1) (acc * 10 + 5) len
        "6" -> go (i + 1) (acc * 10 + 6) len
        "7" -> go (i + 1) (acc * 10 + 7) len
        "8" -> go (i + 1) (acc * 10 + 8) len
        "9" -> go (i + 1) (acc * 10 + 9) len
        _ -> Nothing

type ToolPaths =
  { octoHome :: String
  , htdocs :: String
  , isStandalone :: Boolean
  , spagoCache :: String
  , goStdlibPrefix :: String
  , rustStdlibPrefix :: String
  , phpStdlibPrefix :: String
  , wgslLibDir :: String
  , stdlibCacheDir :: String
  , gopursBin :: String
  , purjsBin :: String
  , purustBin :: String
  , phpursBin :: String
  , purwgslBin :: String
  }

resolveBackendBin :: String -> String -> String -> String -> Effect String
resolveBackendBin binDirOverride selfDir name fallbackPath = do
  let
    tryCandidate p = do
      if p == "" then pure ""
      else do
        ok <- Host.fileExists p
        pure (if ok then p else "")
  c1 <- tryCandidate (if binDirOverride /= "" then binDirOverride <> "/" <> name else "")
  if c1 /= "" then pure c1
  else do
    c2 <- tryCandidate (if selfDir /= "" then selfDir <> "/" <> name else "")
    if c2 /= "" then pure c2
    else do
      c3 <- tryCandidate fallbackPath
      if c3 /= "" then pure c3
      else do
        found <- Host.lookPath name
        if found /= "" then pure found
        else pure fallbackPath

parentDirPath :: String -> String
parentDirPath p = case String.lastIndexOf (Pattern "/") p of
  Just idx | idx > 0 -> String.take idx p
  _ -> p

resolveOctoHome :: String -> String -> Effect String
resolveOctoHome octoEnv sDir =
  if octoEnv /= "" then pure octoEnv
  else do
    let parent = parentDirPath sDir
    hasParentLib <- if parent /= "" && parent /= sDir then Host.fileExists (parent <> "/lib/src/Octo.purs") else pure false
    if hasParentLib then pure parent
    else do
      hasSelfLib <- if sDir /= "" then Host.fileExists (sDir <> "/lib/src/Octo.purs") else pure false
      if hasSelfLib then pure sDir
      else pure "/Users/0x1/Documents/htdocs/octopurs"

resolveToolPaths :: Effect ToolPaths
resolveToolPaths = do
  sDir <- Host.selfDir
  octoEnv <- Host.getEnv "OCTOPURS_HOME"
  octoHome <- resolveOctoHome octoEnv sDir
  htdocsEnv <- Host.getEnv "OCTOPURS_HTDOCS"
  let htdocs = if htdocsEnv /= "" then htdocsEnv else "/Users/0x1/Documents/htdocs"
  binDirEnv <- Host.getEnv "OCTOPURS_BIN_DIR"
  cacheEnv <- Host.getEnv "OCTOPURS_CACHE_DIR"
  homeEnv <- Host.getEnv "HOME"
  let
    stdlibCacheDir =
      if cacheEnv /= "" then cacheEnv
      else if homeEnv /= "" then homeEnv <> "/.cache/octopurs"
      else "/tmp/octopurs-cache"
  hasBundledStdlib <- Host.fileExists (octoHome <> "/share/stdlib/spago/maybe-6.0.0/src/Data/Maybe.purs")
  let
    spagoCache =
      if hasBundledStdlib then octoHome <> "/share/stdlib/spago"
      else htdocs <> "/gopurs/gopurs/.spago/p"
    goStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/gopurs/gopurs-"
      else htdocs <> "/gopurs/gopurs-"
    rustStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/purust/purust-"
      else htdocs <> "/purust/purust-"
    phpStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/phpurs/phpurs-"
      else htdocs <> "/phpurs/phpurs-"
    wgslLibDir =
      if hasBundledStdlib then octoHome <> "/share/stdlib/purwgsl/lib/src"
      else htdocs <> "/purwgsl/lib/src"
  gopursBin <- resolveBackendBin binDirEnv sDir "gopurs" (htdocs <> "/gopurs/gopurs/bin/gopurs")
  purjsBin <- resolveBackendBin binDirEnv sDir "purjs" (htdocs <> "/purjs/bin/purjs")
  purustBin <- resolveBackendBin binDirEnv sDir "purust" (htdocs <> "/purust/purust/bin/purust")
  phpursBin <- resolveBackendBin binDirEnv sDir "phpurs" (htdocs <> "/phpurs/phpurs/bin/phpurs")
  purwgslBin <- resolveBackendBin binDirEnv sDir "purwgsl" (htdocs <> "/purwgsl/bin/purwgsl")
  pure
    { octoHome
    , htdocs
    , isStandalone: hasBundledStdlib
    , spagoCache
    , goStdlibPrefix
    , rustStdlibPrefix
    , phpStdlibPrefix
    , wgslLibDir
    , stdlibCacheDir
    , gopursBin
    , purjsBin
    , purustBin
    , phpursBin
    , purwgslBin
    }

resolveRunDir :: Effect String
resolveRunDir = do
  envDir <- Host.getEnv "OCTO_RUN_DIR"
  if envDir /= "" then pure envDir
  else pure "/tmp/octopurs"

pureStdlibPkgs :: Array String
pureStdlibPkgs =
  [ "arraybuffer-types-3.0.2"
  , "bifunctors-6.1.0"
  , "const-6.0.0"
  , "contravariant-6.0.0"
  , "control-6.0.0"
  , "distributive-6.0.0"
  , "either-6.1.0"
  , "exists-6.0.0"
  , "functors-5.0.0"
  , "gen-4.0.0"
  , "identity-6.0.0"
  , "invariant-6.0.0"
  , "lists-7.0.0"
  , "maybe-6.0.0"
  , "newtype-5.0.0"
  , "nonempty-7.0.0"
  , "orders-6.0.0"
  , "profunctor-6.0.1"
  , "safe-coerce-2.0.0"
  , "tailrec-6.1.0"
  , "tuples-7.0.0"
  , "type-equality-4.0.1"
  , "typelevel-prelude-7.0.0"
  ]

ffiStdlibPkgs :: Array String
ffiStdlibPkgs =
  [ "arrays"
  , "console"
  , "effect"
  , "enums"
  , "exceptions"
  , "foldable-traversable"
  , "functions"
  , "integers"
  , "lazy"
  , "numbers"
  , "partial"
  , "prelude"
  , "refs"
  , "st"
  , "strings"
  , "unfoldable"
  , "unsafe-coerce"
  , "record"
  , "ordered-collections"
  , "datetime"
  , "foreign-object"
  , "variant"
  , "uuid"
  , "js-bigints"
  ]

startsWithDigit :: String -> Boolean
startsWithDigit s = case String.take 1 s of
  "0" -> true
  "1" -> true
  "2" -> true
  "3" -> true
  "4" -> true
  "5" -> true
  "6" -> true
  "7" -> true
  "8" -> true
  "9" -> true
  _ -> false

globMatchesPkg :: String -> String -> Boolean
globMatchesPkg pkg g =
  if String.contains (Pattern ("/" <> pkg <> "/src/")) g then true
  else
    let pat = "/" <> pkg <> "-"
    in case String.indexOf (Pattern pat) g of
      Nothing -> false
      Just idx ->
        let rest = String.drop (idx + String.length pat) g
        in startsWithDigit rest

stripPkgVersion :: String -> String
stripPkgVersion s = case String.lastIndexOf (Pattern "-") s of
  Just idx -> String.take idx s
  Nothing -> s

collectSourceGlobs :: ToolPaths -> ProjectConfig -> String -> Effect (Array String)
collectSourceGlobs tools cfg projectDir = do
  spagoGlobs <- Host.discoverSpagoGlobs projectDir
  usesAff <- Host.projectUsesAff projectDir
  let
    spagoHasPkg pkg = Array.any (globMatchesPkg pkg) spagoGlobs
    useBundledAff = usesAff && (cfg.entryTarget == TargetGo || not (spagoHasPkg "aff"))
    coveredFfiPkgs =
      ffiStdlibPkgs
        <> (if useBundledAff then [ "aff" ] else [])
    -- Keep project's .spago/p packages EXCEPT those covered by bundled target-FFI packages
    filteredSpagoGlobs =
      Array.filter (\g -> not (Array.any (\pkg -> globMatchesPkg pkg g) coveredFfiPkgs)) spagoGlobs
    -- Only pull bundled pure stdlib packages not already present in the project's .spago/p
    missingPurePkgs =
      Array.filter (\p -> not (spagoHasPkg (stripPkgVersion p))) pureStdlibPkgs
    affExtraPure =
      if usesAff then
        Array.filter (\p -> not (spagoHasPkg (stripPkgVersion p))) [ "transformers-6.1.0", "parallel-7.0.0" ]
      else []
    affGlobs =
      if usesAff then
        [ tools.octoHome <> "/lib/aff/src/**/*.purs" ]
          <> (if useBundledAff then
                [ tools.goStdlibPrefix <> "aff/src/**/*.purs" ]
              else [])
          <> map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") affExtraPure
      else []
    resolvedExtraSources =
      map (\g -> if String.take 1 g == "/" then g else projectDir <> "/" <> g) cfg.extraSources
  pure
    ( [ projectDir <> "/src/**/*.purs"
      , tools.octoHome <> "/lib/src/**/*.purs"
      ]
        <> resolvedExtraSources
        <> affGlobs
        <> filteredSpagoGlobs
        <> map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") missingPurePkgs
        <> map (\p -> tools.goStdlibPrefix <> p <> "/src/**/*.purs") ffiStdlibPkgs
    )

type CompileSplitOut =
  { split :: SplitResult
  , compiled :: Array Module
  }

buildReachablePruneFilter :: ProjectConfig -> MuApi.PruneFilter
buildReachablePruneFilter cfg =
  let
    entryName = intercalate "." cfg.entryModule
    wgslNames = map _.mod cfg.wgslKernels
    extraRoots =
      [ entryName
      , "Octo"
      , "Octo.Runtime"
      , "Octo.Wire"
      , "Octo.Shm"
      , "Octo.Aff"
      , "Octo.Resource"
      ] <> wgslNames
    scopeKey = "octo:" <> entryName <> ":" <> intercalate "," wgslNames
  in
    { scopeKey
    , select: \items -> do
        depsPairs <- traverseEffectMap
          (\it -> do
            let pursDeps = Array.filter (_ /= "") (String.split (Pattern ",") it.depsCsv)
            ffiDeps <- Host.scanFfiModuleDeps it.path
            pure { name: it.name, deps: pursDeps <> ffiDeps }
          )
          items
        let
          depsMap = foldl (\acc p -> Map.insert p.name p.deps acc) Map.empty depsPairs
          allNames = Set.fromFoldable (map _.name items)
          bfs visited queue = case Array.uncons queue of
            Nothing -> visited
            Just { head, tail } ->
              if Set.member head visited then bfs visited tail
              else
                let
                  visited' = Set.insert head visited
                  nextDeps = case Map.lookup head depsMap of
                    Just ds -> Array.filter (\d -> not (Set.member d visited')) ds
                    Nothing -> []
                in bfs visited' (tail <> nextDeps)
        if not (Map.member entryName depsMap) then pure allNames
        else pure (bfs Set.empty (Array.filter (\r -> Map.member r depsMap) extraRoots))
    }

traverseEffectMap :: forall a b. (a -> Effect b) -> Array a -> Effect (Array b)
traverseEffectMap f xs = go 0 []
  where
  n = Array.length xs
  go i acc
    | i >= n = pure acc
    | otherwise = case Array.index xs i of
        Nothing -> pure acc
        Just x -> do
          y <- f x
          go (i + 1) (Array.snoc acc y)

buildJsFfiDepsMap :: Array Module -> Effect (Map.Map ModuleName (Array ModuleName))
buildJsFfiDepsMap mods = do
  pairs <- traverseEffectMap
    (\m -> do
      deps <- Host.scanFfiModuleDeps m.modulePath
      let depNames = map (\d -> Array.filter (_ /= "") (String.split (Pattern ".") d)) deps
      pure (Tuple m.moduleName depNames)
    )
    mods
  pure (foldl (\acc (Tuple mn ds) -> if Array.null ds then acc else Map.insert mn ds acc) Map.empty pairs)

compileAndSplit :: ToolPaths -> ProjectConfig -> String -> Effect (Either String CompileSplitOut)
compileAndSplit tools cfg projectDir = do
  if cfg.serverTargetRaw /= "" && (parseTarget cfg.serverTargetRaw == Nothing || not (canServePublicGateway cfg.serverTarget)) then
    pure (Left ("octopurs.toml: error [OctoPlacementError]: server target '" <> cfg.serverTargetRaw <> "' is not allowed; @Server must resolve to a public gateway target (" <> publicGatewayWhitelistLabel <> ")"))
  else if not (canServePublicGateway cfg.serverTarget) then
    pure (Left ("octopurs.toml: error [OctoPlacementError]: @Server must resolve to a public gateway target (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName cfg.serverTarget))
  else do
    let outDir = projectDir <> "/.octopurs/mu-out"
    let
      muOpts =
        (MuApi.defaultCompileOptions outDir)
          { emitCoreFnJson = false
          , skipSourceUsage = true
          , expandGlobs = true
          , forceAll = true
          , quiet = true
          , pruneFilter = Just (buildReachablePruneFilter cfg)
          }
    globs <- collectSourceGlobs tools cfg projectDir
    res <- MuDefault.compileFiles muOpts globs
    case res of
      Left diags ->
        pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
      Right cr -> do
        let coreMods = map _.coreModule cr.compiled
        jsFfiDeps <- buildJsFfiDepsMap coreMods
        case splitModulesFull jsFfiDeps cfg.serverTarget cfg.entryTarget cfg.entryModule coreMods of
          Left err -> pure (Left err)
          Right sr -> pure (Right { split: sr, compiled: coreMods })

isStdlibMod :: ModuleName -> Boolean
isStdlibMod mn = case Array.index mn 0 of
  Just "Data" -> true
  Just "Control" -> true
  Just "Effect" -> true
  Just "Prelude" -> true
  Just "Record" -> true
  Just "Partial" -> true
  Just "Unsafe" -> true
  Just "Safe" -> true
  Just "Type" -> true
  Just "Prim" -> true
  Just "Foreign" -> true
  Just "JS" -> true
  _ -> false

targetStdlibGlobs :: ToolPaths -> Target -> Array String
targetStdlibGlobs tools target =
  let
    ffiDirPrefix = case target of
      TargetGo -> tools.goStdlibPrefix
      TargetJS -> tools.goStdlibPrefix
      TargetBrowser -> tools.goStdlibPrefix
      TargetWGSL -> tools.goStdlibPrefix
      TargetRust -> tools.rustStdlibPrefix
      TargetPHP -> tools.phpStdlibPrefix
    targetFfiPkgs = case target of
      TargetJS -> Array.filter (_ /= "ordered-collections") ffiStdlibPkgs
      TargetBrowser -> Array.filter (_ /= "ordered-collections") ffiStdlibPkgs
      _ -> ffiStdlibPkgs
    extraPure = case target of
      TargetJS -> [ "ordered-collections-3.2.0" ]
      TargetBrowser -> [ "ordered-collections-3.2.0" ]
      _ -> []
  in
    map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") (pureStdlibPkgs <> extraPure)
      <> map (\p -> ffiDirPrefix <> p <> "/src/**/*.purs") targetFfiPkgs

ensureTargetStdlibCache :: ToolPaths -> String -> Target -> Effect (Either String String)
ensureTargetStdlibCache tools _ target = case target of
  TargetGo -> pure (Right "")
  TargetWGSL -> pure (Right "")
  _ -> do
    let cacheTag = case target of
          TargetBrowser -> "js"
          other -> targetName other
    let stdlibDir = tools.stdlibCacheDir <> "/stdlib-corefn/" <> cacheTag
    let
      muOpts =
        (MuApi.defaultCompileOptions stdlibDir)
          { emitCoreFnJson = true
          , skipSourceUsage = true
          , expandGlobs = true
          , forceAll = false
          , quiet = true
          }
    res <- MuDefault.compileFiles muOpts (targetStdlibGlobs tools target)
    case res of
      Left diags ->
        pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
      Right _ ->
        pure (Right stdlibDir)

emitSliceCoreFn :: ToolPaths -> String -> TargetSlice -> Effect (Either String String)
emitSliceCoreFn tools projectDir slice = do
  stdlibRes <- ensureTargetStdlibCache tools projectDir slice.target
  case stdlibRes of
    Left err -> pure (Left err)
    Right stdlibDir -> do
      let coreDir = projectDir <> "/.octopurs/corefn/" <> targetName slice.target
      let
        writeOne m = do
          let modKey = intercalate "." m.moduleName
          let destPath = coreDir <> "/" <> modKey <> "/corefn.json"
          -- For TargetBrowser, swap Octo.Runtime & Octo.Shm FFI paths to zero-Node browser shims!
          -- For TargetRust / TargetPHP, remap Go stdlib package paths to native target equivalents if present.
          let
            mBrowser =
              if slice.target == TargetBrowser && m.moduleName == [ "Octo", "Runtime" ] then
                m { modulePath = tools.octoHome <> "/lib/browser-ffi/Octo/Runtime.purs" }
              else m
          mFinal <- remapTargetPackagePath tools slice.target mBrowser
          if stdlibDir /= "" && isStdlibMod mFinal.moduleName then do
            let cachedPath = stdlibDir <> "/" <> modKey <> "/corefn.json"
            exists <- Host.fileExists cachedPath
            if exists then do
              raw <- Host.readFileUtf8 cachedPath
              void (Host.writeFileIfChanged destPath raw)
            else
              void (Host.writeFileIfChanged destPath (FastToJson.moduleToJson mFinal))
          else
            void (Host.writeFileIfChanged destPath (FastToJson.moduleToJson mFinal))
      traverseEffect writeOne slice.modules
      pure (Right coreDir)

remapTargetPackagePath :: ToolPaths -> Target -> Module -> Effect Module
remapTargetPackagePath tools target m = case target of
  TargetRust -> tryReplace tools.goStdlibPrefix tools.rustStdlibPrefix
  TargetPHP -> tryReplace tools.goStdlibPrefix tools.phpStdlibPrefix
  _ -> pure m
  where
  tryReplace fromPat toPat =
    if String.contains (Pattern fromPat) m.modulePath then do
      let cand = String.replace (Pattern fromPat) (String.Replacement toPat) m.modulePath
      ok <- Host.fileExists cand
      pure (if ok then m { modulePath = cand } else m)
    else pure m

traverseEffect :: forall a. (a -> Effect Unit) -> Array a -> Effect Unit
traverseEffect f xs = go 0
  where
  n = Array.length xs
  go i
    | i >= n = pure unit
    | otherwise = case Array.index xs i of
        Nothing -> pure unit
        Just x -> do
          f x
          go (i + 1)

type BuiltArtifacts =
  { split :: SplitResult
  , config :: ProjectConfig
  , workers :: Array Host.WorkerSpec
  }

runInspect :: BuildOptions -> Effect Int
runInspect opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right out -> do
      log (formatInspectReport out.split)
      if not (Array.null cfg.wgslKernels) then
        log ("  WGSL kernels: " <> intercalate ", " (map (\k -> k.mod <> ":" <> k.fn) cfg.wgslKernels))
      else pure unit
      pure 0

encodeBuildManifestJson :: ProjectConfig -> SplitResult -> Array Host.WorkerSpec -> String
encodeBuildManifestJson cfg sr workers =
  let
    esc s = "\"" <> FastToJson.escapeJsonString s <> "\""
    encStrArr xs = "[" <> intercalate ", " (map esc xs) <> "]"
    encWorker w =
      "    { \"Target\": " <> esc w.target
        <> ", \"Command\": " <> esc w.command
        <> ", \"Args\": " <> encStrArr w.args
        <> ", \"IsOrchestrator\": " <> (if w.isOrchestrator then "true" else "false")
        <> ", \"ListenSock\": " <> esc w.listenSock
        <> ", \"PoolSize\": " <> show w.poolSize
        <> ", \"MaxRequests\": " <> show w.maxRequests
        <> " }"
  in
    "{\n"
      <> "  \"schemaHash\": " <> esc sr.schemaHash <> ",\n"
      <> "  \"trace\": " <> (if cfg.trace then "true" else "false") <> ",\n"
      <> "  \"healthzAddr\": " <> esc cfg.healthzAddr <> ",\n"
      <> "  \"httpAddr\": " <> esc cfg.httpAddr <> ",\n"
      <> "  \"cliDaemonTtl\": " <> esc cfg.cliDaemonTtl <> ",\n"
      <> "  \"startup\": " <> esc cfg.startup <> ",\n"
      <> "  \"pushBroker\": " <> esc cfg.pushBroker <> ",\n"
      <> "  \"workers\": [\n"
      <> intercalate ",\n" (map encWorker workers) <> "\n"
      <> "  ]\n"
      <> "}\n"

buildTargets :: BuildOptions -> Effect (Either String BuiltArtifacts)
buildTargets opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  splitRes <- compileAndSplit tools cfg projDir
  case splitRes of
    Left err -> pure (Left err)
    Right compiledOut -> do
      let sr = compiledOut.split
      if not opts.quiet then do
        MuHost.printErrLine ("[octopurs] mu + Octo.Split OK (" <> show (Array.length sr.endpoints) <> " endpoints, " <> show (Array.length sr.slices) <> " runtimes, schema=" <> String.take 12 sr.schemaHash <> ")")
        traverseEffect (\h -> MuHost.printErrLine ("  " <> h)) sr.hints
      else pure unit

      let binDir = projDir <> "/.octopurs/bin"
      cmdsRes <- buildCommandsForSlices tools projDir binDir opts.devMode opts.quiet cfg sr.slices compiledOut.compiled
      case cmdsRes of
        Left err -> pure (Left err)
        Right plan -> do
          if Array.null plan.cmds then do
            if not opts.quiet then
              MuHost.printErrLine "[octopurs] all target slices up-to-date (0ms early cutoff)"
            else pure unit
            finalizeBuild projDir binDir cfg sr opts
          else do
            if not opts.quiet then
              MuHost.printErrLine ("[octopurs] compiling " <> intercalate ", " (map _.name plan.cmds) <> " in parallel...")
            else pure unit

            parResults <- Host.runCommandsParallel plan.cmds
            let failures = Array.filter (\r -> r.code /= 0) parResults
            if not (Array.null failures) then do
              let
                errText = intercalate "\n\n"
                  (map (\r -> "[" <> r.name <> " build failed (exit " <> show r.code <> ")]:\n" <> r.stdout <> "\n" <> r.stderr) failures)
              pure (Left errText)
            else do
              traverseEffect (\rn -> Host.renameFile rn.src rn.dst) plan.renames
              traverseEffect (\sh -> Host.writeFileUtf8 sh.hashPath sh.hash) plan.hashWrites
              finalizeBuild projDir binDir cfg sr opts

finalizeBuild :: String -> String -> ProjectConfig -> SplitResult -> BuildOptions -> Effect (Either String BuiltArtifacts)
finalizeBuild projDir binDir cfg sr opts = do
  if cfg.jsMode == "modular" then
    case Array.find (\sl -> sl.target == TargetJS) sr.slices of
      Just sl -> do
        let entryStr = intercalate "." sl.entryModule
        let entryMjs = projDir <> "/.octopurs/corefn/js/octo-entry.mjs"
        void (Host.writeFileIfChanged entryMjs ("import { main } from \"./" <> entryStr <> "/index.js\";\nmain();\n"))
      Nothing -> pure unit
  else pure unit
  stageBrowserPublicAssets projDir sr
  if not (Array.null cfg.wgslKernels) && Array.any (\sl -> sl.target == TargetBrowser) sr.slices then
    Host.copyDirContents (projDir <> "/.octopurs/wgsl") (projDir <> "/.octopurs/public/wgsl")
  else pure unit
  runDir <- resolveRunDir
  let workers = buildWorkerSpecs projDir binDir runDir cfg sr
  let manifestJson = encodeBuildManifestJson cfg sr workers
  Host.writeFileUtf8 (projDir <> "/.octopurs/build-manifest.json") manifestJson
  if opts.distMode || opts.cliMode || not opts.devMode then do
    let distDir = projDir <> "/.octopurs/dist"
    distErr <- Host.stageDistDir projDir distDir sr.schemaHash cfg.trace cfg.healthzAddr cfg.httpAddr cfg.cliDaemonTtl cfg.startup cfg.pushBroker workers
    if distErr /= "" then pure (Left distErr)
    else do
      if not opts.quiet && not opts.cliMode then
        MuHost.printErrLine ("[octopurs] staged self-contained dist in " <> distDir)
      else pure unit
      if opts.cliMode then do
        outBin <-
          if opts.outPath /= "" then Host.realPath opts.outPath
          else pure (projDir <> "/.octopurs/bin/octo-cli")
        pkgErr <- Host.packageCliBinary distDir outBin sr.schemaHash
        if pkgErr /= "" then pure (Left pkgErr)
        else do
          if not opts.quiet then
            MuHost.printErrLine ("[octopurs] packaged single-binary CLI: " <> outBin)
          else pure unit
          pure (Right { split: sr, config: cfg, workers })
      else
        pure (Right { split: sr, config: cfg, workers })
  else
    pure (Right { split: sr, config: cfg, workers })

stageBrowserPublicAssets :: String -> SplitResult -> Effect Unit
stageBrowserPublicAssets projDir sr =
  case Array.find (\sl -> sl.target == TargetBrowser) sr.slices of
    Nothing -> pure unit
    Just bsl -> do
      let entryStr = intercalate "." bsl.entryModule
      let bundleSrc = projDir <> "/.octopurs/corefn/browser/" <> entryStr <> "/main.bundle.mjs"
      let pubDir = projDir <> "/.octopurs/public"
      hasBundle <- Host.fileExists bundleSrc
      if hasBundle then do
        rawBundle <- Host.readFileUtf8 bundleSrc
        -- Inject schema hash at top of browser bundle so zero-config fetch/WS handshakes match!
        let prelude = "globalThis.__OCTO_SCHEMA_HASH = \"" <> sr.schemaHash <> "\";\n"
        Host.writeFileUtf8 (pubDir <> "/browser.bundle.mjs") (prelude <> rawBundle)
      else pure unit
      let userIndex = projDir <> "/public/index.html"
      hasUserIndex <- Host.fileExists userIndex
      if hasUserIndex then do
        rawHtml <- Host.readFileUtf8 userIndex
        Host.writeFileUtf8 (pubDir <> "/index.html") rawHtml
      else
        Host.writeFileUtf8 (pubDir <> "/index.html") (intercalate "\n"
          [ "<!doctype html>"
          , "<html><head><meta charset=\"utf-8\"><title>octopurs app</title></head>"
          , "<body><div id=\"app\"></div><script type=\"module\" src=\"/browser.bundle.mjs\"></script></body></html>"
          ])

detectOptionalFile :: Array String -> Effect String
detectOptionalFile candidates = go 0
  where
  go i
    | i >= Array.length candidates = pure ""
    | otherwise = case Array.index candidates i of
        Nothing -> pure ""
        Just p -> do
          ok <- Host.fileExists p
          if ok then pure p else go (i + 1)

type BuildPlan =
  { cmds :: Array { name :: String, cmd :: String, args :: Array String, workDir :: String }
  , hashWrites :: Array { hashPath :: String, hash :: String }
  , renames :: Array { src :: String, dst :: String }
  }

buildCommandsForSlices
  :: ToolPaths
  -> String
  -> String
  -> Boolean
  -> Boolean
  -> ProjectConfig
  -> Array TargetSlice
  -> Array Module
  -> Effect (Either String BuildPlan)
buildCommandsForSlices tools projDir binDir devMode quiet cfg slices allCompiled = do
  goMod <- detectOptionalFile [ projDir <> "/go.mod", projDir <> "/go/go.mod" ]
  goSum <- detectOptionalFile [ projDir <> "/go.sum", projDir <> "/go/go.sum" ]
  cargoToml <- detectOptionalFile [ projDir <> "/Cargo.toml", projDir <> "/rust/Cargo.toml" ]
  cargoLock <- detectOptionalFile [ projDir <> "/Cargo.lock", projDir <> "/rust/Cargo.lock" ]
  pkgJson <- detectOptionalFile [ projDir <> "/package.json" ]
  pkgLock <- detectOptionalFile [ projDir <> "/package-lock.json" ]
  composerJson <- detectOptionalFile [ projDir <> "/composer.json", projDir <> "/php/composer.json" ]
  composerLock <- detectOptionalFile [ projDir <> "/composer.lock", projDir <> "/php/composer.lock" ]
  phpAutoload <- detectOptionalFile [ projDir <> "/vendor/autoload.php", projDir <> "/php/vendor/autoload.php" ]
  res <- go 0 [] [] [] goMod goSum cargoToml cargoLock pkgJson pkgLock composerJson composerLock phpAutoload
  case res of
    Left err -> pure (Left err)
    Right plan0 ->
      if Array.null cfg.wgslKernels then pure (Right plan0)
      else do
        let wgslCoreDir = projDir <> "/.octopurs/corefn/wgsl"
        let wgslOutDir = projDir <> "/.octopurs/wgsl"
        hasPurwgslLib <- Host.fileExists tools.wgslLibDir
        let
          baseWgslSrcs =
            [ tools.goStdlibPrefix <> "prelude/src/**/*.purs" ]
              <> (if hasPurwgslLib then [ tools.wgslLibDir <> "/**/*.purs" ] else [])
              <> map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") [ "maybe-6.0.0", "either-6.1.0", "tuples-7.0.0", "newtype-5.0.0", "tailrec-6.1.0", "orders-6.0.0" ]
          findKernelPath modStr = case Array.find (\m -> intercalate "." m.moduleName == modStr) allCompiled of
            Just m -> m.modulePath
            Nothing -> projDir <> "/src/**/*.purs"
          wgslCmds = map
            (\k ->
              let
                kSrcs = Array.cons (findKernelPath k.mod) baseWgslSrcs
                srcFlags = Array.concatMap (\g -> [ "--sources", g ]) kSrcs
              in
                { name: "wgsl:" <> k.mod <> ":" <> k.fn
                , cmd: tools.purwgslBin
                , args: srcFlags <> [ "--output", wgslCoreDir, "--main", k.mod, "--kernel", k.fn, "--out-dir", wgslOutDir ]
                , workDir: projDir
                }
            )
            cfg.wgslKernels
        pure (Right (plan0 { cmds = plan0.cmds <> wgslCmds }))
  where
  n = Array.length slices
  profileFlag = if devMode then "--dev" else "--release"
  go i cmdsAcc hashAcc renameAcc goMod goSum cargoToml cargoLock pkgJson pkgLock composerJson composerLock phpAutoload
    | i >= n = pure (Right { cmds: cmdsAcc, hashWrites: hashAcc, renames: renameAcc })
    | otherwise = case Array.index slices i of
        Nothing -> pure (Right { cmds: cmdsAcc, hashWrites: hashAcc, renames: renameAcc })
        Just sl -> do
          coreDirRes <- emitSliceCoreFn tools projDir sl
          case coreDirRes of
            Left err -> pure (Left err)
            Right coreDir -> do
              goModErr <-
                if sl.target == TargetGo && goMod /= "" then Host.stageGoMod goMod coreDir
                else pure ""
              if goModErr /= "" then pure (Left goModErr)
              else do
                let entryStr = intercalate "." sl.entryModule
                let
                  nonEmpty xs = Array.filter (_ /= "") xs
                  extraFiles = case sl.target of
                    TargetGo -> nonEmpty [ goMod, goSum ]
                    TargetRust -> nonEmpty [ cargoToml, cargoLock ]
                    TargetJS -> nonEmpty [ pkgJson, pkgLock ]
                    TargetPHP -> nonEmpty [ composerJson, composerLock, phpAutoload ]
                    _ -> []
                let
                  jsModular = cfg.jsMode == "modular"
                  outArtifact = case sl.target of
                    TargetGo -> binDir <> "/octo-go"
                    TargetRust -> binDir <> "/octo-rust"
                    TargetJS ->
                      if jsModular then coreDir <> "/" <> entryStr <> "/index.js"
                      else coreDir <> "/" <> entryStr <> "/main.bundle.mjs"
                    TargetBrowser -> coreDir <> "/" <> entryStr <> "/main.bundle.mjs"
                    TargetPHP -> coreDir <> "/" <> entryStr <> "/main.bundle.php"
                    TargetWGSL -> projDir <> "/.octopurs/wgsl"
                let hashPath = projDir <> "/.octopurs/slice-hashes/" <> targetName sl.target <> ".sha256"
                let sliceKey = profileFlag <> ":" <> cfg.jsMode <> ":" <> entryStr <> ":" <> (if sl.isOrchestrator then "orch" else "worker")
                sliceHash <- Host.hashTargetSlice coreDir sliceKey extraFiles
                prevHash <- Host.readFileUtf8 hashPath
                outExists <- Host.fileExists outArtifact
                if prevHash == sliceHash && outExists then do
                  if not quiet then
                    MuHost.printErrLine ("[octopurs] slice cache hit: " <> targetName sl.target <> " (0ms)")
                  else pure unit
                  go (i + 1) cmdsAcc hashAcc renameAcc goMod goSum cargoToml cargoLock pkgJson pkgLock composerJson composerLock phpAutoload
                else do
                  let
                    rustCargoArgs = if cargoToml /= "" then [ "--cargo-toml", cargoToml ] else []
                    phpAutoloadArgs = if phpAutoload /= "" then [ "--autoload-path", phpAutoload ] else []
                    jsBundleArgs = if jsModular then [] else [ "--bundle-only" ]
                    goTmpBin = binDir <> "/octo-go.tmp"
                    rustTmpBin = binDir <> "/octo-rust.tmp"
                    renameAcc' = case sl.target of
                      TargetGo -> Array.snoc renameAcc { src: goTmpBin, dst: binDir <> "/octo-go" }
                      TargetRust -> Array.snoc renameAcc { src: rustTmpBin, dst: binDir <> "/octo-rust" }
                      _ -> renameAcc
                    cmdSpec = case sl.target of
                      TargetGo ->
                        { name: "go"
                        , cmd: tools.gopursBin
                        , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir, "-o", goTmpBin ]
                        , workDir: projDir
                        }
                      TargetJS ->
                        { name: "js"
                        , cmd: tools.purjsBin
                        , args:
                            if jsModular then [ "--from-corefn", profileFlag, "--output", coreDir ]
                            else [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ]
                        , workDir: projDir
                        }
                      TargetBrowser ->
                        { name: "browser"
                        , cmd: tools.purjsBin
                        , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ]
                        , workDir: projDir
                        }
                      TargetRust ->
                        { name: "rust"
                        , cmd: tools.purustBin
                        , args: [ "--from-corefn", profileFlag, "--no-gpu", "--no-auto-par" ] <> rustCargoArgs <> [ "--main", entryStr, "--output", coreDir, "-o", rustTmpBin ]
                        , workDir: projDir
                        }
                      TargetPHP ->
                        { name: "php"
                        , cmd: tools.phpursBin
                        , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only" ] <> phpAutoloadArgs <> [ "--output", coreDir ]
                        , workDir: projDir
                        }
                      TargetWGSL ->
                        { name: "wgsl"
                        , cmd: tools.purwgslBin
                        , args: [ "--from-corefn", "--output", coreDir, "--main", entryStr, "--out-dir", projDir <> "/.octopurs/wgsl" ]
                        , workDir: projDir
                        }
                  go (i + 1) (Array.snoc cmdsAcc cmdSpec) (Array.snoc hashAcc { hashPath, hash: sliceHash }) renameAcc' goMod goSum cargoToml cargoLock pkgJson pkgLock composerJson composerLock phpAutoload

buildWorkerSpecs :: String -> String -> String -> ProjectConfig -> SplitResult -> Array Host.WorkerSpec
buildWorkerSpecs projDir binDir runDir cfg sr =
  Array.mapMaybe makeSpec sr.startOrder
  where
  findSlice :: Target -> Maybe TargetSlice
  findSlice t = Array.find (\sl -> sl.target == t) sr.slices

  makeSpec :: Target -> Maybe Host.WorkerSpec
  makeSpec t = case findSlice t of
    Nothing -> Nothing
    Just sl ->
      let
        entryStr = intercalate "." sl.entryModule
        coreDir = projDir <> "/.octopurs/corefn/" <> targetName t
        sockPath = runDir <> "/" <> targetName t <> ".sock"
        listenSock = if sl.isOrchestrator && Array.null sl.endpoints then "" else sockPath
        spec = case t of
          TargetGo ->
            { target: "go"
            , command: binDir <> "/octo-go"
            , args: []
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            }
          TargetJS ->
            { target: "js"
            , command: "node"
            , args:
                if cfg.jsMode == "modular" then
                  [ coreDir <> "/octo-entry.mjs" ]
                else
                  [ coreDir <> "/" <> entryStr <> "/main.bundle.mjs" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            }
          TargetRust ->
            { target: "rust"
            , command: binDir <> "/octo-rust"
            , args: []
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            }
          TargetPHP ->
            { target: "php"
            , command: "php"
            , args: [ coreDir <> "/" <> entryStr <> "/main.bundle.php" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: cfg.phpPoolSize
            , maxRequests: cfg.phpMaxRequests
            }
          TargetBrowser ->
            { target: "browser"
            , command: ""
            , args: []
            , isOrchestrator: false
            , listenSock: ""
            , poolSize: 0
            , maxRequests: 0
            }
          TargetWGSL ->
            { target: "wgsl"
            , command: ""
            , args: []
            , isOrchestrator: false
            , listenSock: ""
            , poolSize: 0
            , maxRequests: 0
            }
      in if t == TargetBrowser || t == TargetWGSL then Nothing else Just spec

runBuild :: BuildOptions -> Effect Int
runBuild opts = do
  res <- buildTargets opts
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right built -> do
      if not opts.quiet then
        log ("Built " <> show (Array.length built.split.slices) <> " runtimes successfully (schema=" <> String.take 12 built.split.schemaHash <> ").")
      else pure unit
      pure 0

runApp :: BuildOptions -> Effect Int
runApp opts = do
  projDir <- Host.realPath opts.projectDir
  let buildOpts = if opts.cliMode then opts { cliMode = false, quiet = true } else opts
  res <- buildTargets buildOpts
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right built ->
      if opts.cliMode then
        Host.serveCliManifest projDir opts.startupOverride opts.passArgs
      else do
        envStartup <- Host.getEnv "OCTO_STARTUP"
        let
          effectiveStartup =
            if opts.startupOverride /= "" then opts.startupOverride
            else if envStartup /= "" then String.toLower (String.trim envStartup)
            else if built.config.startup /= "" then built.config.startup
            else "eager"
        if effectiveStartup == "lazy" then
          Host.serveCliManifest projDir "lazy" opts.passArgs
        else do
          runDir <- resolveRunDir
          let
            traceOn = case opts.traceOverride of
              Just b -> b
              Nothing -> built.config.trace
          let
            healthz =
              if opts.healthzOverride /= "" then opts.healthzOverride
              else built.config.healthzAddr
          let
            addrEnvs = Array.mapMaybe
              (\w ->
                if w.listenSock /= "" then
                  Just { key: "OCTO_ADDR_" <> targetEnvSuffixFromStr w.target, value: "unix://" <> w.listenSock }
                else Nothing
              )
              built.workers
          envHttpAddr <- Host.getEnv "OCTO_HTTP_ADDR"
          let effectiveHttpAddr = if envHttpAddr /= "" then envHttpAddr else built.config.httpAddr
          envPushBroker <- Host.getEnv "OCTO_PUSH_BROKER"
          let effectivePushBroker = if envPushBroker /= "" then envPushBroker else built.config.pushBroker
          let
            sharedEnv =
              [ { key: "OCTO_SCHEMA_HASH", value: built.split.schemaHash }
              , { key: "OCTO_TRACE", value: if traceOn then "1" else "0" }
              , { key: "OCTO_HTTP_ADDR", value: effectiveHttpAddr }
              , { key: "OCTO_STATIC_DIR", value: projDir <> "/.octopurs/public" }
              ]
                <> (if effectivePushBroker /= "" then [ { key: "OCTO_PUSH_BROKER", value: effectivePushBroker } ] else [])
                <> addrEnvs
          if not opts.quiet then
            MuHost.printErrLine ("[octopurs] starting runtimes in order: " <> intercalate " -> " (map _.target built.workers))
          else pure unit
          Host.supervise runDir healthz sharedEnv built.workers opts.passArgs

runServe :: BuildOptions -> Effect Int
runServe opts = do
  projDir <- Host.realPath opts.projectDir
  if opts.cliMode then
    Host.serveCliManifest projDir opts.startupOverride opts.passArgs
  else do
    runDir <- resolveRunDir
    Host.serveBuiltManifest projDir runDir opts.healthzOverride opts.startupOverride opts.passArgs

runDev :: BuildOptions -> Effect Int
runDev opts = do
  projDir <- Host.realPath opts.projectDir
  runDir <- resolveRunDir
  cfg <- loadEffectiveConfig opts projDir
  let
    healthz =
      if opts.healthzOverride /= "" then opts.healthzOverride
      else cfg.healthzAddr
  Host.devWatch projDir runDir healthz

-- | Run multi-tier unit tests directly in-memory in a single runtime (no Octo.Split, no subprocesses).
runTest :: BuildOptions -> Effect Int
runTest opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  globs <- collectSourceGlobs tools cfg projDir
  let testEntry = if opts.mainOverride /= "" then opts.mainOverride else "Test.Main"
  let testGlobs = Array.cons (projDir <> "/test/**/*.purs") globs
  let outDir = projDir <> "/.octopurs/test-out"
  let testBin = projDir <> "/.octopurs/bin/octo-test"
  let srcFlags = Array.concatMap (\g -> [ "--sources", g ]) testGlobs
  let buildArgs = srcFlags <> [ "--dev", "--main", testEntry, "--output", outDir, "-o", testBin ]
  if not opts.quiet then
    MuHost.printErrLine ("[octopurs test] compiling in-memory test suite (" <> testEntry <> ")...")
  else pure unit
  bres <- Host.runCommand tools.gopursBin buildArgs projDir
  if bres.code /= 0 then do
    MuHost.printErrLine (bres.stdout <> "\n" <> bres.stderr)
    pure bres.code
  else do
    rres <- Host.runCommand testBin [] projDir
    if rres.stdout /= "" then log (String.trim rres.stdout) else pure unit
    if rres.stderr /= "" then MuHost.printErrLine (String.trim rres.stderr) else pure unit
    pure rres.code

targetEnvSuffixFromStr :: String -> String
targetEnvSuffixFromStr s = case parseTarget s of
  Just t -> targetEnvSuffix t
  Nothing -> String.toUpper s

-- | Probe either a single worker URI or the entire live manifest graph via op_id = 0 ping.
runHealthcheck :: String -> String -> Effect Int
runHealthcheck uri schemaHash =
  if uri == "" then do
    runDir <- resolveRunDir
    res <- Host.checkManifestHealth runDir
    if res.ok then do
      log ("ok (" <> res.message <> ")")
      pure 0
    else do
      MuHost.printErrLine ("healthcheck failed: " <> res.message)
      pure 1
  else do
    envHash <- Host.getEnv "OCTO_SCHEMA_HASH"
    let effectiveHash = if schemaHash /= "" then schemaHash else envHash
    res <- Host.pingEndpoint uri effectiveHash
    if res.ok && res.message == "pong" then do
      log ("ok (" <> uri <> " -> pong)")
      pure 0
    else do
      MuHost.printErrLine ("healthcheck failed for " <> uri <> ": " <> res.message)
      pure 1

-- | Scaffold a runnable multi-tier starter project.
runInit :: String -> String -> Effect Int
runInit dir targetsCsv = do
  let
    rawTargets =
      if String.trim targetsCsv == "" then [ "go", "rust", "js", "php" ]
      else Array.filter (\s -> s /= "") (map (String.toLower <<< String.trim) (String.split (Pattern ",") targetsCsv))
    deduped = Array.nub rawTargets
    valid = Array.all (\t -> t == "go" || t == "rust" || t == "js" || t == "php") deduped
  if Array.null deduped || not valid then do
    MuHost.printErrLine ("Invalid --targets value '" <> targetsCsv <> "': expected a comma-separated subset of go,rust,js,php")
    pure 1
  else do
    targetDir <- Host.realPath dir
    let tomlPath = targetDir <> "/octopurs.toml"
    let mainPath = targetDir <> "/src/Main.purs"
    exists <- Host.fileExists mainPath
    if exists then do
      MuHost.printErrLine ("Refusing to overwrite existing " <> mainPath)
      pure 1
    else do
      let entryTgt = case Array.index deduped 0 of
            Just t -> t
            Nothing -> "go"
      let workers = Array.drop 1 deduped
      let hasPhp = Array.elem "php" deduped
      let tagOf t = case t of
            "go" -> "Go"
            "rust" -> "Rust"
            "js" -> "JS"
            "php" -> "PHP"
            _ -> "Go"
      let sortedTags = Array.sort (map tagOf deduped)
      let octoImports = sortedTags <> (if Array.null workers then [] else [ "call" ]) <> [ "liftEffect", "runMain" ]
      let
        buildBody =
          if Array.null workers then
            [ "  liftEffect (log (\"[" <> entryTgt <> "] hello from octopurs\"))" ]
          else
            let
              mkStep prevVar idx t = case t of
                "rust" ->
                  { varName: "fromRust"
                  , line:
                      if idx == 0 then "  fromRust <- call @Rust (pure (21 * 2))"
                      else "  fromRust <- call @Rust (pure (\"rust got [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: idx == 0
                  }
                "js" ->
                  { varName: "fromJs"
                  , line:
                      if idx == 0 then "  fromJs   <- call @JS   (pure (\"js computed \" <> show (21 * 2)))"
                      else "  fromJs   <- call @JS   (pure (\"js got \" <> " <> prevVar <> "))"
                  , isInt: false
                  }
                "php" ->
                  { varName: "fromPhp"
                  , line:
                      if idx == 0 then "  fromPhp  <- call @PHP  (pure (\"php computed \" <> show (21 * 2)))"
                      else "  fromPhp  <- call @PHP  (pure (\"php wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
                _ ->
                  { varName: "fromGo"
                  , line:
                      if idx == 0 then "  fromGo   <- call @Go   (pure (\"go computed \" <> show (21 * 2)))"
                      else "  fromGo   <- call @Go   (pure (\"go wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
              stepAcc = Array.foldl
                (\acc t ->
                  let
                    prevExpr = if acc.prevIsInt then "show " <> acc.prevVar else acc.prevVar
                    s = mkStep prevExpr acc.idx t
                  in
                    { lines: Array.snoc acc.lines s.line
                    , prevVar: s.varName
                    , prevIsInt: s.isInt
                    , idx: acc.idx + 1
                    }
                )
                { lines: [], prevVar: "", prevIsInt: false, idx: 0 }
                workers
              finalExpr = if stepAcc.prevIsInt then "show " <> stepAcc.prevVar else stepAcc.prevVar
            in
              Array.snoc stepAcc.lines ("  liftEffect (log (\"[" <> entryTgt <> "] \" <> " <> finalExpr <> "))")
      let
        tomlLines =
          [ "entry = \"Main\""
          , "target = \"" <> entryTgt <> "\""
          , "trace = true"
          ]
            <> (if hasPhp then [ "php_pool_size = 1", "php_max_requests = 500" ] else [])
            <> [ "" ]
      Host.writeFileUtf8 tomlPath (intercalate "\n" tomlLines)
      Host.writeFileUtf8 mainPath (intercalate "\n"
        ( [ "module Main where"
          , ""
          , "import Prelude"
          , "import Effect (Effect)"
          , "import Effect.Console (log)"
          , "import Octo (" <> intercalate ", " octoImports <> ")"
          , ""
          , "main :: Effect Unit"
          , "main = runMain @" <> tagOf entryTgt <> " do"
          ] <> buildBody <> [ "" ]
        ))
      log ("Initialized octopurs project in " <> targetDir <> " (targets: " <> intercalate ", " deduped <> ")")
      if dir == "." then log "Run: octopurs run"
      else log ("Run: octopurs run " <> dir)
      pure 0

-- | Emit single-container multi-stage Dockerfile + docker-compose.yml (Swarm / Portainer ready)
-- | tailored strictly to the runtimes present in the static Octo.Split graph.
runEmitDocker :: BuildOptions -> Effect Int
runEmitDocker opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right compiledOut -> do
      let sr = compiledOut.split
      let targets = map _.target sr.slices
      let hasJS = Array.elem TargetJS targets
      let hasBrowser = Array.elem TargetBrowser targets
      let hasPHP = Array.elem TargetPHP targets
      hasPkgJson <- Host.fileExists (projDir <> "/package.json")
      hasComposerJson <- Host.fileExists (projDir <> "/composer.json")
      let
        aptPkgs =
          [ "ca-certificates" ]
            <> (if hasPHP then [ "php-cli" ] else [])
            <> (if hasJS then [ "nodejs" ] else [])
      let
        pkgInstallLines =
          (if hasJS && hasPkgJson then [ "RUN npm ci --omit=dev" ] else [])
            <> (if hasPHP && hasComposerJson then [ "RUN composer install --no-dev --optimize-autoloader" ] else [])
      let
        dockerfile = intercalate "\n"
          ( [ "# Generated by `octopurs emit docker` (single OCI container with PID 1 Unix socket supervisor)"
            , "# Active runtimes in graph: " <> intercalate ", " (map targetName sr.startOrder)
            , "# Schema hash: " <> sr.schemaHash
            , "# Tip: `octopurs build --release` also produces `.octopurs/dist/` for a 5-line Dockerfile."
            , ""
            , "FROM debian:bookworm-slim AS builder"
            , "WORKDIR /src"
            , "COPY . /src"
            , "RUN octopurs build /src --release --dist"
            , ""
            , "FROM debian:bookworm-slim AS runtime"
            , "RUN apt-get update && apt-get install -y --no-install-recommends " <> intercalate " " aptPkgs <> " \\"
            , " && rm -rf /var/lib/apt/lists/* \\"
            , " && useradd -r -u 10001 -m octo"
            , "WORKDIR /app"
            , "COPY --from=builder /src/.octopurs/dist /app"
            ]
              <> pkgInstallLines
              <>
            [ "ENV OCTO_RUN_DIR=/tmp/octopurs \\"
            , "    OCTO_HEALTHZ_ADDR=:8081 \\"
            , "    OCTO_TRACE=0"
            , "USER octo"
            , "EXPOSE 8080 8081"
            , "HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \\"
            , "  CMD [\"/app/octopurs\", \"healthcheck\"]"
            , "ENTRYPOINT [\"/app/octopurs\", \"serve\", \"/app\"]"
            , ""
            ]
          )
      let
        compose = intercalate "\n"
          [ "# Generated by `octopurs emit docker` (Docker Swarm / Portainer compatible single-container stack)"
          , "services:"
          , "  app:"
          , "    build: ."
          , "    read_only: true"
          , "    tmpfs:"
          , "      - /tmp/octopurs:uid=10001,gid=10001,mode=0700"
          , "    environment:"
          , "      OCTO_RUN_DIR: /tmp/octopurs"
          , "      OCTO_HEALTHZ_ADDR: \":8081\""
          , "      OCTO_TRACE: \"0\""
          , "    ports:"
          , "      - \"8080:8080\""
          , "      - \"8081:8081\""
          , "    healthcheck:"
          , "      test: [\"CMD\", \"/usr/local/bin/octopurs\", \"healthcheck\"]"
          , "      interval: 10s"
          , "      timeout: 3s"
          , "      retries: 3"
          , "    deploy:"
          , "      replicas: 2"
          , "      restart_policy:"
          , "        condition: on-failure"
          , ""
          ]
      Host.writeFileUtf8 (projDir <> "/Dockerfile") dockerfile
      Host.writeFileUtf8 (projDir <> "/docker-compose.yml") compose
      log ("Emitted " <> projDir <> "/Dockerfile and " <> projDir <> "/docker-compose.yml (runtimes: " <> intercalate ", " (map targetName sr.startOrder) <> ")")
      pure 0

-- | Emit Kubernetes manifests: single-container Deployment + Service AND optional multi-container emptyDir sidecar Pod.
runEmitK8s :: BuildOptions -> Effect Int
runEmitK8s opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right compiledOut -> do
      let sr = compiledOut.split
      let
        deployment = intercalate "\n"
          [ "# Generated by `octopurs emit k8s` (single-container Deployment + Service)"
          , "# Active runtimes: " <> intercalate ", " (map targetName sr.startOrder)
          , "# Schema hash: " <> sr.schemaHash
          , "apiVersion: apps/v1"
          , "kind: Deployment"
          , "metadata:"
          , "  name: octopurs-app"
          , "spec:"
          , "  replicas: 2"
          , "  selector:"
          , "    matchLabels:"
          , "      app: octopurs-app"
          , "  template:"
          , "    metadata:"
          , "      labels:"
          , "        app: octopurs-app"
          , "    spec:"
          , "      securityContext:"
          , "        runAsNonRoot: true"
          , "        runAsUser: 10001"
          , "      containers:"
          , "        - name: app"
          , "          image: octopurs-app:latest"
          , "          env:"
          , "            - name: OCTO_RUN_DIR"
          , "              value: /tmp/octopurs"
          , "            - name: OCTO_HEALTHZ_ADDR"
          , "              value: \":8081\""
          , "          ports:"
          , "            - name: http"
          , "              containerPort: 8080"
          , "            - name: healthz"
          , "              containerPort: 8081"
          , "          securityContext:"
          , "            readOnlyRootFilesystem: true"
          , "            allowPrivilegeEscalation: false"
          , "          volumeMounts:"
          , "            - name: octo-uds"
          , "              mountPath: /tmp/octopurs"
          , "          readinessProbe:"
          , "            httpGet:"
          , "              path: /healthz"
          , "              port: 8081"
          , "            initialDelaySeconds: 2"
          , "            periodSeconds: 5"
          , "          livenessProbe:"
          , "            httpGet:"
          , "              path: /healthz"
          , "              port: 8081"
          , "            initialDelaySeconds: 5"
          , "            periodSeconds: 10"
          , "      volumes:"
          , "        - name: octo-uds"
          , "          emptyDir:"
          , "            medium: Memory"
          , "---"
          , "apiVersion: v1"
          , "kind: Service"
          , "metadata:"
          , "  name: octopurs-app"
          , "spec:"
          , "  selector:"
          , "    app: octopurs-app"
          , "  ports:"
          , "    - name: http"
          , "      port: 80"
          , "      targetPort: 8080"
          , ""
          ]
      let
        sidecarContainer t =
          let
            tn = targetName t
            upper = targetEnvSuffix t
            listenLines =
              if t == sr.entryTarget then []
              else [ "        - name: OCTO_LISTEN", "          value: unix:///tmp/octopurs/" <> tn <> ".sock" ]
            peerEnvs = Array.concatMap
              (\pt ->
                if pt == sr.entryTarget || pt == t then []
                else [ "        - name: OCTO_ADDR_" <> targetEnvSuffix pt, "          value: unix:///tmp/octopurs/" <> targetName pt <> ".sock" ]
              )
              sr.startOrder
          in
            [ "    - name: octo-" <> tn
            , "      image: octopurs-app:latest"
            , "      env:"
            , "        - name: OCTO_SELF"
            , "          value: " <> tn
            , "        - name: OCTO_SCHEMA_HASH"
            , "          value: \"" <> sr.schemaHash <> "\""
            ]
              <> listenLines
              <> peerEnvs
              <>
            [ "      volumeMounts:"
            , "        - name: octo-uds"
            , "          mountPath: /tmp/octopurs"
            , "      securityContext:"
            , "        readOnlyRootFilesystem: true"
            , "        # container " <> upper
            ]
      let
        sidecarsPod = intercalate "\n"
          ( [ "# Bonus multi-container K8s Pod sharing an emptyDir UDS volume (no supervisor needed)"
            , "apiVersion: v1"
            , "kind: Pod"
            , "metadata:"
            , "  name: octopurs-sidecars"
            , "spec:"
            , "  containers:"
            ]
              <> Array.concatMap sidecarContainer (Array.filter (_ /= TargetBrowser) sr.startOrder)
              <>
            [ "  volumes:"
            , "    - name: octo-uds"
            , "      emptyDir:"
            , "        medium: Memory"
            , ""
            ]
          )
      Host.writeFileUtf8 (projDir <> "/k8s/deployment.yaml") deployment
      Host.writeFileUtf8 (projDir <> "/k8s/sidecars-pod.yaml") sidecarsPod
      log ("Emitted " <> projDir <> "/k8s/deployment.yaml and " <> projDir <> "/k8s/sidecars-pod.yaml")
      pure 0

-- | Inspect toolchain binaries, system runtimes, and stdlib cache availability.
runDoctor :: Effect Int
runDoctor = do
  tools <- resolveToolPaths
  log "octopurs doctor"
  log ("  Install mode:    " <> (if tools.isStandalone then "standalone bundle" else "dev checkout"))
  log ("  OCTOPURS_HOME:   " <> tools.octoHome)
  if not tools.isStandalone then
    log ("  OCTOPURS_HTDOCS: " <> tools.htdocs)
  else pure unit
  log ("  Spago stdlib:    " <> tools.spagoCache)
  log ("  Cache dir:       " <> tools.stdlibCacheDir)
  okLib <- checkBin "octo-lib" (tools.octoHome <> "/lib/src/Octo.purs")
  okStdlib <- checkBin "spago-stdlib" (tools.spagoCache <> "/maybe-6.0.0/src/Data/Maybe.purs")
  log "  Backends:"
  okGo <- checkBin "gopurs" tools.gopursBin
  okRs <- checkBin "purust" tools.purustBin
  okJs <- checkBin "purjs" tools.purjsBin
  okPhp <- checkBin "phpurs" tools.phpursBin
  _ <- checkBin "purwgsl" tools.purwgslBin
  log "  System runtimes:"
  _ <- checkSys "go" [ "version" ]
  _ <- checkSys "cargo" [ "--version" ]
  _ <- checkSys "node" [ "--version" ]
  _ <- checkSys "php" [ "-v" ]
  if okLib && okStdlib && (okGo || okRs || okJs || okPhp) then do
    log "Doctor status: OK"
    pure 0
  else do
    MuHost.printErrLine "Doctor status: incomplete toolchain (install a release bundle or set OCTOPURS_BIN_DIR / OCTOPURS_HTDOCS)"
    pure 1
  where
  checkBin label p = do
    exists <- Host.fileExists p
    if exists then do
      log ("    [ok]      " <> label <> " -> " <> p)
      pure true
    else do
      log ("    [missing] " <> label <> " (" <> p <> ")")
      pure false

  checkSys name vArgs = do
    found <- Host.lookPath name
    if found == "" then do
      log ("    [missing] " <> name <> " (not on PATH)")
      pure false
    else do
      res <- Host.runCommand found vArgs "."
      let firstLine = case Array.index (String.split (Pattern "\n") (String.trim res.stdout)) 0 of
            Just s -> s
            Nothing -> ""
      log ("    [ok]      " <> name <> " -> " <> found <> (if firstLine /= "" then " (" <> firstLine <> ")" else ""))
      pure true
