# Octopurs 6-Runtime Wire Property Fuzzer & Chaos Engineering Report

## 1. Scope and Verification Summary

This report documents the 6-runtime wire property fuzzer (**Test 40**, `tests/wire-fuzz-suite`), the 6-runtime chaos and resilience stress suite (**Test 41**, `tests/chaos-suite` plus the bidirectional `Rust -> Go` chaos sub-suite in `tests/run-tests.sh`), and **12 cross-runtime bug families** uncovered, hardened, and fixed across the Go, Rust, JS (Node.js), PHP, Erlang (BEAM/OTP 29), and Python (3.12+/3.13) runtimes, compiler pipeline, and supervisor.

All verification was driven by deterministic oracles (exact 64-bit IEEE-754 hex representations, SHA-256 digests, monotonic sequence sums, strict mid-stream kill error assertions, positive/timeout count assertions in timeout storms, exact depth-guard error strings and unchanged worker PIDs, `OCTO_TRANSPORT=shm` vs `OCTO_TRANSPORT=uds` stdout identity, exact IPC trace boundary assertions, Go `-race` detector runs, leaked-file counters, zero-zombie process checks, and zero orphan worker checks).

| Verification Target | Result | Notes |
| --- | --- | --- |
| Release build (`make build`) | **PASS** | Compiled `bin/octopurs` with `--release` via `gopurs` |
| Full regression (`make test`) | **41 suites** | Integrated into `tests/run-tests.sh` as Test 40 (wire-fuzz) and Test 41 (chaos) after v0.10.0 Tests 1..39 |
| Runtimes verified | **6 / 6** | Go 1.27, Rust (Cargo 1.96), Node.js v24.8, PHP 8.5, Erlang OTP 29, Python 3.13 |
| Transport parity | **100% exact** | Identical stdout between `OCTO_TRANSPORT=shm` and `OCTO_TRANSPORT=uds` |
| Go race detector (`-race`) | **0 races** | Verified both `octopurs` supervisor (`Host.go`) and `chaos-suite` (`Runtime.go`) under full SHM chaos |
| Mutation oracle checks | **All killed** | Verified M1 (disabled Go timeout), M2 (silent mid-stream EOF), and M4b (dummy depth error) are all killed |
| Resource hygiene | **0 leaks, 0 zombies, 0 orphans** | Verified `.sock`, `.shm`, `shm-*.bin` counts, zombie count, and lingering worker processes after exit |
| Standalone release bundle (Test 19) | **PASS** | Verified bundled `lib/erl-ffi` and `lib/js-ffi` with zero `htdocs` dependency |

---

## 2. Test 40: 6-Runtime Wire Round-Trip Property Fuzzer (`tests/wire-fuzz-suite`)

