module Invoice.RustCrypto
  ( computeTax
  , signPayload
  ) where

import Prelude

import Effect (Effect)
import Invoice.Types (Country(..), SignatureInfo, TaxBreakdown, TaxRegime(..))
import Omni (Bytes, On, Rust, bytesToHex, liftOnEffect)

foreign import rustSignHexImpl
  :: String
  -> String
  -> Effect { sha256Hex :: String, macHex :: String, runtime :: String }

-- | Pure PureScript tax logic compiled natively to Rust (invoked directly by PHP over UDS!).
computeTax :: Country -> Int -> On Rust TaxBreakdown
computeTax country subtotalCents =
  let
    regime = case country of
      FR -> Standard 20.0
      US -> Exempt "B2B US export"
      JP -> Reduced 10.0 "JP consumption tax"
    rate = case regime of
      Standard r -> r
      Reduced r _ -> r
      Exempt _ -> 0.0
    taxCents = computePercent subtotalCents rate
  in
    pure
      { regime
      , taxCents
      , totalCents: subtotalCents + taxCents
      , computedBy: "Rust native (purust)"
      }

foreign import computePercent :: Int -> Number -> Int

-- | Compute real SHA-256 + keyed MAC in native Rust FFI over binary PDF bytes.
signPayload :: Bytes -> String -> On Rust SignatureInfo
signPayload payload keyId = liftOnEffect do
  res <- rustSignHexImpl (bytesToHex payload) keyId
  pure
    { sha256Hex: res.sha256Hex
    , macHex: res.macHex
    , keyId
    , signedBy: res.runtime
    }
