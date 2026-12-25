# Octopurs 6-Runtime Wire Property Fuzzer & Chaos Engineering Report

## 1. Scope and Verification Summary

This report documents the 6-runtime wire property fuzzer (**Test 32**, `tests/wire-fuzz-suite`), the 6-runtime chaos and resilience stress suite (**Test 33**, `tests/chaos-suite` plus the bidirectional `Rust -> Go` chaos sub-suite in `tests/run-tests.sh`), and **11 cross-runtime bugs** uncovered and fixed across the Go, Rust, JS (Node.js), PHP, Erlang (BEAM/OTP 29), and Python (3.12+/3.13) runtimes and supervisor.

All verification was driven by deterministic oracles (exact 64-bit IEEE-754 hex representations, SHA-256 digests, monotonic sequence sums, `OCTO_TRANSPORT=shm` vs `OCTO_TRANSPORT=uds` stdout identity, exact IPC trace boundary assertions, leaked-file counters, and zero-zombie process checks).

| Verification Target | Result | Notes |
| --- | --- | --- |
| Release build (`make build`) | **PASS** | Compiled `bin/octopurs` with `--release` via `gopurs` |
| Full regression (`make test`) | **33 / 33 PASS** | All 31 pre-existing suites + Test 32 + Test 33, zero skips |
| Runtimes verified | **6 / 6** | Go 1.27, Rust (Cargo 1.96), Node.js v24.8, PHP 8.5, Erlang OTP 29, Python 3.13 |
| Transport parity | **100% exact** | Identical stdout between `OCTO_TRANSPORT=shm` and `OCTO_TRANSPORT=uds` |
| Resource hygiene | **0 leaks, 0 zombies** | Verified `.sock`, `.shm`, `shm-*.bin` counts and `ps` zombie count after every run |
| Standalone release bundle (Test 19) | **PASS** | Verified bundled `lib/erl-ffi` and `lib/js-ffi` with zero `htdocs` dependency |

---

## 2. Test 32: 6-Runtime Wire Round-Trip Property Fuzzer (`tests/wire-fuzz-suite`)

### Topologies Covered
1. **Forward 6-runtime ring**: `Go -> Rust -> JS -> PHP -> Erlang -> Python -> Go`
2. **Reverse 6-runtime ring**: `Go -> Python -> Erlang -> PHP -> JS -> Rust -> Go`
3. **Parallel 5-worker star**: `Go -> {Rust, JS, PHP, Erlang, Python} -> Go` via `parAll`
4. **Per-runtime active mutation chain**: Each of the 6 runtimes mutates `Map`, `Set`, `Foreign.Object`, `NonEmptyArray`, `JS.BigInt`, `Variant`, and inspects `UUID` before passing to the next hop.
5. **SHM 64 KiB boundary & overflow direct probe**: `Go -> Rust` (small request returning large `Bytes`, plus large request crossing `SHM_MAX_INLINE = 65536`).

### Deterministic Edge-Case & Property Coverage
- **IEEE-754 `Number` (64-bit exact)**: `NaN` (via `Number.isNaN`), `-0.0` vs `+0.0` (verified via 64-bit IEEE-754 hex `8000000000000000` vs `0000000000000000`), `+Infinity`, `-Infinity`, minimum positive/negative subnormals (`0000000000000001`, `8000000000000001`), max subnormal (`000fffffffffffff`), max/min finite values (`7fefffffffffffff`, `ffefffffffffffff`), plus 40 seeded PRNG floats.
- **32-bit `Int` boundaries**: `-2147483648` (`bottom`), `-2147483647`, `-1`, `0`, `1`, `2147483646`, `2147483647` (`top`), plus 64 seeded PRNG integers.
- **`String` edge cases**: empty string, printable ASCII, multi-byte UTF-8 (Latin, Greek, Cyrillic, CJK, Korean, Arabic, Hebrew, currency symbols), ZWJ emojis and flags, surrogate-boundary Unicode scalars (`U+007F`, `U+0080`, `U+07FF`, `U+0800`, `U+D7FF`, `U+E000`, `U+FFFD`, `U+FFFF`, `U+10000`, `U+10FFFF`), embedded NUL (`\x00`), nested quotes/escapes, exact 256 KiB (`262,144 B`) string, plus 24 seeded PRNG strings.
- **`Bytes` exact boundary sweep (SHA-256 + length oracle)**: 10 exact sizes across forward ring, reverse ring, and Rust-generated SHM overflow response:
  - `0`, `1`, `63`
  - `65532` (65,536 B on wire with 4-byte length prefix: exact SHM inline ceiling, asserted over `[shm]`)
  - `65533` (65,537 B on wire: exact 1-byte overshoot forcing UDS fallback on request, asserted NOT `[shm]`; and SHM `FLAG_OVERFLOW_FILE` on response, asserted over `[shm]`)
  - `65535`, `65536`, `65537`
  - `524288` (512 KiB)
  - `4194304` (4 MiB; 4,194,308 B wire response asserted over `[shm]` overflow)
