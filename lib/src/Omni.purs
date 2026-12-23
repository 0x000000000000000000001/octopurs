-- | Multi-tier polyglot runtime API for omnipurs.
-- |
-- | 100% standard PureScript 0.15 syntax: works with upstream `purs` / IDE / LSP
-- | while `omnipurs` (`mu` + `Omni.Split` + `Omni.CodecGen`) splits `call @Target`
-- | blocks across native Go, Rust, JS, and PHP runtimes over Unix Domain Sockets.
module Omni
  ( Go
  , Rust
  , JS
  , PHP
  , Browser
  , WGSL
  , On(..)
  , Handle(..)
  , HandlePool(..)
  , Resource(..)
  , StreamSink(..)
  , mkStreamSink
  , HttpContext
  , call
  , callStream
  , emit
  , throw
  , catch
  , getHttpContext
  , setBrowserAuthToken
  , runMain
  , runOnCallback
  , makeOn
  , invokeRpc
  , invokeStreamRpc
  , serveEndpoint
  , servePublicEndpoint
  , serveWorker
  , servePublicWorker
  , liftEffectInternal
  , bindOn
  , pureOn
  , resource
  , resourceWithClose
  , use
  , mkHandlePool
  , allocHandle
  , derefHandle
  , releaseHandle
  , module EffectClassExports
  , module WireExports
  ) where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Class (class MonadEffect)
import Effect.Class (liftEffect) as EffectClassExports
import Effect.Exception as Exn
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Effect.Unsafe (unsafePerformEffect)
import Omni.Runtime (getHttpContextImpl, registerShutdownHook, setBrowserAuthTokenImpl)
import Omni.Transport (Responder, callStreamUds, callUds, replyErr, replyOk, servePublicHttp, serveUds)
import Omni.Wire (Bytes, Reader, Writer, bytesConcat, bytesFromHex, bytesFromUtf8, bytesLength, bytesToHex, bytesToUtf8, finishWriter, newReader, newWriter) as WireExports
import Omni.Wire (Bytes)

-- | Phantom runtime target tags.
data Go
data Rust
data JS
data PHP
data Browser
data WGSL

-- | HTTP request metadata populated inside public `Browser -> Go/Rust` endpoints.
type HttpContext =
  { method :: String
  , path :: String
  , authBearer :: Maybe String
  , sessionCookie :: Maybe String
  , userAgent :: String
  , remoteAddr :: String
  }

-- | Read the active HTTP request context inside a public backend endpoint.
getHttpContext :: forall t. On t HttpContext
getHttpContext = liftEffectInternal do
  raw <- getHttpContextImpl
  pure
    { method: raw.method
    , path: raw.path
    , authBearer: if raw.authBearer == "" then Nothing else Just raw.authBearer
    , sessionCookie: if raw.sessionCookie == "" then Nothing else Just raw.sessionCookie
    , userAgent: raw.userAgent
    , remoteAddr: raw.remoteAddr
    }

-- | Set the Bearer token attached to subsequent `Browser -> Backend` binary HTTP requests.
setBrowserAuthToken :: String -> On Browser Unit
setBrowserAuthToken token = liftEffectInternal (setBrowserAuthTokenImpl token)

-- | A computation that executes on runtime `t`.
-- | Deliberately a single-constructor `data` (not a `newtype`) so `mu` preserves
-- | `On t a` in CoreFn types for `Omni.Split` target and return-type analysis.
data On (t :: Type) a = On ((Either String a -> Effect Unit) -> Effect Unit)

instance Functor (On t) where
  map f (On run) = On \k ->
    run case _ of
      Left err -> k (Left err)
      Right a -> k (Right (f a))

instance Apply (On t) where
  apply (On runF) (On runA) = On \k ->
    runF case _ of
      Left err -> k (Left err)
      Right f ->
        runA case _ of
          Left err -> k (Left err)
          Right a -> k (Right (f a))

instance Applicative (On t) where
  pure a = On \k -> k (Right a)

instance Bind (On t) where
  bind (On runA) f = On \k ->
    runA case _ of
      Left err -> k (Left err)
      Right a -> case f a of
        On runB -> runB k

instance Monad (On t)

instance MonadEffect (On t) where
  liftEffect eff = On \k -> do
    a <- eff
    k (Right a)

-- | Internal monomorphic `Effect -> On t` helper emitted by `Omni.Split` in CoreFn.
-- | User code should use standard `liftEffect` (re-exported from `Effect.Class`).
liftEffectInternal :: forall t a. Effect a -> On t a
liftEffectInternal eff = On \k -> do
  a <- eff
  k (Right a)

