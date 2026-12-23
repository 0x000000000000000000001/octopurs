module BrowserDom
  ( appendLine
  ) where

import Prelude

import Effect (Effect)

foreign import appendLine :: String -> Effect Unit
