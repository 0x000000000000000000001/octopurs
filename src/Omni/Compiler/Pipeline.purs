-- | End-to-end compilation and supervision pipeline for omnipurs.
-- |
-- | 1. Runs embedded `mu` ONCE in memory on the unified PureScript codebase.
-- | 2. Runs `Omni.Split` + `Omni.CodecGen` on the typed `Mu.CoreFn.Module` IR.
-- | 3. Emits sliced TAST `corefn.json` per active runtime target.
-- | 4. Compiles Go (`gopurs`), JS (`purjs`), Rust (`purust`), and PHP (`phpurs`) in parallel.
-- | 5. Supervises all runtimes over Unix Domain Sockets (`unix://`) in topological order.
module Omni.Compiler.Pipeline
  ( ProjectConfig
  , BuildOptions
  , loadConfig
  , runInspect
  , runBuild
  , runApp
  , runHealthcheck
  , runInit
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
  , phpMaxRequests :: Int
  }

type BuildOptions =
  { projectDir :: String
  , devMode :: Boolean
  , traceOverride :: Maybe Boolean
  , quiet :: Boolean
  }

defaultConfig :: ProjectConfig
defaultConfig =
  { entryModule: [ "Main" ]
  , entryTarget: TargetGo
  , trace: true
  , phpMaxRequests: 500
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
          "php_max_requests" -> case parseSimpleInt v of
            Just n -> cfg { phpMaxRequests = n }
            Nothing -> cfg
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

collectSourceGlobs :: ToolPaths -> String -> Array String
collectSourceGlobs tools projectDir =
  [ projectDir <> "/src/**/*.purs"
  , tools.omniHome <> "/lib/src/**/*.purs"
  ]
    <> map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
    <> map (\p -> tools.htdocs <> "/gopurs/gopurs-" <> p <> "/src/**/*.purs") ffiStdlibPkgs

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
  let globs = collectSourceGlobs tools projectDir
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
      TargetRust -> tools.htdocs <> "/purust/purust-"
      TargetPHP -> tools.htdocs <> "/phpurs/phpurs-"
  in
    map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
      <> map (\p -> ffiDirPrefix <> p <> "/src/**/*.purs") ffiStdlibPkgs

ensureTargetStdlibCache :: ToolPaths -> String -> Target -> Effect (Either String String)
ensureTargetStdlibCache tools _ target = case target of
  TargetGo -> pure (Right "")
  TargetJS -> pure (Right "")
  _ -> do
    -- Share compiled target-native stdlib CoreFn globally across all projects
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
      -- Diff-aware incremental write: keep backend build caches (purust_output, .go cache, etc.)
      -- warm by only overwriting corefn.json files whose content actually changed.
      let
        writeOne m = do
          let modKey = intercalate "." m.moduleName
          let destPath = coreDir <> "/" <> modKey <> "/corefn.json"
          if stdlibDir /= "" && isStdlibMod m.moduleName then do
            let cachedPath = stdlibDir <> "/" <> modKey <> "/corefn.json"
            exists <- Host.fileExists cachedPath
            if exists then do
              raw <- Host.readFileUtf8 cachedPath
              void (Host.writeFileIfChanged destPath raw)
            else
              void (Host.writeFileIfChanged destPath (FastToJson.moduleToJson m))
          else
            void (Host.writeFileIfChanged destPath (FastToJson.moduleToJson m))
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
            let sockDir = projDir <> "/.omnipurs/run"
            let workers = buildWorkerSpecs projDir binDir sockDir cfg sr
            pure (Right { split: sr, config: cfg, workers })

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
buildWorkerSpecs projDir binDir sockDir cfg sr =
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
        sockPath = sockDir <> "/" <> targetName t <> ".sock"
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
            , poolSize: 1
            , maxRequests: cfg.phpMaxRequests
            }
      in Just spec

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
      let sockDir = projDir <> "/.omnipurs/run"
      let
        traceOn = case opts.traceOverride of
          Just b -> b
          Nothing -> built.config.trace
      let
        addrEnvs = Array.mapMaybe
          (\w ->
            if w.listenSock /= "" then
              Just { key: "OMNI_ADDR_" <> targetEnvSuffixFromStr w.target, value: "unix://" <> w.listenSock }
            else Nothing
          )
          built.workers
      let
        sharedEnv =
          [ { key: "OMNI_SCHEMA_HASH", value: built.split.schemaHash }
          , { key: "OMNI_TRACE", value: if traceOn then "1" else "0" }
          ]
            <> addrEnvs
      if not opts.quiet then
        MuHost.printErrLine ("[omnipurs] starting runtimes in order: " <> intercalate " -> " (map _.target built.workers))
      else pure unit
      Host.supervise sockDir sharedEnv built.workers

targetEnvSuffixFromStr :: String -> String
targetEnvSuffixFromStr s = case parseTarget s of
  Just t -> targetEnvSuffix t
  Nothing -> String.toUpper s

-- | Probe a running omnipurs worker over unix:// or tcp:// via op_id = 0 ping.
runHealthcheck :: String -> String -> Effect Int
runHealthcheck uri schemaHash = do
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
