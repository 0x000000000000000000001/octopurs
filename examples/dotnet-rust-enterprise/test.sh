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
echo "$OUT" | grep -q "DOTNET_RUST_ENTERPRISE_OK:"
echo "$OUT" | grep -q "discountPct=20 totalCents=11520"
echo "$OUT" | grep -q "discountPct=10 totalCents=14648"
echo "$OUT" | grep -q "warmOrderCall=#1"
echo "$OUT" | grep -q "warmOrderCall=#2"
