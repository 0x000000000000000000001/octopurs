# Progressive FFI-by-FFI Migration Example (Track A: A1, A2 & Free End-State)

This runnable 5-stage example demonstrates both **Track A** migration directions for an existing PureScript application, with **exact output parity** at every stage:

- **A1 (Inside-Out)**: keep the existing entrypoint untouched (`target = "js"`) and offload a leaf module (`TokenHash.rs`) to `@Rust`.
- **A2 (Outside-In)**: flip the entrypoint early (`target = "rust"`) and isolate unported FFI (`ReceiptFmt.js`) on a local `@JS` worker.
- **Free end-state**: finish either on a **100% single native binary** (`step-3-all-rust`) or on a **permanent polyglot mix** (`step-3-polyglot-rust-go`: Rust + Go, with Node.js gone).

## Stages

| Stage | Directory | Entry runtime | FFI status | Key takeaway |
| --- | --- | --- | --- | --- |
| **Baseline** | [`step-1-all-js/`](step-1-all-js/) | Node.js (`target = "js"`) | `TokenHash.js` + `ReceiptFmt.js` | Existing PureScript Node.js app run through `octopurs` (only Node.js is built and launched) |
| **A1 (Inside-Out)** | [`a1-inside-out/`](a1-inside-out/) | Node.js (`target = "js"`) | `ReceiptFmt.js` (untouched) + `TokenHash.rs` (`@Rust` worker) | Entrypoint stays untouched while a single hot leaf runs natively in Rust over local UDS |
| **A2 (Outside-In)** | [`step-2-hybrid-rust-entry/`](step-2-hybrid-rust-entry/) | Rust (`target = "rust"`) | `TokenHash.rs` (native) + `ReceiptFmt.js` (`@JS` worker) | Entrypoint flipped to Rust early without porting `ReceiptFmt.js` first |
| **End-state 1 (100% Rust)** | [`step-3-all-rust/`](step-3-all-rust/) | Rust (`target = "rust"`) | `TokenHash.rs` + `ReceiptFmt.rs` | Last `call @JS` removed; `octopurs inspect` proves Node.js vanishes automatically |
| **End-state 2 (Rust + Go)** | [`step-3-polyglot-rust-go/`](step-3-polyglot-rust-go/) | Rust (`target = "rust"`) | `TokenHash.rs` + `ReceiptFmt.go` (`@Go` worker) | Permanent polyglot equilibrium: Node.js is gone, Rust and Go collaborate over local UDS |

## Run and verify parity across all 5 stages

```bash
./examples/ffi-migration/test.sh
```

`test.sh` builds and runs all five stages, verifies each call graph with `octopurs inspect`, and asserts **exact byte-for-byte output parity** across every stage.

See [`docs/migration-guide.md`](../../docs/migration-guide.md) for the full 2x2 playbook (including Track B: [`examples/strangler-migration/`](../strangler-migration/README.md)).
