module Main where

import Prelude

import Data.Array as Array
import Data.Foldable (intercalate)
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import Effect.Ref as Ref
import Omni (Go, JS, PHP, Rust, callOn, callStreamOn, emit, liftOnEffect, runMain)

data StreamToken
  = Word String
  | Progress Int Number
  | Done Int

type MetricRow =
  { seq :: Int
  , tag :: String
  , score :: Number
  }

main :: Effect Unit
main = runMain do
  -- 1. Stream typed records from Rust -> Go
  rustRowsRef <- liftOnEffect (Ref.new ([] :: Array String))
  let prefix = "rs-row"
  callStreamOn @Rust
    (\sink -> do
      emit sink { seq: 1, tag: prefix <> "-alpha", score: 1.5 }
      emit sink { seq: 2, tag: prefix <> "-beta", score: 2.25 }
      emit sink { seq: 3, tag: prefix <> "-gamma", score: 3.75 }
    )
    (\(r :: MetricRow) ->
      liftOnEffect (Ref.modify_ (\xs -> Array.snoc xs (show r.seq <> ":" <> r.tag <> "=" <> show r.score)) rustRowsRef)
    )
  rustRows <- liftOnEffect (Ref.read rustRowsRef)

  -- 2. Stream typed ADTs from JS -> Go
  jsEventsRef <- liftOnEffect (Ref.new ([] :: Array String))
  callStreamOn @JS
    (\sink -> do
      emit sink (Word "hello")
      emit sink (Progress 50 0.5)
      emit sink (Word "streaming")
      emit sink (Done 2)
    )
    (\ev ->
      let
        s = case ev of
          Word w -> "W:" <> w
          Progress p f -> "P:" <> show p <> "/" <> show f
          Done n -> "D:" <> show n
      in liftOnEffect (Ref.modify_ (\xs -> Array.snoc xs s) jsEventsRef)
    )
  jsEvents <- liftOnEffect (Ref.read jsEventsRef)

  -- 3. Stream Unicode strings from PHP -> Go + verify unary call still works on same peer!
  phpChunksRef <- liftOnEffect (Ref.new ([] :: Array String))
  callStreamOn @PHP
    (\sink -> do
      emit sink "café"
      emit sink "pieuvre-🐙"
    )
    (\s -> liftOnEffect (Ref.modify_ (\xs -> Array.snoc xs s) phpChunksRef))
  phpChunks <- liftOnEffect (Ref.read phpChunksRef)
  afterUnary <- callOn @Rust (pure (Array.length rustRows + Array.length jsEvents + Array.length phpChunks))

  let rustSummary = intercalate "," rustRows
  let jsSummary = intercalate "," jsEvents
  let phpSummary = intercalate "," phpChunks

  liftOnEffect do
    when (rustSummary /= "1:rs-row-alpha=1.5,2:rs-row-beta=2.25,3:rs-row-gamma=3.75")
      (throw ("unexpected rust stream: " <> rustSummary))
    when (jsSummary /= "W:hello,P:50/0.5,W:streaming,D:2")
      (throw ("unexpected js stream: " <> jsSummary))
    when (phpSummary /= "café,pieuvre-🐙")
      (throw ("unexpected php stream: " <> phpSummary))
    when (afterUnary /= 9)
      (throw ("unexpected unary count after streams: " <> show afterUnary))
    log ("STREAM_SUITE_OK: rust=[" <> rustSummary <> "] js=[" <> jsSummary <> "] php=[" <> phpSummary <> "] total=" <> show afterUnary)
