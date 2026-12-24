# Ecosystem Packages Example (Go `go.mod` + Rust `Cargo.toml` + Node.js `package.json` + PHP `composer.json`)

One PureScript program ([`src/Main.purs`](src/Main.purs)) calling **real third-party packages from all four ecosystems** in a single run, with zero manual serialization:

- **Go (`go.mod`)**: [`github.com/cespare/xxhash/v2`](https://pkg.go.dev/github.com/cespare/xxhash/v2) (`xxHash64`) in [`src/GoHash.go`](src/GoHash.go).
- **Rust (`Cargo.toml`)**: [`crc32fast`](https://crates.io/crates/crc32fast) (SIMD-accelerated `CRC-32`) in [`src/RustChecksum.rs`](src/RustChecksum.rs).
- **Node.js (`package.json`)**: [`ms`](https://www.npmjs.com/package/ms) (human duration parsing and formatting) in [`src/JsDuration.js`](src/JsDuration.js).
- **PHP (`composer.json`)**: [`cocur/slugify`](https://packagist.org/packages/cocur/slugify) (loaded automatically via `vendor/autoload.php`) in [`src/PhpSlug.php`](src/PhpSlug.php), calling Rust directly over UDS (`Go -> PHP -> Rust`).

## Run

One command from the `octopurs` root directory (automatically installs npm and Composer packages on the first run):

```bash
./examples/ecosystem-packages/test.sh
```
