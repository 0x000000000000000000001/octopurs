-- | One-line `Aff` / `MonadAff` integration for existing PureScript applications.
-- |
-- | Automatically discovered when a project depends on `aff` (`Effect.Aff`).
-- | `Octo.Split` detects `callAff @Target body` directly at the call site,
-- | lifts `body` into target `Target`'s worker, and rewrites the site into
-- | `invokeRpcAff` without manual `On -> Aff` plumbing (or runs directly
-- | in-process with zero IPC when `Target` matches the current runtime).
module Octo.Aff
  ( callAff
  , toAff
  , fromAff
  , invokeRpcAff
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Effect.Aff (Aff, makeAff, nonCanceler, runAff_)
import Effect.Aff.Class (class MonadAff, liftAff)
import Effect.Exception (error, message)
import Octo (Bytes, On, invokeRpc, makeOn, runOnCallback)

-- | Convert any `On t a` computation into an `Aff a`.
toAff :: forall t a. On t a -> Aff a
toAff onComp = makeAff \cb -> do
  runOnCallback onComp case _ of
    Left err -> cb (Left (error err))
    Right a -> cb (Right a)
  pure nonCanceler

-- | Run a standard `Aff a` computation inside an `On t a` block on target `t`.
-- | Executes natively on target `t`'s `Aff` runtime (`purust-aff`, `gopurs-aff`,
-- | `phpurs-aff`, or JS `purescript-aff`) inside the target worker: no `Aff` or
-- | closure crosses the wire, and `throwError` propagates back as an `On` error.
fromAff :: forall t a. Aff a -> On t a
fromAff aff = makeOn \cb ->
  runAff_
    (case _ of
      Left err -> cb (Left (message err))
      Right a -> cb (Right a)
    )
    aff

-- | Run `On to a` on target `to` directly from any `Aff` or `MonadAff m` context.
-- | In-memory (without `Octo.Split`), or when `to` is the current runtime, executes directly in-process.
callAff :: forall @to m a. MonadAff m => On to a -> m a
callAff onComp = liftAff (toAff onComp)

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `callAff` sites.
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
  liftAff (toAff (invokeRpc target opId site encodeReq decodeRes :: On t a))
