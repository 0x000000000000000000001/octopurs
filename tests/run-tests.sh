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
grep -q 'ENTRYPOINT \["/app/omnipurs", "serve", "/app"\]' "$ROOT/examples/docker-deploy/Dockerfile"
grep -q "readOnlyRootFilesystem: true" "$ROOT/examples/docker-deploy/k8s/deployment.yaml"
"$BIN" build "$ROOT/examples/docker-deploy" -q
DOCKER_OUT="$(OMNI_RUN_DIR="$TMP_DIR/docker-run" "$BIN" serve "$ROOT/examples/docker-deploy")"
echo "$DOCKER_OUT"
echo "$DOCKER_OUT" | grep -q "PHP pool + recycle OK!"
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
echo "=== Test 10: Native typed streaming (callStreamOn across Rust, JS, PHP -> Go) ==="
STREAM_INSPECT="$("$BIN" inspect "$ROOT/tests/stream-suite")"
echo "$STREAM_INSPECT"
echo "$STREAM_INSPECT" | grep -q "\[STREAM rust#1\]"
echo "$STREAM_INSPECT" | grep -q "\[STREAM js#1\]"
echo "$STREAM_INSPECT" | grep -q "\[STREAM php#1\]"
STREAM_OUT="$("$BIN" run "$ROOT/tests/stream-suite" --trace 2>"$TMP_DIR/stream.err")"
echo "$STREAM_OUT"
echo "$STREAM_OUT" | grep -q "STREAM_SUITE_OK:"
grep -q "stream chunks=3" "$TMP_DIR/stream.err"
grep -q "stream chunks=4" "$TMP_DIR/stream.err"
grep -q "stream chunks=2" "$TMP_DIR/stream.err"
echo "PASS: typed streaming verified across Go, Rust, JS, and PHP."

echo ""
echo "=== Test 11: DX suite (zero-config, callOnAff, ArrayBuffer, 4MB Shm, minimal FFI, early cutoff, dist/, omnipurs test) ==="
DX_INSPECT="$("$BIN" inspect "$ROOT/tests/dx-suite" --main Main --target go)"
echo "$DX_INSPECT"
echo "$DX_INSPECT" | grep -q "\[OmniPerfHint\]"
MEM_TEST_OUT="$("$BIN" test "$ROOT/tests/dx-suite")"
echo "$MEM_TEST_OUT"
echo "$MEM_TEST_OUT" | grep -q "IN_MEMORY_TEST_OK=56"

"$BIN" build "$ROOT/tests/dx-suite" --main Main --target go --dist -q
CUTOFF_OUT="$("$BIN" build "$ROOT/tests/dx-suite" --main Main --target go --dist 2>&1)"
echo "$CUTOFF_OUT"
echo "$CUTOFF_OUT" | grep -q "slice cache hit: rust (0ms)"
echo "$CUTOFF_OUT" | grep -q "all target slices up-to-date (0ms early cutoff)"

FRESH_DIST="$TMP_DIR/fresh-dist"
mkdir -p "$FRESH_DIST"
cp -R "$ROOT/tests/dx-suite/.omnipurs/dist/." "$FRESH_DIST/"
DIST_OUT="$(OMNI_RUN_DIR="$TMP_DIR/dist-run" "$FRESH_DIST/omnipurs" serve "$FRESH_DIST")"
echo "$DIST_OUT"
echo "$DIST_OUT" | grep -q "DX_SUITE_OK: callOnAff=xor("
echo "$DIST_OUT" | grep -q "abLen=22"
echo "$DIST_OUT" | grep -q "shm4MB=4194304/4194304/4194304"
echo "PASS: DX suite (zero-config, callOnAff, ArrayBuffer, 4MB Shm, early cutoff, autonomous dist/, in-memory test) verified."

