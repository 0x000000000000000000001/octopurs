-- | End-to-end compilation, Mode A deployment codegen, and PID 1 supervision pipeline for omnipurs.
-- |
-- | 1. Runs embedded `mu` ONCE in memory on the unified PureScript codebase (with Spago discovery).
-- | 2. Runs `Omni.Split` + `Omni.CodecGen` on the typed `Mu.CoreFn.Module` IR.
-- | 3. Emits diff-aware TAST `corefn.json` per active runtime target.
-- | 4. Compiles Go (`gopurs`), JS (`purjs`), Rust (`purust`), and PHP (`phpurs`) in parallel.
-- | 5. Writes `.omnipurs/build-manifest.json` and supervises runtimes (UDS / TCP / PHP pool / /healthz).
module Omni.Compiler.Pipeline
  ( ProjectConfig
  , BuildOptions
  , loadConfig
  , runInspect
  , runBuild
  , runApp
  , runServe
  , runHealthcheck
  , runInit
  , runEmitDocker
  , runEmitK8s
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..))
import Data.String as String
import Effect (Effect)
import Effect.Console (log)
import Mu.Api as MuApi
import Mu.CoreFn.Types (ModuleName)
import Mu.Diagnostic (formatDiagnosticText)
import Mu.FFI.Host as MuHost
import Mu.Host.Default as MuDefault
import Mu.Host.Default.ToJson as FastToJson
import Omni.Compiler.Host as Host
import Omni.Compiler.Split (SplitResult, TargetSlice, formatInspectReport, splitModules)
import Omni.Compiler.Target (Target(..), parseTarget, targetEnvSuffix, targetName)

type ProjectConfig =
  { entryModule :: ModuleName
  , entryTarget :: Target
  , trace :: Boolean
  , phpPoolSize :: Int
  , phpMaxRequests :: Int
  , healthzAddr :: String
  , httpAddr :: String
  }

type BuildOptions =
  { projectDir :: String
  , devMode :: Boolean
  , traceOverride :: Maybe Boolean
  , healthzOverride :: String
  , quiet :: Boolean
  }

defaultConfig :: ProjectConfig
defaultConfig =
  { entryModule: [ "Main" ]
  , entryTarget: TargetGo
  , trace: true
  , phpPoolSize: 1
  , phpMaxRequests: 500
  , healthzAddr: ""
  , httpAddr: "127.0.0.1:8080"
  }

loadConfig :: String -> Effect ProjectConfig
loadConfig projectDir = do
  let cfgPath = projectDir <> "/omnipurs.toml"
  exists <- Host.fileExists cfgPath
  if not exists then pure defaultConfig
  else do
    raw <- Host.readFileUtf8 cfgPath
    pure (parseSimpleToml raw defaultConfig)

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
          "target" -> case parseTarget v of
            Just t -> cfg { entryTarget = t }
            Nothing -> cfg
          "trace" -> cfg { trace = v == "true" || v == "1" }
          "php_pool_size" -> case parseSimpleInt v of
            Just n | n >= 1 -> cfg { phpPoolSize = n }
            _ -> cfg
          "php_max_requests" -> case parseSimpleInt v of
            Just n -> cfg { phpMaxRequests = n }
            Nothing -> cfg
          "healthz_addr" -> cfg { healthzAddr = v }
          "http_addr" -> cfg { httpAddr = v }
          _ -> cfg
      _ -> cfg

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
  { omniHome :: String
  , htdocs :: String
  , spagoCache :: String
  , gopursBin :: String
  , purjsBin :: String
  , purustBin :: String
  , phpursBin :: String
  }

resolveBackendBin :: String -> String -> Effect String
resolveBackendBin name fallbackPath = do
  found <- Host.lookPath name
  if found /= "" then pure found
  else pure fallbackPath

