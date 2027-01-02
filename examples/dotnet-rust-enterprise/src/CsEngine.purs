module CsEngine
  ( dotnetRuntimeInfo
  , sha256Hex
  , applyTaxCents
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import dotnetRuntimeInfo :: Effect String
foreign import sha256Hex :: Bytes -> String
foreign import applyTaxCents :: Int -> Int -> Int
