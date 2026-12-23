#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export OMNIPURS_HOME="${OMNIPURS_HOME:-$ROOT}"
export OMNIPURS_HTDOCS="${OMNIPURS_HTDOCS:-$(cd "$ROOT/.." && pwd)}"
BIN="$ROOT/bin/omnipurs"

if [[ ! -x "$BIN" ]]; then
  echo "Error: $BIN not found. Run 'make build' first." >&2
  exit 1
fi

echo "=== Test 1: omnipurs inspect (call graph, projection narrowing, schema hash) ==="
INSPECT_OUT="$("$BIN" inspect "$ROOT/examples/invoice-pipeline")"
echo "$INSPECT_OUT"

echo "$INSPECT_OUT" | grep -q "Call graph:.*php -> rust"
echo "$INSPECT_OUT" | grep -q "Start order:.*rust.*go"
echo "$INSPECT_OUT" | grep -q "captures: (invoice.country :: Country, invoice.subtotalCents :: Int)"
echo "$INSPECT_OUT" | grep -q "captures: (rendered.html :: String)"
echo "$INSPECT_OUT" | grep -q "captures: (staged.handle :: Int)"
echo "PASS: inspect output verified."

echo ""
echo "=== Test 2: omnipurs run (4-runtime Go + PHP + JS + Rust over UDS) ==="
RUN_STDOUT="$(mktemp)"
RUN_STDERR="$(mktemp)"
trap 'rm -f "$RUN_STDOUT" "$RUN_STDERR"; rm -rf /tmp/omnipurs-neg-test' EXIT

"$BIN" run "$ROOT/examples/invoice-pipeline" --trace >"$RUN_STDOUT" 2>"$RUN_STDERR"
cat "$RUN_STDOUT"
echo "--- IPC traces ---"
grep "\[ipc\]" "$RUN_STDERR" || true

grep -q "Invoice INV-2026-001 (Atelier Lumiere SAS / FR)" "$RUN_STDOUT"
grep -q "total=150000 cents" "$RUN_STDOUT"
grep -q "warmRenderCount=#1" "$RUN_STDOUT"
grep -q "Invoice INV-2026-002 (Kuroshio Labs KK / JP)" "$RUN_STDOUT"
grep -q "total=88000 cents" "$RUN_STDOUT"
grep -q "warmRenderCount=#2" "$RUN_STDOUT"
grep -q "header=\"%PDF-1.4\"" "$RUN_STDOUT"
grep -q "PHP .* (phpurs)" "$RUN_STDOUT"
grep -q "Rust native SHA-256/HMAC (purust)" "$RUN_STDOUT"
grep -q "\[ipc\] php -> rust#1" "$RUN_STDERR"
grep -q "\[ipc\] go -> php#1" "$RUN_STDERR"
grep -q "\[ipc\] go -> js#1" "$RUN_STDERR"
grep -q "\[ipc\] go -> js#2" "$RUN_STDERR"
grep -q "\[ipc\] go -> rust#2" "$RUN_STDERR"
echo "PASS: 4-runtime UDS execution + direct mesh (PHP -> Rust) + warm Resource + Handle verified."

echo ""
echo "=== Test 3: Negative compile-time test (closure capture rejected by Omni.Split) ==="
rm -rf /tmp/omnipurs-neg-test
mkdir -p /tmp/omnipurs-neg-test/src
cat > /tmp/omnipurs-neg-test/src/Main.purs <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Omni (Go, Rust, On, callOn, runMain)

bad :: (Int -> Int) -> On Go Int
bad f = callOn @Rust (pure (f 41))

main :: Effect Unit
main = runMain (void (bad (_ + 1)))
EOF

set +e
NEG_OUT="$("$BIN" inspect /tmp/omnipurs-neg-test 2>&1)"
NEG_CODE=$?
set -e
echo "$NEG_OUT"
if [[ "$NEG_CODE" -eq 0 ]]; then
  echo "FAIL: expected closure capture to be rejected!" >&2
  exit 1
fi
echo "$NEG_OUT" | grep -q "OmniWireError"
echo "$NEG_OUT" | grep -q "cannot serialize function/closure"
echo "PASS: non-serializable closure capture cleanly rejected at compile time."

echo ""
echo "All omnipurs tests passed!"
