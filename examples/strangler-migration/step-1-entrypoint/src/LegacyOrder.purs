-- | Step 1: Thin FFI facade around the untouched step-0 LegacyOrderService.php.
-- | Keeps the PHP service warm in memory via Octo.Resource (booted once per worker).
module LegacyOrder
  ( LegacyOrderInput
  , LegacyOrderResult
  , processOrder
  ) where

import Prelude

import Effect (Effect)
import Octo (On, PHP, Resource, liftEffect, resource, useResource)

type LegacyOrderInput =
  { orderId :: String
  , customer :: String
  , tier :: String
  , country :: String
  , subtotalCents :: Int
  }

type LegacyOrderResult =
  { discountCents :: Int
  , netCents :: Int
  , vatCents :: Int
  , totalCents :: Int
  , html :: String
  }

foreign import data LegacyServiceHandle :: Type

foreign import bootServiceImpl :: String -> Effect LegacyServiceHandle
foreign import processOrderImpl
  :: LegacyServiceHandle
  -> String
  -> String
  -> String
  -> String
  -> Int
  -> Effect LegacyOrderResult

warmLegacyService :: Resource PHP LegacyServiceHandle
warmLegacyService =
  resource "legacy-order-service" (liftEffect (bootServiceImpl "Acme Studio"))

processOrder :: LegacyOrderInput -> On PHP LegacyOrderResult
processOrder o =
  useResource warmLegacyService \svc ->
    liftEffect (processOrderImpl svc o.orderId o.customer o.tier o.country o.subtotalCents)
