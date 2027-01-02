-- | End-to-end compilation, container deployment codegen, and PID 1 supervision pipeline for octopurs.
-- |
-- | 1. Runs embedded `mu` ONCE in memory on the unified PureScript codebase (with Spago discovery).
-- | 2. Runs `Octo.Split` + `Octo.CodecGen` on the typed `Mu.CoreFn.Module` IR.
-- | 3. Emits diff-aware TAST `corefn.json` per active runtime target.
-- | 4. Compiles Go (`gopurs`), JS (`purjs`), Rust (`purust`), and PHP (`phpurs`) in parallel.
-- | 5. Writes `.octopurs/build-manifest.json` and supervises runtimes (UDS / TCP / PHP pool / /healthz).
module Octo.Compiler.Pipeline
  ( ProjectConfig
  , NamedEntrySpec
  , EntryGroupSpec
  , WgslKernelSpec
  , BuildOptions
  , loadConfig
  , runInspect
  , runMigrate
  , runLint
  , runBuild
  , runApp
  , runDev
  , runServe
  , runTest
  , runHealthcheck
  , runDoctor
  , runInit
  , runFetch
  , runEmitDocker
  , runEmitK8s
  , runDaemon
  , runPackCheck
  ) where

import Prelude

import Control.Monad.ST.Global as STGlobal
import Data.Array as Array
import Data.Array.ST as ArrayST
import Data.Either (Either(..))
import Data.Foldable (foldl, intercalate)
import Data.List (List(..))
import Data.List as List
import Data.Map as Map
import Data.Maybe (Maybe(..))
import Data.Set as Set
import Data.String (Pattern(..))
import Data.String as String
import Data.Traversable (traverse)
import Data.Tuple (Tuple(..))
import Effect (Effect, forE)
import Effect.Console (log)
import Effect.Ref as Ref
import Mu.Api as MuApi
import Mu.CoreFn.Types (Ann, Bind(..), Binder(..), CaseAlternative(..), ClassDecl, CoreFnType(..), DataDecl, Expr(..), Literal(..), Module, ModuleName, Qualified(..))
import Mu.Diagnostic (formatDiagnosticText)
import Mu.FFI.Host as MuHost
import Mu.Host.Default as MuDefault
import Mu.Host.Default.ToJson as FastToJson
import Octo.Compiler.CodecGen (buildTypeRegistry)
import Octo.Compiler.CoreFnPack as CoreFnPack
import Octo.Compiler.Host as Host
import Octo.Compiler.PurlogAnalysis
  ( analyzeMigration
  , analyzeSecurityAndPerfLint
  , formatLintJson
  , formatLintReport
  , formatMigrateJson
  , formatMigrateReport
  )
import Octo.Compiler.Split (Capture(..), SplitResult, TargetSlice, formatInspectReport, moduleImportsOcto, rewriteSingleModuleIncremental, splitModulesFullFast, splitModulesSingleTarget)
import Octo.Compiler.Target (Target(..), canServePublicGateway, parseTarget, publicGatewayWhitelistLabel, targetEnvSuffix, targetName)

type WgslKernelSpec =
  { mod :: String
  , fn :: String
  }

type NamedEntrySpec =
  { name :: String
  , entryModule :: ModuleName
  }

type EntryGroupSpec =
  { name :: String
  , members :: Array String
  }

type ProjectConfig =
  { entryModule :: ModuleName
  , entries :: Array NamedEntrySpec
  , entryTargets :: Map.Map String String
  , entryGroups :: Array EntryGroupSpec
  , entryNameError :: String
  , buildDir :: String
  , entryTarget :: Target
  , entryIsServer :: Boolean
  , serverTarget :: Target
  , serverTargetRaw :: String
  , singleTarget :: Maybe Target
  , singleTargetRaw :: String
  , trace :: Boolean
  , shutdownGraceMs :: Int
  , phpPoolSize :: Int
  , phpMaxRequests :: Int
  , phpMaxMemoryMb :: Int
  , pythonPoolSize :: Int
  , pythonMaxRequests :: Int
  , pythonMaxMemoryMb :: Int
  , rubyPoolSize :: Int
  , rubyMaxRequests :: Int
  , rubyMaxMemoryMb :: Int
  , jsPoolSize :: Int
  , jsMaxRequests :: Int
  , jsMaxMemoryMb :: Int
  , healthzAddr :: String
  , httpAddr :: String
  , cliDaemonTtl :: String
  , startup :: String
  , pushBroker :: String
  , wgslKernels :: Array WgslKernelSpec
  , extraSources :: Array String
  , overlayDirs :: Array String
  , jsMode :: String
  , libMode :: Boolean
  , libName :: String
  , libOutDir :: String
  , libStackMb :: Int
  , browserOut :: String
  , browserStatic :: Array String
  , daemon :: Boolean
  , corefnPack :: Boolean
  , goModPath :: String
  , cargoTomlPath :: String
  , packageJsonPath :: String
  , nodeModulesPath :: String
  , composerJsonPath :: String
  , phpAutoloadPath :: String
  , rebarConfigPath :: String
  , pyprojectTomlPath :: String
  , requirementsTxtPath :: String
  , javaClasspath :: Array String
  , sharpPackagesPropsPath :: String
  , gemfilePath :: String
  }

type BuildOptions =
  { projectDir :: String
  , devMode :: Boolean
  , distMode :: Boolean
  , cliMode :: Boolean
  , libMode :: Boolean
  , libName :: String
  , libStackMbOverride :: Maybe Int
  , browserOutOverride :: String
  , watchMode :: Boolean
  , startupOverride :: String
  , outPath :: String
  , passArgs :: Array String
  , mainOverride :: String
  , entryNameOverride :: String
  , entriesOverride :: Array String
  , allEntries :: Boolean
  , buildDirOverride :: String
  , targetOverride :: String
  , singleTargetOverride :: String
  , serverOverride :: String
  , extraSourcesOverride :: Array String
  , shutdownGraceMsOverride :: Maybe Int
  , traceOverride :: Maybe Boolean
  , healthzOverride :: String
  , daemonOverride :: Maybe Boolean
  , corefnPackOverride :: Maybe Boolean
  , quiet :: Boolean
  }

defaultConfig :: ProjectConfig
defaultConfig =
  { entryModule: [ "Main" ]
  , entries: []
  , entryTargets: Map.empty
  , entryGroups: []
  , entryNameError: ""
  , buildDir: ""
  , entryTarget: TargetGo
  , entryIsServer: false
  , serverTarget: TargetGo
  , serverTargetRaw: ""
  , singleTarget: Nothing
  , singleTargetRaw: ""
  , trace: true
  , shutdownGraceMs: 5000
  , phpPoolSize: 1
  , phpMaxRequests: 500
  , phpMaxMemoryMb: 0
  , pythonPoolSize: 1
  , pythonMaxRequests: 0
  , pythonMaxMemoryMb: 0
  , rubyPoolSize: 1
  , rubyMaxRequests: 0
  , rubyMaxMemoryMb: 0
  , jsPoolSize: 1
  , jsMaxRequests: 0
  , jsMaxMemoryMb: 0
  , healthzAddr: ""
  , httpAddr: "127.0.0.1:8080"
  , cliDaemonTtl: ""
  , startup: ""
  , pushBroker: ""
  , wgslKernels: []
  , extraSources: []
  , overlayDirs: []
  , jsMode: "bundle"
  , libMode: false
  , libName: "octo_lib"
  , libOutDir: ""
  , libStackMb: 0
  , browserOut: ""
  , browserStatic: []
  , daemon: false
  , corefnPack: false
  , goModPath: ""
  , cargoTomlPath: ""
  , packageJsonPath: ""
  , nodeModulesPath: ""
  , composerJsonPath: ""
  , phpAutoloadPath: ""
  , rebarConfigPath: ""
  , pyprojectTomlPath: ""
  , requirementsTxtPath: ""
  , javaClasspath: []
  , sharpPackagesPropsPath: ""
  , gemfilePath: ""
  }

isSingleTargetValid :: Target -> Boolean
isSingleTargetValid = case _ of
  TargetGo -> true
  TargetRust -> true
  TargetJS -> true
  TargetPHP -> true
  TargetErl -> true
  TargetPython -> true
  TargetJava -> true
  TargetDotNet -> true
  TargetRuby -> true
  TargetBrowser -> false
  TargetWGSL -> false

isAutoSingleTarget :: String -> Boolean
isAutoSingleTarget raw =
  let lower = String.toLower (String.trim raw)
  in lower == "" || lower == "auto"

parseSingleTarget :: String -> Maybe Target
parseSingleTarget raw =
  case parseTarget (String.toLower (String.trim raw)) of
    Just t | isSingleTargetValid t -> Just t
    _ -> Nothing

singleTargetKey :: ProjectConfig -> String
singleTargetKey cfg = case cfg.singleTarget of
  Just t -> targetName t
  Nothing -> ""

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
  envEntry <- Host.getEnv "OCTO_ENTRY"
  envBuildDir <- Host.getEnv "OCTO_BUILD_DIR"
  envSingleTarget <- Host.getEnv "OCTO_SINGLE_TARGET"
  envGrace <- Host.getEnv "OCTO_SHUTDOWN_GRACE_MS"
  let
    effectiveEntryName =
      if opts.entryNameOverride /= "" then String.trim opts.entryNameOverride
      else String.trim envEntry
    entryRes =
      if effectiveEntryName == "" then
        { cfg: cfg0, defaultDir: "" }
      else case Array.find (\e -> e.name == effectiveEntryName) cfg0.entries of
        Just found ->
          let
            cfgWithEntry = cfg0 { entryModule = found.entryModule }
            cfgWithTarget = case Map.lookup found.name cfg0.entryTargets of
              Nothing -> cfgWithEntry
              Just rawTarget ->
                let lower = String.toLower (String.trim rawTarget)
                in if lower == "server" then
                  cfgWithEntry { entryIsServer = true, entryTarget = cfgWithEntry.serverTarget }
                else case parseTarget lower of
                  Just t -> cfgWithEntry { entryIsServer = false, entryTarget = t }
                  Nothing ->
                    cfgWithEntry
                      { entryNameError = "invalid target '" <> rawTarget <> "' in [entry_targets] for entry '" <> found.name <> "'" }
          in
            { cfg: cfgWithTarget
            , defaultDir: projectDir <> "/.octopurs/entries/" <> found.name
            }
        Nothing ->
          let
            avail =
              if Array.null cfg0.entries then "(no [entries] defined in octopurs.toml)"
              else "available: " <> intercalate ", " (map _.name cfg0.entries)
          in
            { cfg: cfg0 { entryNameError = "unknown --entry '" <> effectiveEntryName <> "' (" <> avail <> ")" }
            , defaultDir: ""
            }
    cfg0b = entryRes.cfg
    cfg1 =
      if opts.mainOverride /= "" then
        let segs = Array.filter (_ /= "") (String.split (Pattern ".") opts.mainOverride)
        in if Array.null segs then cfg0b else cfg0b { entryModule = segs }
      else cfg0b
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
    rawSingle =
      if opts.singleTargetOverride /= "" then String.trim opts.singleTargetOverride
      else if String.trim envSingleTarget /= "" then String.trim envSingleTarget
      else String.trim cfg3.singleTargetRaw
    cfg3b =
      if isAutoSingleTarget rawSingle then cfg3 { singleTarget = Nothing, singleTargetRaw = "" }
      else case parseSingleTarget rawSingle of
        Just st ->
          cfg3
            { singleTarget = Just st
            , singleTargetRaw = rawSingle
            , entryTarget = st
            , serverTarget = st
            , entryIsServer = false
            }
        Nothing ->
          cfg3 { singleTarget = Nothing, singleTargetRaw = rawSingle }
    cfg4 =
      if Array.null opts.extraSourcesOverride then cfg3b
      else cfg3b { extraSources = cfg3b.extraSources <> opts.extraSourcesOverride }
    effectiveLibMode = opts.libMode || cfg4.libMode
    effectiveLibName =
      if opts.libName /= "" then opts.libName
      else if cfg4.libName /= "" then cfg4.libName
      else "octo_lib"
    effectiveLibStackMb = case opts.libStackMbOverride of
      Just n -> n
      Nothing -> cfg4.libStackMb
    effectiveShutdownGraceMs = case opts.shutdownGraceMsOverride of
      Just n | n > 0 -> n
      _ -> case parseSimpleInt (String.trim envGrace) of
        Just n | n > 0 -> n
        _ -> if cfg4.shutdownGraceMs > 0 then cfg4.shutdownGraceMs else 5000
  effectiveBuildDir <-
    if opts.buildDirOverride /= "" then resolveConfigPath projectDir opts.buildDirOverride
    else if String.trim envBuildDir /= "" then resolveConfigPath projectDir (String.trim envBuildDir)
    else if entryRes.defaultDir /= "" then Host.realPath entryRes.defaultDir
    else if cfg4.buildDir /= "" then resolveConfigPath projectDir cfg4.buildDir
    else pure (projectDir <> "/.octopurs")
  effectiveLibOutDir <-
    if opts.outPath /= "" && effectiveLibMode then Host.realPath opts.outPath
    else if cfg4.libOutDir /= "" then resolveConfigPath projectDir cfg4.libOutDir
    else pure (effectiveBuildDir <> "/lib/rust")
  effectiveBrowserOut <-
    if opts.browserOutOverride /= "" then Host.realPath opts.browserOutOverride
    else if cfg4.browserOut /= "" then resolveConfigPath projectDir cfg4.browserOut
    else pure ""
  effectiveBrowserStatic <- traverse (resolveConfigPath projectDir) cfg4.browserStatic
  envOverlays <- Host.getEnv "OCTOPURS_OVERLAY_DIRS"
  let
    envOverlayList =
      if String.trim envOverlays == "" then []
      else Array.filter (_ /= "") (map String.trim (Array.concatMap (String.split (Pattern ",")) (String.split (Pattern ":") envOverlays)))
  effectiveOverlayDirs <- traverse (resolveConfigPath projectDir) (envOverlayList <> cfg4.overlayDirs)
  goModPath <- resolveConfigPath projectDir cfg4.goModPath
  cargoTomlPath <- resolveConfigPath projectDir cfg4.cargoTomlPath
  packageJsonPath <- resolveConfigPath projectDir cfg4.packageJsonPath
  nodeModulesPath <- resolveConfigPath projectDir cfg4.nodeModulesPath
  composerJsonPath <- resolveConfigPath projectDir cfg4.composerJsonPath
  phpAutoloadPath <- resolveConfigPath projectDir cfg4.phpAutoloadPath
  rebarConfigPath <- resolveConfigPath projectDir cfg4.rebarConfigPath
  pyprojectTomlPath <- resolveConfigPath projectDir cfg4.pyprojectTomlPath
  requirementsTxtPath <- resolveConfigPath projectDir cfg4.requirementsTxtPath
  javaClasspath <- traverse (resolveConfigPath projectDir) cfg4.javaClasspath
  sharpPackagesPropsPath <- resolveConfigPath projectDir cfg4.sharpPackagesPropsPath
  gemfilePath <- resolveConfigPath projectDir cfg4.gemfilePath
  pure
    ( cfg4
        { buildDir = effectiveBuildDir
        , shutdownGraceMs = effectiveShutdownGraceMs
        , libMode = effectiveLibMode
        , libName = effectiveLibName
        , libOutDir = effectiveLibOutDir
        , libStackMb = effectiveLibStackMb
        , browserOut = effectiveBrowserOut
        , browserStatic = effectiveBrowserStatic
        , overlayDirs = effectiveOverlayDirs
        , goModPath = goModPath
        , cargoTomlPath = cargoTomlPath
        , packageJsonPath = packageJsonPath
        , nodeModulesPath = nodeModulesPath
        , composerJsonPath = composerJsonPath
        , phpAutoloadPath = phpAutoloadPath
        , rebarConfigPath = rebarConfigPath
        , pyprojectTomlPath = pyprojectTomlPath
        , requirementsTxtPath = requirementsTxtPath
        , javaClasspath = javaClasspath
        , sharpPackagesPropsPath = sharpPackagesPropsPath
        , gemfilePath = gemfilePath
        }
    )

isAbsolutePath :: String -> Boolean
isAbsolutePath p =
  String.take 1 p == "/"
    || String.take 1 p == "\\"
    || String.take 1 (String.drop 1 p) == ":"

resolveConfigPath :: String -> String -> Effect String
resolveConfigPath projDir raw =
  if raw == "" then pure ""
  else if isAbsolutePath raw then Host.realPath raw
  else Host.realPath (projDir <> "/" <> raw)

globWatchRoot :: String -> String -> Effect String
globWatchRoot projDir rawGlob = do
  let full = if isAbsolutePath rawGlob then rawGlob else projDir <> "/" <> rawGlob
  let segs = String.split (Pattern "/") full
  let
    hasWild s =
      String.contains (Pattern "*") s
        || String.contains (Pattern "?") s
        || String.contains (Pattern "[") s
    prefixSegs = Array.takeWhile (\s -> not (hasWild s)) segs
    rawDir =
      if Array.null prefixSegs then projDir
      else intercalate "/" prefixSegs
    cleaned = if rawDir == "" then "/" else rawDir
  Host.realPath cleaned

parseSimpleToml :: String -> ProjectConfig -> ProjectConfig
parseSimpleToml content cfg0 =
  (foldl applyLine { section: "", cfg: cfg0 } (String.split (Pattern "\n") content)).cfg
  where
  applyLine st rawLine =
    let
      noComment = case String.split (Pattern "#") rawLine of
        parts -> case Array.index parts 0 of
          Just s -> String.trim s
          Nothing -> ""
      cfg = st.cfg
    in
      case String.stripPrefix (Pattern "[") noComment >>= String.stripSuffix (Pattern "]") of
        Just secName ->
          st { section = String.toLower (String.trim secName) }
        Nothing ->
          case String.split (Pattern "=") noComment of
            [ kRaw, vRaw ] ->
              let
                k = String.trim kRaw
                v = stripQuotes (String.trim vRaw)
              in
                if st.section == "entries" then
                  let
                    segs = Array.filter (_ /= "") (String.split (Pattern ".") v)
                  in
                    if k == "" || Array.null segs then st
                    else
                      let
                        rest = Array.filter (\e -> e.name /= k) cfg.entries
                      in
                        st { cfg = cfg { entries = Array.snoc rest { name: k, entryModule: segs } } }
                else if st.section == "entry_targets" then
                  if k == "" || v == "" then st
                  else st { cfg = cfg { entryTargets = Map.insert k v cfg.entryTargets } }
                else if st.section == "entry_groups" then
                  let
                    members = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v))
                  in
                    if k == "" || Array.null members then st
                    else
                      let
                        rest = Array.filter (\g -> g.name /= k) cfg.entryGroups
                      in
                        st { cfg = cfg { entryGroups = Array.snoc rest { name: k, members } } }
                else
                  let
                    cfg' = case k of
                      "entry" ->
                        let segs = Array.filter (_ /= "") (String.split (Pattern ".") v)
                        in if Array.null segs then cfg else cfg { entryModule = segs }
                      "build_dir" -> if v /= "" then cfg { buildDir = v } else cfg
                      "target" ->
                        let lower = String.toLower v
                        in if lower == "server" then cfg { entryIsServer = true, entryTarget = cfg.serverTarget }
                        else case parseTarget lower of
                          Just t -> cfg { entryIsServer = false, entryTarget = t }
                          Nothing -> cfg
                      "single_target" ->
                        if isAutoSingleTarget v then cfg { singleTargetRaw = "", singleTarget = Nothing }
                        else cfg { singleTargetRaw = v, singleTarget = parseSingleTarget v }
                      "server" ->
                        case parseTarget v of
                          Just t -> cfg { serverTarget = t, serverTargetRaw = v, entryTarget = if cfg.entryIsServer then t else cfg.entryTarget }
                          Nothing -> cfg { serverTargetRaw = v }
                      "trace" -> cfg { trace = v == "true" || v == "1" }
                      "shutdown_grace_ms" -> case parseSimpleInt v of
                        Just n | n > 0 -> cfg { shutdownGraceMs = n }
                        _ -> cfg
                      "php_pool_size" -> case parseSimpleInt v of
                        Just n | n >= 1 -> cfg { phpPoolSize = n }
                        _ -> cfg
                      "php_max_requests" -> case parseSimpleInt v of
                        Just n -> cfg { phpMaxRequests = n }
                        Nothing -> cfg
                      "php_max_memory_mb" -> case parseSimpleInt v of
                        Just n -> cfg { phpMaxMemoryMb = n }
                        Nothing -> cfg
                      "python_pool_size" -> case parseSimpleInt v of
                        Just n | n >= 1 -> cfg { pythonPoolSize = n }
                        _ -> cfg
                      "python_max_requests" -> case parseSimpleInt v of
                        Just n -> cfg { pythonMaxRequests = n }
                        Nothing -> cfg
                      "python_max_memory_mb" -> case parseSimpleInt v of
                        Just n -> cfg { pythonMaxMemoryMb = n }
                        Nothing -> cfg
                      "ruby_pool_size" -> case parseSimpleInt v of
                        Just n | n >= 1 -> cfg { rubyPoolSize = n }
                        _ -> cfg
                      "ruby_max_requests" -> case parseSimpleInt v of
                        Just n -> cfg { rubyMaxRequests = n }
                        Nothing -> cfg
                      "ruby_max_memory_mb" -> case parseSimpleInt v of
                        Just n -> cfg { rubyMaxMemoryMb = n }
                        Nothing -> cfg
                      "js_pool_size" -> case parseSimpleInt v of
                        Just n | n >= 1 -> cfg { jsPoolSize = n }
                        _ -> cfg
                      "js_max_requests" -> case parseSimpleInt v of
                        Just n -> cfg { jsMaxRequests = n }
                        Nothing -> cfg
                      "js_max_memory_mb" -> case parseSimpleInt v of
                        Just n -> cfg { jsMaxMemoryMb = n }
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
                      "overlay_dirs" ->
                        let xs = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v))
                        in cfg { overlayDirs = cfg.overlayDirs <> xs }
                      "js_mode" -> cfg { jsMode = if v == "modular" then "modular" else "bundle" }
                      "mode" -> cfg { libMode = String.toLower v == "library" || String.toLower v == "lib" }
                      "lib_name" -> if v /= "" then cfg { libName = v } else cfg
                      "lib_out" -> if v /= "" then cfg { libOutDir = v } else cfg
                      "lib_stack_mb" -> case parseSimpleInt v of
                        Just n -> cfg { libStackMb = n }
                        Nothing -> cfg
                      "browser_out" -> if v /= "" then cfg { browserOut = v } else cfg
                      "browser_static" ->
                        let xs = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v))
                        in cfg { browserStatic = cfg.browserStatic <> xs }
                      "daemon" -> cfg { daemon = v == "true" || v == "1" }
                      "corefn_pack" -> cfg { corefnPack = v == "true" || v == "1" }
                      "go_mod" -> cfg { goModPath = v }
                      "cargo_toml" -> cfg { cargoTomlPath = v }
                      "package_json" -> cfg { packageJsonPath = v }
                      "node_modules" -> cfg { nodeModulesPath = v }
                      "composer_json" -> cfg { composerJsonPath = v }
                      "php_autoload" -> cfg { phpAutoloadPath = v }
                      "rebar_config" -> cfg { rebarConfigPath = v }
                      "pyproject_toml" -> cfg { pyprojectTomlPath = v }
                      "requirements_txt" -> cfg { requirementsTxtPath = v }
                      "java_classpath" ->
                        let xs = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") v))
                        in cfg { javaClasspath = cfg.javaClasspath <> xs }
                      "sharp_packages_props" -> cfg { sharpPackagesPropsPath = v }
                      "gemfile" -> cfg { gemfilePath = v }
                      _ -> cfg
                  in st { cfg = cfg' }
            _ -> st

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
  , purerlStdlibDir :: String
  , pythonStdlibPrefix :: String
  , javaStdlibPrefix :: String
  , dotnetStdlibPrefix :: String
  , rubyStdlibPrefix :: String
  , wgslLibDir :: String
  , stdlibCacheDir :: String
  , gopursBin :: String
  , purjsBin :: String
  , purustBin :: String
  , phpursBin :: String
  , purerlBin :: String
  , pypursBin :: String
  , javapursBin :: String
  , sharpursBin :: String
  , purubyBin :: String
  , purwgslBin :: String
  }

