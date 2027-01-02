-- | Multi-tier polyglot runtime API for octopurs.
-- |
-- | 100% standard PureScript 0.15 syntax: works with upstream `purs` / IDE / LSP
-- | while `octopurs` (`mu` + `Octo.Split` + `Octo.CodecGen`) splits `call @Target`
-- | blocks across native Go, Rust, JS, and PHP runtimes over Unix Domain Sockets.
module Octo
  ( Go
  , Rust
  , JS
  , PHP
  , Erlang
  , Python
  , Java
  , DotNet
  , Ruby
  , Server
  , Browser
  , WGSL
  , class CanCall
  , class IsServerRuntime
  , On(..)
  , Audience(..)
  , Channel(..)
  , channel
  , channelName
  , Handle(..)
  , HandlePool(..)
  , Resource(..)
  , StreamSink(..)
  , mkStreamSink
  , HttpContext
  , call
  , callAndForget
  , callAndForgetFor
  , callStream
  , push
  , subscribe
  , emit
  , par2
  , par3
  , parAll
  , parTraverse
  , withTimeout
  , isCancelled
  , throw
  , catch
  , getHttpContext
  , setBrowserAuthToken
  , bindClientUser
  , joinClientTopic
  , leaveClientTopic
  , runMain
  , runOnCallback
  , makeOn
  , invokeRpc
  , invokeForgetRpc
  , invokeStreamRpc
  , invokeBrowserPush
  , invokeChannelPush
  , subscribeChannel
  , registerBrowserPushHandler
  , serveEndpoint
  , servePublicEndpoint
  , serveWorker
  , servePublicWorker
  , dispatchWorker
  , dispatchWorkerStream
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
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Class (class MonadEffect)
import Effect.Class (liftEffect) as EffectClassExports
import Effect.Exception as Exn
import Effect.Ref (Ref)
import Effect.Ref as Ref
import Effect.Unsafe (unsafePerformEffect)
import Octo.Runtime
  ( bindClientUserImpl
  , browserPushImpl
  , countDownParLatch
  , dispatchEmbeddedImpl
  , dispatchEmbeddedStreamImpl
  , getHttpContextImpl
  , getTimeoutMs
  , isCancelledImpl
  , joinClientTopicImpl
  , leaveClientTopicImpl
  , newParLatch
  , parRunTwo
  , popAutoShm
  , pushAutoShmForTarget
  , registerBrowserPushImpl
  , registerShutdownHook
  , runWithTimeoutMs
  , setBrowserAuthTokenImpl
  , subscribeChannelImpl
  , unsubscribeChannelImpl
  )
import Octo.Transport (Responder, callForgetUds, callStreamUds, callUds, replyErr, replyOk, servePublicHttp, serveUds)
import Octo.Wire (Bytes, Reader, Writer, bytesConcat, bytesFromHex, bytesFromUtf8, bytesLength, bytesToHex, bytesToUtf8, finishWriter, newReader, newWriter) as WireExports
import Octo.Wire (Bytes)
import Prim.TypeError (class Fail, Text)

-- | Phantom runtime target tags.
data Go
data Rust
data JS
data PHP
data Erlang
data Python
data Java
data DotNet
data Ruby
data Server
data Browser
data WGSL

-- | Typeclass restricting server-only primitives (`callAndForget`, `callAndForgetFor`,
-- | `push`, `bindClientUser`, `joinClientTopic`) to backend runtimes.
class IsServerRuntime (t :: Type)

instance IsServerRuntime Go
instance IsServerRuntime Rust
instance IsServerRuntime JS
instance IsServerRuntime PHP
instance IsServerRuntime Erlang
instance IsServerRuntime Python
instance IsServerRuntime Java
instance IsServerRuntime DotNet
instance IsServerRuntime Ruby
instance IsServerRuntime Server
instance Fail (Text "OctoPlacementError: server-only push/forget primitives cannot be called from @Browser; call @Server first") => IsServerRuntime Browser
instance Fail (Text "OctoPlacementError: server-only push/forget primitives cannot be called from @WGSL") => IsServerRuntime WGSL

-- | Compile-time placement safety matrix verified directly by `purs` / LSP and `mu`:
-- | - Server targets (`Go`, `Rust`, `JS`, `PHP`, `Erlang`, `Python`, `Java`, `DotNet`, `Ruby`, `Server`) may freely call any server target.
-- | - `Browser` may only call `@Server` or whitelisted public gateway targets (`Go`, `Rust`, `JS`) or itself.
-- | - Calling `Browser` from a server or calling `PHP`/`Erlang`/`Python`/`Java`/`DotNet`/`Ruby`/`WGSL` from `Browser` fails at type-check time.
class CanCall (from :: Type) (to :: Type)

instance CanCall Go Go
instance CanCall Go Rust
instance CanCall Go JS
instance CanCall Go PHP
instance CanCall Go Erlang
instance CanCall Go Python
instance CanCall Go Java
instance CanCall Go DotNet
instance CanCall Go Ruby
instance CanCall Go Server
instance CanCall Rust Go
instance CanCall Rust Rust
instance CanCall Rust JS
instance CanCall Rust PHP
instance CanCall Rust Erlang
instance CanCall Rust Python
instance CanCall Rust Java
instance CanCall Rust DotNet
instance CanCall Rust Ruby
instance CanCall Rust Server
instance CanCall JS Go
instance CanCall JS Rust
instance CanCall JS JS
instance CanCall JS PHP
instance CanCall JS Erlang
instance CanCall JS Python
instance CanCall JS Java
instance CanCall JS DotNet
instance CanCall JS Ruby
instance CanCall JS Server
instance CanCall PHP Go
instance CanCall PHP Rust
instance CanCall PHP JS
instance CanCall PHP PHP
instance CanCall PHP Erlang
instance CanCall PHP Python
instance CanCall PHP Java
instance CanCall PHP DotNet
instance CanCall PHP Ruby
instance CanCall PHP Server
instance CanCall Erlang Go
instance CanCall Erlang Rust
instance CanCall Erlang JS
instance CanCall Erlang PHP
instance CanCall Erlang Erlang
instance CanCall Erlang Python
instance CanCall Erlang Java
instance CanCall Erlang DotNet
instance CanCall Erlang Ruby
instance CanCall Erlang Server
instance CanCall Python Go
instance CanCall Python Rust
instance CanCall Python JS
instance CanCall Python PHP
instance CanCall Python Erlang
instance CanCall Python Python
instance CanCall Python Java
instance CanCall Python DotNet
instance CanCall Python Ruby
instance CanCall Python Server
instance CanCall Java Go
instance CanCall Java Rust
instance CanCall Java JS
instance CanCall Java PHP
instance CanCall Java Erlang
instance CanCall Java Python
instance CanCall Java Java
instance CanCall Java DotNet
instance CanCall Java Ruby
instance CanCall Java Server
instance CanCall DotNet Go
instance CanCall DotNet Rust
instance CanCall DotNet JS
instance CanCall DotNet PHP
instance CanCall DotNet Erlang
instance CanCall DotNet Python
instance CanCall DotNet Java
instance CanCall DotNet DotNet
instance CanCall DotNet Ruby
instance CanCall DotNet Server
instance CanCall Ruby Go
instance CanCall Ruby Rust
instance CanCall Ruby JS
instance CanCall Ruby PHP
instance CanCall Ruby Erlang
instance CanCall Ruby Python
instance CanCall Ruby Java
instance CanCall Ruby DotNet
instance CanCall Ruby Ruby
instance CanCall Ruby Server
instance CanCall Server Go
instance CanCall Server Rust
instance CanCall Server JS
instance CanCall Server PHP
instance CanCall Server Erlang
instance CanCall Server Python
instance CanCall Server Java
instance CanCall Server DotNet
instance CanCall Server Ruby
instance CanCall Server Server

instance CanCall Browser Server
instance CanCall Browser Go
instance CanCall Browser Rust
instance CanCall Browser JS
instance CanCall Browser Browser

instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @PHP") => CanCall Browser PHP
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @Erlang") => CanCall Browser Erlang
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @Python") => CanCall Browser Python
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @Java") => CanCall Browser Java
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @DotNet") => CanCall Browser DotNet
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @Ruby") => CanCall Browser Ruby
instance Fail (Text "OctoPlacementError: Browser can only call @Server or public gateway targets (@Go, @Rust, or @JS), not @WGSL") => CanCall Browser WGSL
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Go in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Go Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Rust in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Rust Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @JS in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall JS Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @PHP in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall PHP Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Erlang in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Erlang Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Python in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Python Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Java in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Java Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @DotNet in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall DotNet Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Ruby in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Ruby Browser
instance Fail (Text "OctoPlacementError: cannot call @Browser from @Server in synchronous RPC (use callAndForgetFor or Channel + push)") => CanCall Server Browser
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Go WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Rust WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall JS WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall PHP WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Erlang WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Python WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Java WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall DotNet WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Ruby WGSL
instance Fail (Text "OctoPlacementError: @WGSL kernels cannot be called via synchronous RPC (declare wgsl_kernels in octopurs.toml)") => CanCall Server WGSL

-- | Target audience for server-to-browser real-time pushes (`callAndForgetFor` and `push`).
data Audience
  = User String
  | Topic String
  | Client String
  | All

audienceKind :: Audience -> Int
audienceKind = case _ of
  All -> 0
  Client _ -> 1
  User _ -> 2
  Topic _ -> 3

audienceKey :: Audience -> String
audienceKey = case _ of
  All -> ""
  Client s -> s
  User s -> s
  Topic s -> s

-- | Typed pub-sub channel shared between server runtimes and Browser UI components.
data Channel a = Channel String

channel :: forall a. String -> Channel a
channel = Channel

channelName :: forall a. Channel a -> String
channelName (Channel name) = name

-- | HTTP request metadata populated inside public `Browser -> Server` (`Go`/`Rust`/`JS`) endpoints
-- | and propagated across cross-runtime IPC hops (`traceId`, W3C `traceparent`, `tracestate`).
type HttpContext =
  { method :: String
  , path :: String
  , authBearer :: Maybe String
  , sessionCookie :: Maybe String
  , userAgent :: String
  , remoteAddr :: String
  , traceId :: String
  , traceparent :: String
  , tracestate :: String
  , clientId :: String
  }

-- | Read the active HTTP / distributed trace context inside any backend or browser endpoint.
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
    , traceId: raw.traceId
    , traceparent: raw.traceparent
    , tracestate: raw.tracestate
    , clientId: raw.clientId
    }

