# .NET (C# + F#) + Rust Enterprise Mesh (`examples/dotnet-rust-enterprise`)

A 3-runtime polyglot enterprise quoting pipeline (`Go -> DotNet -> Rust`) written in one typed PureScript codebase, proving C# and F# interoperability inside the same `@DotNet` worker:

- **Go (`@Go`, `gopurs`)**: entry orchestrator calling `@DotNet` over local Unix Domain Sockets.
- **.NET (`@DotNet`, `sharpurs`)**: combines native **C# FFI** ([`src/CsEngine.cs`](src/CsEngine.cs): `decimal` banker's rounding, `SHA256.HashData`, runtime metadata) AND native **F# FFI** ([`src/FsPricing.fs`](src/FsPricing.fs): pattern-matched tier discounts and weighted risk scoring compiled automatically via `FFI.FSharp.fsproj`), a warm `Octo.Resource` singleton counter, and direct `DotNet -> Rust` `par2` binary calls.
- **Rust (`@Rust`, `purust`)**: native FNV-1a and XOR checksums over `Octo.Bytes` (`&[u8]`).

## Run

```bash
./examples/dotnet-rust-enterprise/test.sh
```
