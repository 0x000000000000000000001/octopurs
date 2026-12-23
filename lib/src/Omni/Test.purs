-- | In-memory single-runtime unit test helpers for multi-tier `On t a` logic.
-- |
-- | When compiled without `Omni.Split` (e.g. via `omnipurs test`), `call @Target`
-- | and `callStream @Target` execute directly in-process with zero subprocesses
-- | and zero UDS sockets, letting you unit-test multi-tier business logic instantaneously.
module Omni.Test
  ( runInMemory
  , runInMemoryOrThrow
  , assertEq
  , withStub
  ) where

import Prelude

import Data.Either (Either(..))
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Exception (throw)
import Effect.Ref as Ref
import Omni (On, liftEffect, runOnCallback)

-- | Execute a synchronous/pure-CPS multi-tier `On t a` computation in memory.
runInMemory :: forall t a. On t a -> Effect (Either String a)
runInMemory comp = do
  ref <- Ref.new (Nothing :: Maybe (Either String a))
  runOnCallback comp \res -> Ref.write (Just res) ref
  mRes <- Ref.read ref
  case mRes of
    Just r -> pure r
    Nothing -> pure (Left "Omni.Test.runInMemory: computation did not complete synchronously")

-- | Execute `On t a` in memory and throw an `Effect` exception on `Left err`.
runInMemoryOrThrow :: forall t a. On t a -> Effect a
runInMemoryOrThrow comp = do
  res <- runInMemory comp
  case res of
    Right a -> pure a
    Left err -> throw ("Omni.Test failure: " <> err)

-- | Assert equality inside an `On t` unit test.
assertEq :: forall t a. Eq a => Show a => String -> a -> a -> On t Unit
assertEq label expected actual =
  liftEffect do
    when (expected /= actual) do
      throw ("Assertion failed (" <> label <> "): expected " <> show expected <> ", got " <> show actual)

-- | Inject a pure/effectful test double in place of a remote boundary helper.
withStub :: forall t a b. (a -> On t b) -> a -> On t b
withStub stubFn input = stubFn input
