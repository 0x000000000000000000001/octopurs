module GoChaos (killPidAfterMs, countLeakedShmFiles, getEnvStr) where

import Prelude
import Effect (Effect)

foreign import killPidAfterMs :: Int -> Int -> Effect Unit
foreign import countLeakedShmFiles :: Effect Int
foreign import getEnvStr :: String -> Effect String
