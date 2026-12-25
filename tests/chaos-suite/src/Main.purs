-- | Test 33: 6-Runtime Chaos & Resilience Stress Suite.
-- |
-- | Verifies:
-- |   1) Mid-flight SIGKILL during concurrent parAll bursts across Rust, PHP pool(2), JS, Erlang, Python
-- |   2) Mid-flight SIGKILL during active callStream across Rust, PHP pool(2), JS, Erlang, Python
-- |   3) Extreme backpressure: OCTO_STREAM_WINDOW=1 with 2,000 streamed records + slow consumer
-- |      across Go <-> Rust, Go <-> Python, Go <-> Erlang, Go <-> JS, Go <-> PHP pool
-- |   4) Tight withTimeout (1ms..20ms) cancellation race storms under parAll (including SHM >64 KiB
-- |      overflow + timeout races), asserting zero frame desync, healthy sockets, and 0 leaked .shm files.
module Main where

import Prelude

import ChaosOps as ChaosOps
import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..))
import Data.String as String
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import GoChaos as GoChaos
import Octo (Erlang, Go, JS, On, PHP, Python, Rust, StreamSink, bytesLength, call, callStream, catch, emit, liftEffect, par2, parAll, runMain, throw, withTimeout)
import RustOverflow as RustOverflow

type StreamRec =
  { seq :: Int
  , tag :: String
  , weight :: Number
  }

data BurstOutcome
  = BurstOk Int Int -- expected, actual
  | BurstErr String

assertTrue :: String -> Boolean -> On Go Unit
assertTrue label cond =
  if cond then pure unit
  else throw ("CHAOS ASSERT FAILED [" <> label <> "]")

assertEq :: forall a. Eq a => Show a => String -> a -> a -> On Go Unit
assertEq label expected actual =
  if expected == actual then pure unit
  else throw ("CHAOS ASSERT FAILED [" <> label <> "]: expected=" <> show expected <> " actual=" <> show actual)

-- Helper: emit N records on any target with optional per-chunk delay
emitRecords :: forall t. Int -> Int -> StreamSink StreamRec -> On t Unit
emitRecords total delayMs sink = go 1
  where
  go i
    | i > total = pure unit
    | otherwise = do
        when (delayMs > 0) (liftEffect (ChaosOps.sleepMs delayMs))
        emit sink { seq: i, tag: "rec-" <> show i, weight: 0.25 }
        go (i + 1)

-- Poll until a target responds cleanly after SIGKILL (retrying cleanly while supervisor respawns)
waitForRestart :: forall t. String -> Int -> On Go Int -> On Go Int
waitForRestart label oldPid fetchPid = go 0
  where
  go attempt
    | attempt >= 40 = throw ("CHAOS FAIL [" <> label <> "]: worker did not restart after SIGKILL (still pid " <> show oldPid <> ")")
    | otherwise = do
        res <- catch (map Just fetchPid) (\_ -> pure Nothing)
        case res of
          Just pid | pid > 0 && pid /= oldPid -> pure pid
          _ -> do
            liftEffect (ChaosOps.sleepMs 50)
            go (attempt + 1)

verifyBurstOutcomes :: String -> Array BurstOutcome -> On Go Unit
verifyBurstOutcomes label outcomes = go 0
  where
  n = Array.length outcomes
  go i
    | i >= n = pure unit
    | otherwise = case Array.index outcomes i of
        Nothing -> pure unit
        Just (BurstOk exp act) -> do
          assertEq (label <> ".burst[" <> show i <> "]") exp act
          go (i + 1)
        Just (BurstErr msg) -> do
          assertTrue (label <> ".burstErrNonEmpty[" <> show i <> "]") (msg /= "")
          go (i + 1)

verifyTimeoutStormOutcomes :: String -> Array BurstOutcome -> On Go Unit
verifyTimeoutStormOutcomes label outcomes = do
  verifyBurstOutcomes label outcomes
  let
    okCnt = Array.length (Array.filter isOk outcomes)
    toCnt = Array.length (Array.filter isTimeoutErr outcomes)
  assertTrue (label <> ".okCount>0 (got " <> show okCnt <> ")") (okCnt > 0)
  assertTrue (label <> ".timeoutErrCount>0 (got " <> show toCnt <> ")") (toCnt > 0)
  where
  isOk = case _ of
    BurstOk _ _ -> true
    BurstErr _ -> false
  isTimeoutErr = case _ of
    BurstErr msg -> String.contains (Pattern "timeout") (String.toLower msg)
    BurstOk _ _ -> false

