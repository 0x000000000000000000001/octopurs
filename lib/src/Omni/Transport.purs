module Omni.Transport
  ( callUds
  , serveUds
  , module RuntimeTransport
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Omni.Runtime (Bytes, Responder, callUdsImpl, replyErr, replyOk, serveUdsImpl)
import Omni.Runtime (Responder, replyErr, replyOk) as RuntimeTransport

-- | Callback-based framed UDS RPC call used by IR-rewritten `callOn` sites.
callUds
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Either String Bytes -> Effect Unit)
  -> Effect Unit
callUds target opId site payload k =
  callUdsImpl target opId site payload (\err -> k (Left err)) (\ok -> k (Right ok))

-- | Serve framed UDS requests on `OMNI_LISTEN_SOCK`.
serveUds :: (Int -> Bytes -> Responder -> Effect Unit) -> Effect Unit
serveUds = serveUdsImpl