-- | Set the Bearer token attached to subsequent `Browser -> Server` HTTP/WS/SSE requests.
setBrowserAuthToken :: String -> On Browser Unit
setBrowserAuthToken token = liftEffectInternal (setBrowserAuthTokenImpl token)

-- | Bind the current authenticated HTTP/WS client (`HttpContext.clientId`) to a logical `User` ID
-- | on the public gateway, enabling targeted `callAndForgetFor (User uid)` and `push ch (User uid)`.
bindClientUser :: forall t. IsServerRuntime t => String -> On t Unit
bindClientUser uid = liftEffectInternal (bindClientUserImpl uid)

-- | Subscribe the current authenticated client (`HttpContext.clientId`) to a server-authorized `Topic`.
joinClientTopic :: forall t. IsServerRuntime t => String -> On t Unit
joinClientTopic topic = liftEffectInternal (joinClientTopicImpl topic)

-- | Unsubscribe the current client (`HttpContext.clientId`) from a `Topic`.
leaveClientTopic :: forall t. IsServerRuntime t => String -> On t Unit
leaveClientTopic topic = liftEffectInternal (leaveClientTopicImpl topic)

-- | A computation that executes on runtime `t`.
-- | Deliberately a single-constructor `data` (not a `newtype`) so `mu` preserves
-- | `On t a` in CoreFn types for `Octo.Split` target and return-type analysis.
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