-- Poll until PHP pool(2) has both slots alive with distinct PIDs and none matching killedPid
waitForPhpPoolTwoSlots :: String -> Int -> On Go Unit
waitForPhpPoolTwoSlots label killedPid = go 0
  where
  go attempt
    | attempt >= 40 = throw ("CHAOS FAIL [" <> label <> "]: php pool(2) did not recover two live slots without pid " <> show killedPid)
    | otherwise = do
        res <- catch
          (map Just (parAll (map (\_ -> call @PHP do
            liftEffect (ChaosOps.sleepMs 15)
            liftEffect ChaosOps.getPid) (Array.range 1 6))))
          (\_ -> pure Nothing)
        case res of
          Just pids -> do
            let uniq = Array.nub (Array.filter (\p -> p > 0) pids)
            if not (Array.elem killedPid uniq) && Array.length uniq == 2 then
              pure unit
            else do
              liftEffect (ChaosOps.sleepMs 50)
              go (attempt + 1)
          Nothing -> do
            liftEffect (ChaosOps.sleepMs 50)
            go (attempt + 1)

-- Wait briefly for any in-flight SHM overflow/ring cleanups, then assert 0 leaked .shm / shm-*.bin
assertZeroLeakedShm :: String -> On Go Unit
assertZeroLeakedShm label = go 0
  where
  go attempt = do
    leaked <- liftEffect GoChaos.countLeakedShmFiles
    if leaked == 0 then pure unit
    else if attempt >= 20 then
      throw ("CHAOS FAIL [" <> label <> "]: leaked " <> show leaked <> " .shm / shm-*.bin files")
    else do
      liftEffect (ChaosOps.sleepMs 25)
      go (attempt + 1)

-- ---------------------------------------------------------------------------
-- Scenario 1: Mid-flight SIGKILL during concurrent parAll bursts
-- ---------------------------------------------------------------------------

sigkillParAllRust :: On Go Unit
sigkillParAllRust = do
  pid0 <- call @Rust (liftEffect ChaosOps.getPid)
  liftEffect (GoChaos.killPidAfterMs pid0 20)
  let ids = Array.range 1 12
  outcomes <- parAll (map (\i ->
    catch
      (do
        v <- call @Rust do
          liftEffect (ChaosOps.sleepMs 35)
          pure (i * 10 + 1)
        pure (BurstOk (i * 10 + 1) v))
      (\e -> pure (BurstErr e))
  ) ids)
  verifyBurstOutcomes "s1.rust" outcomes
  pid1 <- waitForRestart "s1.rust" pid0 (call @Rust (liftEffect ChaosOps.getPid))
  assertTrue "s1.rust.newPid" (pid1 /= pid0)
  after <- parAll (map (\i -> call @Rust (pure (i * 3 + 7))) (Array.range 1 12))
  assertEq "s1.rust.after" (map (\i -> i * 3 + 7) (Array.range 1 12)) after
  assertZeroLeakedShm "s1.rust"

sigkillParAllPhpPool :: On Go Unit
sigkillParAllPhpPool = do
  -- Discover a live PHP pool worker PID
  pids <- parAll (map (\_ -> call @PHP do
    liftEffect (ChaosOps.sleepMs 10)
    liftEffect ChaosOps.getPid) (Array.range 1 6))
  let pid0 = case Array.index pids 0 of
        Just p -> p
        Nothing -> 0
  assertTrue "s1.php.pidValid" (pid0 > 0)
  liftEffect (GoChaos.killPidAfterMs pid0 15)
  let ids = Array.range 1 12
  outcomes <- parAll (map (\i ->
    catch
      (do
        v <- call @PHP do
          liftEffect (ChaosOps.sleepMs 30)
          pure (i * 10 + 2)
        pure (BurstOk (i * 10 + 2) v))
      (\e -> pure (BurstErr e))
  ) ids)
  verifyBurstOutcomes "s1.php" outcomes
  -- Wait for supervisor to respawn the killed pool slot and verify BOTH pool slots are live (2 distinct PIDs)
  waitForPhpPoolTwoSlots "s1.php.respawn2Slots" pid0
  after <- parAll (map (\i -> call @PHP (pure (i * 3 + 7))) (Array.range 1 12))
  assertEq "s1.php.after" (map (\i -> i * 3 + 7) (Array.range 1 12)) after

