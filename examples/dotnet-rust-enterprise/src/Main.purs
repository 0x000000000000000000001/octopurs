-- | Go -> .NET (C# + F#) -> Rust polyglot enterprise pipeline in one typed PureScript codebase:
-- | - Go (`gopurs`): entry orchestrator driving requests over local Unix Domain Sockets
-- | - .NET (`sharpurs`, `@DotNet`): warm `Octo.Resource` counter combining BOTH native C# (`.cs`)
-- |   and native F# (`.fs` via `FFI.FSharp.fsproj`) FFI in the same worker, plus direct `@Rust` IPC
-- | - Rust (`purust`): native binary FNV-1a and XOR checksums over `&[u8]` (`Bytes`)
module Main where

import Prelude

import CsEngine as CsEngine
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import FsPricing as FsPricing
import Octo
  ( Bytes
  , DotNet
  , Go
  , On
  , Resource
  , Rust
  , bytesFromUtf8
  , call
  , liftEffect
  , par2
  , resource
  , runMain
  , use
  )
import RustDigest as RustDigest

type EnterpriseOrder =
  { id :: String
  , tier :: String
  , qty :: Int
  , unitCents :: Int
  , taxBps :: Int
  , riskSignals :: Array Number
  , payload :: Bytes
  }

type OrderQuote =
  { id :: String
  , dotnetRuntime :: String
  , fsharpRuntime :: String
  , discountPct :: Int
  , totalCents :: Int
  , riskScore :: Number
  , csSha256 :: String
  , rustFnv1a :: Int
  , rustXor :: Int
  , warmOrderCall :: Int
  }

warmOrderCounter :: Resource DotNet (Ref.Ref Int)
warmOrderCounter = resource "dotnet-order-counter" (liftEffect (Ref.new 0))

quoteOnDotNet :: EnterpriseOrder -> On DotNet OrderQuote
quoteOnDotNet order = do
  dotnetRuntime <- liftEffect CsEngine.dotnetRuntimeInfo
  fsharpRuntime <- liftEffect FsPricing.fsharpTag
  counter <- use warmOrderCounter
  warmOrderCall <- liftEffect (Ref.modify (_ + 1) counter)
  -- Native F# FFI rules + native C# FFI decimal tax & SHA-256 in the same @DotNet worker
  let discountPct = FsPricing.tierDiscountPct order.tier order.qty
  let riskScore = FsPricing.weightedScore order.riskSignals
  let grossCents = order.unitCents * order.qty
  let discountedCents = grossCents - (grossCents * discountPct) / 100
  let totalCents = CsEngine.applyTaxCents discountedCents order.taxBps
  let csSha256 = CsEngine.sha256Hex order.payload
  -- .NET calls Rust directly over local UDS (no hop back through Go)
  Tuple rustFnv1a rustXor <- par2
    (call @Rust (pure (RustDigest.fnv1a32 order.payload)))
    (call @Rust (pure (RustDigest.xorChecksum 42 order.payload)))
  pure
    { id: order.id
    , dotnetRuntime
    , fsharpRuntime
    , discountPct
    , totalCents
    , riskScore
    , csSha256
    , rustFnv1a
    , rustXor
    , warmOrderCall
    }

main :: Effect Unit
main = runMain @Go do
  let
    orderA :: EnterpriseOrder
    orderA =
      { id: "ent-2027-001"
      , tier: "enterprise"
      , qty: 12
      , unitCents: 1000
      , taxBps: 2000
      , riskSignals: [ 0.5, 1.0, 1.5 ]
      , payload: bytesFromUtf8 "order:ent-2027-001:usd"
      }

    orderB :: EnterpriseOrder
    orderB =
      { id: "ent-2027-002"
      , tier: "vip"
      , qty: 6
      , unitCents: 2500
      , taxBps: 850
      , riskSignals: [ 1.0, 2.0 ]
      , payload: bytesFromUtf8 "order:ent-2027-002:usd"
      }

  r1 <- call @DotNet (quoteOnDotNet orderA)
  r2 <- call @DotNet (quoteOnDotNet orderB)

  liftEffect do
    log "DOTNET_RUST_ENTERPRISE_OK:"
    log ("  Order 1 (" <> r1.id <> ") on " <> r1.dotnetRuntime <> " + " <> r1.fsharpRuntime <> " (warmOrderCall=#" <> show r1.warmOrderCall <> "):")
    log ("    discountPct=" <> show r1.discountPct <> " totalCents=" <> show r1.totalCents <> " riskScore=" <> show r1.riskScore <> " csSha256=" <> r1.csSha256)
    log ("    direct DotNet -> Rust digest: fnv1a=" <> show r1.rustFnv1a <> " xor=" <> show r1.rustXor)
    log ("  Order 2 (" <> r2.id <> ") on " <> r2.dotnetRuntime <> " + " <> r2.fsharpRuntime <> " (warmOrderCall=#" <> show r2.warmOrderCall <> "):")
    log ("    discountPct=" <> show r2.discountPct <> " totalCents=" <> show r2.totalCents <> " riskScore=" <> show r2.riskScore <> " csSha256=" <> r2.csSha256)
    log ("    direct DotNet -> Rust digest: fnv1a=" <> show r2.rustFnv1a <> " xor=" <> show r2.rustXor)
