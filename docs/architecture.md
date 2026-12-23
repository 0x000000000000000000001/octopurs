# `omnipurs` Architecture

This document covers the internal compiler pipeline, binary wire protocol, browser security boundary, and deployment model behind `omnipurs`.

## 1. Compilation pipeline

`omnipurs` compiles itself into a native binary embedding `mu` in memory.

![Four-step omnipurs compilation and supervision pipeline](../assets/pipeline-how-it-works.svg?v=52fc491a)

1. **Embedded `mu` (single in-memory type-check)**: discovers local Spago dependencies (`spago.yaml`, `.spago/p`), auto-includes `Omni.Aff` when `Effect.Aff` is imported, and produces typed CoreFn (`Mu.CoreFn.Module`).
2. **`Omni.Split` + `Omni.CodecGen` (before backend optimization)**:
   - Detects `callOn @Target`, `callOnAff @Target`, and `callStreamOn @Target` (including nested meshes such as `Go -> PHP -> Rust`).
   - Separates public endpoints (`Browser -> Go/Rust/JS`, controlled by the `canServePublicGateway` whitelist) from internal IPC endpoints and rejects invalid placements (`* -> Browser`, `Browser -> PHP/WGSL`) with `OmniPlacementError`.
   - Computes free local variables with field-projection narrowing (`invoice.country`) and emits `[OmniPerfHint]` diagnostics.
   - Validates wire serializability (`OmniWireError` on closures, `On`, `Effect`, or opaque foreign types) and synthesizes top-level binary codecs in `Omni.Gen.Codecs`.
   - Lambda-lifts endpoints into `Omni.Gen.Worker<Target>` (reserving `op_id = 0` for `ping`), slices each target at declaration granularity so FFI never leaks across runtimes, and computes the call graph, topological start order, and SHA-256 `schema_hash`.
3. **Per-target slice cache + parallel backend builds**:
   - Hashes each target's emitted `corefn.json`, referenced native FFI files (`.go`/`.rs`/`.js`/`.php`), and manifests (`Cargo.toml`, `package.json`, `composer.json`), skipping unchanged slices (`slice cache hit: <target> (0ms)`).
   - Compiles only active targets in parallel (`gopurs`, `purust` with auto `--cargo-toml`, `purjs`, `phpurs`, `purwgsl`).
4. **Local supervisor + direct peer mesh**:
   - Starts workers in dependency order, verifies active `op_id = 0` `ping` -> `pong`, runs PHP worker pools (`php_pool_size > 1`, `php_max_requests`) behind a round-robin UDS proxy, and stages self-contained `.omnipurs/dist/` artifacts on `--release` / `--dist`.

### Why splitting happens before backend optimization (PBO)

`mu`'s `Mu.CoreFn.Module` preserves explicit `@Target` type applications, full type annotations, `dataDecls`, and source spans. Splitting before PBO ensures:

1. Cross-runtime inlining can never mix foreign FFI bindings from two targets.
2. Each target backend optimizes its own slice independently, including the generated wire codecs.

Note on in-process backend embedding: the five backend repositories currently pin three different PBO worktree commits (`d281835`, `a9956e7`, `e844c48`) sharing identical `PureScript.Backend.Optimizer.*` module names. Until PBO is unified upstream, parallel `--from-corefn` compilation combined with in-memory `mu`, diff-aware `corefn.json` writes, the shared stdlib cache (`.omnipurs-cache/`), and per-target 0 ms slice caching keeps builds fast and isolated.

## 2. Binary wire protocol (v1)

### Internal connection handshake (UDS / TCP)

When a persistent peer connection opens:
- **Client -> Server**: `"OMNI"` (4 bytes) + `version = 1` (1 byte) + `hash_len` (`u16` LE) + `OMNI_SCHEMA_HASH` (UTF-8).
- **Server -> Client**: `0x00` (accepted) or `0x01` + `msg_len` (`u16` LE) + UTF-8 error message before closing.

