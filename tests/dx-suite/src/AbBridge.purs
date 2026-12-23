module AbBridge
  ( mkArrayBuffer
  , arrayBufferByteLen
  ) where

import Data.ArrayBuffer.Types (ArrayBuffer)

foreign import mkArrayBuffer :: String -> ArrayBuffer
foreign import arrayBufferByteLen :: ArrayBuffer -> Int
