# Progressive Migration Guide (Strangler Fig Patterns A & B)

One of `octopurs`'s most practical strengths is that it removes the **all-or-nothing migration wall**. Because `Octo.Split` slices your codebase across runtimes at compile time and only builds or launches the workers actually referenced in your call graph, you can change runtimes or replace a legacy monolith **one file at a time**, completely invisibly to callers, inside one container and one repository.

This guide walks through both migration tracks:

![Progressive Strangler Fig migrations with octopurs: Track A switches a PureScript Node.js app to Rust FFI file by FFI file until Node.js disappears automatically; Track B strangles a legacy PHP monolith outside-in from entrypoint to PureScript domain to a pure native Go binary.](../assets/strangler-fig-migration.svg?v=2ca53ddb)

- **Track A (PureScript JS -> Rust or Go, FFI file by FFI file)**: you already have a PureScript application running on Node.js with `.js` FFI modules and want native Rust or Go performance without porting every npm binding upfront.
- **Track B (Legacy PHP or Node.js monolith -> PureScript + Go/Rust, Strangler Fig)**: you have an existing non-PureScript codebase and want to introduce typed PureScript incrementally from the outside in (Entrypoints -> Domain -> Infra).

Both tracks come with runnable step-by-step codebases and automated parity checks under [`examples/ffi-migration/`](../examples/ffi-migration/README.md) and [`examples/strangler-migration/`](../examples/strangler-migration/README.md).

---

## Track A: Migrate a PureScript app from Node.js to Rust or Go (FFI by FFI)

### Why traditional migrations stall

In a standard single-backend PureScript build, switching from Node.js (`purs` / `purjs`) to Rust (`purust`) or Go (`gopurs`) is binary: even if 95% of your code is pure PureScript, **one remaining `.js` FFI file** (an npm SDK, a legacy crypto helper, a custom formatting library) prevents the entire application from compiling to Rust or Go.

### How `octopurs` solves it

Runnable walkthrough: [`examples/ffi-migration/`](../examples/ffi-migration/README.md) (`./examples/ffi-migration/test.sh`).

#### Step 1: Run your existing Node.js PureScript app through `octopurs`

Start with `target = "js"` in `octopurs.toml` (or `--target js`). Zero code changes are required: your existing `.js` FFI modules (`TokenHash.js`, `ReceiptFmt.js`, npm packages) keep running natively in Node.js, and `octopurs` spawns **only** Node.js.

```toml
# step-1-all-js/octopurs.toml
entry = "Main"
target = "js"
```

#### Step 2: Port one FFI module and flip `target = "rust"` (or `"go"`) early

You do **not** have to wait until every `.js` FFI file is ported to switch your main runtime:

1. Add a sibling `src/TokenHash.rs` next to `src/TokenHash.purs` (keeping the exact same PureScript signature).
2. Flip `target = "rust"` in `octopurs.toml` (and `runMain @Rust` in `Main.purs`, or keep `runMain @Server` + `server = "rust"`).
3. Wrap the unported `.js` FFI call in a single `call @JS (...)` boundary:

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

Notice what `Octo.Split` guarantees automatically:
- `TokenHash.rs` is compiled only into the Rust binary.
- `ReceiptFmt.js` is compiled only into the Node.js worker slice and never leaks into Rust.
- All pure PureScript business logic now runs natively in Rust at full speed while unported npm/JS bindings keep working untouched.