sigkillParAllJs :: On Go Unit
sigkillParAllJs = do
  pid0 <- call @JS (liftEffect ChaosOps.getPid)
  liftEffect (GoChaos.killPidAfterMs pid0 20)
  let ids = Array.range 1 12
  outcomes <- parAll (map (\i ->
    catch
      (do
        v <- call @JS do
          liftEffect (ChaosOps.sleepMs 35)
          pure (i * 10 + 3)
        pure (BurstOk (i * 10 + 3) v))
      (\e -> pure (BurstErr e))
  ) ids)
  verifyBurstOutcomes "s1.js" outcomes
  pid1 <- waitForRestart "s1.js" pid0 (call @JS (liftEffect ChaosOps.getPid))
  assertTrue "s1.js.newPid" (pid1 /= pid0)
  after <- parAll (map (\i -> call @JS (pure (i * 3 + 7))) (Array.range 1 12))
  assertEq "s1.js.after" (map (\i -> i * 3 + 7) (Array.range 1 12)) after

sigkillParAllErlang :: On Go Unit
sigkillParAllErlang = do
  pid0 <- call @Erlang (liftEffect ChaosOps.getPid)
  liftEffect (GoChaos.killPidAfterMs pid0 20)
  let ids = Array.range 1 12
  outcomes <- parAll (map (\i ->
    catch
      (do
        v <- call @Erlang do
          liftEffect (ChaosOps.sleepMs 35)
          pure (i * 10 + 4)
        pure (BurstOk (i * 10 + 4) v))
      (\e -> pure (BurstErr e))
  ) ids)
  verifyBurstOutcomes "s1.erlang" outcomes
  pid1 <- waitForRestart "s1.erlang" pid0 (call @Erlang (liftEffect ChaosOps.getPid))
  assertTrue "s1.erlang.newPid" (pid1 /= pid0)
  after <- parAll (map (\i -> call @Erlang (pure (i * 3 + 7))) (Array.range 1 12))
  assertEq "s1.erlang.after" (map (\i -> i * 3 + 7) (Array.range 1 12)) after

sigkillParAllPython :: On Go Unit
sigkillParAllPython = do
  pid0 <- call @Python (liftEffect ChaosOps.getPid)
  liftEffect (GoChaos.killPidAfterMs pid0 20)
  let ids = Array.range 1 12
  outcomes <- parAll (map (\i ->
    catch
      (do
        v <- call @Python do
          liftEffect (ChaosOps.sleepMs 35)
          pure (i * 10 + 5)
        pure (BurstOk (i * 10 + 5) v))
      (\e -> pure (BurstErr e))
  ) ids)
  verifyBurstOutcomes "s1.python" outcomes
  pid1 <- waitForRestart "s1.python" pid0 (call @Python (liftEffect ChaosOps.getPid))
  assertTrue "s1.python.newPid" (pid1 /= pid0)
  after <- parAll (map (\i -> call @Python (pure (i * 3 + 7))) (Array.range 1 12))
  assertEq "s1.python.after" (map (\i -> i * 3 + 7) (Array.range 1 12)) after

-- ---------------------------------------------------------------------------
-- Scenario 2: Mid-flight SIGKILL during active callStream
-- ---------------------------------------------------------------------------

