module Invoice.Types where

import Prelude

import Data.Maybe (Maybe)
import Octo (Bytes)

-- | Sum-type ADT (0-arg enum): encoded on the wire as a single u8 tag.
data Country
  = FR
  | US
  | JP

derive instance Eq Country

countryCode :: Country -> String
countryCode = case _ of
  FR -> "FR"
  US -> "US"
  JP -> "JP"

-- | Sum-type ADT with mixed Number and String payloads.
data TaxRegime
  = Standard Number
  | Reduced Number String
  | Exempt String

-- | Newtype (unwrapped transparently on the wire).
newtype Cents = Cents Int

type LineItem =
  { label :: String
  , qty :: Int
  , unitCents :: Int
  , taxable :: Boolean
  }

type Invoice =
  { id :: String
  , customer :: String
  , country :: Country
  , vatNumber :: Maybe String
  , subtotalCents :: Int
  , items :: Array LineItem
  }

type TaxBreakdown =
  { regime :: TaxRegime
  , taxCents :: Int
  , totalCents :: Int
  , computedBy :: String
  }

type RenderedHtml =
  { html :: String
  , tax :: TaxBreakdown
  , renderedBy :: String
  }

type SignatureInfo =
  { sha256Hex :: String
  , macHex :: String
  , keyId :: String
  , signedBy :: String
  }

type SignedInvoice =
  { invoiceId :: String
  , customer :: String
  , countryCode :: String
  , totalCents :: Int
  , htmlBytes :: Int
  , pdfBytes :: Bytes
  , jsWarmRenderCount :: Int
  , phpEngine :: String
  , rustTaxEngine :: String
  , signature :: SignatureInfo
  }
