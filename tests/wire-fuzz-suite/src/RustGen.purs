module RustGen (makePatternBytes) where

import Octo (Bytes)

foreign import makePatternBytes :: Int -> Int -> Bytes
