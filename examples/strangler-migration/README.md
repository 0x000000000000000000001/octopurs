# Strangler Fig Migration Example (Track B: B1 Inside-Out & B2 Outside-In)

This runnable 5-stage example demonstrates both **Track B** migration directions from an existing **plain PHP application** (zero PureScript) into PureScript, with **zero big-bang rewrite**, **zero microservices**, and **byte-for-byte identical output** at every stage:

- **B1 (Inside-Out)**: keep the existing plain PHP host entrypoint untouched and compile `Domain.Pricing` directly into native PHP via `phpurs` (called in-process, zero supervisor change).
- **B2 (Outside-In)**: put a typed PureScript `@Server` (Go) entrypoint in front while keeping `LegacyOrderService.php` warm in a local `@PHP` worker, move business rules into PureScript ADTs + `octopurs test`, and finish either in a **permanent Go + PHP split** (`step-2-domain-in-purs`) or a **100% native Go binary** (`step-3-pure-native`).

## Stages

| Stage | Directory | What runs where | Key takeaway |
| --- | --- | --- | --- |
| **Step 0 (Baseline)** | [`step-0-legacy-php/`](step-0-legacy-php/) | 100% plain PHP (`LegacyOrderService.php`) | Original untouched legacy app (discounts, VAT, and HTML receipt mixed in one PHP class) |
| **B1 (Inside-Out)** | [`b1-inside-out/`](b1-inside-out/) | Plain PHP host (`run.php`) + `phpurs`-compiled `Domain.Pricing` in-process | Host entrypoint stays completely untouched; PureScript pricing ADTs run natively inside PHP via `phpurs` while `LegacyOrderService.php` still renders HTML |
| **B2 Step 1** | [`step-1-entrypoint/`](step-1-entrypoint/) | `@Server` (Go) entrypoint -> `@PHP` worker | `LegacyOrderService.php` is **untouched**, booted once warm via `Octo.Resource`, called through a thin FFI facade |
| **B2 Step 2 (Permanent Go+PHP or stepping stone)** | [`step-2-domain-in-purs/`](step-2-domain-in-purs/) | PureScript domain on Go (`Domain.Pricing`) -> `@PHP` for HTML receipt only | Business rules become strongly typed PureScript ADTs, testable in memory via `octopurs test` (zero PHP subprocesses); stop here if you want a permanent Go + PHP split |
| **B2 Step 3 (100% native Go)** | [`step-3-pure-native/`](step-3-pure-native/) | 100% native Go (`Domain.Pricing` + `Receipt`) | The last `call @PHP` is gone; `octopurs inspect` automatically drops the PHP worker from the build and runtime supervisor |

## Run and verify parity across all 5 stages

```bash
./examples/strangler-migration/test.sh
```

`test.sh` runs `step-0`, compiles and runs `b1-inside-out` with `phpurs`, runs `B2` steps 1 through 3 (including `octopurs test` on `step-2`'s pure domain tests and checking that PHP vanishes in `step-3`), and asserts **exact byte-for-byte output parity** across all five stages.

See [`docs/migration-guide.md`](../../docs/migration-guide.md) for the full 2x2 architectural walkthrough (including Track A: [`examples/ffi-migration/`](../ffi-migration/README.md)).
