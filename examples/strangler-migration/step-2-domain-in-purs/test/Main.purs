-- | Instant in-memory domain tests run via `octopurs test` (zero PHP subprocesses).
module Test.Main where

import Prelude

import Domain.Pricing (Country(..), CustomerTier(..), computePricing)
import Effect (Effect)
import Effect.Console (log)
import Octo.Test (assertEq, runInMemoryOrThrow)

main :: Effect Unit
main = do
  runInMemoryOrThrow do
    let
      frVip = computePricing
        { orderId: "ORD-1001"
        , customer: "Ada Lovelace"
        , tier: Vip
        , country: FR
        , subtotalCents: 12000
        }
      usPartner = computePricing
        { orderId: "ORD-1002"
        , customer: "Grace Hopper"
        , tier: Partner
        , country: US
        , subtotalCents: 8000
        }
    assertEq "FR VIP discount" 1200 frVip.discountCents
    assertEq "FR VIP vat" 2160 frVip.vatCents
    assertEq "FR VIP total" 12960 frVip.totalCents
    assertEq "US Partner discount" 1200 usPartner.discountCents
    assertEq "US Partner vat" 0 usPartner.vatCents
    assertEq "US Partner total" 6800 usPartner.totalCents
  log "DOMAIN_PRICING_TESTS_OK"
