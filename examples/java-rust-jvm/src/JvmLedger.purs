module JvmLedger
  ( jvmRuntimeInfo
  , sha256Hex
  , netAmountCents
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import jvmRuntimeInfo :: Effect String
foreign import sha256Hex :: Bytes -> String
foreign import netAmountCents :: Int -> Number -> Int
