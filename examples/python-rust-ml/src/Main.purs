-- | Go -> Python -> Rust polyglot scoring pipeline in one typed PureScript codebase:
-- | - Go (`gopurs`): entry orchestrator driving concurrent requests (`par2`)
-- | - Python 3.12+ (`pypurs`): warm `Octo.Resource` model + cosine/z-score math + direct `@Rust` IPC
-- | - Rust (`purust`): fast binary FNV-1a and XOR checksums over native `&[u8]` (`Bytes`)
module Main where

import Prelude

import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import Octo
  ( Bytes
  , Go
  , On
  , Python
  , Resource
  , Rust
  , bytesFromUtf8
  , call
  , liftEffect
  , par2
  , resource
  , runMain
  , use
  )
import PyModel as PyModel
import RustDigest as RustDigest

type FeatureBatch =
  { id :: String
  , query :: Array Number
  , doc :: Array Number
  , series :: Array Number
  , payload :: Bytes
  }

type ScoreReport =
  { id :: String
  , pyRuntime :: String
  , cosine :: Number
  , maxZScore :: Number
  , pySha256 :: String
  , rustFnv1a :: Int
  , rustXor :: Int
  , warmModelCall :: Int
  }

warmModelCounter :: Resource Python (Ref.Ref Int)
warmModelCounter = resource "py-model-counter" (liftEffect (Ref.new 0))

scoreOnPython :: FeatureBatch -> On Python ScoreReport
scoreOnPython batch = do
  pyRuntime <- liftEffect PyModel.pyRuntimeVersion
  counter <- use warmModelCounter
  warmModelCall <- liftEffect (Ref.modify (_ + 1) counter)
  let cosine = PyModel.cosineScore batch.query batch.doc
  let maxZScore = PyModel.zScoreMax batch.series
  let pySha256 = PyModel.sha256Hex batch.payload
  -- Python calls Rust directly over local UDS (no hop back through Go)
  Tuple rustFnv1a rustXor <- par2
    (call @Rust (pure (RustDigest.fnv1a32 batch.payload)))
    (call @Rust (pure (RustDigest.xorChecksum 42 batch.payload)))
  pure { id: batch.id, pyRuntime, cosine, maxZScore, pySha256, rustFnv1a, rustXor, warmModelCall }

main :: Effect Unit
main = runMain @Go do
  let
    batchA :: FeatureBatch
    batchA =
      { id: "doc-alpha"
      , query: [ 1.0, 2.0, 3.0, 4.0 ]
      , doc: [ 1.0, 2.0, 2.5, 4.0 ]
      , series: [ 10.0, 12.0, 11.0, 28.0, 11.5 ]
      , payload: bytesFromUtf8 "feature-frame:doc-alpha:v1"
      }

    batchB :: FeatureBatch
    batchB =
      { id: "doc-beta"
      , query: [ 0.5, 1.5, -1.0, 2.0 ]
      , doc: [ 0.5, 1.0, -0.5, 2.0 ]
      , series: [ 4.0, 4.2, 4.1, 4.3, 9.8 ]
      , payload: bytesFromUtf8 "feature-frame:doc-beta:v1"
      }

  r1 <- call @Python (scoreOnPython batchA)
  r2 <- call @Python (scoreOnPython batchB)

  liftEffect do
    log "PYTHON_RUST_ML_OK:"
    log ("  Batch 1 (" <> r1.id <> ") scored on " <> r1.pyRuntime <> " (warmModelCall=#" <> show r1.warmModelCall <> "):")
    log ("    cosine=" <> show r1.cosine <> " maxZScore=" <> show r1.maxZScore <> " pySha256=" <> r1.pySha256)
    log ("    direct Python -> Rust digest: fnv1a=" <> show r1.rustFnv1a <> " xor=" <> show r1.rustXor)
    log ("  Batch 2 (" <> r2.id <> ") scored on " <> r2.pyRuntime <> " (warmModelCall=#" <> show r2.warmModelCall <> "):")
    log ("    cosine=" <> show r2.cosine <> " maxZScore=" <> show r2.maxZScore <> " pySha256=" <> r2.pySha256)
    log ("    direct Python -> Rust digest: fnv1a=" <> show r2.rustFnv1a <> " xor=" <> show r2.rustXor)
