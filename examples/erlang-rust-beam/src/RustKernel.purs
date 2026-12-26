module RustKernel (fnv1a32, xorChecksum) where

import Octo (Bytes)

foreign import fnv1a32 :: Bytes -> Int
foreign import xorChecksum :: Int -> Bytes -> Int