- **Structured & extended PureScript types**: mutually recursive ADTs (`RecTree` / `Forest`), depth-40 linear tree across all 6 runtimes, depth-70 rejection by the depth-64 wire recursion guard across all 5 workers (with post-error socket health check), empty/singleton/1000-element `Array`, `NonEmptyArray`, `Map` (`String`, `Box Int`, custom ADT `CustomKey`, empty), `Set`, `Foreign.Object` (including `""`, `"constructor"`, `"toString"`, `"valueOf"`, `"hasOwnProperty"`, `"__proto__"`, `"東京"`, `"a\x00b"`), `Variant` (6 tags including `Unit`, `NaN`, `-0.0`, record, ADT), `Data.UUID` (nil + v4), `DateTime` / `Instant`, `JS.BigInt` (256-bit positive, large negative, zero), generic `Box a` and phantom `Tagged (tag :: Symbol) a` newtypes, `Char` boundaries (`0..65535` excluding surrogates), polymorphic `Either`/`Maybe`/`Tuple`.
- **Seeded PRNG trials**: 24 randomized composite `FuzzTrial` structs alternating forward ring, reverse ring, and 5-worker parallel star.

---

## 3. Test 33: 6-Runtime Chaos & Resilience Stress Suite (`tests/chaos-suite` + `R2G_CHAOS`)

### Scenarios Covered (verified under BOTH `OCTO_TRANSPORT=shm` and `OCTO_TRANSPORT=uds`)
1. **Mid-flight `SIGKILL` during `parAll` bursts**:
   - Kills each worker (`Rust`, `PHP pool(2)` worker slot, `JS`, `Erlang`, `Python`, plus `Go` worker from a `Rust` orchestrator in Test 33b) mid-flight during 10-12 concurrent `parAll` calls.
   - Verifies every in-flight call either returns its exact expected value or surfaces a non-empty error (zero corrupted values or hangs), supervisor restarts the worker with a new PID, and subsequent 12-way `parAll` bursts succeed 100%.
2. **Mid-flight `SIGKILL` during active `callStream`**:
   - Kills each worker (`Rust`, exact serving `PHP pool` worker PID, `JS`, `Erlang`, `Python`, plus `Go` from `Rust`) after 4 streamed chunks are received.
   - Verifies clean stream termination (no infinite hang, no poisoned pool slot), supervisor respawn, and a subsequent complete 20-chunk monotonic stream.
3. **Extreme backpressure (`OCTO_STREAM_WINDOW=1`)**:
   - Streams **2,000 records** per worker with a slow consumer across `Go -> Rust`, `Go -> Python`, `Go -> Erlang`, `Go -> JS`, `Go -> PHP pool(2)`, and `Rust -> Go` (Test 33b), asserting exact count (`2000`), exact arithmetic sum (`2001000`), and strict monotonic ordering.
   - Cross-client backpressure under `OCTO_STREAM_WINDOW=1`: `PHP -> Rust` (200 records), `Erlang -> Python` (200 records), and `Python -> Erlang` (200 records).
