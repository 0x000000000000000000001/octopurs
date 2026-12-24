-- | Step 2 (Strangler Fig - Domain in PureScript, Infra still in PHP):
-- | Pricing runs natively in Go via Domain.Pricing (ADTs, exhaustive checks).
-- | PHP is now called ONLY for rendering the legacy HTML receipt.
module Main where

import Prelude

import Domain.Pricing (Country(..), CustomerTier(..), OrderInput, computePricing)
import Effect (Effect)
import Effect.Console (log)
import LegacyReceipt as LegacyReceipt
import Octo (On, PHP, Server, call, liftEffect, runMain)

processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  let priced = computePricing order
  html <- call @PHP (LegacyReceipt.renderReceipt priced)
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
