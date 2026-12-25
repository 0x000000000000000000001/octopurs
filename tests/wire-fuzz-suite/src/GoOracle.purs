module GoOracle
  ( float64BitsHex
  , fromFloat64BitsHex
  , makePatternBytes
  , bytesSha256Hex
  , makeRepeatString
  , stringUtf8ByteLen
  , makeSurrogateBoundaryStr
  ) where

import Octo (Bytes)

foreign import float64BitsHex :: Number -> String
foreign import fromFloat64BitsHex :: String -> Number
foreign import makePatternBytes :: Int -> Int -> Bytes
foreign import bytesSha256Hex :: Bytes -> String
foreign import makeRepeatString :: String -> Int -> String
foreign import stringUtf8ByteLen :: String -> Int
foreign import makeSurrogateBoundaryStr :: String
