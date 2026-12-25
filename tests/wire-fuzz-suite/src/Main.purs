-- | Test 32: 6-Runtime Wire Round-Trip Property Fuzzer.
-- |
-- | Routes deterministic boundary suites and seeded PRNG randomized payloads through:
-- |   1) Full 6-runtime forward ring: Go -> Rust -> JS -> PHP -> Erlang -> Python -> Go
-- |   2) Full 6-runtime reverse ring: Go -> Python -> Erlang -> PHP -> JS -> Rust -> Go
-- |   3) Parallel 5-worker star topology: Go -> {Rust, JS, PHP, Erlang, Python} -> Go
-- |   4) Exact Bytes boundary sweep (0..4 MiB) including SHM 64 KiB inline/overflow boundaries.
module Main where

import Prelude

import Control.Monad.ST as ST
import Data.Array as Array
import Data.Array.NonEmpty (NonEmptyArray)
import Data.Array.NonEmpty as NEA
import Data.Date (canonicalDate, day, month, year)
import Data.Date.Component (Month(..))
import Data.DateTime (DateTime(..))
import Data.DateTime.Instant (Instant, fromDateTime, toDateTime)
import Data.Either (Either(..))
import Data.Enum (fromEnum, toEnum)
import Data.Int.Bits (shl, xor, zshr)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Number as Number
import Data.Set (Set)
import Data.Set as Set
import Data.String (Pattern(..))
import Data.String as String
import Data.Time (Time(..))
import Data.Tuple (Tuple(..))
import Data.UUID (UUID, emptyUUID, parseUUID)
import Data.UUID as UUID
import Data.Variant (Variant, inj, match)
import Effect (Effect)
import Effect.Console (log)
import Foreign.Object (Object)
import Foreign.Object as Obj
import Foreign.Object.ST as OST
import GoOracle as GoOracle
import JS.BigInt (BigInt)
import JS.BigInt as BigInt
import Octo (Bytes, Erlang, Go, JS, On, PHP, Python, Rust, bytesLength, call, catch, liftEffect, parAll, runMain, throw)
import ProbeWire as ProbeWire
import RustGen as RustGen
import Type.Proxy (Proxy(..))
import WorkerPid as WorkerPid

-- ---------------------------------------------------------------------------
-- Recursive & Mutually Recursive ADTs, Generic & Phantom Newtypes, Variants
-- ---------------------------------------------------------------------------

data RecTree
  = Leaf Int String
  | Branch RecTree (Array RecTree)
  | MutualNode Forest

data Forest
  = EmptyForest
  | ConsForest RecTree Forest

derive instance eqRecTree :: Eq RecTree
derive instance eqForest :: Eq Forest

newtype Box a = Box a
derive newtype instance eqBox :: Eq a => Eq (Box a)
derive newtype instance ordBox :: Ord a => Ord (Box a)

newtype Tagged (tag :: Symbol) a = Tagged a
derive newtype instance eqTagged :: Eq a => Eq (Tagged tag a)

data CustomKey
  = KInt Int
  | KStr String
  | KPair Int Boolean

derive instance eqCustomKey :: Eq CustomKey
derive instance ordCustomKey :: Ord CustomKey

type FuzzVariant = Variant
  ( vUnit :: Unit
  , vInt :: Int
  , vNum :: Number
  , vStr :: String
  , vRec :: { a :: Int, b :: String }
  , vAdt :: RecTree
  )

type FloatEdgeBag =
  { nanVal :: Number
  , negZero :: Number
  , posZero :: Number
  , posInf :: Number
  , negInf :: Number
  , minSubnormal :: Number
  , negMinSubnormal :: Number
  , maxSubnormal :: Number
  , maxVal :: Number
  , minNegVal :: Number
  , randFloats :: Array Number
  }

type IntEdgeBag =
  { iMin :: Int
  , iMinPlus1 :: Int
  , iNegOne :: Int
  , iZero :: Int
  , iOne :: Int
  , iMaxMinus1 :: Int
  , iMax :: Int
  , randInts :: Array Int
  }

type StringEdgeBag =
  { empty :: String
  , ascii :: String
  , utf8Multi :: String
  , emojis :: String
  , surrogates :: String
  , withNuls :: String
  , quotes :: String
  , big256k :: String
  , randStrs :: Array String
  }

type ExtendedBag =
  { emptyRec :: {}
  , emptyArr :: Array Int
  , oneArr :: Array String
  , bigArr :: Array Int
  , nea :: NonEmptyArray String
  , strMap :: Map String Int
  , boxMap :: Map (Box Int) String
  , adtMap :: Map CustomKey String
  , emptyMap :: Map String Int
  , strSet :: Set String
  , adtSet :: Set CustomKey
  , obj :: Object Int
  , objEmpty :: Object Int
  , variants :: Array FuzzVariant
  , uuidZero :: UUID
  , uuidV4 :: UUID
  , dt :: DateTime
  , inst :: Instant
  , bigPos :: BigInt
  , bigNeg :: BigInt
  , bigZero :: BigInt
  , box :: Box String
  , tagged :: Tagged "usd" Int
  , chNul :: Char
  , chAscii :: Char
  , chUni :: Char
  , chEdges :: Array Char
  , tree :: RecTree
  , polyLeft :: Either String (Maybe (Tuple Int Boolean))
  , polyNone :: Either String (Maybe (Tuple Int Boolean))
  , polySome :: Either String (Maybe (Tuple Int Boolean))
  }

type FuzzTrial =
  { trialId :: Int
  , iVal :: Int
  , fVal :: Number
  , fNegZero :: Number
  , fNan :: Number
  , strVal :: String
  , bytesVal :: Bytes
  , treeVal :: RecTree
  , arrVal :: Array Int
  , neaVal :: NonEmptyArray Int
  , mapVal :: Map CustomKey Int
  , setVal :: Set String
  , objVal :: Object String
  , varVal :: FuzzVariant
  , dtVal :: DateTime
  , instVal :: Instant
  , uuidVal :: UUID
  , bigVal :: BigInt
  , boxVal :: Box Int
  , tagVal :: Tagged "trial" String
  }

