module Media.JsCrypto
  ( BrotliSigned
  , compressAndSignEd25519
  ) where

import Prelude

import Effect (Effect)
import Omni (Bytes, JS, On, bytesFromHex, bytesToHex, liftOnEffect)

type BrotliSigned =
  { compressed :: Bytes
  , ed25519SigHex :: String
  , verified :: Boolean
  }

foreign import jsBrotliEd25519Impl
  :: String
  -> Effect { compressedHex :: String, sigHex :: String, verified :: Boolean }

compressAndSignEd25519 :: Bytes -> On JS BrotliSigned
compressAndSignEd25519 raw = liftOnEffect do
  res <- jsBrotliEd25519Impl (bytesToHex raw)
  pure
    { compressed: bytesFromHex res.compressedHex
    , ed25519SigHex: res.sigHex
    , verified: res.verified
    }
