module ErlOtp
  ( otpVersion
  , sha256Hex
  , etsIncr
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import otpVersion :: Effect String
foreign import sha256Hex :: Bytes -> String
foreign import etsIncr :: String -> Effect Int
