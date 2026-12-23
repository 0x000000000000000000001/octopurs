module RustCrypto
  ( signPayloadNative
  ) where

import Effect (Effect)
import Omni (Bytes)

foreign import signPayloadNative :: String -> Bytes -> Effect String
