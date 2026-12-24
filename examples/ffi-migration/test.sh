#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

echo "=== [Baseline] Existing PureScript Node.js app (TokenHash.js + ReceiptFmt.js) ==="
INSPECT_1="$("$BIN" inspect "$EXAMPLE_DIR/step-1-all-js")"
echo "$INSPECT_1" | grep -q "Entry:        Main (js)"
OUT_1="$("$BIN" run "$EXAMPLE_DIR/step-1-all-js" --no-trace)"
echo "$OUT_1"

echo ""
echo "=== [A1 Inside-Out] Keep JS entrypoint & ReceiptFmt.js untouched, offload TokenHash.rs to @Rust ==="
INSPECT_A1="$("$BIN" inspect "$EXAMPLE_DIR/a1-inside-out")"
echo "$INSPECT_A1" | grep -q "Entry:        Main (js)"
echo "$INSPECT_A1" | grep -q "Call graph:   js -> rust"
OUT_A1="$("$BIN" run "$EXAMPLE_DIR/a1-inside-out" --no-trace)"
echo "$OUT_A1"
diff -u <(printf '%s\n' "$OUT_1") <(printf '%s\n' "$OUT_A1")

echo ""
echo "=== [A2 Outside-In] Flip entry to Rust early (TokenHash.rs native, ReceiptFmt.js on @JS worker) ==="
INSPECT_2="$("$BIN" inspect "$EXAMPLE_DIR/step-2-hybrid-rust-entry")"
echo "$INSPECT_2" | grep -q "Entry:        Main (rust)"
echo "$INSPECT_2" | grep -q "Call graph:   rust -> js"
OUT_2="$("$BIN" run "$EXAMPLE_DIR/step-2-hybrid-rust-entry" --no-trace)"
echo "$OUT_2"
diff -u <(printf '%s\n' "$OUT_1") <(printf '%s\n' "$OUT_2")

echo ""
echo "=== [End-State 1: Single Native] Port ReceiptFmt.rs -> Node.js disappears automatically ==="
INSPECT_3="$("$BIN" inspect "$EXAMPLE_DIR/step-3-all-rust")"
echo "$INSPECT_3"
if echo "$INSPECT_3" | grep -q "js"; then
  echo "FAIL: step-3-all-rust should no longer reference Node.js!" >&2
  exit 1
fi
OUT_3="$("$BIN" run "$EXAMPLE_DIR/step-3-all-rust" --no-trace)"
echo "$OUT_3"
diff -u <(printf '%s\n' "$OUT_1") <(printf '%s\n' "$OUT_3")

echo ""
echo "=== [End-State 2: Permanent Polyglot] Native Rust entrypoint + ReceiptFmt.go on @Go (Node.js gone) ==="
INSPECT_POLY="$("$BIN" inspect "$EXAMPLE_DIR/step-3-polyglot-rust-go")"
echo "$INSPECT_POLY"
echo "$INSPECT_POLY" | grep -q "Entry:        Main (rust)"
echo "$INSPECT_POLY" | grep -q "Call graph:   rust -> go"
if echo "$INSPECT_POLY" | grep -q "js"; then
  echo "FAIL: step-3-polyglot-rust-go should no longer reference Node.js!" >&2
  exit 1
fi
OUT_POLY="$("$BIN" run "$EXAMPLE_DIR/step-3-polyglot-rust-go" --no-trace)"
echo "$OUT_POLY"
diff -u <(printf '%s\n' "$OUT_1") <(printf '%s\n' "$OUT_POLY")

echo ""
echo "FFI_MIGRATION_OK: all 5 stages (Baseline, A1, A2, 100% Rust, and Permanent Rust+Go) produced identical output."