-- ---------------------------------------------------------------------------
-- Deterministic Seeded PRNG (xorshift32)
-- ---------------------------------------------------------------------------

nextRng :: Int -> Int
nextRng s0 =
  let
    s1 = if s0 == 0 then 1234567891 else s0
    s2 = xor s1 (shl s1 13)
    s3 = xor s2 (zshr s2 17)
  in
    xor s3 (shl s3 5)

rngMod :: Int -> Int -> Int
rngMod s m =
  let
    u = zshr s 1
  in
    if m <= 0 then 0 else mod u m

genInts :: Int -> Int -> Tuple Int (Array Int)
genInts seed count = go seed 0 []
  where
  go s i acc
    | i >= count = Tuple s acc
    | otherwise =
        let s' = nextRng s
        in go s' (i + 1) (Array.snoc acc s')

genFloats :: Int -> Int -> Tuple Int (Array Number)
genFloats seed count = go seed 0 []
  where
  go s i acc
    | i >= count = Tuple s acc
    | otherwise =
        let
          s1 = nextRng s
          s2 = nextRng s1
          kind = rngMod s1 8
          val = case kind of
            0 -> (-0.0)
            1 -> 0.0
            2 -> GoOracle.fromFloat64BitsHex "0000000000000001"
            3 -> GoOracle.fromFloat64BitsHex "8000000000000001"
            4 -> Number.infinity
            5 -> (-Number.infinity)
            6 -> Number.nan
            _ -> (toNumberSafe s1) / (if s2 == 0 then 1.0 else toNumberSafe (mod (zshr s2 1) 100000 + 1))
        in
          go s2 (i + 1) (Array.snoc acc val)

toNumberSafe :: Int -> Number
toNumberSafe n =
  let
    -- Safe conversion via decimal string or integer arithmetic without precision loss
    hi = n / 65536
    lo = n - hi * 65536
  in
    intToNum hi * 65536.0 + intToNum lo

intToNum :: Int -> Number
intToNum n =
  if n == 0 then 0.0
  else if n < 0 then -(posIntToNum (-n))
  else posIntToNum n

posIntToNum :: Int -> Number
posIntToNum = go 0.0
  where
  go acc k
    | k <= 0 = acc
    | otherwise =
        let
          d = mod k 10
          q = k / 10
          digit = case d of
            0 -> 0.0
            1 -> 1.0
            2 -> 2.0
            3 -> 3.0
            4 -> 4.0
            5 -> 5.0
            6 -> 6.0
            7 -> 7.0
            8 -> 8.0
            _ -> 9.0
        in
          if q == 0 then digit + acc
          else posIntToNum q * 10.0 + digit

alphabetChunks :: Array String
alphabetChunks =
  [ "a", "Z", "0", " ", "\"", "'", "\\", "\n", "\t", "\x00"
  , "é", "ñ", "Ω", "東", "京", "한", "€", "🐙", "🚀", "👨‍👩‍👧‍👦"
  , GoOracle.makeSurrogateBoundaryStr
  ]

genRandString :: Int -> Int -> Tuple Int String
genRandString seed chunks = go seed 0 ""
  where
  nAlpha = Array.length alphabetChunks
  go s i acc
    | i >= chunks = Tuple s acc
    | otherwise =
        let
          s' = nextRng s
          idx = rngMod s' nAlpha
          piece = fromMaybe "x" (Array.index alphabetChunks idx)
        in
          go s' (i + 1) (acc <> piece)

genRandStrings :: Int -> Int -> Tuple Int (Array String)
genRandStrings seed count = go seed 0 []
  where
  go s i acc
    | i >= count = Tuple s acc
    | otherwise =
        let
          s1 = nextRng s
          len = rngMod s1 24
          Tuple s2 str = genRandString s1 len
        in
          go s2 (i + 1) (Array.snoc acc str)

buildDeepTree :: Int -> Int -> RecTree
buildDeepTree depth seed
  | depth <= 0 = Leaf seed ("leaf-" <> show seed)
  | mod depth 3 == 0 =
      MutualNode (ConsForest (buildDeepTree (depth - 1) (seed + 1)) (ConsForest (Leaf (seed + 2) "m-leaf") EmptyForest))
  | otherwise =
      Branch (buildDeepTree (depth - 1) (seed * 3 + 1)) [ Leaf seed ("b-" <> show depth) ]

mkDateTime :: Int -> Month -> Int -> Int -> Int -> Int -> Int -> DateTime
mkDateTime y m d h mi s ms =
  DateTime
    (canonicalDate (fromMaybe bottom (toEnum y)) m (fromMaybe bottom (toEnum d)))
    (Time (fromMaybe bottom (toEnum h)) (fromMaybe bottom (toEnum mi)) (fromMaybe bottom (toEnum s)) (fromMaybe bottom (toEnum ms)))

-- ---------------------------------------------------------------------------
-- Exact Deterministic Assertions
-- ---------------------------------------------------------------------------

assertEq :: forall a. Eq a => Show a => String -> a -> a -> On Go Unit
assertEq label expected actual =
  if expected == actual then pure unit
  else throw ("FAIL [" <> label <> "]: expected=" <> show expected <> " actual=" <> show actual)

assertTrue :: String -> Boolean -> On Go Unit
assertTrue label cond =
  if cond then pure unit
  else throw ("FAIL [" <> label <> "]")

assertFloatExact :: String -> Number -> Number -> On Go Unit
assertFloatExact label expected actual =
  if Number.isNaN expected then
    assertTrue (label <> " isNaN") (Number.isNaN actual)
  else
    let
      eb = GoOracle.float64BitsHex expected
      ab = GoOracle.float64BitsHex actual
    in
      assertEq (label <> " f64bits") eb ab

assertFloatArrayExact :: String -> Array Number -> Array Number -> On Go Unit
assertFloatArrayExact label expected actual = do
  assertEq (label <> " len") (Array.length expected) (Array.length actual)
  go 0
  where
  n = Array.length expected
  go i
    | i >= n = pure unit
    | otherwise = case Tuple (Array.index expected i) (Array.index actual i) of
        Tuple (Just e) (Just a) -> do
          assertFloatExact (label <> "[" <> show i <> "]") e a
          go (i + 1)
        _ -> throw ("FAIL [" <> label <> "]: index out of range")