-- | Internal monomorphic `Effect -> On t` helper emitted by `Octo.Split` in CoreFn.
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

-- | Catch an error raised with `Octo.throw` (including across runtime boundaries).
catch :: forall t a. On t a -> (String -> On t a) -> On t a
catch (On run) handler = On \k ->
  run case _ of
    Right a -> k (Right a)
    Left err -> case handler err of
      On runH -> runH k

-- | Cross a runtime boundary from `from` to `to`.
-- |
-- | At compile time, `CanCall from to` validates placement directly in `purs` / LSP
-- | and `mu`, while `Octo.Split` analyzes captured free variables, synthesizes binary
-- | codecs, lifts `expr` into target `to`'s worker dispatcher, and rewrites this site
-- | into a framed UDS RPC (or executes in-process with zero IPC if `from == to`).
call :: forall @to from a. CanCall from to => On to a -> On from a
call (On run) = On run

-- | Fire-and-forget server-to-server call: dispatches `On to Unit` without waiting for a response.
callAndForget
  :: forall @to from
   . CanCall from to
  => IsServerRuntime from
  => IsServerRuntime to
  => On to Unit
  -> On from Unit
callAndForget (On run) = On \k -> run \_ -> k (Right unit)

-- | Fire-and-forget server-to-browser action: sends captured data over WS/SSE and triggers
-- | the compiled `On Browser Unit` action on all connected browsers matching `Audience`.
callAndForgetFor
  :: forall from
   . IsServerRuntime from
  => Audience
  -> On Browser Unit
  -> On from Unit