4. **Scoped timeout isolation & tight cancellation storms**:
   - Verifies JS `par2` timeout isolation (5ms timeout on branch 1 does not affect 25ms branch 2) and PHP scoped `withTimeout` (10ms deadline against 60ms Erlang work).
   - Runs 3 waves of 20 concurrent calls across all 5 workers with tight `1ms..20ms` `withTimeout` deadlines against `0ms..44ms` work, plus 10 concurrent `96 KiB` SHM overflow responses racing `1ms..15ms` timeouts (and 12 concurrent `96 KiB` SHM overflow timeout races in `Rust -> Go`).
   - Immediately follows every wave with 20 unique-nonce calls across all workers to prove zero framing desync and 0 leaked `.shm` / `shm-*.bin` files.

---

## 4. Bugs Uncovered and Fixed (11 Total)

### Bug 1: Rust Worker Leaked `rust.sock` & Supervisor Left Socket/Reap Races on Shutdown
- **Files**: `lib/src/Octo/Runtime.rs`, `src/Octo/Compiler/Host.go`
- **Root Cause**: `serveUdsImpl` in `Runtime.rs` blocked forever on `listener.incoming()` without handling `SIGTERM`/`SIGINT`, so stopping a worker skipped `run_shutdown_hooks()` and left `rust.sock` behind. In `Host.go`, `Supervise` did not wait for monitor goroutines on shutdown and did not sweep managed socket paths on abnormal exit.
- **Fix**: Installed an async-signal-safe POSIX self-pipe `SIGINT`/`SIGTERM` watcher in `Runtime.rs` that invokes `run_shutdown_hooks()` and unlinks the Unix socket before exiting cleanly. Added `monitorWg` and `managedSockPaths` sweep in `Host.go` so all worker children are reaped (zero zombies) and all managed `.sock` files are removed on exit.

### Bug 2: `Data.UUID` Crashed `@JS` / `@Browser` Workers Due to Missing `npm` Package `'uuid'`
- **Files**: `lib/js-ffi/Data/UUID.js`, `src/Octo/Compiler/Pipeline.purs`, `scripts/package-release.sh`
- **Root Cause**: The upstream `gopurs-uuid/src/Data/UUID.js` imported external npm module `'uuid'`, which is absent in standalone Octopurs projects and release bundles.
- **Fix**: Added a zero-dependency pure-JS RFC 4122 `Data.UUID` implementation (v3/v4/v5 + validator using Web Crypto / `node:crypto` fallback) in `lib/js-ffi/Data/UUID.js` and wired it into `TargetJS`/`TargetBrowser` builds and release packaging.

### Bug 3: `Foreign.Object` Silently Dropped `"__proto__"` and Leaked Prototype Keys on `@JS`
- **Files**: `lib/js-ffi/Foreign/Object.purs`, `lib/js-ffi/Foreign/Object.js`, `lib/js-ffi/Foreign/Object/ST.js`, `src/Octo/Compiler/Pipeline.purs`
- **Root Cause**: PBO inlined `Foreign.Object.ST.new` to `{}` and `Foreign.Object.ST.poke` to `s[k] = v`, causing `"__proto__"` insertions to mutate the object prototype instead of defining an own data property (`size` dropped from 9 to 8). Additionally, `member`/`lookup` used `k in m`, exposing `Object.prototype` keys (`toString`, `constructor`, `valueOf`, `hasOwnProperty`).
- **Fix**: Replaced `Foreign.Object` JS backing with `Object.create(null)` maps, `Object.prototype.hasOwnProperty.call` checks, and `Object.defineProperty` / null-prototype assignments via non-inlined `_newObj`/`_pokeObj`/`_deleteObj` FFI helpers compiled into `stdlib-corefn/js-ffi`.

