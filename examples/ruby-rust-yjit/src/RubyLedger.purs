module RubyLedger
  ( rubyRuntimeInfo
  , netAmountCents
  , sha256Hex
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import rubyRuntimeInfo :: Effect String
foreign import netAmountCents :: Int -> Number -> Int
foreign import sha256Hex :: Bytes -> String