resolveBackendBin :: String -> String -> String -> String -> Effect String
resolveBackendBin binDirOverride selfDir name fallbackPath = do
  let
    tryCandidate p = do
      if p == "" then pure ""
      else do
        okExe <- Host.fileExists (p <> ".exe")
        if okExe then pure (p <> ".exe")
        else do
          ok <- Host.fileExists p
          if ok then pure p
          else do
            okNatExe <- Host.fileExists (p <> "-native.exe")
            if okNatExe then pure (p <> "-native.exe")
            else do
              okNat <- Host.fileExists (p <> "-native")
              if okNat then pure (p <> "-native")
              else do
                okJs <- Host.fileExists (p <> ".js")
                if okJs then pure (p <> ".js")
                else do
                  okCmd <- Host.fileExists (p <> ".cmd")
                  pure (if okCmd then p <> ".cmd" else "")
    -- If a bundled or fallback candidate is only a portable .js wrapper, prefer
    -- a true native compiled binary installed on PATH (for example /usr/local/bin/purjs).
    preferNativePath candidate = do
      isNat <- Host.isNativeBinary candidate
      if isNat then pure candidate
      else do
        pathFound <- Host.lookPath name
        if pathFound /= "" then do
          pathNat <- Host.isNativeBinary pathFound
          pure (if pathNat then pathFound else candidate)
        else pure candidate
  c1 <- tryCandidate (if binDirOverride /= "" then binDirOverride <> "/" <> name else "")
  if c1 /= "" then pure c1
  else do
    c2 <- tryCandidate (if selfDir /= "" then selfDir <> "/" <> name else "")
    if c2 /= "" then preferNativePath c2
    else do
      c3 <- tryCandidate fallbackPath
      if c3 /= "" then preferNativePath c3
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
    purerlStdlibDir =
      if hasBundledStdlib then octoHome <> "/share/stdlib/purerl"
      else htdocs <> "/purescript-backend-erl/test-snapshots/.spago/p"
    pythonStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/pypurs/pypurs-"
      else htdocs <> "/pypurs/pypurs-"
    javaStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/javapurs/javapurs-"
      else htdocs <> "/javapurs/javapurs-"
    dotnetStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/sharpurs/sharpurs-"
      else htdocs <> "/sharpurs/sharpurs-"
    rubyStdlibPrefix =
      if hasBundledStdlib then octoHome <> "/share/stdlib/puruby/puruby-"
      else htdocs <> "/puruby/puruby-"
    wgslLibDir =
      if hasBundledStdlib then octoHome <> "/share/stdlib/purwgsl/lib/src"
      else htdocs <> "/purwgsl/lib/src"
  gopursBin <- resolveBackendBin binDirEnv sDir "gopurs" (htdocs <> "/gopurs/gopurs/bin/gopurs")
  purjsBin <- resolveBackendBin binDirEnv sDir "purjs" (htdocs <> "/purjs/bin/purjs")
  purustBin <- resolveBackendBin binDirEnv sDir "purust" (htdocs <> "/purust/purust/bin/purust")
  phpursBin <- resolveBackendBin binDirEnv sDir "phpurs" (htdocs <> "/phpurs/phpurs/bin/phpurs")
  purerlBin <- resolveBackendBin binDirEnv sDir "purs-backend-erl" (htdocs <> "/purescript-backend-erl/bin/purs-backend-erl")
  pypursBin <- resolveBackendBin binDirEnv sDir "pypurs" (htdocs <> "/pypurs/pypurs/bin/pypurs")
  javaEnv <- Host.getEnv "OCTO_JAVAPURS"
  javapursBin <-
    if String.trim javaEnv /= "" then pure (String.trim javaEnv)
    else resolveBackendBin binDirEnv sDir "javapurs" (htdocs <> "/javapurs/javapurs/bin/javapurs")
  sharpEnv <- Host.getEnv "OCTO_SHARPURS"
  sharpursBin <-
    if String.trim sharpEnv /= "" then pure (String.trim sharpEnv)
    else resolveBackendBin binDirEnv sDir "sharpurs" (htdocs <> "/sharpurs/sharpurs/bin/sharpurs")
  rubyEnv <- Host.getEnv "OCTO_PURUBY"
  purubyBin <-
    if String.trim rubyEnv /= "" then pure (String.trim rubyEnv)
    else resolveBackendBin binDirEnv sDir "puruby" (htdocs <> "/puruby/puruby/bin/puruby")
  purwgslBin <- resolveBackendBin binDirEnv sDir "purwgsl" (htdocs <> "/purwgsl/bin/purwgsl")
  pure
    { octoHome
    , htdocs
    , isStandalone: hasBundledStdlib
    , spagoCache
    , goStdlibPrefix
    , rustStdlibPrefix
    , phpStdlibPrefix
    , purerlStdlibDir
    , pythonStdlibPrefix
    , javaStdlibPrefix
    , dotnetStdlibPrefix
    , rubyStdlibPrefix
    , wgslLibDir
    , stdlibCacheDir
    , gopursBin
    , purjsBin
    , purustBin
    , phpursBin
    , purerlBin
    , pypursBin
    , javapursBin
    , sharpursBin
    , purubyBin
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
  , "ordered-collections-3.2.0"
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
  Just idx ->
    let tail = String.drop (idx + 1) s
    in if startsWithDigit tail then String.take idx s else s
  Nothing -> s

extractPkgNameFromDir :: String -> String
extractPkgNameFromDir dirSeg =
  let
    base = case String.indexOf (Pattern "/") dirSeg of
      Just idx -> String.take idx dirSeg
      Nothing -> dirSeg
  in stripPkgVersion base

extractPkgFromGlob :: ToolPaths -> String -> Maybe String
extractPkgFromGlob tools g =
  let
    fromMarker marker = case String.indexOf (Pattern marker) g of
      Nothing -> Nothing
      Just idx ->
        let rest = String.drop (idx + String.length marker) g
        in case String.indexOf (Pattern "/src/") rest of
          Nothing -> Nothing
          Just srcIdx -> Just (extractPkgNameFromDir (String.take srcIdx rest))
  in
    case fromMarker "/.spago/p/" of
      Just p -> Just p
      Nothing -> fromMarker (tools.spagoCache <> "/")

extractPkgAndRel :: ToolPaths -> String -> Maybe { pkg :: String, rel :: String }
extractPkgAndRel tools p =
  let
    fromMarker marker stripVer = case String.indexOf (Pattern marker) p of
      Nothing -> Nothing
      Just idx ->
        let rest = String.drop (idx + String.length marker) p
        in case String.indexOf (Pattern "/src/") rest of
          Nothing -> Nothing
          Just srcIdx ->
            let
              dirPart = String.take srcIdx rest
              rel = String.drop (srcIdx + 5) rest
              pkg = if stripVer then extractPkgNameFromDir dirPart else dirPart
            in if pkg == "" || rel == "" then Nothing else Just { pkg, rel }
  in
    case fromMarker "/.spago/p/" true of
      Just x -> Just x
      Nothing -> case fromMarker (tools.spagoCache <> "/") true of
        Just x -> Just x
        Nothing -> case fromMarker tools.goStdlibPrefix false of
          Just x -> Just x
          Nothing -> case fromMarker tools.rustStdlibPrefix false of
            Just x -> Just x
            Nothing -> case fromMarker tools.phpStdlibPrefix false of
              Just x -> Just x
              Nothing -> case fromMarker tools.pythonStdlibPrefix false of
                Just x -> Just x
                Nothing -> case fromMarker tools.javaStdlibPrefix false of
                  Just x -> Just x
                  Nothing -> case fromMarker tools.dotnetStdlibPrefix false of
                    Just x -> Just x
                    Nothing -> fromMarker tools.rubyStdlibPrefix false

isOverlayTarget :: Target -> Boolean
isOverlayTarget = case _ of
  TargetGo -> true
  TargetRust -> true
  TargetPHP -> true
  TargetPython -> true
  TargetJava -> true
  TargetDotNet -> true
  TargetRuby -> true
  _ -> false

targetOverlayMeta :: ToolPaths -> ProjectConfig -> String -> Target -> Maybe { dirs :: Array String, prefix :: String }
targetOverlayMeta tools cfg projDir tgt =
  let
    projParent = parentDirPath projDir
    mk sub prefix =
      Just
        { dirs: cfg.overlayDirs <> [ tools.octoHome <> "/share/stdlib/" <> sub, tools.htdocs <> "/" <> sub, projParent <> "/" <> sub ]
        , prefix
        }
  in
    case tgt of
      TargetGo -> mk "gopurs" "gopurs-"
      TargetRust -> mk "purust" "purust-"
      TargetPHP -> mk "phpurs" "phpurs-"
      TargetPython -> mk "pypurs" "pypurs-"
      TargetJava -> mk "javapurs" "javapurs-"
      TargetDotNet -> mk "sharpurs" "sharpurs-"
      TargetRuby -> mk "puruby" "puruby-"
      _ -> Nothing

discoverPortsForTarget :: ToolPaths -> ProjectConfig -> String -> Target -> Effect (Map.Map String String)
discoverPortsForTarget tools cfg projDir tgt = case targetOverlayMeta tools cfg projDir tgt of
  Nothing -> pure Map.empty
  Just meta -> do
    spagoGlobs <- Host.discoverSpagoGlobs projDir
    rawKvs <- Host.discoverTargetPackagePorts meta.dirs (targetName tgt) meta.prefix
    kvs <- Host.filterCompatiblePackagePorts spagoGlobs rawKvs
    pure (foldl (\acc kv -> Map.insert kv.k kv.v acc) Map.empty kvs)

discoverAllTargetPorts :: ToolPaths -> ProjectConfig -> String -> Effect (Map.Map Target (Map.Map String String))
discoverAllTargetPorts tools cfg projDir = do
  let targets = [ TargetGo, TargetRust, TargetPHP, TargetPython, TargetJava, TargetDotNet, TargetRuby ]
  pairs <- traverseEffectMap
    (\t -> do
      pm <- discoverPortsForTarget tools cfg projDir t
      pure (Tuple t pm)
    )
    targets
  pure (Map.fromFoldable pairs)

resolvePortPursPath :: ToolPaths -> Map.Map String String -> String -> Maybe { pkg :: String, portSrcDir :: String, portPurs :: String }
resolvePortPursPath tools portMap modPath =
  case extractPkgAndRel tools modPath of
    Nothing -> Nothing
    Just { pkg, rel } ->
      case Map.lookup pkg portMap of
        Nothing -> Nothing
        Just portSrcDir -> Just { pkg, portSrcDir, portPurs: portSrcDir <> "/" <> rel }

dedupStrings :: Array String -> Array String
dedupStrings xs =
  (foldl
    (\acc s ->
      if Set.member s acc.seen then acc
      else { seen: Set.insert s acc.seen, out: Array.snoc acc.out s }
    )
    { seen: Set.empty, out: [] }
    xs).out

buildTargetOverlayGlobs
  :: ToolPaths
  -> Array String
  -> Boolean
  -> Map.Map String String
  -> Array String
buildTargetOverlayGlobs tools spagoGlobs usesAff portMap =
  let
    stepSpago acc g = case extractPkgFromGlob tools g of
      Just pkg ->
        let
          mapped = case Map.lookup pkg portMap of
            Just portSrcDir -> portSrcDir <> "/**/*.purs"
            Nothing -> g
        in { covered: Set.insert pkg acc.covered, globs: Array.snoc acc.globs mapped }
      Nothing ->
        { covered: acc.covered, globs: Array.snoc acc.globs g }
    spagoRes = foldl stepSpago { covered: Set.empty, globs: [] } spagoGlobs
    neededPure =
      pureStdlibPkgs
        <> (if usesAff then [ "transformers-6.1.0", "parallel-7.0.0" ] else [])
    stepPure acc p =
      let pkg = stripPkgVersion p
      in if Set.member pkg acc.covered then acc
        else
          let
            g = case Map.lookup pkg portMap of
              Just portSrcDir -> portSrcDir <> "/**/*.purs"
              Nothing -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs"
          in { covered: Set.insert pkg acc.covered, globs: Array.snoc acc.globs g }
    pureRes = foldl stepPure spagoRes neededPure
    neededFfi = ffiStdlibPkgs <> (if usesAff then [ "aff" ] else [])
    stepFfi acc pkg =
      if Set.member pkg acc.covered then acc
      else
        let
          g = case Map.lookup pkg portMap of
            Just portSrcDir -> portSrcDir <> "/**/*.purs"
            Nothing -> tools.goStdlibPrefix <> pkg <> "/src/**/*.purs"
        in { covered: Set.insert pkg acc.covered, globs: Array.snoc acc.globs g }
    ffiRes = foldl stepFfi pureRes neededFfi
  in
    dedupStrings ffiRes.globs

collectSourceGlobs :: ToolPaths -> ProjectConfig -> String -> Effect (Array String)
collectSourceGlobs tools cfg projectDir = do
  spagoGlobs <- Host.discoverSpagoGlobs projectDir
  usesAff <- Host.projectUsesAff projectDir
  let
    resolvedExtraSources =
      map (\g -> if String.take 1 g == "/" then g else projectDir <> "/" <> g) cfg.extraSources
  case cfg.singleTarget of
    Just st | isOverlayTarget st -> do
      portMap <- discoverPortsForTarget tools cfg projectDir st
      let pkgGlobs = buildTargetOverlayGlobs tools spagoGlobs usesAff portMap
      pure
        ( [ projectDir <> "/src/**/*.purs"
          , tools.octoHome <> "/lib/src/**/*.purs"
          ]
            <> resolvedExtraSources
            <> (if usesAff then [ tools.octoHome <> "/lib/aff/src/**/*.purs" ] else [])
            <> pkgGlobs
        )
    _ -> do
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
  buildReachablePruneFilterForRoots [ intercalate "." cfg.entryModule ] cfg.wgslKernels

buildReachablePruneFilterForRoots :: Array String -> Array WgslKernelSpec -> MuApi.PruneFilter
buildReachablePruneFilterForRoots entryNames wgslKernels =
  let
    wgslNames = map _.mod wgslKernels
    extraRoots =
      entryNames
        <>
          [ "Octo"
          , "Octo.Runtime"
          , "Octo.Wire"
          , "Octo.Shm"
          , "Octo.Aff"
          , "Octo.Resource"
          ]
        <> wgslNames
    scopeKey = "octo:" <> intercalate "+" entryNames <> ":" <> intercalate "," wgslNames
  in
    { scopeKey
    , select: \items -> do
        ffiDepsArr <- Host.scanAllFfiModuleDeps (map _.path items)
        let
          depsPairs = Array.zipWith
            (\it ffiDeps ->
              let pursDeps = Array.filter (_ /= "") (String.split (Pattern ",") it.depsCsv)
              in { name: it.name, deps: pursDeps <> ffiDeps }
            )
            items
            ffiDepsArr
          depsMap = foldl (\acc p -> Map.insert p.name p.deps acc) Map.empty depsPairs
          allNames = Set.fromFoldable (map _.name items)
          bfs visited = case _ of
            Nil -> visited
            Cons head tail ->
              if Set.member head visited then bfs visited tail
              else
                let
                  visited' = Set.insert head visited
                  nextQueue = case Map.lookup head depsMap of
                    Just ds -> foldl (\q d -> if Set.member d visited' then q else Cons d q) tail ds
                    Nothing -> tail
                in bfs visited' nextQueue
          rootList = foldl (\q r -> if Map.member r depsMap then Cons r q else q) Nil extraRoots
          hasAnyEntry = Array.any (\en -> Map.member en depsMap) entryNames
        if not hasAnyEntry then pure allNames
        else pure (bfs Set.empty rootList)
    }

resolveMuOutDir :: String -> ProjectConfig -> Effect String
resolveMuOutDir projDir cfg = do
  envDir <- Host.getEnv "OCTO_MU_CACHE_DIR"
  let trimmed = String.trim envDir
  if trimmed /= "" then resolveConfigPath projDir trimmed
  else case cfg.singleTarget of
    Just st | isOverlayTarget st -> pure (projDir <> "/.octopurs/mu-out-" <> targetName st)
    _ -> pure (projDir <> "/.octopurs/mu-out")

traverseEffectMap :: forall a b. (a -> Effect b) -> Array a -> Effect (Array b)
traverseEffectMap f xs = do
  let n = Array.length xs
  buf <- STGlobal.toEffect ArrayST.new
  forE 0 n \i ->
    case Array.index xs i of
      Nothing -> pure unit
      Just x -> do
        y <- f x
        void (STGlobal.toEffect (ArrayST.push y buf))
  STGlobal.toEffect (ArrayST.unsafeFreeze buf)

buildJsFfiDepsMap :: Array Module -> Effect (Map.Map ModuleName (Array ModuleName))
buildJsFfiDepsMap mods = do
  ffiDepsArr <- Host.scanAllFfiModuleDeps (map _.modulePath mods)
  let
    pairs = Array.zipWith
      (\m deps ->
        let depNames = map (\d -> Array.filter (_ /= "") (String.split (Pattern ".") d)) deps
        in Tuple m.moduleName depNames
      )
      mods
      ffiDepsArr
  pure (foldl (\acc (Tuple mn ds) -> if Array.null ds then acc else Map.insert mn ds acc) Map.empty pairs)

isAffMod :: ModuleName -> Boolean
isAffMod mn = Array.take 2 mn == [ "Effect", "Aff" ]

isCrossTargetStdlib :: ToolPaths -> Module -> Boolean
isCrossTargetStdlib tools m =
  Array.index m.moduleName 0 == Just "Octo"
    || isAffMod m.moduleName
    || String.contains (Pattern tools.goStdlibPrefix) m.modulePath

buildIncompatForeigns :: ToolPaths -> Map.Map Target (Map.Map String String) -> Array Module -> Effect (Map.Map Target (Set.Set String))
buildIncompatForeigns tools portMaps mods = do
  let
    foreignMods = Array.filter (\m -> not (Array.null m.foreigns) && not (isCrossTargetStdlib tools m)) mods
    keys = map (\m -> intercalate "." m.moduleName) foreignMods
    targets = [ TargetGo, TargetRust, TargetJS, TargetBrowser, TargetPHP, TargetErl, TargetPython, TargetJava, TargetDotNet, TargetRuby ]
  pairs <- traverseEffectMap
    (\t -> do
      let pMap = case Map.lookup t portMaps of
            Just pm -> pm
            Nothing -> Map.empty
      let
        resolvedPaths = map
          (\m -> case resolvePortPursPath tools pMap m.modulePath of
            Just info -> info.portPurs
            Nothing -> m.modulePath
          )
          foreignMods
      flags <- Host.checkNativeOrPurePursPaths (targetName t) resolvedPaths
      let
        incompat = foldl
          (\s (Tuple k ok) -> if ok then s else Set.insert k s)
          Set.empty
          (Array.zip keys flags)
      pure (Tuple t incompat)
    )
    targets
  pure (Map.fromFoldable pairs)

validateServerConfig :: ProjectConfig -> Either String Unit
validateServerConfig cfg =
  if cfg.entryNameError /= "" then
    Left ("octopurs.toml: " <> cfg.entryNameError)
  else if cfg.singleTargetRaw /= "" && cfg.singleTarget == Nothing then
    Left ("invalid --single-target '" <> cfg.singleTargetRaw <> "': expected one of auto, go, rust, js, php, python, erlang, java, dotnet, ruby")
  else if cfg.singleTarget /= Nothing then
    Right unit
  else if cfg.serverTargetRaw /= "" && (parseTarget cfg.serverTargetRaw == Nothing || not (canServePublicGateway cfg.serverTarget)) then
    Left ("octopurs.toml: error [OctoPlacementError]: server target '" <> cfg.serverTargetRaw <> "' is not allowed; @Server must resolve to a public gateway target (" <> publicGatewayWhitelistLabel <> ")")
  else if not (canServePublicGateway cfg.serverTarget) then
    Left ("octopurs.toml: error [OctoPlacementError]: @Server must resolve to a public gateway target (" <> publicGatewayWhitelistLabel <> "), not @" <> targetName cfg.serverTarget)
  else
    Right unit

filterReachableCoreMods
  :: Map.Map ModuleName (Array ModuleName)
  -> ProjectConfig
  -> Array Module
  -> Array Module
filterReachableCoreMods jsFfiDeps cfg mods =
  let
    modMap = foldl (\acc m -> Map.insert m.moduleName m acc) Map.empty mods
    wgslMods = map (\k -> Array.filter (_ /= "") (String.split (Pattern ".") k.mod)) cfg.wgslKernels
    octoRoots =
      [ cfg.entryModule
      , [ "Octo" ]
      , [ "Octo", "Runtime" ]
      , [ "Octo", "Wire" ]
      , [ "Octo", "Shm" ]
      , [ "Octo", "Aff" ]
      , [ "Octo", "Resource" ]
      ] <> wgslMods
    bfs visited = case _ of
      Nil -> visited
      Cons mn tail ->
        if Set.member mn visited then bfs visited tail
        else
          let
            visited' = Set.insert mn visited
            nextQ = case Map.lookup mn modMap of
              Nothing -> tail
              Just m ->
                let
                  pursDeps = map (\(Tuple _ im) -> im) m.imports
                  ffiDeps = case Map.lookup mn jsFfiDeps of
                    Just ds -> ds
                    Nothing -> []
                  allDeps = pursDeps <> ffiDeps
                in foldl (\q d -> if Set.member d visited' then q else Cons d q) tail allDeps
          in bfs visited' nextQ
    initQ = foldl (\q r -> if Map.member r modMap then Cons r q else q) Nil octoRoots
  in
    if not (Map.member cfg.entryModule modMap) then mods
    else
      let keep = bfs Set.empty initQ
      in Array.filter (\m -> Set.member m.moduleName keep) mods

runSplitForConfig
  :: Map.Map ModuleName (Array ModuleName)
  -> Map.Map Target (Set.Set String)
  -> ProjectConfig
  -> Array Module
  -> Either String SplitResult
runSplitForConfig jsFfiDeps incompatForeigns cfg allCoreMods =
  let
    coreMods = filterReachableCoreMods jsFfiDeps cfg allCoreMods
  in
    case cfg.singleTarget of
      Just forcedTgt -> splitModulesSingleTarget jsFfiDeps forcedTgt cfg.entryModule coreMods
      Nothing -> splitModulesFullFast jsFfiDeps incompatForeigns cfg.serverTarget cfg.entryTarget cfg.entryModule coreMods

compileAndSplit :: ToolPaths -> ProjectConfig -> String -> Effect (Either String CompileSplitOut)
compileAndSplit tools cfg projectDir = case validateServerConfig cfg of
  Left err -> pure (Left err)
  Right _ -> do
    prof <- Host.getEnv "OCTO_PROFILE"
    let profOn = prof == "1"
    t0 <- Host.nowMs
    let outDir = projectDir <> "/.octopurs/mu-inspect-out"
    let
      muOpts =
        (MuApi.defaultCompileOptions outDir)
          { emitCoreFnJson = false
          , skipSourceUsage = true
          , expandGlobs = true
          , forceAll = true
          , skipCacheWrite = true
          , quiet = true
          , pruneFilter = Just (buildReachablePruneFilter cfg)
          }
    globs <- collectSourceGlobs tools cfg projectDir
    t1 <- Host.nowMs
    res <- MuDefault.compileFiles muOpts globs
    t2 <- Host.nowMs
    case res of
      Left diags ->
        pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
      Right cr -> do
        let coreMods = map _.coreModule cr.compiled
        jsFfiDeps <- buildJsFfiDepsMap coreMods
        portMaps <-
          if cfg.singleTarget /= Nothing then pure Map.empty
          else discoverAllTargetPorts tools cfg projectDir
        incompatForeigns <-
          if cfg.singleTarget /= Nothing then pure Map.empty
          else buildIncompatForeigns tools portMaps coreMods
        t3 <- Host.nowMs
        case runSplitForConfig jsFfiDeps incompatForeigns cfg coreMods of
          Left err -> pure (Left err)
          Right sr -> do
            t4 <- Host.nowMs
            if profOn then
              MuHost.printErrLine
                ( "[octo-profile] globs=" <> show (t1 - t0) <> "ms"
                    <> " mu=" <> show (t2 - t1) <> "ms"
                    <> " (compiled=" <> show (Array.length cr.compiled) <> ",cached=" <> show (Array.length cr.cachedKeys) <> ")"
                    <> " ffiDeps=" <> show (t3 - t2) <> "ms"
                    <> " split=" <> show (t4 - t3) <> "ms"
                )
            else pure unit
            pure (Right { split: sr, compiled: coreMods })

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

erlStdlibPkgs :: Array String
erlStdlibPkgs =
  [ "arrays"
  , "bifunctors"
  , "console"
  , "const"
  , "contravariant"
  , "control"
  , "datetime"
  , "distributive"
  , "effect"
  , "either"
  , "enums"
  , "exceptions"
  , "exists"
  , "foldable-traversable"
  , "functions"
  , "functors"
  , "gen"
  , "identity"
  , "integers"
  , "invariant"
  , "lazy"
  , "lists"
  , "math"
  , "maybe"
  , "newtype"
  , "nonempty"
  , "numbers"
  , "ordered-collections"
  , "orders"
  , "partial"
  , "prelude"
  , "profunctor"
  , "record"
  , "refs"
  , "safe-coerce"
  , "strings"
  , "tailrec"
  , "tuples"
  , "type-equality"
  , "typelevel-prelude"
  , "unfoldable"
  , "unsafe-coerce"
  , "variant"
  ]

targetStdlibGlobs :: ToolPaths -> Target -> Array String
targetStdlibGlobs tools target = case target of
  TargetErl ->
    [ tools.spagoCache <> "/arraybuffer-types-3.0.2/src/**/*.purs" ]
      <> map (\p -> tools.purerlStdlibDir <> "/" <> p <> "/*/src/**/*.purs") erlStdlibPkgs
  _ ->
    let
      ffiDirPrefix = case target of
        TargetGo -> tools.goStdlibPrefix
        TargetJS -> tools.goStdlibPrefix
        TargetBrowser -> tools.goStdlibPrefix
        TargetWGSL -> tools.goStdlibPrefix
        TargetRust -> tools.rustStdlibPrefix
        TargetPHP -> tools.phpStdlibPrefix
        TargetPython -> tools.pythonStdlibPrefix
        TargetJava -> tools.javaStdlibPrefix
        TargetDotNet -> tools.dotnetStdlibPrefix
        TargetRuby -> tools.rubyStdlibPrefix
        TargetErl -> tools.goStdlibPrefix
      targetFfiPkgs = ffiStdlibPkgs
    in
      map (\p -> tools.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
        <> map (\p -> ffiDirPrefix <> p <> "/src/**/*.purs") targetFfiPkgs

eraseTypeLamTy :: CoreFnType -> CoreFnType
eraseTypeLamTy = case _ of
  CFTypeLam _ _ -> CFAny
  CFArray t -> CFArray (eraseTypeLamTy t)
  CFAdt fqn args -> CFAdt fqn (map eraseTypeLamTy args)
  CFTypeApp c args -> CFTypeApp (eraseTypeLamTy c) (map eraseTypeLamTy args)
  CFFunc args ret -> CFFunc (map eraseTypeLamTy args) (eraseTypeLamTy ret)
  CFRow fs mt -> CFRow (map (\(Tuple l t) -> Tuple l (eraseTypeLamTy t)) fs) (map eraseTypeLamTy mt)
  CFRecord r -> CFRecord (eraseTypeLamTy r)
  CFForAll vs body -> CFForAll vs (eraseTypeLamTy body)
  CFConstrainedType cs body ->
    CFConstrainedType (map (\(Tuple fqn as) -> Tuple fqn (map eraseTypeLamTy as)) cs) (eraseTypeLamTy body)
  other -> other

eraseTypeLamAnn :: Ann -> Ann
eraseTypeLamAnn a = a { typ = map eraseTypeLamTy a.typ }

eraseTypeLamBinder :: Binder -> Binder
eraseTypeLamBinder = case _ of
  NullBinder a -> NullBinder (eraseTypeLamAnn a)
  LiteralBinder a lit -> LiteralBinder (eraseTypeLamAnn a) (eraseTypeLamLit eraseTypeLamBinder lit)
  VarBinder a v -> VarBinder (eraseTypeLamAnn a) v
  ConstructorBinder a tn cn bs -> ConstructorBinder (eraseTypeLamAnn a) tn cn (map eraseTypeLamBinder bs)
  NamedBinder a v b -> NamedBinder (eraseTypeLamAnn a) v (eraseTypeLamBinder b)

eraseTypeLamLit :: forall x. (x -> x) -> Literal x -> Literal x
eraseTypeLamLit f = case _ of
  ArrayLiteral xs -> ArrayLiteral (map f xs)
  ObjectLiteral fs -> ObjectLiteral (map (\(Tuple k v) -> Tuple k (f v)) fs)
  other -> other

eraseTypeLamExpr :: Expr -> Expr
eraseTypeLamExpr = case _ of
  Var a q -> Var (eraseTypeLamAnn a) q
  Literal a lit -> Literal (eraseTypeLamAnn a) (eraseTypeLamLit eraseTypeLamExpr lit)
  Constructor a tn cn fs -> Constructor (eraseTypeLamAnn a) tn cn fs
  Accessor a f e -> Accessor (eraseTypeLamAnn a) f (eraseTypeLamExpr e)
  ObjectUpdate a e ks us -> ObjectUpdate (eraseTypeLamAnn a) (eraseTypeLamExpr e) ks (map (\(Tuple k v) -> Tuple k (eraseTypeLamExpr v)) us)
  Abs a v e -> Abs (eraseTypeLamAnn a) v (eraseTypeLamExpr e)
  App a f x -> App (eraseTypeLamAnn a) (eraseTypeLamExpr f) (eraseTypeLamExpr x)
  TypeApp a e ty -> TypeApp (eraseTypeLamAnn a) (eraseTypeLamExpr e) (eraseTypeLamTy ty)
  Case a es alts -> Case (eraseTypeLamAnn a) (map eraseTypeLamExpr es) (map eraseTypeLamAlt alts)
  Let a bs body -> Let (eraseTypeLamAnn a) (map eraseTypeLamBind bs) (eraseTypeLamExpr body)

eraseTypeLamAlt :: CaseAlternative -> CaseAlternative
eraseTypeLamAlt (CaseAlternative bs res) =
  CaseAlternative (map eraseTypeLamBinder bs) case res of
    Left gs -> Left (map (\(Tuple g e) -> Tuple (eraseTypeLamExpr g) (eraseTypeLamExpr e)) gs)
    Right e -> Right (eraseTypeLamExpr e)

eraseTypeLamBind :: Bind -> Bind
eraseTypeLamBind = case _ of
  NonRec a i e -> NonRec (eraseTypeLamAnn a) i (eraseTypeLamExpr e)
  Rec bs -> Rec (map (\b -> b { ann = eraseTypeLamAnn b.ann, expr = eraseTypeLamExpr b.expr }) bs)

eraseTypeLamDataDecl :: DataDecl -> DataDecl
eraseTypeLamDataDecl dd = dd { constructors = map (\c -> c { fields = map eraseTypeLamTy c.fields }) dd.constructors }

eraseTypeLamClassDecl :: ClassDecl -> ClassDecl
eraseTypeLamClassDecl cd = cd { superclasses = map (\(Tuple fqn as) -> Tuple fqn (map eraseTypeLamTy as)) cd.superclasses }

eraseTypeLamMod :: Module -> Module
eraseTypeLamMod m =
  m
    { decls = map eraseTypeLamBind m.decls
    , foreigns = map (\(Tuple a n) -> Tuple (eraseTypeLamAnn a) n) m.foreigns
    , dataDecls = map eraseTypeLamDataDecl m.dataDecls
    , classDecls = map eraseTypeLamClassDecl m.classDecls
    }

-- Route direct Foreign.Object.ST.{new,poke,delete} references to non-inlined
-- {newImpl,pokeImpl,deleteImpl} helpers on JS/Browser targets so purjs never
-- rewrites them into `{}` / `m[k] = v` (which silently drops "__proto__").
rewriteJsSafeObjStExpr :: Expr -> Expr
rewriteJsSafeObjStExpr = case _ of
  Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "new") ->
    Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "newImpl")
  Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "poke") ->
    Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "pokeImpl")
  Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "delete") ->
    Var a (Qualified (Just [ "Foreign", "Object", "ST" ]) "deleteImpl")
  Literal a lit -> Literal a (eraseTypeLamLit rewriteJsSafeObjStExpr lit)
  Accessor a f e -> Accessor a f (rewriteJsSafeObjStExpr e)
  ObjectUpdate a e ks us -> ObjectUpdate a (rewriteJsSafeObjStExpr e) ks (map (\(Tuple k v) -> Tuple k (rewriteJsSafeObjStExpr v)) us)
  Abs a v e -> Abs a v (rewriteJsSafeObjStExpr e)
  App a f x -> App a (rewriteJsSafeObjStExpr f) (rewriteJsSafeObjStExpr x)
  TypeApp a e ty -> TypeApp a (rewriteJsSafeObjStExpr e) ty
  Case a es alts -> Case a (map rewriteJsSafeObjStExpr es) (map rewriteJsSafeObjStAlt alts)
  Let a bs body -> Let a (map rewriteJsSafeObjStBind bs) (rewriteJsSafeObjStExpr body)
  other -> other

rewriteJsSafeObjStAlt :: CaseAlternative -> CaseAlternative
rewriteJsSafeObjStAlt (CaseAlternative bs res) =
  CaseAlternative bs case res of
    Left gs -> Left (map (\(Tuple g e) -> Tuple (rewriteJsSafeObjStExpr g) (rewriteJsSafeObjStExpr e)) gs)
    Right e -> Right (rewriteJsSafeObjStExpr e)

rewriteJsSafeObjStBind :: Bind -> Bind
rewriteJsSafeObjStBind = case _ of
  NonRec a i e -> NonRec a i (rewriteJsSafeObjStExpr e)
  Rec bs -> Rec (map (\b -> b { expr = rewriteJsSafeObjStExpr b.expr }) bs)

rewriteJsSafeObjStMod :: Module -> Module
rewriteJsSafeObjStMod m =
  if m.moduleName == [ "Foreign", "Object", "ST" ]
     || not (Array.any (\(Tuple _ im) -> im == [ "Foreign", "Object", "ST" ]) m.imports)
  then m
  else m { decls = map rewriteJsSafeObjStBind m.decls }

targetStdlibGlobsEff :: ToolPaths -> Target -> Effect (Array String)
targetStdlibGlobsEff tools target = case target of
  TargetErl -> do
    erlGlobs <- Host.discoverPurerlGlobs tools.purerlStdlibDir erlStdlibPkgs
    pure
      ( [ tools.spagoCache <> "/arraybuffer-types-3.0.2/src/**/*.purs"
        , tools.octoHome <> "/lib/erl-ffi/**/*.purs"
        ]
          <> erlGlobs
      )
  _ -> pure (targetStdlibGlobs tools target)

