<p align="center">
  <img src="assets/octopurs-logo-badge.svg?v=3a602a45" alt="octopurs" width="160" />
</p>

<h1 align="center">🐙<br>octopurs (beta)</h1>

<blockquote align="center">
  <em>– "Is it mere RPC?"</em><br>
  <em>– "No, Sire, it's a Revolution."</em><br>
  <sub><a href="https://en.wikipedia.org/wiki/Fran%C3%A7ois_Alexandre_Fr%C3%A9d%C3%A9ric,_duc_de_La_Rochefoucauld-Liancourt">La Rochefoucauld-Liancourt</a> (allegedly)</sub>
</blockquote>
<br>
<p align="center">
  1. Take your <a href="https://github.com/purescript/purescript">PureScript</a> codebase.<br><br>
  2. Compile it to <strong>Go <em>and</em> Rust <em>and</em> JS <em>and</em> PHP <em>and</em> Python <em>and</em> .NET <em>and</em> Java <em>and</em> Ruby</strong> (all 8 arms, plus Erlang/BEAM &amp; WebGPU)...<br>
  <sub>Not <em>or</em>: really all at once, if you wish.</sub><br><br>
  3. And run. Each language does what it does best, under one type system, launched as one binary.<br>
  <sub>Only the runtimes you call are built and started.</sub>
</p>
<br>
<p align="center">
  Any lib from any ecosystem · Progressive language migrations (FFI file by FFI file) · Zero microservices
</p>

---

Calling another language is mere RPC when you have to maintain `.proto` files, hand-written JSON glue, and separate services yourself. When you write **one typed program** and let the compiler wire every boundary behind the scenes, it feels like a **single language**.

