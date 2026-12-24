#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
HTDOCS="${OCTOPURS_HTDOCS:-$(cd "$ROOT/.." && pwd)}"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

# Locate phpurs + phpurs-prelude for B1 (single-target PureScript library embedded inside plain PHP host)
resolve_phpurs_bin() {
  for cand in \
    "${PHPURS_BIN:-}" \
    "${OCTOPURS_BIN_DIR:+${OCTOPURS_BIN_DIR}/phpurs}" \
    "$ROOT/bin/phpurs" \
    "$HTDOCS/phpurs/phpurs/bin/phpurs" \
    "$(command -v phpurs 2>/dev/null || true)"; do
    if [[ -n "$cand" && -x "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

resolve_phpurs_prelude() {
  for cand in \
    "$ROOT/share/stdlib/phpurs/phpurs-prelude/src" \
    "$HTDOCS/phpurs/phpurs-prelude/src"; do
    if [[ -d "$cand" ]]; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

echo "=== [Step 0] Plain legacy PHP baseline (zero PureScript) ==="
OUT_0="$(php "$EXAMPLE_DIR/step-0-legacy-php/run.php")"
echo "$OUT_0"

echo ""
echo "=== [B1 Inside-Out] Plain PHP host untouched, calling phpurs-compiled PureScript Domain.Pricing in-process ==="
PHPURS_RESOLVED="$(resolve_phpurs_bin)"
PHPURS_PRELUDE="$(resolve_phpurs_prelude)"
B1_DIR="$EXAMPLE_DIR/b1-inside-out"
rm -rf "$B1_DIR/.phpurs-out"
"$PHPURS_RESOLVED" \
  --sources "$B1_DIR/src/Domain/Pricing.purs" \
  --sources "$PHPURS_PRELUDE/**/*.purs" \
  --output "$B1_DIR/.phpurs-out" -q
OUT_B1="$(php "$B1_DIR/run.php")"
rm -rf "$B1_DIR/.phpurs-out"
echo "$OUT_B1"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_B1")

echo ""
echo "=== [B2 Step 1] PureScript @Server (Go) entrypoint -> untouched legacy PHP via warm Octo.Resource ==="
INSPECT_1="$("$BIN" inspect "$EXAMPLE_DIR/step-1-entrypoint")"
echo "$INSPECT_1" | grep -q "Call graph:   go -> php"
OUT_1="$("$BIN" run "$EXAMPLE_DIR/step-1-entrypoint" --no-trace)"
echo "$OUT_1"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_1")

echo ""
echo "=== [B2 Step 2] PureScript Domain (ADTs + in-memory octopurs test) -> PHP only for legacy HTML receipt (also a valid permanent Go+PHP end-state) ==="
TEST_2="$("$BIN" test "$EXAMPLE_DIR/step-2-domain-in-purs")"
echo "$TEST_2"
echo "$TEST_2" | grep -q "DOMAIN_PRICING_TESTS_OK"
INSPECT_2="$("$BIN" inspect "$EXAMPLE_DIR/step-2-domain-in-purs")"
echo "$INSPECT_2" | grep -q "Call graph:   go -> php"
OUT_2="$("$BIN" run "$EXAMPLE_DIR/step-2-domain-in-purs" --no-trace)"
echo "$OUT_2"
diff -u <(printf '%s\n' "$OUT_0") <(printf '%s\n' "$OUT_2")

echo ""
echo "=== [B2 Step 3] Pure native Go binary -> PHP worker automatically disappears ==="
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
echo "STRANGLER_MIGRATION_OK: all 5 stages (Baseline, B1 Inside-Out, and B2 Steps 1-3) produced identical output."
