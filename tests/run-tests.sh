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

TMP_DIR="$(mktemp -d /tmp/omnipurs-tests.XXXXXX)"
STANDALONE_PID=""
cleanup() {
  if [[ -n "$STANDALONE_PID" ]]; then
    kill "$STANDALONE_PID" 2>/dev/null || true
    wait "$STANDALONE_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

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
echo "=== Test 2: omnipurs run (4-runtime invoice-pipeline + active op_id=0 ping readiness) ==="
"$BIN" run "$ROOT/examples/invoice-pipeline" --trace >"$TMP_DIR/poc.out" 2>"$TMP_DIR/poc.err"
cat "$TMP_DIR/poc.out"
echo "--- IPC traces ---"
grep "\[ipc\]" "$TMP_DIR/poc.err" || true

grep -q "Invoice INV-2026-001 (Atelier Lumiere SAS / FR)" "$TMP_DIR/poc.out"
grep -q "total=150000 cents" "$TMP_DIR/poc.out"
grep -q "warmRenderCount=#1" "$TMP_DIR/poc.out"
grep -q "Invoice INV-2026-002 (Kuroshio Labs KK / JP)" "$TMP_DIR/poc.out"
grep -q "total=88000 cents" "$TMP_DIR/poc.out"
grep -q "warmRenderCount=#2" "$TMP_DIR/poc.out"
grep -q "header=\"%PDF-1.4\"" "$TMP_DIR/poc.out"
grep -q "\[ipc\] php -> rust#1" "$TMP_DIR/poc.err"
grep -q "\[ipc\] go -> php#1" "$TMP_DIR/poc.err"
grep -q "\[ipc\] go -> js#1" "$TMP_DIR/poc.err"
grep -q "\[ipc\] go -> js#2" "$TMP_DIR/poc.err"
grep -q "\[ipc\] go -> rust#2" "$TMP_DIR/poc.err"
echo "PASS: 4-runtime invoice-pipeline verified."

echo ""
echo "=== Test 3: Multi-type wire suite (recursive ADT, IEEE-754, Unicode, 128KB Bytes, throwOn/catchOn) ==="
WIRE_OUT="$("$BIN" run "$ROOT/tests/wire-suite" --no-trace)"
echo "$WIRE_OUT"
echo "$WIRE_OUT" | grep -q "WIRE_SUITE_OK:"
echo "PASS: multi-type wire suite passed across Go, Rust, PHP, and JS."

echo ""
echo "=== Test 4: Standalone 12-Factor TCP worker + omnipurs healthcheck + schema mismatch rejection ==="
TCP_PORT=19471
TCP_URI="tcp://127.0.0.1:${TCP_PORT}"
SCHEMA_HASH="$(echo "$INSPECT_OUT" | awk '/Schema hash:/ { print $3 }')"
RUST_WORKER="$ROOT/examples/invoice-pipeline/.omnipurs/bin/omni-rust"

OMNI_SELF=rust OMNI_LISTEN="$TCP_URI" OMNI_SCHEMA_HASH="$SCHEMA_HASH" "$RUST_WORKER" &
STANDALONE_PID=$!

READY=0
for _ in $(seq 1 40); do
  if "$BIN" healthcheck "$TCP_URI" --schema "$SCHEMA_HASH" >"$TMP_DIR/hc.out" 2>"$TMP_DIR/hc.err"; then
    READY=1
    break
  fi
  sleep 0.05
done
if [[ "$READY" -ne 1 ]]; then
  echo "FAIL: standalone Rust TCP worker failed healthcheck:" >&2
  cat "$TMP_DIR/hc.err" >&2
  exit 1
fi
cat "$TMP_DIR/hc.out"
grep -q "pong" "$TMP_DIR/hc.out"

# Wrong schema hash must be rejected cleanly by handshake!
set +e
BAD_HC="$("$BIN" healthcheck "$TCP_URI" --schema "0000badhash" 2>&1)"
BAD_HC_CODE=$?
set -e
echo "$BAD_HC"
if [[ "$BAD_HC_CODE" -eq 0 ]]; then
  echo "FAIL: expected schema hash mismatch to be rejected!" >&2
  exit 1
fi
echo "$BAD_HC" | grep -q "schema hash mismatch"

# Test actual Go -> Rust RPC over TCP (standalone, zero supervisor!)
mkdir -p "$TMP_DIR/tcp-app/src"
cat > "$TMP_DIR/tcp-app/omnipurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF
cat > "$TMP_DIR/tcp-app/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Effect.Console (log)
import Omni (Go, Rust, callOn, liftOnEffect, runMain)

main :: Effect Unit
main = runMain do
  ans <- callOn @Rust (pure (20 + 22))
  liftOnEffect (log ("TCP_RPC_OK=" <> show ans))
EOF
"$BIN" build "$TMP_DIR/tcp-app" -q
kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

TCP_SCHEMA="$("$BIN" inspect "$TMP_DIR/tcp-app" | awk '/Schema hash:/ { print $3 }')"
OMNI_SELF=rust OMNI_LISTEN="tcp://127.0.0.1:19472" OMNI_SCHEMA_HASH="$TCP_SCHEMA" \
  "$TMP_DIR/tcp-app/.omnipurs/bin/omni-rust" &
STANDALONE_PID=$!
for _ in $(seq 1 40); do
  if "$BIN" healthcheck "tcp://127.0.0.1:19472" --schema "$TCP_SCHEMA" >/dev/null 2>&1; then
    break
  fi
  sleep 0.05
done
TCP_RPC_OUT="$(OMNI_SELF=go OMNI_ADDR_RUST="tcp://127.0.0.1:19472" OMNI_SCHEMA_HASH="$TCP_SCHEMA" \
  "$TMP_DIR/tcp-app/.omnipurs/bin/omni-go")"
echo "$TCP_RPC_OUT"
echo "$TCP_RPC_OUT" | grep -q "TCP_RPC_OK=42"
kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
echo "PASS: standalone TCP worker, healthcheck, schema mismatch rejection, and Go -> Rust TCP RPC verified."

echo ""
echo "=== Test 5: omnipurs init + run ==="
"$BIN" init "$TMP_DIR/init-app"
INIT_OUT="$("$BIN" run "$TMP_DIR/init-app" --no-trace)"
echo "$INIT_OUT"
echo "$INIT_OUT" | grep -q "\[go\] php wraps \[js got 42\]"
echo "PASS: omnipurs init + 4-runtime execution verified."

echo ""
echo "=== Test 6: Negative compile-time test (closure capture rejected by Omni.Split) ==="
mkdir -p "$TMP_DIR/neg-app/src"
cat > "$TMP_DIR/neg-app/src/Main.purs" <<'EOF'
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
NEG_OUT="$("$BIN" inspect "$TMP_DIR/neg-app" 2>&1)"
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
echo "All 6 omnipurs test suites passed!"