callAndForgetFor _ (On run) = On \k -> run \_ -> k (Right unit)

-- | Push a typed message over a `Channel a` to all connected browsers matching `Audience`.
push
  :: forall from a
   . IsServerRuntime from
  => Channel a
  -> Audience
  -> a
  -> On from Unit
push _ _ _ = pure unit

-- | Subscribe to a typed `Channel a` in the Browser (over binary WebSocket or SSE).
-- | Returns an `Effect Unit` unsubscribe action suited for component cleanup (e.g. Halogen `Finalize`).
subscribe
  :: forall a
   . Channel a
  -> (a -> On Browser Unit)
  -> On Browser (Effect Unit)
subscribe _ _ = pure (pure unit)

-- | Typed sink passed to a remote streaming producer inside `callStream @Target`.
data StreamSink a = StreamSink (a -> Effect Unit)

mkStreamSink :: forall a. (a -> Effect Unit) -> StreamSink a
mkStreamSink = StreamSink

-- | Emit one typed chunk on a `StreamSink a`.
emit :: forall t a. StreamSink a -> a -> On t Unit
emit (StreamSink send) a = liftEffectInternal (send a)

-- | Stream typed values of type `a` from target `to` back to `from` over UDS, TCP, or WebSocket.
-- | When executed in-memory (without `Octo.Split`), invokes `consumer` directly in-process.
callStream
  :: forall @to from a
   . CanCall from to
  => (StreamSink a -> On to Unit)
  -> (a -> On from Unit)
  -> On from Unit
callStream producer consumer = On \k ->
  let
    sink = StreamSink \a -> runOnCallback (consumer a) \_ -> pure unit
  in
    runOnCallback (producer sink) k

