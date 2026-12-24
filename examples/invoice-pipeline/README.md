# Invoice Pipeline (4-Runtime POC: Go + PHP + JS + Rust)

One PureScript program ([`src/Main.purs`](src/Main.purs)) orchestrating **four native runtimes** with zero external packages, zero `.proto` files, and zero manual JSON:

- **Go (`gopurs`)**: main entry point orchestrating two invoices (`FR` and `JP`).
- **PHP (`phpurs`)**: HTML renderer ([`src/Invoice/PhpTwig.php`](src/Invoice/PhpTwig.php)) calling **Rust directly** over a Unix socket (`Go -> PHP -> Rust` without bouncing back through Go).
- **Node.js (`purjs`)**: keeps a warm PDF engine via `Octo.Resource`, returns a typed `Handle JS StagedPdf` to Go, and later exports raw `%PDF-1.4` bytes ([`src/Invoice/JsPdf.js`](src/Invoice/JsPdf.js)).
- **Rust (`purust`)**: tax calculation (returning a `TaxRegime` ADT), a pure PureScript helper (`addCanonicalBanner`) compiled to Rust, and native SHA-256 / HMAC-SHA256 signing ([`src/Invoice/RustCrypto.rs`](src/Invoice/RustCrypto.rs)).

## What it demonstrates

1. **Automatic field-projection narrowing**: inside `call @PHP`, the nested `call @Rust (RustCrypto.computeTax invoice.country invoice.subtotalCents)` captures and sends only `invoice.country` and `invoice.subtotalCents`, never the entire `Invoice` record.
2. **Generated binary codecs**: `Country`, `TaxRegime`, `Maybe String`, `Array LineItem`, nested records, and raw PDF `Bytes` all cross Unix sockets as compact binary frames.
3. **Warm resources and opaque handles**: processing two invoices prints `warmRenderCount=#1` then `warmRenderCount=#2`, proving worker persistence and connection reuse.

## Run

One command from the `octopurs` root directory:

```bash
./examples/invoice-pipeline/test.sh
```

Or using `make`:

```bash
make inspect   # inspect the call graph, narrowed captures, and schema hash
make poc       # compile all 4 runtimes in parallel and run the pipeline
```
