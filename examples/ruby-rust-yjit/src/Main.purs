-- | Go -> Ruby (YJIT) -> Rust polyglot billing pipeline in one typed PureScript codebase:
-- | - Go (`gopurs`): entry orchestrator driving concurrent requests
-- | - Ruby 3.3+/4.x + YJIT (`puruby`): warm `Octo.Resource` counter + BigDecimal/SHA-256 Ruby FFI + direct `@Rust` IPC
-- | - Rust (`purust`): fast binary FNV-1a and XOR checksums over native `&[u8]` (`Bytes`)
module Main where

import Prelude

import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import Octo
  ( Bytes
  , Go
  , On
  , Resource
  , Ruby
  , Rust
  , bytesFromUtf8
  , call
  , liftEffect
  , par2
  , resource
  , runMain
  , use
  )
import RubyLedger as RubyLedger
import RustDigest as RustDigest

type LedgerEntry =
  { id :: String
  , grossCents :: Int
  , taxRatePct :: Number
  , payload :: Bytes
  }

type LedgerReceipt =
  { id :: String
  , rubyRuntime :: String
  , netCents :: Int
  , rubySha256 :: String
  , rustFnv1a :: Int
  , rustXor :: Int
  , warmLedgerCall :: Int
  }

warmLedgerCounter :: Resource Ruby (Ref.Ref Int)
warmLedgerCounter = resource "ruby-ledger-counter" (liftEffect (Ref.new 0))

settleOnRuby :: LedgerEntry -> On Ruby LedgerReceipt
settleOnRuby entry = do
  rubyRuntime <- liftEffect RubyLedger.rubyRuntimeInfo
  counter <- use warmLedgerCounter
  warmLedgerCall <- liftEffect (Ref.modify (_ + 1) counter)
  let netCents = RubyLedger.netAmountCents entry.grossCents entry.taxRatePct
  let rubySha256 = RubyLedger.sha256Hex entry.payload
  -- Ruby calls Rust directly over local UDS (no hop back through Go)
  Tuple rustFnv1a rustXor <- par2
    (call @Rust (pure (RustDigest.fnv1a32 entry.payload)))
    (call @Rust (pure (RustDigest.xorChecksum 42 entry.payload)))
  pure { id: entry.id, rubyRuntime, netCents, rubySha256, rustFnv1a, rustXor, warmLedgerCall }

main :: Effect Unit
main = runMain @Go do
  let
    entryA :: LedgerEntry
    entryA =
      { id: "inv-2027-001"
      , grossCents: 12500
      , taxRatePct: 20.0
      , payload: bytesFromUtf8 "ledger:inv-2027-001:eur"
      }

    entryB :: LedgerEntry
    entryB =
      { id: "inv-2027-002"
      , grossCents: 4999
      , taxRatePct: 5.5
      , payload: bytesFromUtf8 "ledger:inv-2027-002:eur"
      }

  r1 <- call @Ruby (settleOnRuby entryA)
  r2 <- call @Ruby (settleOnRuby entryB)

  liftEffect do
    log "RUBY_RUST_YJIT_OK:"
    log ("  Entry 1 (" <> r1.id <> ") settled on " <> r1.rubyRuntime <> " (warmLedgerCall=#" <> show r1.warmLedgerCall <> "):")
    log ("    netCents=" <> show r1.netCents <> " rubySha256=" <> r1.rubySha256)
    log ("    direct Ruby -> Rust digest: fnv1a=" <> show r1.rustFnv1a <> " xor=" <> show r1.rustXor)
    log ("  Entry 2 (" <> r2.id <> ") settled on " <> r2.rubyRuntime <> " (warmLedgerCall=#" <> show r2.warmLedgerCall <> "):")
    log ("    netCents=" <> show r2.netCents <> " rubySha256=" <> r2.rubySha256)
    log ("    direct Ruby -> Rust digest: fnv1a=" <> show r2.rustFnv1a <> " xor=" <> show r2.rustXor)
