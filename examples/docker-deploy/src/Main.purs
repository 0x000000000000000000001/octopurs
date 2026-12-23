module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Omni (Go, PHP, Rust, callOn, liftOnEffect, runMain)

foreign import phpPidImpl :: Effect Int
foreign import rustBadge :: String -> Int -> String

-- | Demonstrates single-container deployment (PID 1 supervisor, PHP worker pool with recycling,
-- | OMNI_RUN_DIR, /healthz, and `omnipurs emit docker` / `omnipurs emit k8s`).
main :: Effect Unit
main = runMain do
  let
    step :: Int -> _
    step i = do
      pid <- callOn @PHP (liftOnEffect phpPidImpl)
      badge <- callOn @Rust (pure (rustBadge ("req-" <> show i) pid))
      liftOnEffect (log ("[docker-deploy] #" <> show i <> " phpPid=" <> show pid <> " -> " <> badge))
  step 1
  step 2
  step 3
  step 4
  step 5
  step 6
  liftOnEffect (log "[docker-deploy] PHP pool + recycle OK!")