### Topologies Covered
1. **Forward 6-runtime ring**: `Go -> Rust -> JS -> PHP -> Erlang -> Python -> Go`
2. **Reverse 6-runtime ring**: `Go -> Python -> Erlang -> PHP -> JS -> Rust -> Go`
3. **Parallel 5-worker star**: `Go -> {Rust, JS, PHP, Erlang, Python} -> Go` via `parAll`
4. **Per-runtime active mutation chain**: Each of the 6 runtimes mutates `Map`, `Set`, `Foreign.Object`, `NonEmptyArray`, `JS.BigInt`, `Variant`, and inspects `UUID` before passing to the next hop.
5. **SHM 64 KiB boundary & overflow direct probe**: `Go -> Rust` (small request returning large `Bytes`, plus large request crossing `SHM_MAX_INLINE = 65536`).
6. **Direct malformed wire-frame probes**: Raw UDS frames sent directly to all 5 worker runtimes (`Rust`, `JS`, `PHP`, `Erlang`, `Python`) in Test 40, complemented by raw UDS malformed probes against `@Go` in Test 41b (6/6 runtimes covered).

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
- **Structured & extended PureScript types**: mutually recursive ADTs (`RecTree` / `Forest`), depth-40 linear tree across all 6 runtimes, depth-70 rejection asserting exact `"max recursion depth exceeded (64)"` error message AND unchanged worker PIDs across all 5 workers (plus `@Go` in Test 33b), empty/singleton/1000-element `Array`, `NonEmptyArray`, `Map` (`String`, `Box Int`, custom ADT `CustomKey`, empty), `Set`, `Foreign.Object` (including `""`, `"constructor"`, `"toString"`, `"valueOf"`, `"hasOwnProperty"`, `"__proto__"`, `"東京"`, `"a\x00b"`), direct `Foreign.Object.ST` (`new`, `poke`, `peek`, `delete`, `freezeST`, `thawST` with `"__proto__"` and `"toString"` on `@JS`), `Variant` (6 tags including `Unit`, `NaN`, `-0.0`, record, ADT), `Data.UUID` (nil + v4), `DateTime` / `Instant`, `JS.BigInt` (256-bit positive, large negative, zero), generic `Box a` and phantom `Tagged (tag :: Symbol) a` newtypes, `Char` boundaries (`0..65535` excluding surrogates), polymorphic `Either`/`Maybe`/`Tuple`.
- **Direct malformed wire-frame probes (all 6 runtimes)**: pre-ping and post-ping `SHM_NEGOTIATE` (`flags=7` with nonexistent path -> `(0, 0, 7, 1, "uds-only")`), empty/truncated payload, invalid ADT tag (`0xFF` -> `"unknown tag"`), negative string length (`-1`), oversized length EOF, invalid UTF-8 bytes, depth-70 `ProbeMsg` (`"max recursion depth exceeded (64)"`), unknown `opId=9999` (`"unknown endpoint opId"`), post-probe health ping on the same connection, and unchanged worker PID assertions.
- **Seeded PRNG trials**: 24 randomized composite `FuzzTrial` structs alternating forward ring, reverse ring, and 5-worker parallel star.

---

## 3. Test 41: 6-Runtime Chaos & Resilience Stress Suite (`tests/chaos-suite` + `R2G_CHAOS`)

### Scenarios Covered (verified under BOTH `OCTO_TRANSPORT=shm` and `OCTO_TRANSPORT=uds`)
1. **Mid-flight `SIGKILL` during `parAll` bursts**:
   - Kills each worker (`Rust`, `PHP pool(2)` worker slot, `JS`, `Erlang`, `Python`, plus `Go` worker from a `Rust` orchestrator in Test 33b) mid-flight during 10-12 concurrent `parAll` calls.
   - Verifies every in-flight call either returns its exact expected value or surfaces a non-empty error (zero corrupted values or hangs), supervisor restarts the worker with a new PID (and for `PHP pool(2)`, polls until both pool slots are live with 2 distinct PIDs excluding the killed PID), and subsequent 12-way `parAll` bursts succeed 100%.
2. **Mid-flight `SIGKILL` during active `callStream`**:
   - Kills each worker (`Rust`, exact serving `PHP pool` worker PID, `JS`, `Erlang`, `Python`, plus `Go` from `Rust`) after 4 streamed chunks are received.
   - Strictly asserts monotonic sequence ordering (`r.seq == c`), stream truncation (`got < 80`, or `got < 60` for PHP), non-empty error propagation (`errMsg /= ""`, killing silent-EOF truncation mutants), supervisor respawn (including 2 live PHP pool slots), and a subsequent complete 20-chunk monotonic stream.
3. **Extreme backpressure (`OCTO_STREAM_WINDOW=1`)**:
   - Streams **2,000 records** per worker with a slow consumer across `Go -> Rust`, `Go -> Python`, `Go -> Erlang`, `Go -> JS`, `Go -> PHP pool(2)`, and `Rust -> Go` (Test 33b), asserting exact count (`2000`), exact arithmetic sum (`2001000`), and strict monotonic ordering.
   - Cross-client backpressure under `OCTO_STREAM_WINDOW=1`: `PHP -> Rust` (200 records), `Erlang -> Python` (200 records), and `Python -> Erlang` (200 records).
