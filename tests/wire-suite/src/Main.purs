-- | Multi-type wire codec & error propagation torture test across Go, Rust, PHP, and JS.
-- | Covers: recursive ADTs, polymorphic ADTs (Maybe/Either/Tuple), Char (ASCII + Unicode),
-- | IEEE-754 edge cases (-0.0, NaN, +/-Infinity), Unicode/emoji strings, empty arrays/bytes,
-- | large 128 KB binary buffers, and throwOn/catchOn recovery over persistent UDS streams.
module Main where

import Prelude

import Data.Array as Array
import Data.Either (Either(..))
import Data.Maybe (Maybe(..))
import Data.Number as Number
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Omni (Bytes, Go, JS, On, PHP, Rust, bytesConcat, bytesFromUtf8, bytesLength, bytesToUtf8, callOn, catchOn, liftOnEffect, runMain, throwOn)

data Expr
  = Lit Int
  | Add Expr Expr
  | Mul Expr Expr

evalExpr :: Expr -> Int
evalExpr = case _ of
  Lit n -> n
  Add a b -> evalExpr a + evalExpr b
  Mul a b -> evalExpr a * evalExpr b

newtype Tag = Tag String

type EdgeBundle =
  { emptyStr :: String
  , unicode :: String
  , chAscii :: Char
  , chUni :: Char
  , negZero :: Number
  , nanVal :: Number
  , posInf :: Number
  , negInf :: Number
  , exactHalf :: Number
  , minInt :: Int
  , emptyArr :: Array Int
  , nested :: Array (Array Int)
  , polyLeft :: Either String (Maybe (Tuple Int Boolean))
  , polyNone :: Either String (Maybe (Tuple Int Boolean))
  , polySome :: Either String (Maybe (Tuple Int Boolean))
  , tag :: Tag
  , emptyBytes :: Bytes
  , bigBytes :: Bytes
  }

repeatBytes :: Int -> Bytes -> Bytes
repeatBytes times chunk = go times chunk
  where
  go n acc
    | n <= 0 = acc
    | otherwise = go (n - 1) (bytesConcat acc acc)

assertTrue :: String -> Boolean -> On Go Unit
assertTrue label cond =
  if cond then pure unit
  else throwOn ("ASSERTION FAILED: " <> label)

isNegZero :: Number -> Boolean
isNegZero x = x == 0.0 && (1.0 / x) == (-Number.infinity)

verifyBundle :: String -> EdgeBundle -> On Go Unit
verifyBundle label b = do
  assertTrue (label <> ": emptyStr") (b.emptyStr == "")
  assertTrue (label <> ": unicode") (b.unicode == "Café 東京 🐙")
  assertTrue (label <> ": chAscii") (b.chAscii == 'Z')
  assertTrue (label <> ": chUni") (b.chUni == 'é')
  assertTrue (label <> ": negZero") (isNegZero b.negZero)
  assertTrue (label <> ": nanVal") (Number.isNaN b.nanVal)
  assertTrue (label <> ": posInf") (b.posInf == Number.infinity)
  assertTrue (label <> ": negInf") (b.negInf == (-Number.infinity))
  assertTrue (label <> ": exactHalf") (b.exactHalf == 0.5)
  assertTrue (label <> ": minInt") (b.minInt == (-2147483647))
  assertTrue (label <> ": emptyArr") (Array.null b.emptyArr)
  assertTrue (label <> ": nested") (b.nested == [ [ 1, 2 ], [], [ 3 ] ])
  assertTrue (label <> ": polyLeft") (b.polyLeft == Left "left-msg")
  assertTrue (label <> ": polyNone") (b.polyNone == Right Nothing)
  assertTrue (label <> ": polySome") (b.polySome == Right (Just (Tuple (-99) true)))
  assertTrue (label <> ": tag") (case b.tag of Tag s -> s == "nt-ok")
  assertTrue (label <> ": emptyBytes") (bytesLength b.emptyBytes == 0)
  assertTrue (label <> ": bigBytes len") (bytesLength b.bigBytes == 131072)