sigkillStreamRust :: On Go Unit
sigkillStreamRust = do
  pid0 <- call @Rust (liftEffect ChaosOps.getPid)
  cntRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  killedRef <- liftEffect (Ref.new false)
  errMsg <- catch
    (do
      callStream @Rust
        (\sink -> emitRecords 80 5 sink)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) cntRef
          when (r.seq /= c) (Ref.write false orderOkRef)
          already <- Ref.read killedRef
          when (c >= 4 && not already) do
            Ref.write true killedRef
            GoChaos.killPidAfterMs pid0 0)
      pure "")
    (\e -> pure e)
  got <- liftEffect (Ref.read cntRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  assertTrue "s2.rust.gotChunks" (got >= 4)
  assertTrue "s2.rust.monotonicSeq" ordOk
  assertTrue ("s2.rust.truncatedBeforeEnd: got=" <> show got) (got < 80)
  assertTrue ("s2.rust.mustErrorOnMidStreamKill: got=" <> show got) (errMsg /= "")
  pid1 <- waitForRestart "s2.rust" pid0 (call @Rust (liftEffect ChaosOps.getPid))
  assertTrue "s2.rust.restarted" (pid1 /= pid0)
  -- Verify fresh complete stream succeeds on restarted Rust worker
  verifyCompleteStream "s2.rust.after" 20 \onRec -> callStream @Rust (\s -> emitRecords 20 0 s) onRec
  assertZeroLeakedShm "s2.rust"

sigkillStreamPhpPoolExact :: On Go Unit
sigkillStreamPhpPoolExact = do
  pidRef <- liftEffect (Ref.new 0)
  cntRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  killedRef <- liftEffect (Ref.new false)
  errMsg <- catch
    (do
      callStream @PHP
        (\sink -> do
          p <- liftEffect ChaosOps.getPid
          let
            go i
              | i > 60 = pure unit
              | otherwise = do
                  liftEffect (ChaosOps.sleepMs 6)
                  emit sink { seq: i, pid: p }
                  go (i + 1)
          go 1)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) cntRef
          when (r.seq /= c) (Ref.write false orderOkRef)
          when (c == 1) (Ref.write r.pid pidRef)
          already <- Ref.read killedRef
          when (c >= 4 && not already) do
            Ref.write true killedRef
            GoChaos.killPidAfterMs r.pid 0)
      pure "")
    (\e -> pure e)
  got <- liftEffect (Ref.read cntRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  killedPid <- liftEffect (Ref.read pidRef)
  assertTrue "s2.php.pidValid" (killedPid > 0)
  assertTrue "s2.php.gotChunks" (got >= 4)
  assertTrue "s2.php.monotonicSeq" ordOk
  assertTrue ("s2.php.truncatedBeforeEnd: got=" <> show got) (got < 60)
  assertTrue ("s2.php.mustErrorOnMidStreamKill: got=" <> show got) (errMsg /= "")
  waitForPhpPoolTwoSlots "s2.php.respawn2Slots" killedPid
  verifyCompleteStream "s2.php.after" 20 \onRec -> callStream @PHP (\s -> emitRecords 20 0 s) onRec

sigkillStreamJs :: On Go Unit
sigkillStreamJs = do
  pid0 <- call @JS (liftEffect ChaosOps.getPid)
  cntRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  killedRef <- liftEffect (Ref.new false)
  errMsg <- catch
    (do
      callStream @JS
        (\sink -> emitRecords 80 5 sink)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) cntRef
          when (r.seq /= c) (Ref.write false orderOkRef)
          already <- Ref.read killedRef
          when (c >= 4 && not already) do
            Ref.write true killedRef
            GoChaos.killPidAfterMs pid0 0)
      pure "")
    (\e -> pure e)
  got <- liftEffect (Ref.read cntRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  assertTrue "s2.js.gotChunks" (got >= 4)
  assertTrue "s2.js.monotonicSeq" ordOk
  assertTrue ("s2.js.truncatedBeforeEnd: got=" <> show got) (got < 80)
  assertTrue ("s2.js.mustErrorOnMidStreamKill: got=" <> show got) (errMsg /= "")
  pid1 <- waitForRestart "s2.js" pid0 (call @JS (liftEffect ChaosOps.getPid))
  assertTrue "s2.js.restarted" (pid1 /= pid0)
  verifyCompleteStream "s2.js.after" 20 \onRec -> callStream @JS (\s -> emitRecords 20 0 s) onRec

sigkillStreamErlang :: On Go Unit
sigkillStreamErlang = do
  pid0 <- call @Erlang (liftEffect ChaosOps.getPid)
  cntRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  killedRef <- liftEffect (Ref.new false)
  errMsg <- catch
    (do
      callStream @Erlang
        (\sink -> emitRecords 80 5 sink)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) cntRef
          when (r.seq /= c) (Ref.write false orderOkRef)
          already <- Ref.read killedRef
          when (c >= 4 && not already) do
            Ref.write true killedRef
            GoChaos.killPidAfterMs pid0 0)
      pure "")
    (\e -> pure e)
  got <- liftEffect (Ref.read cntRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  assertTrue "s2.erlang.gotChunks" (got >= 4)
  assertTrue "s2.erlang.monotonicSeq" ordOk
  assertTrue ("s2.erlang.truncatedBeforeEnd: got=" <> show got) (got < 80)
  assertTrue ("s2.erlang.mustErrorOnMidStreamKill: got=" <> show got) (errMsg /= "")
  pid1 <- waitForRestart "s2.erlang" pid0 (call @Erlang (liftEffect ChaosOps.getPid))
  assertTrue "s2.erlang.restarted" (pid1 /= pid0)
  verifyCompleteStream "s2.erlang.after" 20 \onRec -> callStream @Erlang (\s -> emitRecords 20 0 s) onRec

sigkillStreamPython :: On Go Unit
sigkillStreamPython = do
  pid0 <- call @Python (liftEffect ChaosOps.getPid)
  cntRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  killedRef <- liftEffect (Ref.new false)
  errMsg <- catch
    (do
      callStream @Python
        (\sink -> emitRecords 80 5 sink)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) cntRef
          when (r.seq /= c) (Ref.write false orderOkRef)
          already <- Ref.read killedRef
          when (c >= 4 && not already) do
            Ref.write true killedRef
            GoChaos.killPidAfterMs pid0 0)
      pure "")
    (\e -> pure e)
  got <- liftEffect (Ref.read cntRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  assertTrue "s2.python.gotChunks" (got >= 4)
  assertTrue "s2.python.monotonicSeq" ordOk
  assertTrue ("s2.python.truncatedBeforeEnd: got=" <> show got) (got < 80)
  assertTrue ("s2.python.mustErrorOnMidStreamKill: got=" <> show got) (errMsg /= "")
  pid1 <- waitForRestart "s2.python" pid0 (call @Python (liftEffect ChaosOps.getPid))
  assertTrue "s2.python.restarted" (pid1 /= pid0)
  verifyCompleteStream "s2.python.after" 20 \onRec -> callStream @Python (\s -> emitRecords 20 0 s) onRec

verifyCompleteStream :: String -> Int -> ((StreamRec -> On Go Unit) -> On Go Unit) -> On Go Unit
verifyCompleteStream label expectedCount runStream = do
  countRef <- liftEffect (Ref.new 0)
  sumRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  lastTagRef <- liftEffect (Ref.new "")
  runStream \rec -> liftEffect do
    c <- Ref.modify (_ + 1) countRef
    when (rec.seq /= c) (Ref.write false orderOkRef)
    Ref.modify_ (_ + rec.seq) sumRef
    Ref.write rec.tag lastTagRef
  cnt <- liftEffect (Ref.read countRef)
  tot <- liftEffect (Ref.read sumRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  lastTag <- liftEffect (Ref.read lastTagRef)
  let expectedSum = (expectedCount * (expectedCount + 1)) / 2
  assertEq (label <> ".count") expectedCount cnt
  assertEq (label <> ".sum") expectedSum tot
  assertTrue (label <> ".monotonicOrder") ordOk
  assertEq (label <> ".lastTag") ("rec-" <> show expectedCount) lastTag

-- ---------------------------------------------------------------------------
-- Scenario 3: Extreme Backpressure (OCTO_STREAM_WINDOW=1, 2000 records, slow consumer)
-- ---------------------------------------------------------------------------

verifyBackpressureStream :: String -> Int -> ((StreamRec -> On Go Unit) -> On Go Unit) -> On Go Unit
verifyBackpressureStream label total runStream = do
  countRef <- liftEffect (Ref.new 0)
  sumRef <- liftEffect (Ref.new 0)
  orderOkRef <- liftEffect (Ref.new true)
  lastTagRef <- liftEffect (Ref.new "")
  runStream \rec -> liftEffect do
    c <- Ref.modify (_ + 1) countRef
    when (rec.seq /= c) (Ref.write false orderOkRef)
    Ref.modify_ (_ + rec.seq) sumRef
    Ref.write rec.tag lastTagRef
    -- Slow consumer forcing credit starvation under OCTO_STREAM_WINDOW=1
    when (mod c 20 == 0) (ChaosOps.sleepMs 1)
  cnt <- liftEffect (Ref.read countRef)
  tot <- liftEffect (Ref.read sumRef)
  ordOk <- liftEffect (Ref.read orderOkRef)
  lastTag <- liftEffect (Ref.read lastTagRef)
  let expectedSum = (total * (total + 1)) / 2
  assertEq (label <> ".count") total cnt
  assertEq (label <> ".sum") expectedSum tot
  assertTrue (label <> ".monotonicOrder") ordOk
  assertEq (label <> ".lastTag") ("rec-" <> show total) lastTag

runBackpressureSuite :: On Go Unit
runBackpressureSuite = do
  verifyBackpressureStream "bp.rust" 2000 \onRec -> callStream @Rust (\s -> emitRecords 2000 0 s) onRec
  verifyBackpressureStream "bp.python" 2000 \onRec -> callStream @Python (\s -> emitRecords 2000 0 s) onRec
  verifyBackpressureStream "bp.erlang" 2000 \onRec -> callStream @Erlang (\s -> emitRecords 2000 0 s) onRec
  verifyBackpressureStream "bp.js" 2000 \onRec -> callStream @JS (\s -> emitRecords 2000 0 s) onRec
  verifyBackpressureStream "bp.php" 2000 \onRec -> callStream @PHP (\s -> emitRecords 2000 0 s) onRec
  -- Cross-client backpressure under OCTO_STREAM_WINDOW=1:
  -- PHP consuming Rust stream (verifies PHP STREAM_CREDIT), Erlang <-> Python bidirectional streams
  phpConsumed <- call @PHP do
    cntRef <- liftEffect (Ref.new 0)
    callStream @Rust
      (\s -> emitRecords 200 0 s)
      (\_ -> liftEffect (Ref.modify_ (_ + 1) cntRef))
    liftEffect (Ref.read cntRef)
  assertEq "bp.phpFromRust" 200 phpConsumed

  erlConsumed <- call @Erlang do
    cntRef <- liftEffect (Ref.new 0)
    callStream @Python
      (\s -> emitRecords 200 0 s)
      (\_ -> liftEffect (Ref.modify_ (_ + 1) cntRef))
    liftEffect (Ref.read cntRef)
  assertEq "bp.erlFromPython" 200 erlConsumed

  pyConsumed <- call @Python do
    cntRef <- liftEffect (Ref.new 0)
    callStream @Erlang
      (\s -> emitRecords 200 0 s)
      (\_ -> liftEffect (Ref.modify_ (_ + 1) cntRef))
    liftEffect (Ref.read cntRef)
  assertEq "bp.pyFromErlang" 200 pyConsumed

  -- Cross-client timeout isolation & deadline checks:
  -- 1) JS par2 timeout isolation + multi-hop async timeout preservation inside withTimeout 20:
  --    Branch 1 does two sequential RPCs inside withTimeout 20 (5ms Rust + 80ms Erlang -> MUST time out on hop 2).
  --    Branch 2 runs an un-scoped 45ms Erlang call -> MUST NOT be poisoned by Branch 1's timeout!
  jsIso <- call @JS do
    Tuple r1 r2 <- par2
      (catch (withTimeout 20 do
        _ <- call @Rust do
          liftEffect (ChaosOps.sleepMs 5)
          pure 1
        call @Erlang do
          liftEffect (ChaosOps.sleepMs 80)
          pure "UNEXPECTED_OK") pure)
      (call @Erlang do
        liftEffect (ChaosOps.sleepMs 45)
        pure 4242)
    pure { r1, r2 }
  assertTrue ("iso.js.par2MultiHop: " <> jsIso.r1) (String.contains (Pattern "timeout") (String.toLower jsIso.r1))
  assertEq "iso.js.branch2" 4242 jsIso.r2

  -- 2) Concurrent RPCs into @JS timeout isolation (AsyncLocalStorage per incoming RPC):
  --    RPC A sets withTimeout 15; concurrent RPC B has no timeout and sleeps 45ms on Erlang -> MUST succeed!
  Tuple jsRpcA jsRpcB <- par2
    (call @JS do
      catch (withTimeout 15 (call @Rust do
        liftEffect (ChaosOps.sleepMs 60)
        pure "UNEXPECTED_OK")) pure)
    (call @JS do
      call @Erlang do
        liftEffect (ChaosOps.sleepMs 45)
        pure 7777)
  assertTrue ("iso.js.concurrentRpcA: " <> jsRpcA) (String.contains (Pattern "timeout") (String.toLower jsRpcA))
  assertEq "iso.js.concurrentRpcB" 7777 jsRpcB

  -- 3) PHP scoped withTimeout on unary RPC (10ms deadline against 60ms Erlang work)
  phpTo <- call @PHP do
    catch
      (withTimeout 10 (call @Erlang do
        liftEffect (ChaosOps.sleepMs 60)
        pure "UNEXPECTED_OK"))
      pure
  assertTrue ("iso.php.unaryTimeout: " <> phpTo) (String.contains (Pattern "timeout") (String.toLower phpTo))

  -- 4) PHP scoped withTimeout on callStream (20ms deadline against 10x35ms Erlang stream)
  phpStreamTo <- call @PHP do
    cntRef <- liftEffect (Ref.new 0)
    err <- catch
      (do
        withTimeout 20 do
          callStream @Erlang
            (\s -> emitRecords 10 35 s)
            (\_ -> liftEffect (Ref.modify_ (_ + 1) cntRef))
        pure "UNEXPECTED_OK")
      pure
    got <- liftEffect (Ref.read cntRef)
    pure { err, got }
  assertTrue ("iso.php.streamTimeout: " <> phpStreamTo.err) (String.contains (Pattern "timeout") (String.toLower phpStreamTo.err))
  assertTrue ("iso.php.streamTimeoutChunks: got=" <> show phpStreamTo.got) (phpStreamTo.got < 10)

  -- 5) Go deadline-bounded dial after worker SIGKILL:
  --    withTimeout 20 right after SIGKILL must fail with timeout quickly (<150ms), NOT block waiting for restart!
  killRustPid <- call @Rust (liftEffect ChaosOps.getPid)
  liftEffect (GoChaos.killPidNow killRustPid)
  tStart <- liftEffect GoChaos.nowMs
  goDialTo <- catch (withTimeout 20 (call @Rust (pure 1) $> "UNEXPECTED_OK")) pure
  tEnd <- liftEffect GoChaos.nowMs
  assertTrue ("iso.go.postKillTimeout: " <> goDialTo) (String.contains (Pattern "timeout") (String.toLower goDialTo))
  assertTrue ("iso.go.postKillBoundedMs: elapsed=" <> show (tEnd - tStart)) ((tEnd - tStart) < 150)
  _ <- waitForRestart "iso.go.postKillRestart" killRustPid (call @Rust (liftEffect ChaosOps.getPid))
  assertZeroLeakedShm "iso.go.postKill"

  -- Verify unary calls across all 5 workers remain clean immediately after all streams & timeouts
  post <- parAll
    [ call @Rust (pure 101)
    , call @Python (pure 102)
    , call @Erlang (pure 103)
    , call @JS (pure 104)
    , call @PHP (pure 105)
    ]
  assertEq "bp.postUnary" [ 101, 102, 103, 104, 105 ] post

