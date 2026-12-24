-- | Alternative End-State (Permanent Polyglot Mix: Rust + Go):
-- | You do not have to converge to a single language. Here Node.js is completely
-- | gone, the native Rust entrypoint handles TokenHash.rs in-process, and
-- | ReceiptFmt.go stays on a local @Go worker over Unix sockets.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import Octo (Go, On, Rust, call, liftEffect, runMain)
import ReceiptFmt as ReceiptFmt
import TokenHash as TokenHash

emitSummary :: String -> Int -> On Rust Unit
emitSummary orderId totalCents = do
  let digest = TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)
  line <- call @Go (liftEffect (ReceiptFmt.formatLine orderId digest totalCents))
  liftEffect (log line)

main :: Effect Unit
main = runMain @Rust do
  emitSummary "ORD-1001" 12960
  emitSummary "ORD-1002" 6800
