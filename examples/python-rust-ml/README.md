# Python 3.12+ & Rust Scoring Pipeline (`Go -> Python -> Rust`)

One typed PureScript program ([`src/Main.purs`](src/Main.purs)) combining three runtimes with zero FastAPI glue, zero JSON codecs, and zero microservices:

- **Go (`gopurs`)**: main orchestrator.
- **Python 3.12+ (`pypurs`)**: idiomatic `.py` FFI ([`src/PyModel.py`](src/PyModel.py)) using standard Python 3.12+ (`math`, `statistics`, `hashlib`), a warm per-worker `Octo.Resource` counter (the same primitive used to keep a PyTorch/NumPy/scikit-learn model loaded in memory across calls), and direct `Python -> Rust` calls over local Unix sockets (`par2`).
- **Rust (`purust`)**: fast native binary FNV-1a and XOR checksums ([`src/RustDigest.rs`](src/RustDigest.rs)) operating directly on `&[u8]` (`Bytes`).

Adding PyPI packages (`numpy`, `torch`, `polars`, `scikit-learn`) requires no changes to `octopurs`: create a local `.venv` (or `uv venv`), and `octopurs` automatically picks up `.venv/bin/python3` and tracks `pyproject.toml` / `uv.lock` / `requirements.txt` in its slice cache.

## Run

One command from the `octopurs` root directory (requires Python 3.12+):

```bash
./examples/python-rust-ml/test.sh
```
