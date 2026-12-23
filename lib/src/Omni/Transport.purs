module Omni.Transport
  ( callUds
  , serveUds
  , servePublicHttp
  , module RuntimeTransport
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Omni.Runtime (Bytes, Responder, callUdsImpl, replyErr, replyOk, servePublicHttpImpl, serveUdsImpl)
import Omni.Runtime (Responder, replyErr, replyOk) as RuntimeTransport

-- | Callback-based framed UDS / TCP / HTTP RPC call used by IR-rewritten `callOn` sites.
callUds
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Either String Bytes -> Effect Unit)
  -> Effect Unit
callUds target opId site payload k =
  callUdsImpl target opId site payload (\err -> k (Left err)) (\ok -> k (Right ok))

-- | Serve internal framed UDS/TCP requests on `OMNI_LISTEN`.
serveUds :: (Int -> Bytes -> Responder -> Effect Unit) -> Effect Unit
serveUds = serveUdsImpl

-- | Serve public untrusted Browser HTTP/WS requests on `OMNI_HTTP_ADDR`.
servePublicHttp :: (Int -> Bytes -> Responder -> Effect Unit) -> Effect Unit
servePublicHttp = servePublicHttpImpl
