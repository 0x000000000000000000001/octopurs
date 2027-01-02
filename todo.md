# `octopurs` Roadmap (v0.5: `@Server`, Fire-and-Forget, Real-Time Push & SSE/WS Channels)

*Previous milestones (v0.1 through v0.4, 22 end-to-end test suites) are complete.*

## 1. Abstract `@Server` runtime tag
- [x] Add `data Server` and `class IsServerRuntime` to `lib/src/Octo.purs` with full `CanCall` placement rules (`Browser -> Server`, `Server <-> Go/Rust/JS/PHP/Server`, rejecting `Server -> Browser` and `Server -> WGSL`).
- [x] Add `server = "go" | "rust" | "js"` in `octopurs.toml` and `--server <go|rust|js>` CLI flag (validated against the public gateway whitelist), plus `target = "server"` / `runMain @Server`.
- [x] Resolve `Octo.Server` in `Octo.Split` so `Browser -> @Server` targets the configured gateway and same-target calls inside `On Server` become zero-IPC in-process calls.

## 2. Server-to-server fire-and-forget (`callAndForget`)
- [x] Add `callAndForget @Target :: On to Unit -> On from Unit` (server -> server) using wire flag `FLAG_FORGET = 6` across Go, Rust, JS, and PHP runtimes.
- [x] Optimize same-target `callAndForget` to in-process execution (zero IPC).

## 3. Server-to-browser real-time push (`callAndForgetFor`) & typed pub-sub (`Channel` + `subscribe` / `push`)
- [x] Add `Audience` (`User`, `Topic`, `Client`, `All`), `callAndForgetFor :: Audience -> On Browser Unit -> On from Unit`, `Channel a`, `subscribe`, `push`, and server-side `bindClientUser` / `joinClientTopic` / `leaveClientTopic` (using `HttpContext.clientId`).
- [x] Add built-in **WebSocket (`/_octo/ws`) + Server-Sent Events (`GET /_octo/events`)** push hub in Go, JS, and Rust public gateways, plus an internal UDS push relay (`OCTO_PUSH_LISTEN` / `OCTO_PUSH_ADDR`) so `@Rust`, `@PHP`, `@JS`, and `@Go` workers can push directly to browsers.
- [x] Add `Octo.Split` lifting for `callAndForgetFor` (synthesizing codecs and registering Browser push handlers in `Octo.Gen.BrowserMain` while keeping Browser FFI out of server slices) and codec synthesis for `Channel` `push` / `subscribe`.
- [x] Support both binary WebSocket and SSE (`EventSource` / streaming `fetch`) transports with automatic reconnect in `lib/browser-ffi/Octo/Runtime.js`.

## 4. End-to-end tests, examples & documentation
- [x] Add Test 23 (`@Server` across `go`/`rust`/`js` + negative `server = "php"` rejection) and Test 24 (`callAndForget` server -> server, `callAndForgetFor` from gateway & downstream Rust/PHP workers, `Channel` `subscribe` / `push` over both **WebSocket** and **SSE**, and `bindClientUser` / `joinClientTopic` isolation).
- [x] Update `examples/fullstack-browser`, `README.md`, and `docs/architecture.md` (including clarifying `On t` as an effectful async monad bridged via `Octo.Aff`, `@Server`, and built-in WS/SSE push).
- [x] Verify all 24 end-to-end test suites pass (`make test`) and push to `main`.

---

# `octopurs` Roadmap (v0.6: Turnkey Installability, `Try it` UX & Real CI/Release Pipelines)

## 1. Pure POSIX `install.sh` & `octopurs init --targets`
- [x] Rewrite `install.sh` in pure POSIX `sh` (`sh -n install.sh` clean, zero bashisms), supporting `OCTOPURS_INSTALL_DIR` (`--dir`), `OCTOPURS_PREFIX` (`--prefix`), safe in-place replacement (never `rm -rf "$PWD"`), SHA-256 verification, and `~/.local/bin/octopurs` symlink on default global installs.
- [x] Support `octopurs init [dir] --targets <csv>` so users without all 4 system runtimes can scaffold a subset (e.g. `--targets go,js`).
- [x] Add crisp `## Try it and delete it (no global install)` and `## Install` sections near the top of `README.md`.

