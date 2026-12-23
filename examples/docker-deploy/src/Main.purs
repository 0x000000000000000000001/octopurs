module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (Go, On, PHP, Rust, call, liftEffect, runMain)

foreign import phpPidImpl :: Effect Int
foreign import rustBadge :: String -> Int -> String

-- | Demonstrates single-container deployment (PID 1 supervisor, PHP worker pool with recycling,
-- | OCTO_RUN_DIR, /healthz, and `octopurs emit docker` / `octopurs emit k8s`).
main :: Effect Unit
main = runMain @Go do
  let
    step :: Int -> On Go Unit
    step i = do
      pid <- call @PHP (liftEffect phpPidImpl)
      badge <- call @Rust (pure (rustBadge ("req-" <> show i) pid))
      liftEffect (log ("[docker-deploy] #" <> show i <> " phpPid=" <> show pid <> " -> " <> badge))
  step 1
  step 2
  step 3
  step 4
  step 5
  step 6
  liftEffect (log "[docker-deploy] PHP pool + recycle OK!")
