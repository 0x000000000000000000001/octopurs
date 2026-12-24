-- | Step 2: Shrunk PHP FFI facade. Only the legacy HTML receipt renderer remains in PHP;
-- | all pricing and tax logic now runs natively in PureScript on @Server.
module LegacyReceipt (renderReceipt) where

import Prelude

import Domain.Pricing (PricedOrder)
import Effect (Effect)
import Octo (On, PHP, Resource, liftEffect, resource, use)

foreign import data LegacyServiceHandle :: Type

foreign import bootServiceImpl :: String -> Effect LegacyServiceHandle
foreign import renderReceiptImpl
  :: LegacyServiceHandle
  -> String
  -> String
  -> String
  -> Int
  -> Int
  -> Int
  -> Int
  -> Effect String

warmLegacyService :: Resource PHP LegacyServiceHandle
warmLegacyService =
  resource "legacy-receipt-service" (liftEffect (bootServiceImpl "Acme Studio"))

renderReceipt :: PricedOrder -> On PHP String
renderReceipt p = do
  svc <- use warmLegacyService
  liftEffect
    ( renderReceiptImpl
        svc
        p.orderId
        p.customer
        p.tierLabel
        p.subtotalCents
        p.discountCents
        p.vatCents
        p.totalCents
    )