## 2. Real CI & Release workflows (zero dead `OCTOPURS_TOOLCHAIN_READY` gate)
- [x] Add `scripts/ci-bootstrap-toolchain.sh` to fast-bootstrap `gopurs`, `purust`, `purjs`, and `phpurs` from their official GitHub Releases (native + portable `.tgz`), shallow-clone `mu` + FFI stdlibs, fetch the 24 pure PureScript Registry packages, and optionally build `purwgsl.js`.
- [x] Upgrade `.github/workflows/ci.yml` to run static checks (`assets/*.svg` XML, `sh -n install.sh`, `bash -n` on all scripts & `examples/*/test.sh`, zero em-dashes), bootstrap the toolchain, run `make build`, `make test`, `examples/*/test.sh`, and smoke-test the exact `Try it and delete it` install flow in `/tmp` with `OCTOPURS_HTDOCS=/nonexistent`.
- [x] Upgrade `.github/workflows/release.yml` to build, smoke-test, checksum (`.sha256`), and publish multi-platform release bundles on `v*` tags without any manual repo-variable gate.

---

# `octopurs` Roadmap (v0.5.0 Production Maturity & Full 2x2 Strangler Fig Suite)

## 1. Complete standard PureScript wire type coverage
- [x] Add `Octo.CodecGen` + `Octo.Wire` support for `Data.Map.Internal.Map k v` (with automatic `Ord` dictionary synthesis across primitives, `newtype`s, parametric instances, and user ADTs, bridging Go native `Map` <-> Rust/PHP/JS AVL trees), `Data.Set.Set a`, `Foreign.Object.Object a`, `NonEmptyArray a`, `DateTime` / `Date` / `Time` / `Instant`, closed `Data.Variant.Variant row`, `Data.UUID.UUID`, `JS.BigInt.BigInt`, and generic/polymorphic/phantom `newtype`s.
- [x] Use upstream `ordered-collections-3.2.0` in JS/Browser stdlib CoreFn cache and bundle the 7 extended FFI stdlib packages in `scripts/package-release.sh` & `scripts/ci-bootstrap-toolchain.sh`.
- [x] Add Test 25 verifying round-trip mutations of all 12 extended wire types across `Go -> Rust -> PHP -> JS -> Go`.

## 2. Continuous-operation resilience
- [x] Harden UDS client pools/sockets across Go, Rust, JS, and PHP to evict stale peer connections and retry transient dial/handshake failures cleanly when the supervisor restarts a crashed worker.
- [x] Evict dead WS/SSE sinks and clean up per-client `user`/`topic` bindings on abrupt browser disconnects across Go, Rust, and JS gateways.
- [x] Add Test 26 verifying transparent UDS crash-reconnect after `SIGKILL` on JS, PHP, and Rust workers (covering all 4 client runtimes Go/Rust/PHP/JS) plus a 60-connection abrupt WS/SSE disconnect storm.

## 3. Multi-replica real-time push Pub/Sub bridge
- [x] Implement pure-stdlib Redis RESP2 Pub/Sub bridge (`OCTO_PUSH_BROKER=redis://[:pass@]host:port[/channel]` + `push_broker` in `octopurs.toml` / `build-manifest.json`) in Go, Rust, and JS gateways with `AUTH`, 16-hex `originReplicaId` loop prevention, and auto-reconnect.
- [x] Add Test 27 running 3 heterogeneous replicas (`Go` + `Rust` + `JS`) concurrently against an authenticated RESP2 broker, verifying `callAndForgetFor` and downstream PHP UDS-relayed `Channel` `push` delivery over WS & SSE with zero duplicates and strict Audience isolation.

## 4. Full 2x2 Strangler Fig examples & README vision
- [x] Add runnable `examples/ffi-migration/a1-inside-out/` (A1), `examples/ffi-migration/step-3-polyglot-rust-go/` (permanent polyglot end-state), and `examples/strangler-migration/b1-inside-out/` (B1 via `phpurs`), verifying strict byte-for-byte parity across all 10 stages.
- [x] Bring the full PureScript philosophical & strategic vision (Beauvais Cathedral / Gabriel / Act II / camera-race / AI & human iteration speed / native-rewrite IPC bridge callout) into `README.md`.
- [x] Push `main`, confirm green GitHub Actions CI on `ubuntu-latest` and `macos-latest`, cut tag `v0.5.0`, and verify `.github/workflows/release.yml` publishes live GitHub Release assets.

