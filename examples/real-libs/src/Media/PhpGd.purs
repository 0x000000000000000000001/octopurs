module Media.PhpGd
  ( renderBadgePng
  ) where

import Prelude

import Effect (Effect)
import Omni (Bytes, On, PHP, bytesFromHex, liftOnEffect)

foreign import gdRenderBadgeHexImpl
  :: String
  -> Int
  -> Int
  -> Effect { pngHex :: String, blake2bHex :: String, libVersion :: String }

renderBadgePng :: String -> Int -> Int -> On PHP { png :: Bytes, blake2bHex :: String, libVersion :: String }
renderBadgePng title width height = liftOnEffect do
  res <- gdRenderBadgeHexImpl title width height
  pure
    { png: bytesFromHex res.pngHex
    , blake2bHex: res.blake2bHex
    , libVersion: res.libVersion
    }