-- ---------------------------------------------------------------------------
-- Scenario 4: Cancellation Races (tight 1ms..20ms withTimeout storms under parAll)
-- ---------------------------------------------------------------------------

runTimeoutStormWave :: Int -> On Go Unit
runTimeoutStormWave wave = do
  let indices = Array.range 1 20
  outcomes <- parAll (map (\i ->
    let
      nonce = wave * 1000 + i
      expected = nonce * 7 + 3
      -- Mix guaranteed-ok (sl=0, to=500 across all 5 workers even under single-threaded queueing),
      -- guaranteed-timeout (sl=55, to=5..10 across all 5 workers -> kills Mutant M1),
      -- and tight 1..20ms vs 0..44ms cancellation races.
      timeoutMs =
        if i <= 5 then 500
        else if i <= 10 then 5 + mod i 6
        else 1 + mod (i * 5 + wave * 3) 20
      sleepDur =
        if i <= 5 then 0
        else if i <= 10 then 55
        else mod (i * 11 + wave * 7) 45
    in
      catch
        (withTimeout timeoutMs case mod i 5 of
          0 -> do
            v <- call @Rust do
              liftEffect (ChaosOps.sleepMs sleepDur)
              pure (nonce * 7 + 3)
            pure (BurstOk expected v)
          1 -> do
            v <- call @JS do
              liftEffect (ChaosOps.sleepMs sleepDur)
              pure (nonce * 7 + 3)
            pure (BurstOk expected v)
          2 -> do
            v <- call @PHP do
              liftEffect (ChaosOps.sleepMs sleepDur)
              pure (nonce * 7 + 3)
            pure (BurstOk expected v)
          3 -> do
            v <- call @Erlang do
              liftEffect (ChaosOps.sleepMs sleepDur)
              pure (nonce * 7 + 3)
            pure (BurstOk expected v)
          _ -> do
            v <- call @Python do
              liftEffect (ChaosOps.sleepMs sleepDur)
              pure (nonce * 7 + 3)
            pure (BurstOk expected v))
        (\e -> pure (BurstErr e))
  ) indices)
  verifyTimeoutStormOutcomes ("s4.wave" <> show wave) outcomes

  -- SHM >64 KiB overflow + tight timeout cancellation race on Rust
  ovOutcomes <- parAll (map (\i ->
    let
      timeoutMs =
        if i <= 2 then 500
        else if i <= 5 then 4 + i
        else 1 + mod (i * 4) 15
      sleepDur =
        if i <= 2 then 0
        else if i <= 5 then 40
        else mod (i * 9) 25
      sz = 98304 -- 96 KiB (> 64 KiB SHM inline threshold -> FLAG_OVERFLOW_FILE!)
    in
      catch
        (withTimeout timeoutMs do
          bs <- call @Rust do
            liftEffect (ChaosOps.sleepMs sleepDur)
            pure (RustOverflow.makeOverflowBytes sz (wave * 100 + i))
          pure (BurstOk sz (bytesLength bs)))
        (\e -> pure (BurstErr e))
  ) (Array.range 1 10))
  verifyTimeoutStormOutcomes ("s4.shmOvWave" <> show wave) ovOutcomes

  -- Immediately verify EVERY worker socket & SHM pool is completely uncorrupted with unique nonces!
  liftEffect (ChaosOps.sleepMs 60)
  postCheck <- parAll (map (\i ->
    let nonce = wave * 10000 + i * 13 + 7
    in case mod i 5 of
      0 -> call @Rust (pure nonce)
      1 -> call @JS (pure nonce)
      2 -> call @PHP (pure nonce)
      3 -> call @Erlang (pure nonce)
      _ -> call @Python (pure nonce)
  ) (Array.range 1 20))
  let expectedPost = map (\i -> wave * 10000 + i * 13 + 7) (Array.range 1 20)
  assertEq ("s4.postCheckWave" <> show wave) expectedPost postCheck
  assertZeroLeakedShm ("s4.wave" <> show wave)

