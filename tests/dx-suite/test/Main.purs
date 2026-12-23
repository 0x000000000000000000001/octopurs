-- | In-memory multi-tier unit test executed via `octopurs test` (zero subprocesses, zero UDS).
module Test.Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import Octo (Go, JS, PHP, Rust, On, call, callStream, emit, liftEffect)
import Octo.Test (assertEq, runInMemoryOrThrow, withStub)

multiTierBusinessFlow :: (Int -> On Rust Int) -> Int -> On Go Int
multiTierBusinessFlow rustStep x = do
  a <- call @Rust (rustStep x)
  b <- call @PHP (pure (a + 10))
  c <- call @JS (pure (b * 2))
  accRef <- liftEffect (Ref.new 0)
  callStream @Rust
    (\sink -> do
      emit sink 1
      emit sink 2
      emit sink 3
    )
    (\n -> liftEffect (Ref.modify_ (_ + n) accRef))
  streamSum <- liftEffect (Ref.read accRef)
  pure (c + streamSum)

main :: Effect Unit
main = do
  -- Run with real multi-tier logic + stubbed Rust boundary completely in memory!
  res <- runInMemoryOrThrow do
    out <- multiTierBusinessFlow (withStub (\n -> pure (n * 3))) 5
    -- (5 * 3 + 10) * 2 + (1 + 2 + 3) = 56
    assertEq "multi-tier in-memory flow" 56 out
    pure out
  log ("IN_MEMORY_TEST_OK=" <> show res)