echo ""
echo "=== Test 12: purwgsl GPU compute kernel integration ==="
WGSL_OUT="$("$BIN" run "$ROOT/tests/wgsl-suite")"
echo "$WGSL_OUT"
echo "$WGSL_OUT" | grep -q "WGSL_SUITE_OK: cpuGo=(6.5,7.5) rust=(9.0,10.0)"
grep -q "@compute" "$ROOT/tests/wgsl-suite/.omnipurs/wgsl/gpukernel.wgsl"
grep -q "fn stepValue" "$ROOT/tests/wgsl-suite/.omnipurs/wgsl/gpukernel.wgsl"
test -f "$ROOT/tests/wgsl-suite/.omnipurs/wgsl/gpukernel.layout.js"
echo "PASS: purwgsl compute shader (.wgsl + .layout.js) and Go/Rust parity verified."

echo ""
echo "=== Test 13: omnipurs dev --watch targeted per-runtime hot-reload ==="
DEV_PROJ="$TMP_DIR/dev-proj"
mkdir -p "$DEV_PROJ"
cp -R "$ROOT/examples/fullstack-browser/src" "$ROOT/examples/fullstack-browser/public" "$ROOT/examples/fullstack-browser/omnipurs.toml" "$DEV_PROJ/"
DEV_PORT=19495
DEV_RUN="$TMP_DIR/dev-run"
OMNI_RUN_DIR="$DEV_RUN" OMNI_HTTP_ADDR="127.0.0.1:${DEV_PORT}" \
  "$BIN" dev "$DEV_PROJ" --watch >"$TMP_DIR/dev.out" 2>"$TMP_DIR/dev.err" &
STANDALONE_PID=$!

for _ in $(seq 1 120); do
  if curl -sf "http://127.0.0.1:${DEV_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done
curl -sf "http://127.0.0.1:${DEV_PORT}/healthz" >/dev/null

GO_PID_1="$(pgrep -f "$DEV_PROJ/.omnipurs/bin/omni-go" || true)"
RUST_PID_1="$(pgrep -f "$DEV_PROJ/.omnipurs/bin/omni-rust" || true)"
sleep 1
sed -i "" 's/    hex/    format!("hot-{}", hex)/' "$DEV_PROJ/src/RustCrypto.rs"

for _ in $(seq 1 120); do
  if grep -q "hot-reloaded target(s): rust" "$TMP_DIR/dev.err" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
grep -q "hot-reloaded target(s): rust" "$TMP_DIR/dev.err"

GO_PID_2="$(pgrep -f "$DEV_PROJ/.omnipurs/bin/omni-go" || true)"
RUST_PID_2="$(pgrep -f "$DEV_PROJ/.omnipurs/bin/omni-rust" || true)"
test "$GO_PID_1" = "$GO_PID_2"
test "$RUST_PID_1" != "$RUST_PID_2"

