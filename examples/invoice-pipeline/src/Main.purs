-- | 4-runtime Case-2 omnipurs POC: Go + PHP + JS + Rust in one PureScript file.
-- |
-- | Notice:
-- | - Zero manual RPC contracts, zero JSON codecs, zero .proto files.
-- | - Nested mesh call: Go -> PHP -> Rust directly over Unix Domain Sockets.
-- | - Projection narrowing: `callOn @Rust` inside PHP only captures `invoice.country`
-- |   and `invoice.subtotalCents` (not the full Invoice record).
-- | - Persistent `Omni.Resource` + type-safe `Handle JS StagedPdf` on the JS runtime.
-- | - Pure PureScript helper (`addCanonicalBanner`) compiled natively into Rust.
module Main where

import Prelude

import Data.Maybe (Maybe(..))
import Data.String as String
import Effect (Effect)
import Effect.Console (log)
import Invoice.JsPdf as JsPdf
import Invoice.PhpTwig as PhpTwig
import Invoice.RustCrypto as RustCrypto
import Invoice.Types (Country(..), Invoice, SignedInvoice, countryCode)
import Omni (Bytes, Go, JS, On, PHP, Rust, bytesConcat, bytesFromUtf8, bytesLength, bytesToUtf8, callOn, liftOnEffect, runMain)

-- | Pure PureScript helper defined right inside Main.purs.
-- | Because it is called inside `callOn @Rust`, Omni.Split slices it directly into
-- | the Rust binary without leaking any Go/PHP/JS dependencies.
addCanonicalBanner :: String -> Bytes -> Bytes
addCanonicalBanner keyId payload =
  bytesConcat (bytesFromUtf8 ("OMNI-SIGNED:" <> keyId <> "\n")) payload

generateSignedInvoice :: Invoice -> On Go SignedInvoice
generateSignedInvoice invoice = do
  -- 1. PHP runtime (phpurs):
  --    Directly calls Rust over UDS (mesh: PHP -> Rust) to compute tax rules,
  --    then renders HTML using PHP FFI.
  rendered <- callOn @PHP do
    tax <- callOn @Rust (RustCrypto.computeTax invoice.country invoice.subtotalCents)
    PhpTwig.renderInvoiceHtml invoice tax

  -- 2. JS runtime (purjs / Node.js):
  --    Uses a persistent `Omni.Resource` engine warmed once per process, and returns
  --    an opaque `Handle JS StagedPdf` (just an Int ID on the wire, statically confined to JS).
  staged <- callOn @JS (JsPdf.stagePdf rendered.html "A4")

  -- 3. JS runtime again: passes the opaque `Handle JS StagedPdf` back to JS to export
  --    raw binary PDF bytes and release the handle.
  pdfBytes <- callOn @JS (JsPdf.exportStagedPdf staged.handle)

  -- 4. Rust runtime (purust):
  --    Runs pure PureScript (`addCanonicalBanner`) + native Rust SHA-256/HMAC FFI
  --    in a single UDS round-trip.
  sig <- callOn @Rust do
    let canonical = addCanonicalBanner "prod-2026" pdfBytes
    RustCrypto.signPayload canonical "prod-2026"

  pure
    { invoiceId: invoice.id
    , customer: invoice.customer
    , countryCode: countryCode invoice.country
    , totalCents: rendered.tax.totalCents
    , htmlBytes: bytesLength (bytesFromUtf8 rendered.html)
    , pdfBytes
    , jsWarmRenderCount: staged.renderCount
    , phpEngine: rendered.renderedBy
    , rustTaxEngine: rendered.tax.computedBy
    , signature: sig
    }

printSummary :: SignedInvoice -> Effect Unit
printSummary s = do
  let pdfHeader = String.take 8 (bytesToUtf8 s.pdfBytes)
  log ("============================================================")
  log ("Invoice " <> s.invoiceId <> " (" <> s.customer <> " / " <> s.countryCode <> ")")
  log ("  PHP renderer : " <> s.phpEngine <> " (" <> show s.htmlBytes <> " B HTML)")
  log ("  Rust tax     : " <> s.rustTaxEngine <> " -> total=" <> show s.totalCents <> " cents")
  log ("  JS PDF       : " <> show (bytesLength s.pdfBytes) <> " B, header=" <> show pdfHeader <> ", warmRenderCount=#" <> show s.jsWarmRenderCount)
  log ("  Rust crypto  : " <> s.signature.signedBy)
  log ("    sha256     : " <> s.signature.sha256Hex)
  log ("    hmac-256   : " <> s.signature.macHex)

main :: Effect Unit
main = runMain do
  let
    inv1 :: Invoice
    inv1 =
      { id: "INV-2026-001"
      , customer: "Atelier Lumiere SAS"
      , country: FR
      , vatNumber: Just "FR42987654321"
      , subtotalCents: 125000
      , items:
          [ { label: "PureScript Compiler Engineering", qty: 2, unitCents: 50000, taxable: true }
          , { label: "UDS Polyglot Runtime Setup", qty: 1, unitCents: 25000, taxable: true }
          ]
      }

    inv2 :: Invoice
    inv2 =
      { id: "INV-2026-002"
      , customer: "Kuroshio Labs KK"
      , country: JP
      , vatNumber: Nothing
      , subtotalCents: 80000
      , items:
          [ { label: "Multi-tier Wire Codec Audit", qty: 1, unitCents: 80000, taxable: true }
          ]
      }

  liftOnEffect (log "[go] omnipurs 4-runtime Case-2 invoice pipeline starting...")
  s1 <- generateSignedInvoice inv1
  liftOnEffect (printSummary s1)
  s2 <- generateSignedInvoice inv2
  liftOnEffect (printSummary s2)
  liftOnEffect (log "============================================================")
  liftOnEffect (log "[go] Done! 4 runtimes (Go + PHP + JS + Rust) completed cleanly over UDS.")