main :: Effect Unit
main = runMain do
  -- 1. Recursive ADT round-trip + evaluation across Rust, PHP, and JS
  let expr = Mul (Add (Lit 3) (Lit 4)) (Add (Lit 5) (Lit 1))
  rRust <- callOn @Rust (pure (Tuple (evalExpr expr) expr))
  rPhp  <- callOn @PHP  (pure (Tuple (evalExpr expr) expr))
  rJs   <- callOn @JS   (pure (Tuple (evalExpr expr) expr))
  assertTrue "rust recursive ADT eval" (case rRust of Tuple v e -> v == 42 && evalExpr e == 42)
  assertTrue "php recursive ADT eval"  (case rPhp  of Tuple v e -> v == 42 && evalExpr e == 42)
  assertTrue "js recursive ADT eval"   (case rJs   of Tuple v e -> v == 42 && evalExpr e == 42)

  -- 2. Full multi-type + IEEE-754 + 128 KB Bytes round-trip across Rust -> PHP -> JS
  let chunk1KB = repeatBytes 6 (bytesFromUtf8 "0123456789abcdef") -- 16 * 64 = 1024 B
  let big128KB = repeatBytes 7 chunk1KB                           -- 1024 * 128 = 131072 B
  let
    bundle :: EdgeBundle
    bundle =
      { emptyStr: ""
      , unicode: "Café 東京 🐙"
      , chAscii: 'Z'
      , chUni: 'é'
      , negZero: (-0.0)
      , nanVal: Number.nan
      , posInf: Number.infinity
      , negInf: (-Number.infinity)
      , exactHalf: 0.5
      , minInt: (-2147483647)
      , emptyArr: []
      , nested: [ [ 1, 2 ], [], [ 3 ] ]
      , polyLeft: Left "left-msg"
      , polyNone: Right Nothing
      , polySome: Right (Just (Tuple (-99) true))
      , tag: Tag "nt-ok"
      , emptyBytes: bytesFromUtf8 ""
      , bigBytes: big128KB
      }

  bRust <- callOn @Rust (pure bundle)
  verifyBundle "rust" bRust
  bPhp <- callOn @PHP (pure bRust)
  verifyBundle "php" bPhp
  bJs <- callOn @JS (pure bPhp)
  verifyBundle "js" bJs

  -- 3. Error propagation (throwOn -> catchOn) + persistent socket recovery on all 3 workers
  eRust <- catchOn (callOn @Rust (throwOn "rust-boom" :: On Rust Int)) (\msg -> pure (if msg == "rust-boom" then 101 else 0))
  ePhp  <- catchOn (callOn @PHP  (throwOn "php-boom"  :: On PHP  Int)) (\msg -> pure (if msg == "php-boom"  then 102 else 0))
  eJs   <- catchOn (callOn @JS   (throwOn "js-boom"   :: On JS   Int)) (\msg -> pure (if msg == "js-boom"   then 103 else 0))
  assertTrue "rust throwOn/catchOn" (eRust == 101)
  assertTrue "php throwOn/catchOn"  (ePhp == 102)
  assertTrue "js throwOn/catchOn"   (eJs == 103)

  -- Verify persistent sockets remain completely healthy after remote errors!
  okRust <- callOn @Rust (pure "rust-still-alive")
  okPhp  <- callOn @PHP  (pure "php-still-alive")
  okJs   <- callOn @JS   (pure "js-still-alive")
  assertTrue "rust alive after err" (okRust == "rust-still-alive")
  assertTrue "php alive after err"  (okPhp == "php-still-alive")
  assertTrue "js alive after err"   (okJs == "js-still-alive")

  liftOnEffect (log "WIRE_SUITE_OK: recursive ADT + IEEE-754 + Unicode + 128KB Bytes + throwOn/catchOn verified on Go/Rust/PHP/JS!")