**octopurs** is a multi-tier compiler and runtime supervisor for PureScript. You write **standard PureScript**, mark where a block should run (for example `call @Go`, `call @Rust`, `call @Java`, `call @DotNet`, or `call @Ruby`), and `octopurs` splits your program across its **8 native arms** plus Erlang/BEAM and WebGPU: Go ([gopurs](https://github.com/0x000000000000000000001/gopurs)), Rust ([purust](https://github.com/0x000000000000000000001/purust)), Node.js and Browser ([purjs](https://github.com/0x000000000000000000001/purjs)), PHP ([phpurs](https://github.com/0x000000000000000000001/phpurs)), Python 3.12+ ([pypurs](https://github.com/0x000000000000000000001/pypurs)), .NET / C# & F# ([sharpurs](https://github.com/0x000000000000000000001/sharpurs)), Java / JVM ([javapurs](https://github.com/0x000000000000000000001/javapurs)), Ruby 3.3+/4.x + YJIT ([puruby](https://github.com/0x000000000000000000001/puruby)), Erlang / BEAM ([purescript-backend-erl](https://github.com/id3as/purescript-backend-erl)), and WebGPU ([purwgsl](https://github.com/0x000000000000000000001/purwgsl)).

At runtime, **one binary** starts, wires, supervises, and shuts down **dedicated workers** for only the runtimes your code actually calls. Peers talk directly over local binary transport (**~2 µs** POSIX `mmap` rings between Go and Rust, **~24 µs** with Ruby + YJIT, **~22-60 µs** on OTP, **~33 µs** with .NET, **~61 µs** with Java Virtual Threads, **~0.05-0.1 ms** Unix sockets with JS/PHP/Python) with shared ADTs, native libraries, timeouts, cancellation, and streaming backpressure.

Just as importantly, `octopurs` unlocks invisible **Strangler Fig migrations** in every direction: move a PureScript app across runtimes one FFI file at a time, or introduce typed PureScript into an existing PHP, JS/TS, Go, Rust, Java/JVM, .NET (C#/F#), or Ruby/Rails codebase with **no big-bang rewrite**, ending on one native binary or any **permanent polyglot mix** (see the [Migration Guide](docs/migration-guide.md)).

![Single Docker or Kubernetes container supervised by octopurs serve as PID 1, running one process per active language (Go, Node.js, PHP pool, Rust) communicating privately over local Unix Domain Sockets.](assets/container-architecture.svg?v=bbe58439)

---

## In action: live in production

`octopurs` is not a toy benchmark. It runs **live in production** on [books.actualitte.com](https://books.actualitte.com) (public codebase: [`b8x.pub`](https://github.com/0x000000000000000000001/b8x.pub)), a **2,700+ module** PureScript event-sourced web application hosted on a single **2 vCPU / 8 GB RAM** VPS with **5 active runtimes** collaborating inside one API container ([`octopurs.toml`](https://github.com/0x000000000000000000001/b8x.pub/blob/main/octopurs.toml)):

- **Go (`gopurs`, default server/CLI runtime):** moved off Node.js via Strangler Fig (A1 -> A2) with **zero changes to business logic**, now orchestrating HTTP, PostgreSQL, RabbitMQ, background workers, and HTML excerpt/DOM healing (eliminating `jsdom` from server boot). Even on a mostly I/O-bound app vs already-optimized Node.js (`purjs`), flipping the default to Go delivered **3x to 5.7x higher throughput** (`3.0x` on `/ping`, `3.2x` on Postgres queries, `3.4x` on disk cache hits, `5.7x` on HTML/regex work), **~7x faster startup**, **~2x to 5x lower RAM**, and steadier p99 latency under concurrency.
- **Rust (`purust`, `callAff @Rust`):** computes HTTP ETag `xxhash64` digests (1.0 MB binary, direct `Go <-> Rust` over POSIX `mmap` rings; **~0.06 ms** over UDS from Node.js).
- **PHP (`phpurs`, `callAff @PHP`):** encrypts and verifies PASETO v3.local sessions via `ParagonIE\Paseto` (**~0.09 ms** warm UDS, seamlessly reading cookies originally issued by Node.js).
- **Python (`pypurs`, `callAff @Python`):** runs ONNX semantic embeddings for `pgvector` search inside a warm worker.
- **Node.js (`purjs`, lazy `@JS`) & Browser JS (Halogen):** Node.js stays lazy-loaded for a few npm-only libraries, while the Halogen browser UI builds from the exact same repository with **`0` IPC endpoints** and zero worker overhead.

You also keep your existing dev and CI workflows untouched. Below is `b8x`'s full **288-test integration suite** (live PostgreSQL + multi-runtime calls) running as a single command, passing **288/288 in 11.45s**:

<p align="center">
  <img src="assets/b8x-polyglot-tests.gif?v=b9ffee26" alt="Running the full 288-test b8x PureScript suite as usual while octopurs transparently executes Go, Rust, and PHP calls over local Unix sockets alongside Node.js" width="800" />
</p>

> **Lazy vs eager startup:** `--cli` runs in **lazy mode**, spawning each worker only on its first call so commands like `--help` stay instant; every call after that runs at **~0.05-0.1 ms** over warm Unix sockets.
>
> Servers and containers (`octopurs serve` / `octopurs run`) default to **eager mode**: every active worker starts and passes its readiness ping up front, while `GET /healthz` stays `503 {"status":"starting"}` until **every runtime is ready** (`200 ok`). See [Startup modes & readiness](docs/architecture.md#5-production-deployment-startup-modes--environment-variables).

---

## Try it and delete it (no global install)

Install into a temporary folder without touching `~/.octopurs`, `~/.local/bin`, or your `PATH`:

```bash
mkdir -p /tmp/octopurs-try && cd /tmp/octopurs-try
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | OCTOPURS_INSTALL_DIR="$PWD" sh
./octopurs init hello
```

Run (compiles the active runtimes in parallel and executes them over local Unix sockets):

```bash
./octopurs run hello
```

> **Prerequisites:** install only the system runtimes you want to combine (`go`, `cargo`, `node`, `php`, and optionally `erl`/`erlc`, `python3.12+`, JDK 17/21+ `java`/`javac`, `.NET SDK` `dotnet`, or Ruby 3.3+/4.x `ruby`; Node.js 20+ is used by the portable compiler bundle). Only have Go and Node.js? Scaffold and run just those two with `./octopurs init hello-go-js --targets go,js && ./octopurs run hello-go-js`.

Clean up everything afterwards:

```bash
cd ~ && rm -rf /tmp/octopurs-try
```

## Install

Install (or update) `octopurs` globally (unpacks the standalone bundle into `~/.octopurs` and links `~/.local/bin/octopurs`, with zero sibling repo checkouts required):

```bash
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | sh
octopurs doctor
octopurs init hello && octopurs run hello
```

<details>
<summary>Pin a version, install from a local archive, use Homebrew, or build from source</summary>

```bash
# Pin a specific release version (install.sh verifies SHA-256 automatically)
curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | OCTOPURS_VERSION=0.14.0 sh

# Build and install a self-contained bundle locally (--mode portable or --mode native)
make release-bundle
sh install.sh --from-archive dist/octopurs-*.tar.gz
```

A Homebrew formula template is included in [`Formula/octopurs.rb`](Formula/octopurs.rb), and tagged releases (`v*`) are packaged automatically by [`.github/workflows/release.yml`](.github/workflows/release.yml).

</details>

---

## Why?

### 1. Combine any ecosystem without microservices

Take what each language does best, without the trade-offs: **Go** for servers, **Rust** for raw speed, **JS** for the frontend, **PHP** for battle-tested extensions, **Python** for AI/ML, **.NET (C# & F#)** for NuGet & enterprise workloads, **Java (JVM)** for enterprise libraries & Virtual Threads, **Ruby (+YJIT)** for Rails & RubyGems, **Erlang** for OTP concurrency, and **WGSL** for the GPU. All in one PureScript codebase.

Every ecosystem has libraries nobody wants to rewrite:

- **Go** (via [`gopurs`](https://github.com/0x000000000000000000001/gopurs)) has `net/http`, `aws-sdk-go`, `client-go`, and all of pkg.go.dev.
- **Rust** (via [`purust`](https://github.com/0x000000000000000000001/purust)) has `ed25519-dalek`, `zstd`, `tantivy`, `polars`, and all of crates.io.
- **Node.js** (via [`purjs`](https://github.com/0x000000000000000000001/purjs)) has `Playwright`, `Shiki`, and all of npm.
- **PHP** (via [`phpurs`](https://github.com/0x000000000000000000001/phpurs)) has `Imagick`, `GD`, `Twig`, `ParagonIE\Paseto`, and decades of mature extensions.
- **Erlang / BEAM** (via id3as's [`purescript-backend-erl`](https://github.com/id3as/purescript-backend-erl)) has OTP actors, ETS, fault tolerance, binary matching, and **NIF-free `@Rust` calls** over ~22-60 µs local UDS.
- **Python** (via [`pypurs`](https://github.com/0x000000000000000000001/pypurs)) has `NumPy`, `PyTorch`, `Polars`, `scikit-learn`, and the full AI/ML ecosystem (with automatic `.venv` / `uv` detection).
- **Java / JVM** (via [`javapurs`](https://github.com/0x000000000000000000001/javapurs)) has JDBC, Spring/Kafka/Lucene/PDFBox/Maven JARs (`java_classpath`), `BigDecimal`, and automatic JDK 21+ Virtual Threads.
- **.NET / C# & F#** (via [`sharpurs`](https://github.com/0x000000000000000000001/sharpurs)) has the entire NuGet ecosystem (`sharp.packages.props`), `System.Security.Cryptography`, `decimal`, and first-class interoperability between **both C# (`.cs`) and F# (`.fs`) FFI** inside the same `@DotNet` worker.
- **Ruby 3.3+/4.x + YJIT** (via [`puruby`](https://github.com/0x000000000000000000001/puruby)) has Rails/ActiveRecord, Sidekiq, RubyGems/Bundler (`Gemfile`), `BigDecimal`, and automatic `--yjit` JIT acceleration over ~24 µs local UDS.

Normally, combining two or three ecosystems forces you into microservices, REST glue, `.proto` schemas, or message brokers just to call another language. With `octopurs`, everything stays in **one repository**, type-checked as a single program, and shipped as **one container or binary**. Brokers like RabbitMQ remain focused on what they excel at: **long-running async jobs**, not everyday cross-library calls.

> **Modern native rewrites already do this.** When tools like **TypeScript 7 (`tsgo`, Go)**, **esbuild (Go)**, or **Oxlint / Rolldown (Rust)** move a core compiler to native code, they still need to run existing JS/npm plugins, so every team hand-builds the same out-of-process binary IPC bridge to Node.js.
>
> `octopurs` turns that real-world pattern into a **typed compiler feature** across Go, Rust, Node.js, PHP, Erlang, Python, Java, .NET (C# & F#), Ruby (+YJIT), and Browser, with **zero protocol glue** and lazy activation so unused runtimes cost **0 ms**.

Because splitting happens on PureScript's typed IR before code generation, **more languages can join over time** (Zig, Swift, and others) as new backends mature.

#### Supported targets

| Target | Tag (`target` value) | Compiler | Roles | Transport | What it shines at |
| --- | --- | --- | --- | --- | --- |
| **Go** | `@Go` (`go`) | [`gopurs`](https://github.com/0x000000000000000000001/gopurs) | Entrypoint, `@Server`, Worker | ~1.8 µs SHM ring (`Go <-> Rust`); UDS / TCP; HTTP / WS / SSE | Fast builds, `net/http`, `aws-sdk-go`, `client-go`, cloud/ops SDKs |
| **Rust** | `@Rust` (`rust`) | [`purust`](https://github.com/0x000000000000000000001/purust) | Entrypoint, `@Server`, Worker | ~4.2 µs SHM ring (`Rust <-> Go`); UDS / TCP; HTTP / WS / SSE | Zero-GC raw speed, `ed25519-dalek`, `zstd`, `polars`, `tantivy`, `ParAff` |
| **Node.js** | `@JS` (`js`) | [`purjs`](https://github.com/0x000000000000000000001/purjs) | Entrypoint, `@Server`, Worker | ~0.1 ms UDS / TCP; HTTP / WS / SSE | `Playwright`, `Shiki`, full npm ecosystem, instant incremental JS builds |
| **Browser** | `@Browser` (`browser`) | [`purjs`](https://github.com/0x000000000000000000001/purjs) | Frontend | Binary HTTP, WS & SSE (`@Server`) | Any UI library (Halogen, React, Elmish), zero-Node ES module bundle |
| **PHP** | `@PHP` (`php`) | [`phpurs`](https://github.com/0x000000000000000000001/phpurs) | Entrypoint, Worker (pooled) | ~0.1 ms UDS / TCP | `Imagick`, `GD`, `Twig`, `libsodium`, Composer & legacy Laravel/Symfony apps |
| **Erlang / BEAM** | `@Erlang` (`erlang`) | [`purescript-backend-erl`](https://github.com/id3as/purescript-backend-erl) *(by id3as)* | Entrypoint, Worker | ~22-60 µs UDS / TCP (OTP `gen_tcp`) | OTP actors & supervision, ETS, fault tolerance, binary matching, NIF-free `@Rust` |
| **Python 3.12+** | `@Python` (`python`) | [`pypurs`](https://github.com/0x000000000000000000001/pypurs) | Entrypoint, Worker | ~0.1-0.2 ms UDS / TCP | NumPy, PyTorch, Polars, AI/ML & data science, `.venv` / `uv`, `asyncio` `Aff` |
| **Java / JVM** | `@Java` (`java`) | [`javapurs`](https://github.com/0x000000000000000000001/javapurs) | Entrypoint, Worker | ~61 µs p50 warm UDS / TCP (JDK 21+ Virtual Threads) | JDBC, Maven/Gradle JARs (`java_classpath`), `BigDecimal`, enterprise JVM libraries |
| **.NET (C# & F#)** | `@DotNet` (`dotnet`) | [`sharpurs`](https://github.com/0x000000000000000000001/sharpurs) | Entrypoint, Worker | ~33 µs p50 warm UDS / TCP (async `Task` pool) | Native `.cs` & `.fs` FFI in one worker, NuGet (`sharp.packages.props`), enterprise .NET |
| **Ruby 3.3+/4.x + YJIT** | `@Ruby` (`ruby`) | [`puruby`](https://github.com/0x000000000000000000001/puruby) | Entrypoint, Worker | ~24 µs p50 warm UDS / TCP (`ruby --yjit` warm pool) | Rails & RubyGems/Bundler (`Gemfile`), `BigDecimal`, idiomatic `.rb` FFI, `Octo.Aff.fromAff` |
| **WebGPU / WGSL** | `@WGSL` (`wgsl`) | [`purwgsl`](https://github.com/0x000000000000000000001/purwgsl) | GPU shaders | `.wgsl` + JS layout bridge | Pure PureScript compute, vertex & fragment shaders |

Additional backends can plug into the same uniform `--from-corefn` pipeline: see [`docs/backend-contract.md`](docs/backend-contract.md).

### 2. Progressive Strangler Fig migrations (2x2 matrix, free end-state)

Running your codebase through `octopurs` removes the all-or-nothing wall that normally locks applications to one runtime forever. Whether you start from an existing PureScript app (**Track A**) or an existing PHP, JS/TS, Go, Rust, Java/JVM, .NET (C#/F#), or Ruby/Rails codebase (**Track B**), you can migrate **Inside-Out** (entrypoint untouched) or **Outside-In** (typed PureScript entrypoint in front):

![Progressive 2x2 Strangler Fig migration matrix with octopurs: Track A (existing PureScript app, Inside-Out A1 or Outside-In A2) and Track B (existing non-PureScript codebase, Inside-Out B1 or Outside-In B2), converging to either 100% single native binary or any permanent polyglot mix such as 70% Rust and 30% Go.](assets/strangler-fig-migration.svg?v=5a5c122b)

| Case | Starting point | Direction | How it works |
| --- | --- | --- | --- |
| **A1** | Existing PureScript app | **Inside-Out** | Keep your entrypoint runtime (e.g. `target = "js"`, router/drivers/tests untouched), offload leaf FFI or hot paths via `call @Rust` / `callAff @Go`, and optionally flip the entrypoint later (`A1 -> A2`) ([`a1-inside-out`](examples/ffi-migration/a1-inside-out/)) |
| **A2** | Existing PureScript app | **Outside-In** | Flip `target = "rust"` or `"go"` early so all pure PureScript runs natively right away, isolate unported `.js`/`.php` FFI behind `call` on a local worker, and port them one by one ([`examples/ffi-migration`](examples/ffi-migration/README.md)) |
| **B1** | Existing non-PureScript codebase | **Inside-Out** | Keep the host entrypoint untouched (PHP, JS/TS, Go, Rust, Java/JVM, .NET C#/F#, Ruby/Rails) and compile PureScript domain modules directly as a native library in the host language (`phpurs`, `purjs`, `gopurs`, `purust`, `javapurs --no-main`, `sharpurs --no-main`, `puruby`) ([`b1-inside-out`](examples/strangler-migration/b1-inside-out/)); adopt `octopurs` workers when transitioning to `B2` |
| **B2** | Existing non-PureScript codebase | **Outside-In** | Put a typed PureScript `@Server` (`Go`, `Rust`, or `JS`) entrypoint in front while existing host code stays warm in a local worker (`Octo.Resource`), extract the domain into pure ADTs + `octopurs test`, then port or keep infra ([`examples/strangler-migration`](examples/strangler-migration/README.md)) |

**Free end-state:** converging to a **100% single native binary** (where unused runtimes vanish automatically from build and runtime) is only one option. You can just as cleanly stop at **any permanent polyglot mix** (such as [`step-3-polyglot-rust-go`](examples/ffi-migration/step-3-polyglot-rust-go/) for Rust + Go, Go + PHP, or Node.js + Go/Rust/PHP) with zero microservices. Read the full playbook in [`docs/migration-guide.md`](docs/migration-guide.md).

### 3. How `octopurs` compares

Two families of tools have historically lived apart:

- **Multi-tier languages** (Eliom/OCaml, Links, ScalaLoci, Unison, Electric Clojure, React Server Components) share one type system with no manual RPC glue, but stay tied to a **single language**.
- **Industrial polyglot tools** (gRPC/Protobuf, REST, queues, Wasm/WIT, PyO3/Rustler/CGO/N-API, GraalVM) connect multiple ecosystems, but demand **manual IDLs**, separate microservices, pairwise FFI glue, or a WASI/VM subset.

`octopurs` bridges both worlds in one codebase compiling to **real native runtimes** (**~2 µs p50** SHM rings between Go and Rust, **~0.1 ms** UDS with JS/PHP, **0% idle CPU**, full **OS crash isolation**). It is also explicit about where other tools win: nanosecond inner loops belong in one target (or in-process FFI like PyO3/CGO), cross-datacenter team boundaries still belong to gRPC or queues, and `octopurs` itself is still young.

| Criterion | **octopurs** *(PureScript)* | gRPC / REST / Queues | Wasm Components (WIT) | Multi-tier *(Eliom, Electric, RSC)* | FFI bridges *(PyO3, Rustler, CGO, N-API)* | Polyglot VM *(GraalVM)* |
| --- | --- | --- | --- | --- | --- | --- |
| **Zero manual IDL (`.proto`, `.wit`, JSON DTOs)** | 🟢 Generated from typed IR | 🔴 Manual schemas & glue | 🟠 Manual `.wit` files | 🟢 Shared types | 🔴 Manual bindings per pair | 🟠 Interop bridge types |
| **Real native ecosystems (Go, Rust, Node, PHP, Python, .NET, Java, Ruby, Erlang, GPU)** | 🟢 Full native runtimes & libs | 🟢 Any language | 🟠 WASI subset only | 🔴 Single language | 🟠 2 languages per bridge | 🟠 JVM/Truffle langs only |
| **Single binary / container (no microservices)** | 🟢 PID 1 + local SHM/UDS | 🔴 Separate services & ops | 🟢 Single host runtime | 🟢 Single app | 🟢 Single process | 🟢 Single JVM |
| **Full-stack Browser + typed server push** | 🟢 Binary HTTP, WS & SSE | 🟠 Needs BFF / gateway | 🟠 Client WASM (no push) | 🟢 Built-in | 🔴 Backend only | 🔴 Backend only |
| **Progressive runtime migration (Strangler Fig)** | 🟢 [2x2 matrix (A1/A2/B1/B2)](#2-progressive-strangler-fig-migrations-2x2-matrix-free-end-state) | 🟠 Service-by-service rewrite | 🟠 Module-level only | 🔴 Same runtime only | 🟠 One-way native extensions | 🟠 JVM-centered |
| **Sub-microsecond in-process calls** | 🟢 / 🟡 ~2 µs SHM ring (Go <-> Rust); ~0.1 ms UDS (JS/PHP) | 🔴 Network hops | 🟢 Near-native | 🟢 In-process | 🟢 Nanosecond C-ABI | 🟢 In-process |
| **Battle-tested maturity** | 🟠 Young WIP | 🟢 Industry standard | 🟠 Evolving standard | 🟢 / 🟡 Varies | 🟢 Mature | 🟢 Mature |

---

## Learn by example

### 1. Start small: offload one function to Rust (or benchmark against Go)

You do not need to rewrite your application to use `octopurs`. If you already have a PureScript app using `Aff` (or any `MonadAff`) on JS, Go, or Rust, calling into another runtime takes **one line** with `Octo.Aff`. You can freely mix **pure PureScript** (compiled natively on whichever target you pick) and **native FFI** in the same block:

`src/Main.purs`
```purescript
module Main where

import Prelude

import BufferOps as BufferOps
import Effect (Effect)
import Effect.Aff (launchAff_)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Octo (Bytes, Go, Rust, On, bytesFromUtf8, bytesLength)
import Octo.Aff (callAff)

data BufferOp
  = XorMask Int      -- handled by sibling native FFI (.rs on Rust, .go on Go)
  | SizeScore Int    -- handled by pure PureScript compiled natively on the target

-- Pure PureScript (zero FFI): compiled natively to whichever runtime runs it
sizeScore :: Int -> Bytes -> Int
sizeScore factor payload = bytesLength payload * factor + 7

-- Polymorphic in the target runtime `t`: `@Rust` vs `@Go` picks where it runs
runOp :: forall t. BufferOp -> Bytes -> On t Int
runOp op payload = case op of
  XorMask mask     -> liftEffect (BufferOps.xorAndChecksum mask payload)
  SizeScore factor -> pure (sizeScore factor payload)

-- Ordinary PureScript entry point (compiled to Go with `--target go`)
main :: Effect Unit
main = launchAff_ do
  let payload = bytesFromUtf8 "hello octopurs"

  -- 1) Run on Rust (compiles pure PureScript + src/BufferOps.rs into the Rust worker)
  rsChecksum <- callAff @Rust (runOp (XorMask 42) payload)

  -- 2) Want to compare performance or switch to Go?
  --    Drop src/BufferOps.go next to src/BufferOps.purs and change one tag
  --    (runs directly in-process on Go with zero IPC):
  goChecksum <- callAff @Go (runOp (XorMask 42) payload)

  liftEffect (log ("rust=" <> show rsChecksum <> " go=" <> show goChecksum))
```

Because `runOp` is polymorphic (`forall t. ... -> On t Int`), changing `@Rust` to `@Go` switches which runtime builds and executes the block (and which sibling FFI file gets pulled into that slice). You can benchmark two ecosystems side by side or move a hot path by editing a single tag.

The FFI binding is a small `.purs` interface with one sibling implementation per target you want to run it on:

`src/BufferOps.purs`
```purescript
module BufferOps (xorAndChecksum) where

import Effect (Effect)
import Octo (Bytes)

foreign import xorAndChecksum :: Int -> Bytes -> Effect Int
```

`src/BufferOps.rs` *(compiled only into the Rust worker)*
```rust
pub fn xorAndChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
```

`src/BufferOps.go` *(optional: add only if you also want to run or benchmark `callAff @Go`)*
```go
package bufferops

func XorAndChecksum(mask int64, data []byte) int64 {
    m := byte(mask & 0xff)
    var acc int64
    for _, b := range data {
        acc = (acc + int64(b^m)) & 0x7fffffff
    }
    return acc
}
```

Native files only touch idiomatic primitive types (`i64`/`int64`, `&[u8]`/`[]byte`, since `Octo.Bytes` is an alias for `Uint8Array`). ADT pattern matching and business logic stay in PureScript, so you never expose ADT layouts or callbacks inside `.rs`, `.go`, `.js`, or `.php` files.

#### How `On t`, `call` vs `callAff`, and FFI safety fit together

Think of `On t a` as a lightweight **effectful async monad** tagged with the runtime `t`: effectful because cross-runtime calls perform IPC (and support `liftEffect`), and async because socket I/O never blocks. Unlike `Aff`, it omits fiber cancellation trees and `purescript-aff` dependencies so the exact same type compiles uniformly across **Go, Rust, Node.js, PHP, Erlang, Python, Java, .NET, Ruby, and Browser**.

Inside `On t`, you still have `liftEffect`, `call @Other`, `callAndForget`, `throw` / `catch`, `par2` / `parAll`, and `withTimeout`. Whenever you want `Aff`'s full ecosystem (or already have an `Aff` / `MonadAff` codebase), bridge in either direction in **one line** via `Octo.Aff` (`callAff` / `toAff` / `fromAff`).

Four practical patterns cover every case:

- **Pure vs effectful FFI:** `foreign import` does not require `Effect`. For pure functions (compression, hashing, parsing), type them directly as `Bytes -> Int -> Bytes` and call them with `pure` or `let`. Use `Effect` + `liftEffect` only for I/O or side effects.
- **Locking a library to one target:** never put `On Rust` directly on `foreign import` (that would force your `.rs` file to build PureScript continuations). Keep `foreign import ...Impl` **private** and export a one-line `On Rust` wrapper:

  ```purescript
  -- src/RustZstd.purs
  module RustZstd (compress) where  -- compressImpl is NOT exported

  import Prelude
  import Octo (Bytes, On, Rust)

  foreign import compressImpl :: Bytes -> Int -> Bytes

  -- Locked to Rust: `call @Go (RustZstd.compress pdf 3)` fails immediately in purs / LSP
  compress :: Bytes -> Int -> On Rust Bytes
  compress bytes level = pure (compressImpl bytes level)
  ```

- **Polymorphic vs concrete targets:** use `forall t. ... -> On t a` when you want to switch targets with one tag; use concrete `On Rust` / `On PHP` / `On JS` when wrapping a single-ecosystem library.
- **Compile-time checks (`purs` LSP + `octopurs`):**
  - `call` runs inside `On from`; `callAff` runs inside `Aff` / `MonadAff`. Passing `On Rust` to `call @Go` or crossing a forbidden boundary (`Browser -> PHP`, `Browser -> WGSL`, `Go -> Browser`) fails immediately in both `purs` / LSP and `octopurs` via `CanCall from to` (`OctoPlacementError`). Use `runMain @Go` (or `runMain @Browser`) at your entry point so the compiler knows the starting runtime.
  - Wire-level violations (such as capturing a closure or an unexecuted `Effect` across a socket) fail right after type-checking in `octopurs` (`OctoWireError`).

`octopurs.toml` is optional: `octopurs build --main Main --target go` (or `js`, `rust`, `php`, `erlang`, `python`, `java`, `dotnet`, `ruby`) auto-detects `go.mod`, `Cargo.toml`, `package.json`, `composer.json` (`vendor/autoload.php`), `rebar.config`, `pyproject.toml` / `.venv`, `java_classpath`, `sharp.packages.props`, and `Gemfile`, skipping unchanged runtimes on rebuild.

### 2. Combine multiple ecosystems in one function

Need PHP, Rust, Node.js, and Go to collaborate on one request? Write it as straight-line PureScript:

```purescript
publishReport :: Report -> On Go PublishedAsset
publishReport report = do
  -- PHP resizes the cover with Imagick, calls Rust directly for stats, and renders Twig
  html <- call @PHP do
    cover   <- Imagick.resizeAndWatermark report.coverImage { width: 1200, quality: 85 }
    metrics <- call @Rust (Polars.summarizeRows report.rows)
    Twig.render "report.html.twig" { title: report.title, cover, metrics }

  -- Node.js highlights code with Shiki and prints a PDF via a warm Playwright browser
  pdf <- call @JS do
    highlighted <- Shiki.highlightHtml html "github-dark"
    Playwright.htmlToPdf highlighted "A4"

  -- Rust compresses and signs the PDF in one local socket round-trip
  bundle <- call @Rust do
    let archive = Zstd.compress pdf 3
    sig <- Ed25519.sign archive "prod-2026"
    pure { archive, sig }

  -- Go uploads to S3 and returns a typed PureScript record
  url <- S3.putObject "reports-bucket" (report.id <> ".pdf.zst") bundle.archive
  pure { url, signature: bundle.sig }
```

Runtimes talk **directly** to each other over Unix sockets (`PHP -> Rust` never bounces back through Go). When a block only reads one or two fields of a large record (like `report.rows` or `report.title`), the compiler automatically **narrows the capture** so only those fields cross the wire.

### 3. Full-stack Browser <-> `@Server` with built-in WebSocket & SSE push

Use the exact same `call` syntax from any frontend (Halogen, React, Elmish, or vanilla DOM): `octopurs` emits a standard zero-Node ES module bundle and never interferes with your UI library.

Target **`@Server`** (`server = "go" | "rust" | "js"` in `octopurs.toml` or `--server`) instead of hardcoding a backend language: calls travel automatically over binary HTTP (`POST /_octo/<id>`) or binary WebSocket (`/_octo/ws`), and switching your public gateway between Go, Rust, and Node.js is a **one-line config change** (with zero-IPC in-process calls whenever `On Server` calls its own runtime):

```purescript
data SignOutcome
  = AuthRequired String
  | SignedDoc { docId :: String, digestHex :: String, byteLen :: Int }

signDocument :: String -> Bytes -> On Browser SignOutcome
signDocument docId payload =
  call @Server do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        -- Private Server -> Rust call over Unix socket (never exposed to HTTP)
        digestHex <- call @Rust (liftEffect (RustCrypto.signPayloadNative docId payload))
        pure (SignedDoc { docId, digestHex, byteLen: bytesLength payload })
      _ ->
        pure (AuthRequired ("missing bearer token on " <> ctx.path))
```

Need **real-time server-to-browser push** or **fire-and-forget** work? Both **WebSocket (`/_octo/ws`)** and **Server-Sent Events (`GET /_octo/events`)** work out of the box across Go, Rust, and Node.js gateways, including pushes originating from downstream `@Rust` or `@PHP` workers via an internal Unix-socket relay:

```purescript
data OrderEvent = OrderPaid String Int

orderEvents :: Channel OrderEvent
orderEvents = channel "orders"

-- On Browser: subscribe to typed events (works over WS or SSE automatically)
unsub <- subscribe orderEvents \ev -> liftEffect (renderOrderEvent ev)

-- On @Server (or inside any @Rust / @PHP / @JS / @Go worker):
-- 1. Bind a browser session to a user and topic (keyed by ctx.clientId)
ctx <- getHttpContext
bindClientUser ctx.clientId "alice"
joinClientTopic ctx.clientId "orders"

-- 2. Fire-and-forget server-to-server work (returns immediately without waiting)
callAndForget @PHP (liftEffect (AuditLog.append orderId))

-- 3. Trigger a typed Browser action directly from the server (or from a Rust worker)
callAndForgetFor (User "alice") (liftEffect (toast ("Order " <> orderId <> " confirmed")))

-- 4. Publish typed domain events onto a Channel to any Audience (User / Topic / Client / All)
call @Rust (push orderEvents (Topic "orders") (OrderPaid orderId 4200))
```

Only blocks called from `Browser` become public endpoints. Internal workers stay **strictly private** on local Unix sockets, and invalid directions (like `call @Browser` from a server or calling `@PHP` / `@Erlang` / `@Python` / `@Java` / `@DotNet` / `@Ruby` directly from a browser) fail at **compile time**. For backend or CLI apps without a Browser entry point, `target` can be any server runtime (`go`, `rust`, `js`, `php`, `erlang`, `python`, `java`, `dotnet`, `ruby`, or `server`).

![Browser to Backend trust boundary: Browser calls only public endpoints on a whitelisted Go, Rust, or Node.js gateway over binary HTTP or WebSocket, while internal workers stay private over Unix sockets.](assets/browser-boundary.svg?v=705f06fc)

### 4. Parallelism, deadlines, streams, resources, SHM, and tests

Two complementary parallelism styles fit different workloads cleanly:

- **Multi-runtime fan-out (`Octo`):** `par2`, `par3`, `parAll`, and `parTraverse` run calls concurrently inside `On t` without pulling in `purescript-aff`, propagating `withTimeout`, `isCancelled`, and `HttpContext` automatically across multiplexed Unix sockets:

  ```purescript
  -- Run Rust and Node.js in parallel over multiplexed UDS sockets
  Tuple tax html <- par2 (call @Rust (computeTax order)) (call @JS (renderEmail order))

  -- Scope a 150ms deadline (sends a CANCEL frame 0x04 without dropping the socket;
  -- workers can check `isCancelled` cooperatively)
  res <- catch (withTimeout 150 (call @Rust (heavyJob input))) (\err -> pure fallback)
  ```

- **In-target `Aff` / `ParAff` (`Octo.Aff.fromAff`):** run full `Aff` computations (`Control.Parallel.parTraverse`, `bracket`, `forkAff`, `AVar`) natively inside any target block:

  ```purescript
  -- Standard PureScript Aff function (zero Octo or rayon mention)
  scoreBatch :: Int -> Array Bytes -> Aff (Array Int)
  scoreBatch factor chunks =
    Control.Parallel.parTraverse (\c -> pure (bytesLength c * factor + 7)) chunks

  -- 1 UDS round-trip into Rust, running ParAff work-stealing natively in RAM:
  scores <- callAff @Rust (fromAff (scoreBatch 3 chunks))

  -- Or combine multi-runtime fan-out (2 parallel UDS calls) with internal Rust work-stealing:
  Tuple scores pdf <- par2 (call @Rust (fromAff (scoreBatch 3 chunks))) (call @JS (renderPdf html))
  ```

  One `call` / `callAff` equals **one IPC round-trip**, and no `Aff` or closure ever crosses the wire (`OctoWireError` at compile time). `Octo.Split` compiles the entire `fromAff` block straight into the target binary: input crosses in once, output crosses out once, and everything inside runs **natively in RAM** (for example on `purust-aff`'s multi-core work-stealing pool with **zero socket chatter** and no `rayon` FFI).

**Streaming typed values** across runtimes (Unix sockets, TCP, or WebSocket) uses `callStream` with credit-based backpressure (`OCTO_STREAM_WINDOW`, default `64`), pausing fast producers automatically until consumers catch up:

```purescript
callStream @Rust
  (\sink -> do
    emit sink { seq: 1, tag: "alpha", score: 1.5 }
    emit sink { seq: 2, tag: "beta",  score: 2.25 }
  )
  (\row ->
    liftEffect (log ("received #" <> show row.seq <> ": " <> row.tag))
  )
```

Four small helpers cover the rest of day-to-day needs:

- **`Octo.Resource`:** keep expensive objects warm in a worker across calls (a headless browser, DB pool, or loaded model), with `resourceWithClose` destructors flushed cleanly on shutdown.
- **`Octo.Handle`:** keep native objects in memory on one runtime and pass only an opaque `Int` handle across boundaries (`Handle JS StagedPdf` can only be dereferenced back inside `On JS`).
- **`Octo.Shm` & auto-SHM:** any `Bytes` / `ArrayBuffer` payload `>= 64 KiB` over local Unix sockets automatically upgrades to a shared `mmap` segment across Go, Rust, Python, Java, .NET, Ruby, JS, PHP, and Erlang (`OCTO_SHM_AUTO_BYTES`, `0` to disable; inline on Browser/TCP) with **zero code changes** (~2.2-2.6x faster on 1-4 MiB `Go <-> Rust` and `Go <-> Python` round-trips). Explicit `Octo.Shm.withShm` remains available for manual lifetime control.
- **`Octo.Test`:** run multi-tier `call` and `callStream` logic directly in memory (`octopurs test`) with zero worker processes or sockets.

You can also compile pure PureScript GPU compute kernels alongside your server/browser code by listing `wgsl_kernels = "GpuKernel:stepValue"` in `octopurs.toml` (powered by `purwgsl`).

---

## How it works

![Four-step octopurs pipeline: single type-check via embedded mu, IR splitting and binary codec synthesis, parallel compilation of active targets, and local supervision over Unix sockets.](assets/pipeline-how-it-works.svg?v=4dd0b10e)

Everything is **standard PureScript 0.15** syntax. Pure functions compile to every target, so moving a pure helper from JS to Rust is literally moving it inside `call @Rust`.

Generated binary codecs cover standard PureScript types end to end (`Int`, `Number`, `String`, `Boolean`, `Char`, `Unit`, `Bytes`/`ArrayBuffer`, `Array`, `NonEmptyArray`, `Record`, recursive ADTs, `Variant`, `Map`, `Set`, `Foreign.Object`, `DateTime`/`Instant`, `UUID`, `JS.BigInt`, generic/phantom `newtype`s, and `Handle t a`). Capture a closure or unexecuted `Effect` across a boundary by mistake, and `octopurs` catches it at **compile time** instead of failing in production.

---

## Why PureScript is decisive here

Bartosz Milewski opened *Category Theory for Programmers* with this warning:

![Bartosz Milewski quote from Category Theory for Programmers over the interior of Beauvais Gothic Cathedral: Just like the builders of Europe's great gothic cathedrals we've been honing our craft to the limits of material and structure. There is an unfinished gothic cathedral in Beauvais, France, that stands witness to this deeply human struggle with limitations. It was intended to beat all previous records of height and lightness, but it suffered a series of collapses. Ad hoc measures like iron rods and wooden supports keep it from disintegrating, but obviously a lot of things went wrong. I hope future generations will be as admiring of the programming skills we've been displaying in building complex operating systems, web servers, and the internet infrastructure. And, frankly, they should, because we've done all this based on very flimsy theoretical foundations. We have to fix those foundations if we want to move forward.](assets/beauvais-foundations.png?v=84058be6)

In 1989, Richard Gabriel framed this tension as a duel between **"The Right Thing"** (sound, consistent, principled foundations) and **"Worse is Better"** (shipping whatever spreads fast and patching the cracks forever). For decades, the industry treated "Worse is Better" as an unavoidable law of nature to reach critical mass, even though Gabriel himself later returned to write *Worse Is Better Is Worse*.

`octopurs` is a bet that those days are ending, and **PureScript's foundations** are not incidental to how it works:

- **Why splitting works cleanly:** lifting arbitrary code blocks across Go, Rust, Node.js, PHP, and Erlang in an imperative language full of hidden mutation, raw pointers, or untracked I/O quickly turns into ad-hoc iron rods. In PureScript, **purity**, **explicit effects** (`Effect`, `On t`), and **immutable ADTs** let `Octo.Split` know exactly what crosses the wire, narrow captured records to the exact fields read, reject closures or invalid placements (`CanCall`), and compile identical logic on every target.
- **Act II of PureScript:** PureScript is **no longer confined to JavaScript**. Compiled natively through [`mu`](https://github.com/0x000000000000000000001/mu), [`gopurs`](https://github.com/0x000000000000000000001/gopurs), [`purust`](https://github.com/0x000000000000000000001/purust), [`purjs`](https://github.com/0x000000000000000000001/purjs), [`phpurs`](https://github.com/0x000000000000000000001/phpurs), [`purescript-backend-erl`](https://github.com/id3as/purescript-backend-erl), [`pypurs`](https://github.com/0x000000000000000000001/pypurs), [`javapurs`](https://github.com/0x000000000000000000001/javapurs), [`sharpurs`](https://github.com/0x000000000000000000001/sharpurs), [`puruby`](https://github.com/0x000000000000000000001/puruby), and [`purwgsl`](https://github.com/0x000000000000000000001/purwgsl), it competes directly in the native league (see [`polypurs`](https://github.com/0x000000000000000000001/polypurs#rust) for C/Rust/Go/PHP/Java/.NET/Ruby benchmarks, and [`typurs`](https://github.com/0x000000000000000000001/typurs), a native TypeScript compiler written in PureScript in **~3.5x to ~7.9x fewer lines** than hand-written Go and Rust ports).
- **A drawbridge, not a walled garden:** `octopurs` brings that whole ecosystem together. You get the clarity of **The Right Thing** with **no ecosystem tax**, because every crate, Go module, npm package, PHP extension, Python library, Maven JAR, NuGet package (C# & F#), RubyGem, and OTP module stays one typed `call` away.

## Which language will win in ten years?

**We can afford to find out.**

![Go led yesterday, Rust leads today and Foo could lead tomorrow. In the fourth lane the PureScript camera tracks Rust.](assets/purescript-race.png?v=cb4a95d7)

**The lead changes. The camera keeps pace.** For any given need (raw speed, server concurrency, portability, GPU compute, AI tooling, or 99.99% reliability): Go led yesterday, Rust leads today, and Foo could lead tomorrow. **PureScript is the camera**, and with `octopurs` it tracks several leaders side by side inside the same codebase.

Best of all, **we get to root for everyone.** Any breakthrough in Rust, Go, C, Zig, Erlang, Python, or a language nobody has invented yet can make the exact same PureScript codebase faster or more capable.

- **`N` apps, `1` compiler per target:** PureScript stays concise and decoupled from memory-management contingencies while deterministic compilers handle codegen. With `octopurs`, you never wait for 100% library parity: flip **one hot path or FFI file** at a time while the rest keeps running locally.
- **The hidden cost of rewriting:** next time a stack is being rewritten into Rust or Go, ask: *"Could we write the domain in PureScript and let the compiler emit the Rust and Go?"* Even if an AI translated a codebase overnight, could your team **confidently review a production fix** in that new language the next morning? With `octopurs`, you switch or mix targets without rewriting your app, so the engineers who know the domain keep evolving it in PureScript.

## Why humans and AI move faster in PureScript

Building native systems like [`typurs`](https://github.com/0x000000000000000000001/typurs) and `octopurs` itself revealed an advantage that matters equally to human teams and AI coding agents: **iteration speed**.

- **Zero borrow-checker tax:** get Rust-level native speed through [`purust`](https://github.com/0x000000000000000000001/purust) ([`polypurs`](https://github.com/0x000000000000000000001/polypurs#rust)) while refactoring domain logic, moving a block from `@JS` to `@Rust`, or splitting endpoints in minutes with **no lifetime plumbing** or data races.
- **Smaller context surface:** declarative ADTs cut boilerplate drastically ([`typurs`](https://github.com/0x000000000000000000001/typurs#codebase-size-compared-with-other-native-typescript-rewrites) is **~3.5x smaller** than Go and **~6.6x to ~7.9x smaller** than Rust ports), and `octopurs` eliminates `.proto` files, REST glue, and JSON DTOs. Both humans and LLMs hold far more of the real system in working memory.
- **Go/JS compile speed + Rust hot paths:** a full Rust monolith pays LLVM compile time on every module (`109.17 s` cold on the 2,711-module `b8x` corpus in [`polypurs`](https://github.com/0x000000000000000000001/polypurs#focus-on-b8x-real-world-2700-module-codebase)). Keeping 95% of the app on Go/JS and offloading hot paths to `@Rust` builds the full 4-runtime project in **`15.72 s` cold Release** (**`8.99 s`** `--dev`, **`0.79 s`** incremental, vs `48.21 s` for upstream `purs` JS). **0 ms slice caching** skips `purust`/`cargo` on Go/JS edits, and co-located `Go <-> Rust` calls run at **`~1.8 µs` p50** over lock-free POSIX `mmap` rings with **0% idle CPU** and full crash isolation.
- **High-signal verification loop:** `purs` and your LSP catch type and placement bugs (`CanCall`) as you type; `octopurs` catches wire bugs (`OctoWireError`) before codegen; `octopurs test` runs multi-tier logic in memory in milliseconds; and **0 ms slice caching** skips untouched targets.
- **Clean separation of concerns:** pure domain rules live once in PureScript, low-level optimizations live once in the target compilers, and native FFI files stay thin and primitive.

---

## Deploying to production

Running multiple runtimes does **not** require a microservice architecture. From the outside (Docker, Docker Swarm, Kubernetes, Fly.io, Cloud Run, Render), your application looks like **one ordinary container**.

Run `octopurs package` (shorthand for `octopurs build --release --dist`) to produce a self-contained `.octopurs/dist/` folder containing the `octopurs` binary, compiled artifacts for **only the active runtimes**, and a portable `build-manifest.json`. Drop it into a **5-line Dockerfile**:

```dockerfile
FROM debian:bookworm-slim
WORKDIR /app
COPY .octopurs/dist /app
ENV OCTO_RUN_DIR=/tmp/octopurs OCTO_HEALTHZ_ADDR=:8081
ENTRYPOINT ["/app/octopurs", "serve", "/app"]
```

Need ready-to-use manifests? `octopurs emit docker` generates a multi-stage `Dockerfile` + `docker-compose.yml`, and `octopurs emit k8s` generates a Kubernetes `Deployment` + `Service` (plus an optional multi-container sidecar `Pod` sharing an `emptyDir` socket volume).

### Single-container runtime supervision (PID 1)

Inside that container, `octopurs serve` acts as **PID 1**:

- **Ordered boot:** starts only active runtimes in dependency order (**eager** by default, or `--lazy`) and verifies each worker's `op_id = 0` readiness ping before launching the entry point.
- **Local binary IPC:** routes calls inside `/tmp/octopurs` (automatic **SHM rings** for `Go <-> Rust`, Unix sockets for all peers; works with non-root users and `readOnlyRootFilesystem`).
- **Worker pools & recycling:** manages multi-process pools for PHP, Python, Ruby, and Node.js (`<lang>_pool_size`, `<lang>_max_requests`, `<lang>_max_memory_mb`) with graceful between-request recycling and zero dropped requests.
- **Crash recovery:** restarts crashed workers with backoff while every client runtime (`Go`, `Rust`, `JS`, `PHP`, `Erlang`, `Python`, `Java`, `DotNet`, `Ruby`) evicts stale sockets and **reconnects transparently**.
- **Multi-replica push:** fans out `callAndForgetFor` and `Channel` `push` events across replicas behind a load balancer via the built-in pure-stdlib **Redis RESP2** Pub/Sub bridge (`OCTO_PUSH_BROKER`, optional `AUTH`, origin loop prevention).
- **Observability & tracing:** serves `GET /healthz` (`503 starting` -> `200 ok`), Prometheus `GET /metrics` (worker status, restarts, recycles, RSS memory, uptime, and sub-ms per-endpoint RPC latency histograms across all 9 server runtimes), `octopurs healthcheck`, and automatic **W3C `traceparent` / `tracestate`** OpenTelemetry trace propagation across HTTP, WS, SSE, UDS, TCP, and `shm-ring`.
- **Web hardening:** built-in `OCTO_CORS_ORIGINS`, cross-origin cookie **CSRF protection** (`403`), browser WebSocket auto-reconnect, and end-to-end `traceparent` + `X-Octo-Trace-Id` correlation.
- **Clean shutdown:** flips `/healthz` to `503` immediately on `SIGTERM`, drains the entry point for up to `shutdown_grace_ms` (default `5000` ms, or `OCTO_SHUTDOWN_GRACE_MS` / `--shutdown-grace-ms`) while keeping downstream workers alive for in-flight IPC, then stops workers in reverse order so `Octo.Resource` hooks flush cleanly.

### Monorepos, multi-entry workspaces & single-target builds

- **Multi-entrypoint workspaces (`[entries]`):** declare multiple entry points (`api`, `worker`, `cli`, `test`, `ui`) in `octopurs.toml` and build with `--entry <name>`, `--all-entries` (one shared `mu` pass with exact per-entry slicing), or `--build-dir <path>`. In `js_mode = "modular"`, unmodified modules compile once into `.octopurs/shared/js/` while entry-local `Octo.Split` modules stay isolated; Rust entries also share `.octopurs/cache/cargo-target`. Optional manifest paths (`go_mod`, `cargo_toml`, `package_json`, `node_modules`, `composer_json`, `php_autoload`, `pyproject_toml`, `requirements_txt`, `rebar_config`, `java_classpath`, `sharp_packages_props`, `gemfile`) keep third-party manifests in subfolders without root symlinks.
- **Single-target collapse (`--single-target <lang>`):** pass `auto` (default, follow `@Target` boundaries) or collapse the entire graph into **one runtime** (`go`, `rust`, `js`, `php`, `python`, `erlang`, `java`, `dotnet`, or `ruby`) with 0 IPC and 0 workers for backend CI checks or single-language deploys.
- **Dynamic target package overlays:** from a single `spago.yaml`, `octopurs` automatically discovers installed native ports (`gopurs-*`, `purust-*`, `phpurs-*`, `pypurs-*`, `javapurs-*`, `sharpurs-*`, `puruby-*`, plus optional `overlay_dirs` / `OCTOPURS_OVERLAY_DIRS`) for every `.spago/p/<pkg>` dependency. Identical-`.purs` ports remap in **0 ms**; modified ports compile once in a cached overlay pass for both polyglot slices and `--single-target` builds.

### Packaging a polyglot CLI as a single binary

Building a command-line tool instead of a server? Run `octopurs build --cli -o bin/my-tool`:

- **Single self-extracting executable:** unpacks once into a content-addressed cache (`~/.cache/octopurs-cli/<hash>/`), giving zero extraction overhead on subsequent runs.
- **Transparent terminal behavior:** forwards `stdin`, `stdout`, `stderr` (TTY and pipes intact), `argv`, `Ctrl-C`, and exact exit codes straight through to your entry point.
- **Lazy socket activation:** workers start only on the first `call @Target` that actually hits them (so `my-tool --help` finishes in milliseconds without spawning Node or PHP), using an isolated temp socket dir per invocation for safe parallel runs (`xargs -P`). Pass `--eager` (or `startup = "eager"` / `OCTO_STARTUP=eager`) to pre-warm all workers up front.
- **Optional warm daemon mode:** set `cli_daemon_ttl = "5m"` (or `OCTO_CLI_DAEMON_TTL=5m`) to keep heavy workers warm across repeated invocations and shut them down automatically after inactivity.

### Embedding in a Desktop or native host (`--lib`)

Building a 100% offline Desktop app (such as [Tauri 2](https://v2.tauri.app/)) with zero HTTP servers, zero Unix sockets, and zero manual JSON/Serde IPC? Set `mode = "library"` in `octopurs.toml`:

```toml
entry = "MainDesktop"
target = "browser"
server = "rust"
mode = "library"
lib_name = "my_backend"
lib_out = "../src-tauri/my_backend"
lib_stack_mb = 16
browser_out = "../src-tauri/frontend/app.mjs"
browser_static = "web/index.html, web/tauri-transport.js, ../web/styles.css"
extra_sources = "../src/**/*.purs"
```

- **Native crate + frontend staging:** `octopurs build` compiles the `@Server` (`@Rust`) slice into an embeddable Rust crate via `purust --lib` (`octo_dispatch` / `octo_dispatch_stream`, typed `pub mod ops`, `OCTO_ENDPOINTS`, `OCTO_SCHEMA_HASH`, `octo_verify_schema`), writes the `@Browser` bundle to `browser_out`, and mtime-syncs `browser_static` assets alongside it.
- **Library watch mode:** `octopurs dev` (or `octopurs build --watch`) watches `projectDir`, `extra_sources`, and `browser_static`, keeps backend compiler daemons warm, excludes generated output dirs, and hot-syncs static CSS/HTML/JS edits without touching the Rust crate.
- **Thin JS transport bridge:** plug a tiny `globalThis.__OCTO_TRANSPORT__` adapter forwarding raw binary frames (`[op_id LE | Octo.Wire]`) to your host's single `octo_dispatch` command (with optional `octo_verify_schema` handshake to catch frontend/backend drift immediately).
- **Cross-platform releases & zero-spago fetch:** portable bundles ship for `linux-amd64`, `linux-arm64`, `darwin-arm64`, and `windows-amd64` (`.zip`). Use `octopurs fetch` to populate `.spago/p/` directly from `spago.lock` without installing `purs`, `spago`, or `npm`.

---

## Examples & CLI

Twelve runnable examples are included in [`examples/`](examples/), each with a single `./examples/<name>/test.sh` command:

| Example | What it shows | Quick test |
| --- | --- | --- |
| [`examples/strangler-migration`](examples/strangler-migration/README.md) | **Strangler Fig (Track B: B1 & B2):** 5-stage migration from a plain PHP app (`step-0`) via **B1 Inside-Out** (`phpurs` in-process library) or **B2 Outside-In** (`@Server` entrypoint + warm `@PHP` -> PureScript domain + `octopurs test` -> 100% native Go), strict output parity | `./examples/strangler-migration/test.sh` |
| [`examples/ffi-migration`](examples/ffi-migration/README.md) | **FFI-by-FFI migration (Track A: A1, A2 & Free End-State):** 5-stage switch from all-Node.js (`step-1`) via **A1 Inside-Out** (`js -> rust`) or **A2 Outside-In** (`rust -> js`) to either 100% native Rust or a permanent **Rust + Go** mix, strict output parity | `./examples/ffi-migration/test.sh` |
| [`examples/ecosystem-packages`](examples/ecosystem-packages/README.md) | Real third-party packages across all 4 runtimes (`go.mod` `xxhash/v2`, `Cargo.toml` `crc32fast`, `package.json` `ms`, `composer.json` `cocur/slugify`) + direct `PHP -> Rust` UDS | `./examples/ecosystem-packages/test.sh` |
| [`examples/invoice-pipeline`](examples/invoice-pipeline/README.md) | 4-runtime direct mesh (`Go -> PHP -> Rust`), warm `Octo.Resource` + typed `Handle` on Node.js, pure PureScript + native crypto on Rust (zero external deps) | `./examples/invoice-pipeline/test.sh` |
| [`examples/real-libs`](examples/real-libs/README.md) | Real native extensions working together: PHP GD + libsodium -> Rust PNG parser -> Node.js Brotli + Ed25519 -> Go | `./examples/real-libs/test.sh` |
| [`examples/python-rust-ml`](examples/python-rust-ml/README.md) | **Python 3.12+ & Rust (`Go -> Python -> Rust`):** idiomatic `.py` FFI (cosine similarity, z-score, SHA-256), warm `Octo.Resource` model counter, and direct `Python -> Rust` UDS `par2` binary digests | `./examples/python-rust-ml/test.sh` |
| [`examples/java-rust-jvm`](examples/java-rust-jvm/README.md) | **Java / JVM & Rust (`Go -> Java -> Rust`):** zero-leak `.java` FFI (`BigDecimal`, SHA-256, JDK 21+ Virtual Threads), warm `Octo.Resource` ledger counter, and direct `Java -> Rust` UDS `par2` binary digests | `./examples/java-rust-jvm/test.sh` |
| [`examples/dotnet-rust-enterprise`](examples/dotnet-rust-enterprise/README.md) | **.NET (C# + F#) & Rust (`Go -> DotNet -> Rust`):** native `.cs` FFI (`decimal`, `SHA256`) and native `.fs` FFI (F# pricing rules via `FFI.FSharp.fsproj`) collaborating in one `@DotNet` worker + direct `DotNet -> Rust` `par2` digests | `./examples/dotnet-rust-enterprise/test.sh` |
| [`examples/ruby-rust-yjit`](examples/ruby-rust-yjit/README.md) | **Ruby 3.3+/4.x (YJIT) & Rust (`Go -> Ruby -> Rust`):** zero-leak `.rb` FFI (`BigDecimal`, `Digest::SHA256`, `RubyVM::YJIT`), warm `Octo.Resource` ledger counter, and direct `Ruby -> Rust` UDS `par2` binary digests | `./examples/ruby-rust-yjit/test.sh` |
| [`examples/erlang-rust-beam`](examples/erlang-rust-beam/README.md) | **Erlang / BEAM & NIF-free Rust (`Go -> Erlang -> Rust`):** OTP `crypto` + warm named ETS counter calling isolated Rust binary kernels over local UDS with zero NIF crash risk | `./examples/erlang-rust-beam/test.sh` |
| [`examples/fullstack-browser`](examples/fullstack-browser/README.md) | Full-stack `Browser <-> @Server` (binary HTTP/WebSocket/SSE + Bearer auth, portable across Go/Rust/JS) `<-> Rust` (private Unix socket), zero manual JSON | `./examples/fullstack-browser/test.sh` |
| [`examples/docker-deploy`](examples/docker-deploy/README.md) | Single-container production layout, PHP worker pool (`size = 2`) with recycling, generated `Dockerfile`, `docker-compose.yml`, and Kubernetes YAML | `./examples/docker-deploy/test.sh` |

With `mu`, `gopurs`, `purust`, `purjs`, `phpurs`, `purescript-backend-erl`, `pypurs`, `javapurs`, `sharpurs`, `puruby`, and `purwgsl` checked out next to `octopurs` (and `go`, `cargo`, `node`, `php`, and optionally `erl`/`erlc`, `python3.12+`, JDK 17/21+ `java`/`javac`, `dotnet`, or Ruby 3.3+/4.x `ruby` on `PATH`):

```bash
cd octopurs
make build     # compile the native octopurs binary
make inspect   # inspect call boundaries, narrowed captures, and perf hints
make poc       # build and run examples/invoice-pipeline across Go, Rust, JS, and PHP
make test      # run all 48 end-to-end test suites
```

### CLI overview

```bash
# Setup & diagnostics
./bin/octopurs doctor                                       # verify backends, system runtimes, and stdlib cache
./bin/octopurs fetch                                        # populate .spago/p/ from spago.lock (no purs/spago/npm needed)
./bin/octopurs init my-app                                  # scaffold a multi-runtime project (--targets go,java,dotnet,rust)

# Develop, run & trace
./bin/octopurs run examples/real-libs --trace               # build and run with [ipc] latency traces
./bin/octopurs run examples/fullstack-browser --server rust # switch @Server gateway between go, rust, and js
./bin/octopurs dev examples/fullstack-browser               # watch files and hot-reload changed runtimes (warm daemons)
./bin/octopurs daemon status examples/invoice-pipeline      # inspect or stop ('daemon stop') persistent backend daemons

# Build, inspect, lint, migrate & test
./bin/octopurs inspect examples/invoice-pipeline            # show call graph, narrowed captures, and perf hints
./bin/octopurs lint examples/fullstack-browser --strict     # interprocedural N+1 RPC & Browser <-> @Server taint lint (add --json)
./bin/octopurs migrate my-app --to rust --top 10            # Strangler Fig blocker ranking & wire-serializable cuts (add --json)
./bin/octopurs build examples/invoice-pipeline --daemon     # compile via persistent backend daemons
./bin/octopurs build --all-entries                          # build all [entries] in octopurs.toml sharing one mu pass
./bin/octopurs build --single-target go                     # collapse all @Target calls into one runtime (go|rust|js|php|python|erlang|java|dotnet|ruby)
./bin/octopurs pack-check examples/invoice-pipeline         # emit & verify lossless corefn.pack v1 binary IR
./bin/octopurs test tests/dx-suite                          # run multi-tier unit tests in memory

# Production, CLI & Desktop (--lib)
./bin/octopurs package examples/docker-deploy               # build --release --dist (self-contained .octopurs/dist/)
./bin/octopurs serve --entry api --shutdown-grace-ms 30000  # serve a named entry with a 30s SIGTERM drain window
./bin/octopurs serve examples/docker-deploy/.octopurs/dist --healthz :8081 -- --arg1
./bin/octopurs healthcheck                                  # probe all running workers
./bin/octopurs emit docker examples/docker-deploy           # generate Dockerfile + docker-compose.yml
./bin/octopurs emit k8s examples/docker-deploy              # generate Kubernetes manifests
./bin/octopurs build my-cli --cli -o bin/my-cli             # package a single-binary lazy polyglot CLI
./bin/octopurs run my-cli --cli -- --flag value             # run in lazy CLI mode (add --eager to pre-warm)
./bin/octopurs build my-desktop --lib --release             # emit embeddable Rust crate + Browser bundle (Tauri / host)
./bin/octopurs dev my-desktop --lib                         # watch sources + extra_sources in --lib mode
```

<details>
<summary>See sample <code>octopurs inspect</code> and <code>[ipc]</code> trace output</summary>

```text
octopurs inspect
  Entry:        Main (go)
  Call graph:   go -> rust | go -> js | go -> php | php -> rust
  Start order:  rust -> js -> php -> go
  Schema hash:  c2bf86d4bf7d25ee0c450fe57c79fa304c9e7ea48f0778e877be07ba11a6f73a
  Endpoints (5):
    [rust#1] Main.purs:37  (php -> rust)  captures: (invoice.country :: Country, invoice.subtotalCents :: Int) -> { ... }
    [php#1]  Main.purs:36  (go -> php)    captures: (invoice :: { ... }) -> { ... }
    [js#1]   Main.purs:43  (go -> js)     captures: (rendered.html :: String) -> { handle :: Int, renderCount :: Int }
    [js#2]   Main.purs:47  (go -> js)     captures: (staged.handle :: Int) -> Uint8Array
    [rust#2] Main.purs:52  (go -> rust)   captures: (pdfBytes :: Uint8Array) -> { ... }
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
