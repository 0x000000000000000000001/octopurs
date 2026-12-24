-- | Zero-config (`octopurs.toml` omitted!) test showcasing:
-- | 1. 1-line `callAff @Rust` and `callAff @Go` directly inside `Effect.Aff` (polymorphic `On t` + same-target zero-IPC).
-- | 2. Minimal FFI pattern: pure PureScript ADT (`BufferOp`) matched on Rust,
-- |    calling primitive-only `RustOps.rs` via `liftEffect`.
-- | 3. Native `Data.ArrayBuffer.Types.ArrayBuffer` wire codec across Go <-> JS.
-- | 4. `Octo.Shm` (`mmap`) passing a 4 MB buffer across Go -> Rust -> JS -> PHP via a tiny `ShmRef`.
module Main where

import Prelude

import AbBridge (arrayBufferByteLen, mkArrayBuffer)
import Data.ArrayBuffer.Types (ArrayBuffer)
import Data.Either (Either(..))
import Effect (Effect)
import Effect.Aff (runAff_)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Effect.Exception (message, throw)
import Octo (Bytes, Go, JS, On, PHP, Rust, bytesConcat, bytesFromUtf8, bytesLength, call)
import Octo.Aff (callAff, toAff)
import Octo.Shm (shmRead, withShm)
import RustOps (reverseAndChecksum, xorAndChecksum)

-- | Rich ADT matched in pure PureScript compiled directly on Rust (`purust`).
data BufferOp
  = XorMask Int
  | WeightedReverse

data OpOutcome
  = Computed { opName :: String, checksum :: Int, byteLen :: Int }

-- | Target-polymorphic logic: matches ADT in pure PureScript, delegates primitives to sibling FFI (.rs on Rust, .go on Go).
runOp :: forall t. BufferOp -> Bytes -> On t OpOutcome
runOp op payload = case op of
  XorMask mask -> do
    cs <- liftEffect (xorAndChecksum mask payload)
    pure (Computed { opName: "xor", checksum: cs, byteLen: bytesLength payload })
  WeightedReverse -> do
    cs <- liftEffect (reverseAndChecksum payload)
    pure (Computed { opName: "rev", checksum: cs, byteLen: bytesLength payload })

buildLargeBytes :: Int -> Bytes -> Bytes
buildLargeBytes 0 acc = acc
buildLargeBytes n acc = buildLargeBytes (n - 1) (bytesConcat acc acc)

main :: Effect Unit
main = runAff_ (case _ of
  Left err -> do
    log ("AFF_ERR: " <> message err)
    throw ("AFF_ERR: " <> message err)
  Right _ -> pure unit) do
  -- 1. 1-line callAff @Rust vs callAff @Go (same polymorphic runOp, Rust UDS vs Go in-process zero-IPC)!
  let sample = bytesFromUtf8 "octopurs-aff-wire-payload"
  outcome <- callAff @Rust (runOp (XorMask 42) sample)
  goOutcome <- callAff @Go (runOp (XorMask 42) sample)

  -- 2. Native Data.ArrayBuffer.Types.ArrayBuffer across Go -> Rust -> PHP -> JS -> Go!
  let abIn :: ArrayBuffer
      abIn = mkArrayBuffer "hello-arraybuffer-wire"
  abRs <- callAff @Rust (pure abIn)
  abPhp <- callAff @PHP (pure abRs)
  abEcho <- callAff @JS (pure abPhp)
  let abLen = arrayBufferByteLen abEcho

  -- 3. Multi-MB (4 MB) buffer via Octo.Shm (mmap) across Go -> Rust -> JS -> PHP!
  let chunk64 = bytesFromUtf8 "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
  -- 64 * 2^16 = 4,194,304 bytes (4 MiB)
  let big4mb = buildLargeBytes 16 chunk64
  shmStats <- toAff ((withShm big4mb \ref -> do
      rsLen <- call @Rust do
        bs <- liftEffect (shmRead ref)
        pure (bytesLength bs)
      jsLen <- call @JS do
        bs <- liftEffect (shmRead ref)
        pure (bytesLength bs)
      phpLen <- call @PHP do
        bs <- liftEffect (shmRead ref)
        pure (bytesLength bs)
      pure { rsLen, jsLen, phpLen }) :: On Go _)

  liftEffect do
    case outcome, goOutcome of
      Computed r, Computed g -> do
        when (r.opName /= "xor" || r.byteLen /= 25)
          (throw ("unexpected rust outcome: " <> r.opName))
        when (r.checksum /= g.checksum)
          (throw ("rust/go checksum mismatch: " <> show r.checksum <> " vs " <> show g.checksum))
        when (abLen /= 22)
          (throw ("unexpected ArrayBuffer length: " <> show abLen))
        when (shmStats.rsLen /= 4194304 || shmStats.jsLen /= 4194304 || shmStats.phpLen /= 4194304)
          (throw ("unexpected 4MB shm lengths: " <> show shmStats.rsLen))
        log ("DX_SUITE_OK: callAff=xor(" <> show r.checksum <> ",go=" <> show g.checksum <> ") abLen=" <> show abLen <> " shm4MB=" <> show shmStats.rsLen <> "/" <> show shmStats.jsLen <> "/" <> show shmStats.phpLen)
