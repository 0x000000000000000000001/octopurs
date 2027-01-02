# Ruby (YJIT) + Rust Direct Mesh (`examples/ruby-rust-yjit`)

A 3-runtime polyglot billing pipeline (`Go -> Ruby -> Rust`) written in one typed PureScript codebase:

- **Go (`@Go`, `gopurs`)**: entry orchestrator calling `@Ruby` over local Unix Domain Sockets.
- **Ruby 3.3+/4.x + YJIT (`@Ruby`, `puruby`)**: warm `Octo.Resource` singleton counter, automatic `ruby --yjit` execution, idiomatic zero-leak `.rb` FFI (`BigDecimal`/exact `Rational` half-even financial rounding, `Digest::SHA256`, `RUBY_VERSION`, and `RubyVM::YJIT.enabled?`), and direct `Ruby -> Rust` `par2` binary calls.
- **Rust (`@Rust`, `purust`)**: native FNV-1a and XOR checksums over `Octo.Bytes` (`&[u8]`).

## Run

```bash
./examples/ruby-rust-yjit/test.sh
```
