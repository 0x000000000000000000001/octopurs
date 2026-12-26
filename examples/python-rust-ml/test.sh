#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

OUT="$("$BIN" run "$EXAMPLE_DIR" --trace)"
echo "$OUT"
echo "$OUT" | grep -q "PYTHON_RUST_ML_OK:"
echo "$OUT" | grep -q "warmModelCall=#1"
echo "$OUT" | grep -q "warmModelCall=#2"
