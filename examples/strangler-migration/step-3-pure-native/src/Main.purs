-- | Step 3 (Strangler Fig complete):
-- | Zero `call @PHP` remains. `octopurs` automatically stops building and launching
-- | the PHP worker: the entire application is now a single native Go binary.
module Main where

import Prelude

import Domain.Pricing (Country(..), CustomerTier(..), OrderInput, computePricing)
import Effect (Effect)
import Effect.Console (log)
import Octo (On, Server, liftEffect, runMain)
import Receipt as Receipt

processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  let priced = computePricing order
  let html = Receipt.renderReceipt "Acme Studio" priced
  liftEffect do
    log
      ( priced.orderId
          <> " total=" <> show priced.totalCents
          <> " discount=" <> show priced.discountCents
          <> " vat=" <> show priced.vatCents
      )
    log html

main :: Effect Unit
main = runMain @Server do
  processAndPrint
    { orderId: "ORD-1001"
    , customer: "Ada Lovelace"
    , tier: Vip
    , country: FR
    , subtotalCents: 12000
    }
  processAndPrint
    { orderId: "ORD-1002"
    , customer: "Grace Hopper"
    , tier: Partner
    , country: US
    , subtotalCents: 8000
    }
