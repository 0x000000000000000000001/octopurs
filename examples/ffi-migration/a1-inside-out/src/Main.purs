-- | A1 (Inside-Out): Keep the existing Node.js entrypoint (`target = "js"`) and
-- | ReceiptFmt.js completely untouched, while offloading the leaf hot path
-- | (`TokenHash.rs`) to a local @Rust worker over Unix sockets.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (JS, On, Rust, call, liftEffect, runMain)
import ReceiptFmt as ReceiptFmt
import TokenHash as TokenHash

emitSummary :: String -> Int -> On JS Unit
emitSummary orderId totalCents = do
  digest <- call @Rust (pure (TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)))
  line <- liftEffect (ReceiptFmt.formatLine orderId digest totalCents)
  liftEffect (log line)

main :: Effect Unit
main = runMain @JS do
  emitSummary "ORD-1001" 12960
  emitSummary "ORD-1002" 6800
