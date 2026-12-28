module Octo.Runtime
  ( Bytes
  , Writer
  , Reader
  , Responder
  , ParLatch
  , newWriter
  , finishWriter
  , writeU8
  , writeI32
  , writeF64
  , writeBool
  , writeString
  , writeBytes
  , writeArrayBufferRaw
  , newReader
  , readU8
  , readI32
  , readF64
  , readBool
  , readString
  , readBytes
  , readArrayBufferRaw
  , readerEnterDepth
  , readerLeaveDepth
  , bytesFromUtf8
  , bytesToUtf8
  , bytesFromHex
  , bytesToHex
  , bytesLength
  , bytesConcat
  , ShmRefRaw
  , shmWriteImpl
  , shmReadImpl
  , shmUnlinkImpl
  , HttpContextRaw
  , getHttpContextImpl
  , setBrowserAuthTokenImpl
  , bindClientUserImpl
  , joinClientTopicImpl
  , leaveClientTopicImpl
  , browserPushImpl
  , registerBrowserPushImpl
  , subscribeChannelImpl
  , unsubscribeChannelImpl
  , replyOk
  , replyErr
  , sendStreamChunk
  , sendStreamEnd
  , callUdsImpl
  , callForgetUdsImpl
  , callStreamUdsImpl
  , serveUdsImpl
  , servePublicHttpImpl
  , dispatchEmbeddedImpl
  , dispatchEmbeddedStreamImpl
  , registerShutdownHook
  , newParLatch
  , countDownParLatch
  , parRunTwo
  , isCancelledImpl
  , pushTimeoutMs
  , popTimeoutMs
  , getTimeoutMs
  , runWithTimeoutMs
  , pushAutoShmForTarget
  , popAutoShm
  ) where

import Prelude

import Data.ArrayBuffer.Types (ArrayBuffer, Uint8Array)
import Effect (Effect)

-- | Raw binary byte buffer shared across all octopurs runtimes.
-- | Aliases PureScript's standard `Uint8Array`, mapped natively to `&[u8]`/`Vec<u8>`
-- | in Rust, `[]byte` in Go, binary `string` in PHP, and `Uint8Array` in JS/Browser.
type Bytes = Uint8Array

-- | Mutable little-endian binary writer.
foreign import data Writer :: Type

-- | Mutable little-endian binary reader.
foreign import data Reader :: Type

-- | Single-shot UDS response handle passed to server dispatchers.
foreign import data Responder :: Type

-- | Atomic countdown latch used by `Octo.par2` / `Octo.parAll`.
foreign import data ParLatch :: Type

foreign import newWriter :: Effect Writer
foreign import finishWriter :: Writer -> Effect Bytes
foreign import writeU8 :: Writer -> Int -> Effect Unit
foreign import writeI32 :: Writer -> Int -> Effect Unit
foreign import writeF64 :: Writer -> Number -> Effect Unit
foreign import writeBool :: Writer -> Boolean -> Effect Unit
foreign import writeString :: Writer -> String -> Effect Unit
foreign import writeBytes :: Writer -> Bytes -> Effect Unit
foreign import writeArrayBufferRaw :: Writer -> ArrayBuffer -> Effect Unit

foreign import newReader :: Bytes -> Effect Reader
foreign import readU8 :: Reader -> Effect Int
foreign import readI32 :: Reader -> Effect Int
foreign import readF64 :: Reader -> Effect Number
foreign import readBool :: Reader -> Effect Boolean
foreign import readString :: Reader -> Effect String
foreign import readBytes :: Reader -> Effect Bytes
foreign import readArrayBufferRaw :: Reader -> Effect ArrayBuffer
foreign import readerEnterDepth :: Reader -> Effect Unit
foreign import readerLeaveDepth :: Reader -> Effect Unit

