# Progressive Migration Guide (2x2 Strangler Fig Matrix)

One of `octopurs`'s most practical strengths is that it removes the **all-or-nothing migration wall**. Because `Octo.Split` slices your codebase across runtimes at compile time and only builds or launches the workers actually referenced in your call graph, you can migrate runtimes or modernize an existing codebase **one module or FFI file at a time**, completely invisibly to callers, inside one container and one repository.

![Progressive 2x2 Strangler Fig migration matrix with octopurs: Track A (existing PureScript app, Inside-Out A1 or Outside-In A2) and Track B (existing non-PureScript codebase, Inside-Out B1 or Outside-In B2), converging to either 100% single native binary or any permanent polyglot mix such as 70% Rust and 30% Go.](../assets/strangler-fig-migration.svg?v=5a5c122b)

## The 2x2 migration matrix

Migrations vary along two independent axes:

1. **Starting point**: an existing PureScript codebase (**Track A**) vs an existing non-PureScript codebase in PHP, JS/TS, Go, Rust, Java/JVM, .NET (C#/F#), Ruby/Rails, etc. (**Track B**).
2. **Direction**: **Inside-Out** (keep your current entrypoint untouched and migrate leaves/domain first) vs **Outside-In** (put a new PureScript entrypoint in front and strangle inward).

| | **Inside-Out** (keep existing entrypoint) | **Outside-In** (new PureScript entrypoint in front) |
| --- | --- | --- |
| **Track A: Existing PureScript app** | **A1**: Keep `target = "js"` (or current runtime), offload leaf FFI / hot paths via `call` / `callAff`, flip entrypoint later (`A1 -> A2`) or stay hybrid ([`a1-inside-out/`](../examples/ffi-migration/a1-inside-out/)) | **A2**: Flip `target = "rust"` or `"go"` early so pure PureScript runs natively immediately; isolate remaining `.js`/`.php` FFI on a local worker ([`step-2-hybrid-rust-entry/`](../examples/ffi-migration/step-2-hybrid-rust-entry/)) |
| **Track B: Existing non-PureScript codebase** | **B1**: Keep host entrypoint untouched (PHP, JS/TS, Go, Rust, Java/JVM, .NET C#/F#, Ruby/Rails) and embed compiled PureScript domain modules as a native library in the host language ([`b1-inside-out/`](../examples/strangler-migration/b1-inside-out/), `javapurs --no-main`, `sharpurs --no-main`, `puruby`); add `octopurs` UDS workers via a secondary CLI/worker or when moving to `B2` | **B2**: Put a typed PureScript `@Server` (`Go`, `Rust`, or `JS`) entrypoint in front while existing host code runs warm in a local worker (`Octo.Resource` on `@PHP`, `@Java`, `@DotNet`, `@Ruby`, `@Python`, etc.), extract domain to ADTs + `octopurs test`, then port or keep infra ([`examples/strangler-migration/`](../examples/strangler-migration/README.md)) |

### Open end-state (no forced single-language destination)

Converging to **100% single native binary** (where unused workers automatically vanish from build and runtime) is only one possible destination. You can stop at **any permanent polyglot equilibrium** that fits your team and ecosystem (for example 70% Rust + 30% Go, Go + PHP templates/Imagick, or Rust + Node.js) and run it in one container with zero microservice overhead.

---

## Track A: Existing PureScript app -> switch or mix runtimes

In a single-backend PureScript build, switching from Node.js (`purs` / `purjs`) to Rust (`purust`) or Go (`gopurs`) is binary: even if 95% of your codebase is pure PureScript, **one remaining `.js` FFI file** prevents the entire app from compiling to Rust or Go. `octopurs` offers two incremental paths around that wall.

### A1 (Inside-Out): Keep your entrypoint, offload leaf FFI and hot paths first

Best when you have a large existing app (router, DB drivers, test runner, CLI) and want zero disruption on day 1. Runnable walkthrough: [`examples/ffi-migration/a1-inside-out/`](../examples/ffi-migration/a1-inside-out/) (`./examples/ffi-migration/test.sh`).

1. **Run your existing app as-is through `octopurs`** (e.g. `target = "js"`, keeping your existing HTTP server, database drivers, and tests completely untouched).
2. **Offload leaf FFI or CPU-heavy functions one by one** via `call @Rust`, `callAff @Rust`, or `callAff @Go`:

```purescript
-- a1-inside-out/src/Main.purs (target = "js" stays untouched)
emitSummary :: String -> Int -> On JS Unit
emitSummary orderId totalCents = do
  -- Leaf hot path offloaded to native Rust (src/TokenHash.rs) over local UDS
  digest <- call @Rust (pure (TokenHash.fnv1aHex (orderId <> ":" <> show totalCents)))
  -- Existing Node.js FFI (src/ReceiptFmt.js) stays completely untouched in-process
  line <- liftEffect (ReceiptFmt.formatLine orderId digest totalCents)
  liftEffect (log line)
```

For a larger real-world example, [`b8x.pub`](../README.md#in-action-live-in-production) started as a 2,700+ module Node.js PureScript app (keeping its 288 integration tests untouched while offloading Go, Rust, PHP, and Python libraries over local Unix sockets), and then completed the **A1 -> A2** move to make Go (`gopurs`) the default across all server/CLI entrypoints while keeping lazy `@JS` only for a few npm-only libraries and the Halogen browser UI (3x-5.7x throughput, ~7x faster startup, ~2x-5x less RAM, zero business logic changes).
3. **Transition to A2 (`A1 -> A2`) whenever most FFI is ported**, or simply **stay hybrid permanently** if keeping Node.js as the entrypoint with targeted Rust/Go workers already delivers what you need.

### A2 (Outside-In): Flip the entrypoint early, isolate unported FFI on a worker

Best when you want all pure PureScript code running natively in Rust or Go right away without waiting for 100% FFI parity. Runnable walkthrough: [`examples/ffi-migration/`](../examples/ffi-migration/README.md) (`./examples/ffi-migration/test.sh`).

1. **Baseline (`step-1-all-js`)**: run the existing app with `target = "js"` (`TokenHash.js` + `ReceiptFmt.js`). Only Node.js is built and started.
2. **Flip entrypoint early (`step-2-hybrid-rust-entry`)**: add `TokenHash.rs`, set `target = "rust"` (or `target = "server"`, `server = "rust"`), and wrap the still-unported `.js` module behind a single `call @JS`:

```purescript
-- step-2-hybrid-rust-entry/src/Main.purs
main :: Effect Unit
main = runMain @Rust do
  -- Already ported: runs natively in Rust (zero IPC, compiles src/TokenHash.rs)
  let digest = TokenHash.fnv1aHex "ORD-1001:12960"

  -- Not ported yet: transparently runs src/ReceiptFmt.js on a local Node.js worker (~0.1 ms UDS)
  line <- call @JS (liftEffect (ReceiptFmt.formatLine "ORD-1001" digest 12960))
  liftEffect (log line)
```

3. **Choose your end-state (`step-3-all-rust`, `step-3-polyglot-rust-go`, or stop at step 2)**:
   - Port the last `.js` FFI file (`ReceiptFmt.rs` in [`step-3-all-rust/`](../examples/ffi-migration/step-3-all-rust/)) and remove the last `call @JS`: `octopurs inspect` shows Node.js has automatically vanished, leaving a single native Rust binary.
   - Or settle on a permanent polyglot mix such as [`step-3-polyglot-rust-go/`](../examples/ffi-migration/step-3-polyglot-rust-go/) (Node.js gone, native Rust entrypoint calling `ReceiptFmt.go` over local UDS), or keep `step-2` if an npm package is easier to keep in Node.js than to rewrite.

---

## Track B: Existing non-PureScript codebase -> PureScript + native runtimes

Teams with an existing PHP, JS/TS, Go, Rust, Java/JVM, .NET (C#/F#), or Ruby/Rails codebase (for instance applications built with Symfony, Laravel, Express, Spring Boot, ASP.NET, Rails, or standard-library servers) can adopt PureScript progressively without a big-bang rewrite or microservices.

### B1 (Inside-Out): Keep the host entrypoint untouched, embed PureScript as a library

Best when touching the existing HTTP entrypoint or process lifecycle on day 1 is too risky. Runnable walkthrough: [`examples/strangler-migration/b1-inside-out/`](../examples/strangler-migration/b1-inside-out/) (`./examples/strangler-migration/test.sh`).

1. **Compile pure PureScript domain modules directly into the host language**: use the matching single-target backend (`phpurs` for PHP, `purjs` for JS/TS, `gopurs` for Go, `purust` for Rust, `javapurs --no-main` for Java/Kotlin JARs, `sharpurs --no-main` for C#/F# .NET DLLs, `puruby` for Ruby/Rails) to emit native modules/packages that your existing host entrypoint imports and calls directly in-process, with zero supervision changes:

```php
// b1-inside-out/run.php (untouched plain PHP host entrypoint)
require_once __DIR__ . '/../step-0-legacy-php/LegacyOrderService.php';
require_once __DIR__ . '/.phpurs-out/Domain.Pricing/index.php'; // compiled by phpurs

$priced = $GLOBALS['Domain_Pricing_computePricingRaw']($orderId, $customer, $tier, $country, $subtotalCents);
$html   = $service->renderReceipt(
    $priced->orderId, $priced->customer, $priced->tierLabel,
    $priced->subtotalCents, $priced->discountCents, $priced->vatCents, $priced->totalCents
);
```

2. **Add `octopurs` multi-runtime workers where you control an entrypoint**: as soon as you add a secondary entrypoint in PureScript (a CLI command, scheduled job, queue consumer, or new service endpoint), `octopurs` lets that PureScript entrypoint combine native Go/Rust logic with your existing host code over local UDS.
3. **Transition to B2 when ready** (or once a future library-mode + worker bridge is introduced for host-owned entrypoints).

> **Note on current scope:** single-target PureScript library compilation works inside any host entrypoint today (`phpurs`, `purjs`, `gopurs`, `purust`, `javapurs --no-main`, `sharpurs --no-main`, `puruby`). Full `octopurs` UDS multi-runtime orchestration applies whenever `octopurs` owns the process entrypoint (including secondary CLIs/workers or full `B2` `@Server` entrypoints).

### B2 (Outside-In): Put a PureScript `@Server` in front, strangle layer by layer

Best when you want one typed PureScript entrypoint (`Go`, `Rust`, or `JS`) right away while keeping existing host code untouched and warm in a local worker. Runnable walkthrough: [`examples/strangler-migration/`](../examples/strangler-migration/README.md) (`./examples/strangler-migration/test.sh`).

1. **Baseline (`step-0-legacy-php`)**: untouched existing host code mixing domain rules and HTML receipt rendering.
2. **PureScript entrypoint + warm host worker (`step-1-entrypoint`)**: without changing a single line of the existing host file, set `target = "server"` + `server = "go"` (or `"rust"` / `"js"`), keep the host service booted once warm in memory via `Octo.Resource` (no cold boot per call), and call it behind a thin FFI facade:

```purescript
-- step-1-entrypoint/src/Main.purs
processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  res <- call @PHP (LegacyOrder.processOrder order)
  liftEffect do
    log (order.orderId <> " total=" <> show res.totalCents <> " discount=" <> show res.discountCents <> " vat=" <> show res.vatCents)
    log res.html
```

3. **Extract the Domain into pure PureScript (`step-2-domain-in-purs`)**: move business rules into pure PureScript ADTs (`Domain/Pricing.purs`, zero FFI, tested instantaneously in memory via `octopurs test` with zero worker subprocesses), shrinking the host worker down to remaining infrastructure (templates, extensions, drivers):

```purescript
-- step-2-domain-in-purs/src/Main.purs
processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  -- Pure PureScript domain compiled natively on @Server (Go/Rust)
  let priced = Pricing.computePricing order

  -- Only remaining host infra runs on @PHP
  html <- call @PHP (LegacyReceipt.renderReceipt priced)
  liftEffect do
    log (priced.orderId <> " total=" <> show priced.totalCents <> " discount=" <> show priced.discountCents <> " vat=" <> show priced.vatCents)
    log html
```

4. **Choose your end-state (`step-3-pure-native`, or keep the hybrid split)**:
   - Stop at `step-2` permanently if keeping mature host libraries (for example PHP templates/Imagick or npm libraries) alongside a typed Go/Rust domain gives the best ROI.
   - Or port the final infra module (`step-3-pure-native`): once the last `call @PHP` is removed, `octopurs inspect` confirms the PHP worker disappears automatically from both compilation and supervision.

---

## Practical checklist

1. **Lock parity with a golden output test**: run the baseline and each migrated step against identical inputs and diff outputs (as demonstrated in both `examples/*/test.sh` scripts).
2. **Keep FFI files primitive and thin**: pass primitives, records, arrays, or `Bytes` across the native FFI boundary and keep ADT pattern matching in PureScript.
3. **Keep heavy host runtimes warm with `Octo.Resource`**: boot containers, DB pools, or SDK clients once per worker instead of per request.
4. **Use `@Server` for entrypoints**: writing `On Server` decouples your application code from the gateway runtime (`--server go` vs `--server rust` vs `--server js`).
5. **Track progress with `octopurs inspect`**: watch cross-runtime boundaries shrink as you port modules, and stop whenever you reach either a single native binary or your ideal polyglot mix.
