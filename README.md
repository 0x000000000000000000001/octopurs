<p align="center">
  <img src="assets/omnipurs-logo-badge.svg" alt="omnipurs" width="160" />
</p>

<h1 align="center">🐙<br>omnipurs (WIP)</h1>

<p align="center">
  One <a href="https://github.com/purescript/purescript">PureScript</a> codebase.<br>
  <strong>Go, Rust, JavaScript, and PHP</strong> running together over Unix Domain Sockets.
</p>

<p align="center">
  Use any library from any ecosystem, with one type system<br>
  and <strong>no microservices</strong>.
</p>

---

**omnipurs** is an experimental multi-tier compiler and local runtime supervisor for PureScript. You write standard PureScript, mark where a block should run with `callOn @Target`, and let the compiler split the program across [gopurs](https://github.com/0x000000000000000000001/gopurs), [purust](https://github.com/0x000000000000000000001/purust), [purjs](https://github.com/0x000000000000000000001/purjs), and [phpurs](https://github.com/0x000000000000000000001/phpurs).

No `.proto` files, no REST glue, no hand-written JSON codecs. Everything shares the same PureScript ADTs and records, and talks over binary Unix Domain Sockets.

## The idea

Every language has libraries nobody wants to rewrite: PHP has `Imagick`, `Twig`, and decades of existing web apps; Node has `Playwright`, `Shiki`, and all of npm; Rust has `ed25519-dalek`, `zstd`, `tantivy`, and `polars`; Go has `net/http`, `aws-sdk-go`, and `client-go`.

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

Each binding is just a small idiomatic FFI file next to its `.purs` module (`Imagick.php`, `Playwright.js`, `Ed25519.rs`, `S3.go`). PureScript itself stays 100% standard 0.15 syntax, so `purs` and your editor LSP keep working as usual.

And because pure PureScript compiles to all four targets, you can also move a pure helper function from JS to Rust simply by placing it inside `callOn @Rust`, with no rewrite at all.

## How it works under the hood

`omnipurs` compiles itself into a single native binary embedding [mu](https://github.com/0x000000000000000000001/mu) in memory. A build runs in four short steps:

1. **One global type check:** `mu` parses and type-checks the whole workspace once, producing typed CoreFn (`Mu.CoreFn.Module`).
2. **IR splitting before PBO:** [`Omni.Compiler.Split`](src/Omni/Compiler/Split.purs) finds every `callOn @Target` block (including nested calls like `Go -> PHP -> Rust`), narrows captured records down to the exact fields read (`invoice.country` instead of the whole `Invoice`), rejects non-serializable captures such as closures at compile time, and slices each target cleanly so foreign FFI never leaks across runtimes.
3. **Generated binary codecs:** [`Omni.Compiler.CodecGen`](src/Omni/Compiler/CodecGen.purs) synthesizes little-endian binary encoders and decoders straight from `mu`'s `dataDecls` and types (records, ADTs, `Maybe`, arrays, raw `Bytes`, `Handle t a`), then feeds each slice to `gopurs`, `purust`, `purjs`, and `phpurs` in parallel.
4. **Local supervision, direct mesh:** the [supervisor](src/Omni/Compiler/Host.go) starts workers in topological order (`rust -> js -> php -> go`) with a shared schema hash. Peers connect directly to each other over Unix Domain Sockets rather than bouncing payloads through a central broker.

Two small primitives cover stateful native libraries without turning into distributed GC:
- [`Omni.Resource`](lib/src/Omni.purs) keeps expensive objects warm per worker across calls (a Playwright browser, a database pool, a loaded model).
- [`Omni.Handle`](lib/src/Omni.purs) passes an opaque ID across runtimes as an `Int` while PureScript's phantom target tag ensures a `Handle JS Page` can only ever be dereferenced inside `On JS`.

Protocol framing, URI env vars (`OMNI_LISTEN=unix://...`, `OMNI_ADDR_<TARGET>=unix://...`), and the roadmap toward Docker/Kubernetes TCP and `Browser <-> Backend` are documented in [`docs/architecture.md`](docs/architecture.md) and [`todo.md`](todo.md).

## Try it

The repo ships with a self-contained 4-runtime POC in [`examples/invoice-pipeline`](examples/invoice-pipeline/README.md) (zero external packages):
- **Go** orchestrates two invoices (`FR` and `JP`).
- **PHP** renders HTML and calls **Rust** directly over UDS (`php -> rust`) for tax rules.
- **Node.js** keeps a warm PDF engine (`Omni.Resource`), hands Go a typed `Handle JS StagedPdf`, then exports raw `%PDF-1.4` bytes.
- **Rust** runs a pure PureScript helper moved from [`Main.purs`](examples/invoice-pipeline/src/Main.purs) plus native SHA-256 and HMAC-SHA256.

With `mu`, `gopurs`, `purust`, `purjs`, and `phpurs` checked out next to `omnipurs` (and `go`, `cargo`, `node`, `php` on `PATH`):

```bash
cd omnipurs
make build     # compile the native omnipurs binary (with embedded mu)
make inspect   # inspect callOn boundaries, narrowed captures, call graph, and schema hash
make poc       # build Go, Rust, JS, and PHP in parallel and run them over UDS
make test      # inspect + 4-runtime UDS test + compile-time closure rejection check
```

Once built, you can also invoke the CLI directly (for example to edit [`examples/invoice-pipeline/src/Main.purs`](examples/invoice-pipeline/src/Main.purs) and rerun):

```bash
./bin/omnipurs inspect examples/invoice-pipeline
./bin/omnipurs run examples/invoice-pipeline --trace
./bin/omnipurs run examples/invoice-pipeline --no-trace
```

<details>
<summary>See sample <code>omnipurs inspect</code> and <code>omnipurs run</code> output</summary>

```text
omnipurs inspect
  Entry:        Main (go)
  Call graph:   go -> rust | go -> js | go -> php | php -> rust
  Start order:  rust -> js -> php -> go
  Schema hash:  080d3af44db2709bbba78400fffc98491387231d7f0a7080ec20d38fb57d5d9c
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

Invoice INV-2026-002 (Kuroshio Labs KK / JP)
  PHP renderer : PHP 8.5.4 (phpurs) (363 B HTML)
  Rust tax     : Rust native (purust) -> total=88000 cents
  JS PDF       : 554 B, header="%PDF-1.4", warmRenderCount=#2
  Rust crypto  : Rust native SHA-256/HMAC (purust)
```

</details>

## License

[MIT](LICENSE)