DEV_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OMNI_API_BASE = 'http://127.0.0.1:${DEV_PORT}';
await import('$DEV_PROJ/.omnipurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 250));
")"
echo "$DEV_BUNDLE_OUT" | grep -q "sha256=hot-ce443c94"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
echo "PASS: omnipurs dev --watch targeted hot-reload (Go PID untouched, Rust hot-reloaded) verified."

echo ""
echo "=== Test 14: Browser <-> Node.js (JS) whitelisted public HTTP/WS gateway <-> Rust UDS ==="
JS_GW_PROJ="$TMP_DIR/fs-js-gateway"
mkdir -p "$JS_GW_PROJ"
cp -R "$ROOT/examples/fullstack-browser/src" "$ROOT/examples/fullstack-browser/public" "$ROOT/examples/fullstack-browser/omnipurs.toml" "$JS_GW_PROJ/"
cat > "$JS_GW_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude

import BrowserDom (appendLine)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Omni
  ( Browser
  , Bytes
  , JS
  , On
  , Rust
  , bytesFromUtf8
  , bytesLength
  , callOn
  , getHttpContext
  , liftOnEffect
  , runMain
  , setBrowserAuthToken
  )
import RustCrypto (signPayloadNative)

data SignOutcome
  = AuthRequired String
  | SignedDoc
      { docId :: String
      , digestHex :: String
      , byteLen :: Int
      , gatewayMethod :: String
      }

signDocument :: String -> Bytes -> On Browser SignOutcome
signDocument docId payload =
  callOn @JS do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        digestHex <- callOn @Rust do
          liftOnEffect (signPayloadNative docId payload)
        -- Re-read HTTP context after async UDS round-trip to verify AsyncLocalStorage propagation
        ctxAfter <- getHttpContext
        pure
          ( SignedDoc
              { docId
              , digestHex
              , byteLen: bytesLength payload
              , gatewayMethod: ctxAfter.method
              }
          )
      _ ->
        pure (AuthRequired ("missing or invalid bearer token on " <> ctx.path))

formatOutcome :: SignOutcome -> String
formatOutcome = case _ of
  AuthRequired reason -> "AUTH_REQUIRED:" <> reason
  SignedDoc d ->
    "SIGNED_OK:" <> d.docId
      <> " bytes=" <> show d.byteLen
      <> " method=" <> d.gatewayMethod
      <> " sha256=" <> d.digestHex

main :: Effect Unit
main = runMain do
  let payload = bytesFromUtf8 "omnipurs full-stack binary payload"
  unauth <- signDocument "DOC-001" payload
  liftOnEffect (appendLine ("unauth -> " <> formatOutcome unauth))

  setBrowserAuthToken "demo-secret-token"
  authed <- signDocument "DOC-001" payload
  liftOnEffect (appendLine ("authed -> " <> formatOutcome authed))
EOF

JS_GW_INSPECT="$("$BIN" inspect "$JS_GW_PROJ")"
echo "$JS_GW_INSPECT"
echo "$JS_GW_INSPECT" | grep -q "\[PUBLIC js#1\]"
echo "$JS_GW_INSPECT" | grep -q "\[rust#1\]"

JS_GW_PORT=19496
JS_GW_RUN="$TMP_DIR/js-gw-run"
OMNI_RUN_DIR="$JS_GW_RUN" OMNI_HTTP_ADDR="127.0.0.1:${JS_GW_PORT}" OMNI_MAX_PUBLIC_FRAME_BYTES=256 \
  "$BIN" run "$JS_GW_PROJ" >"$TMP_DIR/js-gw.out" 2>"$TMP_DIR/js-gw.err" &
STANDALONE_PID=$!

for _ in $(seq 1 120); do
  if curl -sf "http://127.0.0.1:${JS_GW_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.25
done
curl -sf "http://127.0.0.1:${JS_GW_PORT}/healthz" | grep -q '"gateway":"js"'
curl -sf "http://127.0.0.1:${JS_GW_PORT}/" | grep -q "browser.bundle.mjs"

JS_HTTP_OUT="$(node --input-type=module -e "
globalThis.__OMNI_API_BASE = 'http://127.0.0.1:${JS_GW_PORT}';
await import('$JS_GW_PROJ/.omnipurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
echo "$JS_HTTP_OUT"
echo "$JS_HTTP_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$JS_HTTP_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=POST"

JS_WS_OUT="$(node --input-type=module -e "
globalThis.__OMNI_API_BASE = 'http://127.0.0.1:${JS_GW_PORT}';
globalThis.__OMNI_USE_WS = true;
await import('$JS_GW_PROJ/.omnipurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
process.exit(0);
")"
echo "$JS_WS_OUT"
echo "$JS_WS_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$JS_WS_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=GET"

JS_GW_SCHEMA="$(echo "$JS_GW_INSPECT" | awk '/Schema hash:/ { print $3 }')"
JS_CODE409="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: badhash" --data-binary "abcd" "http://127.0.0.1:${JS_GW_PORT}/_omni/1")"
test "$JS_CODE409" = "409"
JS_CODE400="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: $JS_GW_SCHEMA" --data-binary $'\x7f\x00\x00\x00' "http://127.0.0.1:${JS_GW_PORT}/_omni/1")"
test "$JS_CODE400" = "400"
JS_CODE_UNK="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: $JS_GW_SCHEMA" --data-binary "" "http://127.0.0.1:${JS_GW_PORT}/_omni/99")"
test "$JS_CODE_UNK" = "400"
JS_BIG="$(python3 -c 'print("x" * 300, end="")')"
JS_CODE413="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Omni-Schema-Hash: $JS_GW_SCHEMA" --data-binary "$JS_BIG" "http://127.0.0.1:${JS_GW_PORT}/_omni/1")"
test "$JS_CODE413" = "413"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