resolveToolPaths :: Effect ToolPaths
resolveToolPaths = do
  omniEnv <- Host.getEnv "OMNIPURS_HOME"
  let omniHome = if omniEnv /= "" then omniEnv else "/Users/0x1/Documents/htdocs/omnipurs"
  htdocsEnv <- Host.getEnv "OMNIPURS_HTDOCS"
  let htdocs = if htdocsEnv /= "" then htdocsEnv else "/Users/0x1/Documents/htdocs"
  gopursBin <- resolveBackendBin "gopurs" (htdocs <> "/gopurs/gopurs/bin/gopurs")
  purjsBin <- resolveBackendBin "purjs" (htdocs <> "/purjs/bin/purjs")
  purustBin <- resolveBackendBin "purust" (htdocs <> "/purust/purust/bin/purust")
  phpursBin <- resolveBackendBin "phpurs" (htdocs <> "/phpurs/phpurs/bin/phpurs")
  pure
    { omniHome
    , htdocs
    , spagoCache: htdocs <> "/gopurs/gopurs/.spago/p"
    , gopursBin
    , purjsBin
    , purustBin
    , phpursBin
    }

resolveRunDir :: Effect String
resolveRunDir = do
  envDir <- Host.getEnv "OMNI_RUN_DIR"
  if envDir /= "" then pure envDir
  else pure "/tmp/omnipurs"

pureStdlibPkgs :: Array String
pureStdlibPkgs =
  [ "bifunctors-6.1.0"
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
  ]

isCoveredStdlibGlob :: String -> Boolean
isCoveredStdlibGlob g =
  let
    allCovered = map stripVer pureStdlibPkgs <> ffiStdlibPkgs
  in
    Array.any (\pkg -> String.contains (Pattern ("/" <> pkg <> "-")) g || String.contains (Pattern ("/" <> pkg <> "/src/")) g) allCovered
  where
  stripVer s = case String.lastIndexOf (Pattern "-") s of
    Just idx -> String.take idx s
    Nothing -> s

collectSourceGlobs :: ToolPaths -> String -> Effect (Array String)
collectSourceGlobs tools projectDir = do
  spagoGlobs <- Host.discoverSpagoGlobs projectDir
  let extraUserGlobs = Array.filter (not <<< isCoveredStdlibGlob) spagoGlobs
  pure
    ( [ projectDir <> "/src/**/*.purs"
      , tools.omniHome <> "/lib/src/**/*.purs"
      ]
        <> extraUserGlobs
        <> map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
        <> map (\p -> tools.htdocs <> "/gopurs/gopurs-" <> p <> "/src/**/*.purs") ffiStdlibPkgs
    )

compileAndSplit :: ToolPaths -> ProjectConfig -> String -> Effect (Either String SplitResult)
compileAndSplit tools cfg projectDir = do
  let outDir = projectDir <> "/.omnipurs/mu-out"
  let
    muOpts =
      (MuApi.defaultCompileOptions outDir)
        { emitCoreFnJson = false
        , skipSourceUsage = true
        , expandGlobs = true
        , forceAll = true
        , quiet = true
        }
  globs <- collectSourceGlobs tools projectDir
  res <- MuDefault.compileFiles muOpts globs
  case res of
    Left diags ->
      pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
    Right cr -> do
      let coreMods = map _.coreModule cr.compiled
      pure (splitModules cfg.entryTarget cfg.entryModule coreMods)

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
  _ -> false

targetStdlibGlobs :: ToolPaths -> Target -> Array String
targetStdlibGlobs tools target =
  let
    ffiDirPrefix = case target of
      TargetGo -> tools.htdocs <> "/gopurs/gopurs-"
      TargetJS -> tools.htdocs <> "/gopurs/gopurs-"
      TargetBrowser -> tools.htdocs <> "/gopurs/gopurs-"
      TargetRust -> tools.htdocs <> "/purust/purust-"
      TargetPHP -> tools.htdocs <> "/phpurs/phpurs-"
  in
    map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
      <> map (\p -> ffiDirPrefix <> p <> "/src/**/*.purs") ffiStdlibPkgs

ensureTargetStdlibCache :: ToolPaths -> String -> Target -> Effect (Either String String)
ensureTargetStdlibCache tools _ target = case target of
  TargetGo -> pure (Right "")
  TargetJS -> pure (Right "")
  TargetBrowser -> pure (Right "")
  _ -> do
    let stdlibDir = tools.omniHome <> "/.omnipurs-cache/stdlib-corefn/" <> targetName target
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
      let coreDir = projectDir <> "/.omnipurs/corefn/" <> targetName slice.target
      let
        writeOne m = do
          let modKey = intercalate "." m.moduleName
          let destPath = coreDir <> "/" <> modKey <> "/corefn.json"
          -- For TargetBrowser, swap Omni.Runtime's FFI path to the zero-Node browser fetch/WS shim!
          let
            mFinal =
              if slice.target == TargetBrowser && m.moduleName == [ "Omni", "Runtime" ] then
                m { modulePath = tools.omniHome <> "/lib/browser-ffi/Omni/Runtime.purs" }
              else m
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
  cfg <- loadConfig projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right sr -> do
      log (formatInspectReport sr)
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
      <> "  \"workers\": [\n"
      <> intercalate ",\n" (map encWorker workers) <> "\n"
      <> "  ]\n"
      <> "}\n"