### Multiplexed frame format (12-byte little-endian header)

| Offset | Size | Field | Description |
| --- | --- | --- | --- |
| `0` | 4 (`u32`) | `payload_len` | Payload length in bytes |
| `4` | 4 (`u32`) | `req_id` | Request correlation ID echoed in responses |
| `8` | 2 (`u16`) | `op_id` | `0` reserved for `ping`; generated endpoints start at `1` |
| `10` | 1 (`u8`) | `flags` | `0x00` unary RPC, `0x01` stream chunk, `0x02` stream end, `0x03` stream error |
| `11` | 1 (`u8`) | `status` | `0` OK, `1` UTF-8 error payload |
| `12` | `payload_len` | `payload` | Binary values encoded by `Omni.CodecGen` |

### Value encoding (`Omni.Wire`)

Little-endian, schema-driven (no field names sent over the wire):
- `Unit` (0 bytes), `Boolean` (1 byte), `Int` (`i32`), `Number` (IEEE-754 `f64`), `Char` (Unicode code point `i32`).
- `String` (`i32` UTF-8 byte length + bytes).
- `Bytes`, `Node.Buffer.Buffer`, `Node.Buffer.Immutable.ImmutableBuffer`, `Data.ArrayBuffer.Types.ArrayBuffer` (`i32` byte length + raw bytes).
- `Array a` (`i32` count + elements in order).
- `Record` (fields sorted alphabetically by label, encoded sequentially).
- `ADT` (`u8` constructor tag + constructor fields in order).
- `Newtype` and `Handle t a` (underlying representation; `Int` for `Handle`).

## 3. Public Browser boundary (`Browser <-> Go/Rust/JS`)

![Browser to Backend trust boundary](../assets/browser-boundary.svg?v=c7111967)

Browser clients are untrusted, so `Omni.Split` keeps public endpoints in a separate dispatch table (`publicDispatch`) from internal IPC endpoints (`dispatch`):

- **Binary HTTP**: `POST /_omni/<op_id>` (`Content-Type: application/octet-stream`, `X-Omni-Schema-Hash`, optional `Authorization: Bearer ...` or `omni_session` cookie).
- **Binary WebSocket**: `GET /_omni/ws?schema=<hash>&token=<bearer>` using the same 12-byte frame format for both unary and streaming RPCs.
- **Hardening**:
  - Schema hash mismatch returns HTTP `409 Conflict`.
  - Payloads above `OMNI_MAX_PUBLIC_FRAME_BYTES` (default 4 MiB) return HTTP `413 Payload Too Large`.
  - Unknown or internal `op_id`s return HTTP `400 Bad Request`.
  - Recursive ADT decoding enforces a max nesting depth of 64, array lengths are bounded, and decode panics are caught cleanly as HTTP `400` without crashing the gateway.

## 4. Recommended minimal FFI pattern

Because pure PureScript compiles to every target, keep ADT pattern matching and pure logic in PureScript on the target runtime, and keep native FFI files (`.rs`, `.go`, `.js`, `.php`) limited to primitive types via `liftOnEffect`:

```purescript
-- src/Main.purs
data BufferOp = XorMask Int | SizeScore Int

sizeScore :: Int -> Bytes -> Int
sizeScore factor payload = bytesLength payload * factor + 7

runOpOnRust :: BufferOp -> Bytes -> On Rust Int
runOpOnRust op payload = case op of
  XorMask mask     -> liftOnEffect (RustOps.xorAndChecksum mask payload)
  SizeScore factor -> pure (sizeScore factor payload)
```

Where `src/RustOps.purs` declares `foreign import xorAndChecksum :: Int -> Bytes -> Effect Int` and its sibling `src/RustOps.rs` exports `pub fn xorAndChecksum(mask: i64, data: &Bytes) -> i64`.

