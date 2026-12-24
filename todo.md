# `octopurs` Roadmap (v0.5: `@Server`, Fire-and-Forget, Real-Time Push & SSE/WS Channels)

*Previous milestones (v0.1 through v0.4, 22 end-to-end test suites) are complete.*

## 1. Abstract `@Server` runtime tag
- [x] Add `data Server` and `class IsServerRuntime` to `lib/src/Octo.purs` with full `CanCall` placement rules (`Browser -> Server`, `Server <-> Go/Rust/JS/PHP/Server`, rejecting `Server -> Browser` and `Server -> WGSL`).
- [x] Add `server = "go" | "rust" | "js"` in `octopurs.toml` and `--server <go|rust|js>` CLI flag (validated against the public gateway whitelist), plus `target = "server"` / `runMain @Server`.
- [x] Resolve `Octo.Server` in `Octo.Split` so `Browser -> @Server` targets the configured gateway and same-target calls inside `On Server` become zero-IPC in-process calls.

## 2. Server-to-server fire-and-forget (`callAndForget`)
- [x] Add `callAndForget @Target :: On to Unit -> On from Unit` (server -> server) using wire flag `FLAG_FORGET = 6` across Go, Rust, JS, and PHP runtimes.
- [x] Optimize same-target `callAndForget` to in-process execution (zero IPC).

## 3. Server-to-browser real-time push (`callAndForgetFor`) & typed pub-sub (`Channel` + `subscribe` / `push`)
- [x] Add `Audience` (`User`, `Topic`, `Client`, `All`), `callAndForgetFor :: Audience -> On Browser Unit -> On from Unit`, `Channel a`, `subscribe`, `push`, and server-side `bindClientUser` / `joinClientTopic` / `leaveClientTopic` (using `HttpContext.clientId`).
- [x] Add built-in **WebSocket (`/_octo/ws`) + Server-Sent Events (`GET /_octo/events`)** push hub in Go, JS, and Rust public gateways, plus an internal UDS push relay (`OCTO_PUSH_LISTEN` / `OCTO_PUSH_ADDR`) so `@Rust`, `@PHP`, `@JS`, and `@Go` workers can push directly to browsers.
- [x] Add `Octo.Split` lifting for `callAndForgetFor` (synthesizing codecs and registering Browser push handlers in `Octo.Gen.BrowserMain` while keeping Browser FFI out of server slices) and codec synthesis for `Channel` `push` / `subscribe`.
- [x] Support both binary WebSocket and SSE (`EventSource` / streaming `fetch`) transports with automatic reconnect in `lib/browser-ffi/Octo/Runtime.js`.

## 4. End-to-end tests, examples & documentation
- [x] Add Test 23 (`@Server` across `go`/`rust`/`js` + negative `server = "php"` rejection) and Test 24 (`callAndForget` server -> server, `callAndForgetFor` from gateway & downstream Rust/PHP workers, `Channel` `subscribe` / `push` over both **WebSocket** and **SSE**, and `bindClientUser` / `joinClientTopic` isolation).
- [x] Update `examples/fullstack-browser`, `README.md`, and `docs/architecture.md` (including clarifying `On t` as an effectful async monad bridged via `Octo.Aff`, `@Server`, and built-in WS/SSE push).
- [x] Verify all 24 end-to-end test suites pass (`make test`) and push to `main`.

---

# `octopurs` Roadmap (v0.6: Turnkey Installability, `Try it` UX & Real CI/Release Pipelines)

## 1. Pure POSIX `install.sh` & `octopurs init --targets`
- [x] Rewrite `install.sh` in pure POSIX `sh` (`sh -n install.sh` clean, zero bashisms), supporting `OCTOPURS_INSTALL_DIR` (`--dir`), `OCTOPURS_PREFIX` (`--prefix`), safe in-place replacement (never `rm -rf "$PWD"`), SHA-256 verification, and `~/.local/bin/octopurs` symlink on default global installs.
- [x] Support `octopurs init [dir] --targets <csv>` so users without all 4 system runtimes can scaffold a subset (e.g. `--targets go,js`).
- [x] Add crisp `## Try it and delete it (no global install)` and `## Install` sections near the top of `README.md`.

## 2. Real CI & Release workflows (zero dead `OCTOPURS_TOOLCHAIN_READY` gate)
- [x] Add `scripts/ci-bootstrap-toolchain.sh` to fast-bootstrap `gopurs`, `purust`, `purjs`, and `phpurs` from their official GitHub Releases (native + portable `.tgz`), shallow-clone `mu` + FFI stdlibs, fetch the 24 pure PureScript Registry packages, and optionally build `purwgsl.js`.
- [x] Upgrade `.github/workflows/ci.yml` to run static checks (`assets/*.svg` XML, `sh -n install.sh`, `bash -n` on all scripts & `examples/*/test.sh`, zero em-dashes), bootstrap the toolchain, run `make build`, `make test`, `examples/*/test.sh`, and smoke-test the exact `Try it and delete it` install flow in `/tmp` with `OCTOPURS_HTDOCS=/nonexistent`.
- [x] Upgrade `.github/workflows/release.yml` to build, smoke-test, checksum (`.sha256`), and publish multi-platform release bundles on `v*` tags without any manual repo-variable gate.
