module Main where

import Prelude

import BrowserDom (appendLine)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Omni
  ( Browser
  , Bytes
  , Go
  , On
  , Rust
  , bytesFromUtf8
  , bytesLength
  , callOn
  , getHttpContext
  , liftOnEffect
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
  callOn @Go do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        digestHex <- callOn @Rust do
          liftOnEffect (signPayloadNative docId payload)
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
main = runMain do
  let payload = bytesFromUtf8 "omnipurs full-stack binary payload"
  unauth <- signDocument "DOC-001" payload
  liftOnEffect (appendLine ("unauth -> " <> formatOutcome unauth))

  setBrowserAuthToken "demo-secret-token"
  authed <- signDocument "DOC-001" payload
  liftOnEffect (appendLine ("authed -> " <> formatOutcome authed))