assertBytesExact :: String -> Bytes -> Bytes -> On Go Unit
assertBytesExact label expected actual = do
  assertEq (label <> " len") (bytesLength expected) (bytesLength actual)
  assertEq (label <> " sha256") (GoOracle.bytesSha256Hex expected) (GoOracle.bytesSha256Hex actual)

assertVariantExact :: String -> FuzzVariant -> FuzzVariant -> On Go Unit
assertVariantExact label expected actual =
  let
    desc :: FuzzVariant -> String
    desc = match
      { vUnit: \_ -> "unit"
      , vInt: \n -> "int:" <> show n
      , vNum: \x -> if Number.isNaN x then "num:NaN" else "num:" <> GoOracle.float64BitsHex x
      , vStr: \s -> "str:" <> show (GoOracle.stringUtf8ByteLen s) <> ":" <> s
      , vRec: \r -> "rec:" <> show r.a <> ":" <> r.b
      , vAdt: \t -> "adt:" <> show (treeChecksum t)
      }
  in
    assertEq label (desc expected) (desc actual)

treeSize :: RecTree -> Int
treeSize = case _ of
  Leaf n _ -> n + 1
  Branch t xs -> 1 + treeSize t + Array.foldl (\acc x -> acc + treeSize x) 0 xs
  MutualNode f -> forestSize f

forestSize :: Forest -> Int
forestSize = case _ of
  EmptyForest -> 1
  ConsForest t f -> 1 + treeSize t + forestSize f

type MutPayload =
  { m :: Map String Int
  , s :: Set String
  , o :: Object Int
  , nea :: NonEmptyArray String
  , bi :: BigInt
  , v :: FuzzVariant
  , u :: UUID
  }

stepMut :: String -> Int -> MutPayload -> MutPayload
stepMut tag n acc =
  { m: Map.insert tag n acc.m
  , s: Set.insert tag acc.s
  , o: Obj.insert tag (n * 10) acc.o
  , nea: NEA.snoc acc.nea tag
  , bi: acc.bi + BigInt.fromInt n
  , v: inj (Proxy :: Proxy "vStr") (tag <> ":" <> UUID.toString acc.u)
  , u: acc.u
  }

treeChecksum :: RecTree -> Int
treeChecksum = case _ of
  Leaf n s -> n + GoOracle.stringUtf8ByteLen s
  Branch t xs -> treeChecksum t + Array.foldl (\acc x -> acc + treeChecksum x) 0 xs
  MutualNode f -> forestChecksum f

forestChecksum :: Forest -> Int
forestChecksum = case _ of
  EmptyForest -> 1
  ConsForest t f -> 31 * treeChecksum t + forestChecksum f

assertDateTimeExact :: String -> DateTime -> DateTime -> On Go Unit
assertDateTimeExact label (DateTime d1 (Time h1 mi1 s1 ms1)) (DateTime d2 (Time h2 mi2 s2 ms2)) = do
  assertEq (label <> ".year") (fromEnum (year d1)) (fromEnum (year d2))
  assertEq (label <> ".month") (fromEnum (month d1)) (fromEnum (month d2))
  assertEq (label <> ".day") (fromEnum (day d1)) (fromEnum (day d2))
  assertEq (label <> ".hour") (fromEnum h1) (fromEnum h2)
  assertEq (label <> ".min") (fromEnum mi1) (fromEnum mi2)
  assertEq (label <> ".sec") (fromEnum s1) (fromEnum s2)
  assertEq (label <> ".ms") (fromEnum ms1) (fromEnum ms2)

verifyFloatEdges :: String -> FloatEdgeBag -> FloatEdgeBag -> On Go Unit
verifyFloatEdges lbl e a = do
  assertFloatExact (lbl <> ".nan") e.nanVal a.nanVal
  assertFloatExact (lbl <> ".negZero") e.negZero a.negZero
  assertFloatExact (lbl <> ".posZero") e.posZero a.posZero
  assertTrue (lbl <> ".negZero /= posZero sign") (GoOracle.float64BitsHex a.negZero == "8000000000000000" && GoOracle.float64BitsHex a.posZero == "0000000000000000")
  assertFloatExact (lbl <> ".posInf") e.posInf a.posInf
  assertFloatExact (lbl <> ".negInf") e.negInf a.negInf
  assertFloatExact (lbl <> ".minSubnormal") e.minSubnormal a.minSubnormal
  assertFloatExact (lbl <> ".negMinSubnormal") e.negMinSubnormal a.negMinSubnormal
  assertFloatExact (lbl <> ".maxSubnormal") e.maxSubnormal a.maxSubnormal
  assertFloatExact (lbl <> ".maxVal") e.maxVal a.maxVal
  assertFloatExact (lbl <> ".minNegVal") e.minNegVal a.minNegVal
  assertFloatArrayExact (lbl <> ".randFloats") e.randFloats a.randFloats

verifyIntEdges :: String -> IntEdgeBag -> IntEdgeBag -> On Go Unit
verifyIntEdges lbl e a = do
  assertEq (lbl <> ".iMin") e.iMin a.iMin
  assertEq (lbl <> ".iMinPlus1") e.iMinPlus1 a.iMinPlus1
  assertEq (lbl <> ".iNegOne") e.iNegOne a.iNegOne
  assertEq (lbl <> ".iZero") e.iZero a.iZero
  assertEq (lbl <> ".iOne") e.iOne a.iOne
  assertEq (lbl <> ".iMaxMinus1") e.iMaxMinus1 a.iMaxMinus1
  assertEq (lbl <> ".iMax") e.iMax a.iMax
  assertEq (lbl <> ".randInts") e.randInts a.randInts

