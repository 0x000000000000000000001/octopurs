module PyModel
  ( pyRuntimeVersion
  , cosineScore
  , zScoreMax
  , sha256Hex
  ) where

import Effect (Effect)
import Octo (Bytes)

foreign import pyRuntimeVersion :: Effect String
foreign import cosineScore :: Array Number -> Array Number -> Number
foreign import zScoreMax :: Array Number -> Number
foreign import sha256Hex :: Bytes -> String