main :: Effect Unit
main = runMain @Go do
  -- Scenario 1: Mid-flight SIGKILL during parAll bursts across all 5 worker runtimes
  sigkillParAllRust
  sigkillParAllPhpPool
  sigkillParAllJs
  sigkillParAllErlang
  sigkillParAllPython

  -- Scenario 2: Mid-flight SIGKILL during active callStream across all 5 worker runtimes
  sigkillStreamRust
  sigkillStreamPhpPoolExact
  sigkillStreamJs
  sigkillStreamErlang
  sigkillStreamPython

  -- Scenario 3: Extreme backpressure (OCTO_STREAM_WINDOW=1, 2000 records, slow consumer)
  runBackpressureSuite

  -- Scenario 4: Cancellation races (3 waves of tight 1ms..20ms withTimeout storms + SHM overflow races)
  runTimeoutStormWave 1
  runTimeoutStormWave 2
  runTimeoutStormWave 3

  assertZeroLeakedShm "final"
  liftEffect $ log
    ( "CHAOS_SUITE_OK: sigkillParAll=rust,php-pool,js,erlang,python"
        <> " sigkillStream=rust,php-pool,js,erlang,python"
        <> " backpressure=5x2000+3x200@win1"
        <> " timeoutIso=js-par2,php-scoped"
        <> " timeoutStorms=3x(20+10shmOv)@1..20ms"
        <> " leakedShm=0"
    )
