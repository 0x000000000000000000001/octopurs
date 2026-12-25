module ChaosOps (getPid, sleepMs, sleepUs) where

import Prelude
import Effect (Effect)

foreign import getPid :: Effect Int
foreign import sleepMs :: Int -> Effect Unit
foreign import sleepUs :: Int -> Effect Unit