ensureTargetStdlibCache :: ToolPaths -> String -> Target -> Effect (Either String String)
ensureTargetStdlibCache tools _ target = case target of
  TargetRust -> buildOrHit "rust"
  TargetPHP -> buildOrHit "php"
  TargetErl -> buildOrHit "erlang"
  TargetPython -> buildOrHit "python"
  TargetJava -> buildOrHit "java"
  TargetDotNet -> buildOrHit "dotnet"
  TargetRuby -> buildOrHit "ruby"
  TargetJS -> ensureJsFfiCache tools
  TargetBrowser -> ensureJsFfiCache tools
  _ -> pure (Right "")
  where
  ensureJsFfiCache :: ToolPaths -> Effect (Either String String)
  ensureJsFfiCache t = do
    let outDir = t.stdlibCacheDir <> "/stdlib-corefn/js-ffi"
    let
      jsFfiGlobs =
        map (\p -> t.spagoCache <> "/" <> p <> "/src/**/*.purs") pureStdlibPkgs
          <> map (\p -> t.goStdlibPrefix <> p <> "/src/**/*.purs")
               (Array.filter (\p -> p /= "uuid" && p /= "foreign-object") ffiStdlibPkgs)
          <> [ t.octoHome <> "/lib/js-ffi/**/*.purs" ]
    stamp <- Host.selfStamp
    let expectedStamp = stamp <> "\n" <> intercalate "\n" jsFfiGlobs
    let stampPath = outDir <> "/.octo-stdlib.stamp"
    prevStamp <- Host.readFileUtf8 stampPath
    hasObj <- Host.fileExists (outDir <> "/Foreign.Object/corefn.json")
    hasObjSt <- Host.fileExists (outDir <> "/Foreign.Object.ST/corefn.json")
    hasUuid <- Host.fileExists (outDir <> "/Data.UUID/corefn.json")
    if prevStamp == expectedStamp && hasObj && hasObjSt && hasUuid then
      pure (Right outDir)
    else do
      let
        muOpts =
          (MuApi.defaultCompileOptions outDir)
            { emitCoreFnJson = true
            , skipSourceUsage = true
            , expandGlobs = true
            , forceAll = false
            , quiet = true
            , pruneFilter = Just (buildOverlayPruneFilter [ "Data.UUID", "Foreign.Object", "Foreign.Object.ST" ])
            }
      res <- MuDefault.compileFiles muOpts jsFfiGlobs
      case res of
        Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
        Right _ -> do
          Host.writeFileUtf8 stampPath expectedStamp
          pure (Right outDir)
  buildOrHit cacheTag = do
    let stdlibDir = tools.stdlibCacheDir <> "/stdlib-corefn/" <> cacheTag
    globs <- targetStdlibGlobsEff tools target
    stamp <- Host.selfStamp
    let expectedStamp = stamp <> "\n" <> intercalate "\n" globs
    let stampPath = stdlibDir <> "/.octo-stdlib.stamp"
    prevStamp <- Host.readFileUtf8 stampPath
    hasPrelude <- Host.fileExists (stdlibDir <> "/Prelude/corefn.json")
    if prevStamp == expectedStamp && hasPrelude then
      pure (Right stdlibDir)
    else do
      let
        muOpts =
          (MuApi.defaultCompileOptions stdlibDir)
            { emitCoreFnJson = target /= TargetErl
            , skipSourceUsage = true
            , expandGlobs = true
            , forceAll = target == TargetErl
            , quiet = true
            }
      res <- MuDefault.compileFiles muOpts globs
      case res of
        Left diags ->
          pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
        Right cr -> do
          if target == TargetErl then
            void (writeEncodedModulesChunked (\cm -> stdlibDir <> "/" <> cm.modKey <> "/corefn.json") (\cm -> eraseTypeLamMod cm.coreModule) cr.compiled)
          else pure unit
          Host.writeFileUtf8 stampPath expectedStamp
          pure (Right stdlibDir)

ensureTargetAffCache :: ToolPaths -> Target -> Effect (Either String String)
ensureTargetAffCache tools target = case target of
  TargetRust -> buildOrHit "rust-aff" tools.rustStdlibPrefix
  TargetPHP -> buildOrHit "php-aff" tools.phpStdlibPrefix
  TargetPython -> buildOrHit "python-aff" tools.pythonStdlibPrefix
  TargetJava -> buildOrHit "java-aff" tools.javaStdlibPrefix
  TargetDotNet -> buildOrHit "dotnet-aff" tools.dotnetStdlibPrefix
  TargetRuby -> buildOrHit "ruby-aff" tools.rubyStdlibPrefix
  TargetGo -> buildOrHit "go-aff" tools.goStdlibPrefix
  TargetJS -> buildOrHit "js-aff" tools.rustStdlibPrefix
  TargetBrowser -> buildOrHit "js-aff" tools.rustStdlibPrefix
  _ -> pure (Right "")
  where
  buildOrHit cacheTag ffiPrefix = do
    let affDir = tools.stdlibCacheDir <> "/stdlib-corefn/" <> cacheTag
    let
      globs =
        targetStdlibGlobs tools target
          <> [ tools.spagoCache <> "/transformers-6.1.0/src/**/*.purs"
             , tools.spagoCache <> "/parallel-7.0.0/src/**/*.purs"
             , ffiPrefix <> "aff/src/**/*.purs"
             ]
    stamp <- Host.selfStamp
    let expectedStamp = stamp <> "\n" <> intercalate "\n" globs
    let stampPath = affDir <> "/.octo-stdlib.stamp"
    prevStamp <- Host.readFileUtf8 stampPath
    hasAff <- Host.fileExists (affDir <> "/Effect.Aff/corefn.json")
    if prevStamp == expectedStamp && hasAff then
      pure (Right affDir)
    else do
      let
        muOpts =
          (MuApi.defaultCompileOptions affDir)
            { emitCoreFnJson = true
            , skipSourceUsage = true
            , expandGlobs = true
            , forceAll = false
            , quiet = true
            , pruneFilter = Just (buildOverlayPruneFilter ([ "Effect.Aff", "Effect.Aff.AVar", "Effect.Aff.Bus", "Effect.Aff.Class", "Effect.Aff.Compat" ] <> affSupportModKeys))
            }
      res <- MuDefault.compileFiles muOpts globs
      case res of
        Left diags ->
          pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
        Right _ -> do
          Host.writeFileUtf8 stampPath expectedStamp
          pure (Right affDir)

affSupportModKeys :: Array String
affSupportModKeys =
  [ "Partial"
  , "Partial.Unsafe"
  , "Effect.Unsafe"
  , "Unsafe.Coerce"
  , "Data.Function.Uncurried"
  , "Control.Monad.ST.Global"
  , "Control.Monad.ST.Class"
  , "Data.Time.Duration"
  , "Effect.Exception"
  ]

