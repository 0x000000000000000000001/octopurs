-- | Real native libraries across 4 runtimes in one PureScript program:
-- | - PHP (`phpurs`): GD image rendering (real PNG bytes) + libsodium BLAKE2b
-- | - Rust (`purust`): binary PNG IHDR/chunk parser
-- | - Node.js (`purjs`): native Brotli compression + Ed25519 sign/verify (OpenSSL)
-- | - Go (`gopurs`): orchestration
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Media.JsCrypto as JsCrypto
import Media.PhpGd as PhpGd
import Media.RustPng as RustPng
import Octo (Go, JS, PHP, Rust, bytesLength, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Go do
  rendered <- call @PHP (PhpGd.renderBadgePng "octopurs 4-runtime PNG" 320 80)
  pngInfo  <- call @Rust (RustPng.inspectPng rendered.png)
  signed   <- call @JS (JsCrypto.compressAndSignEd25519 rendered.png)

  liftEffect do
    log ("REAL_LIBS_OK:")
    log ("  PHP GD+Sodium : " <> rendered.libVersion <> ", rawPng=" <> show (bytesLength rendered.png) <> "B, blake2b=" <> rendered.blake2bHex)
    log ("  Rust PNG parse: valid=" <> show pngInfo.validMagic <> " " <> show pngInfo.width <> "x" <> show pngInfo.height <> " bitDepth=" <> show pngInfo.bitDepth <> " chunks=" <> show pngInfo.chunkCount)
    log ("  JS Brotli+Ed  : brotli=" <> show (bytesLength signed.compressed) <> "B, ed25519Verified=" <> show signed.verified)
