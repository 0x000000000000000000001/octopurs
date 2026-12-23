module Invoice.PhpTwig
  ( renderInvoiceHtml
  ) where

import Prelude

import Data.Maybe (Maybe(..))
import Effect (Effect)
import Invoice.Types (Country, Invoice, LineItem, RenderedHtml, TaxBreakdown, TaxRegime(..), countryCode)
import Omni (On, PHP, liftOnEffect)

foreign import phpRenderHtmlImpl
  :: String
  -> String
  -> String
  -> String
  -> Array LineItem
  -> Int
  -> String
  -> Int
  -> Int
  -> Effect { html :: String, engine :: String }

renderInvoiceHtml :: Invoice -> TaxBreakdown -> On PHP RenderedHtml
renderInvoiceHtml inv tax = liftOnEffect do
  let
    vatLabel = case inv.vatNumber of
      Just v -> v
      Nothing -> "none"
    regimeLabel = case tax.regime of
      Standard rate -> "Standard " <> show rate <> "%"
      Reduced rate note -> "Reduced " <> show rate <> "% (" <> note <> ")"
      Exempt reason -> "Exempt (" <> reason <> ")"
  res <- phpRenderHtmlImpl
    inv.id
    inv.customer
    (countryCode inv.country)
    vatLabel
    inv.items
    inv.subtotalCents
    regimeLabel
    tax.taxCents
    tax.totalCents
  pure
    { html: res.html
    , tax
    , renderedBy: res.engine
    }