> **Tip:** If you prefer flipping the entry runtime last, you can also keep `target = "js"` first and offload individual hot paths via `call @Rust` or `callAff @Rust` (as shown in the [`b8x` demo](../README.md#in-action-run-your-existing-app-as-usual)) before switching `target` at the end.

#### Step 3: Port the last `.js` FFI file and watch Node.js vanish

Once you add `src/ReceiptFmt.rs` (or rewrite the formatter in pure PureScript) and remove the last `call @JS`:

```purescript
-- step-3-all-rust/src/Main.purs
main :: Effect Unit
main = runMain @Rust do
  let digest = TokenHash.fnv1aHex "ORD-1001:12960"
  line <- liftEffect (ReceiptFmt.formatLine "ORD-1001" digest 12960)
  liftEffect (log line)
```

Run `octopurs inspect`: Node.js is **automatically absent** from the call graph, build slices, and runtime supervisor. Your app is now a single zero-GC native Rust binary with zero deployment changes.

---

## Track B: Strangle a legacy PHP or Node.js monolith into PureScript (Outside-In)

### Why traditional Strangler Fig setups hurt

Teams with a mature Laravel, Symfony, or Express monolith rarely want a 12-month big-bang rewrite. Standing up a separate Go or Rust microservice next to the monolith introduces REST/JSON glue, schema drift, auth forwarding, and two deployment pipelines just to call one legacy PHP class.

### How `octopurs` makes it single-container and type-safe

Runnable walkthrough: [`examples/strangler-migration/`](../examples/strangler-migration/README.md) (`./examples/strangler-migration/test.sh`).

#### Step 0: Untouched legacy baseline

Start from your existing PHP (or Node.js) code. In [`step-0-legacy-php/`](../examples/strangler-migration/step-0-legacy-php/LegacyOrderService.php), `LegacyOrderService` mixes domain rules (tier discounts, country VAT) with HTML receipt rendering.

#### Step 1: Put a typed PureScript entrypoint in front, call legacy warm via FFI

Without modifying a single line of `LegacyOrderService.php`:

1. Configure `target = "server"` and `server = "go"` (or `"rust"`) in `octopurs.toml`.
2. Wrap the legacy class behind a tiny `.purs` + `.php` facade (`LegacyOrder.purs` + `LegacyOrder.php`), keeping the legacy kernel/service warm in memory across calls via `Octo.Resource` (no PHP-FPM cold boot per request).
3. Write your new entrypoint in PureScript (`Main.purs`), calling `@PHP` over local Unix sockets (~0.1 ms):

```purescript
-- step-1-entrypoint/src/Main.purs
processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  res <- call @PHP (LegacyOrder.processOrder order)
  liftEffect do
    log (order.orderId <> " total=" <> show res.totalCents <> " discount=" <> show res.discountCents <> " vat=" <> show res.vatCents)
    log res.html
```

> **Lower-risk entry point:** If replacing your main HTTP router on day 1 feels too bold, start with a **secondary entrypoint** (a CLI command, scheduled job, or queue consumer) in `octopurs` calling your legacy PHP/Node classes over UDS, then move HTTP endpoints over once the team is comfortable.

#### Step 2: Move the Domain into pure PureScript (keep Infra in legacy)

This is usually the highest-leverage milestone in real projects:

1. Extract business rules into pure PureScript modules using real ADTs (`Domain/Pricing.purs` with `CustomerTier`, `Country`, exhaustive pattern matching, zero FFI).
2. Shrink the PHP facade (`LegacyReceipt.purs` + `LegacyReceipt.php`) so PHP **only** handles the remaining infrastructure concern (HTML template rendering, Twig/Blade, Imagick, legacy ORM, etc.).
3. Because the domain is now pure PureScript, add instant in-memory unit tests in `test/Main.purs` run via `octopurs test` (**zero PHP subprocesses, zero sockets**):

```purescript
-- step-2-domain-in-purs/src/Main.purs
processAndPrint :: OrderInput -> On Server Unit
processAndPrint order = do
  -- Pure PureScript domain compiled natively on @Server (Go/Rust)
  let priced = Pricing.computePricing order

  -- Only the legacy HTML renderer still runs on @PHP (captures automatically narrowed)
  html <- call @PHP (LegacyReceipt.renderReceipt priced)
  liftEffect do
    log (priced.orderId <> " total=" <> show priced.totalCents <> " discount=" <> show priced.discountCents <> " vat=" <> show priced.vatCents)
    log html
```

Many teams intentionally stop right here: core domain logic is strongly typed and compiled natively to Go or Rust, while mature legacy templates or extensions remain safely encapsulated inside the local `@PHP` / `@JS` worker.

#### Step 3: Port or retire the remaining Infra -> legacy worker disappears

When you eventually port the remaining rendering/infra module to pure PureScript (or a native Go/Rust library) and remove the last `call @PHP`, `octopurs` stops compiling and launching the PHP worker automatically:

```text
Step 1 inspect: Call graph: go -> php | Start order: php -> go
Step 2 inspect: Call graph: go -> php | Start order: php -> go   (domain pure native + octopurs test)
Step 3 inspect: Call graph: (none)    | Start order: go           (PHP completely gone!)
```

---

## Practical checklist for real migrations

1. **Lock parity with a golden output test**: run the original app and the migrated step against the same inputs and diff their outputs (see both `test.sh` scripts in `examples/`).
2. **Keep FFI files primitive and thin**: pass primitives, records, arrays, or `Bytes` across the `.php`/`.js`/`.rs`/`.go` boundary and keep ADT pattern matching in PureScript.
3. **Keep heavy legacy kernels warm with `Octo.Resource`**: boot Laravel/Symfony containers, Express helpers, or database pools once per worker instead of re-initializing on every RPC.
4. **Use `@Server` for entrypoints**: writing `On Server` instead of hardcoding `@Go` or `@Rust` lets you switch the host runtime (`--server go` vs `--server rust` vs `--server js`) without touching application code.
5. **Use `octopurs inspect` as a migration tracker**: watch your cross-runtime endpoints shrink one by one until either only the ecosystem libraries you intentionally keep remain, or the legacy worker disappears completely.
