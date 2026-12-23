module Main where

import Prelude

import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Mu.FFI.Host as MuHost
import Omni.Compiler.Host as Host
import Omni.Compiler.Pipeline (BuildOptions, runApp, runBuild, runHealthcheck, runInit, runInspect)

usage :: String
usage = intercalate "\n"
  [ "omnipurs 0.1.0 - Multi-tier polyglot PureScript compiler and runtime supervisor"
  , ""
  , "Usage:"
  , "  omnipurs init        [dir]               Scaffold a runnable 4-runtime starter project"
  , "  omnipurs inspect     [project-dir]       Show detected callOn boundaries, captures, and graph"
  , "  omnipurs build       [project-dir] [opts] Split IR via mu and build all targets in parallel"
  , "  omnipurs run         [project-dir] [opts] Build and supervise all runtimes over UDS"
  , "  omnipurs healthcheck <uri> [--schema H]  Probe a worker (unix:// or tcp://) via op_id=0 ping"
  , ""
  , "Options:"
  , "  --dev         Fast development backend profile (default)"
  , "  --release     Optimized release backend profile"
  , "  --trace       Print [ipc] latency and payload traces on stderr"
  , "  --no-trace    Disable [ipc] traces"
  , "  -q, --quiet   Suppress compiler progress lines"
  , "  -h, --help    Show this help message"
  ]

parseArgs :: Array String -> { cmd :: String, opts :: BuildOptions, extra :: Array String, schemaHash :: String }
parseArgs args =
  let
    cmd = case Array.index args 0 of
      Just c -> c
      Nothing -> "--help"
    rest = Array.drop 1 args
  in
    go rest
      { cmd
      , opts: { projectDir: ".", devMode: true, traceOverride: Nothing, quiet: false }
      , extra: []
      , schemaHash: ""
      }
  where
  go xs st = case Array.uncons xs of
    Nothing -> st
    Just { head, tail } -> case head of
      "--dev" -> go tail (st { opts = st.opts { devMode = true } })
      "--release" -> go tail (st { opts = st.opts { devMode = false } })
      "--trace" -> go tail (st { opts = st.opts { traceOverride = Just true } })
      "--no-trace" -> go tail (st { opts = st.opts { traceOverride = Just false } })
      "-q" -> go tail (st { opts = st.opts { quiet = true } })
      "--quiet" -> go tail (st { opts = st.opts { quiet = true } })
      "--schema" -> case Array.uncons tail of
        Just { head: h, tail: rest2 } -> go rest2 (st { schemaHash = h })
        Nothing -> st
      _ -> go tail (st { opts = st.opts { projectDir = head }, extra = Array.snoc st.extra head })

main :: Effect Unit
main = do
  args <- Host.cliArgs
  let parsed = parseArgs args
  code <- case parsed.cmd of
    "-h" -> log usage $> 0
    "--help" -> log usage $> 0
    "help" -> log usage $> 0
    "init" -> runInit (case Array.index parsed.extra 0 of
      Just d -> d
      Nothing -> ".")
    "inspect" -> runInspect parsed.opts
    "build" -> runBuild parsed.opts
    "run" -> runApp parsed.opts
    "healthcheck" -> case Array.index parsed.extra 0 of
      Just uri -> runHealthcheck uri parsed.schemaHash
      Nothing -> do
        MuHost.printErrLine "Usage: omnipurs healthcheck <unix:///path|tcp://host:port> [--schema <hash>]"
        pure 1
    other -> do
      MuHost.printErrLine ("Unknown command: " <> other <> "\n\n" <> usage)
      pure 1
  if code /= 0 then Host.exitCode code else pure unit
