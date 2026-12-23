module RustOps
  ( xorAndChecksum
  , reverseAndChecksum
  ) where

import Effect (Effect)
import Omni (Bytes)

-- | Minimal FFI pattern: native Rust FFI touches ONLY primitive types (Int, String, Bytes).
-- | ADT pattern-matching stays in pure PureScript compiled natively on Rust by `purust`.
foreign import xorAndChecksum :: Int -> Bytes -> Effect Int
foreign import reverseAndChecksum :: Bytes -> Effect Int
