-- | Go -> Java (JVM) -> Rust polyglot ledger pipeline in one typed PureScript codebase:
-- | - Go (`gopurs`): entry orchestrator driving concurrent requests
-- | - Java 17/21+ (`javapurs`): warm `Octo.Resource` counter + BigDecimal/SHA-256 JVM FFI + direct `@Rust` IPC
-- | - Rust (`purust`): fast binary FNV-1a and XOR checksums over native `&[u8]` (`Bytes`)
module Main where

import Prelude

import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import JvmLedger as JvmLedger
import Octo
  ( Bytes
  , Go
  , Java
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

type LedgerEntry =
  { id :: String
  , grossCents :: Int
  , taxRatePct :: Number
  , payload :: Bytes
  }

type LedgerReceipt =
  { id :: String
  , jvmRuntime :: String
  , netCents :: Int
  , jvmSha256 :: String
  , rustFnv1a :: Int
  , rustXor :: Int
  , warmLedgerCall :: Int
  }

warmLedgerCounter :: Resource Java (Ref.Ref Int)
warmLedgerCounter = resource "jvm-ledger-counter" (liftEffect (Ref.new 0))

settleOnJvm :: LedgerEntry -> On Java LedgerReceipt
settleOnJvm entry = do
  jvmRuntime <- liftEffect JvmLedger.jvmRuntimeInfo
  counter <- use warmLedgerCounter
  warmLedgerCall <- liftEffect (Ref.modify (_ + 1) counter)
  let netCents = JvmLedger.netAmountCents entry.grossCents entry.taxRatePct
  let jvmSha256 = JvmLedger.sha256Hex entry.payload
  -- Java calls Rust directly over local UDS (no hop back through Go)
  Tuple rustFnv1a rustXor <- par2
    (call @Rust (pure (RustDigest.fnv1a32 entry.payload)))
    (call @Rust (pure (RustDigest.xorChecksum 42 entry.payload)))
  pure { id: entry.id, jvmRuntime, netCents, jvmSha256, rustFnv1a, rustXor, warmLedgerCall }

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

  r1 <- call @Java (settleOnJvm entryA)
  r2 <- call @Java (settleOnJvm entryB)

  liftEffect do
    log "JAVA_RUST_JVM_OK:"
    log ("  Entry 1 (" <> r1.id <> ") settled on " <> r1.jvmRuntime <> " (warmLedgerCall=#" <> show r1.warmLedgerCall <> "):")
    log ("    netCents=" <> show r1.netCents <> " jvmSha256=" <> r1.jvmSha256)
    log ("    direct Java -> Rust digest: fnv1a=" <> show r1.rustFnv1a <> " xor=" <> show r1.rustXor)
    log ("  Entry 2 (" <> r2.id <> ") settled on " <> r2.jvmRuntime <> " (warmLedgerCall=#" <> show r2.warmLedgerCall <> "):")
    log ("    netCents=" <> show r2.netCents <> " jvmSha256=" <> r2.jvmSha256)
    log ("    direct Java -> Rust digest: fnv1a=" <> show r2.rustFnv1a <> " xor=" <> show r2.rustXor)