---

# `octopurs` Roadmap (v0.6: Compile Speed, `Octo.Aff.fromAff`, & Hybrid `shm-ring` Transport)

## 1. Competitive Multi-Tier Compile Speed & `polypurs` Benchmarks
- [x] Eliminate O(D^2) worklists and boxed `Set (Array String)` comparisons in `Octo.Split`, add module-level fast-path slicing, scoped parallel `sliceForTarget`, per-module `Octo` endpoint early-cutoff, per-slice `trimmedModKeys`, parallel JSON emit, and deferred cold slice hashing.
- [x] Measure reproducible `Focus on b8x` (4 runtimes: JS + Go + Rust + PHP across 2,711 modules) and 8-project multi-tier compilation benchmarks in `polypurs` (`README.md` + Neon DSO SVG charts).

## 2. Native Target `Aff` Execution (`Octo.Aff.fromAff`)
- [x] Add `Octo.Aff.fromAff :: forall t a. Aff a -> On t a` with per-target `*-aff` stdlib CoreFn caching (`purust-aff`, `gopurs-aff`, `phpurs-aff`, upstream JS `Aff.js`) and Test 28 (`Control.Parallel.parTraverse` on Rust `AffPool`, concurrent UDS, error propagation, `OctoWireError`).

## 3. Hybrid POSIX `mmap` SHM Ring Buffer Transport (`Go <-> Rust`)
- [x] Implement portable zero-CGO / zero-crate POSIX `mmap` lock-free ring buffer (`shm-ring`) in `lib/src/Octo/Runtime.go` and `lib/src/Octo/Runtime.rs` with `OCTO_TRANSPORT=auto|shm|uds`, UDS control-frame negotiation (`flags=7`), immediate unlink-after-map, overflow fallback for > 64 KiB payloads, and Dekker-safe adaptive spin (~40 us) + UDS wake-byte sleep (0% idle CPU).
- [x] Eliminate per-request OS `thread::spawn` in `Runtime.rs` `serveUdsImpl` (via `ReplySink`) and per-call `runtime.Stack()` / env-lookup overhead in `Runtime.go` (benefiting both UDS and `shm-ring`).
- [x] Add Test 29 verifying Go -> Rust and Rust -> Go over `shm-ring` (confirming `[shm]` active, `par2`/`parAll` multiplexing, > 64 KiB UDS fallback & overflow file, `withTimeout`/cancel, error propagation, `SIGKILL` crash-reconnect, 0 leaked `.shm` files, and `OCTO_TRANSPORT=uds` parity).
- [x] Run empirical 10,000-call warm-burst latency benchmark (3-round median: Go -> Rust `1.79 us` p50 / `4.10 us` p99 vs `17.15 us` UDS; Rust -> Go `4.21 us` p50 / `8.67 us` p99 vs `14.08 us` UDS; `< 0.02%` CPU over a 2 s idle sleep).
- [x] Update `README.md` (comparison table with measured `shm-ring` latency + `🟢 / 🟡`, fast Go/JS compile + Rust hot-path highlight) and `docs/architecture.md`, verify `make test` + zero em-dashes, and push to `main`.

## 4. Unified Backend CLI & IR Contract
- [x] Measure `corefn.json` write (`octopurs` `emit+hash`) and read/decode (`gopurs`, `purust`, `purjs`, `phpurs`) overhead empirically on both small (`examples/invoice-pipeline`) and large (1,293-module slice) projects.
- [x] Author [`docs/backend-contract.md`](docs/backend-contract.md) defining the uniform `--from-corefn` / `--output` / `--main` / `--dev` / `--release` / `-o` / `--profile-build` CLI contract, optional `corefn.pack` v1 binary IR spec, and per-backend alignment checklists, linked from [`docs/architecture.md`](docs/architecture.md).