### Bug 4: Erlang BEAM Crashed on Non-Finite IEEE-754 Floats and Lacked Extended Stdlib FFI
- **Files**: `lib/src/Octo/Runtime.erl`, `lib/erl-ffi/` (`Data/UUID`, `JS/BigInt`, `Foreign/Object`, `Foreign/Object/ST`, `Control/Monad/ST`, `Control/Monad/ST/Internal`, `Data/Reflectable`), `src/Octo/Compiler/Pipeline.purs`, `scripts/package-release.sh`
- **Root Cause**: BEAM floats cannot represent `NaN`, `+Infinity`, or `-Infinity` (`<<V:64/little-float>>` throws `badmatch`). Furthermore, `TargetErl` lacked Erlang FFI modules for `Data.UUID`, `JS.BigInt`, `Foreign.Object`, `Control.Monad.ST`, and `Data.Reflectable`.
- **Fix**: Preserved non-finite 64-bit IEEE-754 patterns losslessly in `Runtime.erl` (`readF64`/`writeF64`) using a tagged `{octo_ieee754_raw, Slice}` representation while keeping finite floats (including `-0.0` and subnormals) native. Added complete Erlang stdlib FFI shims in `lib/erl-ffi/` with `.purs` files matching `gopurs-*` line numbers so unnamed `mu` instance references align identically.

### Bug 5: Go Supervisor `poolProxy` (`php_pool_size > 1`) Broke `callStream`, `CANCEL`, `STREAM_CREDIT`, `FORGET`, and `SHM_NEGOTIATE`
- **Files**: `src/Octo/Compiler/Host.go`
- **Root Cause**: `poolProxy` assumed every RPC was a single request frame followed by a single response frame, hardcoded `flags=0` on forwarded replies (corrupting `flags=1/2/3` stream frames), hung waiting for a reply on `FORGET` (`flags=6`), failed to forward `CANCEL` (`flags=4`) and `STREAM_CREDIT` (`flags=5`) mid-stream, and forwarded `SHM_NEGOTIATE` (`flags=7`) onto PHP workers.
- **Fix**: Rewrote `poolProxy` with full frame-type dispatch (`forwardForget`, `forwardStreamOrUnary`, `SHM_NEGOTIATE` -> `uds-only` rejection), bidirectional client-control forwarding (`CANCEL`/`STREAM_CREDIT`) during active streams, pre-first-chunk failover when a pool slot is `SIGKILL`ed, and clean slot discard on mid-stream EOF so pool connections are never poisoned.

### Bug 6: Go `borrowShmRing` Permanently Poisoned `shmRejected[target]` on Transient EOF During `SIGKILL`
- **Files**: `lib/src/Octo/Runtime.go`
- **Root Cause**: `negotiateClientShm` returned `nil` for both explicit peer rejection (`status != 0`) and transient I/O errors (such as EOF when Rust was `SIGKILL`ed mid-negotiation). `borrowShmRing` cached `shmRejected[target] = true` on any `nil` return, permanently disabling SHM for that target.
- **Fix**: Changed `negotiateClientShm` to return `(*shmRing, bool)` distinguishing explicit rejection from transient transport errors, and cleared `shmRejected[target]` in `invalidateShmPool`.

### Bug 7: Rust `negotiate_client_shm` Reused Half-Upgraded Sockets as UDS Under Tight `withTimeout` Storms
- **Files**: `lib/src/Octo/Runtime.rs`, `lib/src/Octo/Runtime.go`
- **Root Cause**: Under `1ms..20ms` `withTimeout` storms (`Rust -> Go` SHM), `dial_peer_stream` applied the tight RPC timeout to `client_handshake` and `negotiate_client_shm`. When `read_frame` timed out right as Go accepted SHM and queued its `FLAG_SHM_NEGOTIATE` ack, `negotiate_client_shm` returned `None` and `borrow_peer_conn` reused that same socket as `PeerConn::Uds(s)`. The subsequent RPC read the delayed SHM ack frame (`req_id=0, flags=7, body=[]`) because `call_peer_sync` ignored `rid`/`flags`, triggering a wire decoder panic (`exit 101`).
- **Fix**: Replaced `Option<Arc<ShmRing>>` with `enum ShmNegotiate { Accepted, Rejected, Failed(io::Error) }`, dropping `s` immediately on `Failed` instead of reusing it as UDS. Added deadline-bounded dialing (`dial_peer_stream_until`) and strict `rid == req_id && (status != 0 || flags == 0)` frame validation on both Rust (`call_peer_sync`) and Go (`CallUdsImpl`).

