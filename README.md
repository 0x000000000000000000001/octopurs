<p align="center">
  <img src="assets/omnipurs-logo-badge.svg" alt="omnipurs" width="160" />
</p>

<h1 align="center">🐙<br>omnipurs (WIP)</h1>

<p align="center">
  One <a href="https://github.com/purescript/purescript">PureScript</a> codebase.<br>
  <strong>Go, Rust, JavaScript, PHP, Browser, and WGSL</strong> sharing one type system.
</p>

<p align="center">
  Use any library from any ecosystem, with binary IPC over Unix Domain Sockets<br>
  and <strong>no microservices</strong>.
</p>

---

**omnipurs** is an experimental multi-tier compiler and PID 1 runtime supervisor for PureScript. You write standard PureScript, mark where a block should run with `callOn @Target` (or `callOnAff @Target` inside `Aff` / `MonadAff`, or `callStreamOn @Target` for typed streams), and let the compiler split the program across [gopurs](https://github.com/0x000000000000000000001/gopurs), [purust](https://github.com/0x000000000000000000001/purust), [purjs](https://github.com/0x000000000000000000001/purjs), [phpurs](https://github.com/0x000000000000000000001/phpurs), and [purwgsl](https://github.com/0x000000000000000000001/purwgsl).

No `.proto` files, no REST glue, no hand-written JSON codecs. Everything shares the same PureScript ADTs and records, and talks over binary Unix Domain Sockets, TCP, or binary HTTP/WebSocket.

## The idea

Every language has libraries nobody wants to rewrite: PHP has `Imagick`, `GD`, `Twig`, and decades of existing apps; Node has `Playwright`, `Shiki`, and all of npm; Rust has `ed25519-dalek`, `zstd`, `tantivy`, and `polars`; Go has `net/http`, `aws-sdk-go`, and `client-go`.

Normally, combining them means standing up separate services, maintaining schemas across languages, and paying the operational cost of a distributed system. With `omnipurs`, they stay in **one PureScript project**:

```purescript
-- Illustrative example: 4 ecosystems collaborating in one function
publishReport :: Report -> On Go PublishedAsset
publishReport report = do
  -- PHP resizes the cover with Imagick, calls Rust directly for stats, and renders Twig
  html <- callOn @PHP do
    cover   <- Imagick.resizeAndWatermark report.coverImage { width: 1200, quality: 85 }
    metrics <- callOn @Rust (Polars.summarizeRows report.rows)
    Twig.render "report.html.twig" { title: report.title, cover, metrics }

  -- Node.js highlights code with Shiki and prints a PDF via a warm Playwright browser
  pdf <- callOn @JS do
    highlighted <- Shiki.highlightHtml html "github-dark"
    Playwright.htmlToPdf highlighted "A4"

  -- Rust compresses and signs the PDF in a single UDS round-trip
  bundle <- callOn @Rust do
    let archive = Zstd.compress pdf 3
    sig <- Ed25519.sign archive "prod-2026"
    pure { archive, sig }

  -- Go uploads to S3 and returns a typed PureScript record
  url <- S3.putObject "reports-bucket" (report.id <> ".pdf.zst") bundle.archive
  pure { url, signature: bundle.sig }
```

Each binding is just a small idiomatic FFI file next to its `.purs` module (`Imagick.php`, `Playwright.js`, `Ed25519.rs`, `S3.go`). Keep ADT pattern matching in pure PureScript compiled on the target, and keep native FFI on primitive types via `liftOnEffect`. PureScript itself stays 100% standard 0.15 syntax, so `purs` and your editor LSP keep working as usual.

Already have an `Aff` / `MonadAff` Go codebase and just want one function in Rust? Drop in one line with `Omni.Aff`:

```purescript
outcome <- callOnAff @Rust (runOpOnRust (XorMask 42) payload)
```

## How it works under the hood

`omnipurs` compiles itself into a single native binary embedding [mu](https://github.com/0x000000000000000000001/mu) in memory. A build runs in four short steps:

1. **One global type check:** `mu` parses and type-checks the whole workspace once (with `spago.yaml` / `.spago/p` discovery), producing typed CoreFn (`Mu.CoreFn.Module`).
2. **IR splitting before PBO:** [`Omni.Compiler.Split`](src/Omni/Compiler/Split.purs) detects every `callOn`, `callOnAff`, and `callStreamOn` boundary, separates public `Browser -> Go/Rust` endpoints from internal IPC, narrows captured records down to the exact fields read (`invoice.country`), emits `[OmniPerfHint]` diagnostics, rejects closures or invalid placements at compile time, and slices each target cleanly so foreign FFI never leaks.
3. **Generated binary codecs and 0ms early cutoff:** [`Omni.Compiler.CodecGen`](src/Omni/Compiler/CodecGen.purs) synthesizes little-endian binary codecs from `mu`'s `dataDecls` (primitives, `Bytes`, `Node.Buffer`, `ArrayBuffer`, arrays, records, recursive ADTs, `Handle t a`). Each target slice is hashed before invoking its backend so editing Go code never retriggers `purust` or `cargo`.
4. **Mode A PID 1 supervision and direct mesh:** the [supervisor](src/Omni/Compiler/Host.go) starts only the active runtimes in topological order with active `op_id = 0` `ping` readiness, PHP worker pools, `/healthz`, reverse-order `SIGTERM` shutdown, and targeted `omnipurs dev --watch` hot-reload. Peers talk directly over Unix Domain Sockets, TCP, or binary HTTP/WebSocket.

Four small primitives cover stateful libraries, streams, large buffers, and unit tests:
- [`Omni.Resource`](lib/src/Omni.purs) keeps expensive objects warm per worker across calls (with `resourceWithClose` destructors on `SIGTERM`).
- [`Omni.Handle`](lib/src/Omni.purs) passes an opaque ID across runtimes as an `Int` while PureScript's phantom tag prevents dereferencing it on the wrong target.
- [`Omni.Shm`](lib/src/Omni/Shm.purs) passes multi-MB buffers via POSIX `mmap` by sending only a ~58-byte `ShmRef` over UDS.
- [`Omni.Test`](lib/src/Omni/Test.purs) runs multi-tier `callOn` and `callStreamOn` logic directly in-memory (`omnipurs test`) with zero subprocesses.

## Try it

The repo includes four runnable examples:
- [`examples/invoice-pipeline`](examples/invoice-pipeline/README.md): 4-runtime direct mesh (`Go -> PHP -> Rust`, warm `Omni.Resource` + `Handle` on JS, Rust SHA-256/HMAC).
- [`examples/real-libs`](examples/real-libs/README.md): PHP GD PNG rendering + libsodium BLAKE2b -> Rust binary PNG parser -> Node.js Brotli + Ed25519.
- [`examples/fullstack-browser`](examples/fullstack-browser/README.md): full-stack `Browser <-> Go` (binary HTTP/WebSocket + Bearer auth) `<-> Rust` (private UDS), zero manual JSON.
- [`examples/docker-deploy`](examples/docker-deploy/README.md): Mode A multi-stage Dockerfile, Swarm/Portainer `docker-compose.yml`, Kubernetes `Deployment`, and PHP pool recycling.

With `mu`, `gopurs`, `purust`, `purjs`, `phpurs`, and `purwgsl` checked out next to `omnipurs` (and `go`, `cargo`, `node`, `php` on `PATH`):

```bash
cd omnipurs
make build     # compile the native omnipurs binary (with embedded mu)
make inspect   # inspect boundaries, narrowed captures, perf hints, and schema hash
make poc       # build Go, Rust, JS, and PHP in parallel and run invoice-pipeline
make test      # run all 13 end-to-end test suites
```

Common CLI commands:

```bash
./bin/omnipurs init my-app                       # scaffold a 4-runtime starter project
./bin/omnipurs inspect examples/invoice-pipeline # call graph, captures, and perf hints
./bin/omnipurs run examples/real-libs --trace    # build and run with [ipc] timings
./bin/omnipurs dev examples/fullstack-browser    # watch mode with per-runtime hot-reload
./bin/omnipurs build examples/docker-deploy --release --dist # self-contained .omnipurs/dist/
./bin/omnipurs serve examples/docker-deploy/.omnipurs/dist   # PID 1 Mode A production runner
./bin/omnipurs test tests/dx-suite               # run multi-tier unit tests in memory
./bin/omnipurs emit docker examples/docker-deploy
./bin/omnipurs emit k8s examples/docker-deploy
```

<details>
<summary>See sample <code>omnipurs inspect</code> and <code>omnipurs run</code> output</summary>

```text
omnipurs inspect
  Entry:        Main (go)
  Call graph:   go -> rust | go -> js | go -> php | php -> rust
  Start order:  rust -> js -> php -> go
  Schema hash:  73a6c551169176369a75f66b03041f9951a0942e9e71b7de98dc924af274199d
  Endpoints (5):
    [rust#1] Main.purs:37  (php -> rust)  captures: (invoice.country :: Country, invoice.subtotalCents :: Int) -> { ... }
    [php#1]  Main.purs:36  (go -> php)    captures: (invoice :: { ... }) -> { ... }
    [js#1]   Main.purs:43  (go -> js)     captures: (rendered.html :: String) -> { handle :: Int, renderCount :: Int }
    [js#2]   Main.purs:47  (go -> js)     captures: (staged.handle :: Int) -> Bytes
    [rust#2] Main.purs:52  (go -> rust)   captures: (pdfBytes :: Bytes) -> { ... }
```

Warm persistent UDS timings on the second invoice:

```text
[ipc] php -> rust#1 (Main.purs:37) in=5B out=63B 0.04ms
[ipc] go -> php#1 (Main.purs:36) in=86B out=452B 0.12ms
[ipc] go -> js#1 (Main.purs:43) in=367B out=8B 0.10ms
[ipc] go -> js#2 (Main.purs:47) in=4B out=558B 0.08ms
[ipc] go -> rust#2 (Main.purs:52) in=558B out=186B 0.11ms
```

</details>

See [`docs/architecture.md`](docs/architecture.md) for the wire protocol, public boundary hardening, minimal FFI pattern, and Mode A Docker setup, and [`todo.md`](todo.md) for the roadmap status.

## License

[MIT](LICENSE)