-- | Execute two `On t` computations concurrently (real parallel goroutines on Go,
-- | concurrent event-loop RPCs on Node.js/Browser) and return both results.
par2 :: forall t a b. On t a -> On t b -> On t (Tuple a b)
par2 (On runA) (On runB) = On \k -> do
  resA <- Ref.new (Nothing :: Maybe (Either String a))
  resB <- Ref.new (Nothing :: Maybe (Either String b))
  latch <- newParLatch 2
  let
    tryDone = do
      isLast <- countDownParLatch latch
      when isLast do
        ma <- Ref.read resA
        mb <- Ref.read resB
        case ma, mb of
          Just (Right a), Just (Right b) -> k (Right (Tuple a b))
          Just (Left e), _ -> k (Left e)
          _, Just (Left e) -> k (Left e)
          _, _ -> k (Left "octopurs par2: branch did not complete")
  parRunTwo
    (runA \ra -> do
      Ref.write (Just ra) resA
      tryDone)
    (runB \rb -> do
      Ref.write (Just rb) resB
      tryDone)

-- | Execute three `On t` computations concurrently.
par3 :: forall t a b c. On t a -> On t b -> On t c -> On t { a :: a, b :: b, c :: c }
par3 ma mb mc =
  map (\(Tuple a (Tuple b c)) -> { a, b, c }) (par2 ma (par2 mb mc))

-- | Execute an array of `On t` computations concurrently via divide-and-conquer, preserving order.
parAll :: forall t a. Array (On t a) -> On t (Array a)
parAll tasks = case Array.length tasks of
  0 -> pure []
  1 -> case Array.index tasks 0 of
    Just t -> map (\x -> [ x ]) t
    Nothing -> pure []
  n ->
    let
      mid = n / 2
      left = Array.slice 0 mid tasks
      right = Array.slice mid n tasks
    in
      map (\(Tuple xs ys) -> xs <> ys) (par2 (parAll left) (parAll right))

-- | Map a function producing `On t b` over an array concurrently, preserving order.
parTraverse :: forall t a b. (a -> On t b) -> Array a -> On t (Array b)
parTraverse f xs = parAll (map f xs)

-- | Scope an explicit RPC deadline (in milliseconds) for outgoing `call` / `callStream`
-- | operations inside the given `On t` block. On expiry, sends a `CANCEL` frame (`0x04`)
-- | to the remote worker without closing the persistent UDS connection.
withTimeout :: forall t a. Int -> On t a -> On t a
withTimeout ms (On run) = On \k -> do
  prev <- getTimeoutMs
  runWithTimeoutMs ms (run \res -> runWithTimeoutMs prev (k res))

-- | Check cooperatively whether the current remote RPC request has received a `CANCEL` frame.
isCancelled :: forall t. On t Boolean
isCancelled = liftEffectInternal isCancelledImpl

-- | Run an `On t` program as the entry point of target `@t` (e.g. `runMain @Go do ...`).
runMain :: forall @t. On t Unit -> Effect Unit
runMain (On run) =
  run case _ of
    Right _ -> pure unit
    Left err -> Exn.throw ("octopurs runtime error: " <> err)

runOnCallback :: forall t a. On t a -> (Either String a -> Effect Unit) -> Effect Unit
runOnCallback (On run) = run

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `call` call sites.
invokeRpc
  :: forall t a
   . String
  -> Int
  -> String
  -> Effect Bytes
  -> (Bytes -> Effect a)
  -> On t a
invokeRpc target opId site encodeReq decodeRes = On \k -> do
  prevShm <- pushAutoShmForTarget target
  reqBytes <- encodeReq
  popAutoShm prevShm
  callUds target opId site reqBytes case _ of
    Left err -> k (Left err)
    Right resBytes -> do
      val <- decodeRes resBytes
      k (Right val)

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `callAndForget` sites.
invokeForgetRpc
  :: forall t
   . String
  -> Int
  -> String
  -> Effect Bytes
  -> On t Unit
invokeForgetRpc target opId site encodeReq = On \k -> do
  prevShm <- pushAutoShmForTarget target
  reqBytes <- encodeReq
  popAutoShm prevShm
  callForgetUds target opId site reqBytes k

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `callAndForgetFor` sites.
invokeBrowserPush
  :: forall t
   . Audience
  -> Int
  -> Effect Bytes
  -> On t Unit
