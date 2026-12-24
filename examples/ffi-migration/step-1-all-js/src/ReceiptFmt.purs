module ReceiptFmt (formatLine) where

import Effect (Effect)

foreign import formatLine :: String -> String -> Int -> Effect String
