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
echo "=== Test 7: Mode A docker-deploy (emit docker/k8s, PHP pool, OMNI_RUN_DIR, serve) ==="
"$BIN" emit docker "$ROOT/examples/docker-deploy" >/dev/null
"$BIN" emit k8s "$ROOT/examples/docker-deploy" >/dev/null
grep -q "ENTRYPOINT \[\"/usr/local/bin/omnipurs\", \"serve\", \"/app\"\]" "$ROOT/examples/docker-deploy/Dockerfile"
grep -q "readOnlyRootFilesystem: true" "$ROOT/examples/docker-deploy/k8s/deployment.yaml"
"$BIN" build "$ROOT/examples/docker-deploy" -q
DOCKER_OUT="$(OMNI_RUN_DIR="$TMP_DIR/docker-run" "$BIN" serve "$ROOT/examples/docker-deploy")"
echo "$DOCKER_OUT"
echo "$DOCKER_OUT" | grep -q "Mode A pool + recycle OK!"
echo "PASS: Mode A docker-deploy, PHP pool proxy, and serve verified."

echo ""
echo "=== Test 8: Real libraries showcase (PHP GD/sodium -> Rust PNG -> Node Brotli/Ed25519) ==="
REAL_OUT="$("$BIN" run "$ROOT/examples/real-libs" --no-trace)"
echo "$REAL_OUT"
echo "$REAL_OUT" | grep -q "REAL_LIBS_OK:"
echo "$REAL_OUT" | grep -q "320x80"
echo "$REAL_OUT" | grep -q "ed25519Verified=true"
echo "PASS: real-libs showcase verified."

echo ""
echo "=== Test 9: Palier 3 Full-Stack Browser <-> Go HTTP/WS <-> Rust UDS + security + placement ==="
FS_INSPECT="$("$BIN" inspect "$ROOT/examples/fullstack-browser")"
echo "$FS_INSPECT"
echo "$FS_INSPECT" | grep -q "\[PUBLIC go#1\]"
echo "$FS_INSPECT" | grep -q "\[rust#1\]"
"$BIN" build "$ROOT/examples/fullstack-browser" -q
if grep -q "node:" "$ROOT/examples/fullstack-browser/.omnipurs/public/browser.bundle.mjs"; then
  echo "FAIL: browser.bundle.mjs must not contain node: imports!" >&2
  exit 1
fi

FS_RUN_DIR="$TMP_DIR/fs-run"
FS_PORT=19481
FS_HEALTHZ_PORT=19482
OMNI_RUN_DIR="$FS_RUN_DIR" OMNI_HTTP_ADDR="127.0.0.1:${FS_PORT}" \
  "$BIN" serve "$ROOT/examples/fullstack-browser" --healthz "127.0.0.1:${FS_HEALTHZ_PORT}" \
  >"$TMP_DIR/fs.out" 2>"$TMP_DIR/fs.err" &
STANDALONE_PID=$!

FS_READY=0
for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:${FS_PORT}/healthz" >/dev/null 2>&1; then
    FS_READY=1
    break
  fi
  sleep 0.1
done
if [[ "$FS_READY" -ne 1 ]]; then
  echo "FAIL: fullstack-browser gateway failed to start:" >&2
  cat "$TMP_DIR/fs.err" >&2
  exit 1
fi

# Verify global manifest healthcheck AND supervisor /healthz endpoint!
OMNI_RUN_DIR="$FS_RUN_DIR" "$BIN" healthcheck | grep -q "all 1 workers healthy"
curl -sf "http://127.0.0.1:${FS_HEALTHZ_PORT}/healthz" | grep -q '"status":"ok"'
curl -sf "http://127.0.0.1:${FS_PORT}/" | grep -q "browser.bundle.mjs"

# Execute the real compiled browser.bundle.mjs over binary HTTP POST
HTTP_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OMNI_API_BASE = 'http://127.0.0.1:${FS_PORT}';
await import('$ROOT/examples/fullstack-browser/.omnipurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
echo "$HTTP_BUNDLE_OUT"
echo "$HTTP_BUNDLE_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$HTTP_BUNDLE_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=POST"

# Execute the real compiled browser.bundle.mjs over binary WebSocket
WS_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OMNI_API_BASE = 'http://127.0.0.1:${FS_PORT}';
globalThis.__OMNI_USE_WS = true;
await import('$ROOT/examples/fullstack-browser/.omnipurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
process.exit(0);
")"
echo "$WS_BUNDLE_OUT"
echo "$WS_BUNDLE_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$WS_BUNDLE_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=GET"

# Public boundary security checks
FS_SCHEMA="$(echo "$FS_INSPECT" | awk '/Schema hash:/ { print $3 }')"
CODE409="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: badhash" --data-binary "abcd" "http://127.0.0.1:${FS_PORT}/_omni/1")"
test "$CODE409" = "409"
CODE400="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: $FS_SCHEMA" --data-binary $'\x7f\x00\x00\x00' "http://127.0.0.1:${FS_PORT}/_omni/1")"
test "$CODE400" = "400"
CODE_UNK="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: $FS_SCHEMA" --data-binary "" "http://127.0.0.1:${FS_PORT}/_omni/99")"
test "$CODE_UNK" = "400"
curl -sf "http://127.0.0.1:${FS_PORT}/healthz" | grep -q '"status":"ok"'

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

# Negative placement tests: Go -> Browser and Browser -> PHP must fail at compile time!
mkdir -p "$TMP_DIR/neg-place-1/src" "$TMP_DIR/neg-place-2/src"
cat > "$TMP_DIR/neg-place-1/omnipurs.toml" <<'EOF'
entry = "Main"
target = "go"
EOF
cat > "$TMP_DIR/neg-place-1/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Omni (Browser, Go, callOn, runMain)
main :: Effect Unit
main = runMain (void (callOn @Browser (pure 1)))
EOF
set +e
NP1_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-1" 2>&1)"
NP1_CODE=$?
set -e
test "$NP1_CODE" -ne 0
echo "$NP1_OUT" | grep -q "OmniPlacementError"

cat > "$TMP_DIR/neg-place-2/omnipurs.toml" <<'EOF'
entry = "Main"
target = "browser"
EOF
cat > "$TMP_DIR/neg-place-2/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Omni (Browser, PHP, callOn, runMain)
main :: Effect Unit
main = runMain (void (callOn @PHP (pure 1)))
EOF
set +e
NP2_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-2" 2>&1)"
NP2_CODE=$?
set -e
test "$NP2_CODE" -ne 0
echo "$NP2_OUT" | grep -q "OmniPlacementError"
echo "PASS: Full-stack Browser <-> Go HTTP/WS <-> Rust UDS, security hardening, and placement errors verified."

echo ""
echo "All 9 omnipurs test suites passed!"
