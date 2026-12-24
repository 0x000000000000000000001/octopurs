#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

echo "=== [Step 0] Plain legacy PHP baseline (zero PureScript) ==="
OUT_0="$(php "$EXAMPLE_DIR/step-0-legacy-php/run.php")"
echo "$OUT_0"

echo ""
echo "=== [Step 1] PureScript @Server (Go) entrypoint -> untouched legacy PHP via warm Octo.Resource ==="
INSPECT_1="$("$BIN" inspect "$EXAMPLE_DIR/step-1-entrypoint")"
echo "$INSPECT_1" | grep -q "Call graph:   go -> php"
OUT_1="$("$BIN" run "$EXAMPLE_DIR/step-1-entrypoint" --no-trace)"
echo "$OUT_1"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_1")

echo ""
echo "=== [Step 2] PureScript Domain (ADTs + in-memory octopurs test) -> PHP only for legacy HTML receipt ==="
TEST_2="$("$BIN" test "$EXAMPLE_DIR/step-2-domain-in-purs")"
echo "$TEST_2"
echo "$TEST_2" | grep -q "DOMAIN_PRICING_TESTS_OK"
INSPECT_2="$("$BIN" inspect "$EXAMPLE_DIR/step-2-domain-in-purs")"
echo "$INSPECT_2" | grep -q "Call graph:   go -> php"
OUT_2="$("$BIN" run "$EXAMPLE_DIR/step-2-domain-in-purs" --no-trace)"
echo "$OUT_2"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_2")

echo ""
echo "=== [Step 3] Pure native Go binary -> PHP worker automatically disappears ==="
INSPECT_3="$("$BIN" inspect "$EXAMPLE_DIR/step-3-pure-native")"
echo "$INSPECT_3"
if echo "$INSPECT_3" | grep -q "php"; then
  echo "FAIL: step-3-pure-native should no longer reference PHP!" >&2
  exit 1
fi
OUT_3="$("$BIN" run "$EXAMPLE_DIR/step-3-pure-native" --no-trace)"
echo "$OUT_3"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_3")

echo ""
echo "STRANGLER_MIGRATION_OK: all 4 steps produced identical output and Step 3 dropped PHP automatically."
