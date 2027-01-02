module Main where

import Prelude

import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Maybe (Maybe(..))
import Data.String as String
import Data.String.Pattern (Pattern(..))
import Effect (Effect)
import Effect.Console (log)
import Mu.FFI.Host as MuHost
import Octo.Compiler.Host as Host
import Octo.Compiler.Pipeline
  ( BuildOptions
  , runApp
  , runBuild
  , runDaemon
  , runDev
  , runDoctor
  , runEmitDocker
  , runEmitK8s
  , runFetch
  , runHealthcheck
  , runInit
  , runInspect
  , runLint
  , runMigrate
  , runPackCheck
  , runServe
  , runTest
  )

usage :: String
usage = intercalate "\n"
  [ "octopurs 0.14.0 - Multi-tier polyglot PureScript compiler and PID 1 supervisor"
  , ""
  , "Usage:"
  , "  octopurs init        [dir] [--targets csv] Scaffold a runnable multi-runtime starter project"
  , "  octopurs fetch       [project-dir]         Fetch spago.lock packages into .spago/p/ (no purs/spago needed)"
  , "  octopurs inspect     [project-dir]         Show detected call boundaries, captures, and graph"
  , "  octopurs migrate     [dir] --to <target>   Strangler Fig planner: leaf FFI blockers & serializable cuts"
  , "  octopurs lint        [dir] [--strict]      Interprocedural N+1 RPC & Browser<->@Server taint checks"
  , "  octopurs build       [project-dir] [opts]  Split IR via mu and build all targets in parallel"
  , "  octopurs package     [project-dir] [opts]  Build --release --dist (self-contained .octopurs/dist/)"
  , "  octopurs run         [project-dir] [opts]  Build and run all runtimes locally over Unix sockets"
  , "  octopurs dev         [project-dir] [opts]  Watch sources and hot-reload only modified runtimes"
  , "  octopurs serve       [project-dir] [opts]  Run pre-built .octopurs/ or dist/ artifacts in PID 1"
  , "  octopurs test        [project-dir] [opts]  Run multi-tier unit tests in-memory (no subprocesses)"
  , "  octopurs healthcheck [uri] [--schema H]    Probe all manifest workers or one unix:///tcp:// URI"
  , "  octopurs doctor                            Check available backend compilers and system runtimes"
  , "  octopurs daemon      <stop|status> [dir]   Manage persistent backend compiler daemons"
  , "  octopurs pack-check  [project-dir]         Emit & verify lossless corefn.pack v1 binary IR"
  , "  octopurs emit docker [project-dir]         Generate single-container Dockerfile + docker-compose.yml"
  , "  octopurs emit k8s    [project-dir]         Generate Kubernetes Deployment + sidecar Pod YAML"
  , ""
  , "Options:"
  , "  --main <Module>           Override entry module (octopurs.toml is optional)"
  , "  --entry <Name>            Select a named entry from [entries] in octopurs.toml"
  , "  --entries <csv>           Build selected entries or [entry_groups] sharing one mu pass"
  , "  --all-entries             Build all named entries from [entries] sharing one mu pass"
  , "  --build-dir <Path>        Output build directory (default: .octopurs or .octopurs/entries/<name>)"
  , "  --target <Name>           Override entry target: go|rust|js|php|erlang|python|java|dotnet|ruby|server|browser"
  , "  --single-target <Name>    Collapse all @Target calls into one runtime (0 IPC): auto|go|rust|js|php|python|erlang|java|dotnet|ruby"
  , "  --server <Name>           Concrete runtime behind @Server: go|rust|js (default: go)"
  , "  --targets <csv>           Runtimes for 'octopurs init' (default: go,rust,js,php)"
  , "  --extra-sources <glob>    Additional PureScript source glob (repeatable)"
  , "  --shutdown-grace-ms <ms>  Orchestrator SIGTERM drain timeout in ms (default: 5000)"
  , "  --dev             Fast development backend profile (default)"
  , "  --release         Optimized release profile (pass --dist or use 'octopurs package' for .octopurs/dist/)"
  , "  --daemon          Compile slices via persistent backend daemons (auto in 'octopurs dev')"
  , "  --no-daemon       Disable persistent backend daemons (overrides OCTO_BACKEND_DAEMON=1)"
  , "  --corefn-pack     Also emit corefn.pack v1 binary IR alongside per-module corefn.json"
  , "  --dist            Also stage self-contained .octopurs/dist/ folder"
  , "  --lib             Emit embeddable Rust library crate (via purust --lib) + Browser bundle"
  , "  --lib-name <name> Rust crate name for --lib (implies --lib; default: octo_lib)"
  , "  --lib-stack-mb <n> Default dedicated stack size (MiB) for octo_dispatch in --lib (0 = caller stack)"
  , "  --browser-out <p> Also copy compiled @Browser bundle (.mjs file or dir) to <p>"
  , "  --watch           Watch sources and rebuild automatically (same as 'octopurs dev')"
  , "  --cli             Lazy CLI mode (on build: package a single self-extracting binary)"
  , "  --eager           Pre-start and ping-check all workers before running the entry point"
  , "  --lazy            Spawn workers on first IPC call (socket activation)"
  , "  -o, --out <path>  Output binary path for '--cli' or crate directory for '--lib'"
  , "  -- <args...>      Forward remaining CLI arguments to the app entry point"
  , "  --trace           Print [ipc] latency and payload traces on stderr"
  , "  --no-trace        Disable [ipc] traces"
  , "  --healthz <addr>  Serve HTTP /healthz on <addr> (e.g. :8081)"
  , "  --to <target>     Target runtime for 'octopurs migrate': go|rust|js|php|python|erlang|java|dotnet|ruby|browser"
  , "  --top <n>         Max blockers/cuts shown by 'octopurs migrate' (default: 15)"
  , "  --strict          Exit non-zero in 'octopurs lint' when warnings are reported"
  , "  --json            Emit machine-readable JSON in 'octopurs migrate' / 'octopurs lint'"
  , "  -q, --quiet       Suppress compiler progress lines"
  , "  -h, --help        Show this help message"
  , "  -V, --version     Show version number"
  ]