4. **Scoped timeout isolation, post-SIGKILL dial deadlines, & tight cancellation storms**:
   - Verifies JS `par2` timeout isolation AND multi-hop async timeout preservation (two sequential calls inside `withTimeout 20` on branch 1 time out on hop 2, while branch 2's 45ms Erlang call succeeds untouched).
   - Verifies concurrent incoming RPC timeout isolation on `@JS` (`AsyncLocalStorage` per RPC: RPC A with `withTimeout 15` fails with timeout while concurrent un-scoped RPC B sleeping 45ms on Erlang succeeds).
   - Verifies PHP scoped `withTimeout` on BOTH unary RPC (`10ms` vs `60ms` Erlang) and `callStream` (`20ms` vs `10x35ms` Erlang stream, asserting timeout error and `< 10` chunks).
   - Verifies Go deadline-bounded dial after worker `SIGKILL` (`withTimeout 20` immediately after killing Rust fails with timeout in `< 150ms` rather than blocking waiting for restart).
   - Runs 3 waves of 20 concurrent calls across all 5 workers plus 10 concurrent `96 KiB` SHM overflow calls on Rust (and 12 concurrent `96 KiB` SHM overflow calls in `Rust -> Go`), mixing guaranteed-fast, guaranteed-timeout, and tight `1ms..20ms` races, asserting BOTH `okCount > 0` AND `timeoutErrCount > 0` (killing disabled-timeout mutants).
   - Immediately follows every wave with 20 unique-nonce calls across all workers to prove zero framing desync and 0 leaked `.shm` / `shm-*.bin` files.
5. **Go server panic recovery & malformed wire probes (Test 33b)**:
   - Verifies `@Go` handles depth-40 `ProbeMsg`, rejects depth-70 with exact `"max recursion depth exceeded (64)"`, and passes all 11 raw malformed wire-frame probes from Rust with unchanged Go worker PID.

---

## 4. Bugs Uncovered and Fixed (12 Total)

### Bug 1: Rust Worker Leaked `rust.sock` & Supervisor Had Shutdown / Respawn Races
- **Files**: `lib/src/Octo/Runtime.rs`, `src/Octo/Compiler/Host.go`
- **Root Cause**: `serveUdsImpl` in `Runtime.rs` blocked forever on `listener.incoming()` without handling `SIGTERM`/`SIGINT`, skipping `run_shutdown_hooks()` and leaving `rust.sock` behind. In `Host.go`, `Supervise` had a race between `stopAll()` and `monitorLoop` respawning a worker after `SIGKILL` (a concurrent `spawnOne` could start a new worker after `stopAll` finished iterating `managed`), did not wake sleeping backoff timers on shutdown, used non-blocking `shuttingDown.Swap(true)` instead of `sync.Once`, and did not wait for `monitorWg` on early startup errors or sweep managed socket paths on exit.
- **Fix**: Installed an async-signal-safe POSIX self-pipe `SIGINT`/`SIGTERM` watcher in `Runtime.rs` that runs `run_shutdown_hooks()` and unlinks the Unix socket before exiting cleanly. In `Host.go`, synchronized `stopAll` with `sync.Once`, a `shutdownCh` channel (interrupting monitor backoff sleeps immediately), and `spawnMu` (preventing any monitor respawn once shutdown begins), waited on `monitorWg` across both normal and early-error exits, and swept all `managedSockPaths` on exit.

### Bug 2: `Data.UUID` Crashed `@JS` / `@Browser` Workers Due to Missing `npm` Package `'uuid'`
- **Files**: `lib/js-ffi/Data/UUID.js`, `src/Octo/Compiler/Pipeline.purs`, `scripts/package-release.sh`
- **Root Cause**: The upstream `gopurs-uuid/src/Data/UUID.js` imported external npm module `'uuid'`, which is absent in standalone Octopurs projects and release bundles.
- **Fix**: Added a zero-dependency pure-JS RFC 4122 `Data.UUID` implementation (v3/v4/v5 + validator using Web Crypto / `node:crypto` fallback) in `lib/js-ffi/Data/UUID.js` and wired it into `TargetJS`/`TargetBrowser` builds and release packaging.

### Bug 3: `Foreign.Object` & `Foreign.Object.ST` Dropped `"__proto__"` and Leaked Prototype Keys on `@JS`
- **Files**: `lib/js-ffi/Foreign/Object.purs`, `lib/js-ffi/Foreign/Object.js`, `lib/js-ffi/Foreign/Object/ST.purs`, `lib/js-ffi/Foreign/Object/ST.js`, `src/Octo/Compiler/Pipeline.purs`
- **Root Cause**: PBO inlined `Foreign.Object.ST.new` to `{}` and `Foreign.Object.ST.poke` to `s[k] = v`, causing both `Foreign.Object` helpers and direct user calls to `Foreign.Object.ST.poke "__proto__"` to mutate the object prototype instead of defining an own data property (`size` dropped from 9 to 8; `OST.peek "__proto__"` returned `Nothing`). Additionally, `member`/`lookup` used `k in m`, exposing `Object.prototype` keys (`toString`, `constructor`, `valueOf`, `hasOwnProperty`).
- **Fix**: Replaced `Foreign.Object` and `Foreign.Object.ST` JS backing with `Object.create(null)` maps, `Object.prototype.hasOwnProperty.call` checks, and `Object.defineProperty` / null-prototype assignments via non-inlined helpers (`_newObj`/`_pokeObj`/`_deleteObj`/`_copySTObj` and `newImpl`/`pokeImpl`/`deleteImpl`), plus `rewriteJsSafeObjStMod` in `src/Octo/Compiler/Pipeline.purs` routing direct `Foreign.Object.ST.{new,poke,delete}` references on `TargetJS`/`TargetBrowser` to the non-inlined helpers.

### Bug 4: Erlang BEAM Crashed on Non-Finite IEEE-754 Floats, Lacked Extended Stdlib FFI, and Leaked ST Dictionary Keys
- **Files**: `lib/src/Octo/Runtime.erl`, `lib/erl-ffi/` (`Data/UUID`, `JS/BigInt`, `Foreign/Object`, `Foreign/Object/ST`, `Control/Monad/ST`, `Control/Monad/ST/Internal`, `Data/Reflectable`), `src/Octo/Compiler/Pipeline.purs`, `scripts/package-release.sh`
- **Root Cause**: BEAM floats cannot represent `NaN`, `+Infinity`, or `-Infinity` (`<<V:64/little-float>>` throws `badmatch`). Furthermore, `TargetErl` lacked Erlang FFI modules for `Data.UUID`, `JS.BigInt`, `Foreign.Object`, `Control.Monad.ST`, and `Data.Reflectable`, and initial ST FFI left `{octo_st_ref, Ref}` / `{octo_st_obj, Ref}` entries in the BEAM process dictionary after `ST.run` / `Object.runST`.
- **Fix**: Preserved non-finite 64-bit IEEE-754 patterns in `Runtime.erl` (`readF64`/`writeF64`) using a tagged `{octo_ieee754_raw, Slice}` representation while keeping finite floats (including `-0.0` and subnormals) native. **Semantic note**: `{octo_ieee754_raw, Slice}` is lossless wire passthrough only; on BEAM itself, `Number.isFinite (+Infinity)` and `NaN == NaN` evaluate to `true` on raw tuples, and `Number.isNaN` is `undef` in `purerl`'s `Data.Number`. Added complete Erlang stdlib FFI shims in `lib/erl-ffi/` with scope-tracked process dictionary cleanup (`octo_st_scopes`) in `ST.run` and `Foreign.Object.runST` so zero `{octo_st_ref, Ref}` or `{octo_st_obj, Ref}` entries leak after scope exit.

### Bug 5: Go Supervisor `poolProxy` (`php_pool_size > 1`) Broke `callStream`, `CANCEL`, `STREAM_CREDIT`, `FORGET`, and `SHM_NEGOTIATE`
- **Files**: `src/Octo/Compiler/Host.go`
- **Root Cause**: `poolProxy` assumed every RPC was a single request frame followed by a single response frame, hardcoded `flags=0` on forwarded replies (corrupting `flags=1/2/3` stream frames), hung waiting for a reply on `FORGET` (`flags=6`), forwarded `CANCEL` (`flags=4`) and `STREAM_CREDIT` (`flags=5`) as bogus new RPC requests, and forwarded `SHM_NEGOTIATE` (`flags=7`) onto PHP workers.
- **Fix**: Rewrote `poolProxy` with full frame-type dispatch: `forwardForget` for `FORGET` (`flags=6`), `forwardStreamOrUnary` preserving `flags=1/2/3` frames, immediate `(0, 0, 7, 1, "uds-only")` rejection for `SHM_NEGOTIATE` (`flags=7`), clean discard of `STREAM_CREDIT` (`flags=5`, since synchronous PHP workers do not wait on credits), per-request local atomic cancellation on `CANCEL` (`flags=4`) that suppresses late replies and closes/discards the backend slot on mid-stream cancellation so remaining chunks never poison the slot, pre-first-chunk failover when a pool slot is `SIGKILL`ed, and explicit `flags=3, status=1` error propagation on mid-stream slot EOF.

### Bug 6: Go `borrowShmRing` Permanently Poisoned `shmRejected[target]` on Transient EOF During `SIGKILL`
- **Files**: `lib/src/Octo/Runtime.go`
- **Root Cause**: `negotiateClientShm` returned `nil` for both explicit peer rejection (`status != 0`) and transient I/O errors (such as EOF when Rust was `SIGKILL`ed mid-negotiation). `borrowShmRing` cached `shmRejected[target] = true` on any `nil` return, permanently disabling SHM for that target.
- **Fix**: Changed `negotiateClientShm` to return `(*shmRing, bool, error)` distinguishing explicit rejection from transient transport errors and timeouts, and cleared `shmRejected[target]` in `invalidateShmPool`.

### Bug 7: Half-Upgraded SHM Sockets Reused as UDS, Unbounded Go Dial Loops, and Post-UDS `SHM_NEGOTIATE` Fallthrough
- **Files**: `lib/src/Octo/Runtime.rs`, `lib/src/Octo/Runtime.go`
- **Root Cause**:
  - Under tight `withTimeout` storms (`Rust -> Go` SHM), `dial_peer_stream` applied the RPC timeout to `negotiate_client_shm`; when `read_frame` timed out right as Go queued its `FLAG_SHM_NEGOTIATE` ack, Rust reused the socket as `PeerConn::Uds(s)` and read the stale ack frame on the next RPC.
  - Symmetrically on Go, `borrowShmRing` and `getPeerWithMode` ran an unbounded 100 x 25ms (2.5s) dial loop ignoring `callTimeoutDuration()`, `getPeerWithMode` ignored `rejected` and could reuse a half-upgraded socket as UDS on transient error, and UDS `CallUdsImpl` did not validate `reply.flags == 0` on `status == 0`.
  - Both Rust (`spawn_conn_handler` / `serve_shm_conn`) and Go (`ServeUdsImpl`) guarded `flags == 7` behind initial-state checks, allowing a late `SHM_NEGOTIATE` frame on an established UDS or SHM connection to fall through to `op_id=0` (`"pong"`).
- **Fix**: Added `enum ShmNegotiate { Accepted, Rejected, Failed(io::Error) }` on Rust and `dialPeerUntil` + 3-tuple `negotiateClientShm` on Go so failed/timed-out SHM negotiation always drops the socket and respects the caller's remaining deadline across dialing, handshake, negotiation, retries, and reads. Added strict `rid == req_id && (status != 0 || flags == 0)` validation on both Rust and Go UDS/SHM clients, and handled `flags == 7` unconditionally (`uds-only`) on established UDS and active SHM connections on both Rust and Go.

### Bug 8: SHM Overflow Files (`shm-*.bin`) Leaked on Timeout/Cancel and Mid-Flight `SIGKILL`
- **Files**: `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**: When a server wrote a `>64 KiB` `FLAG_OVERFLOW_FILE` reply (`shm-*.bin`) concurrently with a client timeout or `SIGKILL`, the ring closed before the receiver read and unlinked the overflow file.
- **Fix**: Added `drainUnreadOverflows()` / `drain_unread_overflows()` scanning both receive (`rTail..rHead`) and send (`wTail..wHead`) ring buffers on `shmRing.release()` (Go) and `ShmRing::drop` (Rust), plus immediate unlink on write abort/closed-ring checks in `writeFrame` / `write_frame`.

### Bug 9: Unhandled Decode Panics Crashed Go/Rust Workers and Rust Dropped `PurustExceptionError` Messages
- **Files**: `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**: Wire decode errors (such as exceeding the depth-64 recursion guard) panicked inside UDS dispatch without a recovery boundary on Go (`dispatchPooledWorker`) and Rust (`serveUdsImpl`), killing the worker process. In addition, the initial Rust `catch_unwind` only downcast `&str` and `String`, missing `Arc<purust_core::PurustExceptionError>` raised by `purust` `Effect.Exception.throw` and wire decoders, replacing real diagnostics with `"rust worker handler panicked"`.
- **Fix**: Wrapped UDS/SHM handler dispatch in `recover()` -> `ReplyErr` (Go) and `std::panic::catch_unwind` -> `extract_panic_message` -> `replyErr` (Rust), downcasting `Arc<purust_core::PurustExceptionError>` and `purust_core::PurustExceptionError` before `&str`/`String` so exact wire decode and exception messages are preserved across all 6 runtimes.

### Bug 10: PHP Streaming Backpressure Deadlock, Missing Stream Timeout, Unhandled `flags=7`, and Go/Rust Stream Retries
- **Files**: `lib/src/Octo/Runtime.php`, `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**:
  - `Runtime.php` `callStreamUdsImpl` never sent `STREAM_CREDIT` (`flags=5`), deadlocking immediately under `OCTO_STREAM_WINDOW=1`, and never set `stream_set_timeout` or checked `stream_get_meta_data($stream)['timed_out']`, ignoring `withTimeout` on streams.
  - `Runtime.php` `octoCallTimeoutMs()` ignored `$GLOBALS['__octo_timeout_ms']`, and `serveUdsImpl` did not intercept `flags === 7` (`SHM_NEGOTIATE`), returning `pong` instead of `(0, 0, 7, 1, "uds-only")`.
  - `Runtime.go` `readFrameTimeout` did not clear `wakeConn.SetReadDeadline(time.Time{})` after waking, and `CallStreamUdsImpl` / `Runtime.rs` `callStreamUdsImpl` lacked pre-first-chunk stale-socket retries and window-aware channel sizing.
- **Fix**: Implemented `STREAM_CREDIT` emission, deadline-bounded connect retry, per-read `stream_set_timeout` + `timed_out` detection with `CANCEL` (`flags=4`) emission, scoped timeout lookup, request-scoped timeout reset, and `flags === 7` -> `uds-only` handling in `Runtime.php`; reset `wakeConn` read deadline after read and added pre-first-chunk retry (strictly before `chunks > 0`) in both `Runtime.go` and `Runtime.rs`.

### Bug 11: JS Global Timeout Leakage, Multi-Hop Async Timeout Loss, Uncaught `EPIPE` Crashes, & Python `req_id` `UnboundLocalError`
- **Files**: `lib/src/Octo.purs`, `lib/src/Octo/Runtime.purs`, `lib/src/Octo/Runtime.js`, `lib/browser-ffi/Octo/Runtime.js`, `lib/browser-ffi/Octo/Runtime.purs`, `lib/src/Octo/Runtime.{go,rs,php,erl,py}`
- **Root Cause**:
  - `Runtime.js` stored `currentTimeoutMs` in a module-global variable rather than `AsyncLocalStorage`, so concurrent incoming RPCs poisoned each other's timeouts and `parRunTwo`'s synchronous `finally` reset `currentTimeoutMs = 0` immediately after the first async call started, dropping timeouts on subsequent sequential hops inside the same `withTimeout` block.
  - `Runtime.js` `serveUdsImpl` did not register `socket.on("error")` or guard `socket.write`, causing uncaught `Error: write EPIPE` worker crashes if a peer closed the socket mid-reply.
  - `Runtime.py` `callUdsImpl` referenced `req_id` in `except TimeoutError` even when `_borrow_peer` timed out before assignment.
- **Fix**: Replaced global timeout state in `Runtime.js` with `timeoutStore = new AsyncLocalStorage()`, added `getTimeoutMs` / `runWithTimeoutMs` across `Octo.purs` and all runtimes, scoped `serveUdsImpl` / `servePublicHttpImpl` / `flags === 6` in `timeoutStore.run(0, ...)`, preserved `AsyncLocalStorage` across callbacks via `AsyncResource.bind`, added `socket.on("error")` + `safeWrite` guards in `Runtime.js`, and initialized `req_id = 0` before `_borrow_peer` in `Runtime.py`.

### Bug 12: Transparent Auto-SHM (`octo-abuf-*.shm`) Files Leaked on Cancelled / Timed-Out RPC Replies
- **Files**: `lib/src/Octo/Runtime.go`, `lib/src/Octo/Runtime.rs`
- **Root Cause**: When a server encoded a `Bytes >= OCTO_SHM_AUTO_BYTES` (default 64 KiB) reply into an `octo-abuf-*.shm` file and the client had already timed out, cancelled, or closed the SHM ring/UDS socket, `ReplyOk`/`send_unary_ok`, `SendStreamChunk`/`send_chunk`, `drainUnreadOverflows`/`drain_unread_overflows`, and the UDS reader goroutine dropped the reply buffer without unlinking the embedded auto-SHM temp file.
- **Fix**: Added `cleanupAutoShmInPayload` (Go) and `cleanup_auto_shm_in_payload` (Rust), invoked only on error, cancellation, dropped reply, or closed-ring drain paths (zero happy-path overhead), validating the `autoShmFlagBit` header and strict `isValidAutoShmPath` before unlinking.

---

## 5. Benchmarking Note

Because this suite was developed and verified alongside concurrent workloads sharing the host CPU, wall-time conclusions are intentionally omitted from this report. A clean, reproducible sequential benchmark script is provided at `bench.sh` (using `grep -m 16` to avoid `SIGPIPE` exit 141 under `set -euo pipefail`):

```bash
OCTOPURS_HTDOCS=/Users/0x1/Documents/htdocs ./bench.sh
```

It pre-builds release artifacts outside the timing loop, runs `N=5` sequential iterations of `tests/wire-fuzz-suite` and `tests/chaos-suite` across `OCTO_TRANSPORT=shm` vs `OCTO_TRANSPORT=uds` and `OCTO_STREAM_WINDOW=1` vs `64`, verifies 0 leaked sockets/`.shm` files on every iteration, and prints exact SHM 64 KiB boundary trace lines.
