module Invoice.JsPdf
  ( PdfEngine
  , StagedPdf
  , pdfEngine
  , stagePdf
  , exportStagedPdf
  ) where

import Prelude

import Effect (Effect)
import Octo (Bytes, Handle, HandlePool, JS, On, Resource, allocHandle, bytesFromUtf8, derefHandle, liftEffect, mkHandlePool, releaseHandle, resource, use)

-- | Opaque JS PDF renderer engine kept warm across UDS calls via `Octo.Resource`.
foreign import data PdfEngine :: Type

-- | Opaque staged PDF document stored on the JS runtime via `Octo.HandlePool`.
foreign import data StagedPdf :: Type

foreign import bootPdfEngineImpl :: Effect PdfEngine
foreign import renderPdfDocImpl :: PdfEngine -> String -> String -> Effect { doc :: StagedPdf, renderCount :: Int }
foreign import serializePdfDocImpl :: StagedPdf -> Effect String

-- | Persistent per-runtime resource: booted once in Node.js and reused across IPC calls.
pdfEngine :: Resource JS PdfEngine
pdfEngine = resource "js-pdf-engine" (liftEffect bootPdfEngineImpl)

-- | Type-safe handle table for staged PDF documents living on the JS runtime.
stagedPdfPool :: HandlePool JS StagedPdf
stagedPdfPool = mkHandlePool "js-staged-pdf"

-- | Render HTML into a staged PDF on the JS runtime and return a typed Handle + warm counter.
stagePdf :: String -> String -> On JS { handle :: Handle JS StagedPdf, renderCount :: Int }
stagePdf html pageFormat = do
  engine <- use pdfEngine
  rendered <- liftEffect (renderPdfDocImpl engine html pageFormat)
  h <- allocHandle stagedPdfPool rendered.doc
  pure { handle: h, renderCount: rendered.renderCount }

-- | Export a staged PDF handle to raw PDF bytes and release it on the JS runtime.
exportStagedPdf :: Handle JS StagedPdf -> On JS Bytes
exportStagedPdf h = do
  doc <- derefHandle stagedPdfPool h
  pdfText <- liftEffect (serializePdfDocImpl doc)
  releaseHandle stagedPdfPool h
  pure (bytesFromUtf8 pdfText)
