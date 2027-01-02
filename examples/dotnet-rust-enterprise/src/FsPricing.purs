module FsPricing
  ( fsharpTag
  , tierDiscountPct
  , weightedScore
  ) where

import Effect (Effect)

foreign import fsharpTag :: Effect String
foreign import tierDiscountPct :: String -> Int -> Int
foreign import weightedScore :: Array Number -> Number