buildOverlayPruneFilter :: Array String -> MuApi.PruneFilter
buildOverlayPruneFilter rootMods =
  let
    sortedRoots = Array.sort rootMods
    scopeKey = "overlay:" <> intercalate "+" sortedRoots
  in
    { scopeKey
    , select: \items -> do
        let
          depsMap = foldl
            (\acc it -> Map.insert it.name (Array.filter (_ /= "") (String.split (Pattern ",") it.depsCsv)) acc)
            Map.empty
            items
          allNames = Set.fromFoldable (map _.name items)
          bfs visited = case _ of
            Nil -> visited
            Cons head tail ->
              if Set.member head visited then bfs visited tail
              else
                let
                  visited' = Set.insert head visited
                  nextQ = case Map.lookup head depsMap of
                    Just ds -> foldl (\q d -> if Set.member d visited' then q else Cons d q) tail ds
                    Nothing -> tail
                in bfs visited' nextQ
          rootList = foldl (\q r -> if Map.member r depsMap then Cons r q else q) Nil sortedRoots
        if List.null rootList then pure allNames
        else pure (bfs Set.empty rootList)
    }

ensureTargetOverlayCache
  :: ToolPaths
  -> String
  -> Target
  -> Map.Map String String
  -> Array String
  -> Array String
  -> Effect (Either String String)
ensureTargetOverlayCache tools projectDir target portMap diffPortDirs diffModKeys = do
  spagoGlobs <- Host.discoverSpagoGlobs projectDir
  usesAff <- Host.projectUsesAff projectDir
  let needAff = usesAff || Array.any (\k -> k == "Effect.Aff" || String.take 11 k == "Effect.Aff.") diffModKeys
  let globs = buildTargetOverlayGlobs tools spagoGlobs needAff portMap
  globsHash <- Host.hashString (intercalate "\n" globs)
  let cacheId = targetName target <> "-" <> String.take 12 globsHash
  let overlayDir = tools.stdlibCacheDir <> "/overlay-corefn/" <> cacheId
  let sortedKeys = Array.sort (dedupStrings diffModKeys)
  let sortedDirs = Array.sort (dedupStrings diffPortDirs)
  stamp <- Host.selfStamp
  pursHash <- Host.hashDirsPurs sortedDirs
  let expectedStamp = stamp <> "\n" <> targetName target <> "\n" <> pursHash <> "\n" <> intercalate "\n" globs
  let stampPath = overlayDir <> "/.octo-overlay.stamp"
  prevStamp <- Host.readFileUtf8 stampPath
  existsFlags <- traverseEffectMap (\k -> Host.fileExists (overlayDir <> "/" <> k <> "/corefn.json")) sortedKeys
  let allPresent = Array.all identity existsFlags
  if prevStamp == expectedStamp && allPresent then
    pure (Right overlayDir)
  else do
    let
      muOpts =
        (MuApi.defaultCompileOptions overlayDir)
          { emitCoreFnJson = true
          , skipSourceUsage = true
          , expandGlobs = true
          , forceAll = false
          , quiet = true
          , pruneFilter = Just (buildOverlayPruneFilter sortedKeys)
          }
    res <- MuDefault.compileFiles muOpts globs
    case res of
      Left diags ->
        pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
      Right _ -> do
        Host.writeFileUtf8 stampPath expectedStamp
        pure (Right overlayDir)

jsFfiOverridePath :: ToolPaths -> Target -> ModuleName -> Maybe String
jsFfiOverridePath tools target modName =
  if target == TargetJS || target == TargetBrowser then
    if modName == [ "Data", "UUID" ] then Just (tools.octoHome <> "/lib/js-ffi/Data/UUID.purs")
    else if modName == [ "Foreign", "Object" ] then Just (tools.octoHome <> "/lib/js-ffi/Foreign/Object.purs")
    else if modName == [ "Foreign", "Object", "ST" ] then Just (tools.octoHome <> "/lib/js-ffi/Foreign/Object/ST.purs")
    else Nothing
  else Nothing

data EmitPlanItem
  = EmitCopy Host.CopyPair
  | EmitWrite String Module
  | EmitOverlayDiff String String
  | EmitSkip

extractPlanCopies :: Array EmitPlanItem -> Array Host.CopyPair
extractPlanCopies = Array.mapMaybe case _ of
  EmitCopy cp -> Just cp
  _ -> Nothing

extractPlanWrites :: Array EmitPlanItem -> Array { path :: String, mod' :: Module }
extractPlanWrites = Array.mapMaybe case _ of
  EmitWrite p m -> Just { path: p, mod': m }
  _ -> Nothing

extractPlanDiffKeys :: Array EmitPlanItem -> Array String
extractPlanDiffKeys = Array.mapMaybe case _ of
  EmitOverlayDiff k _ -> Just k
  _ -> Nothing

extractPlanDiffDirs :: Array EmitPlanItem -> Array String
extractPlanDiffDirs = Array.mapMaybe case _ of
  EmitOverlayDiff _ d -> Just d
  _ -> Nothing

-- | Encode and write CoreFn JSON files in bounded chunks using an imperative
-- | `forE` loop so each chunk's Go stack frame and serialized JSON buffers are
-- | popped and eligible for GC before the next chunk starts.
writeEncodedModulesChunked
  :: forall a
   . (a -> String)
  -> (a -> Module)
  -> Array a
  -> Effect Int
writeEncodedModulesChunked getPath getMod items = do
  let chunkSize = 64
  let n = Array.length items
  let numChunks = (n + chunkSize - 1) / chunkSize
  accRef <- Ref.new 0
  forE 0 numChunks \c -> do
    let start = c * chunkSize
    let end = min n (start + chunkSize)
    let chunk = Array.slice start end items
    let encoded = MuDefault.defaultHost.parMap (\it -> { path: getPath it, content: FastToJson.moduleToJson (getMod it) }) chunk
    changed <- Host.writeFilesIfChangedBatchCount encoded
    Ref.modify_ (_ + changed) accRef
  Ref.read accRef

emitSliceCoreFnFast
  :: ToolPaths
  -> ProjectConfig
  -> Map.Map Target (Map.Map String String)
  -> String
  -> String
  -> Boolean
  -> Set.Set String
  -> Set.Set String
  -> TargetSlice
  -> Effect (Either String String)
emitSliceCoreFnFast tools cfg portMaps projectDir buildDir emitPack rewrittenKeys trimmedKeys slice = do
  let coreDir = buildDir <> "/corefn/" <> targetName slice.target
  let alreadyNativeSingleTarget = cfg.singleTarget == Just slice.target && isOverlayTarget slice.target
  if alreadyNativeSingleTarget then do
    void (writeEncodedModulesChunked (\m -> coreDir <> "/" <> intercalate "." m.moduleName <> "/corefn.json") identity slice.modules)
    if emitPack then
      void (CoreFnPack.writeCoreFnPack slice.modules (coreDir <> "/corefn.pack"))
    else pure unit
    pure (Right coreDir)
  else if isOverlayTarget slice.target then do
    let portMap = case Map.lookup slice.target portMaps of
          Just pm -> pm
          Nothing -> Map.empty
    let sliceModKeys = map (\m -> intercalate "." m.moduleName) slice.modules
    let
      classifyMod m = do
        let modKey = intercalate "." m.moduleName
        let destPath = coreDir <> "/" <> modKey <> "/corefn.json"
        let isRewritten = Set.member modKey rewrittenKeys
        let isOctoMod = Array.index m.moduleName 0 == Just "Octo"
        if isOctoMod then
          pure (EmitWrite destPath m)
        else case resolvePortPursPath tools portMap m.modulePath of
          Just info | info.portPurs /= m.modulePath -> do
            portExists <- Host.fileExists info.portPurs
            if not portExists then
              pure (EmitWrite destPath m)
            else do
              samePurs <- Host.fileContentsEqual m.modulePath info.portPurs
              if samePurs then
                pure (EmitWrite destPath (m { modulePath = info.portPurs }))
              else if isRewritten then
                pure (EmitWrite destPath m)
              else
                pure (EmitOverlayDiff modKey info.portSrcDir)
          _ ->
            pure (EmitWrite destPath m)

    planItems <- traverseEffectMap classifyMod slice.modules
    let
      diffModKeys = extractPlanDiffKeys planItems
      diffPortDirs = extractPlanDiffDirs planItems
      toWrite = extractPlanWrites planItems
    overlayRes <-
      if Array.null diffModKeys then pure (Right "")
      else ensureTargetOverlayCache tools projectDir slice.target portMap diffPortDirs diffModKeys
    case overlayRes of
      Left err -> pure (Left err)
      Right overlayDir -> do
        if overlayDir /= "" && not (Array.null diffModKeys) then
          void (Host.copyOverlayWithDeps overlayDir coreDir diffModKeys sliceModKeys)
        else pure unit
        void (writeEncodedModulesChunked _.path _.mod' toWrite)
        if emitPack then
          void (CoreFnPack.writeCoreFnPack slice.modules (coreDir <> "/corefn.pack"))
        else pure unit
        pure (Right coreDir)
  else do
    let
      needsJsFfiSwap =
        (slice.target == TargetJS || slice.target == TargetBrowser)
          && Array.any (\m -> jsFfiOverridePath tools slice.target m.moduleName /= Nothing) slice.modules
    stdlibRes <-
      if slice.target == TargetErl || needsJsFfiSwap then ensureTargetStdlibCache tools projectDir slice.target
      else pure (Right "")
    case stdlibRes of
      Left err -> pure (Left err)
      Right stdlibDir -> do
        let
          needsAffSwap = case Array.find (\m -> isAffMod m.moduleName) slice.modules of
            Nothing -> false
            Just m -> case slice.target of
              TargetJS -> String.contains (Pattern tools.goStdlibPrefix) m.modulePath
              TargetBrowser -> String.contains (Pattern tools.goStdlibPrefix) m.modulePath
              _ -> false
        affRes <-
          if needsAffSwap then ensureTargetAffCache tools slice.target
          else pure (Right "")
        case affRes of
          Left err -> pure (Left err)
          Right affDir -> do
            let sliceModKeySet = Set.fromFoldable (map (\m -> intercalate "." m.moduleName) slice.modules)
            let
              classifyMod m = do
                let modKey = intercalate "." m.moduleName
                let destPath = coreDir <> "/" <> modKey <> "/corefn.json"
                let isBrowserSwap = slice.target == TargetBrowser && m.moduleName == [ "Octo", "Runtime" ]
                let jsFfiOverride = jsFfiOverridePath tools slice.target m.moduleName
                let isJsFfiSwap = jsFfiOverride /= Nothing
                let isErlSwap = slice.target == TargetErl && stdlibDir /= "" && isStdlibMod m.moduleName
                if isAffMod m.moduleName && affDir /= "" then do
                  let cachedAffPath = affDir <> "/" <> modKey <> "/corefn.json"
                  exists <- Host.fileExists cachedAffPath
                  if exists then
                    pure (EmitCopy { src: cachedAffPath, dst: destPath })
                  else
                    pure (EmitWrite destPath m)
                else if isErlSwap then do
                  let cachedPath = stdlibDir <> "/" <> modKey <> "/corefn.json"
                  exists <- Host.fileExists cachedPath
                  if exists then
                    pure (EmitCopy { src: cachedPath, dst: destPath })
                  else if Array.take 3 m.moduleName == [ "Control", "Monad", "ST" ] || Array.take 3 m.moduleName == [ "Data", "Array", "ST" ] then
                    pure EmitSkip
                  else
                    pure (EmitWrite destPath m)
                else if isJsFfiSwap && stdlibDir /= "" then do
                  let cachedPath = stdlibDir <> "/" <> modKey <> "/corefn.json"
                  exists <- Host.fileExists cachedPath
                  if exists then
                    pure (EmitCopy { src: cachedPath, dst: destPath })
                  else case jsFfiOverride of
                    Just p -> pure (EmitWrite destPath (m { modulePath = p }))
                    Nothing -> pure (EmitWrite destPath m)
                else do
                  let
                    mBrowser =
                      if isBrowserSwap then
                        m { modulePath = tools.octoHome <> "/lib/browser-ffi/Octo/Runtime.purs" }
                      else case jsFfiOverride of
                        Just p -> m { modulePath = p }
                        Nothing -> m
                  pure (EmitWrite destPath mBrowser)

            planItems <- traverseEffectMap classifyMod slice.modules
            extraAffCopies <-
              if needsAffSwap && affDir /= "" then
                traverseEffectMap
                  (\k ->
                    if Set.member k sliceModKeySet then pure Nothing
                    else do
                      let src = affDir <> "/" <> k <> "/corefn.json"
                      ok <- Host.fileExists src
                      pure (if ok then Just { src, dst: coreDir <> "/" <> k <> "/corefn.json" } else Nothing)
                  )
                  affSupportModKeys
              else pure []
            extraErlCopies <-
              if slice.target == TargetErl && stdlibDir /= "" then
                traverseEffectMap
                  (\k ->
                    if Set.member k sliceModKeySet then pure Nothing
                    else do
                      let src = stdlibDir <> "/" <> k <> "/corefn.json"
                      ok <- Host.fileExists src
                      pure (if ok then Just { src, dst: coreDir <> "/" <> k <> "/corefn.json" } else Nothing)
                  )
                  [ "Math", "Partial", "Partial.Unsafe", "Unsafe.Coerce", "Data.Function.Uncurried", "Effect.Unsafe" ]
              else pure []
            let
              allCopies = extractPlanCopies planItems <> Array.catMaybes extraAffCopies <> Array.catMaybes extraErlCopies
            Host.copyCoreFnBatch allCopies
            let toWrite = extractPlanWrites planItems
            let
              prepMod m =
                if slice.target == TargetErl then eraseTypeLamMod m
                else if slice.target == TargetJS || slice.target == TargetBrowser then rewriteJsSafeObjStMod m
                else m
            void (writeEncodedModulesChunked _.path (\item -> prepMod item.mod') toWrite)
            if emitPack then do
              let packMods = map prepMod slice.modules
              void (CoreFnPack.writeCoreFnPack packMods (coreDir <> "/corefn.pack"))
            else pure unit
            pure (Right coreDir)

remapTargetPackagePath :: ToolPaths -> Target -> Module -> Effect Module
remapTargetPackagePath tools target m = case target of
  TargetRust -> tryReplace tools.goStdlibPrefix tools.rustStdlibPrefix
  TargetPHP -> tryReplace tools.goStdlibPrefix tools.phpStdlibPrefix
  TargetPython -> tryReplace tools.goStdlibPrefix tools.pythonStdlibPrefix
  TargetJava -> tryReplace tools.goStdlibPrefix tools.javaStdlibPrefix
  TargetDotNet -> tryReplace tools.goStdlibPrefix tools.dotnetStdlibPrefix
  TargetRuby -> tryReplace tools.goStdlibPrefix tools.rubyStdlibPrefix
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

type SliceSummary =
  { target :: Target
  , entryModule :: String
  , isOrchestrator :: Boolean
  , hasEndpoints :: Boolean
  , jsSharedOnly :: Boolean
  , libOps :: Array Host.KeyVal
  }

type FinalizeMeta =
  { schemaHash :: String
  , startOrder :: Array Target
  , slices :: Array SliceSummary
  }

type BuiltArtifacts =
  { schemaHash :: String
  , sliceCount :: Int
  , config :: ProjectConfig
  , workers :: Array Host.WorkerSpec
  }

useSharedJsPool :: ProjectConfig -> Boolean
useSharedJsPool cfg = cfg.jsMode == "modular" && not (Array.null cfg.entries)

sharedJsDirPath :: String -> String
sharedJsDirPath projDir = projDir <> "/.octopurs/shared/js"

jsProfileTag :: Boolean -> String
jsProfileTag devMode = if devMode then "dev" else "release"

computeJsEntryLocalKeys
  :: Map.Map ModuleName (Array ModuleName)
  -> Set.Set String
  -> Set.Set String
  -> TargetSlice
  -> Set.Set String
computeJsEntryLocalKeys jsFfiDeps rewrittenKeys trimmedKeys sl =
  let
    sliceKeySet = Set.fromFoldable (map (\m -> intercalate "." m.moduleName) sl.modules)
    addEdge acc depKey impKey =
      if Set.member depKey sliceKeySet then
        Map.alter
          (\prev -> Just (Array.snoc (case prev of
            Just xs -> xs
            Nothing -> []) impKey))
          depKey
          acc
      else acc
    revMap = foldl
      (\acc m ->
        let
          impKey = intercalate "." m.moduleName
          pursDeps = map (\(Tuple _ im) -> intercalate "." im) m.imports
          ffiDeps = case Map.lookup m.moduleName jsFfiDeps of
            Just ds -> map (intercalate ".") ds
            Nothing -> []
        in foldl (\a d -> addEdge a d impKey) acc (pursDeps <> ffiDeps)
      )
      Map.empty
      sl.modules
    seeds = Array.mapMaybe
      (\m ->
        let k = intercalate "." m.moduleName
        in if Set.member k rewrittenKeys
            || Set.member k trimmedKeys
            || Array.take 2 m.moduleName == [ "Octo", "Gen" ]
           then Just k
           else Nothing
      )
      sl.modules
    bfs visited = case _ of
      Nil -> visited
      Cons cur tail ->
        if Set.member cur visited then bfs visited tail
        else
          let
            visited' = Set.insert cur visited
            nextQ = case Map.lookup cur revMap of
              Just imps -> foldl (\q imp -> if Set.member imp visited' then q else Cons imp q) tail imps
              Nothing -> tail
          in bfs visited' nextQ
  in
    bfs Set.empty (List.fromFoldable seeds)

sliceLibOps :: TargetSlice -> Array Host.KeyVal
sliceLibOps sl =
  let
    eps = if Array.null sl.publicEndpoints then sl.endpoints else sl.publicEndpoints
    sorted = Array.sortWith _.opId eps
  in
    map (\ep -> { k: show ep.opId, v: ep.name }) sorted

splitResultToMeta :: Boolean -> SplitResult -> FinalizeMeta
splitResultToMeta jsSharedOnly sr =
  { schemaHash: sr.schemaHash
  , startOrder: sr.startOrder
  , slices: map
      (\sl ->
        { target: sl.target
        , entryModule: intercalate "." sl.entryModule
        , isOrchestrator: sl.isOrchestrator
        , hasEndpoints: not (Array.null sl.endpoints)
        , jsSharedOnly: sl.target == TargetJS && jsSharedOnly
        , libOps: sliceLibOps sl
        }
      )
      sr.slices
  }

splitCacheToMeta :: Host.SplitCacheData -> FinalizeMeta
splitCacheToMeta sc =
  { schemaHash: sc.schemaHash
  , startOrder: Array.mapMaybe parseTarget sc.startOrder
  , slices: Array.mapMaybe
      (\sl -> map
        (\t ->
          { target: t
          , entryModule: sl.entryModule
          , isOrchestrator: sl.isOrchestrator
          , hasEndpoints: sl.hasEndpoints
          , jsSharedOnly: sl.jsSharedOnly
          , libOps: sl.libOps
          }
        )
        (parseTarget sl.target)
      )
      sc.slices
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

-- | Strangler Fig migration planner (`octopurs migrate --to <target>`):
-- | runs embedded `mu` + FFI port discovery + `Purlog` `blocked_by(Decl, LeafFfi)`
-- | analysis without requiring any existing `Octo.call` boundaries.
runMigrate :: BuildOptions -> { toTarget :: String, json :: Boolean, topN :: Int } -> Effect Int
runMigrate opts mOpts =
  case parseTarget mOpts.toTarget of
    Nothing -> do
      MuHost.printErrLine ("octopurs migrate: invalid or missing --to target '" <> mOpts.toTarget <> "' (expected one of: go, rust, js, php, python, erlang, java, dotnet, ruby, browser)")
      pure 1
    Just targetTo -> do
      projDir <- Host.realPath opts.projectDir
      tools <- resolveToolPaths
      cfg <- loadEffectiveConfig opts projDir
      let outDir = projDir <> "/.octopurs/mu-inspect-out"
      let
        muOpts =
          (MuApi.defaultCompileOptions outDir)
            { emitCoreFnJson = false
            , skipSourceUsage = true
            , expandGlobs = true
            , forceAll = true
            , skipCacheWrite = true
            , quiet = true
            , pruneFilter = Just (buildReachablePruneFilter cfg)
            }
      globs <- collectSourceGlobs tools cfg projDir
      res <- MuDefault.compileFiles muOpts globs
      case res of
        Left diags -> do
          MuHost.printErrLine (intercalate "\n" (map formatDiagnosticText diags))
          pure 1
        Right cr -> do
          let coreMods = map _.coreModule cr.compiled
          if not (Array.any (\m -> m.moduleName == cfg.entryModule) coreMods) then do
            MuHost.printErrLine ("octopurs migrate: entry module '" <> intercalate "." cfg.entryModule <> "' not found under " <> projDir)
            pure 1
          else do
            portMaps <- discoverAllTargetPorts tools cfg projDir
            incompatForeigns <- buildIncompatForeigns tools portMaps coreMods
            let reg = buildTypeRegistry coreMods
            let rep = analyzeMigration reg targetTo cfg.serverTarget cfg.entryModule incompatForeigns coreMods
            let topN = if mOpts.topN <= 0 then 15 else mOpts.topN
            log (if mOpts.json then formatMigrateJson topN rep else formatMigrateReport topN rep)
            pure 0

-- | Interprocedural distributed lint (`octopurs lint [--strict] [--json]`):
-- | detects N+1 RPC loops/recursion, untrusted `Browser <-> @Server` taint flows,
-- | global Audience.All broadcast taint, and server-FFI leaks into `@Browser`.
runLint :: BuildOptions -> { strict :: Boolean, json :: Boolean } -> Effect Int
runLint opts lOpts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right out -> do
      let
        capInfo c = case c of
          WholeCapture w -> { paramName: w.name, displayName: w.name, ty: w.ty }
          FieldCapture f -> { paramName: f.paramName, displayName: f.baseName <> "." <> intercalate "." f.fields, ty: f.ty }
        eps = map (\ep ->
          { opId: ep.opId
          , name: ep.name
          , target: ep.target
          , caller: ep.caller
          , isPublic: ep.isPublic
          , isStream: ep.isStream
          , isForget: ep.isForget
          , site: ep.site
          , captures: map capInfo ep.captures
          , body: ep.body
          }
        ) out.split.endpoints
        pushes = map (\bp ->
          { pushId: bp.pushId
          , caller: bp.caller
          , site: bp.site
          , captures: map capInfo bp.captures
          , body: bp.body
          }
        ) out.split.browserPushEndpoints
        sls = map (\sl -> { target: sl.target, modules: sl.modules }) out.split.slices
        rep = analyzeSecurityAndPerfLint out.split.serverTarget out.split.entryTarget out.split.entryModule eps pushes sls out.compiled
      log (if lOpts.json then formatLintJson rep else formatLintReport rep)
      pure (if lOpts.strict && rep.warningCount > 0 then 1 else 0)

relToProj :: String -> String -> String
relToProj projDir p =
  let
    cleanProj = case String.stripSuffix (Pattern "/") projDir of
      Just s | s /= "" -> s
      _ -> projDir
  in
    if p == cleanProj then "."
    else case String.stripPrefix (Pattern (cleanProj <> "/")) p of
      Just rel -> rel
      Nothing -> p

encodeBuildManifestJson :: String -> ProjectConfig -> OptionalManifests -> String -> Array Host.WorkerSpec -> String
encodeBuildManifestJson projDir cfg manifests schemaHash workers =
  let
    esc s = "\"" <> FastToJson.escapeJsonString s <> "\""
    encStrArr xs = "[" <> intercalate ", " (map esc xs) <> "]"
    encWorker w =
      let
        relCmd = relToProj projDir w.command
        relArgs = map (relToProj projDir) w.args
        relSock =
          if w.listenSock == "" || String.take 6 w.listenSock == "tcp://" then w.listenSock
          else w.target <> ".sock"
      in
        "    { \"Target\": " <> esc w.target
          <> ", \"Command\": " <> esc relCmd
          <> ", \"Args\": " <> encStrArr relArgs
          <> ", \"IsOrchestrator\": " <> (if w.isOrchestrator then "true" else "false")
          <> ", \"ListenSock\": " <> esc relSock
          <> ", \"PoolSize\": " <> show w.poolSize
          <> ", \"MaxRequests\": " <> show w.maxRequests
          <> ", \"MaxMemoryMb\": " <> show w.maxMemoryMb
          <> " }"
  in
    "{\n"
      <> "  \"schemaHash\": " <> esc schemaHash <> ",\n"
      <> "  \"trace\": " <> (if cfg.trace then "true" else "false") <> ",\n"
      <> "  \"healthzAddr\": " <> esc cfg.healthzAddr <> ",\n"
      <> "  \"httpAddr\": " <> esc cfg.httpAddr <> ",\n"
      <> "  \"cliDaemonTtl\": " <> esc cfg.cliDaemonTtl <> ",\n"
      <> "  \"startup\": " <> esc cfg.startup <> ",\n"
      <> "  \"pushBroker\": " <> esc cfg.pushBroker <> ",\n"
      <> "  \"shutdownGraceMs\": " <> show cfg.shutdownGraceMs <> ",\n"
      <> "  \"nodeModulesDir\": " <> esc (relToProj projDir manifests.nodeModules) <> ",\n"
      <> "  \"gemfile\": " <> esc (relToProj projDir manifests.gemfile) <> ",\n"
      <> "  \"workers\": [\n"
      <> intercalate ",\n" (map encWorker workers) <> "\n"
      <> "  ]\n"
      <> "}\n"

type OptionalManifests =
  { goMod :: String
  , goSum :: String
  , cargoToml :: String
  , cargoLock :: String
  , pkgJson :: String
  , pkgLock :: String
  , nodeModules :: String
  , composerJson :: String
  , composerLock :: String
  , phpAutoload :: String
  , rebarConfig :: String
  , pyprojectToml :: String
  , uvLock :: String
  , requirementsTxt :: String
  , javaClasspath :: Array String
  , sharpPackagesProps :: String
  , gemfile :: String
  , gemfileLock :: String
  }

nonEmpty :: Array String -> Array String
nonEmpty = Array.filter (_ /= "")

siblingOf :: String -> String -> String
siblingOf basePath fileName =
  if basePath == "" then ""
  else parentDirPath basePath <> "/" <> fileName

detectOptionalManifests :: String -> ProjectConfig -> Effect OptionalManifests
detectOptionalManifests projDir cfg = do
  goMod <- detectOptionalFile (nonEmpty [ cfg.goModPath, projDir <> "/go.mod", projDir <> "/go/go.mod" ])
  goSum <- detectOptionalFile (nonEmpty [ siblingOf goMod "go.sum", projDir <> "/go.sum", projDir <> "/go/go.sum" ])
  cargoToml <- detectOptionalFile (nonEmpty [ cfg.cargoTomlPath, projDir <> "/Cargo.toml", projDir <> "/rust/Cargo.toml" ])
  cargoLock <- detectOptionalFile (nonEmpty [ siblingOf cargoToml "Cargo.lock", projDir <> "/Cargo.lock", projDir <> "/rust/Cargo.lock" ])
  pkgJson <- detectOptionalFile (nonEmpty [ cfg.packageJsonPath, projDir <> "/package.json" ])
  pkgLock <- detectOptionalFile (nonEmpty [ siblingOf pkgJson "package-lock.json", projDir <> "/package-lock.json" ])
  nodeModules <- detectOptionalFile (nonEmpty [ cfg.nodeModulesPath, siblingOf pkgJson "node_modules", projDir <> "/node_modules" ])
  composerJson <- detectOptionalFile (nonEmpty [ cfg.composerJsonPath, projDir <> "/composer.json", projDir <> "/php/composer.json" ])
  composerLock <- detectOptionalFile (nonEmpty [ siblingOf composerJson "composer.lock", projDir <> "/composer.lock", projDir <> "/php/composer.lock" ])
  phpAutoload <- detectOptionalFile (nonEmpty [ cfg.phpAutoloadPath, siblingOf composerJson "vendor/autoload.php", projDir <> "/vendor/autoload.php", projDir <> "/php/vendor/autoload.php" ])
  rebarConfig <- detectOptionalFile (nonEmpty [ cfg.rebarConfigPath, projDir <> "/rebar.config", projDir <> "/erlang/rebar.config" ])
  pyprojectToml <- detectOptionalFile (nonEmpty [ cfg.pyprojectTomlPath, projDir <> "/pyproject.toml", projDir <> "/python/pyproject.toml" ])
  uvLock <- detectOptionalFile (nonEmpty [ siblingOf pyprojectToml "uv.lock", projDir <> "/uv.lock", projDir <> "/python/uv.lock" ])
  requirementsTxt <- detectOptionalFile (nonEmpty [ cfg.requirementsTxtPath, siblingOf pyprojectToml "requirements.txt", projDir <> "/requirements.txt", projDir <> "/python/requirements.txt" ])
  sharpPackagesProps <- detectOptionalFile (nonEmpty [ cfg.sharpPackagesPropsPath, projDir <> "/sharp.packages.props", projDir <> "/dotnet/sharp.packages.props" ])
  gemfile <- detectOptionalFile (nonEmpty [ cfg.gemfilePath, projDir <> "/Gemfile", projDir <> "/ruby/Gemfile" ])
  gemfileLock <- detectOptionalFile (nonEmpty [ siblingOf gemfile "Gemfile.lock", projDir <> "/Gemfile.lock", projDir <> "/ruby/Gemfile.lock" ])
  pure { goMod, goSum, cargoToml, cargoLock, pkgJson, pkgLock, nodeModules, composerJson, composerLock, phpAutoload, rebarConfig, pyprojectToml, uvLock, requirementsTxt, javaClasspath: cfg.javaClasspath, sharpPackagesProps, gemfile, gemfileLock }

extraFilesForTarget :: String -> OptionalManifests -> Target -> Array String
extraFilesForTarget projDir m = case _ of
  TargetGo -> Array.filter (_ /= "") [ m.goMod, m.goSum ]
  TargetRust -> Array.filter (_ /= "") [ m.cargoToml, m.cargoLock ]
  TargetJS -> Array.filter (_ /= "") [ m.pkgJson, m.pkgLock ]
  TargetBrowser -> [ projDir <> "/public/index.html" ]
  TargetPHP -> Array.filter (_ /= "") [ m.composerJson, m.composerLock, m.phpAutoload ]
  TargetErl -> Array.filter (_ /= "") [ m.rebarConfig ]
  TargetPython -> Array.filter (_ /= "") [ m.pyprojectToml, m.uvLock, m.requirementsTxt ]
  TargetJava -> Array.filter (_ /= "") m.javaClasspath
  TargetDotNet -> Array.filter (_ /= "") [ m.sharpPackagesProps ]
  TargetRuby -> Array.filter (_ /= "") [ m.gemfile, m.gemfileLock ]
  TargetWGSL -> []

targetFfiExts :: Target -> Array String
targetFfiExts = case _ of
  TargetGo -> [ ".go" ]
  TargetRust -> [ ".rs" ]
  TargetPHP -> [ ".php" ]
  TargetErl -> [ ".erl" ]
  TargetPython -> [ ".py" ]
  TargetJava -> [ ".java" ]
  TargetDotNet -> [ ".cs", ".fs" ]
  TargetRuby -> [ ".rb" ]
  _ -> [ ".js" ]

collectSliceFfiFiles :: ToolPaths -> Map.Map Target (Map.Map String String) -> String -> OptionalManifests -> TargetSlice -> Array String
collectSliceFfiFiles tools portMaps projDir manifests sl =
  let
    exts = targetFfiExts sl.target
    portMap = case Map.lookup sl.target portMaps of
      Just pm -> pm
      Nothing -> Map.empty
    modFfi p =
      let
        resolved = case resolvePortPursPath tools portMap p of
          Just info -> info.portPurs
          Nothing -> p
      in case String.stripSuffix (Pattern ".purs") resolved of
        Just stem -> map (\ext -> stem <> ext) exts
        Nothing -> []
    fromMods = Array.concatMap
      (\m ->
        if Array.null m.foreigns then []
        else if sl.target == TargetBrowser && m.moduleName == [ "Octo", "Runtime" ] then
          [ tools.octoHome <> "/lib/browser-ffi/Octo/Runtime.js" ]
        else if (sl.target == TargetJS || sl.target == TargetBrowser) && m.moduleName == [ "Data", "UUID" ] then
          [ tools.octoHome <> "/lib/js-ffi/Data/UUID.js" ]
        else if (sl.target == TargetJS || sl.target == TargetBrowser) && m.moduleName == [ "Foreign", "Object" ] then
          [ tools.octoHome <> "/lib/js-ffi/Foreign/Object.js" ]
        else if (sl.target == TargetJS || sl.target == TargetBrowser) && m.moduleName == [ "Foreign", "Object", "ST" ] then
          [ tools.octoHome <> "/lib/js-ffi/Foreign/Object/ST.js" ]
        else modFfi m.modulePath
      )
      sl.modules
  in
    fromMods <> extraFilesForTarget projDir manifests sl.target

sliceProfileKey :: Boolean -> ProjectConfig -> String -> Boolean -> String
sliceProfileKey devMode cfg entryStr isOrch =
  (if devMode then "--dev" else "--release")
    <> ":" <> cfg.jsMode
    <> ":" <> entryStr
    <> ":" <> (if isOrch then "orch" else "worker")
    <> (if cfg.libMode then ":lib:" <> cfg.libName else ":bin")
    <> (case cfg.singleTarget of
          Just st -> ":single:" <> targetName st
          Nothing -> ":poly")

erlLowerFirst :: String -> String
erlLowerFirst s =
  let
    hd = String.take 1 s
    tl = String.drop 1 s
  in
    String.toLower hd <> tl

erlModuleNamePs :: String -> String
erlModuleNamePs modStr =
  intercalate "_" (map erlLowerFirst (String.split (Pattern ".") modStr)) <> "@ps"

sliceOutArtifact :: String -> String -> String -> ProjectConfig -> Target -> String -> String
sliceOutArtifact _projDir binDir coreDir cfg tgt entryStr = case tgt of
  TargetGo -> binDir <> "/octo-go"
  TargetRust ->
    if cfg.libMode then cfg.libOutDir <> "/inner/src/lib.rs"
    else binDir <> "/octo-rust"
  TargetJS ->
    if cfg.jsMode == "modular" then coreDir <> "/" <> entryStr <> "/index.js"
    else coreDir <> "/" <> entryStr <> "/main.bundle.mjs"
  TargetBrowser -> coreDir <> "/" <> entryStr <> "/main.bundle.mjs"
  TargetPHP -> coreDir <> "/" <> entryStr <> "/main.bundle.php"
  TargetErl -> cfg.buildDir <> "/erl-out/ebin/" <> erlModuleNamePs entryStr <> ".beam"
  TargetPython -> coreDir <> "/" <> entryStr <> "/main.bundle.py"
  TargetJava -> binDir <> "/octo-java.jar"
  TargetDotNet -> binDir <> "/dotnet/octo-dotnet.dll"
  TargetRuby -> coreDir <> "/" <> entryStr <> "/main.bundle.rb"
  TargetWGSL -> cfg.buildDir <> "/wgsl"

resolveBackendDaemonMode :: BuildOptions -> ProjectConfig -> Effect { useDaemon :: Boolean, forceNoDaemon :: Boolean }
resolveBackendDaemonMode opts cfg = do
  envVal <- Host.getEnv "OCTO_BACKEND_DAEMON"
  let envTrim = String.trim envVal
  case opts.daemonOverride of
    Just true -> pure { useDaemon: true, forceNoDaemon: false }
    Just false -> pure { useDaemon: false, forceNoDaemon: true }
    Nothing ->
      if envTrim == "1" || String.toLower envTrim == "true" then
        pure { useDaemon: true, forceNoDaemon: false }
      else if envTrim == "0" || String.toLower envTrim == "false" then
        pure { useDaemon: false, forceNoDaemon: true }
      else
        pure { useDaemon: cfg.daemon, forceNoDaemon: false }

resolveEmitCoreFnPack :: BuildOptions -> ProjectConfig -> Effect Boolean
resolveEmitCoreFnPack opts cfg = do
  envVal <- Host.getEnv "OCTO_COREFN_PACK"
  let envTrim = String.trim envVal
  case opts.corefnPackOverride of
    Just b -> pure b
    Nothing ->
      if envTrim == "1" || String.toLower envTrim == "true" then pure true
      else if envTrim == "0" || String.toLower envTrim == "false" then pure false
      else pure cfg.corefnPack

daemonFlagsForBackend :: String -> String -> String -> { useDaemon :: Boolean, forceNoDaemon :: Boolean } -> Effect (Array String)
daemonFlagsForBackend projDir tgtName binPath mode =
  if mode.useDaemon then do
    ok <- Host.backendSupportsFlag binPath "--daemon"
    if ok then do
      sock <- Host.backendDaemonSocket projDir tgtName
      pure [ "--daemon", "--socket", sock ]
    else pure []
  else if mode.forceNoDaemon then do
    ok <- Host.backendSupportsFlag binPath "--no-daemon"
    pure (if ok then [ "--no-daemon" ] else [])
  else pure []

makeBackendCmd
  :: ToolPaths
  -> String
  -> String
  -> String
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> ProjectConfig
  -> OptionalManifests
  -> Target
  -> String
  -> Effect
      { cmd :: { name :: String, cmd :: String, args :: Array String, workDir :: String, env :: Array Host.KeyVal }
      , rename :: Maybe { src :: String, dst :: String }
      }
makeBackendCmd tools projDir binDir coreDir devMode daemonMode cfg manifests tgt entryStr = do
  let
    profileFlag = if devMode then "--dev" else "--release"
    jsModular = cfg.jsMode == "modular"
    rustCargoArgs = if manifests.cargoToml /= "" then [ "--cargo-toml", manifests.cargoToml ] else []
    phpAutoloadArgs = if manifests.phpAutoload /= "" then [ "--autoload-path", manifests.phpAutoload ] else []
    goTmpBin = binDir <> "/octo-go.tmp"
    rustTmpBin = binDir <> "/octo-rust.tmp"
  case tgt of
    TargetGo -> do
      dFlags <- daemonFlagsForBackend projDir "go" tools.gopursBin daemonMode
      pure
        { cmd:
            { name: "go"
            , cmd: tools.gopursBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir, "-o", goTmpBin ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Just { src: goTmpBin, dst: binDir <> "/octo-go" }
        }
    TargetJS -> do
      dFlags <- daemonFlagsForBackend projDir "js" tools.purjsBin daemonMode
      pure
        { cmd:
            { name: "js"
            , cmd: tools.purjsBin
            , args:
                (if jsModular then [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir ]
                else [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ]) <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetBrowser -> do
      dFlags <- daemonFlagsForBackend projDir "browser" tools.purjsBin daemonMode
      pure
        { cmd:
            { name: "browser"
            , cmd: tools.purjsBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetRust -> do
      dFlags <- daemonFlagsForBackend projDir "rust" tools.purustBin daemonMode
      envCargo <- Host.getEnv "CARGO_TARGET_DIR"
      let
        rustEnv =
          if String.trim envCargo == "" then
            [ { k: "CARGO_TARGET_DIR", v: projDir <> "/.octopurs/cache/cargo-target" } ]
          else []
      if cfg.libMode then
        let innerName = cfg.libName <> "_inner"
        in
          pure
            { cmd:
                { name: "rust"
                , cmd: tools.purustBin
                , args: [ "--from-corefn", profileFlag, "--threaded", "--no-gpu", "--no-auto-par" ] <> rustCargoArgs <> [ "--lib", "--lib-name", innerName, "--main", entryStr, "--output", coreDir, "--out", cfg.libOutDir <> "/inner" ] <> dFlags
                , workDir: projDir
                , env: rustEnv
                }
            , rename: Nothing
            }
      else
        pure
          { cmd:
              { name: "rust"
              , cmd: tools.purustBin
              , args: [ "--from-corefn", profileFlag, "--threaded", "--no-gpu", "--no-auto-par" ] <> rustCargoArgs <> [ "--main", entryStr, "--output", coreDir, "-o", rustTmpBin ] <> dFlags
              , workDir: projDir
              , env: rustEnv
              }
          , rename: Just { src: rustTmpBin, dst: binDir <> "/octo-rust" }
          }
    TargetPHP -> do
      dFlags <- daemonFlagsForBackend projDir "php" tools.phpursBin daemonMode
      pure
        { cmd:
            { name: "php"
            , cmd: tools.phpursBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only" ] <> phpAutoloadArgs <> [ "--output", coreDir ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetErl ->
      pure
        { cmd:
            { name: "erlang"
            , cmd: tools.purerlBin
            , args: [ "--from-corefn", "--corefn-dir", coreDir, "--output", cfg.buildDir <> "/erl-out", "--compile", "--quiet" ]
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetPython -> do
      dFlags <- daemonFlagsForBackend projDir "python" tools.pypursBin daemonMode
      pure
        { cmd:
            { name: "python"
            , cmd: tools.pypursBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetJava -> do
      dFlags <- daemonFlagsForBackend projDir "java" tools.javapursBin daemonMode
      let javaTmpJar = binDir <> "/octo-java.tmp.jar"
      let cpArgs = if Array.null manifests.javaClasspath then [] else [ "--classpath", intercalate ":" manifests.javaClasspath ]
      pure
        { cmd:
            { name: "java"
            , cmd: tools.javapursBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir ] <> cpArgs <> [ "-o", javaTmpJar ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Just { src: javaTmpJar, dst: binDir <> "/octo-java.jar" }
        }
    TargetDotNet -> do
      dFlags <- daemonFlagsForBackend projDir "dotnet" tools.sharpursBin daemonMode
      let dotnetDll = binDir <> "/dotnet/octo-dotnet.dll"
      pure
        { cmd:
            { name: "dotnet"
            , cmd: tools.sharpursBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--output", coreDir, "-o", dotnetDll ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetRuby -> do
      dFlags <- daemonFlagsForBackend projDir "ruby" tools.purubyBin daemonMode
      pure
        { cmd:
            { name: "ruby"
            , cmd: tools.purubyBin
            , args: [ "--from-corefn", profileFlag, "--main", entryStr, "--bundle-only", "--output", coreDir ] <> dFlags
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }
    TargetWGSL ->
      pure
        { cmd:
            { name: "wgsl"
            , cmd: tools.purwgslBin
            , args: [ "--from-corefn", "--output", coreDir, "--main", entryStr, "--out-dir", cfg.buildDir <> "/wgsl" ]
            , workDir: projDir
            , env: []
            }
        , rename: Nothing
        }

tryFastSplitIncremental
  :: forall r
   . ToolPaths
  -> ProjectConfig
  -> Map.Map Target (Map.Map String String)
  -> String
  -> Host.SplitCacheData
  -> Array String
  -> Array MuApi.ModuleManifestEntry
  -> Array { modKey :: String, moduleName :: ModuleName, modulePath :: String, coreModule :: Module | r }
  -> Effect (Maybe (Array { modKey :: String, moduleName :: ModuleName, modulePath :: String, coreModule :: Module }))
tryFastSplitIncremental tools cfg portMaps muOutDir cache orderedKeys modEntries compiledDirty = do
  selfStamp <- Host.selfStamp
  let
    entryStr = intercalate "." cfg.entryModule
    curSingle = singleTargetKey cfg
    curDigestMap = foldl (\acc e -> Map.insert e.name e.digest acc) Map.empty modEntries
    dirtyKeySet = Set.fromFoldable (map _.modKey compiledDirty)
    -- Verify shared mu-out soundness: every cached non-dirty module must still have the same
    -- mu digest as when this buildDir's corefn/ was emitted (catches edits compiled by another entry).
    digestsMatch =
      if Array.null cache.modDigests then true
      else Array.all
        (\kv ->
          Set.member kv.k dirtyKeySet
            || Map.lookup kv.k curDigestMap == Just kv.v
        )
        cache.modDigests
    -- When mu was shared across multiple entries (`--all-entries`), `orderedKeys` can be a superset
    -- of `cache.allModKeys`; ensure all cached modules are present (and exact length when single-entry).
    curOrderedSet = Set.fromFoldable orderedKeys
    keysMatch =
      Array.all (\k -> Set.member k curOrderedSet) cache.allModKeys
        && (Array.length orderedKeys == Array.length cache.allModKeys || Array.all (\k -> Map.member k curDigestMap) cache.allModKeys)
    basicMatch =
      cache.ok
        && cache.compilerStamp /= ""
        && cache.compilerStamp == selfStamp
        && cache.entryTarget == targetName cfg.entryTarget
        && cache.serverTarget == targetName cfg.serverTarget
        && cache.singleTarget == curSingle
        && cache.entryModule == entryStr
        && Array.null cfg.wgslKernels
        && digestsMatch
        && keysMatch
  if not basicMatch then pure Nothing
  else do
    let cachedAllSet = Set.fromFoldable cache.allModKeys
    let relevantDirty = Array.filter (\cm -> Set.member cm.modKey cachedAllSet) compiledDirty
    if Array.null relevantDirty then pure (Just [])
    else if cfg.singleTarget /= Nothing then do
      let
        importsInCache = Array.all
          (\cm ->
            Array.all
              (\(Tuple _ im) ->
                Array.index im 0 == Just "Prim"
                  || im == cm.moduleName
                  || Set.member (intercalate "." im) cachedAllSet
              )
              cm.coreModule.imports
          )
          relevantDirty
      if importsInCache then
        pure (Just (map (\cm -> { modKey: cm.modKey, moduleName: cm.moduleName, modulePath: cm.modulePath, coreModule: cm.coreModule }) relevantDirty))
      else
        pure Nothing
    else do
      let
        wireAdtSet = Set.fromFoldable cache.wireAdtModKeys
        sigMap = foldl (\acc s -> Map.insert s.modKey s acc) Map.empty cache.octoModSigs
        noBadDirty = Array.all
          (\cm ->
            Array.index cm.moduleName 0 /= Just "Octo"
              && not (Set.member cm.modKey wireAdtSet)
          )
          relevantDirty
      if not noBadDirty then pure Nothing
      else do
        let
          isOctoDirty cm = moduleImportsOcto cm.coreModule || Map.member cm.modKey sigMap
          dirtyOcto = Array.filter isOctoDirty relevantDirty
        if not (Array.all (\cm -> Map.member cm.modKey sigMap) dirtyOcto) then pure Nothing
        else do
          -- Load only wire-serialized ADT modules (typically 0-5 modules) if any Octo module is dirty
          wireModsRes <-
            if Array.null dirtyOcto || Array.null cache.wireAdtModKeys then pure (Right [])
            else do
              let
                muOptsMat =
                  (MuApi.defaultCompileOptions muOutDir)
                    { skipSourceUsage = true
                    , quiet = true
                    }
              r <- MuDefault.compileModulesFromCache muOptsMat cache.wireAdtModKeys
              pure (map (map _.coreModule) r)
          case wireModsRes of
            Left _ -> pure Nothing
            Right wireAdtMods -> do
              let
                rewriteOne cm = case Map.lookup cm.modKey sigMap of
                  Nothing ->
                    Just { modKey: cm.modKey, moduleName: cm.moduleName, modulePath: cm.modulePath, coreModule: cm.coreModule }
                  Just sig ->
                    map (\m' -> { modKey: cm.modKey, moduleName: cm.moduleName, modulePath: cm.modulePath, coreModule: m' })
                      (rewriteSingleModuleIncremental wireAdtMods cfg.serverTarget cfg.entryTarget cm.coreModule sig)
                rewrittenList = Array.mapMaybe rewriteOne relevantDirty
              if Array.length rewrittenList /= Array.length relevantDirty then pure Nothing
              else do
                -- Verify per-slice safety (trimmed modules, import closure, JS FFI deps, native FFI presence)
                ffiDepsArr <- Host.scanAllFfiModuleDeps (map _.modulePath rewrittenList)
                let dirtyWithFfi = Array.zip rewrittenList ffiDepsArr
                let
                  checkSlice sl = do
                    let modSet = Set.fromFoldable sl.modKeys
                    let trimSet = Set.fromFoldable sl.trimmedModKeys
                    let inSlice = Array.filter (\(Tuple cm _) -> Set.member cm.modKey modSet) dirtyWithFfi
                    if Array.null inSlice then pure true
                    else do
                      let
                        okBasic = Array.all
                          (\(Tuple cm ffiDeps) ->
                            let
                              notTrimmed =
                                not (Set.member cm.modKey trimSet)
                                  && not (Array.any (\(Tuple _ im) -> Set.member (intercalate "." im) trimSet) cm.coreModule.imports)
                              pursOk = Array.all
                                (\(Tuple _ im) ->
                                  Array.index im 0 == Just "Prim"
                                    || im == cm.moduleName
                                    || Set.member (intercalate "." im) modSet
                                )
                                cm.coreModule.imports
                              ffiOk =
                                if sl.target == "js" || sl.target == "browser" then
                                  Array.all (\d -> Set.member d modSet) ffiDeps
                                else true
                            in notTrimmed && pursOk && ffiOk
                          )
                          inSlice
                      if not okBasic then pure false
                      else do
                        let foreignDirty = Array.filter (\(Tuple cm _) -> not (Array.null cm.coreModule.foreigns) && not (isCrossTargetStdlib tools cm.coreModule)) inSlice
                        if Array.null foreignDirty then pure true
                        else do
                          let
                            pMap = case parseTarget sl.target >>= (\t -> Map.lookup t portMaps) of
                              Just pm -> pm
                              Nothing -> Map.empty
                            fPaths = map
                              (\(Tuple cm _) -> case resolvePortPursPath tools pMap cm.modulePath of
                                Just info -> info.portPurs
                                Nothing -> cm.modulePath
                              )
                              foreignDirty
                          flags <- Host.checkNativeOrPurePursPaths sl.target fPaths
                          pure (Array.all identity flags)
                results <- traverseEffectMap checkSlice cache.slices
                if Array.all identity results then pure (Just rewrittenList)
                else pure Nothing

buildSplitCacheData
  :: ToolPaths
  -> Map.Map Target (Map.Map String String)
  -> String
  -> ProjectConfig
  -> Boolean
  -> OptionalManifests
  -> Set.Set String
  -> Array String
  -> Array MuApi.ModuleManifestEntry
  -> Array Module
  -> SplitResult
  -> Effect Host.SplitCacheData
buildSplitCacheData tools portMaps projDir cfg devMode manifests jsLocalKeys allModKeys modEntries coreMods sr = do
  let
    allModSet = Set.fromFoldable allModKeys
    modDigests = Array.mapMaybe
      (\e -> if Set.member e.name allModSet then Just { k: e.name, v: e.digest } else Nothing)
      modEntries
    octoImporters = Array.mapMaybe
      (\m -> if moduleImportsOcto m then Just (intercalate "." m.moduleName) else Nothing)
      coreMods
    codecRefs = Array.concatMap
      (\sl -> Array.concatMap
        (\m ->
          if m.moduleName == [ "Octo", "Gen", "Codecs" ] then
            Array.filter (\im -> Array.index im 0 /= Just "Octo" && Array.index im 0 /= Just "Prim")
              (map (\(Tuple _ im) -> im) m.imports)
          else []
        )
        sl.modules
      )
      sr.slices
    wireAdtModKeys = Array.fromFoldable (Set.fromFoldable (map (intercalate ".") codecRefs))
    octoModKeys = Array.fromFoldable (Set.fromFoldable (octoImporters <> wireAdtModKeys))
    sharedPoolOn = useSharedJsPool cfg
    jsLocalArr = Array.fromFoldable jsLocalKeys
  cachedSlices <- traverseEffectMap
    (\sl -> do
      let entryStr = intercalate "." sl.entryModule
      let ffiFiles = collectSliceFfiFiles tools portMaps projDir manifests sl
      rawFfiHash <- Host.hashFilesList ffiFiles
      let profKey = sliceProfileKey devMode cfg entryStr sl.isOrchestrator
      let isJsShared = sl.target == TargetJS && sharedPoolOn
      pure
        { target: targetName sl.target
        , entryModule: entryStr
        , isOrchestrator: sl.isOrchestrator
        , isPublicGateway: sl.isPublicGateway
        , hasEndpoints: not (Array.null sl.endpoints)
        , jsSharedOnly: isJsShared && Set.isEmpty jsLocalKeys
        , jsLocalModKeys: if isJsShared then jsLocalArr else []
        , libOps: sliceLibOps sl
        , modKeys: map (\m -> intercalate "." m.moduleName) sl.modules
        , trimmedModKeys: Array.fromFoldable sl.trimmedKeys
        , ffiFiles
        , ffiHash: profKey <> ":" <> rawFfiHash
        }
    )
    sr.slices
  selfStamp <- Host.selfStamp
  pure
    { ok: true
    , compilerStamp: selfStamp
    , entryTarget: targetName cfg.entryTarget
    , serverTarget: targetName cfg.serverTarget
    , singleTarget: singleTargetKey cfg
    , entryModule: intercalate "." cfg.entryModule
    , schemaHash: sr.schemaHash
    , startOrder: map targetName sr.startOrder
    , allModKeys
    , modDigests
    , octoModKeys
    , wireAdtModKeys
    , rewrittenModKeys: Array.fromFoldable sr.rewrittenModKeys
    , trimmedModKeys: Array.fromFoldable sr.trimmedModKeys
    , octoModSigs: sr.octoModSigs
    , hints: sr.hints
    , slices: cachedSlices
    }

type SharedMuCtx =
  { cr :: MuApi.CompileResult
  , globs :: Array String
  , entryModNames :: Array String
  , fullModsRef :: Ref.Ref (Maybe (Array Module))
  }

type LocalJsJob =
  { entryJsDir :: String
  , entryModule :: String
  , localModKeys :: Array String
  }

type BackendCmdSpec =
  { name :: String
  , cmd :: String
  , args :: Array String
  , workDir :: String
  , env :: Array Host.KeyVal
  }

type WorkerCacheJob =
  { targetStr :: String
  , backendBin :: String
  , coreDir :: String
  , sliceKey :: String
  , extraFiles :: Array String
  , outArtifact :: String
  , hashPath :: String
  , cmd :: BackendCmdSpec
  , mRename :: Maybe { src :: String, dst :: String }
  }

type PlannedEntry =
  { entryName :: String
  , projDir :: String
  , binDir :: String
  , splitCachePath :: String
  , cfg :: ProjectConfig
  , manifests :: OptionalManifests
  , meta :: FinalizeMeta
  , opts :: BuildOptions
  , sharedDirty :: Boolean
  , localJs :: Maybe LocalJsJob
  , localJsFallback :: Maybe LocalJsJob
  , nonJsWorkerJobs :: Array WorkerCacheJob
  , nonJsCmds :: Array BackendCmdSpec
  , nonJsRenames :: Array { src :: String, dst :: String }
  , nonJsHashWrites :: Array { hashPath :: String, hash :: String }
  , nonJsDeferredHashes :: Array Host.HashJob
  , saveSplitCache :: Effect Unit
  }

-- | Lightweight AST-free batch plan returned after all CoreFn JSON has been emitted
-- | so the Go GC can reclaim all mu ASTs before spawning backend compilers.
type PreparedSharedPoolBatch =
  { plannedEntries :: Array PlannedEntry
  , needSharedCompile :: Boolean
  , sharedModKeys :: Set.Set String
  }

backendBinForTarget :: ToolPaths -> Target -> String
backendBinForTarget tools = case _ of
  TargetGo -> tools.gopursBin
  TargetRust -> tools.purustBin
  TargetPHP -> tools.phpursBin
  TargetPython -> tools.pypursBin
  TargetJava -> tools.javapursBin
  TargetDotNet -> tools.sharpursBin
  TargetRuby -> tools.purubyBin
  TargetErl -> tools.purerlBin
  TargetWGSL -> tools.purwgslBin
  _ -> tools.purjsBin

isCacheableWorkerTarget :: ProjectConfig -> Target -> Boolean
isCacheableWorkerTarget cfg = case _ of
  TargetGo -> true
  TargetRust -> not cfg.libMode
  TargetPHP -> true
  TargetPython -> true
  TargetJava -> Array.null cfg.javaClasspath
  TargetRuby -> true
  _ -> false

resolveWorkerCacheDir :: String -> Effect String
resolveWorkerCacheDir projDir = do
  disabled <- Host.getEnv "OCTOPURS_NO_WORKER_CACHE"
  if String.trim disabled == "1" || String.toLower (String.trim disabled) == "true" then
    pure ""
  else do
    custom <- Host.getEnv "OCTOPURS_WORKER_CACHE_DIR"
    let t = String.trim custom
    if t /= "" then pure t
    else pure (projDir <> "/.octopurs/cache/workers")

-- | Execute non-JS backend targets using the content-addressed cross-entry worker cache
-- | (`.octopurs/cache/workers/`) so identical worker slices across entries (`api`, `worker`,
-- | `projection`, `logic`, `test`, or clean rebuilds) restore in ~1ms instead of recompiling.
executeNonJsWithWorkerCache
  :: String
  -> Boolean
  -> Array WorkerCacheJob
  -> Array BackendCmdSpec
  -> Array { src :: String, dst :: String }
  -> Array { hashPath :: String, hash :: String }
  -> Array Host.HashJob
  -> Effect (Either String Unit)
executeNonJsWithWorkerCache projDir quiet workerJobs otherCmds otherRenames otherHashWrites otherDeferredHashes = do
  cacheDir <- resolveWorkerCacheDir projDir
  selfSt <- if cacheDir /= "" && not (Array.null workerJobs) then Host.selfStamp else pure ""
  let
    resolveOne wj =
      if cacheDir == "" then
        pure
          { cmd: Just wj.cmd
          , rename: wj.mRename
          , hashWrite: Nothing
          , deferredHash: Just { hashPath: wj.hashPath, coreDir: wj.coreDir, sliceKey: wj.sliceKey, extraFiles: wj.extraFiles }
          , cacheSave: Nothing
          }
      else do
        binSt <- Host.fileStamp wj.backendBin
        sliceHash <- Host.hashTargetSlice wj.coreDir wj.sliceKey wj.extraFiles
        let extraSig = intercalate "|" wj.extraFiles
        keyHash <- Host.hashString (selfSt <> "\n" <> binSt <> "\n" <> wj.targetStr <> "\n" <> extraSig <> "\n" <> sliceHash)
        let cachePath = cacheDir <> "/" <> wj.targetStr <> "-" <> String.take 32 keyHash
        exists <- Host.fileExists cachePath
        if exists then do
          cpErr <- Host.copyFileAtomic cachePath wj.outArtifact
          if cpErr == "" then do
            if not quiet then
              MuHost.printErrLine ("[octopurs] worker cache hit: " <> wj.targetStr <> " (0ms)")
            else pure unit
            pure
              { cmd: Nothing
              , rename: Nothing
              , hashWrite: Just { hashPath: wj.hashPath, hash: sliceHash }
              , deferredHash: Nothing
              , cacheSave: Nothing
              }
          else
            pure
              { cmd: Just wj.cmd
              , rename: wj.mRename
              , hashWrite: Just { hashPath: wj.hashPath, hash: sliceHash }
              , deferredHash: Nothing
              , cacheSave: Just { src: wj.outArtifact, dst: cachePath }
              }
        else
          pure
            { cmd: Just wj.cmd
            , rename: wj.mRename
            , hashWrite: Just { hashPath: wj.hashPath, hash: sliceHash }
            , deferredHash: Nothing
            , cacheSave: Just { src: wj.outArtifact, dst: cachePath }
            }
  resolved <- traverseEffectMap resolveOne workerJobs
  let
    allCmds = Array.mapMaybe _.cmd resolved <> otherCmds
    allRenames = Array.mapMaybe _.rename resolved <> otherRenames
    allHashWrites = Array.mapMaybe _.hashWrite resolved <> otherHashWrites
    allDeferredHashes = Array.mapMaybe _.deferredHash resolved <> otherDeferredHashes
    cacheSaves = Array.mapMaybe _.cacheSave resolved
  if Array.null allCmds then do
    traverseEffect (\sh -> Host.writeFileUtf8 sh.hashPath sh.hash) allHashWrites
    pure (Right unit)
  else do
    if not quiet then
      MuHost.printErrLine ("[octopurs] compiling " <> intercalate ", " (map _.name allCmds) <> " in parallel...")
    else pure unit
    parOut <- Host.runCommandsAndHashParallel allCmds allDeferredHashes
    let failures = Array.filter (\r -> r.code /= 0) parOut.results
    if not (Array.null failures) then
      let
        errText = intercalate "\n\n"
          (map (\r -> "[" <> r.name <> " build failed (exit " <> show r.code <> ")]:\n" <> r.stdout <> "\n" <> r.stderr) failures)
      in pure (Left errText)
    else do
      traverseEffect (\rn -> Host.renameFile rn.src rn.dst) allRenames
      traverseEffect (\cs -> void (Host.copyFileAtomic cs.src cs.dst)) cacheSaves
      traverseEffect (\sh -> Host.writeFileUtf8 sh.hashPath sh.hash) (allHashWrites <> parOut.hashWrites)
      pure (Right unit)

selectBatchEntries :: ProjectConfig -> BuildOptions -> Either String (Array NamedEntrySpec)
selectBatchEntries cfg0 opts =
  if Array.null cfg0.entries then
    Left "octopurs build --all-entries / --entries requires an [entries] section in octopurs.toml"
  else if Array.null opts.entriesOverride then
    Right cfg0.entries
  else
    let
      availEntries = intercalate ", " (map _.name cfg0.entries)
      availGroups =
        if Array.null cfg0.entryGroups then ""
        else "; groups: " <> intercalate ", " (map _.name cfg0.entryGroups)
      expandToken depth tok =
        if depth > 4 then [ tok ]
        else case Array.find (\g -> g.name == tok) cfg0.entryGroups of
          Just grp -> Array.concatMap (expandToken (depth + 1)) grp.members
          Nothing -> [ tok ]
      expandedNames = Array.concatMap (expandToken 0) opts.entriesOverride
      deduped = foldl
        (\acc name ->
          if Set.member name acc.seen then acc
          else { seen: Set.insert name acc.seen, list: Array.snoc acc.list name }
        )
        { seen: Set.empty, list: [] }
        expandedNames
      lookupAll = foldl
        (\acc name -> case acc of
          Left e -> Left e
          Right xs -> case Array.find (\e -> e.name == name) cfg0.entries of
            Just found -> Right (Array.snoc xs found)
            Nothing -> Left ("unknown entry '" <> name <> "' in --entries (available: " <> availEntries <> availGroups <> ")")
        )
        (Right [])
        deduped.list
    in
      lookupAll

emitSharedJsModules
  :: ToolPaths
  -> String
  -> OptionalManifests
  -> Array Module
  -> Effect (Either String Int)
emitSharedJsModules tools projDir manifests mods = do
  let sharedJsDir = sharedJsDirPath projDir
  let
    needsJsFfiSwap = Array.any (\m -> jsFfiOverridePath tools TargetJS m.moduleName /= Nothing) mods
  stdlibRes <-
    if needsJsFfiSwap then ensureTargetStdlibCache tools projDir TargetJS
    else pure (Right "")
  case stdlibRes of
    Left err -> pure (Left err)
    Right stdlibDir -> do
      let
        needsAffSwap = Array.any
          (\m -> isAffMod m.moduleName && String.contains (Pattern tools.goStdlibPrefix) m.modulePath)
          mods
      affRes <-
        if needsAffSwap then ensureTargetAffCache tools TargetJS
        else pure (Right "")
      case affRes of
        Left err -> pure (Left err)
        Right affDir -> do
          let modKeySet = Set.fromFoldable (map (\m -> intercalate "." m.moduleName) mods)
          let
            classifyMod m = do
              let modKey = intercalate "." m.moduleName
              let destPath = sharedJsDir <> "/" <> modKey <> "/corefn.json"
              let jsFfiOverride = jsFfiOverridePath tools TargetJS m.moduleName
              if isAffMod m.moduleName && affDir /= "" then do
                let cachedAffPath = affDir <> "/" <> modKey <> "/corefn.json"
                exists <- Host.fileExists cachedAffPath
                if exists then
                  pure (EmitCopy { src: cachedAffPath, dst: destPath })
                else
                  pure (EmitWrite destPath m)
              else if jsFfiOverride /= Nothing && stdlibDir /= "" then do
                let cachedPath = stdlibDir <> "/" <> modKey <> "/corefn.json"
                exists <- Host.fileExists cachedPath
                if exists then
                  pure (EmitCopy { src: cachedPath, dst: destPath })
                else case jsFfiOverride of
                  Just p -> pure (EmitWrite destPath (m { modulePath = p }))
                  Nothing -> pure (EmitWrite destPath m)
              else do
                let
                  mAdj = case jsFfiOverride of
                    Just p -> m { modulePath = p }
                    Nothing -> m
                pure (EmitWrite destPath mAdj)

          planItems <- traverseEffectMap classifyMod mods
          extraAffCopies <-
            if needsAffSwap && affDir /= "" then
              traverseEffectMap
                (\k ->
                  if Set.member k modKeySet then pure Nothing
                  else do
                    let src = affDir <> "/" <> k <> "/corefn.json"
                    ok <- Host.fileExists src
                    pure (if ok then Just { src, dst: sharedJsDir <> "/" <> k <> "/corefn.json" } else Nothing)
                )
                affSupportModKeys
            else pure []
          let
            allCopies = extractPlanCopies planItems <> Array.catMaybes extraAffCopies
          Host.copyCoreFnBatch allCopies
          let toWrite = extractPlanWrites planItems
          changedCount <- writeEncodedModulesChunked _.path (\item -> rewriteJsSafeObjStMod item.mod') toWrite
          void (Host.writeFileIfChanged (sharedJsDir <> "/package.json") "{\n  \"type\": \"module\"\n}\n")
          symErr <-
            if manifests.nodeModules /= "" then
              Host.ensureRelativeSymlink (sharedJsDir <> "/node_modules") manifests.nodeModules
            else pure ""
          if symErr /= "" then pure (Left symErr)
          else pure (Right changedCount)

jsRootModulesForEntries :: Array PlannedEntry -> Array String
jsRootModulesForEntries plannedEntries =
  Array.sort $ Array.nub $ Array.mapMaybe
    (\pe -> map _.entryModule (Array.find (\sl -> sl.target == TargetJS) pe.meta.slices))
    plannedEntries

rootsCoveredBy :: String -> Array String -> Boolean
rootsCoveredBy prevRootsRaw curRoots =
  let trimmed = String.trim prevRootsRaw
  in
    if trimmed == "" then true
    else
      let prevSet = Set.fromFoldable (Array.filter (_ /= "") (String.split (Pattern ",") trimmed))
      in Array.all (\r -> Set.member r prevSet) curRoots

compileSharedJsPool
  :: ToolPaths
  -> String
  -> Boolean
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> Array String
  -> Effect (Either String Unit)
compileSharedJsPool tools projDir devMode quiet daemonMode sharedRoots = do
  let sharedJsDir = sharedJsDirPath projDir
  let profileMarker = sharedJsDir <> "/.octo-js-profile"
  let rootsMarker = sharedJsDir <> "/.octo-js-roots"
  let profileFlag = if devMode then "--dev" else "--release"
  Host.removeAll profileMarker
  Host.removeAll rootsMarker
  dFlags <- daemonFlagsForBackend projDir "js" tools.purjsBin daemonMode
  supportsRoots <-
    if not devMode && not (Array.null sharedRoots) then
      Host.backendSupportsFlag tools.purjsBin "--roots"
    else pure false
  let
    sortedRoots = Array.sort (Array.nub sharedRoots)
    rootsCsv = intercalate "," sortedRoots
    rootsFlags = if supportsRoots && rootsCsv /= "" then [ "--roots", rootsCsv ] else []
    rootsTag = if supportsRoots then rootsCsv else ""
  if not quiet then
    if Array.null rootsFlags then
      MuHost.printErrLine "[octopurs] compiling shared js pool..."
    else
      MuHost.printErrLine ("[octopurs] compiling shared js pool (Purlog multi-root: " <> show (Array.length sortedRoots) <> " entries)...")
  else pure unit
  res <- Host.runCommand tools.purjsBin ([ "--from-corefn", profileFlag, "--output", sharedJsDir ] <> rootsFlags <> dFlags) projDir
  if res.code /= 0 then
    pure (Left ("[js shared pool build failed (exit " <> show res.code <> ")]:\n" <> res.stdout <> "\n" <> res.stderr))
  else do
    Host.writeFileUtf8 profileMarker (jsProfileTag devMode)
    Host.writeFileUtf8 rootsMarker rootsTag
    pure (Right unit)

compileLocalJsSlice
  :: ToolPaths
  -> String
  -> LocalJsJob
  -> Boolean
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> Effect (Either String Unit)
compileLocalJsSlice tools projDir job devMode quiet daemonMode = do
  let sharedJsDir = sharedJsDirPath projDir
  let profileFlag = if devMode then "--dev" else "--release"
  bakErr <- Host.backupDirsIfExist sharedJsDir job.localModKeys
  if bakErr /= "" then pure (Left bakErr)
  else do
    let
      pairs = map
        (\k ->
          { src: job.entryJsDir <> "/" <> k <> "/corefn.json"
          , dst: sharedJsDir <> "/" <> k <> "/corefn.json"
          }
        )
        job.localModKeys
    Host.copyCoreFnBatch pairs
    dFlags <- daemonFlagsForBackend projDir "js" tools.purjsBin daemonMode
    if not quiet then
      MuHost.printErrLine ("[octopurs] compiling entry-local js modules (" <> show (Array.length job.localModKeys) <> ") for " <> job.entryModule <> "...")
    else pure unit
    -- Do NOT pass `--main` against the multi-entry sharedJsDir: single-entry reachability
    -- pruning (e.g. Purlog.Demand + pruneStale) would delete sibling entries' compiled JS
    -- modules and strip shared exports needed by other entries in the shared pool.
    res <- Host.runCommand tools.purjsBin ([ "--from-corefn", profileFlag, "--output", sharedJsDir ] <> dFlags) projDir
    if res.code /= 0 then do
      Host.restoreBackedUpDirs sharedJsDir job.localModKeys
      pure (Left ("[js local build failed (exit " <> show res.code <> ")]:\n" <> res.stdout <> "\n" <> res.stderr))
    else do
      extErr <- Host.extractLocalJsModules sharedJsDir job.entryJsDir job.localModKeys
      if extErr /= "" then pure (Left extErr)
      else pure (Right unit)

planSharedPoolEntry
  :: ToolPaths
  -> String
  -> String
  -> BuildOptions
  -> Maybe SharedMuCtx
  -> Ref.Ref (Map.Map String Module)
  -> Effect (Either String PlannedEntry)
planSharedPoolEntry tools projDir entryLabel opts mSharedMu sharedModsRef = do
  cfg <- loadEffectiveConfig opts projDir
  daemonMode <- resolveBackendDaemonMode opts cfg
  emitPack <- resolveEmitCoreFnPack opts cfg
  libCapOk <-
    if cfg.libMode then Host.backendSupportsFlag tools.purustBin "--lib"
    else pure true
  let
    cfgValid =
      if not libCapOk then
        Left ("octopurs --lib requires a purust binary with --lib support (missing --lib flag in " <> tools.purustBin <> ")")
      else validateServerConfig cfg
  case cfgValid of
    Left err -> pure (Left err)
    Right _ -> do
      muOutDir <- resolveMuOutDir projDir cfg
      portMaps <-
        if cfg.singleTarget /= Nothing then pure Map.empty
        else discoverAllTargetPorts tools cfg projDir
      let buildDir = cfg.buildDir
      let binDir = buildDir <> "/bin"
      let splitCachePath = buildDir <> "/split-cache.json"
      let sharedJsDir = sharedJsDirPath projDir
      globs <- case mSharedMu of
        Just ctx -> pure ctx.globs
        Nothing -> collectSourceGlobs tools cfg projDir
      muRes1 <- case mSharedMu of
        Just ctx -> pure (Right ctx.cr)
        Nothing -> do
          let
            muOptsInc =
              (MuApi.defaultCompileOptions muOutDir)
                { emitCoreFnJson = false
                , skipSourceUsage = true
                , expandGlobs = true
                , forceAll = false
                , quiet = true
                , pruneFilter = Just (buildReachablePruneFilter cfg)
                }
          MuDefault.compileFiles muOptsInc globs
      case muRes1 of
        Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
        Right cr1 -> do
          mFast <-
            if Array.null cr1.cachedKeys then pure Nothing
            else do
              cache0 <- Host.loadSplitCache splitCachePath
              fastJsOk <- case Array.find (\sl -> sl.target == "js") cache0.slices of
                Nothing -> pure true
                Just jsl -> do
                  hasProf <- Host.fileExists (sharedJsDir <> "/.octo-js-profile")
                  if not hasProf then pure false
                  else if jsl.jsSharedOnly then
                    Host.fileExists (sharedJsDir <> "/" <> jsl.entryModule <> "/corefn.json")
                  else
                    Host.fileExists (buildDir <> "/corefn/js/" <> jsl.entryModule <> "/corefn.json")
              if not fastJsOk then pure Nothing
              else do
                mDirty <- tryFastSplitIncremental tools cfg portMaps muOutDir cache0 cr1.orderedKeys cr1.moduleEntries cr1.compiled
                pure (map (\d -> { cache: cache0, dirty: d }) mDirty)
          case mFast of
            Just fast -> do
              let cache = fast.cache
              manifests <- detectOptionalManifests projDir cfg
              if not opts.quiet then do
                MuHost.printErrLine ("[octopurs] mu incremental OK (0ms Octo.Split cache hit, " <> show (Array.length cache.slices) <> " runtimes, schema=" <> String.take 12 cache.schemaHash <> ")")
                traverseEffect (\h -> MuHost.printErrLine ("  " <> h)) cache.hints
              else pure unit
              let dirtyMap = foldl (\acc cm -> Map.insert cm.modKey cm.coreModule acc) Map.empty fast.dirty
              let dirtyKeys = map _.modKey fast.dirty
              prevSharedProfile <- Host.readFileUtf8 (sharedJsDir <> "/.octo-js-profile")
              let profileChanged = prevSharedProfile /= jsProfileTag opts.devMode
              let
                planOneSlice sl = case parseTarget sl.target of
                  Nothing -> pure (Left ("invalid cached target: " <> sl.target))
                  Just tgt -> do
                    let coreDir = buildDir <> "/corefn/" <> sl.target
                    let modSet = Set.fromFoldable sl.modKeys
                    let dirtyInSlice = Array.filter (\k -> Set.member k modSet) dirtyKeys
                    rawFfiHash <- Host.hashFilesList sl.ffiFiles
                    let curFfiHash = sliceProfileKey opts.devMode cfg sl.entryModule sl.isOrchestrator <> ":" <> rawFfiHash
                    if tgt == TargetJS then do
                      let localSet = Set.fromFoldable sl.jsLocalModKeys
                      let dirtySharedKeys = Array.filter (\k -> not (Set.member k localSet)) dirtyInSlice
                      let dirtyLocalKeys = Array.filter (\k -> Set.member k localSet) dirtyInSlice
                      let dirtySharedMods = Array.mapMaybe (\k -> Map.lookup k dirtyMap) dirtySharedKeys
                      let dirtyLocalMods = Array.mapMaybe (\k -> map (\m -> { path: coreDir <> "/" <> k <> "/corefn.json", mod': m }) (Map.lookup k dirtyMap)) dirtyLocalKeys
                      void (writeEncodedModulesChunked _.path (\it -> rewriteJsSafeObjStMod it.mod') dirtyLocalMods)
                      let outArtifact = if sl.jsSharedOnly then sharedJsDir <> "/" <> sl.entryModule <> "/index.js" else coreDir <> "/" <> sl.entryModule <> "/index.js"
                      outExists <- Host.fileExists outArtifact
                      let sharedDirty = not (Array.null dirtySharedKeys) || profileChanged || (sl.jsSharedOnly && (curFfiHash /= sl.ffiHash || not outExists))
                      let localJobBase = { entryJsDir: coreDir, entryModule: sl.entryModule, localModKeys: sl.jsLocalModKeys }
                      let localJs =
                            if sl.jsSharedOnly then Nothing
                            else if not (Array.null dirtyInSlice) || curFfiHash /= sl.ffiHash || not outExists || profileChanged then Just localJobBase
                            else Nothing
                      let localJsFallback = if sl.jsSharedOnly then Nothing else Just localJobBase
                      let hashWrite = { hashPath: buildDir <> "/slice-hashes/js.sha256", hash: curFfiHash }
                      pure (Right
                        { updatedSlice: sl { ffiHash = curFfiHash }
                        , sharedMods: dirtySharedMods
                        , sharedDirty
                        , localJs
                        , localJsFallback
                        , mWorkerJob: Nothing
                        , mCmd: Nothing
                        , mRename: Nothing
                        , mHashWrite: Just hashWrite
                        , mHashJob: Nothing
                        })
                    else do
                      let outArtifact = sliceOutArtifact projDir binDir coreDir cfg tgt sl.entryModule
                      outExists <- Host.fileExists outArtifact
                      if Array.null dirtyInSlice && curFfiHash == sl.ffiHash && outExists then do
                        if not opts.quiet then
                          MuHost.printErrLine ("[octopurs] slice cache hit: " <> sl.target <> " (0ms)")
                        else pure unit
                        pure (Right
                          { updatedSlice: sl
                          , sharedMods: []
                          , sharedDirty: false
                          , localJs: Nothing
                          , localJsFallback: Nothing
                          , mWorkerJob: Nothing
                          , mCmd: Nothing
                          , mRename: Nothing
                          , mHashWrite: Nothing
                          , mHashJob: Nothing
                          })
                      else do
                        goModErr <-
                          if tgt == TargetGo && manifests.goMod /= "" then Host.stageGoMod manifests.goMod coreDir
                          else pure ""
                        if goModErr /= "" then pure (Left goModErr)
                        else do
                          dirtyModsPrepared <- traverseEffectMap
                            (\k -> case Map.lookup k dirtyMap of
                              Nothing -> pure { path: "", mod': Nothing }
                              Just m -> do
                                let destPath = coreDir <> "/" <> k <> "/corefn.json"
                                let pMap = case Map.lookup tgt portMaps of
                                      Just pm -> pm
                                      Nothing -> Map.empty
                                mFinal <-
                                  if cfg.singleTarget == Nothing && isOverlayTarget tgt then
                                    case resolvePortPursPath tools pMap m.modulePath of
                                      Just info | info.portPurs /= m.modulePath -> do
                                        ok <- Host.fileExists info.portPurs
                                        pure (if ok then m { modulePath = info.portPurs } else m)
                                      _ -> pure m
                                  else pure m
                                pure { path: destPath, mod': Just mFinal }
                            )
                            dirtyInSlice
                          let
                            dirtyReady = Array.mapMaybe
                              (\it -> map (\m -> { path: it.path, mod': m }) it.mod')
                              dirtyModsPrepared
                            prepMod m =
                            if tgt == TargetErl then eraseTypeLamMod m
                            else if tgt == TargetJS || tgt == TargetBrowser then rewriteJsSafeObjStMod m
                            else m
                          void (writeEncodedModulesChunked _.path (\it -> prepMod it.mod') dirtyReady)
                          if tgt == TargetRust && cfg.libMode then
                            void (Host.writeFileIfChanged (cfg.libOutDir <> "/Cargo.toml") (rustLibCargoToml cfg))
                          else pure unit
                          builtCmd <- makeBackendCmd tools projDir binDir coreDir opts.devMode daemonMode cfg manifests tgt sl.entryModule
                          let hashPath = buildDir <> "/slice-hashes/" <> sl.target <> ".sha256"
                          let sliceKey = sliceProfileKey opts.devMode cfg sl.entryModule sl.isOrchestrator
                          let extraFiles = extraFilesForTarget projDir manifests tgt
                          if isCacheableWorkerTarget cfg tgt then
                            let
                              wj =
                                { targetStr: sl.target
                                , backendBin: backendBinForTarget tools tgt
                                , coreDir
                                , sliceKey
                                , extraFiles
                                , outArtifact
                                , hashPath
                                , cmd: builtCmd.cmd
                                , mRename: builtCmd.rename
                                }
                            in
                              pure (Right
                                { updatedSlice: sl { ffiHash = curFfiHash }
                                , sharedMods: []
                                , sharedDirty: false
                                , localJs: Nothing
                                , localJsFallback: Nothing
                                , mWorkerJob: Just wj
                                , mCmd: Nothing
                                , mRename: Nothing
                                , mHashWrite: Nothing
                                , mHashJob: Nothing
                                })
                          else do
                            let hj = { hashPath, coreDir, sliceKey, extraFiles }
                            pure (Right
                              { updatedSlice: sl { ffiHash = curFfiHash }
                              , sharedMods: []
                              , sharedDirty: false
                              , localJs: Nothing
                              , localJsFallback: Nothing
                              , mWorkerJob: Nothing
                              , mCmd: Just builtCmd.cmd
                              , mRename: builtCmd.rename
                              , mHashWrite: Nothing
                              , mHashJob: Just hj
                              })

              slicePlansRes <- traverseEffectMap planOneSlice cache.slices
              let
                collected = foldl
                  (\acc r -> case acc of
                    Left e -> Left e
                    Right st -> case r of
                      Left e -> Left e
                      Right p -> Right
                        { slices: Array.snoc st.slices p.updatedSlice
                        , sharedMods: st.sharedMods <> p.sharedMods
                        , sharedDirty: st.sharedDirty || p.sharedDirty
                        , localJs: case p.localJs of
                            Just j -> Just j
                            Nothing -> st.localJs
                        , localJsFallback: case p.localJsFallback of
                            Just j -> Just j
                            Nothing -> st.localJsFallback
                        , workerJobs: case p.mWorkerJob of
                            Just w -> Array.snoc st.workerJobs w
                            Nothing -> st.workerJobs
                        , cmds: case p.mCmd of
                            Just c -> Array.snoc st.cmds c
                            Nothing -> st.cmds
                        , renames: case p.mRename of
                            Just rn -> Array.snoc st.renames rn
                            Nothing -> st.renames
                        , hashWrites: case p.mHashWrite of
                            Just hw -> Array.snoc st.hashWrites hw
                            Nothing -> st.hashWrites
                        , deferredHashes: case p.mHashJob of
                            Just hj -> Array.snoc st.deferredHashes hj
                            Nothing -> st.deferredHashes
                        }
                  )
                  (Right
                    { slices: []
                    , sharedMods: []
                    , sharedDirty: false
                    , localJs: Nothing
                    , localJsFallback: Nothing
                    , workerJobs: []
                    , cmds: []
                    , renames: []
                    , hashWrites: []
                    , deferredHashes: []
                    })
                  slicePlansRes
              case collected of
                Left err -> pure (Left err)
                Right plan -> do
                  Ref.modify_ (\acc -> foldl (\m mod' -> Map.insert (intercalate "." mod'.moduleName) mod' m) acc plan.sharedMods) sharedModsRef
                  let meta = splitCacheToMeta cache
                  let
                    allCacheSet = Set.fromFoldable cache.allModKeys
                    updatedDigests = Array.mapMaybe
                      (\e -> if Set.member e.name allCacheSet then Just { k: e.name, v: e.digest } else Nothing)
                      cr1.moduleEntries
                  pure (Right
                    { entryName: entryLabel
                    , projDir
                    , binDir
                    , splitCachePath
                    , cfg
                    , manifests
                    , meta
                    , opts
                    , sharedDirty: plan.sharedDirty
                    , localJs: plan.localJs
                    , localJsFallback: plan.localJsFallback
                    , nonJsWorkerJobs: plan.workerJobs
                    , nonJsCmds: plan.cmds
                    , nonJsRenames: plan.renames
                    , nonJsHashWrites: plan.hashWrites
                    , nonJsDeferredHashes: plan.deferredHashes
                    , saveSplitCache: Host.saveSplitCache splitCachePath (cache { slices = plan.slices, modDigests = updatedDigests })
                    })
            Nothing -> do
              fullRes <-
                if Array.null cr1.cachedKeys then
                  pure (Right { coreMods: map _.coreModule cr1.compiled, moduleEntries: cr1.moduleEntries })
                else case mSharedMu of
                  Just ctx -> do
                    mCachedFull <- Ref.read ctx.fullModsRef
                    case mCachedFull of
                      Just mods -> pure (Right { coreMods: mods, moduleEntries: cr1.moduleEntries })
                      Nothing -> do
                        let
                          muOptsFull =
                            (MuApi.defaultCompileOptions muOutDir)
                              { emitCoreFnJson = false
                              , skipSourceUsage = true
                              , expandGlobs = true
                              , forceAll = true
                              , skipCacheWrite = true
                              , quiet = true
                              , pruneFilter = Just (buildReachablePruneFilterForRoots ctx.entryModNames cfg.wgslKernels)
                              }
                        r2 <- MuDefault.compileFiles muOptsFull globs
                        case r2 of
                          Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
                          Right cr2 -> do
                            let mods = map _.coreModule cr2.compiled
                            Ref.write (Just mods) ctx.fullModsRef
                            pure (Right { coreMods: mods, moduleEntries: cr1.moduleEntries })
                  Nothing -> do
                    let
                      muOptsFull =
                        (MuApi.defaultCompileOptions muOutDir)
                          { emitCoreFnJson = false
                          , skipSourceUsage = true
                          , expandGlobs = true
                          , forceAll = true
                          , skipCacheWrite = true
                          , quiet = true
                          , pruneFilter = Just (buildReachablePruneFilter cfg)
                          }
                    r2 <- MuDefault.compileFiles muOptsFull globs
                    case r2 of
                      Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
                      Right cr2 -> pure (Right { coreMods: map _.coreModule cr2.compiled, moduleEntries: cr1.moduleEntries })
              case fullRes of
                Left err -> pure (Left err)
                Right full -> do
                  let coreMods = full.coreMods
                  jsFfiDeps <- buildJsFfiDepsMap coreMods
                  incompatForeigns <-
                    if cfg.singleTarget /= Nothing then pure Map.empty
                    else buildIncompatForeigns tools portMaps coreMods
                  case runSplitForConfig jsFfiDeps incompatForeigns cfg coreMods of
                    Left err -> pure (Left err)
                    Right sr -> do
                      if not opts.quiet then do
                        case cfg.singleTarget of
                          Just st ->
                            MuHost.printErrLine ("[octopurs] mu + single-target (" <> targetName st <> ") OK (0 endpoints, 1 runtime, 0 IPC, schema=" <> String.take 12 sr.schemaHash <> ")")
                          Nothing -> do
                            MuHost.printErrLine ("[octopurs] mu + Octo.Split OK (" <> show (Array.length sr.endpoints) <> " endpoints, " <> show (Array.length sr.slices) <> " runtimes, schema=" <> String.take 12 sr.schemaHash <> ")")
                            traverseEffect (\h -> MuHost.printErrLine ("  " <> h)) sr.hints
                      else pure unit
                      manifests <- detectOptionalManifests projDir cfg
                      let reachableCoreMods = filterReachableCoreMods jsFfiDeps cfg coreMods
                      let cacheModKeys = map (\m -> intercalate "." m.moduleName) reachableCoreMods
                      jsInfo <- case Array.find (\sl -> sl.target == TargetJS) sr.slices of
                        Nothing -> pure
                          { jsLocalSet: Set.empty
                          , jsSharedOnly: false
                          , sharedMods: []
                          , sharedDirty: false
                          , localJs: Nothing
                          , localJsFallback: Nothing
                          , jsHashWrites: []
                          }
                        Just jsl -> do
                          let localSet = computeJsEntryLocalKeys jsFfiDeps sr.rewrittenModKeys jsl.trimmedKeys jsl
                          let jsSharedOnly = Set.isEmpty localSet
                          let localModKeys = Array.fromFoldable localSet
                          let sharedMods = Array.filter (\m -> not (Set.member (intercalate "." m.moduleName) localSet)) jsl.modules
                          let localMods = Array.filter (\m -> Set.member (intercalate "." m.moduleName) localSet) jsl.modules
                          let coreDir = buildDir <> "/corefn/js"
                          let entryStr = intercalate "." jsl.entryModule
                          localChanged <-
                            if jsSharedOnly then pure 0
                            else
                              writeEncodedModulesChunked (\m -> coreDir <> "/" <> intercalate "." m.moduleName <> "/corefn.json") rewriteJsSafeObjStMod localMods
                          if emitPack then
                            void (CoreFnPack.writeCoreFnPack jsl.modules (coreDir <> "/corefn.pack"))
                          else pure unit
                          let ffiFiles = collectSliceFfiFiles tools portMaps projDir manifests jsl
                          rawFfiHash <- Host.hashFilesList ffiFiles
                          let curFfiHash = sliceProfileKey opts.devMode cfg entryStr jsl.isOrchestrator <> ":" <> rawFfiHash
                          let hashPath = buildDir <> "/slice-hashes/js.sha256"
                          prevHash <- Host.readFileUtf8 hashPath
                          prevSharedProfile <- Host.readFileUtf8 (sharedJsDir <> "/.octo-js-profile")
                          let profileChanged = prevSharedProfile /= jsProfileTag opts.devMode
                          let outArtifact = if jsSharedOnly then sharedJsDir <> "/" <> entryStr <> "/index.js" else coreDir <> "/" <> entryStr <> "/index.js"
                          outExists <- Host.fileExists outArtifact
                          let ffiChanged = prevHash /= curFfiHash
                          let sharedDirty = profileChanged || (jsSharedOnly && (not outExists || ffiChanged))
                          let localJobBase = { entryJsDir: coreDir, entryModule: entryStr, localModKeys }
                          let localJs =
                                if jsSharedOnly then Nothing
                                else if not outExists || profileChanged || ffiChanged || localChanged > 0 then Just localJobBase
                                else Nothing
                          let localJsFallback = if jsSharedOnly then Nothing else Just localJobBase
                          pure
                            { jsLocalSet: localSet
                            , jsSharedOnly
                            , sharedMods
                            , sharedDirty
                            , localJs
                            , localJsFallback
                            , jsHashWrites: [ { hashPath, hash: curFfiHash } ]
                            }
                      let nonJsSr = sr { slices = Array.filter (\sl -> sl.target /= TargetJS) sr.slices }
                      nonJsRes <- buildCommandsForSlices tools portMaps projDir binDir opts.devMode opts.quiet daemonMode emitPack cfg manifests nonJsSr coreMods
                      case nonJsRes of
                        Left err -> pure (Left err)
                        Right nonJsPlan -> do
                          Ref.modify_ (\acc -> foldl (\m mod' -> Map.insert (intercalate "." mod'.moduleName) mod' m) acc jsInfo.sharedMods) sharedModsRef
                          let meta = splitResultToMeta jsInfo.jsSharedOnly sr
                          sc <- buildSplitCacheData tools portMaps projDir cfg opts.devMode manifests jsInfo.jsLocalSet cacheModKeys full.moduleEntries coreMods sr
                          pure (Right
                            { entryName: entryLabel
                            , projDir
                            , binDir
                            , splitCachePath
                            , cfg
                            , manifests
                            , meta
                            , opts
                            , sharedDirty: jsInfo.sharedDirty
                            , localJs: jsInfo.localJs
                            , localJsFallback: jsInfo.localJsFallback
                            , nonJsWorkerJobs: nonJsPlan.workerJobs
                            , nonJsCmds: nonJsPlan.cmds
                            , nonJsRenames: nonJsPlan.renames
                            , nonJsHashWrites: jsInfo.jsHashWrites <> nonJsPlan.hashWrites
                            , nonJsDeferredHashes: nonJsPlan.deferredHashes
                            , saveSplitCache: Host.saveSplitCache splitCachePath sc
                            })

emitAndFinalizeSharedPoolPlan
  :: ToolPaths
  -> String
  -> Boolean
  -> Boolean
  -> Array PlannedEntry
  -> Ref.Ref (Map.Map String Module)
  -> Effect (Either String PreparedSharedPoolBatch)
emitAndFinalizeSharedPoolPlan tools projDir devMode quiet plannedEntries sharedModsRef = do
  sharedModsMap <- Ref.read sharedModsRef
  Ref.write Map.empty sharedModsRef
  let
    sharedModKeys = Set.fromFoldable (Map.keys sharedModsMap)
    anySharedDirty = Array.any _.sharedDirty plannedEntries
    hasAnySharedJs = not (Map.isEmpty sharedModsMap) || anySharedDirty
  if not hasAnySharedJs then
    pure (Right { plannedEntries, needSharedCompile: false, sharedModKeys })
  else case Array.index plannedEntries 0 of
    Nothing -> pure (Right { plannedEntries, needSharedCompile: false, sharedModKeys })
    Just firstEntry -> do
      emitRes <- emitSharedJsModules tools projDir firstEntry.manifests (Array.fromFoldable (Map.values sharedModsMap))
      case emitRes of
        Left err -> pure (Left err)
        Right changedCount -> do
          let sharedJsDir = sharedJsDirPath projDir
          prevProf <- Host.readFileUtf8 (sharedJsDir <> "/.octo-js-profile")
          prevRoots <- Host.readFileUtf8 (sharedJsDir <> "/.octo-js-roots")
          let curJsRoots = jsRootModulesForEntries plannedEntries
          let rootsUncovered = not devMode && not (rootsCoveredBy prevRoots curJsRoots)
          let needCompile = anySharedDirty || changedCount > 0 || prevProf /= jsProfileTag devMode || rootsUncovered
          if not needCompile && not quiet then
            MuHost.printErrLine "[octopurs] shared js pool up-to-date (0ms early cutoff)"
          else pure unit
          pure (Right { plannedEntries, needSharedCompile: needCompile, sharedModKeys })

prepareSingleSharedPool
  :: ToolPaths
  -> String
  -> BuildOptions
  -> Maybe SharedMuCtx
  -> Effect (Either String PreparedSharedPoolBatch)
prepareSingleSharedPool tools projDir opts mSharedMu = do
  sharedModsRef <- Ref.new Map.empty
  planRes <- planSharedPoolEntry tools projDir opts.entryNameOverride opts mSharedMu sharedModsRef
  case planRes of
    Left err -> pure (Left err)
    Right pe ->
      emitAndFinalizeSharedPoolPlan tools projDir opts.devMode opts.quiet [ pe ] sharedModsRef

prepareAllEntriesSharedPool
  :: ToolPaths
  -> String
  -> ProjectConfig
  -> Array NamedEntrySpec
  -> BuildOptions
  -> Effect (Either String PreparedSharedPoolBatch)
prepareAllEntriesSharedPool tools projDir cfg0 selectedEntries opts = do
  muOutDir <- resolveMuOutDir projDir cfg0
  globs <- collectSourceGlobs tools cfg0 projDir
  let entryModNames = map (\e -> intercalate "." e.entryModule) selectedEntries
  let
    muOptsShared =
      (MuApi.defaultCompileOptions muOutDir)
        { emitCoreFnJson = false
        , skipSourceUsage = true
        , expandGlobs = true
        , forceAll = false
        , quiet = true
        , pruneFilter = Just (buildReachablePruneFilterForRoots entryModNames cfg0.wgslKernels)
        }
  muRes <- MuDefault.compileFiles muOptsShared globs
  case muRes of
    Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
    Right sharedCr -> do
      fullModsRef <- Ref.new Nothing
      sharedModsRef <- Ref.new Map.empty
      let sharedCtx = { cr: sharedCr, globs, entryModNames, fullModsRef }
      let
        planAll i acc
          | i >= Array.length selectedEntries = pure (Right (Array.fromFoldable (List.reverse acc)))
          | otherwise = case Array.index selectedEntries i of
              Nothing -> pure (Right (Array.fromFoldable (List.reverse acc)))
              Just ent -> do
                if not opts.quiet then
                  MuHost.printErrLine ("[octopurs] planning entry '" <> ent.name <> "' (" <> intercalate "." ent.entryModule <> ")...")
                else pure unit
                let eOpts = opts { allEntries = false, entriesOverride = [], entryNameOverride = ent.name, mainOverride = "", buildDirOverride = "" }
                r <- planSharedPoolEntry tools projDir ent.name eOpts (Just sharedCtx) sharedModsRef
                case r of
                  Left err -> pure (Left ("[" <> ent.name <> "] " <> err))
                  Right pe -> planAll (i + 1) (Cons pe acc)
      plannedRes <- planAll 0 Nil
      Ref.write Nothing fullModsRef
      case plannedRes of
        Left err -> pure (Left err)
        Right plannedEntries ->
          emitAndFinalizeSharedPoolPlan tools projDir opts.devMode opts.quiet plannedEntries sharedModsRef

type HashedLocalJsJob =
  { entryIdx :: Int
  , entryName :: String
  , job :: LocalJsJob
  , modHashes :: Array { k :: String, h :: String }
  }

collectUniqueStagePairs :: String -> Array HashedLocalJsJob -> { keys :: Array String, pairs :: Array Host.CopyPair }
collectUniqueStagePairs sharedJsDir hjobs =
  let
    step acc hj =
      foldl
        (\st k ->
          if Set.member k st.seen then st
          else
            { seen: Set.insert k st.seen
            , keys: Array.snoc st.keys k
            , pairs: Array.snoc st.pairs
                { src: hj.job.entryJsDir <> "/" <> k <> "/corefn.json"
                , dst: sharedJsDir <> "/" <> k <> "/corefn.json"
                }
            }
        )
        acc
        hj.job.localModKeys
    res = foldl step { seen: Set.empty, keys: [], pairs: [] } hjobs
  in
    { keys: res.keys, pairs: res.pairs }

partitionConflictFreeJsBatches :: Array HashedLocalJsJob -> Array (Array HashedLocalJsJob)
partitionConflictFreeJsBatches = foldl insertJob []
  where
  fitsBatch :: Array HashedLocalJsJob -> HashedLocalJsJob -> Boolean
  fitsBatch batch hj =
    let
      batchMap = foldl
        (\acc item -> foldl (\m mh -> Map.insert mh.k mh.h m) acc item.modHashes)
        Map.empty
        batch
    in
      Array.all
        (\mh -> case Map.lookup mh.k batchMap of
          Nothing -> true
          Just existing -> existing == mh.h
        )
        hj.modHashes

  insertJob :: Array (Array HashedLocalJsJob) -> HashedLocalJsJob -> Array (Array HashedLocalJsJob)
  insertJob batches hj = go 0
    where
    go i
      | i >= Array.length batches = Array.snoc batches [ hj ]
      | otherwise = case Array.index batches i of
          Just b | fitsBatch b hj ->
            case Array.updateAt i (Array.snoc b hj) batches of
              Just updated -> updated
              Nothing -> Array.snoc batches [ hj ]
          _ -> go (i + 1)

compileLocalJsBatch
  :: ToolPaths
  -> String
  -> Array HashedLocalJsJob
  -> Boolean
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> Effect (Either String Unit)
compileLocalJsBatch tools projDir batch devMode quiet daemonMode =
  case Array.index batch 0 of
    Nothing -> pure (Right unit)
    Just only | Array.length batch == 1 ->
      compileLocalJsSlice tools projDir only.job devMode quiet daemonMode
    _ -> do
      let sharedJsDir = sharedJsDirPath projDir
      let profileFlag = if devMode then "--dev" else "--release"
      let staged = collectUniqueStagePairs sharedJsDir batch
      bakErr <- Host.backupDirsIfExist sharedJsDir staged.keys
      if bakErr /= "" then pure (Left bakErr)
      else do
        Host.copyCoreFnBatch staged.pairs
        dFlags <- daemonFlagsForBackend projDir "js" tools.purjsBin daemonMode
        if not quiet then
          MuHost.printErrLine
            ("[octopurs] compiling entry-local js batch (" <> show (Array.length batch) <> " entries, " <> show (Array.length staged.keys) <> " unique modules)...")
        else pure unit
        res <- Host.runCommand tools.purjsBin ([ "--from-corefn", profileFlag, "--output", sharedJsDir ] <> dFlags) projDir
        if res.code /= 0 then do
          Host.restoreBackedUpDirs sharedJsDir staged.keys
          pure (Left ("[js local batch build failed (exit " <> show res.code <> ")]:\n" <> res.stdout <> "\n" <> res.stderr))
        else do
          let extractJobs = map (\hj -> { entryJsDir: hj.job.entryJsDir, localModKeys: hj.job.localModKeys }) batch
          extErr <- Host.extractLocalJsBatch sharedJsDir extractJobs staged.keys
          if extErr /= "" then pure (Left extErr)
          else pure (Right unit)

executeSharedPoolBatch
  :: ToolPaths
  -> String
  -> Boolean
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> PreparedSharedPoolBatch
  -> Effect (Either String (Array { name :: String, built :: BuiltArtifacts }))
executeSharedPoolBatch tools projDir devMode quiet daemonMode prep = do
  let plannedEntries = prep.plannedEntries
  let sharedJsDir = sharedJsDirPath projDir
  let
    neededRaw = Array.mapMaybe
      (\(Tuple idx pe) ->
        let
          mJob = case pe.localJs of
            Just j -> Just j
            Nothing -> if prep.needSharedCompile then pe.localJsFallback else Nothing
        in map (\job -> { entryIdx: idx, entryName: pe.entryName, job }) mJob
      )
      (Array.mapWithIndex Tuple plannedEntries)
  hashedNeeded <- traverseEffectMap
    (\item -> do
      hashes <- traverseEffectMap
        (\k -> do
          h <- Host.hashFileSha256 (item.job.entryJsDir <> "/" <> k <> "/corefn.json")
          pure { k, h }
        )
        item.job.localModKeys
      pure { entryIdx: item.entryIdx, entryName: item.entryName, job: item.job, modHashes: hashes }
    )
    neededRaw

  -- When compiling the shared JS pool, piggyback any local JS jobs whose module keys
  -- do not collide with sharedModKeys, existing sharedJsDir modules, or each other.
  -- This avoids redundant full scans of the shared JS pool on cold multi-entry builds.
  piggyRes <-
    if not prep.needSharedCompile || Array.null hashedNeeded then
      pure { piggyJobs: [], remainingJobs: hashedNeeded }
    else do
      let
        step acc hj = do
          let
            inShared = Array.any (\mh -> mh.h == "" || Set.member mh.k prep.sharedModKeys) hj.modHashes
            conflictsPiggy = Array.any
              (\mh -> case Map.lookup mh.k acc.hashMap of
                Nothing -> false
                Just prev -> prev /= mh.h
              )
              hj.modHashes
          if inShared || conflictsPiggy then
            pure (acc { remainingJobs = Array.snoc acc.remainingJobs hj })
          else do
            existsFlags <- traverseEffectMap (\k -> Host.fileExists (sharedJsDir <> "/" <> k <> "/corefn.json")) hj.job.localModKeys
            if Array.any identity existsFlags then
              pure (acc { remainingJobs = Array.snoc acc.remainingJobs hj })
            else
              let hashMap' = foldl (\m mh -> Map.insert mh.k mh.h m) acc.hashMap hj.modHashes
              in pure { piggyJobs: Array.snoc acc.piggyJobs hj, remainingJobs: acc.remainingJobs, hashMap: hashMap' }
        goP i acc
          | i >= Array.length hashedNeeded = pure { piggyJobs: acc.piggyJobs, remainingJobs: acc.remainingJobs }
          | otherwise = case Array.index hashedNeeded i of
              Nothing -> pure { piggyJobs: acc.piggyJobs, remainingJobs: acc.remainingJobs }
              Just hj -> step acc hj >>= goP (i + 1)
      goP 0 { piggyJobs: [], remainingJobs: [], hashMap: Map.empty }

  let
    batchSharedRoots =
      if not devMode && Array.length plannedEntries > 1 && Array.null piggyRes.remainingJobs then
        jsRootModulesForEntries plannedEntries
      else []

  sharedCompileRes <-
    if not prep.needSharedCompile then pure (Right unit)
    else if Array.null piggyRes.piggyJobs then do
      cRes <- compileSharedJsPool tools projDir devMode quiet daemonMode batchSharedRoots
      case cRes of
        Left err -> do
          traverseEffect (\pe -> Host.removeAll pe.splitCachePath) plannedEntries
          pure (Left err)
        Right _ -> pure (Right unit)
    else do
      let staged = collectUniqueStagePairs sharedJsDir piggyRes.piggyJobs
      Host.copyCoreFnBatch staged.pairs
      cRes <- compileSharedJsPool tools projDir devMode quiet daemonMode batchSharedRoots
      case cRes of
        Left err -> do
          traverseEffect (\k -> Host.removeAll (sharedJsDir <> "/" <> k)) staged.keys
          traverseEffect (\pe -> Host.removeAll pe.splitCachePath) plannedEntries
          pure (Left err)
        Right _ -> do
          let extractJobs = map (\hj -> { entryJsDir: hj.job.entryJsDir, localModKeys: hj.job.localModKeys }) piggyRes.piggyJobs
          extErr <- Host.extractLocalJsBatch sharedJsDir extractJobs staged.keys
          if extErr /= "" then do
            traverseEffect (\pe -> Host.removeAll pe.splitCachePath) plannedEntries
            pure (Left extErr)
          else pure (Right unit)

  case sharedCompileRes of
    Left err -> pure (Left err)
    Right _ -> do
      let postBatches = partitionConflictFreeJsBatches piggyRes.remainingJobs
      let
        runPostBatches i
          | i >= Array.length postBatches = pure (Right unit)
          | otherwise = case Array.index postBatches i of
              Nothing -> pure (Right unit)
              Just batch -> do
                r <- compileLocalJsBatch tools projDir batch devMode quiet daemonMode
                case r of
                  Left err -> do
                    traverseEffect (\pe -> Host.removeAll pe.splitCachePath) plannedEntries
                    pure (Left err)
                  Right _ -> runPostBatches (i + 1)
      postRes <- runPostBatches 0
      case postRes of
        Left err -> pure (Left err)
        Right _ -> do
          let
            finishOne pe = do
              nonJsRes <- executeNonJsWithWorkerCache
                pe.projDir
                quiet
                pe.nonJsWorkerJobs
                pe.nonJsCmds
                pe.nonJsRenames
                pe.nonJsHashWrites
                pe.nonJsDeferredHashes
              case nonJsRes of
                Left err -> do
                  Host.removeAll pe.splitCachePath
                  pure (Left (if pe.entryName == "" then err else "[" <> pe.entryName <> "] " <> err))
                Right _ -> do
                  pe.saveSplitCache
                  finRes <- finalizeBuild pe.projDir pe.binDir pe.cfg pe.manifests pe.meta pe.opts
                  pure (map (\b -> { name: pe.entryName, built: b }) finRes)

            goFinish i acc
              | i >= Array.length plannedEntries = pure (Right (Array.fromFoldable (List.reverse acc)))
              | otherwise = case Array.index plannedEntries i of
                  Nothing -> pure (Right (Array.fromFoldable (List.reverse acc)))
                  Just pe -> do
                    r <- finishOne pe
                    case r of
                      Left err -> pure (Left err)
                      Right ok -> goFinish (i + 1) (Cons ok acc)

          goFinish 0 Nil

buildTargets :: BuildOptions -> Effect (Either String BuiltArtifacts)
buildTargets opts = buildTargetsWithSharedMu opts Nothing

buildTargetsWithSharedMu :: BuildOptions -> Maybe SharedMuCtx -> Effect (Either String BuiltArtifacts)
buildTargetsWithSharedMu opts mSharedMu = do
  prof <- Host.getEnv "OCTO_PROFILE"
  let profOn = prof == "1"
  tStart <- Host.nowMs
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  daemonMode <- resolveBackendDaemonMode opts cfg
  if useSharedJsPool cfg then do
    prepRes <- prepareSingleSharedPool tools projDir opts mSharedMu
    case prepRes of
      Left err -> pure (Left err)
      Right prep -> do
        -- Release all mu/Split ASTs back to the OS before spawning backend compilers
        -- when no sibling entry still shares a SharedMuCtx.
        case mSharedMu of
          Nothing -> Host.releaseMemory
          Just _ -> pure unit
        batchRes <- executeSharedPoolBatch tools projDir opts.devMode opts.quiet daemonMode prep
        case batchRes of
          Left err -> pure (Left err)
          Right xs -> case Array.index xs 0 of
            Just r -> pure (Right r.built)
            Nothing -> pure (Left "internal error: empty shared pool build result")
  else do
    emitPack <- resolveEmitCoreFnPack opts cfg
    libCapOk <-
      if cfg.libMode then Host.backendSupportsFlag tools.purustBin "--lib"
      else pure true
    let
      cfgValid =
        if not libCapOk then
          Left ("octopurs --lib requires a purust binary with --lib support (missing --lib flag in " <> tools.purustBin <> ")")
        else validateServerConfig cfg
    case cfgValid of
      Left err -> pure (Left err)
      Right _ -> do
        muOutDir <- resolveMuOutDir projDir cfg
        portMaps <-
          if cfg.singleTarget /= Nothing then pure Map.empty
          else discoverAllTargetPorts tools cfg projDir
        let buildDir = cfg.buildDir
        let binDir = buildDir <> "/bin"
        let splitCachePath = buildDir <> "/split-cache.json"
        globs <- case mSharedMu of
          Just ctx -> pure ctx.globs
          Nothing -> collectSourceGlobs tools cfg projDir
        tAfterGlobs <- Host.nowMs
        muRes1 <- case mSharedMu of
          Just ctx -> pure (Right ctx.cr)
          Nothing -> do
            let
              muOptsInc =
                (MuApi.defaultCompileOptions muOutDir)
                  { emitCoreFnJson = false
                  , skipSourceUsage = true
                  , expandGlobs = true
                  , forceAll = false
                  , quiet = true
                  , pruneFilter = Just (buildReachablePruneFilter cfg)
                  }
            MuDefault.compileFiles muOptsInc globs
        tAfterMu1 <- Host.nowMs
        case muRes1 of
          Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
          Right cr1 -> do
            -- Try incremental split-cache fast path (0ms Octo.Split!) when mu had cached modules
            mFast <-
              if Array.null cr1.cachedKeys then pure Nothing
              else do
                cache0 <- Host.loadSplitCache splitCachePath
                mDirty <- tryFastSplitIncremental tools cfg portMaps muOutDir cache0 cr1.orderedKeys cr1.moduleEntries cr1.compiled
                pure (map (\d -> { cache: cache0, dirty: d }) mDirty)
            case mFast of
             Just fast -> do
              let cache = fast.cache
              manifests <- detectOptionalManifests projDir cfg
              if not opts.quiet then do
                MuHost.printErrLine ("[octopurs] mu incremental OK (0ms Octo.Split cache hit, " <> show (Array.length cache.slices) <> " runtimes, schema=" <> String.take 12 cache.schemaHash <> ")")
                traverseEffect (\h -> MuHost.printErrLine ("  " <> h)) cache.hints
              else pure unit
              let dirtyMap = foldl (\acc cm -> Map.insert cm.modKey cm.coreModule acc) Map.empty fast.dirty
              let dirtyKeys = map _.modKey fast.dirty
              let
                planOneSlice sl = case parseTarget sl.target of
                  Nothing -> pure (Left ("invalid cached target: " <> sl.target))
                  Just tgt -> do
                    let coreDir = buildDir <> "/corefn/" <> sl.target
                    let modSet = Set.fromFoldable sl.modKeys
                    let dirtyInSlice = Array.filter (\k -> Set.member k modSet) dirtyKeys
                    rawFfiHash <- Host.hashFilesList sl.ffiFiles
                    let curFfiHash = sliceProfileKey opts.devMode cfg sl.entryModule sl.isOrchestrator <> ":" <> rawFfiHash
                    let outArtifact = sliceOutArtifact projDir binDir coreDir cfg tgt sl.entryModule
                    outExists <- Host.fileExists outArtifact
                    if Array.null dirtyInSlice && curFfiHash == sl.ffiHash && outExists then do
                      if not opts.quiet then
                        MuHost.printErrLine ("[octopurs] slice cache hit: " <> sl.target <> " (0ms)")
                      else pure unit
                      pure (Right { updatedSlice: sl, mWorkerJob: Nothing, mCmd: Nothing, mRename: Nothing, mHashJob: Nothing })
                    else do
                      goModErr <-
                        if tgt == TargetGo && manifests.goMod /= "" then Host.stageGoMod manifests.goMod coreDir
                        else pure ""
                      if goModErr /= "" then pure (Left goModErr)
                      else do
                        dirtyModsPrepared <- traverseEffectMap
                          (\k -> case Map.lookup k dirtyMap of
                            Nothing -> pure { path: "", mod': Nothing }
                            Just m -> do
                              let destPath = coreDir <> "/" <> k <> "/corefn.json"
                              let pMap = case Map.lookup tgt portMaps of
                                    Just pm -> pm
                                    Nothing -> Map.empty
                              mFinal <-
                                if cfg.singleTarget == Nothing && isOverlayTarget tgt then
                                  case resolvePortPursPath tools pMap m.modulePath of
                                    Just info | info.portPurs /= m.modulePath -> do
                                      ok <- Host.fileExists info.portPurs
                                      pure (if ok then m { modulePath = info.portPurs } else m)
                                    _ -> pure m
                                else pure m
                              pure { path: destPath, mod': Just mFinal }
                          )
                          dirtyInSlice
                        let
                          dirtyReady = Array.mapMaybe
                            (\it -> map (\m -> { path: it.path, mod': m }) it.mod')
                            dirtyModsPrepared
                          prepMod m =
                            if tgt == TargetErl then eraseTypeLamMod m
                            else if tgt == TargetJS || tgt == TargetBrowser then rewriteJsSafeObjStMod m
                            else m
                        void (writeEncodedModulesChunked _.path (\it -> prepMod it.mod') dirtyReady)
                        if tgt == TargetRust && cfg.libMode then
                          void (Host.writeFileIfChanged (cfg.libOutDir <> "/Cargo.toml") (rustLibCargoToml cfg))
                        else pure unit
                        builtCmd <- makeBackendCmd tools projDir binDir coreDir opts.devMode daemonMode cfg manifests tgt sl.entryModule
                        let hashPath = buildDir <> "/slice-hashes/" <> sl.target <> ".sha256"
                        let sliceKey = sliceProfileKey opts.devMode cfg sl.entryModule sl.isOrchestrator
                        let extraFiles = extraFilesForTarget projDir manifests tgt
                        if isCacheableWorkerTarget cfg tgt then
                          let
                            wj =
                              { targetStr: sl.target
                              , backendBin: backendBinForTarget tools tgt
                              , coreDir
                              , sliceKey
                              , extraFiles
                              , outArtifact
                              , hashPath
                              , cmd: builtCmd.cmd
                              , mRename: builtCmd.rename
                              }
                          in
                            pure (Right { updatedSlice: sl { ffiHash = curFfiHash }, mWorkerJob: Just wj, mCmd: Nothing, mRename: Nothing, mHashJob: Nothing })
                        else do
                          let hj = { hashPath, coreDir, sliceKey, extraFiles }
                          pure (Right { updatedSlice: sl { ffiHash = curFfiHash }, mWorkerJob: Nothing, mCmd: Just builtCmd.cmd, mRename: builtCmd.rename, mHashJob: Just hj })

              slicePlansRes <- traverseEffectMap planOneSlice cache.slices
              tAfterEmit <- Host.nowMs
              let
                collectPlans = foldl
                  (\acc r -> case acc of
                    Left e -> Left e
                    Right st -> case r of
                      Left e -> Left e
                      Right p -> Right
                        { slices: Array.snoc st.slices p.updatedSlice
                        , workerJobs: case p.mWorkerJob of
                            Just w -> Array.snoc st.workerJobs w
                            Nothing -> st.workerJobs
                        , cmds: case p.mCmd of
                            Just c -> Array.snoc st.cmds c
                            Nothing -> st.cmds
                        , renames: case p.mRename of
                            Just rn -> Array.snoc st.renames rn
                            Nothing -> st.renames
                        , deferredHashes: case p.mHashJob of
                            Just hj -> Array.snoc st.deferredHashes hj
                            Nothing -> st.deferredHashes
                        }
                  )
                  (Right { slices: [], workerJobs: [], cmds: [], renames: [], deferredHashes: [] })
                  slicePlansRes
              case collectPlans of
                Left err -> pure (Left err)
                Right plan -> do
                  let meta = splitCacheToMeta cache
                  let
                    allCacheSet = Set.fromFoldable cache.allModKeys
                    updatedDigests = Array.mapMaybe
                      (\e -> if Set.member e.name allCacheSet then Just { k: e.name, v: e.digest } else Nothing)
                      cr1.moduleEntries
                  if Array.null plan.cmds && Array.null plan.workerJobs then do
                    if not opts.quiet then
                      MuHost.printErrLine "[octopurs] all target slices up-to-date (0ms early cutoff)"
                    else pure unit
                    Host.saveSplitCache splitCachePath (cache { slices = plan.slices, modDigests = updatedDigests })
                    finRes <- finalizeBuild projDir binDir cfg manifests meta opts
                    tEnd <- Host.nowMs
                    if profOn then
                      MuHost.printErrLine
                        ( "[octo-profile] fast-path globs=" <> show (tAfterGlobs - tStart) <> "ms"
                            <> " mu=" <> show (tAfterMu1 - tAfterGlobs) <> "ms"
                            <> " (compiled=" <> show (Array.length cr1.compiled) <> ",cached=" <> show (Array.length cr1.cachedKeys) <> ")"
                            <> " split=0ms"
                            <> " emit+hash=" <> show (tAfterEmit - tAfterMu1) <> "ms"
                            <> " backends=0ms"
                            <> " finalize=" <> show (tEnd - tAfterEmit) <> "ms"
                            <> " total=" <> show (tEnd - tStart) <> "ms"
                        )
                    else pure unit
                    pure finRes
                  else do
                    execRes <- executeNonJsWithWorkerCache projDir opts.quiet plan.workerJobs plan.cmds plan.renames [] plan.deferredHashes
                    tAfterBe <- Host.nowMs
                    case execRes of
                      Left errText -> do
                        Host.removeAll splitCachePath
                        pure (Left errText)
                      Right _ -> do
                        Host.saveSplitCache splitCachePath (cache { slices = plan.slices, modDigests = updatedDigests })
                        finRes <- finalizeBuild projDir binDir cfg manifests meta opts
                        tEnd <- Host.nowMs
                        if profOn then
                          MuHost.printErrLine
                            ( "[octo-profile] fast-path globs=" <> show (tAfterGlobs - tStart) <> "ms"
                                <> " mu=" <> show (tAfterMu1 - tAfterGlobs) <> "ms"
                                <> " (compiled=" <> show (Array.length cr1.compiled) <> ",cached=" <> show (Array.length cr1.cachedKeys) <> ")"
                                <> " split=0ms"
                                <> " emit+hash=" <> show (tAfterEmit - tAfterMu1) <> "ms"
                                <> " backends=" <> show (tAfterBe - tAfterEmit) <> "ms"
                                <> " finalize=" <> show (tEnd - tAfterBe) <> "ms"
                                <> " total=" <> show (tEnd - tStart) <> "ms"
                            )
                        else pure unit
                        pure finRes
             Nothing -> do
              -- Full path: Cold build already has all modules in cr1.compiled; fallback reloads all in-memory modules
              -- with skipCacheWrite=true so reloading one entry never wipes another entry's cached modules from shared mu-out.
              -- Always retain cr1.moduleEntries because skipCacheWrite=true skips manifest digest computation.
              fullRes <-
                if Array.null cr1.cachedKeys then
                  pure (Right { coreMods: map _.coreModule cr1.compiled, moduleEntries: cr1.moduleEntries })
                else case mSharedMu of
                  Just ctx -> do
                    mCachedFull <- Ref.read ctx.fullModsRef
                    case mCachedFull of
                      Just mods -> pure (Right { coreMods: mods, moduleEntries: cr1.moduleEntries })
                      Nothing -> do
                        let
                          muOptsFull =
                            (MuApi.defaultCompileOptions muOutDir)
                              { emitCoreFnJson = false
                              , skipSourceUsage = true
                              , expandGlobs = true
                              , forceAll = true
                              , skipCacheWrite = true
                              , quiet = true
                              , pruneFilter = Just (buildReachablePruneFilterForRoots ctx.entryModNames cfg.wgslKernels)
                              }
                        r2 <- MuDefault.compileFiles muOptsFull globs
                        case r2 of
                          Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
                          Right cr2 -> do
                            let mods = map _.coreModule cr2.compiled
                            Ref.write (Just mods) ctx.fullModsRef
                            pure (Right { coreMods: mods, moduleEntries: cr1.moduleEntries })
                  Nothing -> do
                    let
                      muOptsFull =
                        (MuApi.defaultCompileOptions muOutDir)
                          { emitCoreFnJson = false
                          , skipSourceUsage = true
                          , expandGlobs = true
                          , forceAll = true
                          , skipCacheWrite = true
                          , quiet = true
                          , pruneFilter = Just (buildReachablePruneFilter cfg)
                          }
                    r2 <- MuDefault.compileFiles muOptsFull globs
                    case r2 of
                      Left diags -> pure (Left (intercalate "\n" (map formatDiagnosticText diags)))
                      Right cr2 -> pure (Right { coreMods: map _.coreModule cr2.compiled, moduleEntries: cr1.moduleEntries })
              tAfterMu <- Host.nowMs
              case fullRes of
                Left err -> pure (Left err)
                Right full -> do
                  let coreMods = full.coreMods
                  jsFfiDeps <- buildJsFfiDepsMap coreMods
                  incompatForeigns <-
                    if cfg.singleTarget /= Nothing then pure Map.empty
                    else buildIncompatForeigns tools portMaps coreMods
                  tAfterFfi <- Host.nowMs
                  case runSplitForConfig jsFfiDeps incompatForeigns cfg coreMods of
                    Left err -> pure (Left err)
                    Right sr -> do
                      tAfterSplit <- Host.nowMs
                      if profOn then
                        MuHost.printErrLine
                          ( "[octo-profile] globs=" <> show (tAfterGlobs - tStart) <> "ms"
                              <> " mu=" <> show (tAfterMu - tAfterGlobs) <> "ms"
                              <> " (compiled=" <> show (Array.length cr1.compiled) <> ",cached=" <> show (Array.length cr1.cachedKeys) <> ")"
                              <> " ffiDeps=" <> show (tAfterFfi - tAfterMu) <> "ms"
                              <> " split=" <> show (tAfterSplit - tAfterFfi) <> "ms"
                          )
                      else pure unit
                      if not opts.quiet then do
                        case cfg.singleTarget of
                          Just st ->
                            MuHost.printErrLine ("[octopurs] mu + single-target (" <> targetName st <> ") OK (0 endpoints, 1 runtime, 0 IPC, schema=" <> String.take 12 sr.schemaHash <> ")")
                          Nothing -> do
                            MuHost.printErrLine ("[octopurs] mu + Octo.Split OK (" <> show (Array.length sr.endpoints) <> " endpoints, " <> show (Array.length sr.slices) <> " runtimes, schema=" <> String.take 12 sr.schemaHash <> ")")
                            traverseEffect (\h -> MuHost.printErrLine ("  " <> h)) sr.hints
                      else pure unit

                      manifests <- detectOptionalManifests projDir cfg
                      let reachableCoreMods = filterReachableCoreMods jsFfiDeps cfg coreMods
                      let cacheModKeys = map (\m -> intercalate "." m.moduleName) reachableCoreMods
                      cmdsRes <- buildCommandsForSlices tools portMaps projDir binDir opts.devMode opts.quiet daemonMode emitPack cfg manifests sr coreMods
                      tAfterEmit <- Host.nowMs
                      case cmdsRes of
                        Left err -> pure (Left err)
                        Right plan -> do
                          let meta = splitResultToMeta false sr
                          sc <- buildSplitCacheData tools portMaps projDir cfg opts.devMode manifests Set.empty cacheModKeys full.moduleEntries coreMods sr
                          if Array.null plan.cmds && Array.null plan.workerJobs then do
                            if not opts.quiet then
                              MuHost.printErrLine "[octopurs] all target slices up-to-date (0ms early cutoff)"
                            else pure unit
                            Host.saveSplitCache splitCachePath sc
                            finRes <- finalizeBuild projDir binDir cfg manifests meta opts
                            tEnd <- Host.nowMs
                            if profOn then
                              MuHost.printErrLine
                                ( "[octo-profile] emit+hash=" <> show (tAfterEmit - tAfterSplit) <> "ms"
                                    <> " backends=0ms"
                                    <> " finalize=" <> show (tEnd - tAfterEmit) <> "ms"
                                    <> " total=" <> show (tEnd - tStart) <> "ms"
                                )
                            else pure unit
                            pure finRes
                          else do
                            case mSharedMu of
                              Nothing -> Host.releaseMemory
                              Just _ -> pure unit
                            execRes <- executeNonJsWithWorkerCache projDir opts.quiet plan.workerJobs plan.cmds plan.renames plan.hashWrites plan.deferredHashes
                            tAfterBe <- Host.nowMs
                            case execRes of
                              Left errText -> pure (Left errText)
                              Right _ -> do
                                Host.saveSplitCache splitCachePath sc
                                finRes <- finalizeBuild projDir binDir cfg manifests meta opts
                                tEnd <- Host.nowMs
                                if profOn then
                                  MuHost.printErrLine
                                    ( "[octo-profile] emit+hash=" <> show (tAfterEmit - tAfterSplit) <> "ms"
                                        <> " backends=" <> show (tAfterBe - tAfterEmit) <> "ms"
                                        <> " finalize=" <> show (tEnd - tAfterBe) <> "ms"
                                        <> " total=" <> show (tEnd - tStart) <> "ms"
                                    )
                                else pure unit
                                pure finRes

finalizeBuild :: String -> String -> ProjectConfig -> OptionalManifests -> FinalizeMeta -> BuildOptions -> Effect (Either String BuiltArtifacts)
finalizeBuild projDir binDir cfg manifests meta opts = do
  let buildDir = cfg.buildDir
  jsSymErr <- case Array.find (\sl -> sl.target == TargetJS) meta.slices of
    Just sl -> do
      let jsCoreDir = buildDir <> "/corefn/js"
      if cfg.jsMode == "modular" then
        if sl.jsSharedOnly then do
          let sharedJsDir = sharedJsDirPath projDir
          relEntry <- Host.computeRelPath buildDir (sharedJsDir <> "/" <> sl.entryModule <> "/index.js")
          let importSpec = if String.take 1 relEntry == "." then relEntry else "./" <> relEntry
          void (Host.writeFileIfChanged (buildDir <> "/octo-entry.mjs") ("import { main } from \"" <> importSpec <> "\";\nmain();\n"))
          void (Host.writeFileIfChanged (sharedJsDir <> "/package.json") "{\n  \"type\": \"module\"\n}\n")
          Host.removeAll jsCoreDir
          if manifests.nodeModules /= "" then
            Host.ensureRelativeSymlink (sharedJsDir <> "/node_modules") manifests.nodeModules
          else pure ""
        else do
          Host.removeAll (buildDir <> "/octo-entry.mjs")
          void (Host.writeFileIfChanged (jsCoreDir <> "/package.json") "{\n  \"type\": \"module\"\n}\n")
          void (Host.writeFileIfChanged (jsCoreDir <> "/octo-entry.mjs") ("import { main } from \"./" <> sl.entryModule <> "/index.js\";\nmain();\n"))
          if manifests.nodeModules /= "" then
            Host.ensureRelativeSymlink (jsCoreDir <> "/node_modules") manifests.nodeModules
          else pure ""
      else if manifests.nodeModules /= "" then
        Host.ensureRelativeSymlink (jsCoreDir <> "/node_modules") manifests.nodeModules
      else pure ""
    Nothing -> pure ""
  if jsSymErr /= "" then pure (Left jsSymErr)
  else finalizeBuildRest projDir binDir cfg manifests meta opts

finalizeBuildRest :: String -> String -> ProjectConfig -> OptionalManifests -> FinalizeMeta -> BuildOptions -> Effect (Either String BuiltArtifacts)
finalizeBuildRest projDir binDir cfg manifests meta opts = do
  let buildDir = cfg.buildDir
  stageBrowserPublicAssets projDir cfg meta opts.quiet
  if not (Array.null cfg.wgslKernels) && Array.any (\sl -> sl.target == TargetBrowser) meta.slices then
    Host.copyDirContents (buildDir <> "/wgsl") (buildDir <> "/public/wgsl")
  else pure unit
  runDir <- resolveRunDir
  pythonBin <- Host.resolvePythonBinWithManifest projDir manifests.pyprojectToml
  let hasRubySlice = Array.any (\sl -> sl.target == TargetRuby) meta.slices
  rubyBin <- if hasRubySlice then Host.resolveRubyBin else pure "ruby"
  rubyHasYjit <- if hasRubySlice then Host.rubySupportsYjit rubyBin else pure false
  rubyUseBundler <- if hasRubySlice && manifests.gemfile /= "" then Host.rubyBundlerReady rubyBin manifests.gemfile else pure false
  let workers = buildWorkerSpecs projDir binDir runDir pythonBin { bin: rubyBin, yjit: rubyHasYjit, bundler: rubyUseBundler } cfg meta
  let manifestJson = encodeBuildManifestJson projDir cfg manifests meta.schemaHash workers
  void (Host.writeFileIfChanged (buildDir <> "/build-manifest.json") manifestJson)
  if cfg.libMode then do
    case Array.find (\sl -> sl.target == TargetRust) meta.slices of
      Just rsl -> do
        hasInnerLib <- Host.fileExists (cfg.libOutDir <> "/inner/src/lib.rs")
        if not hasInnerLib then
          pure (Left ("octopurs --lib expected generated Rust crate at " <> cfg.libOutDir <> "/inner/src/lib.rs"))
        else do
          stageRustLibFacade cfg rsl.entryModule meta.schemaHash rsl.libOps
          if not opts.quiet then
            MuHost.printErrLine ("[octopurs] generated embeddable Rust library crate: " <> cfg.libOutDir)
          else pure unit
          pure (Right { schemaHash: meta.schemaHash, sliceCount: Array.length meta.slices, config: cfg, workers })
      Nothing ->
        pure (Right { schemaHash: meta.schemaHash, sliceCount: Array.length meta.slices, config: cfg, workers })
  else if opts.distMode || opts.cliMode then do
    let distDir = buildDir <> "/dist"
    distErr <- Host.stageDistDir
      { projectDir: projDir
      , buildDir
      , distDir
      , schemaHash: meta.schemaHash
      , trace: cfg.trace
      , healthzAddr: cfg.healthzAddr
      , httpAddr: cfg.httpAddr
      , cliDaemonTtl: cfg.cliDaemonTtl
      , startup: cfg.startup
      , pushBroker: cfg.pushBroker
      , shutdownGraceMs: cfg.shutdownGraceMs
      , nodeModulesDir: manifests.nodeModules
      , packageJson: manifests.pkgJson
      , composerJson: manifests.composerJson
      , phpAutoload: manifests.phpAutoload
      , pyprojectToml: manifests.pyprojectToml
      , gemfile: manifests.gemfile
      , workers
      }
    if distErr /= "" then pure (Left distErr)
    else do
      if not opts.quiet && not opts.cliMode then
        MuHost.printErrLine ("[octopurs] staged self-contained dist in " <> distDir)
      else pure unit
      if opts.cliMode then do
        outBin <-
          if opts.outPath /= "" then Host.realPath opts.outPath
          else pure (buildDir <> "/bin/octo-cli")
        pkgErr <- Host.packageCliBinary distDir outBin meta.schemaHash
        if pkgErr /= "" then pure (Left pkgErr)
        else do
          if not opts.quiet then
            MuHost.printErrLine ("[octopurs] packaged single-binary CLI: " <> outBin)
          else pure unit
          pure (Right { schemaHash: meta.schemaHash, sliceCount: Array.length meta.slices, config: cfg, workers })
      else
        pure (Right { schemaHash: meta.schemaHash, sliceCount: Array.length meta.slices, config: cfg, workers })
  else
    pure (Right { schemaHash: meta.schemaHash, sliceCount: Array.length meta.slices, config: cfg, workers })

rustLibCargoToml :: ProjectConfig -> String
rustLibCargoToml cfg =
  let pkgName = cfg.libName
      innerPkg = pkgName <> "_inner"
  in intercalate "\n"
        [ "[package]"
        , "name = \"" <> pkgName <> "\""
        , "version = \"0.1.0\""
        , "edition = \"2021\""
        , ""
        , "[dependencies]"
        , innerPkg <> " = { path = \"inner\" }"
        , ""
        ]

toRustConstName :: String -> Int -> String
toRustConstName raw opId =
  let
    chars = String.split (Pattern "") raw
    isUpper c = c >= "A" && c <= "Z"
    isLower c = c >= "a" && c <= "z"
    isDigit c = c >= "0" && c <= "9"
    isAlphaNum c = isUpper c || isLower c || isDigit c
    go i prevKind acc
      | i >= Array.length chars = acc
      | otherwise = case Array.index chars i of
          Nothing -> acc
          Just ch ->
            if not (isAlphaNum ch) then
              if acc == "" || String.take 1 (String.drop (String.length acc - 1) acc) == "_" then go (i + 1) "sep" acc
              else go (i + 1) "sep" (acc <> "_")
            else
              let
                nextIsLower = case Array.index chars (i + 1) of
                  Just nc -> isLower nc
                  Nothing -> false
                needSep =
                  acc /= ""
                    && prevKind /= "sep"
                    && ( (isUpper ch && (prevKind == "lower" || (prevKind == "upper" && nextIsLower)))
                           || (isDigit ch && prevKind == "lower")
                           || (isUpper ch && prevKind == "digit" && nextIsLower)
                       )
                kind = if isUpper ch then "upper" else if isDigit ch then "digit" else "lower"
                sep = if needSep && String.take 1 (String.drop (String.length acc - 1) acc) /= "_" then "_" else ""
              in
                go (i + 1) kind (acc <> sep <> String.toUpper ch)
    cleaned0 = go 0 "sep" ""
    cleaned1 = case String.stripSuffix (Pattern "_") cleaned0 of
      Just r -> r
      Nothing -> cleaned0
  in
    if cleaned1 == "" then "OP_" <> show opId
    else if isDigit (String.take 1 cleaned1) then "OP_" <> cleaned1
    else cleaned1

buildRustOpsSection :: Array Host.KeyVal -> Array String
buildRustOpsSection libOps =
  let
    deduped = foldl
      (\acc kv ->
        let
          opId = case parseSimpleInt kv.k of
            Just n -> n
            Nothing -> Array.length acc.rows + 1
          base = toRustConstName kv.v opId
          count = case Map.lookup base acc.counts of
            Just c -> c + 1
            Nothing -> 1
          constName = if count == 1 then base else base <> "_" <> show count
        in
          { counts: Map.insert base count acc.counts
          , rows: Array.snoc acc.rows { opId, constName, rawName: kv.v }
          }
      )
      { counts: Map.empty, rows: [] }
      libOps
    constLines = map
      (\r -> "    pub const " <> r.constName <> ": i32 = " <> show r.opId <> ";")
      deduped.rows
    tableLines = map
      (\r -> "    (" <> show r.opId <> ", \"" <> FastToJson.escapeJsonString r.rawName <> "\"),")
      deduped.rows
  in
    [ "/// Named `op_id` constants for every endpoint exposed by this library."
    , "/// Prefer these over hardcoded integers so adding or reordering endpoints never breaks callers."
    , "pub mod ops {"
    ]
      <> constLines
      <> [ "}"
         , ""
         , "/// Complete `(op_id, purescript_binding_name)` table for diagnostics and tooling."
         , "pub const OCTO_ENDPOINTS: &[(i32, &str)] = &["
         ]
      <> tableLines
      <> [ "];"
         , ""
         , "/// Verify that a frontend bundle's `OCTO_SCHEMA_HASH` matches this compiled Rust library."
         , "pub fn octo_verify_schema(client_hash: &str) -> Result<(), String> {"
         , "    if client_hash == OCTO_SCHEMA_HASH {"
         , "        Ok(())"
         , "    } else {"
         , "        Err(format!("
         , "            \"octopurs schema hash mismatch: frontend '{}' != backend '{}' (rebuild both browser bundle and Rust backend)\","
         , "            client_hash, OCTO_SCHEMA_HASH"
         , "        ))"
         , "    }"
         , "}"
         , ""
         ]

stageRustLibFacade :: ProjectConfig -> String -> String -> Array Host.KeyVal -> Effect Unit
stageRustLibFacade cfg entryMod schemaHash libOps = do
  let pkgName = cfg.libName
  let innerPkg = pkgName <> "_inner"
  let innerIdent = String.replaceAll (Pattern "-") (String.Replacement "_") innerPkg
  let modPrefix = String.replaceAll (Pattern ".") (String.Replacement "_") entryMod
  let cargoToml = rustLibCargoToml cfg
  let stackBytesExpr =
        if cfg.libStackMb > 0 then show cfg.libStackMb <> " * 1024 * 1024"
        else "0"
  let dispatchBody =
        if cfg.libStackMb > 0 then
          [ "/// Dispatch a unary binary `Octo.Wire` call (`op_id`, `payload`) in-process"
          , "/// using the configured default dedicated stack (`OCTO_DEFAULT_STACK_BYTES`)."
          , "pub fn octo_dispatch(op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String> {"
          , "    octo_dispatch_with_stack(OCTO_DEFAULT_STACK_BYTES, op_id, payload)"
          , "}"
          ]
        else
          [ "/// Dispatch a unary binary `Octo.Wire` call (`op_id`, `payload`) in-process."
          , "pub fn octo_dispatch(op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String> {"
          , "    octo_init();"
          , "    " <> innerIdent <> "::purust_run(move || octo_dispatch_raw(op_id, payload))"
          , "}"
          ]
  let dispatchStreamBody =
        if cfg.libStackMb > 0 then
          [ "/// Dispatch a streaming binary `Octo.Wire` call (`op_id`, `payload`) in-process"
          , "/// using the configured default dedicated stack (`OCTO_DEFAULT_STACK_BYTES`)."
          , "pub fn octo_dispatch_stream("
          , "    op_id: i32,"
          , "    payload: Vec<u8>,"
          , "    on_chunk: impl Fn(Vec<u8>) + Send + Sync + 'static,"
          , ") -> Result<(), String> {"
          , "    octo_init();"
          , "    " <> innerIdent <> "::purust_run_with_stack(OCTO_DEFAULT_STACK_BYTES, move || octo_dispatch_stream_raw(op_id, payload, on_chunk))"
          , "}"
          ]
        else
          [ "/// Dispatch a streaming binary `Octo.Wire` call (`op_id`, `payload`) in-process."
          , "pub fn octo_dispatch_stream("
          , "    op_id: i32,"
          , "    payload: Vec<u8>,"
          , "    on_chunk: impl Fn(Vec<u8>) + Send + Sync + 'static,"
          , ") -> Result<(), String> {"
          , "    octo_init();"
          , "    " <> innerIdent <> "::purust_run(move || octo_dispatch_stream_raw(op_id, payload, on_chunk))"
          , "}"
          ]
  let libRs = intercalate "\n"
        ( [ "//! Embeddable in-process Rust library generated by `octopurs build --lib`."
          , "//! Portable across Windows, Linux, and macOS (zero Unix sockets, zero HTTP server)."
          , ""
          , "pub use " <> innerIdent <> " as raw;"
          , ""
          , "/// Schema hash shared between this Rust library and the compiled `@Browser` bundle."
          , "pub const OCTO_SCHEMA_HASH: &str = \"" <> schemaHash <> "\";"
          , ""
          , "/// PureScript entry module compiled inside `raw`."
          , "pub const OCTO_ENTRY_MODULE: &str = \"" <> entryMod <> "\";"
          , ""
          , "/// Default dedicated stack size in bytes for `octo_dispatch` / `octo_dispatch_stream`"
          , "/// (`0` = execute directly on the caller's thread stack). Set via `lib_stack_mb` in `octopurs.toml`."
          , "pub const OCTO_DEFAULT_STACK_BYTES: usize = " <> stackBytesExpr <> ";"
          , ""
          ]
            <> buildRustOpsSection libOps
            <> [ "/// Initialize the embedded PureScript/Purust runtime (safe to call multiple times from any thread)."
          , "pub fn octo_init() {"
          , "    " <> innerIdent <> "::purust_init();"
          , "}"
          , ""
          , "fn octo_dispatch_raw(op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String> {"
          , "    let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {"
          , "        let eff = " <> innerIdent <> "::" <> modPrefix <> "_dispatchEmbedded(op_id as i64, std::sync::Arc::new(payload));"
          , "        let out = (eff.unwrap_func1())(" <> innerIdent <> "::purust_core::Value::Unit);"
          , "        " <> innerIdent <> "::purust_core::bytes_to_vec(out.into_bytes())"
          , "    }));"
          , "    match res {"
          , "        Ok(bytes) => Ok(bytes),"
          , "        Err(p) => Err(panic_message(p)),"
          , "    }"
          , "}"
          , ""
          ]
            <> dispatchBody
            <> [ ""
               , "/// Dispatch a unary binary `Octo.Wire` call on a dedicated thread with `stack_bytes` of stack."
               , "pub fn octo_dispatch_with_stack(stack_bytes: usize, op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String> {"
               , "    octo_init();"
               , "    " <> innerIdent <> "::purust_run_with_stack(stack_bytes, move || octo_dispatch_raw(op_id, payload))"
               , "}"
               , ""
               , "fn octo_dispatch_stream_raw("
               , "    op_id: i32,"
               , "    payload: Vec<u8>,"
               , "    on_chunk: impl Fn(Vec<u8>) + Send + Sync + 'static,"
               , ") -> Result<(), String> {"
               , "    let cb = std::sync::Arc::new(on_chunk);"
               , "    let res = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {"
               , "        let cb_ps = " <> innerIdent <> "::purust_core::Func1::Shared(std::sync::Arc::new(move |chunk: std::sync::Arc<Vec<u8>>| {"
               , "            let cb_inner = std::sync::Arc::clone(&cb);"
               , "            " <> innerIdent <> "::purust_core::Value::Func1(" <> innerIdent <> "::purust_core::Func1::Shared(std::sync::Arc::new(move |_u: " <> innerIdent <> "::purust_core::Value| {"
               , "                cb_inner(" <> innerIdent <> "::purust_core::bytes_to_vec(std::sync::Arc::clone(&chunk)));"
               , "                " <> innerIdent <> "::purust_core::Value::Unit"
               , "            })))"
               , "        }));"
               , "        let eff = " <> innerIdent <> "::" <> modPrefix <> "_dispatchEmbeddedStream(op_id as i64, std::sync::Arc::new(payload), cb_ps);"
               , "        let _ = (eff.unwrap_func1())(" <> innerIdent <> "::purust_core::Value::Unit);"
               , "    }));"
               , "    match res {"
               , "        Ok(()) => Ok(()),"
               , "        Err(p) => Err(panic_message(p)),"
               , "    }"
               , "}"
               , ""
               ]
            <> dispatchStreamBody
            <> [ ""
               , "fn panic_message(p: Box<dyn std::any::Any + Send>) -> String {"
               , "    if let Some(e) = p.downcast_ref::<std::sync::Arc<" <> innerIdent <> "::purust_core::PurustExceptionError>>() {"
               , "        e.message_utf8().into_owned()"
               , "    } else if let Some(e) = p.downcast_ref::<" <> innerIdent <> "::purust_core::PurustExceptionError>() {"
               , "        e.message_utf8().into_owned()"
               , "    } else if let Some(s) = p.downcast_ref::<String>() {"
               , "        s.clone()"
               , "    } else if let Some(s) = p.downcast_ref::<&str>() {"
               , "        (*s).to_owned()"
               , "    } else {"
               , "        \"octopurs embedded handler failed\".to_owned()"
               , "    }"
               , "}"
               , ""
               ]
        )
  void (Host.writeFileIfChanged (cfg.libOutDir <> "/Cargo.toml") cargoToml)
  void (Host.writeFileIfChanged (cfg.libOutDir <> "/src/lib.rs") libRs)

resolveBrowserBundlePath :: String -> String
resolveBrowserBundlePath raw =
  let lower = String.toLower raw
      hasJsExt = case String.stripSuffix (Pattern ".mjs") lower of
        Just _ -> true
        Nothing -> case String.stripSuffix (Pattern ".js") lower of
          Just _ -> true
          Nothing -> false
  in if hasJsExt then raw else raw <> "/browser.bundle.mjs"

stageBrowserPublicAssets :: String -> ProjectConfig -> FinalizeMeta -> Boolean -> Effect Unit
stageBrowserPublicAssets projDir cfg meta quiet =
  case Array.find (\sl -> sl.target == TargetBrowser) meta.slices of
    Nothing -> pure unit
    Just bsl -> do
      let bundleSrc = cfg.buildDir <> "/corefn/browser/" <> bsl.entryModule <> "/main.bundle.mjs"
      let pubDir = cfg.buildDir <> "/public"
      hasBundle <- Host.fileExists bundleSrc
      if hasBundle then do
        rawBundle <- Host.readFileUtf8 bundleSrc
        -- Inject schema hash at top of browser bundle so zero-config fetch/WS handshakes match!
        let prelude = "globalThis.__OCTO_SCHEMA_HASH = \"" <> meta.schemaHash <> "\";\n"
        let bundleContent = prelude <> rawBundle
        void (Host.writeFileIfChanged (pubDir <> "/browser.bundle.mjs") bundleContent)
        if cfg.browserOut /= "" then do
          let dstBundle = resolveBrowserBundlePath cfg.browserOut
          void (Host.writeFileIfChanged dstBundle bundleContent)
          let staticOutDir = parentDirPath dstBundle
          traverseEffect
            (\srcPath -> do
              let fileName = case String.lastIndexOf (Pattern "/") srcPath of
                    Just idx -> String.drop (idx + 1) srcPath
                    Nothing -> srcPath
              when (fileName /= "") do
                void (Host.copyFileIfChanged srcPath (staticOutDir <> "/" <> fileName))
            )
            cfg.browserStatic
          if not quiet then
            MuHost.printErrLine ("[octopurs] staged browser bundle: " <> dstBundle)
          else pure unit
        else pure unit
      else pure unit
      let userIndex = projDir <> "/public/index.html"
      hasUserIndex <- Host.fileExists userIndex
      if hasUserIndex then do
        rawHtml <- Host.readFileUtf8 userIndex
        void (Host.writeFileIfChanged (pubDir <> "/index.html") rawHtml)
      else
        void (Host.writeFileIfChanged (pubDir <> "/index.html") (intercalate "\n"
          [ "<!doctype html>"
          , "<html><head><meta charset=\"utf-8\"><title>octopurs app</title></head>"
          , "<body><div id=\"app\"></div><script type=\"module\" src=\"/browser.bundle.mjs\"></script></body></html>"
          ]))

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
  { workerJobs :: Array WorkerCacheJob
  , cmds :: Array BackendCmdSpec
  , hashWrites :: Array { hashPath :: String, hash :: String }
  , deferredHashes :: Array Host.HashJob
  , renames :: Array { src :: String, dst :: String }
  }

buildCommandsForSlices
  :: ToolPaths
  -> Map.Map Target (Map.Map String String)
  -> String
  -> String
  -> Boolean
  -> Boolean
  -> { useDaemon :: Boolean, forceNoDaemon :: Boolean }
  -> Boolean
  -> ProjectConfig
  -> OptionalManifests
  -> SplitResult
  -> Array Module
  -> Effect (Either String BuildPlan)
buildCommandsForSlices tools portMaps projDir binDir devMode quiet daemonMode emitPack cfg manifests sr allCompiled = do
  res <- go 0 [] [] [] [] []
  case res of
    Left err -> pure (Left err)
    Right plan0 ->
      if Array.null cfg.wgslKernels then pure (Right plan0)
      else do
        let wgslCoreDir = cfg.buildDir <> "/corefn/wgsl"
        let wgslOutDir = cfg.buildDir <> "/wgsl"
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
                , env: []
                }
            )
            cfg.wgslKernels
        pure (Right (plan0 { cmds = plan0.cmds <> wgslCmds }))
  where
  slices = sr.slices
  n = Array.length slices
  go i wjAcc cmdsAcc hashAcc defHashAcc renameAcc
    | i >= n = pure (Right { workerJobs: wjAcc, cmds: cmdsAcc, hashWrites: hashAcc, deferredHashes: defHashAcc, renames: renameAcc })
    | otherwise = case Array.index slices i of
        Nothing -> pure (Right { workerJobs: wjAcc, cmds: cmdsAcc, hashWrites: hashAcc, deferredHashes: defHashAcc, renames: renameAcc })
        Just sl -> do
          coreDirRes <- emitSliceCoreFnFast tools cfg portMaps projDir cfg.buildDir emitPack sr.rewrittenModKeys sr.trimmedModKeys sl
          case coreDirRes of
            Left err -> pure (Left err)
            Right coreDir -> do
              goModErr <-
                if sl.target == TargetGo && manifests.goMod /= "" then Host.stageGoMod manifests.goMod coreDir
                else pure ""
              if goModErr /= "" then pure (Left goModErr)
              else do
                let entryStr = intercalate "." sl.entryModule
                let extraFiles = extraFilesForTarget projDir manifests sl.target
                let outArtifact = sliceOutArtifact projDir binDir coreDir cfg sl.target entryStr
                let hashPath = cfg.buildDir <> "/slice-hashes/" <> targetName sl.target <> ".sha256"
                let sliceKey = sliceProfileKey devMode cfg entryStr sl.isOrchestrator
                outExists <- Host.fileExists outArtifact
                prevHash <- if outExists then Host.readFileUtf8 hashPath else pure ""
                if not outExists || prevHash == "" then do
                  if sl.target == TargetRust && cfg.libMode then
                    void (Host.writeFileIfChanged (cfg.libOutDir <> "/Cargo.toml") (rustLibCargoToml cfg))
                  else pure unit
                  builtCmd <- makeBackendCmd tools projDir binDir coreDir devMode daemonMode cfg manifests sl.target entryStr
                  if isCacheableWorkerTarget cfg sl.target then
                    let
                      wj =
                        { targetStr: targetName sl.target
                        , backendBin: backendBinForTarget tools sl.target
                        , coreDir
                        , sliceKey
                        , extraFiles
                        , outArtifact
                        , hashPath
                        , cmd: builtCmd.cmd
                        , mRename: builtCmd.rename
                        }
                    in go (i + 1) (Array.snoc wjAcc wj) cmdsAcc hashAcc defHashAcc renameAcc
                  else do
                    let renameAcc' = case builtCmd.rename of
                          Just rn -> Array.snoc renameAcc rn
                          Nothing -> renameAcc
                    let hj = { hashPath, coreDir, sliceKey, extraFiles }
                    go (i + 1) wjAcc (Array.snoc cmdsAcc builtCmd.cmd) hashAcc (Array.snoc defHashAcc hj) renameAcc'
                else do
                  sliceHash <- Host.hashTargetSlice coreDir sliceKey extraFiles
                  if prevHash == sliceHash then do
                    if not quiet then
                      MuHost.printErrLine ("[octopurs] slice cache hit: " <> targetName sl.target <> " (0ms)")
                    else pure unit
                    go (i + 1) wjAcc cmdsAcc hashAcc defHashAcc renameAcc
                  else do
                    if sl.target == TargetRust && cfg.libMode then
                      void (Host.writeFileIfChanged (cfg.libOutDir <> "/Cargo.toml") (rustLibCargoToml cfg))
                    else pure unit
                    builtCmd <- makeBackendCmd tools projDir binDir coreDir devMode daemonMode cfg manifests sl.target entryStr
                    if isCacheableWorkerTarget cfg sl.target then
                      let
                        wj =
                          { targetStr: targetName sl.target
                          , backendBin: backendBinForTarget tools sl.target
                          , coreDir
                          , sliceKey
                          , extraFiles
                          , outArtifact
                          , hashPath
                          , cmd: builtCmd.cmd
                          , mRename: builtCmd.rename
                          }
                      in go (i + 1) (Array.snoc wjAcc wj) cmdsAcc hashAcc defHashAcc renameAcc
                    else do
                      let renameAcc' = case builtCmd.rename of
                            Just rn -> Array.snoc renameAcc rn
                            Nothing -> renameAcc
                      go (i + 1) wjAcc (Array.snoc cmdsAcc builtCmd.cmd) (Array.snoc hashAcc { hashPath, hash: sliceHash }) defHashAcc renameAcc'

buildWorkerSpecs :: String -> String -> String -> String -> { bin :: String, yjit :: Boolean, bundler :: Boolean } -> ProjectConfig -> FinalizeMeta -> Array Host.WorkerSpec
buildWorkerSpecs projDir binDir runDir pythonBin rubyCfg cfg meta =
  Array.mapMaybe makeSpec meta.startOrder
  where
  findSlice :: Target -> Maybe SliceSummary
  findSlice t = Array.find (\sl -> sl.target == t) meta.slices

  makeSpec :: Target -> Maybe Host.WorkerSpec
  makeSpec t = case findSlice t of
    Nothing -> Nothing
    Just sl ->
      let
        entryStr = sl.entryModule
        coreDir = cfg.buildDir <> "/corefn/" <> targetName t
        sockPath = runDir <> "/" <> targetName t <> ".sock"
        listenSock = if sl.isOrchestrator && not sl.hasEndpoints then "" else sockPath
        spec = case t of
          TargetGo ->
            { target: "go"
            , command: binDir <> "/octo-go"
            , args: []
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            , maxMemoryMb: 0
            }
          TargetJS ->
            { target: "js"
            , command: "node"
            , args:
                if cfg.jsMode == "modular" then
                  if sl.jsSharedOnly then
                    [ cfg.buildDir <> "/octo-entry.mjs" ]
                  else
                    [ coreDir <> "/octo-entry.mjs" ]
                else
                  [ coreDir <> "/" <> entryStr <> "/main.bundle.mjs" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: if sl.isOrchestrator then 1 else cfg.jsPoolSize
            , maxRequests: if sl.isOrchestrator then 0 else cfg.jsMaxRequests
            , maxMemoryMb: if sl.isOrchestrator then 0 else cfg.jsMaxMemoryMb
            }
          TargetRust ->
            { target: "rust"
            , command: binDir <> "/octo-rust"
            , args: []
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            , maxMemoryMb: 0
            }
          TargetPHP ->
            { target: "php"
            , command: "php"
            , args: [ coreDir <> "/" <> entryStr <> "/main.bundle.php" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: cfg.phpPoolSize
            , maxRequests: cfg.phpMaxRequests
            , maxMemoryMb: cfg.phpMaxMemoryMb
            }
          TargetErl ->
            let
              erlMod = erlModuleNamePs entryStr
              ebinDir = cfg.buildDir <> "/erl-out/ebin"
              evalExpr = "try ('" <> erlMod <> "':main())(), init:stop(0) catch C:R:S -> io:format(standard_error, \"erlang crash ~p:~p~n~p~n\", [C, R, S]), init:stop(1) end."
            in
              { target: "erlang"
              , command: "erl"
              , args: [ "-noshell", "-pa", ebinDir, "-eval", evalExpr ]
              , isOrchestrator: sl.isOrchestrator
              , listenSock
              , poolSize: 1
              , maxRequests: 0
              , maxMemoryMb: 0
              }
          TargetPython ->
            { target: "python"
            , command: pythonBin
            , args: [ coreDir <> "/" <> entryStr <> "/main.bundle.py" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: if sl.isOrchestrator then 1 else cfg.pythonPoolSize
            , maxRequests: if sl.isOrchestrator then 0 else cfg.pythonMaxRequests
            , maxMemoryMb: if sl.isOrchestrator then 0 else cfg.pythonMaxMemoryMb
            }
          TargetJava ->
            { target: "java"
            , command: "java"
            , args: [ "-jar", binDir <> "/octo-java.jar" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            , maxMemoryMb: 0
            }
          TargetDotNet ->
            { target: "dotnet"
            , command: "dotnet"
            , args: [ binDir <> "/dotnet/octo-dotnet.dll" ]
            , isOrchestrator: sl.isOrchestrator
            , listenSock
            , poolSize: 1
            , maxRequests: 0
            , maxMemoryMb: 0
            }
          TargetRuby ->
            let
              rbArgs =
                (if rubyCfg.bundler then [ "-rbundler/setup" ] else [])
                  <> (if rubyCfg.yjit then [ "--yjit" ] else [])
                  <> [ coreDir <> "/" <> entryStr <> "/main.bundle.rb" ]
            in
              { target: "ruby"
              , command: rubyCfg.bin
              , args: rbArgs
              , isOrchestrator: sl.isOrchestrator
              , listenSock
              , poolSize: if sl.isOrchestrator then 1 else cfg.rubyPoolSize
              , maxRequests: if sl.isOrchestrator then 0 else cfg.rubyMaxRequests
              , maxMemoryMb: if sl.isOrchestrator then 0 else cfg.rubyMaxMemoryMb
              }
          TargetBrowser ->
            { target: "browser"
            , command: ""
            , args: []
            , isOrchestrator: false
            , listenSock: ""
            , poolSize: 0
            , maxRequests: 0
            , maxMemoryMb: 0
            }
          TargetWGSL ->
            { target: "wgsl"
            , command: ""
            , args: []
            , isOrchestrator: false
            , listenSock: ""
            , poolSize: 0
            , maxRequests: 0
            , maxMemoryMb: 0
            }
      in if t == TargetBrowser || t == TargetWGSL then Nothing else Just spec

runBuild :: BuildOptions -> Effect Int
runBuild opts =
  if opts.allEntries || not (Array.null opts.entriesOverride) then do
    projDir <- Host.realPath opts.projectDir
    tools <- resolveToolPaths
    cfg0 <- loadEffectiveConfig (opts { entryNameOverride = "", buildDirOverride = "" }) projDir
    case selectBatchEntries cfg0 opts of
      Left err -> do
        MuHost.printErrLine err
        pure 1
      Right selectedEntries ->
        if useSharedJsPool cfg0 then do
          daemonMode <- resolveBackendDaemonMode opts cfg0
          prepRes <- prepareAllEntriesSharedPool tools projDir cfg0 selectedEntries opts
          case prepRes of
            Left err -> do
              MuHost.printErrLine err
              pure 1
            Right prep -> do
              -- prepareAllEntriesSharedPool has popped all mu/Split ASTs off the stack;
              -- reclaim heap pages before launching backend compilers (purjs, gopurs, etc.).
              Host.releaseMemory
              batchRes <- executeSharedPoolBatch tools projDir opts.devMode opts.quiet daemonMode prep
              case batchRes of
                Left err -> do
                  MuHost.printErrLine err
                  pure 1
                Right results -> do
                  if not opts.quiet then
                    traverseEffect
                      (\r -> log ("Built entry '" <> r.name <> "' (" <> show r.built.sliceCount <> " runtimes, schema=" <> String.take 12 r.built.schemaHash <> ")."))
                      results
                  else pure unit
                  pure 0
        else do
          muOutDir <- resolveMuOutDir projDir cfg0
          globs <- collectSourceGlobs tools cfg0 projDir
          let entryModNames = map (\e -> intercalate "." e.entryModule) selectedEntries
          let
            muOptsShared =
              (MuApi.defaultCompileOptions muOutDir)
                { emitCoreFnJson = false
                , skipSourceUsage = true
                , expandGlobs = true
                , forceAll = false
                , quiet = true
                , pruneFilter = Just (buildReachablePruneFilterForRoots entryModNames cfg0.wgslKernels)
                }
          muRes <- MuDefault.compileFiles muOptsShared globs
          case muRes of
            Left diags -> do
              MuHost.printErrLine (intercalate "\n" (map formatDiagnosticText diags))
              pure 1
            Right sharedCr -> do
              fullModsRef <- Ref.new Nothing
              let sharedCtx = { cr: sharedCr, globs, entryModNames, fullModsRef }
              let
                goEntries i
                  | i >= Array.length selectedEntries = pure 0
                  | otherwise = case Array.index selectedEntries i of
                      Nothing -> pure 0
                      Just ent -> do
                        if not opts.quiet then
                          MuHost.printErrLine ("[octopurs] building entry '" <> ent.name <> "' (" <> intercalate "." ent.entryModule <> ")...")
                        else pure unit
                        let eOpts = opts { allEntries = false, entriesOverride = [], entryNameOverride = ent.name, mainOverride = "", buildDirOverride = "" }
                        r <- buildTargetsWithSharedMu eOpts (Just sharedCtx)
                        case r of
                          Left err -> do
                            MuHost.printErrLine ("[" <> ent.name <> "] " <> err)
                            pure 1
                          Right built -> do
                            if not opts.quiet then
                              log ("Built entry '" <> ent.name <> "' (" <> show built.sliceCount <> " runtimes, schema=" <> String.take 12 built.schemaHash <> ").")
                            else pure unit
                            goEntries (i + 1)
              goEntries 0
  else do
    res <- buildTargets opts
    case res of
      Left err -> do
        MuHost.printErrLine err
        pure 1
      Right built -> do
        if not opts.quiet then
          log ("Built " <> show built.sliceCount <> " runtimes successfully (schema=" <> String.take 12 built.schemaHash <> ").")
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
        Host.serveCliManifest projDir built.config.buildDir opts.startupOverride built.config.shutdownGraceMs opts.passArgs
      else do
        envStartup <- Host.getEnv "OCTO_STARTUP"
        let
          effectiveStartup =
            if opts.startupOverride /= "" then opts.startupOverride
            else if envStartup /= "" then String.toLower (String.trim envStartup)
            else if built.config.startup /= "" then built.config.startup
            else "eager"
        if effectiveStartup == "lazy" then
          Host.serveCliManifest projDir built.config.buildDir "lazy" built.config.shutdownGraceMs opts.passArgs
        else do
          runDir <- resolveRunDir
          manifests <- detectOptionalManifests projDir built.config
          curNodePath <- Host.getEnv "NODE_PATH"
          let
            nodePathEnv =
              if manifests.nodeModules == "" then []
              else if curNodePath == "" then [ { key: "NODE_PATH", value: manifests.nodeModules } ]
              else if String.contains (Pattern manifests.nodeModules) curNodePath then []
              else [ { key: "NODE_PATH", value: manifests.nodeModules <> ":" <> curNodePath } ]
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
              [ { key: "OCTO_SCHEMA_HASH", value: built.schemaHash }
              , { key: "OCTO_TRACE", value: if traceOn then "1" else "0" }
              , { key: "OCTO_HTTP_ADDR", value: effectiveHttpAddr }
              , { key: "OCTO_STATIC_DIR", value: built.config.buildDir <> "/public" }
              ]
                <> nodePathEnv
                <> (if effectivePushBroker /= "" then [ { key: "OCTO_PUSH_BROKER", value: effectivePushBroker } ] else [])
                <> addrEnvs
          if not opts.quiet then
            MuHost.printErrLine ("[octopurs] starting runtimes in order: " <> intercalate " -> " (map _.target built.workers))
          else pure unit
          Host.supervise runDir healthz built.config.shutdownGraceMs sharedEnv built.workers opts.passArgs

runServe :: BuildOptions -> Effect Int
runServe opts = do
  projDir <- Host.realPath opts.projectDir
  cfg <- loadEffectiveConfig opts projDir
  if cfg.entryNameError /= "" then do
    MuHost.printErrLine ("octopurs.toml: " <> cfg.entryNameError)
    pure 1
  else do
    let
      graceOverride = case opts.shutdownGraceMsOverride of
        Just n | n > 0 -> n
        _ -> 0
    if opts.cliMode then
      Host.serveCliManifest projDir cfg.buildDir opts.startupOverride graceOverride opts.passArgs
    else do
      runDir <- resolveRunDir
      Host.serveBuiltManifest projDir cfg.buildDir runDir opts.healthzOverride opts.startupOverride graceOverride opts.passArgs

runDev :: BuildOptions -> Effect Int
runDev opts = do
  projDir <- Host.realPath opts.projectDir
  runDir <- resolveRunDir
  cfg <- loadEffectiveConfig opts projDir
  case validateServerConfig cfg of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right _ -> do
      extraSourceRoots <- traverse (globWatchRoot projDir) cfg.extraSources
      let extraWatchDirs = extraSourceRoots <> cfg.browserStatic
      let
        commonBuildArgs =
          (if opts.entryNameOverride /= "" then [ "--entry", opts.entryNameOverride ] else [])
            <> (if opts.buildDirOverride /= "" then [ "--build-dir", cfg.buildDir ] else [])
            <> (if opts.mainOverride /= "" then [ "--main", opts.mainOverride ] else [])
            <> (if opts.targetOverride /= "" then [ "--target", opts.targetOverride ] else [])
            <> (if opts.singleTargetOverride /= "" then [ "--single-target", opts.singleTargetOverride ] else [])
            <> (if opts.serverOverride /= "" then [ "--server", opts.serverOverride ] else [])
            <> Array.concatMap (\g -> [ "--extra-sources", g ]) opts.extraSourcesOverride
            <> (case opts.daemonOverride of
                  Just false -> [ "--no-daemon" ]
                  _ -> [])
      if cfg.libMode then do
        let
          staticOutDir =
            if cfg.browserOut /= "" then parentDirPath (resolveBrowserBundlePath cfg.browserOut)
            else ""
          excludePaths =
            [ cfg.libOutDir ]
              <> (if cfg.browserOut /= "" then [ resolveBrowserBundlePath cfg.browserOut ] else [])
              <> (if staticOutDir /= "" && not (Array.null cfg.browserStatic) then [ staticOutDir ] else [])
          extraBuildArgs =
            [ if opts.devMode then "--dev" else "--release" ]
              <> (if opts.libName /= "" then [ "--lib-name", opts.libName ] else [])
              <> (if opts.outPath /= "" then [ "--out", cfg.libOutDir ] else [])
              <> (if opts.browserOutOverride /= "" then [ "--browser-out", cfg.browserOut ] else [])
              <> (case opts.libStackMbOverride of
                    Just n -> [ "--lib-stack-mb", show n ]
                    Nothing -> [])
              <> commonBuildArgs
        Host.devWatchLib projDir cfg.buildDir extraWatchDirs excludePaths extraBuildArgs
      else do
        let
          healthz =
            if opts.healthzOverride /= "" then opts.healthzOverride
            else cfg.healthzAddr
        Host.devWatch projDir cfg.buildDir runDir healthz extraWatchDirs commonBuildArgs

-- | Manage persistent backend compiler daemons (`octopurs daemon <stop|status> [project-dir]`).
runDaemon :: String -> String -> Effect Int
runDaemon action dir = do
  projDir <- Host.realPath dir
  tools <- resolveToolPaths
  let
    bins =
      [ { k: "go", v: tools.gopursBin }
      , { k: "rust", v: tools.purustBin }
      , { k: "js", v: tools.purjsBin }
      , { k: "php", v: tools.phpursBin }
      , { k: "python", v: tools.pypursBin }
      , { k: "java", v: tools.javapursBin }
      , { k: "dotnet", v: tools.sharpursBin }
      , { k: "ruby", v: tools.purubyBin }
      ]
  case action of
    "stop" -> do
      n <- Host.stopBackendDaemons projDir bins
      log ("Stopped " <> show n <> " backend daemon(s).")
      pure 0
    "status" -> do
      out <- Host.backendDaemonStatus projDir bins
      log (String.trim out)
      pure 0
    _ -> do
      MuHost.printErrLine "Usage: octopurs daemon <stop|status> [project-dir]"
      pure 1

-- | Emit and verify canonical `corefn.pack` v1 ("CFPK") binary IR round-trip parity
-- | for every active target slice of a project.
runPackCheck :: BuildOptions -> Effect Int
runPackCheck opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  res <- compileAndSplit tools cfg projDir
  case res of
    Left err -> do
      MuHost.printErrLine err
      pure 1
    Right out -> do
      go cfg.buildDir out.split.slices 0
  where
  go buildDir slices i
    | i >= Array.length slices = pure 0
    | otherwise = case Array.index slices i of
        Nothing -> pure 0
        Just sl -> do
          let tName = targetName sl.target
          let packPath = buildDir <> "/corefn/" <> tName <> "/corefn.pack"
          r <- CoreFnPack.verifyPackRoundTrip sl.modules packPath
          case r of
            Left err -> do
              MuHost.printErrLine ("[pack-check] FAILED (" <> tName <> "): " <> err)
              pure 1
            Right info -> do
              log
                ( "[pack-check] " <> tName
                    <> ": OK (" <> show info.modules <> " modules, "
                    <> show info.strings <> " strings, "
                    <> show info.bytes <> " bytes, encode=" <> show info.encodeMs
                    <> "ms, decode=" <> show info.decodeMs <> "ms, hash="
                    <> String.take 12 info.sliceHash <> ")"
                )
              go buildDir slices (i + 1)

-- | Run multi-tier unit tests directly in-memory in a single runtime (no Octo.Split, no subprocesses).
runTest :: BuildOptions -> Effect Int
runTest opts = do
  projDir <- Host.realPath opts.projectDir
  tools <- resolveToolPaths
  cfg <- loadEffectiveConfig opts projDir
  globs <- collectSourceGlobs tools cfg projDir
  let testEntry = if opts.mainOverride /= "" then opts.mainOverride else "Test.Main"
  let testGlobs = Array.cons (projDir <> "/test/**/*.purs") globs
  let outDir = cfg.buildDir <> "/test-out"
  let testBin = cfg.buildDir <> "/bin/octo-test"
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
      else Array.filter (\s -> s /= "")
        (map (\s -> case String.toLower (String.trim s) of
          "erl" -> "erlang"
          "py" -> "python"
          "jvm" -> "java"
          "csharp" -> "dotnet"
          "cs" -> "dotnet"
          "fsharp" -> "dotnet"
          "fs" -> "dotnet"
          "rb" -> "ruby"
          "puruby" -> "ruby"
          "rails" -> "ruby"
          other -> other
        ) (String.split (Pattern ",") targetsCsv))
    deduped = Array.nub rawTargets
    valid = Array.all (\t -> t == "go" || t == "rust" || t == "js" || t == "php" || t == "erlang" || t == "python" || t == "java" || t == "dotnet" || t == "ruby") deduped
  if Array.null deduped || not valid then do
    MuHost.printErrLine ("Invalid --targets value '" <> targetsCsv <> "': expected a comma-separated subset of go,rust,js,php,erlang,python,java,dotnet,ruby")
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
            "erlang" -> "Erlang"
            "python" -> "Python"
            "java" -> "Java"
            "dotnet" -> "DotNet"
            "ruby" -> "Ruby"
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
                "erlang" ->
                  { varName: "fromErl"
                  , line:
                      if idx == 0 then "  fromErl  <- call @Erlang (pure (\"erlang computed \" <> show (21 * 2)))"
                      else "  fromErl  <- call @Erlang (pure (\"erlang wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
                "python" ->
                  { varName: "fromPy"
                  , line:
                      if idx == 0 then "  fromPy   <- call @Python (pure (\"python computed \" <> show (21 * 2)))"
                      else "  fromPy   <- call @Python (pure (\"python wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
                "java" ->
                  { varName: "fromJava"
                  , line:
                      if idx == 0 then "  fromJava <- call @Java   (pure (\"java computed \" <> show (21 * 2)))"
                      else "  fromJava <- call @Java   (pure (\"java wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
                "dotnet" ->
                  { varName: "fromNet"
                  , line:
                      if idx == 0 then "  fromNet  <- call @DotNet (pure (\"dotnet computed \" <> show (21 * 2)))"
                      else "  fromNet  <- call @DotNet (pure (\"dotnet wraps [\" <> " <> prevVar <> " <> \"]\"))"
                  , isInt: false
                  }
                "ruby" ->
                  { varName: "fromRuby"
                  , line:
                      if idx == 0 then "  fromRuby <- call @Ruby   (pure (\"ruby computed \" <> show (21 * 2)))"
                      else "  fromRuby <- call @Ruby   (pure (\"ruby wraps [\" <> " <> prevVar <> " <> \"]\"))"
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
          , "import Effect (Effect, forE)"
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
      let hasErl = Array.elem TargetErl targets
      let hasPython = Array.elem TargetPython targets
      let hasJava = Array.elem TargetJava targets
      let hasDotNet = Array.elem TargetDotNet targets
      let hasRuby = Array.elem TargetRuby targets
      hasPkgJson <- Host.fileExists (projDir <> "/package.json")
      hasComposerJson <- Host.fileExists (projDir <> "/composer.json")
      hasGemfile <- Host.fileExists (projDir <> "/Gemfile")
      let
        aptPkgs =
          [ "ca-certificates" ]
            <> (if hasPHP then [ "php-cli" ] else [])
            <> (if hasJS then [ "nodejs" ] else [])
            <> (if hasErl then [ "erlang-base" ] else [])
            <> (if hasPython then [ "python3" ] else [])
            <> (if hasJava then [ "default-jre-headless" ] else [])
            <> (if hasRuby then [ "ruby" ] else [])
      let
        dotnetNote =
          if hasDotNet then [ "# Note: @DotNet requires the .NET runtime (for example FROM mcr.microsoft.com/dotnet/runtime:9.0-bookworm-slim)" ]
          else []
      let
        pkgInstallLines =
          (if hasJS && hasPkgJson then [ "RUN npm ci --omit=dev" ] else [])
            <> (if hasPHP && hasComposerJson then [ "RUN composer install --no-dev --optimize-autoloader" ] else [])
            <> (if hasRuby && hasGemfile then [ "RUN bundle config set --local without 'development test' && bundle install" ] else [])
      let
        dockerfile = intercalate "\n"
          ( [ "# Generated by `octopurs emit docker` (single OCI container with PID 1 Unix socket supervisor)"
            , "# Active runtimes in graph: " <> intercalate ", " (map targetName sr.startOrder)
            , "# Schema hash: " <> sr.schemaHash
            , "# Tip: `octopurs build --release --dist` (or `octopurs package`) produces `.octopurs/dist/` for a 5-line Dockerfile."
            , ""
            , "FROM debian:bookworm-slim AS builder"
            , "WORKDIR /src"
            , "COPY . /src"
            , "RUN octopurs build /src --release --dist"
            , ""
            , "FROM debian:bookworm-slim AS runtime"
            ]
              <> dotnetNote
              <>
            [ "RUN apt-get update && apt-get install -y --no-install-recommends " <> intercalate " " aptPkgs <> " \\"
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

-- | Fetch all PureScript packages pinned in `spago.lock` directly into `.spago/p/`
-- | without requiring `purs` or `spago` installed on the machine.
runFetch :: String -> Effect Int
runFetch dir = do
  projDir <- Host.realPath dir
  res <- Host.fetchSpagoLock projDir
  if res.stdout /= "" then log (String.trim res.stdout) else pure unit
  if res.stderr /= "" then MuHost.printErrLine (String.trim res.stderr) else pure unit
  pure res.code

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
  okGo <- checkBackendBin "gopurs" tools.gopursBin
  okRs <- checkBackendBin "purust" tools.purustBin
  okJs <- checkBackendBin "purjs" tools.purjsBin
  okPhp <- checkBackendBin "phpurs" tools.phpursBin
  okErl <- checkBackendBin "purs-backend-erl" tools.purerlBin
  okPy <- checkBackendBin "pypurs" tools.pypursBin
  okJava <- checkBackendBin "javapurs" tools.javapursBin
  okDotNet <- checkBackendBin "sharpurs" tools.sharpursBin
  okRuby <- checkBackendBin "puruby" tools.purubyBin
  _ <- checkBackendBin "purwgsl" tools.purwgslBin
  log "  System runtimes:"
  _ <- checkSys "go" [ "version" ]
  _ <- checkSys "cargo" [ "--version" ]
  _ <- checkSys "node" [ "--version" ]
  _ <- checkSys "php" [ "-v" ]
  _ <- checkSys "erl" [ "-eval", "io:format(\"OTP ~s~n\", [erlang:system_info(otp_release)]), halt()." , "-noshell" ]
  _ <- checkSys "erlc" [ "-version" ]
  pyBin <- Host.resolvePythonBin ""
  _ <- checkSys pyBin [ "--version" ]
  _ <- checkSys "java" [ "--version" ]
  _ <- checkSys "javac" [ "--version" ]
  _ <- checkSys "dotnet" [ "--version" ]
  rbBin <- Host.resolveRubyBin
  _ <- checkSys rbBin [ "--version" ]
  if okLib && okStdlib && (okGo || okRs || okJs || okPhp || okErl || okPy || okJava || okDotNet || okRuby) then do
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

  checkBackendBin label p = do
    exists <- Host.fileExists p
    if exists then do
      isNat <- Host.isNativeBinary p
      let modeTag = if isNat then " (native)" else " (portable)"
      log ("    [ok]      " <> label <> " -> " <> p <> modeTag)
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
