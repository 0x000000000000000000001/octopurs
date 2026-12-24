# Strangler Fig Migration Example (Track B: Legacy PHP -> PureScript + Go)

This runnable 4-step example demonstrates how to migrate an existing **plain PHP application** (zero PureScript) into a **native Go executable written in PureScript** one layer at a time, with **zero big-bang rewrite**, **zero microservices**, and **byte-for-byte identical output** at every stage.

## The 4 steps

| Step | Directory | What runs where | Key takeaway |
| --- | --- | --- | --- |
| **Step 0** | [`step-0-legacy-php/`](step-0-legacy-php/) | 100% plain PHP (`LegacyOrderService.php`) | Original untouched legacy app (discounts, VAT, and HTML receipt mixed in one PHP class) |
| **Step 1** | [`step-1-entrypoint/`](step-1-entrypoint/) | `@Server` (Go) entrypoint -> `@PHP` worker | `LegacyOrderService.php` is **untouched**, booted once warm via `Octo.Resource`, called through a thin FFI facade |
| **Step 2** | [`step-2-domain-in-purs/`](step-2-domain-in-purs/) | PureScript domain on Go (`Domain.Pricing`) -> `@PHP` for HTML receipt only | Business rules become strongly typed PureScript ADTs, testable in memory via `octopurs test` (zero PHP subprocesses), while legacy HTML rendering stays in PHP |
| **Step 3** | [`step-3-pure-native/`](step-3-pure-native/) | 100% native Go (`Domain.Pricing` + `Receipt`) | The last `call @PHP` is gone; `octopurs inspect` automatically drops the PHP worker from the build and runtime supervisor |

## Run and verify parity across all 4 steps

```bash
./examples/strangler-migration/test.sh
```

`test.sh` runs `step-0` through `step-3` in order, runs `octopurs test` on `step-2`'s pure domain tests, verifies with `octopurs inspect` that PHP disappears completely in `step-3`, and asserts **exact byte-for-byte output parity** across all four steps.

See [`docs/migration-guide.md`](../../docs/migration-guide.md) for the full architectural walkthrough (including Track A: [`examples/ffi-migration/`](../ffi-migration/README.md)).
