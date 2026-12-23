# Real Native Libraries Example (PHP GD + libsodium, Rust PNG parser, Node.js Brotli + Ed25519, Go)

One PureScript program ([`src/Main.purs`](src/Main.purs)) combining real native libraries across four ecosystems:

- **PHP (`phpurs`)**: native **GD** extension (`imagecreatetruecolor` / `imagepng`) generating a real PNG image + **libsodium** (`sodium_crypto_generichash` BLAKE2b).
- **Rust (`purust`)**: binary PNG header and chunk parser (`IHDR` width, height, bit depth, chunk count).
- **Node.js (`purjs`)**: native **Brotli** compression (`node:zlib`) and **Ed25519** signing + verification (`node:crypto` OpenSSL).
- **Go (`gopurs`)**: main orchestrator.

## Run

From the `octopurs` root directory:

```bash
./bin/octopurs run examples/real-libs --trace
```
