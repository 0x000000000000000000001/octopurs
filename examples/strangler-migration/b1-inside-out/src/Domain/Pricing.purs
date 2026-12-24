-- | B1 (Inside-Out): Pure PureScript domain module compiled directly to native PHP
-- | via `phpurs` and called in-process by the untouched PHP host entrypoint (`run.php`).
-- | Zero supervisor change and zero rewrite of the existing PHP HTTP/CLI entrypoint.
module Domain.Pricing
  ( CustomerTier(..)
  , Country(..)
  , OrderInput
  , PricedOrder
  , parseTier
  , parseCountry
  , tierLabel
  , computePricing
  , computePricingRaw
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

parseTier :: String -> CustomerTier
parseTier = case _ of
  "vip" -> Vip
  "partner" -> Partner
  _ -> Standard

parseCountry :: String -> Country
parseCountry = case _ of
  "FR" -> FR
  "DE" -> DE
  _ -> US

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

-- | Thin primitive boundary so the existing PHP host calls pure PureScript ADTs
-- | without knowing anything about generated ADT class names.
computePricingRaw :: String -> String -> String -> String -> Int -> PricedOrder
computePricingRaw orderId customer tierStr countryStr subtotalCents =
  computePricing
    { orderId
    , customer
    , tier: parseTier tierStr
    , country: parseCountry countryStr
    , subtotalCents
    }
