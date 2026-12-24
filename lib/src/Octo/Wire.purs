module Octo.Wire
  ( writeUnit
  , readUnit
  , writeChar
  , readChar
  , writeArray
  , readArray
  , readNonEmptyArray
  , bindEff
  , pureEff
  , seqEff
  , failDecode
  , unwrapOrFail
  , coerceVal
  , variantMatch
  , mkVariant
  , module RuntimeWire
  ) where

import Prelude

import Data.Array as Array
import Data.Enum (fromEnum, toEnum)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Exception (throw)
import Octo.Runtime
  ( Bytes
  , Reader
  , Writer
  , bytesConcat
  , bytesFromHex
  , bytesFromUtf8
  , bytesLength
  , bytesToHex
  , bytesToUtf8
  , finishWriter
  , newReader
  , newWriter
  , readBool
  , readBytes
  , readF64
  , readI32
  , readString
  , readU8
  , readerEnterDepth
  , readerLeaveDepth
  , writeBool
  , writeBytes
  , writeF64
  , writeI32
  , writeString
  , writeU8
  ) as RuntimeWire
import Octo.Runtime (Reader, Writer, readI32, readerEnterDepth, readerLeaveDepth, writeI32)
import Unsafe.Coerce (unsafeCoerce)

writeUnit :: Writer -> Unit -> Effect Unit
writeUnit _ _ = pure unit

readUnit :: Reader -> Effect Unit
readUnit _ = pure unit

writeChar :: Writer -> Char -> Effect Unit
writeChar w c = writeI32 w (fromEnum c)

readChar :: Reader -> Effect Char
readChar r = do
  code <- readI32 r
  case toEnum code of
    Just c -> pure c
    Nothing -> failDecode ("invalid char code " <> show code)

-- | Monomorphic/direct helpers invoked by IR-synthesized codecs (`Octo.CodecGen`)
-- | so synthesized CoreFn requires no typeclass dictionary plumbing.
bindEff :: forall a b. Effect a -> (a -> Effect b) -> Effect b
bindEff = bind

pureEff :: forall a. a -> Effect a
pureEff = pure

seqEff :: Effect Unit -> Effect Unit -> Effect Unit
seqEff a b = do
  a
  b

failDecode :: forall a. String -> Effect a
failDecode msg = throw ("octopurs wire decode error: " <> msg)

unwrapOrFail :: forall a. String -> Maybe a -> Effect a
unwrapOrFail msg = case _ of
  Just x -> pure x
  Nothing -> failDecode msg

coerceVal :: forall a b. a -> b
coerceVal = unsafeCoerce

-- | Structural helpers matching `Data.Variant.Internal.VariantRep`
-- | (`newtype VariantRep a = VariantRep { type :: String, value :: a }`)
-- | identically across Go, Rust, PHP, JS, and Browser.
variantMatch :: forall v a r. v -> String -> (a -> r) -> (Unit -> r) -> r
variantMatch v expected onHit onMiss =
  let
    rep :: { type :: String, value :: a }
    rep = unsafeCoerce v
  in
    if rep.type == expected then onHit rep.value
    else onMiss unit

mkVariant :: forall a v. String -> a -> v
mkVariant tag val = unsafeCoerce { type: tag, value: val }

writeArray :: forall a. Writer -> (Writer -> a -> Effect Unit) -> Array a -> Effect Unit
writeArray w encElem xs = do
  let n = Array.length xs
  writeI32 w n
  go 0 n
  where
  go i n =
    if i >= n then pure unit
    else case Array.index xs i of
      Nothing -> pure unit
      Just x -> do
        encElem w x
        go (i + 1) n

readArray :: forall a. Reader -> (Reader -> Effect a) -> Effect (Array a)
readArray r decElem = do
  n <- readI32 r
  if n < 0 || n > 1000000 then
    failDecode ("array length out of bounds: " <> show n)
  else do
    readerEnterDepth r
    out <- go 0 n []
    readerLeaveDepth r
    pure out
  where
  go i n acc =
    if i >= n then pure acc
    else do
      x <- decElem r
      go (i + 1) n (Array.snoc acc x)

readNonEmptyArray :: forall a. Reader -> (Reader -> Effect a) -> Effect (Array a)
readNonEmptyArray r decElem = do
  xs <- readArray r decElem
  if Array.null xs then failDecode "empty NonEmptyArray"
  else pure xs