-- | Construct an `On t` from a raw callback continuation.
makeOn :: forall t a. ((Either String a -> Effect Unit) -> Effect Unit) -> On t a
makeOn = On

-- | Abort an `On t` computation with an error message propagated across IPC boundaries.
throw :: forall t a. String -> On t a
throw msg = On \k -> k (Left msg)

-- | Catch an error raised with `Omni.throw` (including across runtime boundaries).
catch :: forall t a. On t a -> (String -> On t a) -> On t a
catch (On run) handler = On \k ->
  run case _ of
    Right a -> k (Right a)
    Left err -> case handler err of
      On runH -> runH k

-- | Cross a runtime boundary from `from` to `to`.
-- |
-- | At compile time, `Omni.Split` detects every `call @To expr`, analyzes its
-- | captured free variables, synthesizes binary codecs from `mu`'s typed IR,
-- | lifts `expr` into target `to`'s worker dispatcher, and rewrites this site
-- | into a framed UDS RPC (or executes in-process with zero IPC if `from == to`).
call :: forall @to from a. On to a -> On from a
call (On run) = On run

-- | Typed sink passed to a remote streaming producer inside `callStream @Target`.
data StreamSink a = StreamSink (a -> Effect Unit)

mkStreamSink :: forall a. (a -> Effect Unit) -> StreamSink a
mkStreamSink = StreamSink

-- | Emit one typed chunk on a `StreamSink a`.
emit :: forall t a. StreamSink a -> a -> On t Unit
emit (StreamSink send) a = liftEffectInternal (send a)

-- | Stream typed values of type `a` from target `to` back to `from` over UDS, TCP, or WebSocket.
-- | When executed in-memory (without `Omni.Split`), invokes `consumer` directly in-process.
callStream
  :: forall @to from a
   . (StreamSink a -> On to Unit)
  -> (a -> On from Unit)
  -> On from Unit
callStream producer consumer = On \k ->
  let
    sink = StreamSink \a -> runOnCallback (consumer a) \_ -> pure unit
  in
    runOnCallback (producer sink) k

-- | Run an `On t` program as the entry point of target `t`.
runMain :: forall t. On t Unit -> Effect Unit
runMain (On run) =
  run case _ of
    Right _ -> pure unit
    Left err -> Exn.throw ("omnipurs runtime error: " <> err)

runOnCallback :: forall t a. On t a -> (Either String a -> Effect Unit) -> Effect Unit
runOnCallback (On run) = run

-- | Internal runtime helper emitted by `Omni.Split` at rewritten `call` call sites.
invokeRpc
  :: forall t a
   . String
  -> Int
  -> String
  -> Effect Bytes
  -> (Bytes -> Effect a)
  -> On t a
invokeRpc target opId site encodeReq decodeRes = On \k -> do
  reqBytes <- encodeReq
  callUds target opId site reqBytes case _ of
    Left err -> k (Left err)
    Right resBytes -> do
      val <- decodeRes resBytes
      k (Right val)

-- | Internal runtime helper emitted by `Omni.Split` at rewritten `callStream` sites.
invokeStreamRpc
  :: forall t a
   . String
  -> Int
  -> String
  -> Effect Bytes
  -> (Bytes -> Effect a)
  -> (a -> On t Unit)
  -> On t Unit
invokeStreamRpc target opId site encodeReq decodeChunk consumer = On \k -> do
  reqBytes <- encodeReq
  callStreamUds target opId site reqBytes
    (\chunkBytes -> do
      val <- decodeChunk chunkBytes
      runOnCallback (consumer val) \_ -> pure unit
    )
    k

-- | Direct monomorphic-friendly bind/pure helpers for IR-synthesized worker dispatchers.
bindOn :: forall t a b. On t a -> (a -> On t b) -> On t b
bindOn = bind

pureOn :: forall t a. a -> On t a
pureOn = pure

-- | Internal runtime helper emitted by `Omni.Split` inside synthesized worker dispatchers.
serveEndpoint
  :: forall t
   . (Int -> Bytes -> On t Bytes)
  -> Effect Unit
serveEndpoint dispatch =
  serveUds \opId payload responder ->
    runOnCallback (dispatch opId payload) case _ of
      Left err -> replyErr responder err
      Right resBytes -> replyOk responder resBytes

