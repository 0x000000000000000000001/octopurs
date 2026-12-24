-- | Step 3: HTML receipt renderer ported to pure PureScript.
-- | Replacing LegacyReceipt removes the last `call @PHP` in the project.
module Receipt (renderReceipt) where

import Prelude

import Data.String as String
import Data.String.Pattern (Pattern(..), Replacement(..))
import Domain.Pricing (PricedOrder)

escapeHtml :: String -> String
escapeHtml =
  String.replaceAll (Pattern "&") (Replacement "&amp;")
    >>> String.replaceAll (Pattern "\"") (Replacement "&quot;")
    >>> String.replaceAll (Pattern "'") (Replacement "&#039;")
    >>> String.replaceAll (Pattern "<") (Replacement "&lt;")
    >>> String.replaceAll (Pattern ">") (Replacement "&gt;")

renderReceipt :: String -> PricedOrder -> String
renderReceipt brand p =
  "<receipt brand=\"" <> escapeHtml brand <> "\""
    <> " id=\"" <> escapeHtml p.orderId <> "\""
    <> " customer=\"" <> escapeHtml p.customer <> "\""
    <> " tier=\"" <> escapeHtml p.tierLabel <> "\""
    <> " subtotal=\"" <> show p.subtotalCents <> "\""
    <> " discount=\"" <> show p.discountCents <> "\""
    <> " vat=\"" <> show p.vatCents <> "\""
    <> " total=\"" <> show p.totalCents <> "\"/>"
