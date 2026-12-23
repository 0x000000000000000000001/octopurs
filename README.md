<p align="center">
  <img src="assets/omnipurs-logo-badge.svg?v=92272d0" alt="omnipurs" width="160" />
</p>

<h1 align="center">🐙<br>omnipurs (WIP)</h1>

<p align="center">
  One <a href="https://github.com/purescript/purescript">PureScript</a> codebase.<br>
  <strong>Go, Rust, Node.js, PHP, Browser, WebGPU</strong> (and more languages over time)<br>
  sharing one type system.
</p>

<p align="center">
  Use any library from any ecosystem, with typed binary calls<br>
  and <strong>no microservices</strong>.
</p>

---

**omnipurs** is an experimental multi-tier compiler and runtime supervisor for PureScript. You write standard PureScript, mark which runtime should run a block with `callOn @Target`, and `omnipurs` splits the program across [gopurs](https://github.com/0x000000000000000000001/gopurs), [purust](https://github.com/0x000000000000000000001/purust), [purjs](https://github.com/0x000000000000000000001/purjs), [phpurs](https://github.com/0x000000000000000000001/phpurs), and [purwgsl](https://github.com/0x000000000000000000001/purwgsl).

Because splitting happens on PureScript's typed IR before target code generation, **additional languages and ecosystems will be supported over time** as more PureScript backends join the lineup (such as Java, C#/.NET, Python, and others).

No `.proto` files, no REST glue, no hand-written JSON codecs, and no message queues (such as RabbitMQ) just to call another language. Your ADTs and records cross runtime boundaries automatically over local Unix sockets (or binary HTTP/WebSocket when talking to a browser).

That leaves heavier protocols and brokers for what they are actually good at: long-running asynchronous jobs (for example heavy background processing queued in RabbitMQ with application-side state management), rather than everyday cross-ecosystem calls.

## Why?

Every ecosystem has libraries nobody wants to rewrite:

- **PHP** has `Imagick`, `GD`, `Twig`, and decades of mature extensions.
- **Node.js** has `Playwright`, `Shiki`, and all of npm.
- **Rust** has `ed25519-dalek`, `zstd`, `tantivy`, `polars`, and all of crates.io.
- **Go** has `net/http`, `aws-sdk-go`, and `client-go`.

Normally, combining two or three of them forces you into microservices, duplicated schemas, JSON serialization boilerplate, and separate deployments. With `omnipurs`, everything stays in **one PureScript repository**, type-checked as a single program, and shipped as a single container.

---

## Learn by example

### 1. Start small: offload one function to Rust

You do not have to rewrite your application to use `omnipurs`. If you already have a Go app using `Aff` (or any `MonadAff`), calling into Rust takes **one line** with `Omni.Aff`:

```purescript
import Omni (Bytes, Rust, On, liftOnEffect)
import Omni.Aff (callOnAff)

data BufferOp
  = XorMask Int
  | WeightedReverse

-- Pure PureScript compiled natively to Rust:
-- pattern-match ADTs in PureScript, keep Rust FFI to plain primitives.
runOpOnRust :: BufferOp -> Bytes -> On Rust Int
runOpOnRust op payload = case op of
  XorMask mask    -> liftOnEffect (RustOps.xorAndChecksum mask payload)
  WeightedReverse -> liftOnEffect (RustOps.reverseAndChecksum payload)

-- Inside your existing Go Aff handler:
checksum <- callOnAff @Rust (runOpOnRust (XorMask 42) payload)
```

Notice how clean the FFI boundary stays: `RustOps.rs` only receives `(i64, &Bytes)` and returns `i64`. You never have to expose ADT layouts or callbacks inside `.rs`, `.go`, `.js`, or `.php` files.

And `omnipurs.toml` is optional: `omnipurs build --main Main --target go` works out of the box, auto-detects `Cargo.toml`, `package.json`, and `composer.json`, and skips recompiling Rust whenever only your Go code changed.

### 2. Combine multiple ecosystems in one function

Need PHP, Rust, Node.js, and Go to collaborate on one request? Write it as straight-line PureScript:

```purescript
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

  -- Rust compresses and signs the PDF in one local socket round-trip
  bundle <- callOn @Rust do
    let archive = Zstd.compress pdf 3
    sig <- Ed25519.sign archive "prod-2026"
    pure { archive, sig }

  -- Go uploads to S3 and returns a typed PureScript record
  url <- S3.putObject "reports-bucket" (report.id <> ".pdf.zst") bundle.archive
  pure { url, signature: bundle.sig }
```

Runtimes talk **directly** to each other over Unix sockets (`PHP -> Rust` does not bounce back through Go). And when a block only reads two fields of a large record (`invoice.country` and `invoice.subtotalCents`), the compiler automatically narrows the capture so only those two fields cross the wire.

### 3. Full-stack Browser <-> Backend, zero manual JSON

You can use the exact same `callOn` syntax from the browser (`target = "browser"`). The frontend compiles to a zero-Node ES module bundle, and calls to `@Go` or `@Rust` automatically go over binary HTTP (`POST /_omni/<id>`) or binary WebSocket (`/_omni/ws`):

```purescript
data SignOutcome
  = AuthRequired String
  | SignedDoc { docId :: String, digestHex :: String, byteLen :: Int }

signDocument :: String -> Bytes -> On Browser SignOutcome
signDocument docId payload =
  callOn @Go do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        -- Private Go -> Rust call over Unix socket (never exposed to HTTP)
        digestHex <- callOn @Rust (liftOnEffect (RustCrypto.signPayloadNative docId payload))
        pure (SignedDoc { docId, digestHex, byteLen: bytesLength payload })
      _ ->
        pure (AuthRequired ("missing bearer token on " <> ctx.path))
```

Only blocks called from `Browser` become public HTTP/WebSocket endpoints. Internal workers stay strictly private on local Unix sockets, and invalid call directions (like calling `@Browser` from a server, or calling `@PHP` directly from a browser) are rejected at compile time.

### 4. Typed streams, stateful libraries, large buffers, and tests

**Streaming typed values** across runtimes (over Unix sockets, TCP, or WebSocket) uses `callStreamOn`:

```purescript
callStreamOn @Rust
  (\sink -> do
    emit sink { seq: 1, tag: "alpha", score: 1.5 }
    emit sink { seq: 2, tag: "beta",  score: 2.25 }
  )
  (\row ->
    liftOnEffect (log ("received #" <> show row.seq <> ": " <> row.tag))
  )
```

Four small helpers cover the rest of day-to-day needs:

- **`Omni.Resource`**: keep expensive objects warm in a worker across calls (a headless browser, a database pool, a loaded model), with `resourceWithClose` destructors run cleanly on shutdown.
- **`Omni.Handle`**: keep native objects in memory on one runtime and pass only an opaque `Int` handle across boundaries (`Handle JS StagedPdf` can only be dereferenced back inside `On JS`).
- **`Omni.Shm`**: share multi-megabyte buffers between co-located runtimes via POSIX `mmap` (`withShm`), sending only a ~58-byte descriptor over the Unix socket.
- **`Omni.Test`**: run multi-tier `callOn` and `callStreamOn` logic directly in memory (`omnipurs test`) with zero worker processes or sockets.

You can also compile pure PureScript GPU compute kernels alongside your server/browser code by listing `wgsl_kernels = "GpuKernel:stepValue"` in `omnipurs.toml` (powered by `purwgsl`).

---

## How it works

```text
Standard PureScript 0.15 (works with purs and your editor LSP)
  |
  v
1. Type-check once        -> embedded `mu` checks the whole workspace in memory
2. Split & generate wire  -> lifts each `callOn` / `callStreamOn` block, validates types,
                             synthesizes binary codecs, and slices FFI per target
3. Build in parallel      -> compiles only the targets you use (skips unchanged slices)
4. Run locally over UDS   -> starts workers in dependency order, checks readiness,
                             and connects peers directly over Unix sockets
```

Everything is standard PureScript 0.15 syntax. Pure functions compile to every target, so moving a pure helper from JS to Rust is literally moving it inside `callOn @Rust`. If you accidentally capture a closure or an unexecuted `Effect` across a runtime boundary, `omnipurs` fails at compile time with a clear error instead of crashing at runtime.

---

## Deploying to production

Running multiple runtimes does **not** require a microservice architecture or a complex orchestrator. From the outside (Docker, Docker Swarm, Kubernetes, Fly.io, Cloud Run, Render), your application looks like **one ordinary container**:

```text
  Clients / Load Balancer / Kubernetes Service
                     |
                HTTP :8080  (+ /healthz :8081)
                     |
  +------------------v----------------------------------------------+
  |  Single Docker / Kubernetes container                           |
  |                                                                 |
  |  PID 1: `omnipurs serve /app` (launches one binary per target)  |
  |                                                                 |
  |  +------------+   /tmp/omnipurs/rust.sock    +---------------+  |
  |  |  omni-go   |<============================>|   omni-rust   |  |
  |  | (frontend) |                              |   (worker)    |  |
  |  +---+----+---+                              +-------^-------+  |
  |      |    |                                          |          |
  |      |    +---- /tmp/omnipurs/php.sock ----+         |          |
  |      |                                     v         | (UDS)    |
  |      | /tmp/omnipurs/js.sock        +------+---------+-------+  |
  |      v                              |        php pool        |  |
  |  +------------+                     |       (workers)        |  |
  |  |  node js   |                     +------------------------+  |
  |  |  (worker)  |                                                 |
  |  +------------+                                                 |
  |                                                                 |
  |  All inter-language calls stay 100% inside the container        |
  |  over private Unix sockets (zero internal network hops).        |
  +-----------------------------------------------------------------+
```

When you run `omnipurs build --release`, `omnipurs` creates a self-contained `.omnipurs/dist/` folder containing:
- the `omnipurs` binary itself,
- the compiled binaries/bundles for **only the runtimes your code actually uses**,
- a portable `build-manifest.json`.

Drop that folder into a **5-line Dockerfile**:

```dockerfile
FROM debian:bookworm-slim
WORKDIR /app
COPY .omnipurs/dist /app
ENV OMNI_RUN_DIR=/tmp/omnipurs OMNI_HEALTHZ_ADDR=:8081
ENTRYPOINT ["/app/omnipurs", "serve", "/app"]
```

Inside that single container, `omnipurs serve` acts as PID 1:
- boots only your active runtimes in dependency order and waits for each worker's readiness ping,
- routes calls over local Unix sockets inside `/tmp/omnipurs` (works with non-root users and `readOnlyRootFilesystem`),
- manages multi-process PHP worker pools (`php_pool_size`, `php_max_requests`) with automatic recycling,
- restarts crashed workers with backoff (and marks the container unhealthy on crash loops),
- exposes `GET /healthz` and `omnipurs healthcheck` for Docker, Docker Swarm/Portainer, Kubernetes, Fly.io, Cloud Run, or Render,
- drains and shuts down every runtime in reverse order on `SIGTERM`.

Need ready-to-use deployment files? `omnipurs emit docker` generates a multi-stage `Dockerfile` + `docker-compose.yml`, and `omnipurs emit k8s` generates a Kubernetes `Deployment` + `Service` (plus an optional multi-container sidecar `Pod` sharing an `emptyDir` socket volume).

---

## Try it

Four runnable examples are included in [`examples/`](examples/):

| Example | What it shows |
| --- | --- |
| [`examples/invoice-pipeline`](examples/invoice-pipeline/README.md) | 4-runtime direct mesh (`Go -> PHP -> Rust`), warm `Omni.Resource` + typed `Handle` on Node.js, pure PureScript + native crypto on Rust (zero external deps) |
| [`examples/real-libs`](examples/real-libs/README.md) | Real native extensions working together: PHP GD + libsodium -> Rust PNG parser -> Node.js Brotli + Ed25519 -> Go |
| [`examples/fullstack-browser`](examples/fullstack-browser/README.md) | Full-stack `Browser <-> Go` (binary HTTP/WebSocket + Bearer auth) `<-> Rust` (private Unix socket), zero manual JSON |
| [`examples/docker-deploy`](examples/docker-deploy/README.md) | Single-container production layout, PHP worker pool (`size = 2`) with recycling, generated `Dockerfile`, `docker-compose.yml`, and Kubernetes YAML |

With `mu`, `gopurs`, `purust`, `purjs`, `phpurs`, and `purwgsl` checked out next to `omnipurs` (and `go`, `cargo`, `node`, `php` on `PATH`):

```bash
cd omnipurs
make build     # compile the native omnipurs binary
make inspect   # inspect call boundaries, narrowed captures, and perf hints
make poc       # build and run examples/invoice-pipeline across Go, Rust, JS, and PHP
make test      # run all 13 end-to-end test suites
```

### CLI overview

```bash
./bin/omnipurs init my-app                         # create a 4-runtime starter project
./bin/omnipurs inspect examples/invoice-pipeline   # show call graph, captures, and perf hints
./bin/omnipurs run examples/real-libs --trace      # build and run with [ipc] latency traces
./bin/omnipurs dev examples/fullstack-browser      # watch files and hot-reload only changed runtimes
./bin/omnipurs test tests/dx-suite                 # run multi-tier unit tests in memory
./bin/omnipurs build examples/docker-deploy --release  # build + stage self-contained .omnipurs/dist/
./bin/omnipurs serve examples/docker-deploy/.omnipurs/dist
./bin/omnipurs healthcheck                         # probe all running workers
./bin/omnipurs emit docker examples/docker-deploy  # generate Dockerfile + docker-compose.yml
./bin/omnipurs emit k8s examples/docker-deploy     # generate Kubernetes manifests
```

<details>
<summary>See sample <code>omnipurs inspect</code> and <code>[ipc]</code> trace output</summary>

```text
omnipurs inspect
  Entry:        Main (go)
  Call graph:   go -> rust | go -> js | go -> php | php -> rust
  Start order:  rust -> js -> php -> go
  Schema hash:  e3f28ecee7f4eb154e1b1fa59658e76095b64c604d9ba3b1642db6936e17050f
  Endpoints (5):
    [rust#1] Main.purs:37  (php -> rust)  captures: (invoice.country :: Country, invoice.subtotalCents :: Int) -> { ... }
    [php#1]  Main.purs:36  (go -> php)    captures: (invoice :: { ... }) -> { ... }
    [js#1]   Main.purs:43  (go -> js)     captures: (rendered.html :: String) -> { handle :: Int, renderCount :: Int }
    [js#2]   Main.purs:47  (go -> js)     captures: (staged.handle :: Int) -> Bytes
    [rust#2] Main.purs:52  (go -> rust)   captures: (pdfBytes :: Bytes) -> { ... }
```

Warm local Unix socket timings on the second invoice:

```text
[ipc] php -> rust#1 (Main.purs:37) in=5B out=63B 0.04ms
[ipc] go -> php#1 (Main.purs:36) in=86B out=452B 0.12ms
[ipc] go -> js#1 (Main.purs:43) in=367B out=8B 0.10ms
[ipc] go -> js#2 (Main.purs:47) in=4B out=558B 0.08ms
[ipc] go -> rust#2 (Main.purs:52) in=558B out=186B 0.11ms
```

</details>

See [`docs/architecture.md`](docs/architecture.md) for wire format details, security hardening, and environment variables, and [`todo.md`](todo.md) for the roadmap.

## License

[MIT](LICENSE)
