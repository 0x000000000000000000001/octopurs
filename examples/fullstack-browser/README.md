# `examples/fullstack-browser`

Full-stack 3-runtime example (**Browser <-> Go <-> Rust**) written in one PureScript codebase with zero manual JSON:

- **Browser (`purjs`, zero Node.js)**: calls `call @Go` over binary HTTP (`POST /_octo/1`) or binary WebSocket (`/_octo/ws`), passing a `Bytes` payload and receiving the shared PureScript `SignOutcome` ADT (`AuthRequired | SignedDoc`).
- **Go (`gopurs`)**: serves static files, `/healthz`, and the public binary HTTP/WS gateway. Reads `getHttpContext` (`Authorization: Bearer ...`) and forwards authenticated requests to Rust over private UDS.
- **Rust (`purust`)**: computes native SHA-256 over a private Unix Domain Socket that is never exposed over HTTP.

## Run

One-command automated end-to-end test (starts Go + Rust gateway and runs the compiled browser bundle):

```bash
./examples/fullstack-browser/test.sh
```

Interactive browser dev server:

```bash
./bin/octopurs dev examples/fullstack-browser
# Then open http://127.0.0.1:18080/ in a browser
```
