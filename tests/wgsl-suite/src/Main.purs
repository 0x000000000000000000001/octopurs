module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import GpuKernel (Mode(..), stepValue)
import Omni (Go, Rust, callOn, liftOnEffect, runMain)

main :: Effect Unit
main = runMain do
  -- Same pure PureScript kernel runs on CPU (Go & Rust) AND compiles to GPU WGSL!
  let cpuRes = stepValue { mode: Scale 2.0, dt: 0.5 } { x: 3.0, y: 4.0 }
  rustRes <- callOn @Rust (pure (stepValue { mode: Bias 10.0, dt: 0.25 } cpuRes))
  liftOnEffect do
    when (rustRes.x /= 9.0 || rustRes.y /= 10.0)
      (throw ("unexpected kernel CPU/Rust parity: " <> show rustRes.x <> "," <> show rustRes.y))
    log ("WGSL_SUITE_OK: cpuGo=(" <> show cpuRes.x <> "," <> show cpuRes.y <> ") rust=(" <> show rustRes.x <> "," <> show rustRes.y <> ")")