-- | Public HTTP/WS gateway helper emitted by `Omni.Split` for `Browser -> Go/Rust/JS` endpoints.
servePublicEndpoint
  :: forall t
   . (Int -> Bytes -> On t Bytes)
  -> Effect Unit
servePublicEndpoint publicDispatch =
  servePublicHttp \opId payload responder ->
    runOnCallback (publicDispatch opId payload) case _ of
      Left err -> replyErr responder err
      Right resBytes -> replyOk responder resBytes

-- | Unified worker dispatcher supporting both unary (`replyOk`) and streaming (`sendStreamChunk`/`sendStreamEnd`) endpoints.
serveWorker
  :: forall t
   . (Int -> Bytes -> Responder -> On t Unit)
  -> Effect Unit
serveWorker dispatch =
  serveUds \opId payload responder ->
    runOnCallback (dispatch opId payload responder) case _ of
      Left err -> replyErr responder err
      Right _ -> pure unit

-- | Unified public HTTP/WS gateway dispatcher supporting unary HTTP/WS and streaming WS endpoints.
servePublicWorker
  :: forall t
   . (Int -> Bytes -> Responder -> On t Unit)
  -> Effect Unit
servePublicWorker publicDispatch =
  servePublicHttp \opId payload responder ->
    runOnCallback (publicDispatch opId payload responder) case _ of
      Left err -> replyErr responder err
      Right _ -> pure unit

-- | Persistent per-runtime resource (e.g. Playwright browser, DB pool, warm cache).
-- | Initialized lazily once inside target `t` and reused across IPC calls.
data Resource (t :: Type) a = Resource
  { name :: String
  , acquire :: On t a
  , release :: Maybe (a -> Effect Unit)
  , cache :: Ref (Maybe a)
  }

resource :: forall t a. String -> On t a -> Resource t a
resource name acquire = Resource
  { name
  , acquire
  , release: Nothing
  , cache: unsafePerformEffect (Ref.new Nothing)
  }

-- | Persistent per-runtime resource with a destructor invoked on worker shutdown (`SIGTERM`).
resourceWithClose :: forall t a. String -> On t a -> (a -> Effect Unit) -> Resource t a
resourceWithClose name acquire release = Resource
  { name
  , acquire
  , release: Just release
  , cache: unsafePerformEffect (Ref.new Nothing)
  }

use :: forall t a. Resource t a -> On t a
use (Resource r) = On \k -> do
  cached <- Ref.read r.cache
  case cached of
    Just val -> k (Right val)
    Nothing ->
      runOnCallback r.acquire case _ of
        Left err -> k (Left err)
        Right val -> do
          Ref.write (Just val) r.cache
          case r.release of
            Just closeFn -> registerShutdownHook (closeFn val)
            Nothing -> pure unit
          k (Right val)

-- | Opaque handle belonging strictly to runtime `t`.
-- | Travels over UDS as an `Int` ID, but can only be dereferenced inside `On t`.
newtype Handle (t :: Type) a = Handle Int

-- | Type-safe per-runtime handle table (zero unsafeCoerce).
data HandlePool (t :: Type) a = HandlePool
  { name :: String
  , store :: Ref { nextId :: Int, entries :: Array { id :: Int, val :: a } }
  }

mkHandlePool :: forall t a. String -> HandlePool t a
mkHandlePool name = HandlePool
  { name
  , store: unsafePerformEffect (Ref.new { nextId: 1, entries: [] })
  }

allocHandle :: forall t a. HandlePool t a -> a -> On t (Handle t a)
allocHandle (HandlePool p) val = liftEffectInternal do
  st <- Ref.read p.store
  let hid = st.nextId
  Ref.write
    { nextId: hid + 1
    , entries: Array.snoc st.entries { id: hid, val }
    }
    p.store
  pure (Handle hid)

derefHandle :: forall t a. HandlePool t a -> Handle t a -> On t a
derefHandle (HandlePool p) (Handle hid) = On \k -> do
  st <- Ref.read p.store
  case Array.find (\e -> e.id == hid) st.entries of
    Just entry -> k (Right entry.val)
    Nothing -> k (Left ("Invalid or released omnipurs handle #" <> show hid <> " in pool " <> p.name))

releaseHandle :: forall t a. HandlePool t a -> Handle t a -> On t Unit
releaseHandle (HandlePool p) (Handle hid) = liftEffectInternal do
  Ref.modify_ (\st -> st { entries = Array.filter (\e -> e.id /= hid) st.entries }) p.store