verifyStringEdges :: String -> StringEdgeBag -> StringEdgeBag -> On Go Unit
verifyStringEdges lbl e a = do
  assertEq (lbl <> ".empty") e.empty a.empty
  assertEq (lbl <> ".ascii") e.ascii a.ascii
  assertEq (lbl <> ".utf8Multi") e.utf8Multi a.utf8Multi
  assertEq (lbl <> ".emojis") e.emojis a.emojis
  assertEq (lbl <> ".surrogates.len") (GoOracle.stringUtf8ByteLen e.surrogates) (GoOracle.stringUtf8ByteLen a.surrogates)
  assertEq (lbl <> ".surrogates") e.surrogates a.surrogates
  assertEq (lbl <> ".withNuls.len") (GoOracle.stringUtf8ByteLen e.withNuls) (GoOracle.stringUtf8ByteLen a.withNuls)
  assertEq (lbl <> ".withNuls") e.withNuls a.withNuls
  assertEq (lbl <> ".quotes") e.quotes a.quotes
  assertEq (lbl <> ".big256k.len") (GoOracle.stringUtf8ByteLen e.big256k) (GoOracle.stringUtf8ByteLen a.big256k)
  assertTrue (lbl <> ".big256k.eq") (e.big256k == a.big256k)
  assertEq (lbl <> ".randStrs") e.randStrs a.randStrs

verifyExtended :: String -> ExtendedBag -> ExtendedBag -> On Go Unit
verifyExtended lbl e a = do
  assertEq (lbl <> ".emptyArr") e.emptyArr a.emptyArr
  assertEq (lbl <> ".oneArr") e.oneArr a.oneArr
  assertEq (lbl <> ".bigArr.len") (Array.length e.bigArr) (Array.length a.bigArr)
  assertTrue (lbl <> ".bigArr.eq") (e.bigArr == a.bigArr)
  assertEq (lbl <> ".nea") (NEA.toArray e.nea) (NEA.toArray a.nea)
  assertTrue (lbl <> ".strMap") (e.strMap == a.strMap)
  assertTrue (lbl <> ".boxMap") (e.boxMap == a.boxMap)
  assertTrue (lbl <> ".adtMap") (e.adtMap == a.adtMap)
  assertTrue (lbl <> ".emptyMap") (Map.isEmpty a.emptyMap)
  assertTrue (lbl <> ".strSet") (e.strSet == a.strSet)
  assertTrue (lbl <> ".adtSet") (e.adtSet == a.adtSet)
  assertEq (lbl <> ".obj.size") (Obj.size e.obj) (Obj.size a.obj)
  assertTrue (lbl <> ".obj.eq") (e.obj == a.obj)
  assertEq (lbl <> ".objEmpty.size") 0 (Obj.size a.objEmpty)
  assertEq (lbl <> ".variants.len") (Array.length e.variants) (Array.length a.variants)
  verifyVariants 0 e.variants a.variants
  assertEq (lbl <> ".uuidZero") (UUID.toString e.uuidZero) (UUID.toString a.uuidZero)
  assertEq (lbl <> ".uuidV4") (UUID.toString e.uuidV4) (UUID.toString a.uuidV4)
  assertDateTimeExact (lbl <> ".dt") e.dt a.dt
  assertDateTimeExact (lbl <> ".inst") (toDateTime e.inst) (toDateTime a.inst)
  assertEq (lbl <> ".bigPos") (BigInt.toString e.bigPos) (BigInt.toString a.bigPos)
  assertEq (lbl <> ".bigNeg") (BigInt.toString e.bigNeg) (BigInt.toString a.bigNeg)
  assertEq (lbl <> ".bigZero") (BigInt.toString e.bigZero) (BigInt.toString a.bigZero)
  assertTrue (lbl <> ".box") (e.box == a.box)
  assertTrue (lbl <> ".tagged") (e.tagged == a.tagged)
  assertEq (lbl <> ".chNul") (fromEnum e.chNul) (fromEnum a.chNul)
  assertEq (lbl <> ".chAscii") (fromEnum e.chAscii) (fromEnum a.chAscii)
  assertEq (lbl <> ".chUni") (fromEnum e.chUni) (fromEnum a.chUni)
  assertEq (lbl <> ".chEdges") (map fromEnum e.chEdges) (map fromEnum a.chEdges)
  assertTrue (lbl <> ".tree") (e.tree == a.tree)
  assertEq (lbl <> ".polyLeft") e.polyLeft a.polyLeft
  assertEq (lbl <> ".polyNone") e.polyNone a.polyNone
  assertEq (lbl <> ".polySome") e.polySome a.polySome
  where
  verifyVariants i xs ys
    | i >= Array.length xs = pure unit
    | otherwise = case Tuple (Array.index xs i) (Array.index ys i) of
        Tuple (Just x) (Just y) -> do
          assertVariantExact (lbl <> ".var[" <> show i <> "]") x y
          verifyVariants (i + 1) xs ys
        _ -> throw ("FAIL [" <> lbl <> ".variants]: index")

verifyTrial :: String -> FuzzTrial -> FuzzTrial -> On Go Unit
verifyTrial lbl e a = do
  assertEq (lbl <> ".trialId") e.trialId a.trialId
  assertEq (lbl <> ".iVal") e.iVal a.iVal
  assertFloatExact (lbl <> ".fVal") e.fVal a.fVal
  assertFloatExact (lbl <> ".fNegZero") e.fNegZero a.fNegZero
  assertFloatExact (lbl <> ".fNan") e.fNan a.fNan
  assertEq (lbl <> ".strVal.len") (GoOracle.stringUtf8ByteLen e.strVal) (GoOracle.stringUtf8ByteLen a.strVal)
  assertEq (lbl <> ".strVal") e.strVal a.strVal
  assertBytesExact (lbl <> ".bytesVal") e.bytesVal a.bytesVal
  assertTrue (lbl <> ".treeVal") (e.treeVal == a.treeVal)
  assertEq (lbl <> ".arrVal") e.arrVal a.arrVal
  assertEq (lbl <> ".neaVal") (NEA.toArray e.neaVal) (NEA.toArray a.neaVal)
  assertTrue (lbl <> ".mapVal") (e.mapVal == a.mapVal)
  assertTrue (lbl <> ".setVal") (e.setVal == a.setVal)
  assertTrue (lbl <> ".objVal") (e.objVal == a.objVal)
  assertVariantExact (lbl <> ".varVal") e.varVal a.varVal
  assertDateTimeExact (lbl <> ".dtVal") e.dtVal a.dtVal
  assertDateTimeExact (lbl <> ".instVal") (toDateTime e.instVal) (toDateTime a.instVal)
  assertEq (lbl <> ".uuidVal") (UUID.toString e.uuidVal) (UUID.toString a.uuidVal)
  assertEq (lbl <> ".bigVal") (BigInt.toString e.bigVal) (BigInt.toString a.bigVal)
  assertTrue (lbl <> ".boxVal") (e.boxVal == a.boxVal)
  assertTrue (lbl <> ".tagVal") (e.tagVal == a.tagVal)

