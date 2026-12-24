-- | Step 2 (Hybrid Rust entrypoint):
-- | Flipped `target = "rust"` early! TokenHash.rs now runs natively inside Rust,
-- | while unported ReceiptFmt.js runs transparently on a local @JS worker over UDS.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (JS, On, Rust, call, liftEffect, runMain)
import ReceiptFmt as ReceiptFmt
import TokenHash as TokenHash

emitSummary :: String -> Int -> On Rust Unit
emitSummary orderId totalCents = do
  let digest = TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)
  line <- call @JS (liftEffect (ReceiptFmt.formatLine orderId digest totalCents))
  liftEffect (log line)

main :: Effect Unit
main = runMain @Rust do
  emitSummary "ORD-1001" 12960
  emitSummary "ORD-1002" 6800
