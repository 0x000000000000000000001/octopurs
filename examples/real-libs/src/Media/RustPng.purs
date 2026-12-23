module Media.RustPng
  ( PngInfo
  , inspectPng
  ) where

import Prelude

import Effect (Effect)
import Octo (Bytes, On, Rust, bytesToHex, liftEffect)

type PngInfo =
  { validMagic :: Boolean
  , width :: Int
  , height :: Int
  , bitDepth :: Int
  , chunkCount :: Int
  }

foreign import rustInspectPngHexImpl :: String -> Effect PngInfo

inspectPng :: Bytes -> On Rust PngInfo
inspectPng png = liftEffect (rustInspectPngHexImpl (bytesToHex png))
