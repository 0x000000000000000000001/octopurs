# `octopurs` Backend CLI & IR Contract

This document defines the unified, 100% backwards-compatible CLI and intermediate representation (IR) contract between `octopurs` and every PureScript target compiler: `gopurs`, `purust`, `purjs`, `phpurs`, `purwgsl`, `purs-backend-erl` (Erlang/BEAM), `pypurs` (Python 3.12+), `javapurs` (Java / JVM), `sharpurs` (.NET C# & F#), `puruby` (Ruby 3.3+/4.x + YJIT), and future backends (Zig, Swift, etc.).

Its goal is twofold:
1. Keep `octopurs` orchestration target-agnostic with zero per-backend flag quirks or ad-hoc output path scraping.
2. Provide every backend repository with a short, concrete checklist that preserves 100% compatibility with existing standalone CLI usage.

---

## 1. Unified CLI Contract

When `octopurs` invokes a target backend on a pre-split slice, it calls a single uniform command shape:

```bash
<backend> --from-corefn \
  --output <corefn-dir> \
  --main <EntryModule> \
  --dev | --release \
  -o <deliverable-path> \
  [--profile-build]
```

### Required flags

| Flag | Semantics | Notes |
| --- | --- | --- |
| `--from-corefn` | Skip embedded `mu` type-checking and read pre-split TAST IR modules from `--output <dir>` (`<dir>/<Module>/corefn.json`, or `<dir>/corefn.pack` if present; see Section 4). | Already supported by `gopurs`, `purust`, `purjs`, `phpurs`, `purwgsl`, and `purs-backend-erl` (note: `purs-backend-erl` currently uses `--corefn-dir <dir>` while `--output` is its `.erl` build dir; see checklist). |
| `--output <dir>` | Directory containing the per-module TAST CoreFn inputs (and the backend's own incremental cache / intermediate build files). | Must never modify or delete `<dir>/<Module>/corefn.json` files owned by `octopurs`. |
| `--main <Module>` | Entry point PureScript module (e.g. `Main` or `Octo.Gen.WorkerRust`) exporting `main :: Effect Unit`. Enables reachability pruning and executable/bundle entry generation. | Optional only for library/shader-only invocations (e.g. `purwgsl` with `--kernel`). |
| `--dev` / `--release` | Compilation profile selector. `--release` is the default when omitted. `--dev` prioritizes minimal compile latency (skips expensive cross-module specialization/inlining, uses fast linker/debug flags). | Backends without separate optimization tiers (such as `purwgsl` or `purs-backend-erl`) should accept both flags as a silent no-op rather than failing with an unknown-flag error. |
| `-o <path>` | Uniformly write the final runnable deliverable to `<path>` (atomically or ready for atomic rename by the caller). | Deliverable semantics per target class: native executable (`gopurs`, `purust`), single-file runnable bundle (`purjs` `.mjs`, `phpurs` `.php`), compiled BEAM directory or escript (`purs-backend-erl`), or `.wgsl` file / output directory (`purwgsl`). |
| `--profile-build` | Emit a single structured JSON summary line on `stderr` prefixed with `[<backend>] build-profile: ` reporting per-phase millisecond timings. | Never pollutes `stdout`. Machine-readable by `octopurs` and benchmark harnesses. |

### Optional target-specific flags

Target-specific flags remain fully supported alongside the uniform contract:
- `purust`: `--cargo-toml <path>`, `--no-gpu`, `--no-auto-par`
- `phpurs`: `--autoload-path <path>`, `--bundle-only`
- `purjs`: `--bundle-only`, `--source-maps`
- `purwgsl`: `--kernel <fn>`, `--kernels <csv>`, `--layout <path>`
- `purs-backend-erl`: `--compile`, `--corefn-dir <dir>`
- `javapurs`: `--classpath <cp>`, `--package <pkg>`, `--no-main`, `--roots <csv>`
- `sharpurs`: `--ffi <dir>`, `--no-main`, `--namespace <ns>`, `--aot`, `--tfm <tfm>`, `sharp.packages.props` (with automatic `.cs` and `.fs` satellite `FFI.FSharp.fsproj` discovery)
- `puruby`: `--bundle-only`, `--ffi <dir>`, `--daemon` / `--no-daemon`, `--profile-build` (emits single-file `<output>/<Main>/main.bundle.rb` executed with automatic `ruby --yjit` detection and optional `Gemfile` / `BUNDLE_GEMFILE`)

### Standard `--profile-build` JSON schema

Backends emitting `--profile-build` should include a single line on `stderr`:

```text
[<backend>] build-profile: {"version":1,"status":"completed","mode":"release","modules":105,"corefn_read_ms":8.2,"corefn_decode_ms":24.9,"pbo_ms":142.0,"codegen_ms":58.0,"link_ms":91.0,"total_ms":324.1}
```

Required top-level numeric fields (all in milliseconds, `0` when skipped by cache or not applicable):
- `corefn_read_ms`: filesystem discovery and reading of `corefn.json` (or `corefn.pack`)
- `corefn_decode_ms`: parsing/deserializing IR into in-memory module structs (including topological sort)
- `pbo_ms`: `purescript-backend-optimizer` lowering, analysis, and rewrite passes
- `codegen_ms`: target source emission and disk writes
- `link_ms`: downstream native compiler/bundler step (`go build`, `cargo build`, `erlc`, JS/PHP bundler)
- `total_ms`: wall-clock duration of the backend invocation

Backends that already emit nested `phases` maps (like `purjs` and `phpurs` v1) can keep `phases` for detailed per-module profiling while also populating the 6 flat summary fields above at the top level for zero-adapter aggregation across all backends.

---

## 2. Empirical `corefn.json` Overhead Measurements

Before introducing any binary IR format, we measured the real cost of writing and reading `corefn.json` on Apple M4 Pro (macOS arm64) across both a small 4-runtime project and a large 4-runtime codebase.

### Dataset A: `examples/invoice-pipeline` (4 runtimes, ~105 modules/slice, 22.92 MiB total JSON)

| Stage / Backend | Files | `corefn.json` Size | Write / Read + Decode | Backend Total | Share of Total |
| --- | ---: | ---: | ---: | ---: | ---: |
| `octopurs` `emit+hash` (cold, parallel) | 423 | 22.92 MiB | `76 ms` | `10,455 ms` (full cold) | `0.7%` |
| `octopurs` `emit+hash` (warm incremental) | 0-1 dirty | - | `3 ms` | `8 ms` (0ms cutoff) | - |
| `gopurs --from-corefn --release --force` | 112 | 6.03 MiB | `11 ms` (`load TAST + sort`) | `369 ms` (warm `go build`) | `3.0%` |
| `purust --from-corefn --release --force` | 105 | 5.63 MiB | `13 ms` (`frontend_ms`) | `398 ms` (warm `cargo`) | `3.3%` |
| `purjs --from-corefn --release` (cached) | 102 | 5.58 MiB | `33.3 ms` (`8.2` read + `24.9` decode + `0.2` sort) | `55.3 ms` | `60.2%` |
| `phpurs --from-corefn --release` (cached) | 104 | 5.68 MiB | `35.3 ms` (`7.8` read + `27.3` decode + `0.2` sort) | `57.6 ms` | `61.3%` |

### Dataset B: Large multi-tier project (1,293-module JS slice, 95.67 MiB `corefn.json`)

| Backend Invocation | Files | `corefn.json` Size | `corefn.read` | `corefn.decode` | `load TAST + sort` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `purjs --from-corefn --dev` (cold / warm) | 1,293 | 95.67 MiB | `83.8 ms` | `370.9 ms` | **`537 ms`** |

### Objective engineering conclusions

1. **On cold builds, `corefn.json` is NOT the bottleneck.** Emitting all 4 slices takes `76 ms` in `octopurs`, and reading/decoding takes `11-35 ms` on 100-module slices (`~540 ms` on a 1,300-module slice out of a `9-16 s` cold build, i.e. 3-6%). Cold time is dominated by PBO optimization, `cargo`, and `go build`.
2. **On warm incremental 1-module edits of large (1,000+ module) slices, re-decoding unchanged `corefn.json` files IS the dominant bottleneck.** Because `octopurs` uses diff-aware writes (`writeFilesIfChangedBatch`, preserving `mtime` on untouched `corefn.json` files), a backend that scans and JSON-parses all 1,293 files on disk pays `~540 ms` before discovering 1,292 modules are cache hits (~65% of an ~800 ms incremental rebuild!).
3. **Recommended optimization order:**
   - **Priority 1 (zero format change, biggest win):** Under `--from-corefn`, stat each `<Module>/corefn.json` (`mtime_ns + byte_size`) against the backend's module cache index **before** reading/decoding the JSON file. On a 1-module edit of a 1,300-module slice, this cuts `corefn.read + corefn.decode` from `~540 ms` down to `< 15 ms` immediately with zero changes to `mu` or `octopurs`.
   - **Priority 2 (optional `corefn.pack` v1):** Once all backends share a unified `mu` version, an optional single-file binary `corefn.pack` (one shared PureScript encoder/decoder in `mu`) cuts cold disk I/O by ~3-4x (95.7 MiB JSON -> ~25-30 MiB binary) and removes 1,293 separate `open`/`read`/`close` syscalls and JSON string escaping.

---

## 3. Optional `corefn.pack` v1 Binary IR Spec (Implemented in `octopurs`)

`octopurs` implements the canonical `corefn.pack` v1 (`CFPK`) encoder, directory-index reader, and lossless decoder in `src/Octo/Compiler/CoreFnPack.purs` (verifiable on any project with `octopurs pack-check [dir]`, and emitted per slice via `--corefn-pack` / `corefn_pack = true` / `OCTO_COREFN_PACK=1`). On `examples/invoice-pipeline`, `corefn.pack` cuts on-disk IR size by ~2.0x (`6.39 MB` JSON -> `3.18 MB` single binary file) with ~40-50 ms encode and ~28-32 ms full decode across 100+ modules, and O(1) directory-only header reads in `< 0.5 ms`.

To avoid duplicating binary parsers across 6+ backend languages, backends adopting `corefn.pack` should share the exact same canonical PureScript decoder via `mu` (`Mu.CoreFn.Pack`). Every first-party backend already embeds `mu` as PureScript compiled to its host language (Go, Rust, JS, PHP, Python), so all backends inherit the exact same decoder automatically with zero drift.

### Detection & backwards compatibility

Under `--from-corefn --output <dir>`:
1. If `<dir>/corefn.pack` exists and has valid header magic `"CFPK"` + version `1`, decode modules from `<dir>/corefn.pack` (or read its module-offset index first so cached modules whose `content_hash` matches are skipped without decoding their AST bodies!).
2. Otherwise, transparently fall back to `<dir>/<Module>/corefn.json`.

### Wire layout (`corefn.pack` v1, little-endian)

```text
Header (16 bytes):
  0..4   magic        = "CFPK" (4 ASCII bytes)
  4..6   version      = 1 (u16 LE)
  6..8   flags        = 0 (u16 LE; reserved for optional zstd/lz4 compression)
  8..12  module_count = N (u32 LE)
  12..16 strtab_off   = byte offset of shared UTF-8 string table (u32 LE)

Module Directory (N entries, fixed order):
  name_str_id    : u32 LE   (index into string table, e.g. "Data.Maybe")
  path_str_id    : u32 LE   (source .purs path)
  content_hash   : 32 bytes (SHA-256 of canonical module payload for O(1) cache skip)
  body_offset    : u32 LE   (byte offset into Module Bodies section)
  body_length    : u32 LE   (byte length of encoded Mu.CoreFn.Module)

Module Bodies (N concatenated records):
  Compact tagged little-endian encoding of imports, exports, reExports, foreigns,
  dataDecls, and decls (all identifiers, module names, and labels stored as u32
  string-table IDs instead of repeated JSON strings).

String Table (at strtab_off):
  count : u32 LE
  entries[count]: len (u32 LE) + UTF-8 bytes
```

Key property: a backend with a warm incremental cache only reads the header + directory (`~60 KiB` for 1,300 modules), compares `content_hash`, and decodes ONLY the 1 dirty module body (`< 1 ms`)!

---

## 4. Per-Backend Alignment Checklist

Every backend already supports `--from-corefn` and `--output`. Below is the exact minimal delta for each repository so all backends conform cleanly to this contract while staying 100% backwards-compatible.

### `gopurs`
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `-o <path>`
- [ ] Add `--profile-build` emitting the standard `[gopurs] build-profile: {...}` JSON summary line on `stderr` (mapping existing `load TAST + sort`, `optimize + emit`, `go build`, and `backend total` timings).
- [ ] Fast `mtime+size` skip before reading/decoding unchanged `corefn.json` files under `--from-corefn` when cache entry matches.

### `purust`
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `-o <path>`, `--profile-build`
- [ ] Add flat summary keys (`corefn_read_ms`, `corefn_decode_ms`, `pbo_ms`, `codegen_ms`, `link_ms`, `total_ms`) alongside existing `frontend_ms`/`prepare_ms`/`optimize_emit_ms`/`workspace_ms` in `--profile-build` JSON (including `cargo build` time in `link_ms`).
- [ ] Fast `mtime+size` skip before reading/decoding unchanged `corefn.json` files under `--from-corefn`.

### `purjs`
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `--profile-build`
- [ ] Support `-o <path>` as a uniform alias writing the final single-file bundle directly to `<path>` (implies `--bundle-only` when `-o` ends in `.mjs`/`.js`).
- [ ] Add flat top-level summary keys (`corefn_read_ms`, `corefn_decode_ms`, `pbo_ms`, `codegen_ms`, `link_ms`, `total_ms`) to `--profile-build` JSON alongside existing `phases`.
- [ ] **High impact:** stat-based `mtime+size` skip before reading/decoding unchanged `corefn.json` files under `--from-corefn` (saves ~520 ms on 1-module incremental edits of 1,300-module slices).

### `phpurs`
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `--profile-build`
- [ ] Support `-o <path>` as a uniform alias writing the final single-file bundle directly to `<path>` (implies `--bundle-only` when `-o` ends in `.php`).
- [ ] Add flat top-level summary keys (`corefn_read_ms`, `corefn_decode_ms`, `pbo_ms`, `codegen_ms`, `link_ms`, `total_ms`) to `--profile-build` JSON alongside existing `phases`.
- [ ] Fast `mtime+size` skip before reading/decoding unchanged `corefn.json` files under `--from-corefn`.

### `purwgsl`
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--out <file.wgsl>`, `--out-dir <dir>`
- [ ] Accept `--dev` and `--release` cleanly as silent no-ops.
- [ ] Accept `-o <path>` as an alias for `--out <file.wgsl>` (when `<path>` ends in `.wgsl`) or `--out-dir <path>` (otherwise).
- [ ] Add `--profile-build` emitting the standard `[purwgsl] build-profile: {...}` JSON line on `stderr`.

### `purs-backend-erl` (Erlang / BEAM)
- [x] `--from-corefn`, `--corefn-dir <dir>`, `--output <dir>`, `--compile`, `--quiet`
- [ ] Accept `--dev` and `--release` cleanly as silent no-ops.
- [ ] Accept `--main <Module>` (optional reachability pruning / entrypoint validation).
- [ ] Add `--profile-build` emitting the standard `[purs-backend-erl] build-profile: {...}` JSON line on `stderr` (reporting `corefn_read_ms`, `corefn_decode_ms`, `pbo_ms`, `codegen_ms`, `link_ms` for `erlc`, and `total_ms`).

### `pypurs` (Python 3.12+)
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `--bundle-only`, `--profile-build`
- [ ] Support `-o <path>` as a uniform alias writing the final single-file bundle directly to `<path>` (implies `--bundle-only` when `-o` ends in `.py`).
- [ ] Add flat top-level summary keys (`corefn_read_ms`, `corefn_decode_ms`, `pbo_ms`, `codegen_ms`, `link_ms`, `total_ms`) to `--profile-build` JSON alongside existing phase timings.
- [ ] Fast `mtime+size` skip before reading/decoding unchanged `corefn.json` files under `--from-corefn`.

### `javapurs` (Java 17/21+ / JVM)
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `-o <path.jar>`, `--profile-build`, `--classpath <cp>`, `--no-cache`, `--roots <csv>`
- [x] Standalone zero-leak `lib/src/Octo/Runtime.java` (`package ffi.Octo; public final class Runtime`) with UDS/TCP v1 framing, JDK 21+ Virtual Threads (JDK 17 fallback), auto-SHM, W3C `traceparent`, `OCTO_METRICS_UDP` telemetry, `callStream` credits, and `javapurs-aff` (`Octo.Aff.fromAff`) support.

### `sharpurs` (.NET / C# & F#)
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `-o <path.dll>` (emitting `.dll` + `.runtimeconfig.json` + `.deps.json` + companion DLLs including `FFI.FSharp.dll`), `--profile-build`, `--no-cache`, `--roots <csv>`, `corefn.pack` v1 support
- [x] Standalone zero-leak `lib/src/Octo/Runtime.cs` (`namespace Octo.Runtime; public static class FFI`) with UDS/TCP v1 framing, async `Task` concurrency, per-request `CancellationToken`, auto-SHM, W3C `traceparent`, `OCTO_METRICS_UDP` telemetry, `callStream` credits, `sharpurs-aff` (`Octo.Aff.fromAff`), and both `.cs` + `.fs` FFI discovery.

### `puruby` (Ruby 3.3+/4.x + YJIT)
- [x] `--from-corefn`, `--output <dir>`, `--main <Module>`, `--dev` / `--release`, `--bundle-only`, `--daemon` / `--no-daemon`, `--profile-build` (emitting single-file `<output>/<Main>/main.bundle.rb`)
- [x] Standalone zero-leak `lib/src/Octo/Runtime.rb` (`# frozen_string_literal: true`, `ruby -cw` clean with zero warnings) with UDS/TCP v1 framing, warm demand-grown worker thread pool, `Thread.main[:rb_event_loop]` bridge for `puruby-aff` (`Octo.Aff.fromAff`), auto-SHM, W3C `traceparent`, `OCTO_METRICS_UDP` telemetry, `callStream` credits, worker recycling (`OCTO_MAX_REQUESTS`/`OCTO_MAX_MEMORY_MB`), automatic `ruby --yjit` detection, and optional `Gemfile`/Bundler discovery.

### Future backends (Zig, Swift, etc.)
Implement the 6 required flags from Section 1 (`--from-corefn`, `--output`, `--main`, `--dev`/`--release`, `-o`, `--profile-build`) plus a single `lib/src/Octo/Runtime.<ext>` implementing the v1 12-byte framed UDS/TCP protocol from [`docs/architecture.md`](architecture.md) to plug into `octopurs` as a first-class runtime target.
