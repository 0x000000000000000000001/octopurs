-- | Step 2: Business pricing rules extracted from legacy PHP into pure PureScript ADTs.
-- | Zero FFI: compiles natively to Go/Rust/JS and runs in-memory under `octopurs test`.
module Domain.Pricing
  ( CustomerTier(..)
  , Country(..)
  , OrderInput
  , PricedOrder
  , tierLabel
  , computePricing
  ) where

import Prelude

data CustomerTier
  = Standard
  | Vip
  | Partner

data Country
  = FR
  | DE
  | US

type OrderInput =
  { orderId :: String
  , customer :: String
  , tier :: CustomerTier
  , country :: Country
  , subtotalCents :: Int
  }

type PricedOrder =
  { orderId :: String
  , customer :: String
  , tierLabel :: String
  , subtotalCents :: Int
  , discountCents :: Int
  , netCents :: Int
  , vatCents :: Int
  , totalCents :: Int
  }

tierLabel :: CustomerTier -> String
tierLabel = case _ of
  Standard -> "standard"
  Vip -> "vip"
  Partner -> "partner"

discountPercent :: CustomerTier -> Int
discountPercent = case _ of
  Standard -> 0
  Vip -> 10
  Partner -> 15

vatPercent :: Country -> Int
vatPercent = case _ of
  FR -> 20
  DE -> 19
  US -> 0

computePricing :: OrderInput -> PricedOrder
computePricing o =
  let
    discountCents = (o.subtotalCents * discountPercent o.tier) / 100
    netCents = o.subtotalCents - discountCents
    vatCents = (netCents * vatPercent o.country) / 100
    totalCents = netCents + vatCents
  in
    { orderId: o.orderId
    , customer: o.customer
    , tierLabel: tierLabel o.tier
    , subtotalCents: o.subtotalCents
    , discountCents
    , netCents
    , vatCents
    , totalCents
    }
