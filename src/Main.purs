module Main where

import Prelude

import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Mu.FFI.Host as MuHost
import Omni.Compiler.Host as Host
import Omni.Compiler.Pipeline (BuildOptions, runApp, runBuild, runInspect)

usage :: String
usage = intercalate "\n"
  [ "omnipurs 0.1.0 - Multi-tier polyglot PureScript compiler and UDS supervisor"
  , ""
  , "Usage:"
  , "  omnipurs inspect [project-dir]           Show detected callOn boundaries, captures, and graph"
  , "  omnipurs build   [project-dir] [opts]    Split IR via mu and build all target runtimes in parallel"
  , "  omnipurs run     [project-dir] [opts]    Build and supervise all runtimes over Unix Domain Sockets"
  , ""
  , "Options:"
  , "  --dev         Fast development backend profile (default)"
  , "  --release     Optimized release backend profile"
  , "  --trace       Print [ipc] latency and payload traces on stderr"
  , "  --no-trace    Disable [ipc] traces"
  , "  -q, --quiet   Suppress compiler progress lines"
  , "  -h, --help    Show this help message"
  ]

parseArgs :: Array String -> { cmd :: String, opts :: BuildOptions }
parseArgs args =
  let
    cmd = case Array.index args 0 of
      Just c -> c
      Nothing -> "--help"
    rest = Array.drop 1 args
  in
    { cmd, opts: go rest { projectDir: ".", devMode: true, traceOverride: Nothing, quiet: false } }
  where
  go xs st = case Array.uncons xs of
    Nothing -> st
    Just { head, tail } -> case head of
      "--dev" -> go tail (st { devMode = true })
      "--release" -> go tail (st { devMode = false })
      "--trace" -> go tail (st { traceOverride = Just true })
      "--no-trace" -> go tail (st { traceOverride = Just false })
      "-q" -> go tail (st { quiet = true })
      "--quiet" -> go tail (st { quiet = true })
      _ -> go tail (st { projectDir = head })

main :: Effect Unit
main = do
  args <- Host.cliArgs
  let parsed = parseArgs args
  code <- case parsed.cmd of
    "-h" -> log usage $> 0
    "--help" -> log usage $> 0
    "help" -> log usage $> 0
    "inspect" -> runInspect parsed.opts
    "build" -> runBuild parsed.opts
    "run" -> runApp parsed.opts
    other -> do
      MuHost.printErrLine ("Unknown command: " <> other <> "\n\n" <> usage)
      pure 1
  if code /= 0 then Host.exitCode code else pure unit
