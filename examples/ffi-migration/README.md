# Progressive FFI-by-FFI Migration Example (Track A: PureScript JS -> Rust)

This runnable 3-step example demonstrates how an existing **Node.js PureScript application** with multiple `.js` FFI modules can switch to a **zero-GC native Rust binary** one FFI file at a time, invisibly to callers and with **exact output parity** at every step.

## The 3 steps

| Step | Directory | Entry runtime | FFI status | Key takeaway |
| --- | --- | --- | --- | --- |
| **Step 1** | [`step-1-all-js/`](step-1-all-js/) | Node.js (`target = "js"`) | `TokenHash.js` + `ReceiptFmt.js` | Baseline PureScript Node.js app run through `octopurs` (only Node.js is built and launched) |
| **Step 2** | [`step-2-hybrid-rust-entry/`](step-2-hybrid-rust-entry/) | Rust (`target = "rust"`) | `TokenHash.rs` (native) + `ReceiptFmt.js` (`@JS` worker) | Flipped the main runtime to Rust early without porting `ReceiptFmt.js`: `TokenHash.rs` runs in-process, `ReceiptFmt.js` runs transparently over local UDS |
| **Step 3** | [`step-3-all-rust/`](step-3-all-rust/) | Rust (`target = "rust"`) | `TokenHash.rs` + `ReceiptFmt.rs` | Last `call @JS` removed; `octopurs inspect` proves Node.js is completely gone from the build and runtime |

## Run and verify parity across all 3 steps

```bash
./examples/ffi-migration/test.sh
```

`test.sh` builds and runs all three steps, checks the call graph via `octopurs inspect` (confirming Node.js disappears in `step-3`), and asserts **exact output parity** across all three stages.

See [`docs/migration-guide.md`](../../docs/migration-guide.md) for the full playbook (including Track B: [`examples/strangler-migration/`](../strangler-migration/README.md)).
