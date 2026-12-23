module Media.RustPng
  ( PngInfo
  , inspectPng
  ) where

import Prelude

import Effect (Effect)
import Omni (Bytes, On, Rust, bytesToHex, liftOnEffect)

type PngInfo =
  { validMagic :: Boolean
  , width :: Int
  , height :: Int
  , bitDepth :: Int
  , chunkCount :: Int
  }

foreign import rustInspectPngHexImpl :: String -> Effect PngInfo

inspectPng :: Bytes -> On Rust PngInfo
inspectPng png = liftOnEffect (rustInspectPngHexImpl (bytesToHex png))
