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
echo "$OUT" | grep -q "ERLANG_RUST_BEAM_OK:"
echo "$OUT" | grep -q "warm ETS jobs=#1"
echo "$OUT" | grep -q "warm ETS jobs=#2"
