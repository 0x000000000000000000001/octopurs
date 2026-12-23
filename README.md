<p align="center">
  <img src="assets/omnipurs-logo-badge.svg" alt="omnipurs" width="160" />
</p>

<h1 align="center">🐙<br>omnipurs (WIP)</h1>

<p align="center">
  <strong>Multi-tier polyglot PureScript</strong>: write one typed PureScript codebase and run <strong>Go, Rust, JavaScript, and PHP</strong> runtimes together over Unix Domain Sockets.
</p>

`omnipurs` embeds [`mu`](https://github.com/0x000000000000000000001/mu) in-memory, splits `callOn @Target` boundaries directly on the post-inference typed CoreFn IR (before PBO), synthesizes binary wire codecs from PureScript types (`Int`, `Number`, `Boolean`, `Char`, `String`, `Bytes`, `Array`, `Record`, `Newtype`, ADTs, and `Handle t a`), builds all active targets in parallel via [`gopurs`](https://github.com/0x000000000000000000001/gopurs), [`purust`](https://github.com/0x000000000000000000001/purust), [`purjs`](https://github.com/0x000000000000000000001/purjs), and [`phpurs`](https://github.com/0x000000000000000000001/phpurs), and supervises them over framed Unix Domain Sockets.

Zero microservices boilerplate, zero `.proto` / OpenAPI drift, zero manual JSON codecs, and 100 % standard PureScript 0.15 syntax (upstream `purs` / IDE / LSP remain compatible).

---

## One PureScript codebase, every ecosystem

Why give up PureScript's type system (or build a microservices stack) just because the best library for a task lives in another language?

With `omnipurs`, you can combine **PHP** (`Imagick`, `Twig`, legacy apps), **Node.js / npm** (`Playwright`, `Shiki`, `Mermaid`), **Rust** (`ed25519-dalek`, `zstd`, `tantivy`, `polars`), and **Go** (`net/http`, `aws-sdk-go-v2`, Kubernetes SDKs) in a single typed PureScript function, with idiomatic FFI per target:

```purescript
-- Illustrative example: mixing real libraries from 4 ecosystems in one PureScript module
publishReport :: Report -> On Go PublishedAsset
publishReport report = do
  -- 1. PHP (phpurs): resize & watermark the cover via Imagick, call Rust directly
  --    over UDS for analytics (mesh: PHP -> Rust), and render HTML with Twig.
  html <- callOn @PHP do
    cover   <- Imagick.resizeAndWatermark report.coverImage { width: 1200, quality: 85 }
    metrics <- callOn @Rust (Polars.summarizeRows report.rows)
    Twig.render "report.html.twig" { title: report.title, cover, metrics }

  -- 2. Node.js (purjs): highlight code with Shiki and export a PDF via Playwright
  --    (browser kept warm across calls with Omni.Resource).
  pdf <- callOn @JS do
    highlighted <- Shiki.highlightHtml html "github-dark"
    Playwright.htmlToPdf highlighted "A4"

  -- 3. Rust (purust): compress with zstd and sign with ed25519-dalek in one UDS round-trip.
  bundle <- callOn @Rust do
    let archive = Zstd.compress pdf 3
    sig <- Ed25519.sign archive "prod-2026"
    pure { archive, sig }

  -- 4. Go (gopurs): upload to S3 with aws-sdk-go-v2 and return a typed PureScript record.
  url <- S3.putObject "reports-bucket" (report.id <> ".pdf.zst") bundle.archive
  pure { url, signature: bundle.sig }
```

Each library binding stays a small idiomatic FFI file beside its PureScript module (`Imagick.php`, `Playwright.js`, `Ed25519.rs`, `S3.go`). PureScript checks every type boundary (`On PHP`, `On JS`, `On Rust`, `On Go`), and `omnipurs` compiles, splits, generates binary wire codecs, and supervises the 4 runtimes automatically.

| Runtime | Backend | Typical libraries you unlock |
| --- | --- | --- |
| **Go** | [`gopurs`](https://github.com/0x000000000000000000001/gopurs) | `net/http`, `aws-sdk-go-v2`, Kubernetes `client-go`, gRPC, high-concurrency orchestration |
| **Rust** | [`purust`](https://github.com/0x000000000000000000001/purust) | `ed25519-dalek`, `zstd`, `tantivy`, `rusqlite`, `polars`, pure PureScript CPU offloading |
| **JavaScript** | [`purjs`](https://github.com/0x000000000000000000001/purjs) | `Playwright`, `Shiki`, `Mermaid`, React/SSR, the entire npm ecosystem |
| **PHP** | [`phpurs`](https://github.com/0x000000000000000000001/phpurs) | `Imagick`, `Twig`, Symfony/Composer packages, strangler-fig integration with existing PHP apps |

---

## Included runnable POC (`examples/invoice-pipeline`)

For a zero-external-dependency demo you can run right now across all 4 runtimes, see [`examples/invoice-pipeline/src/Main.purs`](examples/invoice-pipeline/src/Main.purs): Go orchestrates PHP (HTML rendering + direct `PHP -> Rust` UDS tax calculation), Node.js (warm `Omni.Resource` + `Handle JS StagedPdf` PDF export), and Rust (pure PureScript helper + native SHA-256 / HMAC-SHA256).

### Core capabilities (POC / Palier 1)

- **Case-2 multi-tier compiler pass (`Omni.Split`) on `mu` typed IR (pre-PBO)** :
  - Detects arbitrarily nested `callOn @Target` blocks (`Go -> PHP -> Rust`, etc.).
  - Performs **field-projection narrowing** (`invoice.country`, `rendered.html`, `staged.handle`) so only accessed fields cross the socket.
  - Rejects non-serializable captures (closures, unexecuted `Effect`/`On`, opaque foreign handles not wrapped in `Handle t a`) at compile time with clear `OmniWireError` diagnostics.
  - Slices user modules at declaration granularity per runtime so foreign FFI never leaks across targets, while letting pure PureScript helpers move cleanly to any runtime.
- **Compiler-synthesized binary wire codecs (`Omni.CodecGen`)** :
  - Emits CoreFn binary encoders/decoders directly from `mu`'s `dataDecls` and `CoreFnType` over a tiny monomorphic `Omni.Runtime` shim per runtime (little-endian, zero field names on the wire, schema-hash handshake).
  - Supports `Int`, `Number`, `Boolean`, `Char`, `String`, `Unit`, `Bytes`, `Array`, `Record`, `Newtype`, `Handle t a`, and arbitrary sum/product/recursive ADTs.
- **Star control-plane supervisor + direct UDS data-plane mesh** :
  - Computes the static inter-runtime dependency graph and starts workers in topological order (`rust -> js -> php -> go`).
  - Reserves `op_id = 0` for healthcheck `ping` and uses URI environment variables (`OMNI_LISTEN=unix://...`, `OMNI_ADDR_<TARGET>=unix://...`, `OMNI_SCHEMA_HASH`, `OMNI_TRACE=1`), preparing for future `tcp://` (Docker/Kubernetes) and `http://`/`ws://` (Browser) transports.
- **Persistent resources & typed handles** :
  - `Omni.Resource t a` keeps stateful native engines warm per worker across IPC calls.
  - `Omni.Handle t a` travels over UDS as an integer ID while remaining statically dereferenceable only inside `On t`.

---

## Quick start

Prerequisites: sibling checkouts of `mu`, `gopurs`, `purust`, `purjs`, and `phpurs` under the parent workspace (`htdocs/`), plus `go`, `cargo`, `node`, and `php`.

```bash
# 1. Build the native omnipurs compiler + supervisor (via gopurs + embedded mu)
make build

# 2. Inspect detected callOn boundaries, narrowed captures, call graph, and schema hash
make inspect

# 3. Compile all 4 runtimes in parallel and run the Go + PHP + JS + Rust invoice POC over UDS
make poc

# 4. Run the test suite (inspect + 4-runtime UDS execution + negative closure-capture check)
make test
```

### Sample `omnipurs inspect` output

```text
omnipurs inspect
  Entry:        Main (go)
  Call graph:   go -> rust | go -> js | go -> php | php -> rust
  Start order:  rust -> js -> php -> go
  Schema hash:  080d3af44db2709bbba78400fffc98491387231d7f0a7080ec20d38fb57d5d9c
  Endpoints (5):
    [rust#1] Main.purs:37  (php -> rust)  captures: (invoice.country :: Country, invoice.subtotalCents :: Int) -> { computedBy :: String, regime :: TaxRegime, taxCents :: Int, totalCents :: Int }
    [php#1]  Main.purs:36  (go -> php)    captures: (invoice :: { ... }) -> { html :: String, renderedBy :: String, tax :: { ... } }
    [js#1]   Main.purs:43  (go -> js)     captures: (rendered.html :: String) -> { handle :: Int, renderCount :: Int }
    [js#2]   Main.purs:47  (go -> js)     captures: (staged.handle :: Int) -> Bytes
    [rust#2] Main.purs:52  (go -> rust)   captures: (pdfBytes :: Bytes) -> { keyId :: String, macHex :: String, sha256Hex :: String, signedBy :: String }
```

### Sample `omnipurs run` output (warm persistent UDS connections)

```text
[ipc] php -> rust#1 (Main.purs:37) in=5B out=63B 0.04ms
[ipc] go -> php#1 (Main.purs:36) in=86B out=452B 0.12ms
[ipc] go -> js#1 (Main.purs:43) in=367B out=8B 0.10ms
[ipc] go -> js#2 (Main.purs:47) in=4B out=558B 0.08ms
[ipc] go -> rust#2 (Main.purs:52) in=558B out=186B 0.11ms
Invoice INV-2026-002 (Kuroshio Labs KK / JP)
  PHP renderer : PHP 8.5.4 (phpurs) (363 B HTML)
  Rust tax     : Rust native (purust) -> total=88000 cents
  JS PDF       : 554 B, header="%PDF-1.4", warmRenderCount=#2
  Rust crypto  : Rust native SHA-256/HMAC (purust)
```

## Project layout

- [`src/`](src/) : `omnipurs` native compiler (`Omni.Compiler.Split`, `Omni.Compiler.CodecGen`, `Omni.Compiler.Pipeline`, `Omni.Compiler.Host`) embedding `mu`.
- [`lib/src/`](lib/src/) : PureScript `Omni` library (`On`, `callOn`, `Resource`, `Handle`, `Bytes`) and the 4 runtime FFI shims (`Runtime.go`, `Runtime.js`, `Runtime.rs`, `Runtime.php`).
- [`examples/invoice-pipeline/`](examples/invoice-pipeline/) : 4-runtime POC combining Go, PHP, Node.js, and Rust in a single PureScript codebase.
- [`docs/architecture.md`](docs/architecture.md) : IR pipeline, binary UDS protocol v1, and 12-Factor worker environment variables.
- [`todo.md`](todo.md) : Full roadmap (UDS local monolith -> Docker/K8s TCP -> Browser full-stack -> multi-instance handles & streaming).

## License

[MIT](LICENSE)
