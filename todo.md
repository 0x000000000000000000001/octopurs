# `octopurs` Roadmap (v0.4: Third-Party Ecosystem Packages, Large Spago Workspaces & Container Builds)

*v0.1 through v0.4 milestones (embedded `mu`, `CanCall`, `Octo.Split`, `Octo.CodecGen`, Go/Rust/JS/PHP/Browser/WGSL, UDS/TCP/HTTP/WS, `par2`/`parAll` on Go/Rust/JS, `withTimeout`/`CANCEL`, credited stream backpressure, CORS/CSRF/`X-Octo-Trace-Id`, Prometheus `/metrics` with RPC latency histograms, lazy/eager startup modes with immediate `503 starting -> 200 ok` `/healthz` readiness gating, single-binary CLI + TTL daemon, standalone release bundles + `install.sh`, third-party package managers across all 4 runtimes, large Spago workspace scaling, 22 end-to-end test suites) are complete.*

## 1. Native third-party package managers across all 4 server runtimes
- [x] **Go (`go.mod` / `go.sum`)**: auto-detect `go.mod` (and `go.sum`) in the project directory, stage `module gopurs/output` + external `require` / `replace` directives into `corefn/go/go.mod`, and include `go.mod`/`go.sum` in the Go slice cache hash.
- [x] **PHP (`composer.json` / `vendor/autoload.php`)**: auto-detect `vendor/autoload.php` and pass `--autoload-path` to `phpurs`, staging `vendor/` into `.octopurs/dist/` with relocatable autoload paths.
- [x] **Node.js (`package.json` / `node_modules`)**: preserve bare npm package imports, support `js_mode = "modular"` with a clean `octo-entry.mjs` launcher, and propagate `NODE_PATH` in `octopurs serve`.
- [x] **Rust (`Cargo.toml` / `Cargo.lock`)**: keep `--cargo-toml` integrated with `crates.io` dependencies and lockfile-aware slice caching.

## 2. Scaling `octopurs` to large multi-dependency Spago workspaces
- [x] Support `extra_sources` in `octopurs.toml` and repeatable `--extra-sources <glob>` on the CLI.
- [x] Fix `.spago/p` discovery for git `extraPackages` (`.spago/p/<pkg>/<commit>/src`) and exact `<pkg>-<digit>` stdlib deduplication (preventing prefix collisions such as `arrays` vs `arrays-zipper`), plus `PruneFilter` reachability pruning in `mu`.
- [x] Integrate JS FFI sibling module imports (`../Some.Module/index.js`) directly into `Octo.Split`'s declaration-level BFS (`splitModulesWithFfiDeps`) and filter pruned `reExports` entries cleanly (`Test 21`).
- [x] Validate cross-compiled Linux `arm64` multi-runtime container execution (`octopurs` + Go + Rust + PHP + modular JS over internal UDS).

## 3. Showcase example with real third-party packages in all 4 ecosystems (`examples/ecosystem-packages`)
- [x] Create `examples/ecosystem-packages` combining real external packages in one PureScript program (`go.mod` `github.com/cespare/xxhash/v2`, `Cargo.toml` `crc32fast`, `package.json` `ms`, `composer.json` `cocur/slugify`) with direct `PHP -> Rust` UDS call.
- [x] Print clear English runtime-attributed output showing each runtime and library explicitly.
- [x] Add `Test 20` in `tests/run-tests.sh` validating both `examples/ecosystem-packages/test.sh` and self-contained `.octopurs/dist/` `vendor/` staging.

## 4. Polished one-command runnable examples & documentation
- [x] Provide a single `./examples/<name>/test.sh` command for all five examples (`ecosystem-packages`, `invoice-pipeline`, `real-libs`, `fullstack-browser`, `docker-deploy`) documented in each example's `README.md`.
- [x] Update root `README.md` and `docs/architecture.md`.
- [x] Decouple `eager` vs `lazy` startup (`--eager` / `--lazy`, `startup = "eager" | "lazy"`, `OCTO_STARTUP`), forward `-- <args...>` in `serve` eager mode, and bind `GET /healthz` immediately at boot (`503 starting` -> `200 ok` once every worker passes `op_id = 0` ping and the entry point starts) (`Test 22`).
- [x] Verify all 22 end-to-end test suites pass cleanly and commit + push to `main`.

## Future milestones (external dependencies)
- [ ] Connect additional PureScript backends as they mature (`javapurs`, `sharpurs`, Python, etc.).
- [ ] Cut the first public tagged GitHub Release (`v0.4.0`) with multi-OS standalone bundles and Homebrew formula checksums.