## 5. First-Class `@Erlang` (BEAM / OTP) Target (`purescript-backend-erl`)
- [x] Export `Erlang` target tag, `IsServerRuntime Erlang`, and `CanCall` instances in `lib/src/Octo.purs`.
- [x] Implement `lib/src/Octo/Runtime.erl` (`octo_runtime@foreign`) with native UDS (`{local, Path}`) + TCP framing, concurrent BEAM process handlers (`spawn_monitor`), `Octo.Bytes` = `binary()`, `parRunTwo`, `withTimeout`/`isCancelled`, `Octo.Resource` shutdown hooks (silent `erl_signal_server` swap), `callStream` credit flow control, `callAndForget`, error propagation, and auto-reconnect.
- [x] Wire `TargetErl` (`erlang`/`erl`) into `Target.purs`, `Split.purs`, `Pipeline.purs`, and `Host.go` (`purs-backend-erl --from-corefn`, `purerl` stdlib CoreFn cache via `DiscoverPurerlGlobs` + `eraseTypeLamMod`, 0 ms slice early cutoff, `erl -noshell` supervision, `octopurs doctor`, and `.octopurs/dist` `erlang-ebin/` staging).
- [x] Add Test 30 verifying `Go -> Erlang -> Rust` direct mesh, `target = "erlang"` entrypoint, native `.erl` FFI (OTP `crypto`/ETS), `Bytes`, `par2`, `Octo.Resource`, `callStream`, `withTimeout`/error recovery, 0 ms early cutoff, `.octopurs/dist` staging, zero build/start when unused, and `Browser -> @Erlang` rejection.
- [x] Update `README.md` (adding a **Supported targets** table crediting [`purescript-backend-erl`](https://github.com/id3as/purescript-backend-erl) by id3as and linking `docs/backend-contract.md`), `docs/architecture.md`, and `todo.md`, verify `make build` + `make test` + zero em-dashes, and push to `main`.

## 6. First-Class `@Python` (Python 3.12+ / `pypurs`) Target
- [x] Export `Python` target tag, `IsServerRuntime Python`, and `CanCall` instances in `lib/src/Octo.purs`.
- [x] Implement `lib/src/Octo/Runtime.py` (`# pypurs: raw`, pure Python 3.12+ stdlib) with framed UDS/TCP client/server, persistent socket pool, `Octo.Bytes` = native `bytes`, `Octo.Shm` (`mmap`), `parRunTwo`, `withTimeout`/`isCancelled`, `Octo.Resource` shutdown hooks (`SIGTERM`/`SIGINT`), `callStream` credit flow control, `callAndForget`, and `browserPushImpl` relay.
- [x] Wire `TargetPython` (`python`/`py`/`pypurs`) into `Target.purs`, `Pipeline.purs`, `Host.purs`, and `Host.go` (`pypurs --from-corefn --bundle-only`, `pypurs-*` & `pypurs-aff` stdlib CoreFn cache, `ResolvePythonBin` auto-detecting `OCTO_PYTHON` / `.venv` / Python 3.12+, `pyproject.toml`/`uv.lock` tracking, 0 ms slice early cutoff, `octopurs doctor`, and `.octopurs/dist` `octo-python.py` staging).
- [x] Add Test 31 verifying `Go -> Python -> Rust` direct mesh, `target = "python"` entrypoint, idiomatic `.py` FFI (`hashlib`, `statistics`, `sys`), `Bytes`, `par2`, `Octo.Resource`, `callStream`, `withTimeout`/error recovery, 0 ms early cutoff, `.octopurs/dist` staging, zero build/start when unused, and `Browser -> @Python` rejection.
- [x] Update `README.md`, `docs/architecture.md`, `docs/backend-contract.md`, and `todo.md`, verify `make build` + `make test` (all 31 suites) + zero em-dashes, and push to `main`.

## 7. v0.6.0 Release Packaging, Showcase Examples & CI
- [x] Sync `.octopurs/slice-hashes/<target>.sha256` on fast-path builds (`Pipeline.purs` + Test 11 regression) so subsequent full-path `Octo.Split` edits keep 0 ms slice cache hits on previously edited FFI targets.
- [x] Add runnable showcase examples `examples/python-rust-ml` (`Go -> Python -> Rust`, warm `Octo.Resource`, `par2`) and `examples/erlang-rust-beam` (`Go -> Erlang -> Rust`, OTP `crypto` + warm ETS, NIF-free UDS) and list them in `README.md`.
- [x] Bundle `pypurs` (+ all 25 `pypurs-*` stdlib packages) and `purust-aff` / `phpurs-aff` in `scripts/package-release.sh` and `scripts/ci-bootstrap-toolchain.sh` (with pinned reproducible `MU_REF`), and enable Python 3.13 + `python-rust-ml` + `--targets go,python,rust` standalone smoke tests in `.github/workflows/ci.yml` and `.github/workflows/release.yml`.
- [x] Bump version metadata to `0.6.0` (`src/Main.purs`, `Formula/octopurs.rb`, `scripts/package-release.sh`, `install.sh`, `README.md`), verify local `make build`, `make test`, standalone bundle Try-it smoke test, green GitHub Actions CI, and publish tag `v0.6.0`.

---

# `octopurs` Roadmap (v0.7: Transparent Auto-SHM `Bytes`, Backend `--daemon` + `corefn.pack`, & End-to-End Prod Observability)

## 1. Transparent Zero-Copy `mmap` Auto-Upgrade for Large `Bytes` / `Uint8Array` (> 64 KiB)
- [x] Extend `Octo.Wire` / `Octo.Runtime` across all 6 server runtimes (`Go`, `Rust`, `Python`, `JS`, `PHP`, `Erlang`) with backwards-compatible high-bit (`0x80000000`) auto-SHM framing for `Bytes` and `ArrayBuffer` payloads `>= OCTO_SHM_AUTO_BYTES` (default `65536`, `0` disables).
- [x] Use true POSIX `mmap` in `Runtime.go` (`syscall.Mmap`), `Runtime.rs` (`mmap`/`munmap`), and `Runtime.py` (`mmap.mmap` + `memoryview` on Linux, fast unified page-cache read on macOS avoiding APFS `mmap` flush overhead), plus safe path-validated read + immediate `unlink` in `Runtime.js`, `Runtime.php`, and `Runtime.erl` (and orphan `octo-abuf-*.shm` cleanup on supervisor shutdown in `Host.go`).
- [x] Gate auto-SHM strictly to local `unix://` / `shm-ring` IPC via `pushAutoShmForTarget` / `popAutoShm`, keeping Browser HTTP/WS/SSE responses, Browser pushes, embedded `--lib` dispatch, and remote `tcp://` hops strictly inline with zero overhead on small payloads (`< 64 KiB`).
- [x] Add Test 33 verifying transparent 1 MiB `Bytes` (direct + nested in records/ADTs) across `Go -> Rust -> Python -> JS -> PHP`, tiny UDS wire frame size, zero leaked `.shm` files, `OCTO_SHM_AUTO_BYTES=0` fallback, and inline preservation over Browser HTTP, plus an empirical 1-4 MiB latency benchmark (~2.2-2.6x speedup on `Go <-> Rust` and `Go <-> Python`).

## 2. Backend `--daemon` Integration & Binary `corefn.pack` v1 IR
- [x] Empirically benchmark `--from-corefn --daemon` across all 5 first-party backends (`gopurs`, `purust`, `purjs`, `phpurs`, `pypurs`) on real `octopurs` slices.
- [x] Wire backend `--daemon` support (`--daemon` / `--no-daemon` CLI flags, `daemon = true` in `octopurs.toml`, `OCTO_BACKEND_DAEMON=1`, `octopurs daemon <status|stop>`, cached `--help` capability probing, and auto-enabled in `octopurs dev --watch` with isolated per-session daemon sockets and clean shutdown).
- [x] Implement canonical `corefn.pack` v1 (`CFPK` header, SHA-256 module directory, compact binary module bodies, shared string table) encoder, directory reader, and decoder in `src/Octo/Compiler/CoreFnPack.purs` (matching `docs/backend-contract.md`), emit `<corefn-dir>/corefn.pack` via `--corefn-pack` / `corefn_pack = true`, and add `octopurs pack-check` lossless round-trip verification.
- [x] Add Test 34 verifying `--daemon` builds, `octopurs daemon status|stop`, incremental daemon rebuilds, and lossless `corefn.pack` v1 (`CFPK`) binary encode/decode parity.

## 3. End-to-End Observability (W3C `traceparent` + Complete `/metrics`) & Generalized Worker Recycling
- [x] Add `traceparent :: String` and `tracestate :: String` to `HttpContext` across `Octo.purs`, `Octo.Runtime.purs`, `browser-ffi/Octo/Runtime.js`, and all 6 server runtimes (`Go`, `Rust`, `JS`, `PHP`, `Python`, `Erlang`).
- [x] Parse/generate W3C `traceparent` (`00-<32hex>-<16hex>-01`) on HTTP/WS/SSE gateways (preserving `X-Octo-Trace-Id` backwards compatibility), echo `traceparent` on responses, create fresh 16-hex child `span-id` per cross-runtime IPC hop, propagate via frame flag bit `0x40` (`FLAG_TRACE_CTX`) across UDS, TCP, and `shm-ring`, and include `trace=` / `span=` in `--trace` logs.
- [x] Complete Prometheus `/metrics` coverage: add UDP RPC telemetry to `Runtime.erl` and streaming/forget paths across all 6 runtimes, add sub-ms histogram buckets (`0.0001`, `0.0005`), and expose `octopurs_worker_rss_bytes{target,slot}` and `octopurs_worker_recycles_total{target}` in `Host.go`.
- [x] Generalize worker pools & recycling (`python_pool_size`, `python_max_requests`, `python_max_memory_mb`, `js_pool_size`, `js_max_requests`, `js_max_memory_mb`, `php_max_memory_mb`) across `Pipeline.purs`, `Host.purs`, `Host.go` (including streaming/forget/trace support in `poolProxy` and graceful exit-0 recycle tracking), `Runtime.py`, `Runtime.js`, and `Runtime.php`.
- [x] Add Test 35 verifying end-to-end W3C `traceparent` propagation (`Browser/HTTP -> Go -> PHP -> Python -> JS -> Rust`), Prometheus `/metrics` (`octopurs_rpc_duration_seconds_bucket`, `octopurs_worker_rss_bytes`, `octopurs_worker_recycles_total`), and Python + Node.js worker pool recycling via `max_requests` and `max_memory_mb` with zero dropped requests.

## 4. Docs, Static Checks & Validation
- [x] Update `README.md`, `docs/architecture.md`, and `docs/backend-contract.md` (zero em-dashes).
- [x] Run `make build`, full `make test` (all 35 suites), and static checks, then commit and push to `origin/main`.
- [x] Bump version metadata to `0.7.0`, verify green CI with `purust v1.3.0` (including full Test 32 `--lib` suite), and publish GitHub Release `v0.7.0`.

---

# `octopurs` Roadmap (v0.8: Multi-Entrypoint Workspaces, Graceful Shutdown Drain, Custom Manifests & `--single-target`)

- [x] Add multi-entrypoint workspace support (`[entries]` table in `octopurs.toml`, `--entry <name>`, `--all-entries` sharing one `mu` pass with exact per-entry reachability filtering, `--build-dir <path>`, and digest-verified shared `.octopurs/mu-out` cache soundness).
- [x] Add configurable graceful shutdown drain (`shutdown_grace_ms`, `OCTO_SHUTDOWN_GRACE_MS`, `--shutdown-grace-ms`; default `5000` ms) switching `/healthz` to `503` immediately on `SIGTERM` while keeping downstream workers and pool proxies alive until the orchestrator exits cleanly, then stopping workers in reverse topological order.
- [x] Support configurable manifest & dependency paths in `octopurs.toml` (`go_mod`, `cargo_toml`, `package_json`, `node_modules`, `composer_json`, `php_autoload`, `rebar_config`, `pyproject_toml`, `requirements_txt`) with automatic sibling lockfile discovery and `NODE_PATH` propagation across `run`, `serve`, `dev`, `--cli`, and `dist`.
- [x] Add `--single-target <go|rust|js|php|python|erlang>` (`single_target` / `OCTO_SINGLE_TARGET`) collapse mode bypassing `Octo.Split` lifting so all `call`, `callAff`, `callAndForget`, and `callStream` sites execute in-process with zero IPC and zero external workers.
- [x] Add Test 36 and Test 37 in `tests/run-tests.sh`, update `README.md` and `docs/architecture.md`, and verify green CI across `ubuntu-latest` and `macos-latest`.

---

# `octopurs` Roadmap (Purlog Multi-Tier Program Analyses)

- [x] Integrate [`purlog`](https://github.com/0x000000000000000000001/purlog) (100 % pure PureScript, zero-FFI SoA semi-naive Datalog) into `Makefile` (`PURLOG_DIR`) and `scripts/ci-bootstrap-toolchain.sh` (`PURLOG_REF` pinned to `v0.1.0`), adding `src/Octo/Compiler/PurlogAnalysis.purs`.
- [x] **Deep capture narrowing (`> level 1`):** generalize `FieldCapture` in `Octo.Split` from single-field to multi-segment accessor paths (`cfg.db.host`, `cfg.meta.region.code`) with prefix subsumption, allowing nested record projections to cross boundaries cleanly even when sibling fields hold unserializable values (`Effect`, closures).
- [x] **Polymorphic `forall t. On t a` target propagation:** compute context-sensitive caller target reachability (`reaches_from_target(Decl, CallerTarget)`) via `Purlog`, enabling exact same-target 0-IPC collapse, exact `PUBLIC` gateway classification and call-graph edges, and dual-caller dispatch (`publicDispatch` + `dispatch`).
- [x] **Strangler Fig migration planner (`octopurs migrate --to <target> [--top N] [--json]`):** compute transitive FFI blockers (`blocked_by(Decl, LeafFfi)`) via `Purlog`, rank leaf FFI blockers by unlocked declarations/modules, and suggest minimal wire-serializable `call @Target` cuts using `Octo.CodecGen.validateWireType`.
- [x] **Interprocedural distributed lint (`octopurs lint [--strict] [--json]` + `octopurs inspect` hints):** detect sequential and recursive N+1 RPC patterns (`[OctoNPlusOneRpc]`, `[OctoRpcFanout]`), `Browser <-> @Server` untrusted dataflow into sensitive FFI sinks (`[OctoUntrustedFlow]`) and `Audience.All` broadcasts (`[OctoPublicBroadcastTaint]`), and server-only FFI leaks inside `@Browser` slices (`[OctoBrowserLeak]`).
- [x] Add end-to-end Test 43 covering all 4 pillars (`43a` deep capture narrowing, `43b` polymorphic `On t` 0-IPC & `PUBLIC` gateway, `43c` `octopurs migrate`, `43d` `octopurs lint --strict --json`).

---

# `octopurs` Roadmap (First-Class `@Java` / JVM & `@DotNet` / C# + F# Targets)

- [x] Export `Java` and `DotNet` target tags, `IsServerRuntime Java` / `IsServerRuntime DotNet`, and full `CanCall` placement rules in `lib/src/Octo.purs`.
- [x] Add standalone zero-leak `lib/src/Octo/Runtime.java` (`package ffi.Octo; public final class Runtime`, JDK 21+ Virtual Threads with JDK 17 fallback) and `lib/src/Octo/Runtime.cs` (`namespace Octo.Runtime; public static class FFI`, async `Task` pool + per-request `CancellationToken`) matching canonical `lib/src/Octo/Runtime.purs`, with auto-SHM, W3C `traceparent`, `OCTO_METRICS_UDP` telemetry, `callStream` credits, `callAndForget`, and `OCTO_TRACE=1` logging.
- [x] Wire `TargetJava` (`java`/`jvm`/`javapurs`) and `TargetDotNet` (`dotnet`/`csharp`/`cs`/`fsharp`/`fs`/`sharpurs`) across `Target.purs`, `PurlogAnalysis.purs`, `Pipeline.purs`, `Main.purs`, and `Host.go` (dynamic `javapurs-*` and `sharpurs-*` overlays + `*-aff` support, both `.cs` AND `.fs` FFI discovery/hashing/watching, `java_classpath` and `sharp.packages.props` tracking, `java -jar` and `dotnet <dll>` supervision, `octopurs doctor`, `octopurs init --targets`, `--single-target java|dotnet`, 0 ms early cutoff, and `.octopurs/dist` staging).
- [x] Update `scripts/ci-bootstrap-toolchain.sh` and `scripts/package-release.sh` with optional release download/bundling for `javapurs` and `sharpurs` (zero CI breakage before first GitHub releases are published).
- [x] Add runnable showcase examples `examples/java-rust-jvm/` (`Go -> Java -> Rust` with `.java` FFI and Virtual Threads) and `examples/dotnet-rust-enterprise/` (`Go -> DotNet -> Rust` combining both `.cs` and `.fs` FFI in one `@DotNet` worker).
- [x] Add Test 46 (`@Java`) and Test 47 (`@DotNet`) in `tests/run-tests.sh` covering multi-hop meshes, standalone entrypoints, `--single-target`, `.java`/`.cs`/`.fs` FFI, `Bytes`, `par2`, `Octo.Resource`, `callStream`, `callAndForget`, `withTimeout`/error recovery, `Octo.Aff.fromAff`, 0 ms early cutoff, `.octopurs/dist` staging, and compile-time `Browser` placement rejection.
- [x] Synchronize `README.md`, `docs/architecture.md`, `docs/backend-contract.md`, `docs/migration-guide.md`, and `todo.md` with empirical UDS latencies and zero em-dashes.

---

# `octopurs` Roadmap (First-Class `@Ruby` / `puruby` Target: 8 Arms Complete)

- [x] Export `Ruby` target tag, `IsServerRuntime Ruby`, and full `CanCall` placement rules in `lib/src/Octo.purs`.
- [x] Implement standalone zero-leak `lib/src/Octo/Runtime.rb` (`# frozen_string_literal: true`, `ruby -cw` clean with zero warnings) matching canonical `lib/src/Octo/Runtime.purs` with UDS/TCP v1 framing, warm demand-grown worker thread pool (~24 us p50 warm UDS on Ruby 4.1.0 + YJIT), `Thread.main[:rb_event_loop]` bridge for `Octo.Aff.fromAff`, auto-SHM, W3C `traceparent`, `OCTO_METRICS_UDP` telemetry, `callStream` credits, `callAndForget`, `OCTO_TRACE=1`, and worker recycling (`OCTO_MAX_REQUESTS`/`OCTO_MAX_MEMORY_MB`).
- [x] Wire `TargetRuby` (`ruby`/`rb`/`puruby`/`rails`) across `Target.purs`, `PurlogAnalysis.purs`, `Pipeline.purs`, `Main.purs`, `Host.purs`, and `Host.go` (dynamic `puruby-*` & `puruby-aff` overlays, `.rb` FFI discovery/hashing/watching, automatic `ruby --yjit` detection, optional `Gemfile`/`BUNDLE_GEMFILE` support, `octopurs doctor`, `octopurs init --targets`, `--single-target ruby`, `emit-docker`, daemon mode, 0 ms early cutoff, and `.octopurs/dist` `runtimes/octo-ruby.bundle.rb` staging).
- [x] Update `scripts/ci-bootstrap-toolchain.sh`, `scripts/package-release.sh`, and `Formula/octopurs.rb` with optional `puruby` release download/bundling and `puruby-*` overlays.
- [x] Add runnable showcase example `examples/ruby-rust-yjit/` (`Go -> Ruby -> Rust` with `.rb` FFI `BigDecimal`/`Digest::SHA256`/`RubyVM::YJIT`, warm `Octo.Resource`, and `par2`).
- [x] Add Test 48 (`@Ruby`) in `tests/run-tests.sh` covering multi-hop meshes, standalone Ruby entrypoint, `--single-target ruby`, `.rb` FFI, `Bytes`, `par2`, `Octo.Resource`, `callStream`, `callAndForget`, `withTimeout`/error recovery, `Octo.Aff.fromAff`, 0 ms early cutoff, `.octopurs/dist` staging, and compile-time `Browser` placement rejection.
- [x] Synchronize `README.md`, `docs/architecture.md`, `docs/backend-contract.md`, `docs/migration-guide.md`, and `todo.md` with empirical `Go -> @Ruby` UDS latency and zero em-dashes.

