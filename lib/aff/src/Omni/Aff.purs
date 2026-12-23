-- | One-line `Aff` / `MonadAff` integration for existing PureScript applications.
-- |
-- | Automatically discovered when a project depends on `aff` (`Effect.Aff`).
-- | `Omni.Split` detects `callAff @Target body` directly at the call site,
-- | lifts `body` into target `Target`'s worker, and rewrites the site into
-- | `invokeRpcAff` without manual `On -> Aff` plumbing (or runs directly
-- | in-process with zero IPC when `Target` matches the current runtime).
module Omni.Aff
  ( callAff
  , onToAff
  , invokeRpcAff
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Effect.Aff (Aff, makeAff, nonCanceler)
import Effect.Aff.Class (class MonadAff, liftAff)
import Effect.Exception (error)
import Omni (Bytes, On, invokeRpc, runOnCallback)

-- | Convert any `On t a` computation into an `Aff a`.
onToAff :: forall t a. On t a -> Aff a
onToAff onComp = makeAff \cb -> do
  runOnCallback onComp case _ of
    Left err -> cb (Left (error err))
    Right a -> cb (Right a)
  pure nonCanceler

-- | Run `On to a` on target `to` directly from any `Aff` or `MonadAff m` context.
-- | In-memory (without `Omni.Split`), or when `to` is the current runtime, executes directly in-process.
callAff :: forall @to m a. MonadAff m => On to a -> m a
callAff onComp = liftAff (onToAff onComp)

-- | Internal runtime helper emitted by `Omni.Split` at rewritten `callAff` sites.
invokeRpcAff
  :: forall m t a
   . MonadAff m
  => String
  -> Int
  -> String
  -> Effect Bytes
  -> (Bytes -> Effect a)
  -> m a
invokeRpcAff target opId site encodeReq decodeRes =
  liftAff (onToAff (invokeRpc target opId site encodeReq decodeRes :: On t a))
