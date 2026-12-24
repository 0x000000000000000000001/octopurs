-- | Step 1 (Strangler Fig - Entrypoint):
-- | PureScript @Server (Go) takes over the entrypoint while 100% of the untouched
-- | legacy PHP class runs warm inside the @PHP worker over local Unix sockets.
module Main where

import Prelude

import Effect (Effect)
import Effect.Console (log)
import LegacyOrder as LegacyOrder
import Octo (On, PHP, Server, call, liftEffect, runMain)

processAndPrint :: LegacyOrder.LegacyOrderInput -> On Server Unit
processAndPrint order = do
  res <- call @PHP (LegacyOrder.processOrder order)
  liftEffect do
    log
      ( order.orderId
          <> " total=" <> show res.totalCents
          <> " discount=" <> show res.discountCents
          <> " vat=" <> show res.vatCents
      )
    log res.html

main :: Effect Unit
main = runMain @Server do
  processAndPrint
    { orderId: "ORD-1001"
    , customer: "Ada Lovelace"
    , tier: "vip"
    , country: "FR"
    , subtotalCents: 12000
    }
  processAndPrint
    { orderId: "ORD-1002"
    , customer: "Grace Hopper"
    , tier: "partner"
    , country: "US"
    , subtotalCents: 8000
    }