parseArgs :: Array String -> { cmd :: String, opts :: BuildOptions, extra :: Array String, schemaHash :: String, initTargets :: String, migrateTo :: String, migrateTop :: Int, lintStrict :: Boolean, jsonOut :: Boolean }
parseArgs args =
  let
    cmd = case Array.index args 0 of
      Just c -> c
      Nothing -> "--help"
    rest = Array.drop 1 args
  in
    go rest
      { cmd
      , opts:
          { projectDir: "."
          , devMode: true
          , distMode: false
          , cliMode: false
          , libMode: false
          , libName: ""
          , libStackMbOverride: Nothing
          , browserOutOverride: ""
          , watchMode: false
          , startupOverride: ""
          , outPath: ""
          , passArgs: []
          , mainOverride: ""
          , entryNameOverride: ""
          , entriesOverride: []
          , allEntries: false
          , buildDirOverride: ""
          , targetOverride: ""
          , singleTargetOverride: ""
          , serverOverride: ""
          , extraSourcesOverride: []
          , shutdownGraceMsOverride: Nothing
          , traceOverride: Nothing
          , healthzOverride: ""
          , daemonOverride: Nothing
          , corefnPackOverride: Nothing
          , quiet: false
          }
      , extra: []
      , schemaHash: ""
      , initTargets: ""
      , migrateTo: ""
      , migrateTop: 15
      , lintStrict: false
      , jsonOut: false
      }
  where
  go xs st = case Array.uncons xs of
    Nothing -> st
    Just { head, tail } -> case head of
      "--" -> st { opts = st.opts { passArgs = tail } }
      "--dev" -> go tail (st { opts = st.opts { devMode = true } })
      "--watch" -> go tail (st { opts = st.opts { devMode = true, watchMode = true } })
      "--release" -> go tail (st { opts = st.opts { devMode = false } })
      "--daemon" -> go tail (st { opts = st.opts { daemonOverride = Just true } })
      "--no-daemon" -> go tail (st { opts = st.opts { daemonOverride = Just false } })
      "--corefn-pack" -> go tail (st { opts = st.opts { corefnPackOverride = Just true } })
      "--dist" -> go tail (st { opts = st.opts { distMode = true } })
      "--lib" -> go tail (st { opts = st.opts { libMode = true } })
      "--lib-name" -> case Array.uncons tail of
        Just { head: n, tail: rest2 } -> go rest2 (st { opts = st.opts { libMode = true, libName = n } })
        Nothing -> st
      "--lib-stack-mb" -> case Array.uncons tail of
        Just { head: rawN, tail: rest2 } ->
          let parsedN = parseNonNegInt rawN
          in go rest2 (st { opts = st.opts { libMode = true, libStackMbOverride = parsedN } })
        Nothing -> st
      "--browser-out" -> case Array.uncons tail of
        Just { head: p, tail: rest2 } -> go rest2 (st { opts = st.opts { browserOutOverride = p } })
        Nothing -> st
      "--cli" -> go tail (st { opts = st.opts { cliMode = true } })
      "--eager" -> go tail (st { opts = st.opts { startupOverride = "eager" } })
      "--lazy" -> go tail (st { opts = st.opts { startupOverride = "lazy" } })
      "-o" -> case Array.uncons tail of
        Just { head: p, tail: rest2 } -> go rest2 (st { opts = st.opts { outPath = p } })
        Nothing -> st
      "--out" -> case Array.uncons tail of
        Just { head: p, tail: rest2 } -> go rest2 (st { opts = st.opts { outPath = p } })
        Nothing -> st
      "--main" -> case Array.uncons tail of
        Just { head: m, tail: rest2 } -> go rest2 (st { opts = st.opts { mainOverride = m } })
        Nothing -> st
      "--entry" -> case Array.uncons tail of
        Just { head: e, tail: rest2 } -> go rest2 (st { opts = st.opts { entryNameOverride = e } })
        Nothing -> st
      "--entries" -> case Array.uncons tail of
        Just { head: csv, tail: rest2 } ->
          let items = Array.filter (_ /= "") (map String.trim (String.split (Pattern ",") csv))
          in go rest2 (st { opts = st.opts { entriesOverride = st.opts.entriesOverride <> items } })
        Nothing -> st
      "--all-entries" -> go tail (st { opts = st.opts { allEntries = true } })
      "--build-dir" -> case Array.uncons tail of
        Just { head: d, tail: rest2 } -> go rest2 (st { opts = st.opts { buildDirOverride = d } })
        Nothing -> st
      "--target" -> case Array.uncons tail of
        Just { head: t, tail: rest2 } -> go rest2 (st { opts = st.opts { targetOverride = t } })
        Nothing -> st
      "--single-target" -> case Array.uncons tail of
        Just { head: t, tail: rest2 } -> go rest2 (st { opts = st.opts { singleTargetOverride = t } })
        Nothing -> st
      "--server" -> case Array.uncons tail of
        Just { head: s, tail: rest2 } -> go rest2 (st { opts = st.opts { serverOverride = s } })
        Nothing -> st
      "--shutdown-grace-ms" -> case Array.uncons tail of
        Just { head: rawN, tail: rest2 } ->
          go rest2 (st { opts = st.opts { shutdownGraceMsOverride = parseNonNegInt rawN } })
        Nothing -> st
      "--extra-sources" -> case Array.uncons tail of
        Just { head: g, tail: rest2 } -> go rest2 (st { opts = st.opts { extraSourcesOverride = Array.snoc st.opts.extraSourcesOverride g } })
        Nothing -> st
      "--trace" -> go tail (st { opts = st.opts { traceOverride = Just true } })
      "--no-trace" -> go tail (st { opts = st.opts { traceOverride = Just false } })
      "--healthz" -> case Array.uncons tail of
        Just { head: addr, tail: rest2 } -> go rest2 (st { opts = st.opts { healthzOverride = addr } })
        Nothing -> st
      "-q" -> go tail (st { opts = st.opts { quiet = true } })
      "--quiet" -> go tail (st { opts = st.opts { quiet = true } })
      "--schema" -> case Array.uncons tail of
        Just { head: h, tail: rest2 } -> go rest2 (st { schemaHash = h })
        Nothing -> st
      "--targets" -> case Array.uncons tail of
        Just { head: csv, tail: rest2 } -> go rest2 (st { initTargets = csv })
        Nothing -> st
      "--to" -> case Array.uncons tail of
        Just { head: t, tail: rest2 } -> go rest2 (st { migrateTo = t })
        Nothing -> st
      "--top" -> case Array.uncons tail of
        Just { head: rawN, tail: rest2 } ->
          let n = case parseNonNegInt rawN of
                Just k | k > 0 -> k
                _ -> 15
          in go rest2 (st { migrateTop = n })
        Nothing -> st
      "--strict" -> go tail (st { lintStrict = true })
      "--json" -> go tail (st { jsonOut = true })
      _ -> go tail (st { opts = st.opts { projectDir = head }, extra = Array.snoc st.extra head })

