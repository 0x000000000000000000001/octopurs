module GoChaos (killPidAfterMs, killPidNow, nowMs, countLeakedShmFiles, getEnvStr) where

import Prelude
import Effect (Effect)

foreign import killPidAfterMs :: Int -> Int -> Effect Unit
foreign import killPidNow :: Int -> Effect Unit
foreign import nowMs :: Effect Int
foreign import countLeakedShmFiles :: Effect Int
foreign import getEnvStr :: String -> Effect String
