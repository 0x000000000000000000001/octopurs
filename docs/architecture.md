# `octopurs` Architecture

This document covers the internal compiler pipeline, binary wire protocol, browser security boundary, and deployment model behind `octopurs`.

## 1. Compilation pipeline

`octopurs` compiles itself into a native binary embedding `mu` in memory.

![Four-step octopurs compilation and supervision pipeline](../assets/pipeline-how-it-works.svg?v=4dd0b10e)

1. **Embedded `mu` (single in-memory type-check)**: discovers local Spago dependencies (`spago.yaml`, `.spago/p` including git `extraPackages` at `.spago/p/<pkg>/<commit>/src`), merges optional `extra_sources` globs, applies entry-point reachability pruning (`PruneFilter`), auto-includes `Octo.Aff` when `Effect.Aff` is imported, and produces typed CoreFn (`Mu.CoreFn.Module`).
2. **`Octo.Split` + `Octo.CodecGen` (before backend optimization)**:
   - Detects `call @Target`, `callAff @Target`, `callStream @Target`, `callAndForget @Target`, `callAndForgetFor`, and `Channel` `push` / `subscribe` (including nested meshes such as `Go -> PHP -> Rust` and abstract `@Server` resolution via `server = "go" | "rust" | "js"`).
   - Validates call direction directly during type-checking via `CanCall from to` (`Prim.TypeError.Fail` with `OctoPlacementError`) and enforces defense-in-depth in `Octo.Split`, separating public endpoints (`Browser -> @Server` or `Browser -> Go/Rust/JS`, controlled by the `canServePublicGateway` whitelist) from internal IPC endpoints and browser push actions (`Octo.Gen.BrowserMain`).
   - Computes free local variables with deep multi-level field-projection narrowing (`cfg.db.host`, `cfg.meta.region.code`) and prefix subsumption, propagates context-sensitive caller targets across polymorphic `forall t. On t a` helpers via [`purlog`](https://github.com/0x000000000000000000001/purlog) (`Octo.Compiler.PurlogAnalysis`), and runs interprocedural N+1 RPC / `Browser <-> @Server` taint / `@Browser` FFI-leak checks (`octopurs lint`, surfaced in `octopurs inspect`) alongside Strangler Fig FFI blocker & serializable cut planning (`octopurs migrate --to <target>`).
   - Validates wire serializability (`OctoWireError` on closures, `On`, `Effect`, or opaque foreign types) and synthesizes top-level binary codecs in `Octo.Gen.Codecs`.
   - Lambda-lifts endpoints into `Octo.Gen.Worker<Target>` (reserving `op_id = 0` for `ping`), slices each target at declaration granularity (including transitive modules imported from sibling JS FFI files and filtered `reExports`) so foreign FFI never leaks across runtimes, and computes the call graph, topological start order, and SHA-256 `schema_hash`.
3. **Per-target slice cache + parallel backend builds**:
   - Stages project `go.mod` / `go.sum` into `corefn/go/`, passes `--cargo-toml` to `purust`, passes `--autoload-path` to `phpurs` when `vendor/autoload.php` is present (staging `vendor/` into `.octopurs/dist/` with relocatable paths), propagates `NODE_PATH` from configured `node_modules`, supports `--classpath` (`java_classpath`) for `javapurs`, `sharp.packages.props` (`sharp_packages_props`) for `sharpurs`, and optional `Gemfile` / `BUNDLE_GEMFILE` (`gemfile`) for `puruby`, and supports both bundled (`js_mode = "bundle"`) and modular ESM (`js_mode = "modular"` with `octo-entry.mjs`) Node.js outputs. Manifest locations can be configured in `octopurs.toml` (`go_mod`, `cargo_toml`, `package_json`, `node_modules`, `composer_json`, `php_autoload`, `rebar_config`, `pyproject_toml`, `requirements_txt`, `java_classpath`, `sharp_packages_props`, `gemfile`) with automatic sibling lockfile discovery.
   - Supports multi-entrypoint workspaces via `[entries]` (`--entry <name>`, `--all-entries` sharing one `mu` pass with exact per-entry reachability filtering and digest-checked shared `.octopurs/mu-out` soundness, or explicit `--build-dir <path>`) and single-target collapse (`--single-target <go|rust|js|php|python|erlang|java|dotnet|ruby>` / `single_target` / `OCTO_SINGLE_TARGET`) that skips `Octo.Split` lifting so all `call`, `callAff`, `callAndForget`, and `callStream` sites execute in-process (0 IPC, 0 workers).
   - Hashes each target's emitted `corefn.json`, referenced native FFI files (`.go`/`.rs`/`.js`/`.php`/`.erl`/`.py`/`.java`/`.cs`/`.fs`/`.rb`), and manifests (`go.mod`, `Cargo.toml`, `package.json`, `composer.json`, `pyproject.toml`, `sharp.packages.props`, `java_classpath`, `Gemfile`), skipping unchanged slices (`slice cache hit: <target> (0ms)`).
   - Compiles only active targets in parallel (`gopurs`, `purust`, `purjs`, `phpurs`, `purs-backend-erl`, `pypurs`, `javapurs`, `sharpurs`, `puruby`, `purwgsl`).
4. **Local supervisor + direct peer mesh**:
   - Starts workers in dependency order (native binaries for Go/Rust, `node` for JS, `php` pools, `erl -noshell` for Erlang, `python3` for Python, `java -jar` with JDK 21+ Virtual Threads for Java, `dotnet` for .NET C#/F#, `ruby --yjit` with automatic YJIT detection for Ruby), verifies active `op_id = 0` `ping` -> `pong`, runs multi-process worker pools for PHP, Python, Ruby, and Node.js (`*_pool_size > 1`, `*_max_requests`, `*_max_memory_mb`) behind a round-robin UDS proxy, and stages self-contained `.octopurs/dist/` artifacts on `--release` / `--dist` (including `runtimes/octo-java.jar`, `runtimes/dotnet/` with companion `FFI.FSharp.dll` / `FSharp.Core.dll` / `.runtimeconfig.json` / `.deps.json`, and `runtimes/octo-ruby.bundle.rb`).
   - Supports persistent backend compiler daemons (`--daemon` / `daemon = true` / `OCTO_BACKEND_DAEMON=1`, auto-enabled in `octopurs dev --watch` with isolated sockets and automatic shutdown, plus `octopurs daemon status|stop`) and canonical `corefn.pack` v1 (`CFPK`) binary IR emission (`--corefn-pack` / `corefn_pack = true` / `octopurs pack-check`).

### Why splitting happens before backend optimization (PBO)

`mu`'s `Mu.CoreFn.Module` preserves explicit `@Target` type applications, full type annotations, `dataDecls`, and source spans. Splitting before PBO ensures:

1. Cross-runtime inlining can never mix foreign FFI bindings from two targets.
2. Each target backend optimizes its own slice independently, including the generated wire codecs.

Note on in-process backend embedding: the backend repositories currently pin different PBO worktree commits sharing identical `PureScript.Backend.Optimizer.*` module names. Until PBO is unified upstream, parallel `--from-corefn` compilation combined with in-memory `mu`, diff-aware `corefn.json` writes, the shared stdlib cache (`.octopurs-cache/`), and per-target 0 ms slice caching keeps builds fast and isolated. See [`docs/backend-contract.md`](backend-contract.md) for the unified `--from-corefn` CLI contract, empirical `corefn.json` benchmarks, optional `corefn.pack` v1 spec, and per-backend alignment checklist.

## 2. Binary wire protocol (v1)

### Internal connection handshake (UDS / TCP)

When a persistent peer connection opens:
- **Client -> Server**: `"OCTO"` (4 bytes) + `version = 1` (1 byte) + `hash_len` (`u16` LE) + `OCTO_SCHEMA_HASH` (UTF-8).
- **Server -> Client**: `0x00` (accepted) or `0x01` + `msg_len` (`u16` LE) + UTF-8 error message before closing.

### Multiplexed frame format (12-byte little-endian header)

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| `0` | 4 (`u32`) | `payload_len` | Payload length in bytes |
| `4` | 4 (`u32`) | `req_id` | Request correlation ID echoed in responses |
| `8` | 2 (`u16`) | `op_id` | `0` reserved for `ping`; generated endpoints start at `1` |
| `10` | 1 (`u8`) | `flags` | `0x00` unary RPC, `0x01` stream chunk, `0x02` stream end, `0x03` stream error, `0x04` cancel (`req_id`), `0x05` stream credit (`u32` LE chunk count), `0x06` fire-and-forget RPC (`callAndForget`, no reply), `0x07` WS server->browser push action (`callAndForgetFor`) or internal UDS `shm-ring` negotiation, `0x08` WS server->browser channel event (`push`), `0x40` bitmask: payload is prefixed with W3C OpenTelemetry trace context (`u16 LE len + traceparent + u16 LE len + tracestate`), `0x80` bitmask: payload is a temporary overflow file path on `shm-ring` |
| `11` | 1 (`u8`) | `status` | `0` OK, `1` UTF-8 error payload |
| `12` | `payload_len` | `payload` | Binary values encoded by `Octo.CodecGen` |

### Value encoding (`Octo.Wire`)

Little-endian, schema-driven (no field names sent over the wire):
- `Unit` (0 bytes), `Boolean` (1 byte), `Int` (`i32`), `Number` (IEEE-754 `f64`), `Char` (Unicode code point `i32`).
- `String` (`i32` UTF-8 byte length + bytes).
- `Octo.Bytes` (`Data.ArrayBuffer.Types.Uint8Array`), `Data.ArrayBuffer.Types.ArrayBuffer`, `Node.Buffer.Buffer`, `Node.Buffer.Immutable.ImmutableBuffer` (`i32` byte length + raw bytes; mapped natively to `&[u8]`/`Vec<u8>` in Rust, `[]byte` in Go, binary `string` in PHP, zero-copy `binary()` in Erlang/BEAM, native `bytes` in Python 3.12+, `byte[]` on Java/JVM and .NET C#/F#, `ASCII-8BIT` binary `String` in Ruby 3.3+/4.x, and `Uint8Array`/`ArrayBuffer` in JS/Browser). Over local `unix://` / `shm-ring` IPC, any buffer `>= OCTO_SHM_AUTO_BYTES` (default `65536`, `0` disables) transparently sets high bit `0x80000000` on the length header (`0x80000000 | pathLen`, UTF-8 path inside `OCTO_RUN_DIR`, `u32 LE byteLen`), writing the buffer to a `0600` `octo-abuf-*.shm` file that the receiver validates, reads via POSIX `mmap` (or unified page cache on macOS Python / NIO / .NET `File.ReadAllBytes` / Ruby `File.binread`), and unlinks immediately. Browser HTTP/WS responses, Browser pushes, `--lib` in-process dispatch, and remote `tcp://` hops stay strictly inline.
- `Array a` (`i32` count + elements in order) and `Data.Array.NonEmpty.Internal.NonEmptyArray a` (length-checked `>= 1` on decode).
- `Record` (fields sorted alphabetically by label, encoded sequentially).
- `ADT` (`u8` constructor tag + constructor fields in order) and closed `Data.Variant.Variant row` (`u8` sorted label tag + payload).
- `Data.Map.Internal.Map k v` (`i32` entry count + key/value pairs; `Octo.CodecGen` synthesizes the `Ord k` dictionary automatically across primitives, `newtype`s, parametric types, and user ADTs, bridging Go's native `Map` with Rust/PHP/JS AVL trees), `Data.Set.Set a`, and `Foreign.Object.Object a`.
- `Data.DateTime.DateTime` (`Date` + `Time`), `Data.DateTime.Instant.Instant` (`f64` ms), `Data.UUID.UUID` (`String`), and `JS.BigInt.BigInt` (decimal `String`).
- `Newtype` (including generic, polymorphic, and phantom `newtype`s) and `Handle t a` (underlying representation; `Int` for `Handle`).

### Hybrid POSIX `mmap` SHM ring transport (`Go <-> Rust`)

When co-located `Go` and `Rust` workers connect over a local Unix Domain Socket (`OCTO_TRANSPORT=auto`, default), the client automatically upgrades unary and fire-and-forget calls (`<= 64 KiB`) to a lock-free, zero-CGO / zero-crate POSIX `mmap` shared-memory ring buffer while keeping full OS process isolation and crash recovery:

- **Negotiation & leak-free cleanup**: immediately after the `"OCTO"` schema handshake, the client creates a `524,800`-byte backing file in `OCTO_RUN_DIR`, `mmap`s it (`MAP_SHARED`), and sends its path over UDS with `flags = 0x07`. The server validates the `"OSHM"` v1 header, `mmap`s the file, immediately unlinks it from disk (so zero `.shm` files can leak even on `SIGKILL`), and replies `status = 0`. Both sides retain the Unix socket as a crash-detection and wake channel.
- **Memory layout**: `512`-byte cache-line-aligned header (`closed@12`, `c2s_head@64`, `c2s_tail@128`, `c2s_sleep@192`, `s2c_head@256`, `s2c_tail@320`, `s2c_sleep@384`) followed by two `256 KiB` power-of-two SPSC rings (`c2s` at `512`, `s2c` at `262,656`) carrying the exact same 12-byte framed protocol.
- **Adaptive hot-burst spin + 0% idle CPU**: readers spin briefly (`40 µs`) on the atomic `head` pointer with zero syscalls, then execute a Sequentially Consistent Dekker store-load barrier (`sleep = 1`, re-check `head`) before blocking on a 1-byte UDS `read()`. Writers only emit a 1-byte UDS wake signal if the peer is actually asleep. When a worker crashes (`SIGKILL`), the kernel closes the UDS socket, waking any blocked reader with instant `EOF` so the client invalidates its ring pool and reconnects transparently to the restarted worker.
- **Large payloads & streams**: requests `> 64 KiB`, `callStream`, TCP connections, and JS/PHP peers stay on framed UDS automatically; responses `> 64 KiB` on an active `shm-ring` pass through a temporary overflow file (`flags |= 0x80`) unlinked immediately upon read.
- **Measured performance (10,000 sequential calls, release binaries, Apple M4 Pro, 3-round median)**:
  - `Go -> Rust`: `1.79 µs` p50 (`0.77 µs` min, `4.10 µs` p99) over `shm-ring` vs `17.15 µs` p50 over UDS (**9.6x faster**), with `< 0.01%` CPU during a 2 s idle sleep.
  - `Rust -> Go`: `4.21 µs` p50 (`1.08 µs` min, `8.67 µs` p99) over `shm-ring` vs `14.08 µs` p50 over UDS (**3.3x faster**), with `< 0.02%` CPU during a 2 s idle sleep.

## 3. Public Browser boundary (`Browser <-> @Server` & WS/SSE push)

![Browser to Backend trust boundary](../assets/browser-boundary.svg?v=705f06fc)

Browser clients are untrusted, so `Octo.Split` keeps public endpoints in a separate dispatch table (`publicDispatch`) from internal IPC endpoints (`dispatch`). Frontend code can target `@Server` (resolved at compile time from `server = "go" | "rust" | "js"` in `octopurs.toml` or `--server`, validated against the public gateway whitelist) or a concrete whitelisted gateway (`@Go`, `@Rust`, `@JS`):

- **Binary HTTP**: `POST /_octo/<op_id>` (`Content-Type: application/octet-stream`, `X-Octo-Schema-Hash`, `X-Octo-Client-Id`, `X-Octo-Trace-Id`, optional `Authorization: Bearer ...` or `octo_session` cookie).
- **Binary WebSocket**: `GET /_octo/ws?clientId=<id>&schema=<hash>&token=<bearer>&trace=<id>` using the same 12-byte frame format for unary RPCs, streaming RPCs, and server->browser push frames (`flags = 7` for `callAndForgetFor` actions, `flags = 8` for `Channel` events), with automatic exponential-backoff reconnection on transient disconnects.
- **Server-Sent Events (SSE)**: `GET /_octo/events?clientId=<id>&schema=<hash>&token=<bearer>&trace=<id>` delivering the same `callAndForgetFor` (`data: p:<pushId>:<base64>`) and `Channel` (`data: c:<channelName>:<base64>`) pushes over standard HTTP/1.1+ streaming `fetch` (supporting `Authorization: Bearer` headers and automatic reconnect).
- **Audience routing, cross-worker UDS push relay & multi-replica Pub/Sub**: gateways track connected clients and session bindings (`bindClientUser`, `joinClientTopic`, `leaveClientTopic`, keyed by `HttpContext.clientId` independently of open connections to avoid login/connect races; session entries are evicted cleanly when a client's last WS/SSE sink drops) and listen on an internal Unix socket (`OCTO_PUSH_LISTEN`, advertised to all workers as `OCTO_PUSH_ADDR`). Any downstream worker (`@Rust`, `@PHP`, `@JS`, `@Go`) can invoke `callAndForgetFor` or `push` to `User`, `Topic`, `Client`, or `All`, and the gateway fans out the binary payload to every matching WebSocket and SSE client. When scaling horizontally across multiple replicas behind a load balancer, setting `OCTO_PUSH_BROKER=redis://[:pass@]host:port[/channel]` (or `push_broker` in `octopurs.toml`) activates the built-in pure-stdlib RESP2 Pub/Sub bridge across Go, Rust, and JS gateways (with optional `AUTH`, 16-hex `originReplicaId` loop prevention, and automatic reconnect).
- **Hardening**:
  - Schema hash mismatch returns HTTP `409 Conflict`.
  - Payloads above `OCTO_MAX_PUBLIC_FRAME_BYTES` (default 4 MiB) return HTTP `413 Payload Too Large`.
  - Unknown or internal `op_id`s return HTTP `400 Bad Request`.
  - CORS preflight (`OPTIONS`) and `Access-Control-Allow-Origin` are controlled by `OCTO_CORS_ORIGINS`.
  - Cross-origin requests carrying an `octo_session` cookie without an `Authorization: Bearer` header (and whose `Origin` is neither same-origin nor listed in `OCTO_CORS_ORIGINS`) are rejected with HTTP `403 Forbidden` (CSRF protection).
  - Every request parses/generates a valid W3C `traceparent` (`00-<32hex>-<16hex>-01`) and optional `tracestate` (echoed on HTTP responses alongside `X-Octo-Trace-Id`, exposed via `HttpContext.traceparent` / `tracestate` / `traceId`), creates a fresh 16-hex child `span-id` on every outgoing cross-runtime IPC hop (`flags |= 0x40`) across all 9 server runtimes (Go, Rust, JS, PHP, Python, Erlang, Java, .NET, Ruby), and logs `trace=<id> span=<spanId>` in `[ipc]` traces.
  - Recursive ADT decoding enforces a max nesting depth of 64, array lengths are bounded, and decode panics are caught cleanly as HTTP `400` without crashing the gateway.

## 4. Recommended minimal FFI pattern

Because pure PureScript compiles to every target, keep ADT pattern matching and pure logic in PureScript on the target runtime, and keep native FFI files (`.rs`, `.go`, `.js`, `.php`) limited to primitive types via `liftEffect`:

```purescript
-- src/Main.purs
data BufferOp = XorMask Int | SizeScore Int

sizeScore :: Int -> Bytes -> Int
sizeScore factor payload = bytesLength payload * factor + 7

runOpOnRust :: BufferOp -> Bytes -> On Rust Int
runOpOnRust op payload = case op of
  XorMask mask     -> liftEffect (RustOps.xorAndChecksum mask payload)
  SizeScore factor -> pure (sizeScore factor payload)
```

Where `src/RustOps.purs` declares `foreign import xorAndChecksum :: Int -> Bytes -> Effect Int` and its sibling `src/RustOps.rs` exports `pub fn xorAndChecksum(mask: i64, data: &[u8]) -> i64`.

See [`tests/dx-suite/src/Main.purs`](../tests/dx-suite/src/Main.purs) and [`tests/dx-suite/src/RustOps.rs`](../tests/dx-suite/src/RustOps.rs) for the tested reference.

## 5. Production deployment, startup modes & environment variables

![Single-container intra-container Unix socket architecture](../assets/container-architecture.svg?v=bbe58439)

Running `octopurs build --release` (or `--dist`) creates `.octopurs/dist/` with the `octopurs` binary, only the active target artifacts, and a portable relative-path `build-manifest.json`. Copy `.octopurs/dist` into a minimal container image and run `/app/octopurs serve /app` as PID 1.

### Startup modes (`eager` vs `lazy`) & `/healthz` readiness gating

`octopurs` supports two worker startup strategies, configurable via CLI flag (`--eager` / `--lazy`), environment variable (`OCTO_STARTUP=eager|lazy`), or `octopurs.toml` (`startup = "eager" | "lazy"`):

| Mode | Default for | Worker startup | First `[ipc]` call | `/healthz` readiness behavior |
| --- | --- | --- | --- | --- |
| **`eager`** | `octopurs serve`, `octopurs run` | All active workers (and PHP pools) start in topological order at boot and pass an active `op_id = 0` (`ping -> pong`) check before the entry point starts | Warm (~0.1-1 ms; zero process cold-start) | Bound immediately at boot: returns `503 {"status":"starting","workers":{...}}` while workers boot, flipping to `200 {"status":"ok","workers":{...}}` only once every worker passes `pong` and the entry point is running |
| **`lazy`** | `--cli` & single-binary CLIs | Lightweight Unix socket listeners open immediately; each worker spawns on its first incoming connection | Includes one-time worker boot (~20-70 ms for Go/Rust/PHP), then ~0.1 ms on warm persistent UDS | On-demand CLI lifecycle (pair with `OCTO_CLI_DAEMON_TTL=5m` to keep workers warm across invocations) |

Both `octopurs serve` (eager) and `octopurs serve --cli` (lazy by default, or eager with `--eager` / `OCTO_STARTUP=eager`) forward `-- <args...>` directly to the entry point.

### Transparent UDS worker crash-reconnect

When a downstream worker exits unexpectedly or is killed, the PID 1 supervisor automatically restarts it (with backoff, crash-loop detection, and `octopurs_worker_restarts_total{target=...}` metrics). All four client runtimes (`Runtime.go`, `Runtime.rs`, `Runtime.js`, `Runtime.php`) immediately evict broken sockets/pools on transport errors and retry transient dial/handshake failures with short backoff so in-flight callers transparently reconnect to the replacement worker without manual retry glue.

Each generated worker can also run standalone (for example as a Kubernetes sidecar sharing an `emptyDir` socket volume, or over `tcp://`) using standard environment variables:

| Variable | Purpose |
| --- | --- |
| `OCTO_RUN_DIR` | Directory for Unix sockets, live `manifest.json`, and `Octo.Shm` files (default `/tmp/octopurs`) |
| `OCTO_SELF` | Current runtime name (`go`, `rust`, `js`, `php`, `erlang`, `python`, `java`, `dotnet`, `ruby`) |
| `OCTO_LISTEN` | Listener URI (`unix:///tmp/octopurs/rust.sock` or `tcp://0.0.0.0:9001`) |
| `OCTO_ADDR_<TARGET>` | Peer URI (`unix://...` or `tcp://...`) |
| `OCTO_SCHEMA_HASH` | Expected SHA-256 endpoint/type schema hash |
| `OCTO_HTTP_ADDR` | Bind address for the public Browser HTTP/WS/SSE gateway (default `127.0.0.1:8080`) |
| `OCTO_PUSH_LISTEN` | Internal Unix socket URI opened by the gateway to receive push frames from downstream workers (`unix:///tmp/octopurs/push-relay.sock`) |
| `OCTO_PUSH_ADDR` | Internal push relay URI passed to workers so `@Rust`/`@PHP`/`@JS`/`@Go` can push directly to browsers |
| `OCTO_PUSH_BROKER` | Optional Redis RESP2 Pub/Sub URI (`redis://[:pass@]host:port[/channel]`, or `push_broker` in `octopurs.toml`) to broadcast `callAndForgetFor` and `Channel` `push` events across multiple gateway replicas |
| `OCTO_STATIC_DIR` | Directory served by the gateway (`index.html`, `browser.bundle.mjs`) |
| `OCTO_MAX_PUBLIC_FRAME_BYTES` | Maximum accepted browser request size in bytes (default `4194304`) |
| `OCTO_HEALTHZ_ADDR` | Optional supervisor HTTP `/healthz` and Prometheus `/metrics` bind address (e.g. `:8081`), exposing `octopurs_rpc_requests_total`, sub-ms `octopurs_rpc_duration_seconds` histograms across all 9 server runtimes (`OCTO_METRICS_UDP`), `octopurs_worker_rss_bytes`, and `octopurs_worker_recycles_total` |
| `OCTO_CORS_ORIGINS` | Comma-separated allowed CORS origins for public Browser endpoints (or `*`) |
| `OCTO_CALL_TIMEOUT_MS` | Per-call RPC timeout in milliseconds (default `30000`; narrower deadlines via `withTimeout`) |
| `OCTO_SHUTDOWN_GRACE_MS` | Orchestrator `SIGTERM` drain timeout in milliseconds before `SIGKILL` (default `5000`, or `shutdown_grace_ms` in `octopurs.toml` / `--shutdown-grace-ms`). `/healthz` immediately returns `503` while downstream workers stay alive to serve in-flight RPCs during the drain |
| `OCTO_ENTRY` | Default named entry from `[entries]` in `octopurs.toml` (overridden by `--entry`) |
| `OCTO_BUILD_DIR` | Override per-entry build output directory (default `.octopurs` or `.octopurs/entries/<name>`) |
| `OCTO_MU_CACHE_DIR` | Override shared `mu` compiler cache directory across entries (default `.octopurs/mu-out`) |
| `OCTO_SINGLE_TARGET` | Collapse all `@Target` calls into a single runtime with 0 IPC (`go`, `rust`, `js`, `php`, `python`, `erlang`, `java`, `dotnet`, `ruby`; overridden by `--single-target`) |
| `OCTO_STREAM_WINDOW` | Initial stream credit window per `callStream` request before pausing producer (default `64`) |
| `OCTO_MAX_REQUESTS` | Gracefully recycle PHP, Python, Ruby, or Node.js workers cleanly after N handled requests (excludes `ping`) |
| `OCTO_MAX_MEMORY_MB` | Gracefully recycle PHP, Python, Ruby, or Node.js workers between requests once process RSS reaches N MiB |
| `OCTO_SHM_AUTO_BYTES` | Byte threshold for transparent auto-SHM `Bytes` / `ArrayBuffer` upgrade over local UDS (default `65536`; `0` disables) |
| `OCTO_BACKEND_DAEMON` | Set to `1` to compile slices via persistent backend compiler daemons (`0` disables even in `octopurs dev`) |
| `OCTO_COREFN_PACK` | Set to `1` to emit canonical `corefn.pack` v1 (`CFPK`) binary IR alongside per-module `corefn.json` |
| `OCTO_TRACEPARENT` | Optional root W3C `traceparent` (`00-<32hex>-<16hex>-01`) for non-HTTP CLI / batch runs (paired with optional `OCTO_TRACESTATE`) |
| `OCTO_STARTUP` | Override worker startup strategy at runtime: `eager` (pre-start and ping-check all workers before running entry point) or `lazy` (socket activation on first call) |
| `OCTO_TRANSPORT` | Internal native peer transport selector: `auto` (default, negotiates POSIX `mmap` `shm-ring` between co-located Go and Rust over local UDS), `shm`, or `uds` (force pure Unix Domain Sockets) |
| `OCTO_CLI_DAEMON_TTL` | Optional idle TTL for CLI warm daemon mode (e.g. `5m`, `0` disables) |
| `OCTOPURS_BIN_DIR` | Optional directory checked first when locating `gopurs`, `purust`, `purjs`, `phpurs`, `purs-backend-erl`, `pypurs`, `javapurs`, `sharpurs`, `puruby`, and `purwgsl` |
| `OCTO_JAVAPURS` | Optional explicit path to the `javapurs` backend compiler |
| `OCTO_SHARPURS` | Optional explicit path to the `sharpurs` backend compiler |
| `OCTO_PURUBY` | Optional explicit path to the `puruby` backend compiler |
| `OCTO_JAVA` | Optional explicit `java` launcher path for `@Java` workers (default `java`) |
| `OCTO_DOTNET` | Optional explicit `dotnet` launcher path for `@DotNet` workers (default `dotnet`) |
| `OCTO_RUBY` | Optional explicit Ruby 3.3+/4.x interpreter path for `@Ruby` workers (auto-enables `--yjit` when supported; set `OCTO_RUBY_NO_YJIT=1` to disable) |
| `OCTO_PYTHON` | Optional explicit Python 3.12+ interpreter path (otherwise auto-detects project `.venv`/`venv` or `python3` / `python3.14` / `python3.13` / `python3.12`) |
| `OCTOPURS_CACHE_DIR` | Writable cache directory for precompiled target stdlib CoreFn (default `~/.cache/octopurs`) |
| `OCTO_TRACE` | Set to `1` to log `[ipc]` latency, `trace=<id>`, and payload traces on `stderr` |

## 6. CLI mode: lazy socket activation & single-binary packaging

For command-line apps (`octopurs build --cli -o bin/my-tool` or `octopurs run --cli -- <args>`):

- **Lazy socket activation**: the supervisor creates an isolated `/tmp/octo-cli-*` directory per invocation (preventing socket collisions across parallel invocations) and opens lightweight Unix socket listeners for every worker without spawning them. Each worker starts only on the first connection (including cascading calls such as `Go -> PHP -> Rust`), keeping fast paths like `--help` instant.
- **Native CLI I/O**: `stdin`, `stdout`, `stderr` (preserving `isatty()`), `argv`, signals, and exact exit codes pass directly to the entry point.
- **Single-binary trailer (`OCTOCLI1`)**: `octopurs build --cli` appends `OCTOARC1` + `tar.gz` of the runtime artifacts + a fixed 80-byte footer (`sha256(archive)` + `archiveLen` + `OCTOCLI1`) to a copy of the `octopurs` binary. At startup, it extracts once atomically into `~/.cache/octopurs-cli/<hash>/` and runs directly with `os.Args[1:]`.
- **Optional TTL daemon (`cli_daemon_ttl` / `OCTO_CLI_DAEMON_TTL`)**: keeps lazily activated workers warm in `/tmp/octo-d-<uid>-<hash>/` across repeated CLI invocations and automatically stops all workers and removes the socket directory once idle for `TTL`.

---

## 7. Embeddable Library Mode (`octopurs build --lib`) & Pluggable Client Transport

`octopurs` decouples the typed `Octo.Wire` binary contract from the underlying transport so the same `@Browser` + `@Server` (`server = "rust"`) codebase can be embedded inside any native host (Tauri 2, Electron, Capacitor, WebWorkers, Axum, PyO3, or desktop apps) without host-specific code inside `octopurs` or `purust`:

1. **Client side (`globalThis.__OCTO_TRANSPORT__`)**: when set before loading `browser.bundle.mjs`, `Octo.Runtime` routes `call`, `callStream`, `callAndForget`, and push subscriptions through the host adapter instead of `fetch` / WebSocket / SSE:
   - `call(opId, payloadUint8Array, meta) -> Promise<Uint8Array | ArrayBuffer>`
   - `callStream(opId, payloadUint8Array, onChunk, meta) -> Promise<void>`
   - `callForget(opId, payloadUint8Array, meta) -> Promise<void>` *(optional)*
   - `subscribePush({ dispatchPush, dispatchChannel, clientId, authBearer, traceId })` *(optional)*
2. **Server side (`octopurs build --lib --lib-name <crate>`)**: compiles the `@Rust` slice through `purust --lib` (no `main()`, no `#[global_allocator]` / `mimalloc`, Windows/Linux/macOS portable with POSIX UDS/`mmap` gated under `#[cfg(unix)]`) and emits a clean Cargo library crate at `.octopurs/lib/rust/` (or `-o <dir>`) exporting:
   - `OCTO_SCHEMA_HASH: &str`
   - `octo_init()` (idempotent thread-safe runtime init)
   - `octo_dispatch(op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String>`
   - `octo_dispatch_with_stack(stack_bytes: usize, op_id: i32, payload: Vec<u8>) -> Result<Vec<u8>, String>`
   - `octo_dispatch_stream(op_id: i32, payload: Vec<u8>, on_chunk: impl Fn(Vec<u8>) + Send + Sync + 'static) -> Result<(), String>`
3. **Example host adapter (e.g. Tauri 2 binary IPC, ~15 lines outside `octopurs`)**: a single `#[tauri::command]` receives raw binary `tauri::ipc::Request` bytes, calls `my_lib::octo_dispatch(op_id, bytes)?`, and returns `tauri::ipc::Response::new(out)` with zero JSON/Serde glue and zero local HTTP port.
