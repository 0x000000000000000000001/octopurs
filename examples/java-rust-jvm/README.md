# Java (JVM) + Rust Direct Mesh (`examples/java-rust-jvm`)

A 3-runtime polyglot ledger pipeline (`Go -> Java -> Rust`) written in one typed PureScript codebase:

- **Go (`@Go`, `gopurs`)**: entry orchestrator calling `@Java` over local Unix Domain Sockets.
- **Java 17/21+ (`@Java`, `javapurs`)**: warm `Octo.Resource` singleton counter, Virtual Threads execution on JDK 21+, idiomatic zero-leak `.java` FFI (`BigDecimal` half-even financial rounding and `MessageDigest` SHA-256), and direct `Java -> Rust` `par2` binary calls.
- **Rust (`@Rust`, `purust`)**: native FNV-1a and XOR checksums over `Octo.Bytes` (`&[u8]`).

## Run

```bash
./examples/java-rust-jvm/test.sh
```