# Negative placement test: Browser -> WGSL must also be rejected
mkdir -p "$TMP_DIR/neg-place-wgsl/src"
cat > "$TMP_DIR/neg-place-wgsl/omnipurs.toml" <<'EOF'
entry = "Main"
target = "browser"
EOF
cat > "$TMP_DIR/neg-place-wgsl/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Omni (Browser, WGSL, callOn, runMain)
main :: Effect Unit
main = runMain (void (callOn @WGSL (pure 1)))
EOF
set +e
NP3_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-wgsl" 2>&1)"
NP3_CODE=$?
set -e
test "$NP3_CODE" -ne 0
echo "$NP3_OUT" | grep -q "OmniPlacementError"
echo "PASS: Browser <-> Node.js (JS) public HTTP/WS gateway <-> Rust UDS, AsyncLocalStorage context, 409/400/413 hardening, and WGSL rejection verified."

echo ""
echo "=== Test 15: Polyglot CLI mode (lazy socket activation, single-binary --cli, stdin/argv/exit, parallel runs, daemon TTL) ==="
CLI_PROJ="$TMP_DIR/poly-cli-proj"
mkdir -p "$CLI_PROJ/src"
cat > "$CLI_PROJ/omnipurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF
cat > "$CLI_PROJ/src/CliIO.purs" <<'EOF'
module CliIO (getArgs, readStdin, exitWith) where

import Effect (Effect)

foreign import getArgs :: Effect (Array String)
foreign import readStdin :: Effect String
foreign import exitWith :: Int -> Effect Unit
EOF
cat > "$CLI_PROJ/src/CliIO.go" <<'EOF'
package cliio

import (
	"io"
	"os"
)

func GetArgs() []string {
	if len(os.Args) <= 1 {
		return []string{}
	}
	return os.Args[1:]
}

func ReadStdin() string {
	b, err := io.ReadAll(os.Stdin)
	if err != nil {
		return ""
	}
	return string(b)
}

func ExitWith(code int64) {
	os.Exit(int(code))
}
EOF
cat > "$CLI_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude

import CliIO (exitWith, getArgs, readStdin)
import Data.Array as Array
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Omni (Go, JS, PHP, Rust, callOn, liftOnEffect, runMain)

main :: Effect Unit
main = runMain do
  args <- liftOnEffect getArgs
  case Array.index args 0 of
    Just "--help" ->
      liftOnEffect (log "POLY_CLI_HELP: usage my-poly-cli <rust|cascade|js|fail>")
    Just "rust" -> do
      let word = case Array.index args 1 of
            Just w -> w
            Nothing -> "none"
      piped <- liftOnEffect readStdin
      res <- callOn @Rust (pure ("rust(" <> word <> ")"))
      liftOnEffect (log ("RUST_CLI_OK: res=" <> res <> " stdin=" <> piped))
    Just "cascade" -> do
      let word = case Array.index args 1 of
            Just w -> w
            Nothing -> "none"
      res <- callOn @PHP do
        inner <- callOn @Rust (pure ("rust(" <> word <> ")"))
        pure ("php(" <> inner <> ")")
      liftOnEffect (log ("CASCADE_CLI_OK: " <> res))
    Just "js" -> do
      res <- callOn @JS (pure "js-ok")
      liftOnEffect (log ("JS_CLI_OK: " <> res))
    Just "fail" ->
      liftOnEffect (exitWith 42)
    _ ->
      liftOnEffect (log "UNKNOWN_CMD")
EOF

# 1. Package single self-extracting CLI binary
CLI_BIN="$TMP_DIR/my-poly-cli"
"$BIN" build "$CLI_PROJ" --cli -o "$CLI_BIN"
test -x "$CLI_BIN"

# 2. Fast --help path: 0 workers activated, zero [ipc] lines even with OMNI_TRACE=1
HELP_OUT="$(OMNI_TRACE=1 "$CLI_BIN" --help 2>"$TMP_DIR/cli-help.err")"
echo "$HELP_OUT"
echo "$HELP_OUT" | grep -q "POLY_CLI_HELP:"
test ! -s "$TMP_DIR/cli-help.err"