parseNonNegInt :: String -> Maybe Int
parseNonNegInt s = go 0 0 (String.length s)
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

main :: Effect Unit
main = do
  bootCode <- Host.maybeRunBundledCliOrDaemon
  if bootCode >= 0 then Host.exitCode bootCode
  else do
    args <- Host.cliArgs
    let parsed = parseArgs args
    code <- case parsed.cmd of
      "-h" -> log usage $> 0
      "--help" -> log usage $> 0
      "help" -> log usage $> 0
      "-V" -> log "octopurs 0.14.0" $> 0
      "--version" -> log "octopurs 0.14.0" $> 0
      "version" -> log "octopurs 0.14.0" $> 0
      "init" -> runInit (case Array.index parsed.extra 0 of
        Just d -> d
        Nothing -> ".") parsed.initTargets
      "fetch" -> runFetch (case Array.index parsed.extra 0 of
        Just d -> d
        Nothing -> ".")
      "inspect" -> runInspect parsed.opts
      "migrate" -> runMigrate parsed.opts { toTarget: parsed.migrateTo, json: parsed.jsonOut, topN: parsed.migrateTop }
      "lint" -> runLint parsed.opts { strict: parsed.lintStrict, json: parsed.jsonOut }
      "build" -> if parsed.opts.watchMode then runDev parsed.opts else runBuild parsed.opts
      "package" -> runBuild (parsed.opts { devMode = false, distMode = true })
      "run" -> runApp parsed.opts
      "dev" -> runDev parsed.opts
      "serve" -> runServe parsed.opts
      "test" -> runTest parsed.opts
      "healthcheck" ->
        let uri = case Array.index parsed.extra 0 of
              Just u -> u
              Nothing -> ""
        in runHealthcheck uri parsed.schemaHash
      "doctor" -> runDoctor
      "daemon" -> case Array.index parsed.extra 0 of
        Just action ->
          let dir = case Array.index parsed.extra 1 of
                Just d -> d
                Nothing -> "."
          in runDaemon action dir
        Nothing -> do
          MuHost.printErrLine "Usage: octopurs daemon <stop|status> [project-dir]"
          pure 1
      "pack-check" -> runPackCheck parsed.opts
      "emit" -> case Array.index parsed.extra 0 of
        Just "docker" ->
          let dir = case Array.index parsed.extra 1 of
                Just d -> d
                Nothing -> "."
          in runEmitDocker (parsed.opts { projectDir = dir })
        Just "k8s" ->
          let dir = case Array.index parsed.extra 1 of
                Just d -> d
                Nothing -> "."
          in runEmitK8s (parsed.opts { projectDir = dir })
        _ -> do
          MuHost.printErrLine "Usage: octopurs emit <docker|k8s> [project-dir]"
          pure 1
      other -> do
        MuHost.printErrLine ("Unknown command: " <> other <> "\n\n" <> usage)
        pure 1
    MuHost.finishProfile
    if code /= 0 then Host.exitCode code else pure unit