buildTargets :: BuildOptions -> Effect (Either String BuiltArtifacts)
buildTargets opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadConfig projDir
  splitRes <- compileAndSplit tools cfg projDir
  case splitRes of
    Left err -> pure (Left err)
    Right sr -> do
      if not opts.quiet then
        MuHost.printErrLine ("[omnipurs] mu + Omni.Split OK (" <> show (Array.length sr.endpoints) <> " endpoints, " <> show (Array.length sr.slices) <> " runtimes, schema=" <> String.take 12 sr.schemaHash <> ")")
      else pure unit

      let binDir = projDir <> "/.omnipurs/bin"
      cmdsRes <- buildCommandsForSlices tools projDir binDir opts.devMode sr.slices
      case cmdsRes of
        Left err -> pure (Left err)
        Right buildCmds -> do
          if not opts.quiet then
            MuHost.printErrLine ("[omnipurs] compiling " <> intercalate ", " (map _.name buildCmds) <> " in parallel...")
          else pure unit

          parResults <- Host.runCommandsParallel buildCmds
          let failures = Array.filter (\r -> r.code /= 0) parResults
          if not (Array.null failures) then do
            let
              errText = intercalate "\n\n"
                (map (\r -> "[" <> r.name <> " build failed (exit " <> show r.code <> ")]:\n" <> r.stdout <> "\n" <> r.stderr) failures)
            pure (Left errText)
          else do
            -- If TargetBrowser is present, stage browser.bundle.mjs + index.html in .omnipurs/public/
            stageBrowserPublicAssets projDir sr
            runDir <- resolveRunDir
            let workers = buildWorkerSpecs projDir binDir runDir cfg sr
            let manifestJson = encodeBuildManifestJson cfg sr workers
            Host.writeFileUtf8 (projDir <> "/.omnipurs/build-manifest.json") manifestJson
            pure (Right { split: sr, config: cfg, workers })

stageBrowserPublicAssets :: String -> SplitResult -> Effect Unit
stageBrowserPublicAssets projDir sr =
  case Array.find (\sl -> sl.target == TargetBrowser) sr.slices of
    Nothing -> pure unit
    Just bsl -> do
      let entryStr = intercalate "." bsl.entryModule
      let bundleSrc = projDir <> "/.omnipurs/corefn/browser/" <> entryStr <> "/main.bundle.mjs"
      let pubDir = projDir <> "/.omnipurs/public"
      hasBundle <- Host.fileExists bundleSrc
      if hasBundle then do
        rawBundle <- Host.readFileUtf8 bundleSrc
        -- Inject schema hash at top of browser bundle so zero-config fetch/WS handshakes match!
        let prelude = "globalThis.__OMNI_SCHEMA_HASH = \"" <> sr.schemaHash <> "\";\n"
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
          , "<html><head><meta charset=\"utf-8\"><title>omnipurs app</title></head>"
          , "<body><div id=\"app\"></div><script type=\"module\" src=\"/browser.bundle.mjs\"></script></body></html>"
          ])

buildCommandsForSlices
  :: ToolPaths
  -> String
  -> String
  -> Boolean
  -> Array TargetSlice
  -> Effect (Either String (Array { name :: String, cmd :: String, args :: Array String, workDir :: String }))
