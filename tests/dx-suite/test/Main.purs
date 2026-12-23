-- | In-memory multi-tier unit test executed via `omnipurs test` (zero subprocesses, zero UDS).
module Test.Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import Omni (Go, JS, PHP, Rust, On, callOn, callStreamOn, emit, liftOnEffect)
import Omni.Test (assertOnEq, runInMemoryOrThrow, withStub)

multiTierBusinessFlow :: (Int -> On Rust Int) -> Int -> On Go Int
multiTierBusinessFlow rustStep x = do
  a <- callOn @Rust (rustStep x)
  b <- callOn @PHP (pure (a + 10))
  c <- callOn @JS (pure (b * 2))
  accRef <- liftOnEffect (Ref.new 0)
  callStreamOn @Rust
    (\sink -> do
      emit sink 1
      emit sink 2
      emit sink 3
    )
    (\n -> liftOnEffect (Ref.modify_ (_ + n) accRef))
  streamSum <- liftOnEffect (Ref.read accRef)
  pure (c + streamSum)

main :: Effect Unit
main = do
  -- Run with real multi-tier logic + stubbed Rust boundary completely in memory!
  res <- runInMemoryOrThrow do
    out <- multiTierBusinessFlow (withStub (\n -> pure (n * 3))) 5
    -- (5 * 3 + 10) * 2 + (1 + 2 + 3) = 56
    assertOnEq "multi-tier in-memory flow" 56 out
    pure out
  log ("IN_MEMORY_TEST_OK=" <> show res)
