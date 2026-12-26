# Erlang / BEAM & NIF-Free Rust Pipeline (`Go -> Erlang -> Rust`)

One typed PureScript program ([`src/Main.purs`](src/Main.purs)) combining Go, Erlang/OTP (via id3as's [`purescript-backend-erl`](https://github.com/id3as/purescript-backend-erl)), and Rust:

- **Go (`gopurs`)**: main orchestrator.
- **Erlang / BEAM (`purs-backend-erl`)**: native OTP `crypto:hash(sha256, ...)`, a warm named ETS counter table across calls ([`src/ErlOtp.erl`](src/ErlOtp.erl)), and parallel `par2` calls directly into Rust over local Unix sockets.
- **Rust (`purust`)**: fast native binary FNV-1a and XOR checksums ([`src/RustKernel.rs`](src/RustKernel.rs)) running in an isolated worker process instead of an in-process NIF, so a panic or long CPU burst can never crash or starve the BEAM VM.

## Run

One command from the `octopurs` root directory (requires `erl`/`erlc` and `purs-backend-erl`):

```bash
./examples/erlang-rust-beam/test.sh
```