foreign import bytesFromUtf8 :: String -> Bytes
foreign import bytesToUtf8 :: Bytes -> String
foreign import bytesFromHex :: String -> Bytes
foreign import bytesToHex :: Bytes -> String
foreign import bytesLength :: Bytes -> Int
foreign import bytesConcat :: Bytes -> Bytes -> Bytes

type ShmRefRaw =
  { path :: String
  , byteLen :: Int
  }

foreign import shmWriteImpl :: Bytes -> Effect ShmRefRaw
foreign import shmReadImpl :: ShmRefRaw -> Effect Bytes
foreign import shmUnlinkImpl :: ShmRefRaw -> Effect Unit

type HttpContextRaw =
  { method :: String
  , path :: String
  , authBearer :: String
  , sessionCookie :: String
  , userAgent :: String
  , remoteAddr :: String
  , traceId :: String
  , traceparent :: String
  , tracestate :: String
  , clientId :: String
  }

foreign import getHttpContextImpl :: Effect HttpContextRaw
foreign import setBrowserAuthTokenImpl :: String -> Effect Unit
foreign import bindClientUserImpl :: String -> Effect Unit
foreign import joinClientTopicImpl :: String -> Effect Unit
foreign import leaveClientTopicImpl :: String -> Effect Unit
foreign import browserPushImpl :: Int -> String -> Int -> String -> Bytes -> Effect Unit
foreign import registerBrowserPushImpl :: Int -> (Bytes -> Effect Unit) -> Effect Unit
foreign import subscribeChannelImpl :: String -> (Bytes -> Effect Unit) -> Effect Int
foreign import unsubscribeChannelImpl :: Int -> Effect Unit

foreign import replyOk :: Responder -> Bytes -> Effect Unit
foreign import replyErr :: Responder -> String -> Effect Unit
foreign import sendStreamChunk :: Responder -> Bytes -> Effect Unit
foreign import sendStreamEnd :: Responder -> Effect Unit

foreign import callUdsImpl
  :: String
  -> Int
  -> String
  -> Bytes
  -> (String -> Effect Unit)
  -> (Bytes -> Effect Unit)
  -> Effect Unit

foreign import callForgetUdsImpl
  :: String
  -> Int
  -> String
  -> Bytes
  -> (String -> Effect Unit)
  -> Effect Unit
  -> Effect Unit

foreign import callStreamUdsImpl
  :: String
  -> Int
  -> String
  -> Bytes
  -> (Bytes -> Effect Unit)
  -> (String -> Effect Unit)
  -> Effect Unit
  -> Effect Unit

foreign import serveUdsImpl
  :: (Int -> Bytes -> Responder -> Effect Unit)
  -> Effect Unit

foreign import servePublicHttpImpl
  :: (Int -> Bytes -> Responder -> Effect Unit)
  -> Effect Unit

foreign import dispatchEmbeddedImpl
  :: (Int -> Bytes -> Responder -> Effect Unit)
  -> Int
  -> Bytes
  -> Effect Bytes

foreign import dispatchEmbeddedStreamImpl
  :: (Int -> Bytes -> Responder -> Effect Unit)
  -> Int
  -> Bytes
  -> (Bytes -> Effect Unit)
  -> Effect Unit

foreign import registerShutdownHook :: Effect Unit -> Effect Unit

foreign import newParLatch :: Int -> Effect ParLatch
foreign import countDownParLatch :: ParLatch -> Effect Boolean
foreign import parRunTwo :: Effect Unit -> Effect Unit -> Effect Unit

foreign import isCancelledImpl :: Effect Boolean
foreign import pushTimeoutMs :: Int -> Effect Int
foreign import popTimeoutMs :: Int -> Effect Unit
foreign import getTimeoutMs :: Effect Int
foreign import runWithTimeoutMs :: Int -> Effect Unit -> Effect Unit
foreign import pushAutoShmForTarget :: String -> Effect Boolean
foreign import popAutoShm :: Boolean -> Effect Unit
