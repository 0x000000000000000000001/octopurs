module RustCrypto
  ( signPayloadNative
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import signPayloadNative :: String -> Bytes -> Effect String
