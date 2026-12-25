module WorkerPid (getPid) where

import Effect (Effect)

foreign import getPid :: Effect Int