-- ---------------------------------------------------------------------------
-- 6-Runtime Routing Topologies
-- ---------------------------------------------------------------------------

-- Forward 6-runtime ring: Go -> Rust -> JS -> PHP -> Erlang -> Python -> Go
ringForwardFloat :: FloatEdgeBag -> On Go FloatEdgeBag
ringForwardFloat x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseFloat :: FloatEdgeBag -> On Go FloatEdgeBag
ringReverseFloat x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

ringForwardInt :: IntEdgeBag -> On Go IntEdgeBag
ringForwardInt x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseInt :: IntEdgeBag -> On Go IntEdgeBag
ringReverseInt x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

ringForwardStr :: StringEdgeBag -> On Go StringEdgeBag
ringForwardStr x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseStr :: StringEdgeBag -> On Go StringEdgeBag
ringReverseStr x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

ringForwardExt :: ExtendedBag -> On Go ExtendedBag
ringForwardExt x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseExt :: ExtendedBag -> On Go ExtendedBag
ringReverseExt x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

ringForwardBytes :: Bytes -> On Go Bytes
ringForwardBytes x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseBytes :: Bytes -> On Go Bytes
ringReverseBytes x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

ringForwardTrial :: FuzzTrial -> On Go FuzzTrial
ringForwardTrial x =
  call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure x)))))

ringReverseTrial :: FuzzTrial -> On Go FuzzTrial
ringReverseTrial x =
  call @Python (call @Erlang (call @PHP (call @JS (call @Rust (pure x)))))

starAllRuntimesTrial :: FuzzTrial -> On Go (Array FuzzTrial)
starAllRuntimesTrial x =
  parAll
    [ call @Rust (pure x)
    , call @JS (pure x)
    , call @PHP (pure x)
    , call @Erlang (pure x)
    , call @Python (pure x)
    ]

-- ---------------------------------------------------------------------------
-- Trial Builder
-- ---------------------------------------------------------------------------

buildTrial :: Int -> Int -> Tuple Int FuzzTrial
buildTrial seed tid =
  let
    s1 = nextRng seed
    s2 = nextRng s1
    s3 = nextRng s2
    iVal = case mod tid 5 of
      0 -> bottom
      1 -> top
      2 -> 0
      3 -> (-1)
      _ -> s1
    Tuple s4 fArr = genFloats s2 1
    fVal = fromMaybe 1.25 (Array.index fArr 0)
    Tuple s5 strVal = genRandString s3 (rngMod s4 20)
    bLen = case mod tid 6 of
      0 -> 0
      1 -> 1
      2 -> 63
      3 -> 257
      4 -> 1024
      _ -> rngMod s5 2048
    bytesVal = GoOracle.makePatternBytes bLen (s5 + tid)
    depth = 1 + rngMod s5 10
    treeVal = buildDeepTree depth (tid + 1)
    Tuple s6 arrVal = genInts s5 (rngMod s5 40)
    neaVal = fromMaybe (NEA.singleton tid) (NEA.fromArray (Array.cons tid arrVal))
    mapVal = Map.fromFoldable
      [ Tuple (KInt iVal) tid
      , Tuple (KStr ("k-" <> show tid)) (tid * 10)
      , Tuple (KPair tid (mod tid 2 == 0)) (s1)
      ]
    setVal = Set.fromFoldable [ "", "alpha", "café", "🐙", "t-" <> show tid ]
    objVal = Obj.fromFoldable
      [ Tuple "a" strVal
      , Tuple "utf8-東京" ("val-" <> show tid)
      , Tuple "" "empty-key"
      , Tuple "toString" "safe-key"
      ]
    varVal = case mod tid 6 of
      0 -> inj (Proxy :: Proxy "vUnit") unit
      1 -> inj (Proxy :: Proxy "vInt") iVal
      2 -> inj (Proxy :: Proxy "vNum") fVal
      3 -> inj (Proxy :: Proxy "vStr") strVal
      4 -> inj (Proxy :: Proxy "vRec") { a: tid, b: strVal }
      _ -> inj (Proxy :: Proxy "vAdt") treeVal
    dtVal = mkDateTime (2020 + mod tid 10) December (1 + mod tid 28) (mod tid 24) (mod (tid * 7) 60) (mod (tid * 13) 60) (mod (tid * 137) 1000)
    instVal = fromDateTime dtVal
    uuidVal = if mod tid 2 == 0 then emptyUUID else fromMaybe emptyUUID (parseUUID "123e4567-e89b-42d3-a456-426614174000")
    bigStr = (if mod tid 2 == 0 then "-" else "") <> "987654321098765432109876543210" <> show (tid * 97 + 13)
    bigVal = fromMaybe (BigInt.fromInt 0) (BigInt.fromString bigStr)
  in
    Tuple s6
      { trialId: tid
      , iVal
      , fVal
      , fNegZero: (-0.0)
      , fNan: Number.nan
      , strVal
      , bytesVal
      , treeVal
      , arrVal
      , neaVal
      , mapVal
      , setVal
      , objVal
      , varVal
      , dtVal
      , instVal
      , uuidVal
      , bigVal
      , boxVal: Box iVal
      , tagVal: Tagged strVal
      }

-- ---------------------------------------------------------------------------
-- Main Entry Point
-- ---------------------------------------------------------------------------

