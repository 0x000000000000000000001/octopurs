-- | Go -> Erlang/OTP (BEAM) -> Rust NIF-free polyglot pipeline in one PureScript codebase:
-- | - Go (`gopurs`): entry orchestrator
-- | - Erlang / BEAM (`purescript-backend-erl`): OTP crypto, warm named ETS counter, and concurrent `par2` calls into Rust
-- | - Rust (`purust`): native binary kernels isolated in a local UDS worker (zero NIF crash risk for BEAM)
module Main where

import Prelude

import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import ErlOtp as ErlOtp
import Octo
  ( Bytes
  , Erlang
  , Go
  , On
  , Rust
  , bytesFromUtf8
  , call
  , liftEffect
  , par2
  , runMain
  )
import RustKernel as RustKernel

type BeamReply =
  { otpRelease :: String
  , etsCounter :: Int
  , beamSha256 :: String
  , rustFnv1a :: Int
  , rustXor :: Int
  }

processOnBeam :: String -> Bytes -> On Erlang BeamReply
processOnBeam key payload = do
  otpRelease <- liftEffect ErlOtp.otpVersion
  etsCounter <- liftEffect (ErlOtp.etsIncr key)
  let beamSha256 = ErlOtp.sha256Hex payload
  -- Erlang calls Rust directly over local UDS (NIF-free, zero BEAM scheduler blocking)
  Tuple rustFnv1a rustXor <- par2
    (call @Rust (pure (RustKernel.fnv1a32 payload)))
    (call @Rust (pure (RustKernel.xorChecksum 19 payload)))
  pure { otpRelease, etsCounter, beamSha256, rustFnv1a, rustXor }

main :: Effect Unit
main = runMain @Go do
  let msg1 = bytesFromUtf8 "beam-frame-1"
  let msg2 = bytesFromUtf8 "beam-frame-2"

  r1 <- call @Erlang (processOnBeam "jobs" msg1)
  r2 <- call @Erlang (processOnBeam "jobs" msg2)

  liftEffect do
    log "ERLANG_RUST_BEAM_OK:"
    log ("  Call 1 on BEAM (" <> r1.otpRelease <> ", warm ETS jobs=#" <> show r1.etsCounter <> "):")
    log ("    OTP sha256=" <> r1.beamSha256)
    log ("    NIF-free Erlang -> Rust: fnv1a=" <> show r1.rustFnv1a <> " xor=" <> show r1.rustXor)
    log ("  Call 2 on BEAM (" <> r2.otpRelease <> ", warm ETS jobs=#" <> show r2.etsCounter <> "):")
    log ("    OTP sha256=" <> r2.beamSha256)
    log ("    NIF-free Erlang -> Rust: fnv1a=" <> show r2.rustFnv1a <> " xor=" <> show r2.rustXor)