# 3. Stdin pipe + argv passthrough + lazy Rust-only activation
RUST_CLI_OUT="$(printf "hello-pipe" | "$CLI_BIN" rust world)"
echo "$RUST_CLI_OUT"
echo "$RUST_CLI_OUT" | grep -q "RUST_CLI_OK: res=rust(world) stdin=hello-pipe"

# 4. Cascading lazy socket activation (Go -> PHP -> Rust)
CASCADE_CLI_OUT="$("$CLI_BIN" cascade boom)"
echo "$CASCADE_CLI_OUT"
echo "$CASCADE_CLI_OUT" | grep -q "CASCADE_CLI_OK: php(rust(boom))"

# 5. Exact exit code propagation
set +e
"$CLI_BIN" fail
CLI_FAIL_CODE=$?
set -e
test "$CLI_FAIL_CODE" = "42"

# 6. 4 parallel invocations (mkdtemp socket isolation, zero collisions)
for idx in 1 2 3 4; do
  (printf "in-%s" "$idx" | "$CLI_BIN" rust "p$idx" > "$TMP_DIR/cli-par-$idx.out") &
done
wait
for idx in 1 2 3 4; do
  grep -q "RUST_CLI_OK: res=rust(p$idx) stdin=in-$idx" "$TMP_DIR/cli-par-$idx.out"
done

# 7. Warm daemon TTL mode: spawns daemon on 1st call, activates ONLY rust, reuses PID on 2nd call, auto-exits after TTL
DAEMON_OUT_1="$(printf "d1" | OMNI_CLI_DAEMON_TTL=2s "$CLI_BIN" rust warm1)"
echo "$DAEMON_OUT_1" | grep -q "RUST_CLI_OK: res=rust(warm1) stdin=d1"

DAEMON_SOCK="$(ls /tmp/omni-d-$(id -u)-*/daemon.sock 2>/dev/null | head -n 1)"
test -n "$DAEMON_SOCK"
DAEMON_DIR_PATH="$(dirname "$DAEMON_SOCK")"
STATS_1="$(python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
s.sendall(b'STATS\n')
print(s.recv(4096).decode().strip())
" "$DAEMON_SOCK")"
echo "daemon stats: $STATS_1"
echo "$STATS_1" | grep -q '"rust"'
! echo "$STATS_1" | grep -q '"php"'
! echo "$STATS_1" | grep -q '"js"'
PID_1="$(echo "$STATS_1" | python3 -c "import json,sys; print(json.load(sys.stdin)['pid'])")"

DAEMON_OUT_2="$(printf "d2" | OMNI_CLI_DAEMON_TTL=2s "$CLI_BIN" rust warm2)"
echo "$DAEMON_OUT_2" | grep -q "RUST_CLI_OK: res=rust(warm2) stdin=d2"
STATS_2="$(python3 -c "
import socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.connect(sys.argv[1])
s.sendall(b'STATS\n')
print(s.recv(4096).decode().strip())
" "$DAEMON_SOCK")"
PID_2="$(echo "$STATS_2" | python3 -c "import json,sys; print(json.load(sys.stdin)['pid'])")"
test "$PID_1" = "$PID_2"

# Wait for TTL expiry and confirm daemon exited cleanly and removed its socket directory
for _ in $(seq 1 40); do
  if [ ! -e "$DAEMON_DIR_PATH" ]; then
    break
  fi
  sleep 0.2
done
test ! -e "$DAEMON_DIR_PATH"

# 8. Direct `omnipurs run --cli -- <args>` dev mode
RUN_CLI_OUT="$(printf "dev-pipe" | "$BIN" run "$CLI_PROJ" --cli -- rust direct-run)"
echo "$RUN_CLI_OUT"
echo "$RUN_CLI_OUT" | grep -q "RUST_CLI_OK: res=rust(direct-run) stdin=dev-pipe"
echo "PASS: CLI mode (lazy activation, single-binary --cli, stdin/argv/exit, parallel runs, daemon TTL auto-reap) verified."

echo ""
echo "All 15 omnipurs test suites passed!"
