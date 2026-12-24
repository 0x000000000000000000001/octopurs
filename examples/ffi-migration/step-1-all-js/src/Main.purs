-- | Step 1 (Baseline): Existing PureScript Node.js app with two .js FFI modules.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (JS, On, liftEffect, runMain)
import ReceiptFmt as ReceiptFmt
import TokenHash as TokenHash

emitSummary :: String -> Int -> On JS Unit
emitSummary orderId totalCents = do
  let digest = TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)
  line <- liftEffect (ReceiptFmt.formatLine orderId digest totalCents)
  liftEffect (log line)

main :: Effect Unit
main = runMain @JS do
  emitSummary "ORD-1001" 12960
  emitSummary "ORD-1002" 6800
