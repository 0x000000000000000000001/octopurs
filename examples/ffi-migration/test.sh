#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

echo "=== [Step 1] Existing PureScript Node.js app (TokenHash.js + ReceiptFmt.js) ==="
INSPECT_1="$("$BIN" inspect "$EXAMPLE_DIR/step-1-all-js")"
echo "$INSPECT_1" | grep -q "Entry:        Main (js)"
OUT_1="$("$BIN" run "$EXAMPLE_DIR/step-1-all-js" --no-trace)"
echo "$OUT_1"

echo ""
echo "=== [Step 2] Entry flipped to Rust (TokenHash.rs native, ReceiptFmt.js still on @JS worker) ==="
INSPECT_2="$("$BIN" inspect "$EXAMPLE_DIR/step-2-hybrid-rust-entry")"
echo "$INSPECT_2" | grep -q "Call graph:   rust -> js"
OUT_2="$("$BIN" run "$EXAMPLE_DIR/step-2-hybrid-rust-entry" --no-trace)"
echo "$OUT_2"
diff -u <(printf '%s\n' "$OUT_1") <(printf '%s\n' "$OUT_2")

echo ""
echo "=== [Step 3] Last FFI ported to Rust (ReceiptFmt.rs) -> Node.js disappears automatically ==="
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
echo "FFI_MIGRATION_OK: all 3 steps produced identical output and Step 3 dropped Node.js automatically."