### Bug 8: SHM Overflow Files (`shm-*.bin`) Leaked on Timeout/Cancel and Mid-Flight `SIGKILL`
- **Files**: `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**: When a server wrote a `>64 KiB` `FLAG_OVERFLOW_FILE` reply (`shm-*.bin`) concurrently with a client timeout or `SIGKILL`, the ring closed before the receiver read and unlinked the overflow file.
- **Fix**: Added `drainUnreadOverflows()` / `drain_unread_overflows()` scanning both receive (`rTail..rHead`) and send (`wTail..wHead`) ring buffers on `shmRing.release()` (Go) and `ShmRing::drop` (Rust), plus immediate unlink on write abort/closed-ring checks in `writeFrame` / `write_frame`.

### Bug 9: Unhandled Decode Panics Crashed Go and Rust Workers Instead of Returning `replyErr`
- **Files**: `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**: Wire decode errors (such as exceeding the depth-64 recursion guard) panicked inside UDS dispatch without a recovery boundary on Go (`dispatchPooledWorker`) and Rust (`serveUdsImpl`), killing the worker process instead of sending a clean `status=1` error frame.
- **Fix**: Wrapped UDS handler dispatch in `recover()` -> `ReplyErr` (Go) and `std::panic::catch_unwind` -> `replyErr` (Rust), keeping workers alive and sockets healthy after invalid frames.

### Bug 10: PHP Streaming Backpressure Deadlock & Scoped Timeout Bug; Go/Rust Stream Retry & Wake Deadline Fixes
- **Files**: `lib/src/Octo/Runtime.php`, `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**:
  - `Runtime.php` `callStreamUdsImpl` never sent `STREAM_CREDIT` (`flags=5`), deadlocking immediately when consuming any stream under `OCTO_STREAM_WINDOW=1`, and lacked connect retries.
  - `Runtime.php` `octoCallTimeoutMs()` ignored `$GLOBALS['__octo_timeout_ms']`, breaking scoped `withTimeout` inside `@PHP`.
  - `Runtime.go` `readFrameTimeout` did not clear `wakeConn.SetReadDeadline(time.Time{})` after waking, and `CallStreamUdsImpl` / `Runtime.rs` `callStreamUdsImpl` lacked pre-first-chunk stale-socket retries and window-aware channel sizing.
- **Fix**: Implemented `STREAM_CREDIT` emission, connect retry, and scoped timeout lookup in `Runtime.php`; reset `wakeConn` read deadline after read and added pre-first-chunk retry (strictly before `chunks > 0`) in both `Runtime.go` and `Runtime.rs`.

### Bug 11: JS `parRunTwo` Cross-Branch Timeout Leak & Python `callUdsImpl` `UnboundLocalError`
- **Files**: `lib/src/Octo/Runtime.js`, `lib/src/Octo/Runtime.py`
- **Root Cause**:
  - In `Runtime.js`, `parRunTwo` shared a single module-level `currentTimeoutMs` variable across concurrent branches, so `withTimeout` in branch A clobbered branch B.
  - In `Runtime.py`, `callUdsImpl` referenced `req_id` in its `except TimeoutError` block even when `_borrow_peer` timed out before `req_id` was assigned.
- **Fix**: Saved and restored `currentTimeoutMs` per branch in `Runtime.js` `parRunTwo` (and defensively handled `flags === 7` in `serveUdsImpl`). Initialized `req_id = 0` before `_borrow_peer` in `Runtime.py` and guarded cancel-frame emission on `req_id > 0`.

---

## 5. Benchmarking Note

Because this suite was developed and verified alongside concurrent workloads sharing the host CPU, wall-time conclusions are intentionally omitted from this report. A clean, reproducible sequential benchmark script is provided at `bench.sh`:

```bash
OCTOPURS_HTDOCS=/Users/0x1/Documents/htdocs ./bench.sh
```

It pre-builds release artifacts outside the timing loop, runs `N=5` sequential iterations of `tests/wire-fuzz-suite` and `tests/chaos-suite` across `OCTO_TRANSPORT=shm` vs `OCTO_TRANSPORT=uds` and `OCTO_STREAM_WINDOW=1` vs `64`, verifies 0 leaked sockets/`.shm` files on every iteration, and prints exact SHM 64 KiB boundary trace lines.
