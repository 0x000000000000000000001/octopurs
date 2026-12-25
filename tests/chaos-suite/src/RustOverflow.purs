module RustOverflow (makeOverflowBytes) where

import Octo (Bytes)

foreign import makeOverflowBytes :: Int -> Int -> Bytes
