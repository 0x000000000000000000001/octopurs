module Octo.Transport
  ( callUds
  , callForgetUds
  , callStreamUds
  , serveUds
  , servePublicHttp
  , module RuntimeTransport
  ) where

import Prelude

import Data.Either (Either(..))
import Effect (Effect)
import Octo.Runtime (Bytes, Responder, callForgetUdsImpl, callStreamUdsImpl, callUdsImpl, replyErr, replyOk, sendStreamChunk, sendStreamEnd, servePublicHttpImpl, serveUdsImpl)
import Octo.Runtime (Responder, replyErr, replyOk, sendStreamChunk, sendStreamEnd) as RuntimeTransport

-- | Callback-based framed UDS / TCP / HTTP RPC call used by IR-rewritten `call` sites.
callUds
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Either String Bytes -> Effect Unit)
  -> Effect Unit
callUds target opId site payload k =
  callUdsImpl target opId site payload (\err -> k (Left err)) (\ok -> k (Right ok))

-- | Fire-and-forget framed UDS / TCP RPC call used by IR-rewritten `callAndForget` sites.
callForgetUds
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Either String Unit -> Effect Unit)
  -> Effect Unit
callForgetUds target opId site payload k =
  callForgetUdsImpl target opId site payload (\err -> k (Left err)) (k (Right unit))

-- | Callback-based streaming UDS / TCP / WebSocket RPC used by IR-rewritten `callStream` sites.
callStreamUds
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Bytes -> Effect Unit)
  -> (Either String Unit -> Effect Unit)
  -> Effect Unit
callStreamUds target opId site payload onChunk onFinish =
  callStreamUdsImpl target opId site payload onChunk (\err -> onFinish (Left err)) (onFinish (Right unit))

-- | Serve internal framed UDS/TCP requests on `OCTO_LISTEN`.
serveUds :: (Int -> Bytes -> Responder -> Effect Unit) -> Effect Unit
serveUds = serveUdsImpl

-- | Serve public untrusted Browser HTTP/WS requests on `OCTO_HTTP_ADDR`.
servePublicHttp :: (Int -> Bytes -> Responder -> Effect Unit) -> Effect Unit
servePublicHttp = servePublicHttpImpl
