-- | Step 3 (100% Native Rust):
-- | ReceiptFmt.rs is ported and the last `call @JS` is gone.
-- | `octopurs` automatically drops Node.js from the build and runtime supervisor.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (On, Rust, liftEffect, runMain)
import ReceiptFmt as ReceiptFmt
import TokenHash as TokenHash

emitSummary :: String -> Int -> On Rust Unit
emitSummary orderId totalCents = do
  let digest = TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)
  line <- liftEffect (ReceiptFmt.formatLine orderId digest totalCents)
  liftEffect (log line)

main :: Effect Unit
main = runMain @Rust do
  emitSummary "ORD-1001" 12960
  emitSummary "ORD-1002" 6800
