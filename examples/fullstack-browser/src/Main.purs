module Main where

import Prelude

import BrowserDom (appendLine)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Octo
  ( Browser
  , Bytes
  , On
  , Rust
  , Server
  , bytesFromUtf8
  , bytesLength
  , call
  , getHttpContext
  , liftEffect
  , runMain
  , setBrowserAuthToken
  )
import RustCrypto (signPayloadNative)

data SignOutcome
  = AuthRequired String
  | SignedDoc
      { docId :: String
      , digestHex :: String
      , byteLen :: Int
      , gatewayMethod :: String
      }

signDocument :: String -> Bytes -> On Browser SignOutcome
signDocument docId payload =
  call @Server do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        digestHex <- call @Rust do
          liftEffect (signPayloadNative docId payload)
        pure
          ( SignedDoc
              { docId
              , digestHex
              , byteLen: bytesLength payload
              , gatewayMethod: ctx.method
              }
          )
      _ ->
        pure (AuthRequired ("missing or invalid bearer token on " <> ctx.path))

formatOutcome :: SignOutcome -> String
formatOutcome = case _ of
  AuthRequired reason -> "AUTH_REQUIRED:" <> reason
  SignedDoc d ->
    "SIGNED_OK:" <> d.docId
      <> " bytes=" <> show d.byteLen
      <> " method=" <> d.gatewayMethod
      <> " sha256=" <> d.digestHex

main :: Effect Unit
main = runMain @Browser do
  let payload = bytesFromUtf8 "octopurs full-stack binary payload"
  unauth <- signDocument "DOC-001" payload
  liftEffect (appendLine ("unauth -> " <> formatOutcome unauth))

  setBrowserAuthToken "demo-secret-token"
  authed <- signDocument "DOC-001" payload
  liftEffect (appendLine ("authed -> " <> formatOutcome authed))