See [`tests/dx-suite/src/Main.purs`](../tests/dx-suite/src/Main.purs) and [`tests/dx-suite/src/RustOps.rs`](../tests/dx-suite/src/RustOps.rs) for the tested reference.

## 5. Production deployment & environment variables

![Single-container intra-container Unix socket architecture](../assets/container-architecture.svg?v=d5284aa3)

Running `omnipurs build --release` (or `--dist`) creates `.omnipurs/dist/` with the `omnipurs` binary, only the active target artifacts, and a portable relative-path `build-manifest.json`. Copy `.omnipurs/dist` into a minimal container image and run `/app/omnipurs serve /app` as PID 1.

Each generated worker can also run standalone (for example as a Kubernetes sidecar sharing an `emptyDir` socket volume, or over `tcp://`) using standard environment variables:

| Variable | Purpose |
| --- | --- |
| `OMNI_RUN_DIR` | Directory for Unix sockets, live `manifest.json`, and `Omni.Shm` files (default `/tmp/omnipurs`) |
| `OMNI_SELF` | Current runtime name (`go`, `rust`, `js`, `php`) |
| `OMNI_LISTEN` | Listener URI (`unix:///tmp/omnipurs/rust.sock` or `tcp://0.0.0.0:9001`) |
| `OMNI_ADDR_<TARGET>` | Peer URI (`unix://...` or `tcp://...`) |
| `OMNI_SCHEMA_HASH` | Expected SHA-256 endpoint/type schema hash |
| `OMNI_HTTP_ADDR` | Bind address for the public Browser HTTP/WS gateway (default `127.0.0.1:8080`) |
| `OMNI_STATIC_DIR` | Directory served by the gateway (`index.html`, `browser.bundle.mjs`) |
| `OMNI_MAX_PUBLIC_FRAME_BYTES` | Maximum accepted browser request size in bytes (default `4194304`) |
| `OMNI_HEALTHZ_ADDR` | Optional supervisor HTTP `/healthz` bind address (e.g. `:8081`) |
| `OMNI_CALL_TIMEOUT_MS` | Per-call RPC timeout in milliseconds (default `30000`) |
| `OMNI_MAX_REQUESTS` | Recycle PHP workers cleanly after N handled requests (excludes `ping`) |
| `OMNI_CLI_DAEMON_TTL` | Optional idle TTL for CLI warm daemon mode (e.g. `5m`, `0` disables) |
| `OMNI_TRACE` | Set to `1` to log `[ipc]` latency and payload traces on `stderr` |

## 6. CLI mode: lazy socket activation & single-binary packaging

For command-line apps (`omnipurs build --cli -o bin/my-tool` or `omnipurs run --cli -- <args>`):

- **Lazy socket activation**: the supervisor creates an isolated `/tmp/omni-cli-*` directory per invocation (preventing socket collisions across parallel invocations) and opens lightweight Unix socket listeners for every worker without spawning them. Each worker starts only on the first connection (including cascading calls such as `Go -> PHP -> Rust`), keeping fast paths like `--help` instant.
- **Native CLI I/O**: `stdin`, `stdout`, `stderr` (preserving `isatty()`), `argv`, signals, and exact exit codes pass directly to the entry point.
- **Single-binary trailer (`OMNICLI1`)**: `omnipurs build --cli` appends `OMNIARC1` + `tar.gz` of the runtime artifacts + a fixed 80-byte footer (`sha256(archive)` + `archiveLen` + `OMNICLI1`) to a copy of the `omnipurs` binary. At startup, it extracts once atomically into `~/.cache/omnipurs-cli/<hash>/` and runs directly with `os.Args[1:]`.
- **Optional TTL daemon (`cli_daemon_ttl` / `OMNI_CLI_DAEMON_TTL`)**: keeps lazily activated workers warm in `/tmp/omni-d-<uid>-<hash>/` across repeated CLI invocations and automatically stops all workers and removes the socket directory once idle for `TTL`.