main :: Effect Unit
main = runMain @Go do
  let seed0 = 13374201

  -- 1. IEEE-754 Edge Floats (Forward + Reverse 6-runtime ring)
  let Tuple seed1 randFloats = genFloats seed0 40
  let
    floatBag :: FloatEdgeBag
    floatBag =
      { nanVal: Number.nan
      , negZero: (-0.0)
      , posZero: 0.0
      , posInf: Number.infinity
      , negInf: (-Number.infinity)
      , minSubnormal: GoOracle.fromFloat64BitsHex "0000000000000001"
      , negMinSubnormal: GoOracle.fromFloat64BitsHex "8000000000000001"
      , maxSubnormal: GoOracle.fromFloat64BitsHex "000fffffffffffff"
      , maxVal: GoOracle.fromFloat64BitsHex "7fefffffffffffff"
      , minNegVal: GoOracle.fromFloat64BitsHex "ffefffffffffffff"
      , randFloats
      }
  fFwd <- ringForwardFloat floatBag
  verifyFloatEdges "fwd.float" floatBag fFwd
  fRev <- ringReverseFloat floatBag
  verifyFloatEdges "rev.float" floatBag fRev

  -- 2. 32-bit Int Boundaries (Forward + Reverse 6-runtime ring)
  let Tuple seed2 randInts = genInts seed1 64
  let
    intBag :: IntEdgeBag
    intBag =
      { iMin: bottom
      , iMinPlus1: (-2147483647)
      , iNegOne: (-1)
      , iZero: 0
      , iOne: 1
      , iMaxMinus1: 2147483646
      , iMax: top
      , randInts
      }
  iFwd <- ringForwardInt intBag
  verifyIntEdges "fwd.int" intBag iFwd
  iRev <- ringReverseInt intBag
  verifyIntEdges "rev.int" intBag iRev

  -- 3. String Edge Cases including 256 KiB, embedded NUL, emojis, surrogate boundaries
  let Tuple seed3 randStrs = genRandStrings seed2 24
  let
    strBag :: StringEdgeBag
    strBag =
      { empty: ""
      , ascii: "The quick brown fox jumps over 1234567890 lazy dogs! ~!@#$%^&*()_+-=[]{}|;:,./<>?"
      , utf8Multi: "Café résumé naïve Ελληνικά Кириллица 東京 한국어 العربية עברית €£¥"
      , emojis: "🐙🚀🔥👨‍👩‍👧‍👦🏳️‍🌈🧪⚡🎯"
      , surrogates: GoOracle.makeSurrogateBoundaryStr
      , withNuls: "\x00start\x00mid\x00\x00end\x00"
      , quotes: "{\"k\":\"\\\"quoted\\\"\\n\\t\\\\path\\\\to\\\\file'single'\"}"
      , big256k: GoOracle.makeRepeatString "0123456789abcdef" 16384 -- exact 262,144 B (256 KiB)
      , randStrs
      }
  sFwd <- ringForwardStr strBag
  verifyStringEdges "fwd.str" strBag sFwd
  sRev <- ringReverseStr strBag
  verifyStringEdges "rev.str" strBag sRev

  -- 4. Extended Standard PureScript Wire Types + 1000-element Array + Deep Mutually Recursive ADT
  let bigArr1000 = Array.range 1 1000
  let dt0 = mkDateTime 2026 December 25 23 59 59 999
  let inst0 = fromDateTime dt0
  let uuidV4 = fromMaybe emptyUUID (parseUUID "123e4567-e89b-42d3-a456-426614174000")
  let deepTree = buildDeepTree 14 7
  let
    extBag :: ExtendedBag
    extBag =
      { emptyRec: {}
      , emptyArr: []
      , oneArr: [ "singleton-🐙" ]
      , bigArr: bigArr1000
      , nea: fromMaybe (NEA.singleton "fb") (NEA.fromArray [ "alpha", "café", "東京", "🐙" ])
      , strMap: Map.fromFoldable [ Tuple "" 0, Tuple "go" 1, Tuple "rust" 2, Tuple "js" 3, Tuple "php" 4, Tuple "erlang" 5, Tuple "python" 6, Tuple "nul\x00key" 7 ]
      , boxMap: Map.fromFoldable [ Tuple (Box (-2147483648)) "min", Tuple (Box 0) "zero", Tuple (Box 2147483647) "max" ]
      , adtMap: Map.fromFoldable [ Tuple (KInt (-42)) "neg", Tuple (KStr "東京") "jp", Tuple (KPair 7 true) "pair" ]
      , emptyMap: Map.empty
      , strSet: Set.fromFoldable [ "", "go", "rust", "js", "php", "erlang", "python", "🐙" ]
      , adtSet: Set.fromFoldable [ KInt 1, KStr "z", KPair 9 false ]
      , obj: Obj.fromFoldable [ Tuple "" 0, Tuple "alpha" 1, Tuple "constructor" 2, Tuple "toString" 3, Tuple "valueOf" 4, Tuple "hasOwnProperty" 5, Tuple "__proto__" 6, Tuple "東京" 7, Tuple "a\x00b" 8 ]
      , objEmpty: Obj.empty
      , variants:
          [ inj (Proxy :: Proxy "vUnit") unit
          , inj (Proxy :: Proxy "vInt") (-2147483648)
          , inj (Proxy :: Proxy "vNum") (-0.0)
          , inj (Proxy :: Proxy "vNum") Number.nan
          , inj (Proxy :: Proxy "vStr") "var-\x00-🐙"
          , inj (Proxy :: Proxy "vRec") { a: 42, b: "nested-rec" }
          , inj (Proxy :: Proxy "vAdt") (buildDeepTree 6 99)
          ]
      , uuidZero: emptyUUID
      , uuidV4
      , dt: dt0
      , inst: inst0
      , bigPos: fromMaybe (BigInt.fromInt 0) (BigInt.fromString "115792089237316195423570985008687907853269984665640564039457584007913129639935")
      , bigNeg: fromMaybe (BigInt.fromInt 0) (BigInt.fromString "-98765432109876543210987654321098765432109876543210")
      , bigZero: BigInt.fromInt 0
      , box: Box "generic-newtype-🐙"
      , tagged: Tagged 20261225
      , chNul: fromMaybe 'a' (toEnum 0)
      , chAscii: 'Z'
      , chUni: 'é'
      , chEdges: Array.mapMaybe toEnum [ 0, 1, 127, 128, 2047, 2048, 55295, 57344, 65533, 65535 ]
      , tree: deepTree
      , polyLeft: Left "err-\x00-msg"
      , polyNone: Right Nothing
      , polySome: Right (Just (Tuple (-2147483648) true))
      }
  eFwd <- ringForwardExt extBag
  verifyExtended "fwd.ext" extBag eFwd
  eRev <- ringReverseExt extBag
  verifyExtended "rev.ext" extBag eRev

  -- 4b. Active per-runtime mutation across ALL 6 runtimes (Map, Set, Object, NEA, Variant, BigInt, UUID)
  let
    mut0 :: MutPayload
    mut0 =
      { m: Map.fromFoldable [ Tuple "go" 1 ]
      , s: Set.fromFoldable [ "go" ]
      , o: Obj.insert "go" 10 Obj.empty
      , nea: NEA.singleton "go"
      , bi: fromMaybe (BigInt.fromInt 0) (BigInt.fromString "100000000000000000000000000000")
      , v: (inj (Proxy :: Proxy "vInt") 100 :: FuzzVariant)
      , u: uuidV4
      }
  mutOut <- call @Rust do
    let m1 = stepMut "rust" 2 mut0
    call @JS do
      let m2 = stepMut "js" 3 m1
      call @PHP do
        let m3 = stepMut "php" 4 m2
        call @Erlang do
          let m4 = stepMut "erlang" 5 m3
          call @Python (pure (stepMut "python" 6 m4))
  assertEq "mut.map.size" 6 (Map.size mutOut.m)
  assertEq "mut.map.erl" (Just 5) (Map.lookup "erlang" mutOut.m)
  assertEq "mut.map.py" (Just 6) (Map.lookup "python" mutOut.m)
  assertEq "mut.set.size" 6 (Set.size mutOut.s)
  assertEq "mut.obj.size" 6 (Obj.size mutOut.o)
  assertEq "mut.obj.erl" (Just 50) (Obj.lookup "erlang" mutOut.o)
  assertEq "mut.obj.py" (Just 60) (Obj.lookup "python" mutOut.o)
  assertEq "mut.nea" [ "go", "rust", "js", "php", "erlang", "python" ] (NEA.toArray mutOut.nea)
  assertEq "mut.bi" "100000000000000000000000000020" (BigInt.toString mutOut.bi)
  assertVariantExact "mut.v" (inj (Proxy :: Proxy "vStr") ("python:" <> UUID.toString uuidV4)) mutOut.v

  -- 4c. Direct Foreign.Object.ST "__proto__" / "constructor" / thawST / freezeST regression on @JS
  jsStCheck <- call @JS (pure (ST.run do
    s <- OST.new
    _ <- OST.poke "__proto__" 42 s
    _ <- OST.poke "toString" 99 s
    _ <- OST.poke "plain" 7 s
    p1 <- OST.peek "__proto__" s
    p2 <- OST.peek "constructor" s
    frozen <- Obj.freezeST s
    thawed <- Obj.thawST frozen
    _ <- OST.poke "__proto__" 84 thawed
    p3 <- OST.peek "__proto__" thawed
    _ <- OST.delete "__proto__" thawed
    p4 <- OST.peek "__proto__" thawed
    pure
      { p1
      , p2
      , p3
      , p4
      , sz: Obj.size frozen
      , fProto: Obj.lookup "__proto__" frozen
      , fToStr: Obj.lookup "toString" frozen
      }))
  assertEq "js.objST.peekProto" (Just 42) jsStCheck.p1
  assertEq "js.objST.peekCtor" (Nothing :: Maybe Int) jsStCheck.p2
  assertEq "js.objST.peekProtoAfterThaw" (Just 84) jsStCheck.p3
  assertEq "js.objST.peekProtoAfterDelete" (Nothing :: Maybe Int) jsStCheck.p4
  assertEq "js.objST.frozenSize" 3 jsStCheck.sz
  assertEq "js.objST.frozenProto" (Just 42) jsStCheck.fProto
  assertEq "js.objST.frozenToString" (Just 99) jsStCheck.fToStr

  -- 4d. Deep recursion boundary: depth 40 succeeds across all 6, depth 70 rejected cleanly by depth guard (64)
  -- Asserts exact depth-guard error message AND unchanged worker PIDs (zero crashes/restarts).
  let buildLinearTree d = if d <= 0 then Leaf 0 "end" else Branch (buildLinearTree (d - 1)) []
  let tree40 = buildLinearTree 40
  t40Out <- call @Rust (call @JS (call @PHP (call @Erlang (call @Python (pure tree40)))))
  assertTrue "depth40.6rt" (t40Out == tree40)

  pidsBeforeDepth <- parAll
    [ call @Rust (liftEffect WorkerPid.getPid)
    , call @JS (liftEffect WorkerPid.getPid)
    , call @PHP (liftEffect WorkerPid.getPid)
    , call @Erlang (liftEffect WorkerPid.getPid)
    , call @Python (liftEffect WorkerPid.getPid)
    ]

  let tree70 = buildLinearTree 70
  let depthPat = Pattern "max recursion depth exceeded (64)"
  dRust <- catch (call @Rust (pure (treeSize tree70)) $> "UNEXPECTED_OK") pure
  dJs <- catch (call @JS (pure (treeSize tree70)) $> "UNEXPECTED_OK") pure
  dPhp <- catch (call @PHP (pure (treeSize tree70)) $> "UNEXPECTED_OK") pure
  dErl <- catch (call @Erlang (pure (treeSize tree70)) $> "UNEXPECTED_OK") pure
  dPy <- catch (call @Python (pure (treeSize tree70)) $> "UNEXPECTED_OK") pure
  assertTrue ("depth70.rust: " <> dRust) (String.contains depthPat dRust)
  assertTrue ("depth70.js: " <> dJs) (String.contains depthPat dJs)
  assertTrue ("depth70.php: " <> dPhp) (String.contains depthPat dPhp)
  assertTrue ("depth70.erlang: " <> dErl) (String.contains depthPat dErl)
  assertTrue ("depth70.python: " <> dPy) (String.contains depthPat dPy)

  pidsAfterDepth <- parAll
    [ call @Rust (liftEffect WorkerPid.getPid)
    , call @JS (liftEffect WorkerPid.getPid)
    , call @PHP (liftEffect WorkerPid.getPid)
    , call @Erlang (liftEffect WorkerPid.getPid)
    , call @Python (liftEffect WorkerPid.getPid)
    ]
  assertEq "depth70.pidsUnchanged" pidsBeforeDepth pidsAfterDepth

  -- Verify every worker socket/SHM ring stayed healthy right after wire decode error!
  aliveAll <- parAll
    [ call @Rust (pure 1)
    , call @JS (pure 2)
    , call @PHP (pure 3)
    , call @Erlang (pure 4)
    , call @Python (pure 5)
    ]
  assertEq "aliveAfterDepthGuard" [ 1, 2, 3, 4, 5 ] aliveAll

  -- 4e. Direct malformed wire-frame probes across all 5 workers (opId=1 from ProbeWire):
  -- ping, flags=7 SHM_NEGOTIATE (including standalone PHP -> uds-only), empty EOF, invalid ADT tag 0xFF,
  -- negative strlen -1, oversized strlen EOF, invalid UTF-8, depth-70, unknown opId 9999, post-probe ping + PID check
  pmOk <- parAll
    [ ProbeWire.probeRust (ProbeWire.PMLeaf "ok")
    , ProbeWire.probeJs (ProbeWire.PMLeaf "ok")
    , ProbeWire.probePhp (ProbeWire.PMLeaf "ok")
    , ProbeWire.probeErl (ProbeWire.PMLeaf "ok")
    , ProbeWire.probePy (ProbeWire.PMLeaf "ok")
    ]
  assertEq "probeWire.sanity" [ 1, 1, 1, 1, 1 ] pmOk

  prRust <- liftEffect (GoOracle.probeMalformedWire "rust" 1)
  prJs <- liftEffect (GoOracle.probeMalformedWire "js" 1)
  prPhp <- liftEffect (GoOracle.probeMalformedWire "php" 1)
  prErl <- liftEffect (GoOracle.probeMalformedWire "erlang" 1)
  prPy <- liftEffect (GoOracle.probeMalformedWire "python" 1)
  assertEq "malformed.rust" "OK" prRust
  assertEq "malformed.js" "OK" prJs
  assertEq "malformed.php" "OK" prPhp
  assertEq "malformed.erlang" "OK" prErl
  assertEq "malformed.python" "OK" prPy

  pidsAfterMalformed <- parAll
    [ call @Rust (liftEffect WorkerPid.getPid)
    , call @JS (liftEffect WorkerPid.getPid)
    , call @PHP (liftEffect WorkerPid.getPid)
    , call @Erlang (liftEffect WorkerPid.getPid)
    , call @Python (liftEffect WorkerPid.getPid)
    ]
  assertEq "malformed.pidsUnchanged" pidsBeforeDepth pidsAfterMalformed

  -- 5. Exact Bytes Boundary Sweep (including SHM 64 KiB inline/overflow boundaries + 4 MiB)
  let byteSizes = [ 0, 1, 63, 65532, 65533, 65535, 65536, 65537, 524288, 4194304 ]
  runBytesSweep byteSizes

  -- 6. Seeded PRNG Randomized Property Trials (24 trials: Forward Ring + Reverse Ring + Parallel Star)
  runTrials seed3 0 24

  liftEffect $ log
    ( "WIRE_FUZZ_6RT_OK: topologies=fwd-ring,rev-ring,star-parAll"
        <> " floatEdges=exact64b"
        <> " intEdges=i32min..i32max"
        <> " stringEdges=empty,utf8,emoji,surrogates,nul,256KiB"
        <> " byteSizes=10(0..4MiB+shm64KiB)"
        <> " extTypes=Map,Set,Object,NEA,Variant,UUID,DateTime,Instant,BigInt,Newtype,RecADT"
        <> " randTrials=24"
    )
  where
  runBytesSweep :: Array Int -> On Go Unit
  runBytesSweep sizes = go 0
    where
    n = Array.length sizes
    go i
      | i >= n = pure unit
      | otherwise = case Array.index sizes i of
          Nothing -> pure unit
          Just sz -> do
            let buf = GoOracle.makePatternBytes sz (1000 + i * 37)
            let lbl = "bytes(" <> show sz <> ")"
            -- Full 6-runtime forward ring
            bFwd <- ringForwardBytes buf
            assertBytesExact ("fwd." <> lbl) buf bFwd
            -- Full 6-runtime reverse ring (all sizes including 4 MiB)
            bRev <- ringReverseBytes buf
            assertBytesExact ("rev." <> lbl) buf bRev
            -- Small-request -> Large-response SHM overflow boundary check (Go -> Rust)
            let seed = 2000 + i * 53
            let expectedFromRust = GoOracle.makePatternBytes sz seed
            fromRust <- call @Rust (pure (RustGen.makePatternBytes sz seed))
            assertBytesExact ("shmOverflowResp." <> lbl) expectedFromRust fromRust
            go (i + 1)

  runTrials :: Int -> Int -> Int -> On Go Unit
  runTrials seed idx total
    | idx >= total = pure unit
    | otherwise = do
        let Tuple seed' trial = buildTrial seed idx
        let lbl = "trial#" <> show idx
        -- Alternate forward ring, reverse ring, and parallel star across all 5 workers
        case mod idx 3 of
          0 -> do
            out <- ringForwardTrial trial
            verifyTrial ("fwd." <> lbl) trial out
          1 -> do
            out <- ringReverseTrial trial
            verifyTrial ("rev." <> lbl) trial out
          _ -> do
            outs <- starAllRuntimesTrial trial
            assertEq ("star." <> lbl <> ".count") 5 (Array.length outs)
            verifyStarOutputs ("star." <> lbl) trial outs 0
        runTrials seed' (idx + 1) total

  verifyStarOutputs :: String -> FuzzTrial -> Array FuzzTrial -> Int -> On Go Unit
  verifyStarOutputs lbl expected outs i
    | i >= Array.length outs = pure unit
    | otherwise = case Array.index outs i of
        Nothing -> pure unit
        Just o -> do
          verifyTrial (lbl <> ".worker#" <> show i) expected o
          verifyStarOutputs lbl expected outs (i + 1)