buildCommandsForSlices tools projDir binDir devMode slices = go 0 []
  where
  n = Array.length slices
  profileFlag = if devMode then "--dev" else "--release"
  go i acc
    | i >= n = pure (Right acc)
    | otherwise = case Array.index slices i of
        Nothing -> pure (Right acc)
        Just sl -> do
          coreDirRes <- emitSliceCoreFn tools projDir sl
          case coreDirRes of
            Left err -> pure (Left err)
            Right coreDir -> do
              let entryStr = intercalate "." sl.entryModule
              let
                cmdSpec = case sl.target of
                  TargetGo ->
                    { name: "go"
                    , cmd: tools.gopursBin
                    , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir, "-o", binDir <> "/omni-go" ]
                    , workDir: projDir
                    }
                  TargetJS ->
                    { name: "js"
                    , cmd: tools.purjsBin
                    , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ]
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
                    , args: [ "--from-corefn", profileFlag, "--no-gpu", "--no-auto-par", "--main", entryStr, "--output", coreDir, "-o", binDir <> "/omni-rust" ]
                    , workDir: projDir
                    }
                  TargetPHP ->
                    { name: "php"
                    , cmd: tools.phpursBin
                    , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ]
                    , workDir: projDir
                    }
              go (i + 1) (Array.snoc acc cmdSpec)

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
        coreDir = projDir <> "/.omnipurs/corefn/" <> targetName t
        sockPath = runDir <> "/" <> targetName t <> ".sock"
        listenSock = if sl.isOrchestrator && Array.null sl.endpoints then "" else sockPath
        spec = case t of
          TargetGo ->
            { target: "go"
            , command: binDir <> "/omni-go"
            , args: []
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            }
          TargetJS ->
            { target: "js"
            , command: "node"
            , args: [ coreDir <> "/" <> entryStr <> "/main.bundle.mjs" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            }
          TargetRust ->
            { target: "rust"
            , command: binDir <> "/omni-rust"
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
      in if t == TargetBrowser then Nothing else Just spec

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
  res <- buildTargets opts
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right built -> do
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
              Just { key: "OMNI_ADDR_" <> targetEnvSuffixFromStr w.target, value: "unix://" <> w.listenSock }
            else Nothing
          )
          built.workers
      envHttpAddr <- Host.getEnv "OMNI_HTTP_ADDR"
      let effectiveHttpAddr = if envHttpAddr /= "" then envHttpAddr else built.config.httpAddr
      let
        sharedEnv =
          [ { key: "OMNI_SCHEMA_HASH", value: built.split.schemaHash }
          , { key: "OMNI_TRACE", value: if traceOn then "1" else "0" }
          , { key: "OMNI_HTTP_ADDR", value: effectiveHttpAddr }
          , { key: "OMNI_STATIC_DIR", value: projDir <> "/.omnipurs/public" }
          ]
            <> addrEnvs
      if not opts.quiet then
        MuHost.printErrLine ("[omnipurs] starting runtimes in order: " <> intercalate " -> " (map _.target built.workers))
      else pure unit
      Host.supervise runDir healthz sharedEnv built.workers

runServe :: BuildOptions -> Effect Int
runServe opts = do
  projDir <- Host.realPath opts.projectDir
  runDir <- resolveRunDir
  Host.serveBuiltManifest projDir runDir opts.healthzOverride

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
    envHash <- Host.getEnv "OMNI_SCHEMA_HASH"
    let effectiveHash = if schemaHash /= "" then schemaHash else envHash
    res <- Host.pingEndpoint uri effectiveHash
    if res.ok && res.message == "pong" then do
      log ("ok (" <> uri <> " -> pong)")
      pure 0
    else do
      MuHost.printErrLine ("healthcheck failed for " <> uri <> ": " <> res.message)
      pure 1

-- | Scaffold a runnable multi-tier starter project.
runInit :: String -> Effect Int
runInit dir = do
  targetDir <- Host.realPath dir
  let tomlPath = targetDir <> "/omnipurs.toml"
  let mainPath = targetDir <> "/src/Main.purs"
  exists <- Host.fileExists mainPath
  if exists then do
    MuHost.printErrLine ("Refusing to overwrite existing " <> mainPath)
    pure 1
  else do
    Host.writeFileUtf8 tomlPath (intercalate "\n"
      [ "entry = \"Main\""
      , "target = \"go\""
      , "trace = true"
      , "php_pool_size = 1"
      , "php_max_requests = 500"
      , ""
      ])
    Host.writeFileUtf8 mainPath (intercalate "\n"
      [ "module Main where"
      , ""
      , "import Prelude"
      , "import Effect (Effect)"
      , "import Effect.Console (log)"
      , "import Omni (Go, JS, PHP, Rust, callOn, liftOnEffect, runMain)"
      , ""
      , "main :: Effect Unit"
      , "main = runMain do"
      , "  fromRust <- callOn @Rust (pure (21 * 2))"
      , "  fromJs   <- callOn @JS   (pure (\"js got \" <> show fromRust))"
      , "  fromPhp  <- callOn @PHP  (pure (\"php wraps [\" <> fromJs <> \"]\"))"
      , "  liftOnEffect (log (\"[go] \" <> fromPhp))"
      , ""
      ])
    log ("Initialized omnipurs project in " <> targetDir)
    log ("Run: omnipurs run " <> dir)
    pure 0

-- | Emit Mode A multi-stage Dockerfile + docker-compose.yml (Swarm / Portainer ready)
-- | tailored strictly to the runtimes present in the static Omni.Split graph.
runEmitDocker :: BuildOptions -> Effect Int
runEmitDocker opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadConfig projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right sr -> do
      let targets = map _.target sr.slices
      let hasJS = Array.elem TargetJS targets
      let hasBrowser = Array.elem TargetBrowser targets
      let hasPHP = Array.elem TargetPHP targets
      let hasRust = Array.elem TargetRust targets
      let hasGo = Array.elem TargetGo targets
      let
        aptPkgs =
          [ "ca-certificates" ]
            <> (if hasPHP then [ "php-cli" ] else [])
            <> (if hasJS then [ "nodejs" ] else [])
      let
        copyLines =
          [ "COPY --from=builder /src/.omnipurs/build-manifest.json /app/.omnipurs/build-manifest.json" ]
            <> (if hasGo then [ "COPY --from=builder /src/.omnipurs/bin/omni-go /app/.omnipurs/bin/omni-go" ] else [])
            <> (if hasRust then [ "COPY --from=builder /src/.omnipurs/bin/omni-rust /app/.omnipurs/bin/omni-rust" ] else [])
            <> (if hasJS then [ "COPY --from=builder /src/.omnipurs/corefn/js /app/.omnipurs/corefn/js" ] else [])
            <> (if hasPHP then [ "COPY --from=builder /src/.omnipurs/corefn/php /app/.omnipurs/corefn/php" ] else [])
            <> (if hasBrowser then [ "COPY --from=builder /src/.omnipurs/public /app/.omnipurs/public" ] else [])
      let
        dockerfile = intercalate "\n"
          ( [ "# Generated by `omnipurs emit docker` (Mode A: single OCI container, PID 1 UDS supervisor)"
            , "# Active runtimes in graph: " <> intercalate ", " (map targetName sr.startOrder)
            , "# Schema hash: " <> sr.schemaHash
            , ""
            , "FROM debian:bookworm-slim AS builder"
            , "WORKDIR /src"
            , "COPY . /src"
            , "# Requires prebuilt omnipurs + active backends in builder stage or CI cache"
            , "RUN omnipurs build /src --release"
            , ""
            , "FROM debian:bookworm-slim AS runtime"
            , "RUN apt-get update && apt-get install -y --no-install-recommends " <> intercalate " " aptPkgs <> " \\"
            , " && rm -rf /var/lib/apt/lists/* \\"
            , " && useradd -r -u 10001 -m omni"
            , "WORKDIR /app"
            , "COPY --from=builder /usr/local/bin/omnipurs /usr/local/bin/omnipurs"
            ]
              <> copyLines
              <>
            [ "ENV OMNI_RUN_DIR=/tmp/omnipurs \\"
            , "    OMNI_HEALTHZ_ADDR=:8081 \\"
            , "    OMNI_TRACE=0"
            , "USER omni"
            , "EXPOSE 8080 8081"
            , "HEALTHCHECK --interval=10s --timeout=3s --start-period=5s --retries=3 \\"
            , "  CMD [\"/usr/local/bin/omnipurs\", \"healthcheck\"]"
            , "ENTRYPOINT [\"/usr/local/bin/omnipurs\", \"serve\", \"/app\"]"
            , ""
            ]
          )
      let
        compose = intercalate "\n"
          [ "# Generated by `omnipurs emit docker` (Docker Swarm / Portainer compatible Mode A stack)"
          , "services:"
          , "  app:"
          , "    build: ."
          , "    read_only: true"
          , "    tmpfs:"
          , "      - /tmp/omnipurs:uid=10001,gid=10001,mode=0700"
          , "    environment:"
          , "      OMNI_RUN_DIR: /tmp/omnipurs"
          , "      OMNI_HEALTHZ_ADDR: \":8081\""
          , "      OMNI_TRACE: \"0\""
          , "    ports:"
          , "      - \"8080:8080\""
          , "      - \"8081:8081\""
          , "    healthcheck:"
          , "      test: [\"CMD\", \"/usr/local/bin/omnipurs\", \"healthcheck\"]"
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
      log ("Emitted " <> projDir <> "/Dockerfile and " <> projDir <> "/docker-compose.yml (Mode A, runtimes: " <> intercalate ", " (map targetName sr.startOrder) <> ")")
      pure 0

-- | Emit Kubernetes manifests: Mode A Deployment + Service AND bonus multi-container emptyDir sidecar Pod.
runEmitK8s :: BuildOptions -> Effect Int
runEmitK8s opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadConfig projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right sr -> do
      let
        deployment = intercalate "\n"
          [ "# Generated by `omnipurs emit k8s` (Mode A Deployment + Service)"
          , "# Active runtimes: " <> intercalate ", " (map targetName sr.startOrder)
          , "# Schema hash: " <> sr.schemaHash
          , "apiVersion: apps/v1"
          , "kind: Deployment"
          , "metadata:"
          , "  name: omnipurs-app"
          , "spec:"
          , "  replicas: 2"
          , "  selector:"
          , "    matchLabels:"
          , "      app: omnipurs-app"
          , "  template:"
          , "    metadata:"
          , "      labels:"
          , "        app: omnipurs-app"
          , "    spec:"
          , "      securityContext:"
          , "        runAsNonRoot: true"
          , "        runAsUser: 10001"
          , "      containers:"
          , "        - name: app"
          , "          image: omnipurs-app:latest"
          , "          env:"
          , "            - name: OMNI_RUN_DIR"
          , "              value: /tmp/omnipurs"
          , "            - name: OMNI_HEALTHZ_ADDR"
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
          , "            - name: omni-uds"
          , "              mountPath: /tmp/omnipurs"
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
          , "        - name: omni-uds"
          , "          emptyDir:"
          , "            medium: Memory"
          , "---"
          , "apiVersion: v1"
          , "kind: Service"
          , "metadata:"
          , "  name: omnipurs-app"
          , "spec:"
          , "  selector:"
          , "    app: omnipurs-app"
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
              else [ "        - name: OMNI_LISTEN", "          value: unix:///tmp/omnipurs/" <> tn <> ".sock" ]
            peerEnvs = Array.concatMap
              (\pt ->
                if pt == sr.entryTarget || pt == t then []
                else [ "        - name: OMNI_ADDR_" <> targetEnvSuffix pt, "          value: unix:///tmp/omnipurs/" <> targetName pt <> ".sock" ]
              )
              sr.startOrder
          in
            [ "    - name: omni-" <> tn
            , "      image: omnipurs-app:latest"
            , "      env:"
            , "        - name: OMNI_SELF"
            , "          value: " <> tn
            , "        - name: OMNI_SCHEMA_HASH"
            , "          value: \"" <> sr.schemaHash <> "\""
            ]
              <> listenLines
              <> peerEnvs
              <>
            [ "      volumeMounts:"
            , "        - name: omni-uds"
            , "          mountPath: /tmp/omnipurs"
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
            , "  name: omnipurs-sidecars"
            , "spec:"
            , "  containers:"
            ]
              <> Array.concatMap sidecarContainer (Array.filter (_ /= TargetBrowser) sr.startOrder)
              <>
            [ "  volumes:"
            , "    - name: omni-uds"
            , "      emptyDir:"
            , "        medium: Memory"
            , ""
            ]
          )
      Host.writeFileUtf8 (projDir <> "/k8s/deployment.yaml") deployment
      Host.writeFileUtf8 (projDir <> "/k8s/sidecars-pod.yaml") sidecarsPod
      log ("Emitted " <> projDir <> "/k8s/deployment.yaml and " <> projDir <> "/k8s/sidecars-pod.yaml")
      pure 0