invokeBrowserPush aud pushId encodeReq = liftEffectInternal do
  prevShm <- pushAutoShmForTarget ""
  reqBytes <- encodeReq
  popAutoShm prevShm
  browserPushImpl (audienceKind aud) (audienceKey aud) 0 (show pushId) reqBytes

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `push` sites.
invokeChannelPush
  :: forall t
   . String
  -> Audience
  -> Effect Bytes
  -> On t Unit
invokeChannelPush chanName aud encodeVal = liftEffectInternal do
  prevShm <- pushAutoShmForTarget ""
  valBytes <- encodeVal
  popAutoShm prevShm
  browserPushImpl (audienceKind aud) (audienceKey aud) 1 chanName valBytes

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `subscribe` sites.
subscribeChannel
  :: forall a
   . String
  -> (Bytes -> Effect a)
  -> (a -> On Browser Unit)
  -> On Browser (Effect Unit)
subscribeChannel chanName decodeVal handler = liftEffectInternal do
  subId <- subscribeChannelImpl chanName \bytes -> do
    val <- decodeVal bytes
    runOnCallback (handler val) \_ -> pure unit
  pure (unsubscribeChannelImpl subId)

-- | Internal runtime helper emitted in `Octo.Gen.BrowserMain` to register `callAndForgetFor` handlers.
registerBrowserPushHandler
  :: Int
  -> (Bytes -> On Browser Unit)
  -> Effect Unit
registerBrowserPushHandler pushId handler =
  registerBrowserPushImpl pushId \bytes ->
    runOnCallback (handler bytes) \_ -> pure unit

-- | Internal runtime helper emitted by `Octo.Split` at rewritten `callStream` sites.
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
  prevShm <- pushAutoShmForTarget target
  reqBytes <- encodeReq
  popAutoShm prevShm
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

-- | Internal runtime helper emitted by `Octo.Split` inside synthesized worker dispatchers.
serveEndpoint
  :: forall t
   . (Int -> Bytes -> On t Bytes)
  -> Effect Unit
serveEndpoint dispatch =
  serveUds \opId payload responder ->
    runOnCallback (dispatch opId payload) case _ of
      Left err -> replyErr responder err
      Right resBytes -> replyOk responder resBytes

-- | Public HTTP/WS gateway helper emitted by `Octo.Split` for `Browser -> Go/Rust/JS` endpoints.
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

-- | In-process unary dispatcher emitted for embeddable `--lib` library builds.
dispatchWorker
  :: forall t
   . (Int -> Bytes -> Responder -> On t Unit)
  -> Int
  -> Bytes
  -> Effect Bytes
dispatchWorker dispatch opId payload =
  dispatchEmbeddedImpl
    (\oid bytes responder ->
      runOnCallback (dispatch oid bytes responder) case _ of
        Left err -> replyErr responder err
        Right _ -> pure unit)
    opId
    payload

-- | In-process streaming dispatcher emitted for embeddable `--lib` library builds.
dispatchWorkerStream
  :: forall t
   . (Int -> Bytes -> Responder -> On t Unit)
  -> Int
  -> Bytes
  -> (Bytes -> Effect Unit)
  -> Effect Unit
dispatchWorkerStream dispatch opId payload onChunk =
  dispatchEmbeddedStreamImpl
    (\oid bytes responder ->
      runOnCallback (dispatch oid bytes responder) case _ of
        Left err -> replyErr responder err
        Right _ -> pure unit)
    opId
    payload
    onChunk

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
    Nothing -> k (Left ("Invalid or released octopurs handle #" <> show hid <> " in pool " <> p.name))

releaseHandle :: forall t a. HandlePool t a -> Handle t a -> On t Unit
releaseHandle (HandlePool p) (Handle hid) = liftEffectInternal do
  Ref.modify_ (\st -> st { entries = Array.filter (\e -> e.id /= hid) st.entries }) p.store
