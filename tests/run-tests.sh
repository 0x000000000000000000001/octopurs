#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export OCTOPURS_HOME="${OCTOPURS_HOME:-$ROOT}"
if [[ -z "${OCTOPURS_HTDOCS:-}" ]]; then
  if [[ -x "$ROOT/../gopurs/gopurs/bin/gopurs" ]]; then
    export OCTOPURS_HTDOCS="$(cd "$ROOT/.." && pwd)"
  elif [[ -x "$ROOT/../../gopurs/gopurs/bin/gopurs" ]]; then
    export OCTOPURS_HTDOCS="$(cd "$ROOT/../.." && pwd)"
  else
    export OCTOPURS_HTDOCS="$(cd "$ROOT/.." && pwd)"
  fi
fi
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  echo "Error: $BIN not found. Run 'make build' first." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d /tmp/octopurs-tests.XXXXXX)"
STANDALONE_PID=""
EXTRA_PIDS=()
cleanup() {
  if [[ -n "$STANDALONE_PID" ]]; then
    kill "$STANDALONE_PID" 2>/dev/null || true
    wait "$STANDALONE_PID" 2>/dev/null || true
  fi
  for pid in "${EXTRA_PIDS[@]:-}"; do
    if [[ -n "$pid" ]]; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  rm -rf "$TMP_DIR"
}
trap cleanup EXIT

prune_rust_target() {
  rm -rf "$1/.octopurs/corefn/rust/purust_output/target"
}

echo "=== Test 1: octopurs inspect (call graph, projection narrowing, schema hash) ==="
INSPECT_OUT="$("$BIN" inspect "$ROOT/examples/invoice-pipeline")"
echo "$INSPECT_OUT"

echo "$INSPECT_OUT" | grep -q "Call graph:.*php -> rust"
echo "$INSPECT_OUT" | grep -q "Start order:.*rust.*go"
echo "$INSPECT_OUT" | grep -q "captures: (invoice.country :: Country, invoice.subtotalCents :: Int)"
echo "$INSPECT_OUT" | grep -q "captures: (rendered.html :: String)"
echo "$INSPECT_OUT" | grep -q "captures: (staged.handle :: Int)"
echo "PASS: inspect output verified."

echo ""
echo "=== Test 2: octopurs run (4-runtime invoice-pipeline + active op_id=0 ping readiness) ==="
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
echo "=== Test 3: Multi-type wire suite (recursive ADT, IEEE-754, Unicode, 128KB Bytes, throw/catch) ==="
WIRE_OUT="$("$BIN" run "$ROOT/tests/wire-suite" --no-trace)"
echo "$WIRE_OUT"
echo "$WIRE_OUT" | grep -q "WIRE_SUITE_OK:"
prune_rust_target "$ROOT/tests/wire-suite"
echo "PASS: multi-type wire suite passed across Go, Rust, PHP, and JS."

echo ""
echo "=== Test 4: Standalone 12-Factor TCP worker + octopurs healthcheck + schema mismatch rejection ==="
TCP_PORT=19471
TCP_URI="tcp://127.0.0.1:${TCP_PORT}"
SCHEMA_HASH="$(echo "$INSPECT_OUT" | awk '/Schema hash:/ { print $3 }')"
RUST_WORKER="$ROOT/examples/invoice-pipeline/.octopurs/bin/octo-rust"

OCTO_SELF=rust OCTO_LISTEN="$TCP_URI" OCTO_SCHEMA_HASH="$SCHEMA_HASH" "$RUST_WORKER" &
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
cat > "$TMP_DIR/tcp-app/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF
cat > "$TMP_DIR/tcp-app/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, Rust, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Go do
  ans <- call @Rust (pure (20 + 22))
  liftEffect (log ("TCP_RPC_OK=" <> show ans))
EOF
"$BIN" build "$TMP_DIR/tcp-app" -q
kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

TCP_SCHEMA="$("$BIN" inspect "$TMP_DIR/tcp-app" | awk '/Schema hash:/ { print $3 }')"
OCTO_SELF=rust OCTO_LISTEN="tcp://127.0.0.1:19472" OCTO_SCHEMA_HASH="$TCP_SCHEMA" \
  "$TMP_DIR/tcp-app/.octopurs/bin/octo-rust" &
STANDALONE_PID=$!
for _ in $(seq 1 40); do
  if "$BIN" healthcheck "tcp://127.0.0.1:19472" --schema "$TCP_SCHEMA" >/dev/null 2>&1; then
    break
  fi
  sleep 0.05
done
TCP_RPC_OUT="$(OCTO_SELF=go OCTO_ADDR_RUST="tcp://127.0.0.1:19472" OCTO_SCHEMA_HASH="$TCP_SCHEMA" \
  "$TMP_DIR/tcp-app/.octopurs/bin/octo-go")"
echo "$TCP_RPC_OUT"
echo "$TCP_RPC_OUT" | grep -q "TCP_RPC_OK=42"
kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$TMP_DIR/tcp-app"
prune_rust_target "$ROOT/examples/invoice-pipeline"
echo "PASS: standalone TCP worker, healthcheck, schema mismatch rejection, and Go -> Rust TCP RPC verified."

echo ""
echo "=== Test 5: octopurs init + run ==="
"$BIN" init "$TMP_DIR/init-app"
INIT_OUT="$("$BIN" run "$TMP_DIR/init-app" --no-trace)"
echo "$INIT_OUT"
echo "$INIT_OUT" | grep -q "\[go\] php wraps \[js got 42\]"
rm -rf "$TMP_DIR/init-app"
echo "PASS: octopurs init + 4-runtime execution verified."

echo ""
echo "=== Test 6: Negative compile-time test (closure capture rejected by Octo.Split) ==="
mkdir -p "$TMP_DIR/neg-app/src"
cat > "$TMP_DIR/neg-app/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Octo (Go, Rust, On, call, runMain)

bad :: (Int -> Int) -> On Go Int
bad f = call @Rust (pure (f 41))

main :: Effect Unit
main = runMain @Go (void (bad (_ + 1)))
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
echo "$NEG_OUT" | grep -q "OctoWireError"
echo "$NEG_OUT" | grep -q "cannot serialize function/closure"
echo "PASS: non-serializable closure capture cleanly rejected at compile time."

echo ""
echo "=== Test 7: Mode A docker-deploy (emit docker/k8s, PHP pool, OCTO_RUN_DIR, serve) ==="
"$BIN" emit docker "$ROOT/examples/docker-deploy" >/dev/null
"$BIN" emit k8s "$ROOT/examples/docker-deploy" >/dev/null
grep -q 'ENTRYPOINT \["/app/octopurs", "serve", "/app"\]' "$ROOT/examples/docker-deploy/Dockerfile"
grep -q "readOnlyRootFilesystem: true" "$ROOT/examples/docker-deploy/k8s/deployment.yaml"
"$BIN" build "$ROOT/examples/docker-deploy" -q
DOCKER_OUT="$(OCTO_RUN_DIR="$TMP_DIR/docker-run" "$BIN" serve "$ROOT/examples/docker-deploy")"
echo "$DOCKER_OUT"
echo "$DOCKER_OUT" | grep -q "PHP pool + recycle OK!"
prune_rust_target "$ROOT/examples/docker-deploy"
echo "PASS: Mode A docker-deploy, PHP pool proxy, and serve verified."

echo ""
echo "=== Test 8: Real libraries showcase (PHP GD/sodium -> Rust PNG -> Node Brotli/Ed25519) ==="
REAL_OUT="$("$BIN" run "$ROOT/examples/real-libs" --no-trace)"
echo "$REAL_OUT"
echo "$REAL_OUT" | grep -q "REAL_LIBS_OK:"
echo "$REAL_OUT" | grep -q "320x80"
echo "$REAL_OUT" | grep -q "ed25519Verified=true"
prune_rust_target "$ROOT/examples/real-libs"
echo "PASS: real-libs showcase verified."

echo ""
echo "=== Test 9: Palier 3 Full-Stack Browser <-> Go HTTP/WS <-> Rust UDS + security + placement ==="
FS_INSPECT="$("$BIN" inspect "$ROOT/examples/fullstack-browser")"
echo "$FS_INSPECT"
echo "$FS_INSPECT" | grep -q "\[PUBLIC go#1\]"
echo "$FS_INSPECT" | grep -q "\[rust#1\]"
"$BIN" build "$ROOT/examples/fullstack-browser" -q
if grep -q "node:" "$ROOT/examples/fullstack-browser/.octopurs/public/browser.bundle.mjs"; then
  echo "FAIL: browser.bundle.mjs must not contain node: imports!" >&2
  exit 1
fi

FS_RUN_DIR="$TMP_DIR/fs-run"
FS_PORT=19481
FS_HEALTHZ_PORT=19482
OCTO_RUN_DIR="$FS_RUN_DIR" OCTO_HTTP_ADDR="127.0.0.1:${FS_PORT}" \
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
OCTO_RUN_DIR="$FS_RUN_DIR" "$BIN" healthcheck | grep -q "all 1 workers healthy"
curl -sf "http://127.0.0.1:${FS_HEALTHZ_PORT}/healthz" | grep -q '"status":"ok"'
curl -sf "http://127.0.0.1:${FS_PORT}/" | grep -q "browser.bundle.mjs"

# Execute the real compiled browser.bundle.mjs over binary HTTP POST
HTTP_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${FS_PORT}';
await import('$ROOT/examples/fullstack-browser/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
echo "$HTTP_BUNDLE_OUT"
echo "$HTTP_BUNDLE_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$HTTP_BUNDLE_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=POST"

# Execute the real compiled browser.bundle.mjs over binary WebSocket
WS_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${FS_PORT}';
globalThis.__OCTO_USE_WS = true;
await import('$ROOT/examples/fullstack-browser/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
process.exit(0);
")"
echo "$WS_BUNDLE_OUT"
echo "$WS_BUNDLE_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$WS_BUNDLE_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=GET"

# Public boundary security checks
FS_SCHEMA="$(echo "$FS_INSPECT" | awk '/Schema hash:/ { print $3 }')"
CODE409="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: badhash" --data-binary "abcd" "http://127.0.0.1:${FS_PORT}/_octo/1")"
test "$CODE409" = "409"
CODE400="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: $FS_SCHEMA" --data-binary $'\x7f\x00\x00\x00' "http://127.0.0.1:${FS_PORT}/_octo/1")"
test "$CODE400" = "400"
CODE_UNK="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: $FS_SCHEMA" --data-binary "" "http://127.0.0.1:${FS_PORT}/_octo/99")"
test "$CODE_UNK" = "400"
curl -sf "http://127.0.0.1:${FS_PORT}/healthz" | grep -q '"status":"ok"'

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

# Negative placement tests: Go -> Browser and Browser -> PHP must fail at compile time!
mkdir -p "$TMP_DIR/neg-place-1/src" "$TMP_DIR/neg-place-2/src"
cat > "$TMP_DIR/neg-place-1/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
EOF
cat > "$TMP_DIR/neg-place-1/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Octo (Browser, Go, call, runMain)
main :: Effect Unit
main = runMain @Go (void (call @Browser (pure 1)))
EOF
set +e
NP1_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-1" 2>&1)"
NP1_CODE=$?
set -e
test "$NP1_CODE" -ne 0
echo "$NP1_OUT" | grep -qE "OctoPlacementError|CanCall"

cat > "$TMP_DIR/neg-place-2/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
EOF
cat > "$TMP_DIR/neg-place-2/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Octo (Browser, PHP, call, runMain)
main :: Effect Unit
main = runMain @Browser (void (call @PHP (pure 1)))
EOF
set +e
NP2_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-2" 2>&1)"
NP2_CODE=$?
set -e
test "$NP2_CODE" -ne 0
echo "$NP2_OUT" | grep -qE "OctoPlacementError|CanCall"
prune_rust_target "$ROOT/examples/fullstack-browser"
echo "PASS: Full-stack Browser <-> Go HTTP/WS <-> Rust UDS, security hardening, and placement errors verified."

echo ""
echo "=== Test 10: Native typed streaming (callStream across Rust, JS, PHP -> Go) ==="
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
prune_rust_target "$ROOT/tests/stream-suite"
echo "PASS: typed streaming verified across Go, Rust, JS, and PHP."

echo ""
echo "=== Test 11: DX suite (zero-config, callAff, ArrayBuffer, 4MB Shm, minimal FFI, early cutoff, dist/, octopurs test) ==="
DX_INSPECT="$("$BIN" inspect "$ROOT/tests/dx-suite" --main Main --target go)"
echo "$DX_INSPECT"
echo "$DX_INSPECT" | grep -q "\[OctoPerfHint\]"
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
cp -R "$ROOT/tests/dx-suite/.octopurs/dist/." "$FRESH_DIST/"
DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/dist-run" "$FRESH_DIST/octopurs" serve "$FRESH_DIST")"
echo "$DIST_OUT"
echo "$DIST_OUT" | grep -q "DX_SUITE_OK: callAff=xor("
echo "$DIST_OUT" | grep -q "abLen=22"
echo "$DIST_OUT" | grep -q "shm4MB=4194304/4194304/4194304"
rm -rf "$FRESH_DIST" "$TMP_DIR/dist-run"
prune_rust_target "$ROOT/tests/dx-suite"

# Regression: fast-path FFI edit must sync .octopurs/slice-hashes/<target>.sha256
# so a subsequent full-path Octo.Split boundary edit still hits 0ms slice cache on that target.
CUTOFF_SYNC="$TMP_DIR/cutoff-sync"
mkdir -p "$CUTOFF_SYNC/src"
cat > "$CUTOFF_SYNC/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
EOF
cat > "$CUTOFF_SYNC/src/PhpHelper.purs" <<'EOF'
module PhpHelper where
foreign import phpTag :: Int -> String
EOF
cat > "$CUTOFF_SYNC/src/PhpHelper.php" <<'EOF'
<?php
declare(strict_types=1);
namespace PhpHelper;
function phpTag(int $n): string {
    return "php-v1-" . strval($n);
}
EOF
cat > "$CUTOFF_SYNC/src/JsHelper.purs" <<'EOF'
module JsHelper where
foreign import jsTag :: Int -> String
EOF
cat > "$CUTOFF_SYNC/src/JsHelper.js" <<'EOF'
export const jsTag = (n) => "js-v1-" + String(n);
EOF
cat > "$CUTOFF_SYNC/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, PHP, JS, call, liftEffect, runMain)
import PhpHelper as PhpHelper
import JsHelper as JsHelper

main :: Effect Unit
main = runMain @Go do
  p <- call @PHP (pure (PhpHelper.phpTag 7))
  j <- call @JS (pure (JsHelper.jsTag 9))
  liftEffect (log ("SYNC_OK:" <> p <> ":" <> j))
EOF

"$BIN" build "$CUTOFF_SYNC" --dev -q
# 1. Fast-path PHP FFI edit -> only php compiles; updates slice-hashes/php.sha256
sed -i.bak 's/php-v1-/php-v2-/' "$CUTOFF_SYNC/src/PhpHelper.php" && rm -f "$CUTOFF_SYNC/src/PhpHelper.php.bak"
SYNC_PHP_OUT="$("$BIN" build "$CUTOFF_SYNC" --dev 2>&1)"
echo "$SYNC_PHP_OUT"
echo "$SYNC_PHP_OUT" | grep -q "0ms Octo.Split cache hit"
echo "$SYNC_PHP_OUT" | grep -q "slice cache hit: go (0ms)"
echo "$SYNC_PHP_OUT" | grep -q "slice cache hit: js (0ms)"
echo "$SYNC_PHP_OUT" | grep -q "compiling php in parallel"

# 2. Full-path boundary edit in Main.purs (same wire schema) -> php MUST still hit 0ms slice cache!
sed -i.bak 's/JsHelper.jsTag 9/JsHelper.jsTag 10/' "$CUTOFF_SYNC/src/Main.purs" && rm -f "$CUTOFF_SYNC/src/Main.purs.bak"
SYNC_BND_OUT="$("$BIN" build "$CUTOFF_SYNC" --dev 2>&1)"
echo "$SYNC_BND_OUT"
echo "$SYNC_BND_OUT" | grep -q "mu + Octo.Split OK"
echo "$SYNC_BND_OUT" | grep -q "slice cache hit: php (0ms)"
if echo "$SYNC_BND_OUT" | grep "compiling " | grep -q "php"; then
  echo "FAIL: php should not recompile after fast-path FFI edit + boundary edit" >&2
  exit 1
fi
SYNC_RUN_OUT="$("$BIN" run "$CUTOFF_SYNC" --dev)"
echo "$SYNC_RUN_OUT"
echo "$SYNC_RUN_OUT" | grep -q "SYNC_OK:php-v2-7:js-v1-10"
echo "PASS: DX suite (zero-config, callAff, ArrayBuffer, 4MB Shm, early cutoff + fast-path hash sync, autonomous dist/, in-memory test) verified."

echo ""
echo "=== Test 12: purwgsl GPU compute kernel integration ==="
WGSL_OUT="$("$BIN" run "$ROOT/tests/wgsl-suite")"
echo "$WGSL_OUT"
echo "$WGSL_OUT" | grep -q "WGSL_SUITE_OK: cpuGo=(6.5,7.5) rust=(9.0,10.0)"
grep -q "@compute" "$ROOT/tests/wgsl-suite/.octopurs/wgsl/gpukernel.wgsl"
grep -q "fn stepValue" "$ROOT/tests/wgsl-suite/.octopurs/wgsl/gpukernel.wgsl"
test -f "$ROOT/tests/wgsl-suite/.octopurs/wgsl/gpukernel.layout.js"
prune_rust_target "$ROOT/tests/wgsl-suite"
echo "PASS: purwgsl compute shader (.wgsl + .layout.js) and Go/Rust parity verified."

echo ""
echo "=== Test 13: octopurs dev --watch targeted per-runtime hot-reload ==="
DEV_PROJ="$TMP_DIR/dev-proj"
mkdir -p "$DEV_PROJ"
cp -R "$ROOT/examples/fullstack-browser/src" "$ROOT/examples/fullstack-browser/public" "$ROOT/examples/fullstack-browser/octopurs.toml" "$DEV_PROJ/"
DEV_PORT=19495
DEV_RUN="$TMP_DIR/dev-run"
OCTO_RUN_DIR="$DEV_RUN" OCTO_HTTP_ADDR="127.0.0.1:${DEV_PORT}" \
  "$BIN" dev "$DEV_PROJ" --watch >"$TMP_DIR/dev.out" 2>"$TMP_DIR/dev.err" &
STANDALONE_PID=$!

DEV_READY=0
for _ in $(seq 1 360); do
  if curl -sf "http://127.0.0.1:${DEV_PORT}/healthz" >/dev/null 2>&1; then
    DEV_READY=1
    break
  fi
  if ! kill -0 "$STANDALONE_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if [[ "$DEV_READY" -ne 1 ]]; then
  echo "FAIL: Test 13 octopurs dev --watch failed to become ready; dev.err:" >&2
  cat "$TMP_DIR/dev.err" >&2 || true
  exit 1
fi

GO_PID_1="$(pgrep -f "$DEV_PROJ/.octopurs/bin/octo-go" || true)"
RUST_PID_1="$(pgrep -f "$DEV_PROJ/.octopurs/bin/octo-rust" || true)"
sleep 1
python3 - "$DEV_PROJ/src/RustCrypto.rs" <<'PYEOF'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace("    hex", '    format!("hot-{}", hex)', 1), encoding="utf-8")
PYEOF

for _ in $(seq 1 320); do
  if grep -q "hot-reloaded target(s): rust" "$TMP_DIR/dev.err" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if ! grep -q "hot-reloaded target(s): rust" "$TMP_DIR/dev.err"; then
  echo "FAIL: Test 13 dev hot-reload did not trigger; dev.err:" >&2
  cat "$TMP_DIR/dev.err" >&2 || true
  exit 1
fi

GO_PID_2="$(pgrep -f "$DEV_PROJ/.octopurs/bin/octo-go" || true)"
RUST_PID_2="$(pgrep -f "$DEV_PROJ/.octopurs/bin/octo-rust" || true)"
test "$GO_PID_1" = "$GO_PID_2"
test "$RUST_PID_1" != "$RUST_PID_2"

DEV_BUNDLE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${DEV_PORT}';
await import('$DEV_PROJ/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 250));
")"
echo "$DEV_BUNDLE_OUT" | grep -q "sha256=hot-d66b3b3f"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$DEV_PROJ" "$DEV_RUN"
echo "PASS: octopurs dev --watch targeted hot-reload (Go PID untouched, Rust hot-reloaded) verified."

echo ""
echo "=== Test 14: Browser <-> Node.js (JS) whitelisted public HTTP/WS gateway <-> Rust UDS ==="
JS_GW_PROJ="$TMP_DIR/fs-js-gateway"
mkdir -p "$JS_GW_PROJ"
cp -R "$ROOT/examples/fullstack-browser/src" "$ROOT/examples/fullstack-browser/public" "$ROOT/examples/fullstack-browser/octopurs.toml" "$JS_GW_PROJ/"
cat > "$JS_GW_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude

import BrowserDom (appendLine)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Octo
  ( Browser
  , Bytes
  , JS
  , On
  , Rust
  , bytesFromUtf8
  , bytesLength
  , call
  , getHttpContext
  , liftEffect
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
  call @JS do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "demo-secret-token" -> do
        digestHex <- call @Rust do
          liftEffect (signPayloadNative docId payload)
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
main = runMain @Browser do
  let payload = bytesFromUtf8 "octopurs full-stack binary payload"
  unauth <- signDocument "DOC-001" payload
  liftEffect (appendLine ("unauth -> " <> formatOutcome unauth))

  setBrowserAuthToken "demo-secret-token"
  authed <- signDocument "DOC-001" payload
  liftEffect (appendLine ("authed -> " <> formatOutcome authed))
EOF

JS_GW_INSPECT="$("$BIN" inspect "$JS_GW_PROJ")"
echo "$JS_GW_INSPECT"
echo "$JS_GW_INSPECT" | grep -q "\[PUBLIC js#1\]"
echo "$JS_GW_INSPECT" | grep -q "\[rust#1\]"

JS_GW_PORT=19496
JS_GW_RUN="$TMP_DIR/js-gw-run"
OCTO_RUN_DIR="$JS_GW_RUN" OCTO_HTTP_ADDR="127.0.0.1:${JS_GW_PORT}" OCTO_MAX_PUBLIC_FRAME_BYTES=256 \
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
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${JS_GW_PORT}';
await import('$JS_GW_PROJ/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
echo "$JS_HTTP_OUT"
echo "$JS_HTTP_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$JS_HTTP_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=POST"

JS_WS_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${JS_GW_PORT}';
globalThis.__OCTO_USE_WS = true;
await import('$JS_GW_PROJ/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
process.exit(0);
")"
echo "$JS_WS_OUT"
echo "$JS_WS_OUT" | grep -q "unauth -> AUTH_REQUIRED:"
echo "$JS_WS_OUT" | grep -q "authed -> SIGNED_OK:DOC-001 bytes=34 method=GET"

JS_GW_SCHEMA="$(echo "$JS_GW_INSPECT" | awk '/Schema hash:/ { print $3 }')"
JS_CODE409="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: badhash" --data-binary "abcd" "http://127.0.0.1:${JS_GW_PORT}/_octo/1")"
test "$JS_CODE409" = "409"
JS_CODE400="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: $JS_GW_SCHEMA" --data-binary $'\x7f\x00\x00\x00' "http://127.0.0.1:${JS_GW_PORT}/_octo/1")"
test "$JS_CODE400" = "400"
JS_CODE_UNK="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: $JS_GW_SCHEMA" --data-binary "" "http://127.0.0.1:${JS_GW_PORT}/_octo/99")"
test "$JS_CODE_UNK" = "400"
JS_BIG="$(python3 -c 'print("x" * 300, end="")')"
JS_CODE413="$(curl -s -o /dev/null -w "%{http_code}" -X POST -H "X-Octo-Schema-Hash: $JS_GW_SCHEMA" --data-binary "$JS_BIG" "http://127.0.0.1:${JS_GW_PORT}/_octo/1")"
test "$JS_CODE413" = "413"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$JS_GW_PROJ" "$JS_GW_RUN"

# Negative placement test: Browser -> WGSL must also be rejected
mkdir -p "$TMP_DIR/neg-place-wgsl/src"
cat > "$TMP_DIR/neg-place-wgsl/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
EOF
cat > "$TMP_DIR/neg-place-wgsl/src/Main.purs" <<'EOF'
module Main where
import Prelude
import Effect (Effect)
import Octo (Browser, WGSL, call, runMain)
main :: Effect Unit
main = runMain @Browser (void (call @WGSL (pure 1)))
EOF
set +e
NP3_OUT="$("$BIN" inspect "$TMP_DIR/neg-place-wgsl" 2>&1)"
NP3_CODE=$?
set -e
test "$NP3_CODE" -ne 0
echo "$NP3_OUT" | grep -qE "OctoPlacementError|CanCall"
echo "PASS: Browser <-> Node.js (JS) public HTTP/WS gateway <-> Rust UDS, AsyncLocalStorage context, 409/400/413 hardening, and WGSL rejection verified."

echo ""
echo "=== Test 15: Polyglot CLI mode (lazy socket activation, single-binary --cli, stdin/argv/exit, parallel runs, daemon TTL) ==="
CLI_PROJ="$TMP_DIR/poly-cli-proj"
mkdir -p "$CLI_PROJ/src"
cat > "$CLI_PROJ/octopurs.toml" <<'EOF'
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
import Octo (Go, JS, PHP, Rust, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Go do
  args <- liftEffect getArgs
  case Array.index args 0 of
    Just "--help" ->
      liftEffect (log "POLY_CLI_HELP: usage my-poly-cli <rust|cascade|js|fail>")
    Just "rust" -> do
      let word = case Array.index args 1 of
            Just w -> w
            Nothing -> "none"
      piped <- liftEffect readStdin
      res <- call @Rust (pure ("rust(" <> word <> ")"))
      liftEffect (log ("RUST_CLI_OK: res=" <> res <> " stdin=" <> piped))
    Just "cascade" -> do
      let word = case Array.index args 1 of
            Just w -> w
            Nothing -> "none"
      res <- call @PHP do
        inner <- call @Rust (pure ("rust(" <> word <> ")"))
        pure ("php(" <> inner <> ")")
      liftEffect (log ("CASCADE_CLI_OK: " <> res))
    Just "js" -> do
      res <- call @JS (pure "js-ok")
      liftEffect (log ("JS_CLI_OK: " <> res))
    Just "fail" ->
      liftEffect (exitWith 42)
    _ ->
      liftEffect (log "UNKNOWN_CMD")
EOF

# 1. Package single self-extracting CLI binary
CLI_BIN="$TMP_DIR/my-poly-cli"
"$BIN" build "$CLI_PROJ" --cli -o "$CLI_BIN"
test -x "$CLI_BIN"

# 2. Fast --help path: 0 workers activated, zero [ipc] lines even with OCTO_TRACE=1
HELP_OUT="$(OCTO_TRACE=1 "$CLI_BIN" --help 2>"$TMP_DIR/cli-help.err")"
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
DAEMON_OUT_1="$(printf "d1" | OCTO_CLI_DAEMON_TTL=2s "$CLI_BIN" rust warm1)"
echo "$DAEMON_OUT_1" | grep -q "RUST_CLI_OK: res=rust(warm1) stdin=d1"

DAEMON_SOCK="$(ls /tmp/octo-d-$(id -u)-*/daemon.sock 2>/dev/null | head -n 1)"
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

DAEMON_OUT_2="$(printf "d2" | OCTO_CLI_DAEMON_TTL=2s "$CLI_BIN" rust warm2)"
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

# 8. Direct `octopurs run --cli -- <args>` dev mode
RUN_CLI_OUT="$(printf "dev-pipe" | "$BIN" run "$CLI_PROJ" --cli -- rust direct-run)"
echo "$RUN_CLI_OUT"
echo "$RUN_CLI_OUT" | grep -q "RUST_CLI_OK: res=rust(direct-run) stdin=dev-pipe"
rm -rf "$CLI_PROJ" "$CLI_BIN"
echo "PASS: CLI mode (lazy activation, single-binary --cli, stdin/argv/exit, parallel runs, daemon TTL auto-reap) verified."

echo ""
echo "=== Test 16: Native parallelism (par2/par3/parAll/parTraverse) + withTimeout + CANCEL (0x04) + isCancelled ==="
PAR_PROJ="$TMP_DIR/par-cancel-proj"
mkdir -p "$PAR_PROJ/src"
cat > "$PAR_PROJ/octopurs.toml" <<'EOF'
entry_module = "Main"
entry_target = "go"
trace = false
EOF

cat > "$PAR_PROJ/src/Waiter.purs" <<'EOF'
module Waiter where

import Prelude
import Effect (Effect)

foreign import sleepMs :: Int -> Effect Unit
foreign import nowMs :: Effect Int
foreign import writeMarker :: String -> String -> Effect Unit
EOF

cat > "$PAR_PROJ/src/Waiter.go" <<'EOF'
package waiter

import (
	"os"
	"time"
)

func SleepMs(ms int64) {
	if ms > 0 {
		time.Sleep(time.Duration(ms) * time.Millisecond)
	}
}

func NowMs() int64 {
	return time.Now().UnixMilli()
}

func WriteMarker(path string, content string) {
	_ = os.WriteFile(path, []byte(content), 0o644)
}
EOF

cat > "$PAR_PROJ/src/Waiter.rs" <<'EOF'
#![allow(non_snake_case)]

use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

pub fn sleepMs(ms: i64) {
    if ms > 0 {
        thread::sleep(Duration::from_millis(ms as u64));
    }
}

pub fn nowMs() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub fn writeMarker(path: &str, content: &str) {
    let _ = std::fs::write(path, content);
}
EOF

cat > "$PAR_PROJ/src/Waiter.js" <<'EOF'
import fs from "node:fs";

const sab = new SharedArrayBuffer(4);
const i32 = new Int32Array(sab);

export const sleepMs = (ms) => () => {
  if (ms > 0) Atomics.wait(i32, 0, 0, ms);
};

export const nowMs = () => Date.now();

export const writeMarker = (path) => (content) => () => {
  fs.writeFileSync(path, content, "utf8");
};
EOF

CANCEL_MARKER="$TMP_DIR/rust-cancel.marker"
cat > "$PAR_PROJ/src/Main.purs" <<EOF
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Octo (Go, JS, On, Rust, call, catch, isCancelled, liftEffect, par2, par3, parAll, parTraverse, runMain, withTimeout)
import Waiter as Waiter

waitUntilCancelled :: String -> Int -> On Rust String
waitUntilCancelled markerPath step = do
  if step >= 40 then pure "finished-without-cancel"
  else do
    liftEffect (Waiter.sleepMs 25)
    c <- isCancelled
    if c then do
      liftEffect (Waiter.writeMarker markerPath ("CANCELLED_AT=" <> show step))
      pure ("stopped@" <> show step)
    else
      waitUntilCancelled markerPath (step + 1)

main :: Effect Unit
main = runMain @Go do
  -- Warm up persistent connections first
  _ <- call @Rust (pure 1)
  _ <- call @JS (pure 1)

  -- 1. True parallel par2 across Rust (300ms) and JS (300ms): wall time must be < 520ms (sequential >= 600ms)
  t0 <- liftEffect Waiter.nowMs
  Tuple rRes jRes <- par2
    (call @Rust do
      liftEffect (Waiter.sleepMs 300)
      pure "rust-ok")
    (call @JS do
      liftEffect (Waiter.sleepMs 300)
      pure "js-ok")
  t1 <- liftEffect Waiter.nowMs
  let elapsed = t1 - t0

  -- 2. par3, parAll, parTraverse preserving order
  p3 <- par3 (call @Rust (pure 1)) (call @JS (pure 2)) (call @Rust (pure 3))
  allRes <- parAll
    [ call @Rust (pure 10)
    , call @JS (pure 20)
    , call @Rust (pure 30)
    , call @JS (pure 40)
    ]
  travRes <- parTraverse (\n -> call @Rust (pure (n * 3))) [ 1, 2, 3, 4, 5 ]

  -- 3. withTimeout triggers CANCEL (0x04), Rust observes isCancelled == true, UDS stays alive
  let markerPath = "$CANCEL_MARKER"
  timeoutMsg <- catch
    (withTimeout 90 (call @Rust (waitUntilCancelled markerPath 0)))
    (\err -> pure ("CAUGHT:" <> err))
  -- Subsequent RPC on the exact same persistent Rust UDS connection must succeed
  afterCancel <- call @Rust (pure 999)
  liftEffect (Waiter.sleepMs 60)

  let allStr = intercalate "," (map show allRes)
  let travStr = intercalate "," (map show travRes)
  liftEffect do
    when (rRes /= "rust-ok" || jRes /= "js-ok") (Exn.throw "par2 mismatch")
    when (elapsed >= 520) (Exn.throw ("par2 was not parallel: elapsed=" <> show elapsed <> "ms"))
    when (p3.a /= 1 || p3.b /= 2 || p3.c /= 3) (Exn.throw "par3 mismatch")
    when (allStr /= "10,20,30,40") (Exn.throw ("parAll mismatch: " <> allStr))
    when (travStr /= "3,6,9,12,15") (Exn.throw ("parTraverse mismatch: " <> travStr))
    when (afterCancel /= 999) (Exn.throw ("UDS broken after cancel: " <> show afterCancel))
    log ("PAR_CANCEL_OK: elapsed=" <> show elapsed <> "ms all=" <> allStr <> " trav=" <> travStr <> " after=" <> show afterCancel <> " timeout=" <> timeoutMsg)
EOF

PAR_OUT="$("$BIN" run "$PAR_PROJ" --no-trace)"
echo "$PAR_OUT"
echo "$PAR_OUT" | grep -q "PAR_CANCEL_OK:"
echo "$PAR_OUT" | grep -q "timeout=CAUGHT:octopurs RPC timeout"
test -f "$CANCEL_MARKER"
echo "Rust cancel marker: $(cat "$CANCEL_MARKER")"
grep -q "CANCELLED_AT=" "$CANCEL_MARKER"

# 4. Also verify real parallel par2 / parAll when entry target is @Rust (std::thread::scope)
RS_PAR_PROJ="$TMP_DIR/rs-par-proj"
mkdir -p "$RS_PAR_PROJ/src"
cp "$PAR_PROJ/src/Waiter.purs" "$PAR_PROJ/src/Waiter.go" "$PAR_PROJ/src/Waiter.rs" "$PAR_PROJ/src/Waiter.js" "$RS_PAR_PROJ/src/"
cat > "$RS_PAR_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Octo (Go, JS, Rust, call, liftEffect, par2, parAll, runMain)
import Waiter as Waiter

main :: Effect Unit
main = runMain @Rust do
  _ <- call @Go (pure 1)
  _ <- call @JS (pure 1)
  t0 <- liftEffect Waiter.nowMs
  Tuple gRes jRes <- par2
    (call @Go do
      liftEffect (Waiter.sleepMs 300)
      pure "go-ok")
    (call @JS do
      liftEffect (Waiter.sleepMs 300)
      pure "js-ok")
  t1 <- liftEffect Waiter.nowMs
  let elapsed = t1 - t0
  xs <- parAll [ call @Go (pure 10), call @JS (pure 20), call @Go (pure 30) ]
  let xsStr = intercalate "," (map show xs)
  liftEffect do
    when (gRes /= "go-ok" || jRes /= "js-ok") (Exn.throw "rust par2 mismatch")
    when (elapsed >= 520) (Exn.throw ("rust par2 was not parallel: elapsed=" <> show elapsed <> "ms"))
    when (xsStr /= "10,20,30") (Exn.throw ("rust parAll mismatch: " <> xsStr))
    log ("RUST_PAR_OK: elapsed=" <> show elapsed <> "ms xs=" <> xsStr)
EOF
RS_PAR_OUT="$("$BIN" run "$RS_PAR_PROJ" --target rust --no-trace)"
echo "$RS_PAR_OUT"
echo "$RS_PAR_OUT" | grep -q "RUST_PAR_OK:"
rm -rf "$RS_PAR_PROJ"
echo "PASS: par2/par3/parAll/parTraverse (Go + Rust), withTimeout, CANCEL (0x04), isCancelled, and persistent UDS recovery verified."

echo ""
echo "=== Test 17: Credited stream backpressure (OCTO_STREAM_WINDOW=4, STREAM_CREDIT 0x05) ==="
BP_PROJ="$TMP_DIR/bp-stream-proj"
mkdir -p "$BP_PROJ/src"
cat > "$BP_PROJ/octopurs.toml" <<'EOF'
entry_module = "Main"
entry_target = "go"
trace = false
EOF
cp "$PAR_PROJ/src/Waiter.purs" "$PAR_PROJ/src/Waiter.go" "$PAR_PROJ/src/Waiter.rs" "$PAR_PROJ/src/Waiter.js" "$BP_PROJ/src/"

cat > "$BP_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import Octo (Go, JS, On, Rust, StreamSink, callStream, emit, liftEffect, runMain)
import Waiter as Waiter

emitRange :: forall t. StreamSink Int -> Int -> Int -> On t Unit
emitRange sink cur total =
  if cur >= total then pure unit
  else do
    emit sink cur
    emitRange sink (cur + 1) total

main :: Effect Unit
main = runMain @Go do
  rustRef <- liftEffect (Ref.new ([] :: Array Int))
  callStream @Rust
    (\sink -> emitRange sink 0 24)
    (\n -> liftEffect do
      Waiter.sleepMs 5
      Ref.modify_ (\xs -> Array.snoc xs n) rustRef)
  rustGot <- liftEffect (Ref.read rustRef)

  jsRef <- liftEffect (Ref.new ([] :: Array Int))
  callStream @JS
    (\sink -> emitRange sink 0 16)
    (\n -> liftEffect do
      Waiter.sleepMs 5
      Ref.modify_ (\xs -> Array.snoc xs n) jsRef)
  jsGot <- liftEffect (Ref.read jsRef)

  let expectedRust = Array.range 0 23
  let expectedJs = Array.range 0 15
  liftEffect do
    when (rustGot /= expectedRust) (Exn.throw ("rust backpressure mismatch: len=" <> show (Array.length rustGot)))
    when (jsGot /= expectedJs) (Exn.throw ("js backpressure mismatch: len=" <> show (Array.length jsGot)))
    log ("BP_STREAM_OK: rust=" <> show (Array.length rustGot) <> "/24 js=" <> show (Array.length jsGot) <> "/16")
EOF

BP_OUT="$(OCTO_STREAM_WINDOW=4 "$BIN" run "$BP_PROJ" --no-trace)"
echo "$BP_OUT"
echo "$BP_OUT" | grep -q "BP_STREAM_OK: rust=24/24 js=16/16"
rm -rf "$PAR_PROJ" "$BP_PROJ"
echo "PASS: credited stream backpressure (OCTO_STREAM_WINDOW=4, STREAM_CREDIT 0x05) verified on Rust and JS."

echo ""
echo "=== Test 18: Web hardening (CORS, CSRF 403, X-Octo-Trace-Id, WS reconnect), Prometheus /metrics, and doctor ==="
DOC_OUT="$("$BIN" doctor)"
echo "$DOC_OUT"
echo "$DOC_OUT" | grep -q "Doctor status: OK"

HARD_PORT=19497
METRICS_PORT=19498
HARD_RUN="$TMP_DIR/hard-run"
OCTO_RUN_DIR="$HARD_RUN" OCTO_HTTP_ADDR="127.0.0.1:${HARD_PORT}" \
  OCTO_CORS_ORIGINS="https://app.example.com" OCTO_TRACE=1 \
  "$BIN" serve "$ROOT/examples/fullstack-browser" --healthz "127.0.0.1:${METRICS_PORT}" \
  >"$TMP_DIR/hard.out" 2>"$TMP_DIR/hard.err" &
STANDALONE_PID=$!

for _ in $(seq 1 120); do
  if curl -sf "http://127.0.0.1:${HARD_PORT}/healthz" >/dev/null 2>&1 && curl -sf "http://127.0.0.1:${METRICS_PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

# 1. CORS preflight OPTIONS: allowed origin gets ACAO, disallowed origin does not
CORS_ALLOW="$(curl -s -i -X OPTIONS -H "Origin: https://app.example.com" "http://127.0.0.1:${HARD_PORT}/_octo/1")"
echo "$CORS_ALLOW" | grep -q "204"
echo "$CORS_ALLOW" | grep -iq "Access-Control-Allow-Origin: https://app.example.com"

CORS_DENY="$(curl -s -i -X OPTIONS -H "Origin: https://evil.example" "http://127.0.0.1:${HARD_PORT}/_octo/1")"
echo "$CORS_DENY" | grep -q "204"
if echo "$CORS_DENY" | grep -iq "Access-Control-Allow-Origin:"; then
  echo "FAIL: disallowed CORS origin received Access-Control-Allow-Origin!" >&2
  exit 1
fi

# 2. CSRF 403: cross-origin POST with octo_session cookie and no Bearer token is rejected
FS_SCHEMA_HASH="$("$BIN" inspect "$ROOT/examples/fullstack-browser" | awk '/Schema hash:/ { print $3 }')"
CSRF_CODE="$(curl -s -o /dev/null -w "%{http_code}" -X POST \
  -H "Origin: https://evil.example" \
  -H "Cookie: octo_session=victim-sess" \
  -H "X-Octo-Schema-Hash: $FS_SCHEMA_HASH" \
  --data-binary "abcd" \
  "http://127.0.0.1:${HARD_PORT}/_octo/1")"
test "$CSRF_CODE" = "403"

# 3. X-Octo-Trace-Id end-to-end echo + propagation into [ipc] Go -> Rust logs
TRACE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${HARD_PORT}';
globalThis.__OCTO_TRACE_ID = 'trace-e2e-42';
await import('$ROOT/examples/fullstack-browser/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
echo "$TRACE_OUT" | grep -q "authed -> SIGNED_OK:DOC-001"
TRACE_HDR="$(curl -s -i -X POST \
  -H "X-Octo-Trace-Id: trace-hdr-77" \
  -H "X-Octo-Schema-Hash: badhash" \
  --data-binary "x" \
  "http://127.0.0.1:${HARD_PORT}/_octo/1")"
echo "$TRACE_HDR" | grep -iq "X-Octo-Trace-Id: trace-hdr-77"
grep -q "trace=trace-e2e-42" "$TMP_DIR/hard.err"

# 4. Prometheus /metrics endpoint on supervisor --healthz server (including per-endpoint RPC latency histograms)
METRICS_OUT="$(curl -sf "http://127.0.0.1:${METRICS_PORT}/metrics")"
echo "$METRICS_OUT"
echo "$METRICS_OUT" | grep -q "octopurs_uptime_seconds"
echo "$METRICS_OUT" | grep -q "octopurs_supervisor_healthy 1"
echo "$METRICS_OUT" | grep -q 'octopurs_worker_up{target="rust"} 1'
echo "$METRICS_OUT" | grep -q 'octopurs_worker_restarts_total{target="rust"} 0'
echo "$METRICS_OUT" | grep -q 'octopurs_rpc_requests_total{from="go",to="rust",op_id="1",status="ok"}'
echo "$METRICS_OUT" | grep -q 'octopurs_rpc_duration_seconds_bucket{from="go",to="rust",op_id="1",le="+Inf"}'
echo "$METRICS_OUT" | grep -q 'octopurs_rpc_duration_seconds_sum{from="go",to="rust",op_id="1"}'
echo "$METRICS_OUT" | grep -q 'octopurs_rpc_duration_seconds_count{from="go",to="rust",op_id="1"}'

kill -TERM "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

# 5. Browser WebSocket exponential-backoff auto-reconnect test
WS_RECONN_OUT="$(node --input-type=module -e "
import http from 'node:http';
import crypto from 'node:crypto';
import * as rt from '$ROOT/lib/browser-ffi/Octo/Runtime.js';

let attempts = 0;
const srv = http.createServer((req, res) => { res.writeHead(404); res.end(); });
srv.on('upgrade', (req, sock) => {
  attempts++;
  if (attempts === 1) {
    sock.write('HTTP/1.1 503 Service Unavailable\r\n\r\n');
    sock.destroy();
    return;
  }
  const key = req.headers['sec-websocket-key'];
  const accept = crypto.createHash('sha1').update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
  sock.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + '\r\n\r\n');
  sock.on('data', (buf) => {
    if (buf.length < 6) return;
    const len = buf[1] & 0x7f;
    const mask = buf.subarray(2, 6);
    const data = Buffer.alloc(len);
    for (let i = 0; i < len; i++) data[i] = buf[6 + i] ^ mask[i % 4];
    const reqId = data.readUInt32LE(4);
    const body = Buffer.from('RECONNECTED_OK');
    const frame = Buffer.alloc(12 + body.length);
    frame.writeUInt32LE(body.length, 0);
    frame.writeUInt32LE(reqId, 4);
    frame.writeUInt16LE(1, 8);
    frame.writeUInt8(0, 10);
    frame.writeUInt8(0, 11);
    body.copy(frame, 12);
    const wsHdr = Buffer.from([0x82, frame.length]);
    sock.write(Buffer.concat([wsHdr, frame]));
  });
});

await new Promise((r) => srv.listen(0, '127.0.0.1', r));
const port = srv.address().port;
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:' + port;
globalThis.__OCTO_USE_WS = true;
globalThis.__OCTO_SCHEMA_HASH = 'test-schema';

const res = await new Promise((resolve, reject) => {
  rt.callUdsImpl('go')(1)('test')(new Uint8Array([1, 2]))((e) => () => reject(new Error(e)))((b) => () => resolve(new TextDecoder().decode(b)))();
});
srv.close();
console.log('WS_RECONNECT=' + res + ' attempts=' + attempts);
if (res !== 'RECONNECTED_OK' || attempts < 2) process.exit(1);
process.exit(0);
")"
echo "$WS_RECONN_OUT"
echo "$WS_RECONN_OUT" | grep -q "WS_RECONNECT=RECONNECTED_OK attempts=2"
echo "PASS: CORS, CSRF 403, X-Octo-Trace-Id, Prometheus /metrics (with RPC histograms), Browser WS auto-reconnect, and octopurs doctor verified."

echo ""
echo "=== Test 19: Turnkey standalone release bundle + install.sh (zero htdocs dependency) ==="
BUNDLE_DIST="$TMP_DIR/release-dist"
bash "$ROOT/scripts/package-release.sh" --mode portable --version "0.3.0-test" --out-dir "$BUNDLE_DIST"
BUNDLE_TAR="$(ls "$BUNDLE_DIST"/octopurs-0.3.0-test-*.tar.gz | head -n 1)"
test -f "$BUNDLE_TAR"
test -f "${BUNDLE_TAR}.sha256"

STANDALONE_PREFIX="$TMP_DIR/standalone-install"
STANDALONE_CACHE="$TMP_DIR/standalone-cache"
sh "$ROOT/install.sh" --from-archive "$BUNDLE_TAR" --prefix "$STANDALONE_PREFIX"

# Verify with OCTOPURS_HOME unset and OCTOPURS_HTDOCS pointing to a nonexistent directory
ST_DOC="$(OCTOPURS_HOME="" OCTOPURS_HTDOCS="/nonexistent" OCTOPURS_CACHE_DIR="$STANDALONE_CACHE" "$STANDALONE_PREFIX/bin/octopurs" doctor)"
echo "$ST_DOC"
echo "$ST_DOC" | grep -q "Install mode:    standalone bundle"
echo "$ST_DOC" | grep -q "Doctor status: OK"
if echo "$ST_DOC" | grep -q "$OCTOPURS_HTDOCS"; then
  echo "FAIL: standalone install still referenced local htdocs checkout!" >&2
  exit 1
fi

ST_APP="$TMP_DIR/standalone-app"
OCTOPURS_HOME="" OCTOPURS_HTDOCS="/nonexistent" OCTOPURS_CACHE_DIR="$STANDALONE_CACHE" "$STANDALONE_PREFIX/bin/octopurs" init "$ST_APP"
ST_RUN="$(OCTOPURS_HOME="" OCTOPURS_HTDOCS="/nonexistent" OCTOPURS_CACHE_DIR="$STANDALONE_CACHE" "$STANDALONE_PREFIX/bin/octopurs" run "$ST_APP" --no-trace)"
echo "$ST_RUN"
echo "$ST_RUN" | grep -q "\[go\] php wraps \[js got 42\]"

# Also verify Try-it install flow (OCTOPURS_INSTALL_DIR="$PWD" preserves existing files + init --targets go,js)
TRY_INSTALL_DIR="$TMP_DIR/try-install"
mkdir -p "$TRY_INSTALL_DIR"
touch "$TRY_INSTALL_DIR/keep-me.txt"
(
  cd "$TRY_INSTALL_DIR"
  OCTOPURS_INSTALL_DIR="$PWD" sh "$ROOT/install.sh" --from-archive "$BUNDLE_TAR"
  test -f keep-me.txt
  test -L ./octopurs
  OCTOPURS_HOME="" OCTOPURS_HTDOCS="/nonexistent" OCTOPURS_CACHE_DIR="$STANDALONE_CACHE" ./octopurs init hello-gojs --targets go,js
  (cd hello-gojs && OCTOPURS_HOME="" OCTOPURS_HTDOCS="/nonexistent" OCTOPURS_CACHE_DIR="$STANDALONE_CACHE" ../octopurs run --no-trace) | grep -q "\[go\] js computed 42"
)
rm -rf "$BUNDLE_DIST" "$STANDALONE_PREFIX" "$STANDALONE_CACHE" "$ST_APP" "$TRY_INSTALL_DIR"
echo "PASS: standalone release bundle + POSIX install.sh (prefix + OCTOPURS_INSTALL_DIR + init --targets) verified with zero htdocs dependency."

echo ""
echo "=== Test 20: Third-party ecosystem packages (go.mod + Cargo.toml + package.json + composer.json) ==="
ECO_OUT="$(bash "$ROOT/examples/ecosystem-packages/test.sh")"
echo "$ECO_OUT"
echo "$ECO_OUT" | grep -q "Go runtime (go.mod / github.com/cespare/xxhash/v2): xxHash64 = 0x"
echo "$ECO_OUT" | grep -q "Rust runtime (Cargo.toml / crc32fast): crc32 = 0x"
echo "$ECO_OUT" | grep -q 'Node.js runtime (package.json / ms): ms("2d") = 172800000 ms (2 days)'
echo "$ECO_OUT" | grep -q 'PHP runtime (composer.json / cocur/slugify): slugify = "hello-woerld-polyglot-purescript-2026"'
echo "$ECO_OUT" | grep -q "ECOSYSTEM_PACKAGES_OK"

# Also verify self-contained .octopurs/dist staging preserves Composer vendor/ autoloading
"$BIN" build "$ROOT/examples/ecosystem-packages" --release --dist -q
test -f "$ROOT/examples/ecosystem-packages/.octopurs/dist/vendor/autoload.php"
ECO_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/eco-dist-run" "$BIN" serve "$ROOT/examples/ecosystem-packages/.octopurs/dist")"
echo "$ECO_DIST_OUT" | grep -q "ECOSYSTEM_PACKAGES_OK"
prune_rust_target "$ROOT/examples/ecosystem-packages"
echo "PASS: 4-ecosystem external package managers (go.mod, Cargo.toml, package.json, composer.json) + dist/ vendor staging verified."

echo ""
echo "=== Test 21: Modular JS mode, JS FFI module imports, pruned reExports safety, and extra_sources ==="
MOD_PROJ="$TMP_DIR/modular-js-proj"
mkdir -p "$MOD_PROJ/src" "$MOD_PROJ/extra"
cat > "$MOD_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "js"
js_mode = "modular"
extra_sources = "extra/**/*.purs"
trace = false
EOF

cat > "$MOD_PROJ/extra/ExtraUtil.purs" <<'EOF'
module ExtraUtil (usedHelper, unusedHelper) where

usedHelper :: Int
usedHelper = 40

unusedHelper :: Int
unusedHelper = 999
EOF

cat > "$MOD_PROJ/src/ReExporter.purs" <<'EOF'
module ReExporter (module ExtraUtil) where

import ExtraUtil (usedHelper, unusedHelper)
EOF

cat > "$MOD_PROJ/src/JsPeer.purs" <<'EOF'
module JsPeer (peerBonus) where

import Prelude
import ExtraUtil (usedHelper)

peerBonus :: Int
peerBonus = usedHelper + 2
EOF

cat > "$MOD_PROJ/src/JsBridge.purs" <<'EOF'
module JsBridge (readPeerBonus) where

foreign import readPeerBonus :: Unit -> Int
EOF

cat > "$MOD_PROJ/src/JsBridge.js" <<'EOF'
import { peerBonus } from "../JsPeer/index.js";
export const readPeerBonus = () => peerBonus;
EOF

cat > "$MOD_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception (throw)
import JsBridge (readPeerBonus)
import Octo (Go, JS, call, liftEffect, runMain)
import ReExporter (usedHelper)

main :: Effect Unit
main = runMain @JS do
  let fromFfi = readPeerBonus unit
  fromGo <- call @Go (pure (usedHelper + 2))
  liftEffect do
    when (fromFfi /= 42 || fromGo /= 42)
      (throw ("unexpected modular JS result: ffi=" <> show fromFfi <> " go=" <> show fromGo))
    log ("MODULAR_JS_OK: ffi=" <> show fromFfi <> " go=" <> show fromGo)
EOF

MOD_OUT="$("$BIN" run "$MOD_PROJ" --no-trace)"
echo "$MOD_OUT"
echo "$MOD_OUT" | grep -q "MODULAR_JS_OK: ffi=42 go=42"
"$BIN" build "$MOD_PROJ" --release --dist -q
MOD_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/mod-dist-run" "$BIN" serve "$MOD_PROJ/.octopurs/dist")"
echo "$MOD_DIST_OUT" | grep -q "MODULAR_JS_OK: ffi=42 go=42"
rm -rf "$MOD_PROJ" "$TMP_DIR/mod-dist-run"
echo "PASS: js_mode=modular, JS FFI module dependency retention, pruned reExports safety, and extra_sources verified."

echo ""
echo "=== Test 22: Eager vs lazy startup (--eager/--lazy/OCTO_STARTUP), serve -- args, and /healthz 503 starting -> 200 ok ==="
ST_MODE_PROJ="$TMP_DIR/startup-modes-proj"
mkdir -p "$ST_MODE_PROJ/src"
cat > "$ST_MODE_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF

cat > "$ST_MODE_PROJ/src/ArgsHelper.purs" <<'EOF'
module ArgsHelper (getArgs, sleepMs, recordStartup) where

import Prelude
import Effect (Effect)

foreign import getArgs :: Effect (Array String)
foreign import sleepMs :: Int -> Effect Unit
foreign import recordStartup :: String -> Effect Unit
EOF

cat > "$ST_MODE_PROJ/src/ArgsHelper.go" <<'EOF'
package argshelper

import (
	"os"
	"time"
)

func GetArgs() []string {
	if len(os.Args) <= 1 {
		return []string{}
	}
	return os.Args[1:]
}

func SleepMs(ms int64) {
	if ms > 0 {
		time.Sleep(time.Duration(ms) * time.Millisecond)
	}
}

func RecordStartup(path string) {
	if path != "" {
		_ = os.WriteFile(path, []byte("go-started"), 0o644)
	}
}
EOF

cat > "$ST_MODE_PROJ/src/ArgsHelper.php" <<'EOF'
<?php
declare(strict_types=1);
namespace ArgsHelper;

function getArgs(): array { return []; }
function sleepMs(int $ms): void { if ($ms > 0) usleep($ms * 1000); }
function recordStartup(string $path): void {
  if ($path !== '') file_put_contents($path, 'php-started');
}
EOF

cat > "$ST_MODE_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, PHP, call, liftEffect, runMain)
import ArgsHelper as AH

main :: Effect Unit
main = runMain @Go do
  args <- liftEffect AH.getArgs
  let mode = case Array.index args 0 of
        Just m -> m
        Nothing -> "ping"
  case mode of
    "noop" -> liftEffect (log ("NOOP_ARGS=" <> intercalate "," args))
    "hold" -> do
      res <- call @PHP (pure "php-ready")
      liftEffect do
        log ("HOLD_READY=" <> res)
        AH.sleepMs 1500
    _ -> do
      res <- call @PHP (pure "php-pong")
      liftEffect (log ("EAGER_ARGS=" <> intercalate "," args <> " php=" <> res))
EOF

"$BIN" build "$ST_MODE_PROJ" --dev -q

# 22a. `octopurs serve` (eager default) forwards `-- <args...>` cleanly
SERVE_ARGS_OUT="$(OCTO_RUN_DIR="$TMP_DIR/st-serve-args" "$BIN" serve "$ST_MODE_PROJ" -- ping alpha beta)"
echo "$SERVE_ARGS_OUT"
echo "$SERVE_ARGS_OUT" | grep -q "EAGER_ARGS=ping,alpha,beta php=php-pong"

# 22b. Inject a tiny pre-boot marker wrapper around PHP in a dist copy to observe
# (1) lazy --cli does NOT spawn PHP on "noop",
# (2) eager --cli (--eager / OCTO_STARTUP=eager) DOES pre-warm PHP before orchestrator runs,
# (3) /healthz responds 503 {"status":"starting"} while the slow worker boots, then 200 {"status":"ok"}.
"$BIN" build "$ST_MODE_PROJ" --release --dist -q
ST_DIST="$TMP_DIR/st-dist-copy"
cp -R "$ST_MODE_PROJ/.octopurs/dist" "$ST_DIST"
PHP_BOOT_MARKER="$TMP_DIR/php-boot.marker"
cat > "$ST_DIST/runtimes/slow-php.sh" <<EOF
#!/usr/bin/env bash
set -euo pipefail
if [[ -n "\${ST_PHP_DELAY_MS:-}" ]]; then
  sleep "\${ST_PHP_DELAY_MS}"
fi
if [[ -n "\${ST_PHP_MARKER:-}" ]]; then
  echo "booted" > "\$ST_PHP_MARKER"
fi
exec php "$ST_DIST/runtimes/octo-php.php" "\$@"
EOF
chmod +x "$ST_DIST/runtimes/slow-php.sh"
python3 - "$ST_DIST/build-manifest.json" "$ST_DIST/runtimes/slow-php.sh" <<'PYEOF'
import json, sys
mp, wrapper = sys.argv[1], sys.argv[2]
with open(mp) as f:
    m = json.load(f)
for w in m["workers"]:
    if w["Target"] == "php":
        w["Command"] = wrapper
        w["Args"] = []
with open(mp, "w") as f:
    json.dump(m, f, indent=2)
PYEOF

# Lazy CLI on "noop": PHP worker must NOT boot at all
rm -f "$PHP_BOOT_MARKER"
LAZY_NOOP="$(ST_PHP_MARKER="$PHP_BOOT_MARKER" "$BIN" serve "$ST_DIST" --cli -- noop foo)"
echo "$LAZY_NOOP"
echo "$LAZY_NOOP" | grep -q "NOOP_ARGS=noop,foo"
if [[ -f "$PHP_BOOT_MARKER" ]]; then
  echo "FAIL: lazy CLI spawned PHP worker on noop path!" >&2
  exit 1
fi

# Eager CLI (`--eager`) on "noop": PHP worker MUST be pre-warmed even though orchestrator never calls it
rm -f "$PHP_BOOT_MARKER"
EAGER_CLI_NOOP="$(ST_PHP_MARKER="$PHP_BOOT_MARKER" "$BIN" serve "$ST_DIST" --cli --eager -- noop bar)"
echo "$EAGER_CLI_NOOP"
echo "$EAGER_CLI_NOOP" | grep -q "NOOP_ARGS=noop,bar"
test -f "$PHP_BOOT_MARKER"

# Eager via OCTO_STARTUP=eager env var on `--cli`
rm -f "$PHP_BOOT_MARKER"
EAGER_ENV_NOOP="$(OCTO_STARTUP=eager ST_PHP_MARKER="$PHP_BOOT_MARKER" "$BIN" serve "$ST_DIST" --cli -- noop baz)"
echo "$EAGER_ENV_NOOP" | grep -q "NOOP_ARGS=noop,baz"
test -f "$PHP_BOOT_MARKER"

# Immediate /healthz readiness gating: 503 {"status":"starting"} during 1.5s PHP boot -> 200 {"status":"ok"} once ready
HZ_PORT="18089"
ST_RUN_DIR="$TMP_DIR/st-healthz-run"
ST_PHP_DELAY_MS="1.5" OCTO_RUN_DIR="$ST_RUN_DIR" "$BIN" serve "$ST_DIST" --healthz "127.0.0.1:$HZ_PORT" -- hold >/tmp/octo-test22-serve.log 2>&1 &
ST_SRV_PID=$!
python3 - "$HZ_PORT" <<'PYEOF'
import json, sys, time, urllib.request, urllib.error

port = sys.argv[1]
url = f"http://127.0.0.1:{port}/healthz"
saw_starting_503 = False
saw_ok_200 = False
deadline = time.time() + 10.0

while time.time() < deadline:
    try:
        with urllib.request.urlopen(url, timeout=1.0) as resp:
            code = resp.getcode()
            body = json.loads(resp.read().decode("utf-8"))
            if code == 200 and body.get("status") == "ok" and body.get("workers", {}).get("php") == "ok":
                saw_ok_200 = True
                print(f"healthz 200 OK: {body}")
                break
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", errors="replace")
        if e.code == 503 and '"starting"' in raw:
            if not saw_starting_503:
                print(f"healthz 503 starting: {raw.strip()}")
            saw_starting_503 = True
    except Exception:
        pass
    time.sleep(0.02)

if not saw_starting_503:
    print("FAIL: never observed 503 starting on /healthz during slow worker warmup", file=sys.stderr)
    sys.exit(1)
if not saw_ok_200:
    print("FAIL: never observed 200 ok on /healthz after workers warmed up", file=sys.stderr)
    sys.exit(1)
PYEOF
wait "$ST_SRV_PID" || true
rm -f /tmp/octo-test22-serve.log
rm -rf "$ST_MODE_PROJ" "$ST_DIST" "$ST_RUN_DIR" "$TMP_DIR/st-serve-args"
echo "PASS: eager vs lazy startup (--eager/--lazy/OCTO_STARTUP), serve -- args, and /healthz 503 starting -> 200 ok verified."

echo ""
echo "=== Test 23: Abstract @Server target (go/rust/js config switching, zero-IPC same-target, negative php rejection) ==="
SRV_PROJ="$TMP_DIR/server-target-proj"
mkdir -p "$SRV_PROJ/src"
cat > "$SRV_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "server"
server = "go"
trace = false
EOF

cat > "$SRV_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, Rust, Server, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Server do
  fromGo <- call @Go (pure (20 + 1))
  fromRust <- call @Rust (pure (fromGo * 2))
  liftEffect (log ("SERVER_TARGET_OK=" <> show fromRust))
EOF

# 1. Default server = go -> Go is in-process (zero IPC), only Rust is a remote worker
SRV_INSPECT_GO="$("$BIN" inspect "$SRV_PROJ" --server go)"
echo "$SRV_INSPECT_GO"
echo "$SRV_INSPECT_GO" | grep -q "Server:       go"
echo "$SRV_INSPECT_GO" | grep -q "Call graph:   go -> rust"
SRV_RUN_GO="$("$BIN" run "$SRV_PROJ" --server go --no-trace)"
echo "$SRV_RUN_GO" | grep -q "SERVER_TARGET_OK=42"

# 2. Switch to --server rust (ZERO PureScript changes!) -> Rust is in-process, Go becomes worker
SRV_INSPECT_RS="$("$BIN" inspect "$SRV_PROJ" --server rust)"
echo "$SRV_INSPECT_RS"
echo "$SRV_INSPECT_RS" | grep -q "Server:       rust"
echo "$SRV_INSPECT_RS" | grep -q "Call graph:   rust -> go"
SRV_RUN_RS="$("$BIN" run "$SRV_PROJ" --server rust --no-trace)"
echo "$SRV_RUN_RS" | grep -q "SERVER_TARGET_OK=42"

# 3. Switch to --server js (ZERO PureScript changes!) -> JS orchestrates both Go and Rust
SRV_INSPECT_JS="$("$BIN" inspect "$SRV_PROJ" --server js)"
echo "$SRV_INSPECT_JS"
echo "$SRV_INSPECT_JS" | grep -q "Server:       js"
echo "$SRV_INSPECT_JS" | grep -q "js -> go"
echo "$SRV_INSPECT_JS" | grep -q "js -> rust"
SRV_RUN_JS="$("$BIN" run "$SRV_PROJ" --server js --no-trace)"
echo "$SRV_RUN_JS" | grep -q "SERVER_TARGET_OK=42"

# 4. Negative check: --server php must be rejected by the public gateway whitelist
if SRV_BAD="$("$BIN" inspect "$SRV_PROJ" --server php 2>&1)"; then
  echo "FAIL: --server php should have been rejected!" >&2
  exit 1
fi
echo "$SRV_BAD" | grep -q "OctoPlacementError"
rm -rf "$SRV_PROJ"
echo "PASS: @Server portability across Go/Rust/JS (zero-IPC same-target) and negative PHP rejection verified."

echo ""
echo "=== Test 24: callAndForget (server->server), callAndForgetFor (Server/Rust/PHP->Browser), Channel push/subscribe over WS + SSE ==="
RT_PROJ="$TMP_DIR/realtime-push-proj"
mkdir -p "$RT_PROJ/src"
cat > "$RT_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "go"
trace = false
http_addr = "127.0.0.1:19491"
EOF

FORGET_RUST_FILE="$TMP_DIR/forget-rust.txt"
FORGET_PHP_FILE="$TMP_DIR/forget-php.txt"

cat > "$RT_PROJ/src/Marker.purs" <<'EOF'
module Marker (writeFile, appendLine) where

import Prelude
import Effect (Effect)

foreign import writeFile :: String -> String -> Effect Unit
foreign import appendLine :: String -> Effect Unit
EOF

cat > "$RT_PROJ/src/Marker.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn writeFile(path: &str, content: &str) {
    let _ = std::fs::write(path, content);
}

pub fn appendLine(_line: &str) {}
EOF

cat > "$RT_PROJ/src/Marker.php" <<'EOF'
<?php
declare(strict_types=1);

function writeFile(string $path, string $content): void
{
    \file_put_contents($path, $content);
}

function appendLine(string $_line): void {}
EOF

cat > "$RT_PROJ/src/Marker.js" <<'EOF'
export const writeFile = () => () => {};
export const appendLine = (line) => () => {
  console.log(line);
};
EOF

cat > "$RT_PROJ/src/Main.purs" <<EOF
module Main where

import Prelude
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Marker as Marker
import Octo
  ( Audience(..)
  , Browser
  , Channel
  , On
  , PHP
  , Rust
  , Server
  , bindClientUser
  , call
  , callAndForget
  , callAndForgetFor
  , channel
  , getHttpContext
  , joinClientTopic
  , liftEffect
  , push
  , runMain
  , setBrowserAuthToken
  , subscribe
  )

data OrderEvent
  = OrderPaid { id :: String, cents :: Int }
  | SystemBanner String

orderEvents :: Channel OrderEvent
orderEvents = channel "orders"

onToast :: String -> On Browser Unit
onToast msg = liftEffect (Marker.appendLine ("PUSH_ACTION:" <> msg))

formatOrderEvent :: OrderEvent -> String
formatOrderEvent = case _ of
  OrderPaid o -> "OrderPaid:" <> o.id <> ":" <> show o.cents
  SystemBanner s -> "SystemBanner:" <> s

triggerFlow :: String -> On Browser String
triggerFlow orderId =
  call @Server do
    ctx <- getHttpContext
    case ctx.authBearer of
      Just "alice-token" -> do
        bindClientUser "alice"
        joinClientTopic "orders"
        -- 1. Server -> server fire-and-forget (Rust + PHP)
        callAndForget @Rust (liftEffect (Marker.writeFile "$FORGET_RUST_FILE" ("rust-forgot:" <> orderId)))
        callAndForget @PHP  (liftEffect (Marker.writeFile "$FORGET_PHP_FILE"  ("php-forgot:" <> orderId)))
        -- 2. Direct gateway -> Browser action push (User "alice")
        callAndForgetFor (User "alice") (onToast ("gw-alice:" <> orderId))
        -- 3. Downstream Rust worker -> UDS push relay -> Browser action push (Topic "orders")
        call @Rust do
          callAndForgetFor (Topic "orders") (onToast ("rust-topic:" <> orderId))
        -- 4. Downstream PHP worker -> UDS push relay -> Browser typed Channel push (User "alice")
        call @PHP do
          push orderEvents (User "alice") (OrderPaid { id: orderId, cents: 12345 })
        -- 5. Audience isolation: push to "bob" MUST NOT be received by "alice"
        push orderEvents (User "bob") (SystemBanner "secret-bob-only")
        pure ("TRIGGERED:" <> ctx.clientId)
      _ ->
        pure "UNAUTH"

main :: Effect Unit
main = runMain @Browser do
  setBrowserAuthToken "alice-token"
  _unsub <- subscribe orderEvents \ev ->
    liftEffect (Marker.appendLine ("CHANNEL_EVENT:" <> formatOrderEvent ev))
  res <- triggerFlow "ORD-77"
  liftEffect (Marker.appendLine ("RPC_RES:" <> res))
EOF

RT_INSPECT="$("$BIN" inspect "$RT_PROJ")"
echo "$RT_INSPECT"
echo "$RT_INSPECT" | grep -q "Server:       go"
echo "$RT_INSPECT" | grep -q "\[FORGET rust#"
echo "$RT_INSPECT" | grep -q "\[FORGET php#"
echo "$RT_INSPECT" | grep -q "\[PUSH browser#"

# Helper to test compiled browser bundle over both WebSocket and SSE against a chosen gateway target (go or rust)
run_realtime_gateway_check() {
  local GW_TARGET="$1"
  local GW_PORT="$2"
  rm -f "$FORGET_RUST_FILE" "$FORGET_PHP_FILE"
  "$BIN" build "$RT_PROJ" --server "$GW_TARGET" -q
  local RT_RUN_DIR="$TMP_DIR/rt-run-${GW_TARGET}"
  OCTO_RUN_DIR="$RT_RUN_DIR" OCTO_HTTP_ADDR="127.0.0.1:${GW_PORT}" \
    "$BIN" serve "$RT_PROJ" >"$TMP_DIR/rt-${GW_TARGET}.out" 2>"$TMP_DIR/rt-${GW_TARGET}.err" &
  STANDALONE_PID=$!

  local READY=0
  for _ in $(seq 1 60); do
    if curl -sf "http://127.0.0.1:${GW_PORT}/healthz" >/dev/null 2>&1; then
      READY=1
      break
    fi
    sleep 0.1
  done
  if [[ "$READY" -ne 1 ]]; then
    echo "FAIL: realtime ${GW_TARGET} gateway failed to start:" >&2
    cat "$TMP_DIR/rt-${GW_TARGET}.err" >&2
    exit 1
  fi

  # 24a. WebSocket push + channel + callAndForget
  local WS_OUT
  WS_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${GW_PORT}';
globalThis.__OCTO_USE_SSE = false;
globalThis.__OCTO_CLIENT_ID = 'alice-ws-${GW_TARGET}';
await import('$RT_PROJ/.octopurs/public/browser.bundle.mjs?t=ws-${GW_TARGET}');
await new Promise(r => setTimeout(r, 700));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"
  echo "--- [${GW_TARGET}] WS output ---"
  echo "$WS_OUT"
  echo "$WS_OUT" | grep -q "RPC_RES:TRIGGERED:alice-ws-${GW_TARGET}"
  echo "$WS_OUT" | grep -q "PUSH_ACTION:gw-alice:ORD-77"
  echo "$WS_OUT" | grep -q "PUSH_ACTION:rust-topic:ORD-77"
  echo "$WS_OUT" | grep -q "CHANNEL_EVENT:OrderPaid:ORD-77:12345"
  if echo "$WS_OUT" | grep -q "secret-bob-only"; then
    echo "FAIL: [${GW_TARGET} WS] audience isolation leaked bob's message to alice!" >&2
    exit 1
  fi

  # Wait briefly for async server->server fire-and-forget markers
  for _ in $(seq 1 20); do
    if [[ -f "$FORGET_RUST_FILE" && -f "$FORGET_PHP_FILE" ]]; then break; fi
    sleep 0.05
  done
  test -f "$FORGET_RUST_FILE" && grep -q "rust-forgot:ORD-77" "$FORGET_RUST_FILE"
  test -f "$FORGET_PHP_FILE" && grep -q "php-forgot:ORD-77" "$FORGET_PHP_FILE"

  # 24b. Server-Sent Events (SSE: GET /_octo/events) push + channel
  local SSE_OUT
  SSE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${GW_PORT}';
globalThis.__OCTO_USE_SSE = true;
globalThis.__OCTO_CLIENT_ID = 'alice-sse-${GW_TARGET}';
await import('$RT_PROJ/.octopurs/public/browser.bundle.mjs?t=sse-${GW_TARGET}');
await new Promise(r => setTimeout(r, 700));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"
  echo "--- [${GW_TARGET}] SSE output ---"
  echo "$SSE_OUT"
  echo "$SSE_OUT" | grep -q "RPC_RES:TRIGGERED:alice-sse-${GW_TARGET}"
  echo "$SSE_OUT" | grep -q "PUSH_ACTION:gw-alice:ORD-77"
  echo "$SSE_OUT" | grep -q "PUSH_ACTION:rust-topic:ORD-77"
  echo "$SSE_OUT" | grep -q "CHANNEL_EVENT:OrderPaid:ORD-77:12345"
  if echo "$SSE_OUT" | grep -q "secret-bob-only"; then
    echo "FAIL: [${GW_TARGET} SSE] audience isolation leaked bob's message to alice!" >&2
    exit 1
  fi

  kill "$STANDALONE_PID" 2>/dev/null || true
  wait "$STANDALONE_PID" 2>/dev/null || true
  STANDALONE_PID=""
}

run_realtime_gateway_check "go" "19491"
run_realtime_gateway_check "rust" "19492"
rm -rf "$RT_PROJ"
echo "PASS: callAndForget (Rust+PHP), callAndForgetFor (Go/Rust/PHP->Browser), Channel push/subscribe over WS + SSE, and audience isolation verified on both Go and Rust gateways."

echo ""
echo "=== Test 25: Extended standard PureScript wire types (Map, Set, Object, NonEmptyArray, DateTime/Instant, Variant, UUID, BigInt, generic/phantom newtypes) ==="
EXT_PROJ="$TMP_DIR/ext-wire-proj"
mkdir -p "$EXT_PROJ/src"
cat > "$EXT_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF

cat > "$EXT_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array.NonEmpty (NonEmptyArray)
import Data.Array.NonEmpty as NEA
import Data.Date (canonicalDate, day, month, year)
import Data.Date.Component (Month(..))
import Data.DateTime (DateTime(..))
import Data.DateTime.Instant (Instant, fromDateTime, toDateTime)
import Data.Enum (fromEnum, toEnum)
import Data.Map (Map)
import Data.Map as Map
import Data.Maybe (Maybe(..), fromMaybe)
import Data.Set (Set)
import Data.Set as Set
import Data.Time (Time(..))
import Data.Tuple (Tuple(..))
import Data.UUID (UUID, emptyUUID, parseUUID)
import Data.UUID as UUID
import Data.Variant (Variant, inj, match)
import Effect (Effect)
import Effect.Console (log)
import Foreign.Object (Object)
import Foreign.Object as Obj
import JS.BigInt (BigInt)
import JS.BigInt as BigInt
import Octo (Go, JS, PHP, Rust, call, liftEffect, runMain)
import Type.Proxy (Proxy(..))

newtype Box a = Box a
derive newtype instance eqBox :: Eq a => Eq (Box a)
derive newtype instance ordBox :: Ord a => Ord (Box a)

newtype Tagged (tag :: Symbol) a = Tagged a

data CustomKey = KeyA Int | KeyB String
derive instance eqCustomKey :: Eq CustomKey
derive instance ordCustomKey :: Ord CustomKey

type TestVariant = Variant (ok :: Int, err :: String, unitTag :: Unit)

type ExtPayload =
  { strMap :: Map String Int
  , boxMap :: Map (Box Int) String
  , adtMap :: Map CustomKey String
  , tags :: Set String
  , obj :: Object Int
  , nea :: NonEmptyArray String
  , dt :: DateTime
  , inst :: Instant
  , v :: TestVariant
  , uuid :: UUID
  , big :: BigInt
  , box :: Box Int
  , tagged :: Tagged "eur" Int
  }

mkSampleDateTime :: DateTime
mkSampleDateTime =
  let
    y = fromMaybe bottom (toEnum 2026)
    d = fromMaybe bottom (toEnum 24)
    h = fromMaybe bottom (toEnum 14)
    mi = fromMaybe bottom (toEnum 35)
    s = fromMaybe bottom (toEnum 52)
    ms = fromMaybe bottom (toEnum 789)
  in
    DateTime (canonicalDate y December d) (Time h mi s ms)

showVariant :: TestVariant -> String
showVariant =
  match
    { ok: \n -> "ok:" <> show n
    , err: \e -> "err:" <> e
    , unitTag: \_ -> "unitTag"
    }

main :: Effect Unit
main = runMain @Go do
  let
    dt0 = mkSampleDateTime
    inst0 = fromDateTime dt0
    uuid0 = fromMaybe emptyUUID (parseUUID "123e4567-e89b-42d3-a456-426614174000")
    big0 = fromMaybe (BigInt.fromInt 0) (BigInt.fromString "987654321098765432109876543210")
    nea0 = fromMaybe (NEA.singleton "fallback") (NEA.fromArray [ "alpha", "beta" ])
    p0 :: ExtPayload
    p0 =
      { strMap: Map.fromFoldable [ Tuple "go" 1 ]
      , boxMap: Map.fromFoldable [ Tuple (Box 10) "ten" ]
      , adtMap: Map.fromFoldable [ Tuple (KeyA 1) "one", Tuple (KeyB "z") "zee" ]
      , tags: Set.fromFoldable [ "go" ]
      , obj: Obj.insert "go" 100 Obj.empty
      , nea: nea0
      , dt: dt0
      , inst: inst0
      , v: inj (Proxy :: Proxy "ok") 41
      , uuid: uuid0
      , big: big0
      , box: Box 77
      , tagged: Tagged 999
      }

  p1 <- call @Rust do
    let
      nextV =
        match
          { ok: \n -> inj (Proxy :: Proxy "ok") (n + 1)
          , err: \e -> inj (Proxy :: Proxy "err") e
          , unitTag: \_ -> inj (Proxy :: Proxy "unitTag") unit
          } p0.v
    pure
      ( p0
          { strMap = Map.insert "rust" 2 p0.strMap
          , boxMap = Map.insert (Box 20) "twenty" p0.boxMap
          , adtMap = Map.insert (KeyA 2) "two" p0.adtMap
          , tags = Set.insert "rust" p0.tags
          , obj = Obj.insert "rust" 200 p0.obj
          , nea = NEA.snoc p0.nea "rust"
          , v = nextV
          }
      )

  p2 <- call @PHP do
    let vStr = showVariant p1.v
    pure
      ( p1
          { strMap = Map.insert "php" 3 p1.strMap
          , tags = Set.insert "php" p1.tags
          , obj = Obj.insert "php" 300 p1.obj
          , nea = NEA.snoc p1.nea ("php:" <> vStr)
          , v = inj (Proxy :: Proxy "err") ("php-saw-" <> vStr)
          }
      )

  p3 <- call @JS do
    let vStr = showVariant p2.v
    pure
      ( p2
          { strMap = Map.insert "js" 4 p2.strMap
          , tags = Set.insert "js" p2.tags
          , obj = Obj.insert "js" 400 p2.obj
          , nea = NEA.snoc p2.nea ("js:" <> vStr)
          , v = inj (Proxy :: Proxy "unitTag") unit
          }
      )

  let
    okStrMap =
      Map.lookup "go" p3.strMap == Just 1
        && Map.lookup "rust" p3.strMap == Just 2
        && Map.lookup "php" p3.strMap == Just 3
        && Map.lookup "js" p3.strMap == Just 4
    okBoxMap =
      Map.lookup (Box 10) p3.boxMap == Just "ten"
        && Map.lookup (Box 20) p3.boxMap == Just "twenty"
    okAdtMap =
      Map.lookup (KeyA 1) p3.adtMap == Just "one"
        && Map.lookup (KeyA 2) p3.adtMap == Just "two"
        && Map.lookup (KeyB "z") p3.adtMap == Just "zee"
    okSet =
      Set.size p3.tags == 4
        && Set.member "go" p3.tags
        && Set.member "rust" p3.tags
        && Set.member "php" p3.tags
        && Set.member "js" p3.tags
    okObj =
      Obj.lookup "go" p3.obj == Just 100
        && Obj.lookup "rust" p3.obj == Just 200
        && Obj.lookup "php" p3.obj == Just 300
        && Obj.lookup "js" p3.obj == Just 400
    okNea =
      NEA.head p3.nea == "alpha"
        && NEA.length p3.nea == 5
    DateTime dOut (Time hOut miOut sOut msOut) = p3.dt
    DateTime diOut _ = toDateTime p3.inst
    okDt =
      fromEnum (year dOut) == 2026
        && month dOut == December
        && fromEnum (day dOut) == 24
        && fromEnum hOut == 14
        && fromEnum miOut == 35
        && fromEnum sOut == 52
        && fromEnum msOut == 789
        && fromEnum (year diOut) == 2026
    okVar = showVariant p3.v == "unitTag"
    okUuid = UUID.toString p3.uuid == "123e4567-e89b-42d3-a456-426614174000"
    okBig = BigInt.toString p3.big == "987654321098765432109876543210"
    Box bx = p3.box
    Tagged tg = p3.tagged
    okNewtypes = bx == 77 && tg == 999
    allOk = okStrMap && okBoxMap && okAdtMap && okSet && okObj && okNea && okDt && okVar && okUuid && okBig && okNewtypes

  liftEffect $ log
    ( "EXT_WIRE=" <> (if allOk then "PASS" else "FAIL")
        <> " strMap=" <> show okStrMap
        <> " boxMap=" <> show okBoxMap
        <> " adtMap=" <> show okAdtMap
        <> " set=" <> show okSet
        <> " obj=" <> show okObj
        <> " nea=" <> show okNea
        <> " dt=" <> show okDt
        <> " var=" <> show okVar
        <> " uuid=" <> show okUuid
        <> " big=" <> show okBig
        <> " nt=" <> show okNewtypes
    )
EOF

EXT_OUT="$("$BIN" run "$EXT_PROJ" --no-trace)"
echo "$EXT_OUT"
echo "$EXT_OUT" | grep -q "EXT_WIRE=PASS"
rm -rf "$EXT_PROJ"
echo "PASS: all extended standard PureScript wire types verified across Go -> Rust -> PHP -> JS -> Go."

echo ""
echo "=== Test 26: Resilience (transparent UDS SIGKILL crash-reconnect across Go/Rust/PHP/JS + abrupt WS/SSE disconnect stress) ==="
# 26a: 4-runtime chain (Browser -> Go -> Rust -> PHP -> JS) testing Go, Rust, and PHP UDS client reconnect on SIGKILL
RES_PROJ="$TMP_DIR/resilience-chain-proj"
mkdir -p "$RES_PROJ/src"
cat > "$RES_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "go"
trace = false
http_addr = "127.0.0.1:19494"
healthz_addr = "127.0.0.1:19495"
EOF

cat > "$RES_PROJ/src/ProcPid.purs" <<'EOF'
module ProcPid (getPid) where

import Effect (Effect)

foreign import getPid :: Effect Int
EOF

cat > "$RES_PROJ/src/ProcPid.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn getPid() -> i64 {
    std::process::id() as i64
}
EOF

cat > "$RES_PROJ/src/ProcPid.php" <<'EOF'
<?php
declare(strict_types=1);

function getPid(): int
{
    return \getmypid() ?: 0;
}
EOF

cat > "$RES_PROJ/src/ProcPid.js" <<'EOF'
export const getPid = () => (typeof process !== "undefined" && process.pid) ? process.pid : 0;
EOF

cat > "$RES_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, JS, On, PHP, Rust, Server, call, liftEffect, runMain)
import ProcPid as ProcPid

chainPids :: Int -> On Browser { rustPid :: Int, phpPid :: Int, jsPid :: Int, total :: Int }
chainPids n =
  call @Server do
    call @Rust do
      rPid <- liftEffect ProcPid.getPid
      sub <- call @PHP do
        pPid <- liftEffect ProcPid.getPid
        jsRes <- call @JS do
          jPid <- liftEffect ProcPid.getPid
          pure { jsPid: jPid, val: n + 1 }
        pure { phpPid: pPid, jsPid: jsRes.jsPid, val: jsRes.val + 10 }
      pure { rustPid: rPid, phpPid: sub.phpPid, jsPid: sub.jsPid, total: sub.val + 100 }

main :: Effect Unit
main = runMain @Browser do
  res <- chainPids 5
  liftEffect (log ("CHAIN:" <> show res.rustPid <> ":" <> show res.phpPid <> ":" <> show res.jsPid <> ":" <> show res.total))
EOF

"$BIN" build "$RES_PROJ" -q
RES_RUN_DIR="$TMP_DIR/res-chain-run"
OCTO_RUN_DIR="$RES_RUN_DIR" "$BIN" serve "$RES_PROJ" >"$TMP_DIR/res26a.out" 2>"$TMP_DIR/res26a.err" &
STANDALONE_PID=$!

RES_READY=0
for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:19495/healthz" >/dev/null 2>&1 \
     && curl -sf "http://127.0.0.1:19494/healthz" >/dev/null 2>&1; then
    RES_READY=1
    break
  fi
  sleep 0.1
done
if [[ "$RES_READY" -ne 1 ]]; then
  echo "FAIL: Test 26a gateway failed to become ready:" >&2
  cat "$TMP_DIR/res26a.err" >&2
  exit 1
fi

run_chain_call() {
  local tag="$1"
  node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19494';
await import('$RES_PROJ/.octopurs/public/browser.bundle.mjs?t=${tag}');
"
}

OUT1="$(run_chain_call call1 | grep "^CHAIN:" | head -n 1)"
echo "Before SIGKILL: $OUT1"
IFS=":" read -r _ RPID1 PPID1 JPID1 TOT1 <<< "$OUT1"
test "$TOT1" = "116"

# 1) SIGKILL JS worker -> PHP UDS client must reconnect transparently
kill -9 "$JPID1"
OUT2="$(run_chain_call call2 | grep "^CHAIN:" | head -n 1)"
echo "After JS SIGKILL: $OUT2"
IFS=":" read -r _ RPID2 PPID2 JPID2 TOT2 <<< "$OUT2"
test "$TOT2" = "116"
test "$JPID2" != "$JPID1"

# 2) SIGKILL PHP worker -> Rust UDS client (peer_pool) must invalidate & reconnect transparently
kill -9 "$PPID2"
OUT3="$(run_chain_call call3 | grep "^CHAIN:" | head -n 1)"
echo "After PHP SIGKILL: $OUT3"
IFS=":" read -r _ RPID3 PPID3 JPID3 TOT3 <<< "$OUT3"
test "$TOT3" = "116"
test "$PPID3" != "$PPID2"

# 3) SIGKILL Rust worker -> Go UDS client must invalidate & reconnect transparently
kill -9 "$RPID3"
OUT4="$(run_chain_call call4 | grep "^CHAIN:" | head -n 1)"
echo "After Rust SIGKILL: $OUT4"
IFS=":" read -r _ RPID4 PPID4 JPID4 TOT4 <<< "$OUT4"
test "$TOT4" = "116"
test "$RPID4" != "$RPID3"

# Check supervisor Prometheus metrics recorded all 3 restarts
METRICS26="$(curl -sf "http://127.0.0.1:19495/metrics")"
echo "$METRICS26" | grep -q 'octopurs_worker_restarts_total{target="js"} [1-9]'
echo "$METRICS26" | grep -q 'octopurs_worker_restarts_total{target="php"} [1-9]'
echo "$METRICS26" | grep -q 'octopurs_worker_restarts_total{target="rust"} [1-9]'

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$RES_PROJ" "$RES_RUN_DIR"

# 26b: JS gateway -> Rust SIGKILL reconnect + abrupt WS/SSE disconnect storm
RES2_PROJ="$TMP_DIR/resilience-js-proj"
mkdir -p "$RES2_PROJ/src"
cat > "$RES2_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "js"
trace = false
http_addr = "127.0.0.1:19496"
healthz_addr = "127.0.0.1:19497"
EOF

cat > "$RES2_PROJ/src/ProcPid.purs" <<'EOF'
module ProcPid (getPid) where

import Effect (Effect)

foreign import getPid :: Effect Int
EOF

cat > "$RES2_PROJ/src/ProcPid.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn getPid() -> i64 {
    std::process::id() as i64
}
EOF

cat > "$RES2_PROJ/src/ProcPid.js" <<'EOF'
export const getPid = () => 0;
EOF

cat > "$RES2_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Audience(..), Browser, Channel, On, Rust, Server, call, channel, joinClientTopic, liftEffect, push, runMain, subscribe)
import ProcPid as ProcPid

alerts :: Channel String
alerts = channel "alerts"

pingRustAndPush :: String -> On Browser Int
pingRustAndPush msg =
  call @Server do
    joinClientTopic "alerts"
    pid <- call @Rust (liftEffect ProcPid.getPid)
    push alerts (Topic "alerts") ("rust:" <> show pid <> ":" <> msg)
    pure pid

main :: Effect Unit
main = runMain @Browser do
  _ <- subscribe alerts \s -> liftEffect (log ("ALERT:" <> s))
  pid <- pingRustAndPush "ok"
  liftEffect (log ("RUST_PID:" <> show pid))
EOF

"$BIN" build "$RES2_PROJ" -q
RES2_RUN_DIR="$TMP_DIR/res-js-run"
OCTO_RUN_DIR="$RES2_RUN_DIR" "$BIN" serve "$RES2_PROJ" >"$TMP_DIR/res26b.out" 2>"$TMP_DIR/res26b.err" &
STANDALONE_PID=$!

RES2_READY=0
for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:19497/healthz" >/dev/null 2>&1 \
     && curl -sf "http://127.0.0.1:19496/healthz" >/dev/null 2>&1; then
    RES2_READY=1
    break
  fi
  sleep 0.1
done
if [[ "$RES2_READY" -ne 1 ]]; then
  echo "FAIL: Test 26b JS gateway failed to become ready:" >&2
  cat "$TMP_DIR/res26b.err" >&2
  exit 1
fi

JS_OUT1="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19496';
globalThis.__OCTO_USE_SSE = false;
globalThis.__OCTO_CLIENT_ID = 'js-res-1';
await import('$RES2_PROJ/.octopurs/public/browser.bundle.mjs?t=js1');
await new Promise(r => setTimeout(r, 250));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"
echo "$JS_OUT1"
JS_RPID1="$(echo "$JS_OUT1" | grep "^RUST_PID:" | head -n 1 | cut -d: -f2)"
echo "$JS_OUT1" | grep -q "ALERT:rust:${JS_RPID1}:ok"

# SIGKILL Rust -> JS UDS client must reconnect transparently
kill -9 "$JS_RPID1"
JS_OUT2="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19496';
globalThis.__OCTO_USE_SSE = true;
globalThis.__OCTO_CLIENT_ID = 'js-res-2';
await import('$RES2_PROJ/.octopurs/public/browser.bundle.mjs?t=js2');
await new Promise(r => setTimeout(r, 350));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"
echo "$JS_OUT2"
JS_RPID2="$(echo "$JS_OUT2" | grep "^RUST_PID:" | head -n 1 | cut -d: -f2)"
test "$JS_RPID2" != "$JS_RPID1"
echo "$JS_OUT2" | grep -q "ALERT:rust:${JS_RPID2}:ok"

# Abrupt WS + SSE disconnect storm (30 WS + 30 SSE aborted mid-stream), then verify clean delivery
node --input-type=module -e "
import http from 'node:http';
const base = 'http://127.0.0.1:19496';
const tasks = [];
for (let i = 0; i < 30; i++) {
  tasks.push(new Promise((resolve) => {
    const req = http.get(base + '/_octo/events?cid=storm-sse-' + i, (res) => {
      setTimeout(() => { req.destroy(); res.destroy(); resolve(); }, 15 + (i % 10));
    });
    req.on('error', () => resolve());
  }));
  tasks.push(new Promise((resolve) => {
    try {
      const ws = new WebSocket('ws://127.0.0.1:19496/_octo/ws?cid=storm-ws-' + i);
      ws.onopen = () => { try { ws.close(); } catch {} resolve(); };
      ws.onerror = () => resolve();
      setTimeout(() => { try { ws.close(); } catch {} resolve(); }, 40);
    } catch { resolve(); }
  }));
}
await Promise.all(tasks);
"
JS_OUT3="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19496';
globalThis.__OCTO_USE_SSE = false;
globalThis.__OCTO_CLIENT_ID = 'js-res-post-storm';
await import('$RES2_PROJ/.octopurs/public/browser.bundle.mjs?t=js3');
await new Promise(r => setTimeout(r, 300));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"
echo "$JS_OUT3" | grep -q "ALERT:rust:${JS_RPID2}:ok"
curl -sf "http://127.0.0.1:19497/healthz" | grep -q '"ok"'

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$RES2_PROJ" "$RES2_RUN_DIR"
echo "PASS: transparent UDS crash-reconnect verified on all 4 runtimes (Go, Rust, PHP, JS) + 60 abrupt WS/SSE disconnect storm survived cleanly."

echo ""
echo "=== Test 27: Multi-replica real-time push pub-sub bridge (Go + Rust + JS replicas over authenticated Redis RESP2) ==="
# Embedded pure-Python Redis RESP2 Pub/Sub broker (supports AUTH, SUBSCRIBE, PUBLISH)
BROKER_PORT="19498"
BROKER_PASS="octo-secret-27"
python3 - "$BROKER_PORT" "$BROKER_PASS" <<'PYEOF' &
import socket, sys, threading

port = int(sys.argv[1])
expected_pass = sys.argv[2]
subs_lock = threading.Lock()
subs = {}  # channel -> set of client sockets

def encode_bulk(s):
    b = s.encode("utf-8")
    return f"${len(b)}\r\n".encode("utf-8") + b + b"\r\n"

def encode_array(items):
    out = [f"*{len(items)}\r\n".encode("utf-8")]
    for it in items:
        if isinstance(it, int):
            out.append(f":{it}\r\n".encode("utf-8"))
        else:
            out.append(encode_bulk(str(it)))
    return b"".join(out)

def read_line(f):
    line = f.readline()
    if not line:
        return None
    return line.rstrip(b"\r\n")

def read_cmd(f):
    line = read_line(f)
    if line is None:
        return None
    if line.startswith(b"*"):
        n = int(line[1:])
        args = []
        for _ in range(n):
            hdr = read_line(f)
            if hdr is None or not hdr.startswith(b"$"):
                return None
            sz = int(hdr[1:])
            data = f.read(sz + 2)
            args.append(data[:sz].decode("utf-8", errors="replace"))
        return args
    return line.decode("utf-8", errors="replace").split()

def handle(conn):
    authed = (expected_pass == "")
    my_chans = set()
    f = conn.makefile("rb")
    try:
        while True:
            args = read_cmd(f)
            if not args:
                break
            cmd = args[0].upper()
            if cmd == "AUTH":
                pw = args[-1] if len(args) >= 2 else ""
                if pw == expected_pass:
                    authed = True
                    conn.sendall(b"+OK\r\n")
                else:
                    conn.sendall(b"-ERR invalid password\r\n")
            elif not authed:
                conn.sendall(b"-NOAUTH Authentication required\r\n")
            elif cmd == "SUBSCRIBE":
                for ch in args[1:]:
                    with subs_lock:
                        subs.setdefault(ch, set()).add(conn)
                    my_chans.add(ch)
                    conn.sendall(encode_array(["subscribe", ch, len(my_chans)]))
            elif cmd == "PUBLISH" and len(args) >= 3:
                ch, msg = args[1], args[2]
                frame = encode_array(["message", ch, msg])
                with subs_lock:
                    targets = list(subs.get(ch, ()))
                sent = 0
                for t in targets:
                    try:
                        t.sendall(frame)
                        sent += 1
                    except Exception:
                        pass
                conn.sendall(f":{sent}\r\n".encode("utf-8"))
            else:
                conn.sendall(b"+OK\r\n")
    except Exception:
        pass
    finally:
        with subs_lock:
            for ch in my_chans:
                if ch in subs:
                    subs[ch].discard(conn)
        try:
            f.close()
        except Exception:
            pass
        try:
            conn.close()
        except Exception:
            pass

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("127.0.0.1", port))
srv.listen(64)
while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
PYEOF
BROKER_PID=$!
EXTRA_PIDS+=("$BROKER_PID")

# Wait for broker port to listen
for _ in $(seq 1 40); do
  if python3 -c "import socket; s=socket.create_connection(('127.0.0.1', ${BROKER_PORT}), 0.2); s.close()" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

MR_PROJ="$TMP_DIR/multi-replica-proj"
mkdir -p "$MR_PROJ/src"
cat > "$MR_PROJ/octopurs.toml" <<EOF
entry = "Main"
target = "browser"
server = "go"
trace = false
push_broker = "redis://:${BROKER_PASS}@127.0.0.1:${BROKER_PORT}/octo:test27"
EOF

cat > "$MR_PROJ/src/Role.purs" <<'EOF'
module Role (getRole) where

import Effect (Effect)

foreign import getRole :: Effect String
EOF

cat > "$MR_PROJ/src/Role.js" <<'EOF'
export const getRole = () => globalThis.__OCTO_TEST_ROLE || "listener";
EOF

cat > "$MR_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo
  ( Audience(..)
  , Browser
  , Channel
  , On
  , PHP
  , Server
  , bindClientUser
  , call
  , callAndForgetFor
  , channel
  , joinClientTopic
  , liftEffect
  , push
  , runMain
  , subscribe
  )
import Role as Role

orders :: Channel String
orders = channel "orders"

onToast :: String -> On Browser Unit
onToast msg = liftEffect (log ("TOAST:" <> msg))

registerAndWait :: String -> On Browser String
registerAndWait who =
  call @Server do
    bindClientUser who
    joinClientTopic "orders"
    pure ("REGISTERED:" <> who)

triggerAll :: String -> On Browser String
triggerAll tag =
  call @Server do
    bindClientUser "alice"
    joinClientTopic "orders"
    callAndForgetFor (User "bob") (onToast ("direct-bob:" <> tag))
    call @PHP do
      push orders (Topic "orders") ("php-topic:" <> tag)
    pure ("TRIGGERED:" <> tag)

main :: Effect Unit
main = runMain @Browser do
  role <- liftEffect Role.getRole
  _ <- subscribe orders \msg -> liftEffect (log ("CHAN:" <> msg))
  case role of
    "trigger" -> do
      r <- triggerAll "ORD-99"
      liftEffect (log r)
    _ -> do
      r <- registerAndWait role
      liftEffect (log r)
EOF

# Build 3 heterogeneous replicas (Go, Rust, JS) into separate dist dirs so all 3 run concurrently!
MR_DIST_GO="$TMP_DIR/mr-dist-go"
MR_DIST_RS="$TMP_DIR/mr-dist-rs"
MR_DIST_JS="$TMP_DIR/mr-dist-js"

"$BIN" build "$MR_PROJ" --server go --dist -q
cp -R "$MR_PROJ/.octopurs/dist" "$MR_DIST_GO"
"$BIN" build "$MR_PROJ" --server rust --dist -q
cp -R "$MR_PROJ/.octopurs/dist" "$MR_DIST_RS"
"$BIN" build "$MR_PROJ" --server js --dist -q
cp -R "$MR_PROJ/.octopurs/dist" "$MR_DIST_JS"

OCTO_RUN_DIR="$TMP_DIR/mr-run-go" OCTO_HTTP_ADDR="127.0.0.1:19501" \
  "$BIN" serve "$MR_DIST_GO" >"$TMP_DIR/mr-go.out" 2>"$TMP_DIR/mr-go.err" &
MR_PID_GO=$!
EXTRA_PIDS+=("$MR_PID_GO")

OCTO_RUN_DIR="$TMP_DIR/mr-run-rs" OCTO_HTTP_ADDR="127.0.0.1:19502" \
  "$BIN" serve "$MR_DIST_RS" >"$TMP_DIR/mr-rs.out" 2>"$TMP_DIR/mr-rs.err" &
MR_PID_RS=$!
EXTRA_PIDS+=("$MR_PID_RS")

OCTO_RUN_DIR="$TMP_DIR/mr-run-js" OCTO_HTTP_ADDR="127.0.0.1:19503" \
  "$BIN" serve "$MR_DIST_JS" >"$TMP_DIR/mr-js.out" 2>"$TMP_DIR/mr-js.err" &
MR_PID_JS=$!
EXTRA_PIDS+=("$MR_PID_JS")

for p in 19501 19502 19503; do
  OK=0
  for _ in $(seq 1 80); do
    if curl -sf "http://127.0.0.1:${p}/healthz" >/dev/null 2>&1; then
      OK=1
      break
    fi
    sleep 0.1
  done
  if [[ "$OK" -ne 1 ]]; then
    echo "FAIL: replica on port $p failed to become ready" >&2
    cat "$TMP_DIR/mr-go.err" "$TMP_DIR/mr-rs.err" "$TMP_DIR/mr-js.err" >&2 || true
    exit 1
  fi
done

# Give broker subscriber goroutines/threads a tiny moment to complete SUBSCRIBE
sleep 0.3

# Start Browser B (bob, SSE) connected to Replica B (Rust :19502)
node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19502';
globalThis.__OCTO_USE_SSE = true;
globalThis.__OCTO_CLIENT_ID = 'cid-bob-rust';
globalThis.__OCTO_TEST_ROLE = 'bob';
await import('$MR_DIST_RS/public/browser.bundle.mjs?t=bob');
await new Promise(r => setTimeout(r, 2200));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
" >"$TMP_DIR/mr-browser-bob.out" &
BOB_PID=$!
EXTRA_PIDS+=("$BOB_PID")

# Start Browser C (carol, WS) connected to Replica C (JS :19503)
node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19503';
globalThis.__OCTO_USE_SSE = false;
globalThis.__OCTO_CLIENT_ID = 'cid-carol-js';
globalThis.__OCTO_TEST_ROLE = 'carol';
await import('$MR_DIST_JS/public/browser.bundle.mjs?t=carol');
await new Promise(r => setTimeout(r, 2200));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
" >"$TMP_DIR/mr-browser-carol.out" &
CAROL_PID=$!
EXTRA_PIDS+=("$CAROL_PID")

# Wait until both Bob and Carol have registered on their respective replicas
for _ in $(seq 1 40); do
  if grep -q "REGISTERED:bob" "$TMP_DIR/mr-browser-bob.out" 2>/dev/null \
     && grep -q "REGISTERED:carol" "$TMP_DIR/mr-browser-carol.out" 2>/dev/null; then
    break
  fi
  sleep 0.05
done

# Now Browser A (alice, WS) calls Replica A (Go :19501) -> triggers User "bob" action push + PHP Topic "orders" Channel push!
ALICE_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:19501';
globalThis.__OCTO_USE_SSE = false;
globalThis.__OCTO_CLIENT_ID = 'cid-alice-go';
globalThis.__OCTO_TEST_ROLE = 'trigger';
await import('$MR_DIST_GO/public/browser.bundle.mjs?t=alice');
await new Promise(r => setTimeout(r, 600));
if (globalThis.__OCTO_CLOSE_PUSH) globalThis.__OCTO_CLOSE_PUSH();
")"

wait "$BOB_PID" || true
wait "$CAROL_PID" || true
BOB_OUT="$(cat "$TMP_DIR/mr-browser-bob.out")"
CAROL_OUT="$(cat "$TMP_DIR/mr-browser-carol.out")"

echo "--- Replica A (Go) Alice output ---"
echo "$ALICE_OUT"
echo "--- Replica B (Rust, SSE) Bob output ---"
echo "$BOB_OUT"
echo "--- Replica C (JS, WS) Carol output ---"
echo "$CAROL_OUT"

# 1. Alice (on Go) receives the Topic "orders" push EXACTLY ONCE (originReplicaId loop-prevention!)
echo "$ALICE_OUT" | grep -q "TRIGGERED:ORD-99"
ALICE_CHAN_CNT="$(echo "$ALICE_OUT" | grep -c "^CHAN:php-topic:ORD-99$" || true)"
test "$ALICE_CHAN_CNT" = "1"
if echo "$ALICE_OUT" | grep -q "TOAST:direct-bob"; then
  echo "FAIL: Alice received Bob's private User push!" >&2
  exit 1
fi

# 2. Bob (on Rust replica via SSE!) receives BOTH direct User "bob" action push AND PHP Topic "orders" channel push via Redis!
echo "$BOB_OUT" | grep -q "^TOAST:direct-bob:ORD-99$"
BOB_CHAN_CNT="$(echo "$BOB_OUT" | grep -c "^CHAN:php-topic:ORD-99$" || true)"
test "$BOB_CHAN_CNT" = "1"

# 3. Carol (on JS replica via WS!) receives PHP Topic "orders" channel push via Redis, and NOT Bob's private push!
CAROL_CHAN_CNT="$(echo "$CAROL_OUT" | grep -c "^CHAN:php-topic:ORD-99$" || true)"
test "$CAROL_CHAN_CNT" = "1"
if echo "$CAROL_OUT" | grep -q "TOAST:direct-bob"; then
  echo "FAIL: Carol received Bob's private User push!" >&2
  exit 1
fi

kill "$MR_PID_GO" "$MR_PID_RS" "$MR_PID_JS" "$BROKER_PID" 2>/dev/null || true
wait "$MR_PID_GO" "$MR_PID_RS" "$MR_PID_JS" "$BROKER_PID" 2>/dev/null || true
EXTRA_PIDS=()
rm -rf "$MR_PROJ" "$MR_DIST_GO" "$MR_DIST_RS" "$MR_DIST_JS" "$TMP_DIR/mr-run-go" "$TMP_DIR/mr-run-rs" "$TMP_DIR/mr-run-js"
echo "PASS: Multi-replica Redis RESP2 pub-sub push bridge verified across Go + Rust + JS replicas (with AUTH, origin loop prevention, and PHP UDS relay)."

echo ""
echo "=== Test 28: Octo.Aff.fromAff (Rust purust-aff ParAff parTraverse, concurrent UDS, error propagation, OctoWireError) ==="
FROMAFF_PROJ="$TMP_DIR/fromaff-proj"
mkdir -p "$FROMAFF_PROJ/src"
cat > "$FROMAFF_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
EOF

cat > "$FROMAFF_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude

import Control.Monad.Error.Class (throwError)
import Control.Parallel (parTraverse)
import Data.Either (Either(..))
import Data.Foldable (intercalate)
import Data.Time.Duration (Milliseconds(..))
import Effect (Effect)
import Effect.Aff (Aff, delay, runAff_, try)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Effect.Exception (error, message)
import Effect.Exception as Exn
import Octo (Go, JS, Rust)
import Octo.Aff (callAff, fromAff)

computeOnAff :: Int -> Aff Int
computeOnAff n = do
  delay (Milliseconds 20.0)
  pure (n * n + 1)

main :: Effect Unit
main = runAff_ (case _ of
  Left err -> do
    log ("FROMAFF_FAIL: " <> message err)
    Exn.throw ("FROMAFF_FAIL: " <> message err)
  Right _ -> pure unit) do
  -- 1. Single UDS round-trip executing Control.Parallel.parTraverse inside Rust's purust-aff pool
  let items = [ 1, 2, 3, 4, 5, 6, 7, 8 ]
  rsVals <- callAff @Rust (fromAff (parTraverse computeOnAff items))

  -- 2. Concurrent UDS requests into Rust, each running its own ParAff parTraverse
  batches <- parTraverse
    (\offset -> callAff @Rust (fromAff (parTraverse (\x -> computeOnAff (x + offset)) [ 1, 2, 3 ])))
    [ 0, 10, 20 ]

  -- 3. Error propagation: throwError inside Rust fromAff caught via try on caller
  errRes <- try (callAff @Rust (fromAff (do
    delay (Milliseconds 5.0)
    throwError (error "rust-aff-boom") :: Aff Int)))
  let errMsg = case errRes of
        Left e -> message e
        Right _ -> "UNEXPECTED_OK"

  -- 4. Subsequent callAff @Rust on the same persistent UDS + @JS and @Go (same-target) fromAff
  afterErr <- callAff @Rust (fromAff (pure 777))
  jsVals <- callAff @JS (fromAff (parTraverse computeOnAff [ 2, 3 ]))
  goVals <- callAff @Go (fromAff (parTraverse computeOnAff [ 4, 5 ]))

  let rsStr = intercalate "," (map show rsVals)
  let batchStr = intercalate "|" (map (\b -> intercalate "," (map show b)) batches)
  let jsStr = intercalate "," (map show jsVals)
  let goStr = intercalate "," (map show goVals)
  liftEffect do
    when (rsStr /= "2,5,10,17,26,37,50,65") (Exn.throw ("unexpected Rust parTraverse: " <> rsStr))
    when (batchStr /= "2,5,10|122,145,170|442,485,530") (Exn.throw ("unexpected concurrent batches: " <> batchStr))
    when (afterErr /= 777) (Exn.throw ("UDS broken after fromAff error: " <> show afterErr))
    when (jsStr /= "5,10") (Exn.throw ("unexpected JS fromAff: " <> jsStr))
    when (goStr /= "17,26") (Exn.throw ("unexpected Go fromAff: " <> goStr))
    log ("FROMAFF_OK: rs=" <> rsStr <> " batches=" <> batchStr <> " js=" <> jsStr <> " go=" <> goStr <> " err=" <> errMsg <> " after=" <> show afterErr)
EOF

FROMAFF_OUT="$("$BIN" run "$FROMAFF_PROJ" --no-trace)"
echo "$FROMAFF_OUT"
echo "$FROMAFF_OUT" | grep -q "FROMAFF_OK: rs=2,5,10,17,26,37,50,65 batches=2,5,10|122,145,170|442,485,530 js=5,10 go=17,26 err=.*rust-aff-boom.* after=777"

# 5. Negative wire-safety test: capturing an already-constructed Aff across callAff @Rust must fail with OctoWireError!
FROMAFF_BAD="$TMP_DIR/fromaff-bad"
mkdir -p "$FROMAFF_BAD/src"
cat > "$FROMAFF_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Aff (Aff, launchAff_)
import Octo (Rust)
import Octo.Aff (callAff, fromAff)

main :: Effect Unit
main = launchAff_ do
  let capturedAff :: Aff Int
      capturedAff = pure 42
  _ <- callAff @Rust (fromAff capturedAff)
  pure unit
EOF
set +e
FROMAFF_BAD_OUT="$("$BIN" inspect "$FROMAFF_BAD" --target go 2>&1)"
FROMAFF_BAD_RC=$?
set -e
echo "$FROMAFF_BAD_OUT"
test "$FROMAFF_BAD_RC" -ne 0
echo "$FROMAFF_BAD_OUT" | grep -q "OctoWireError"
rm -rf "$FROMAFF_PROJ" "$FROMAFF_BAD"
echo "PASS: Octo.Aff.fromAff verified (Rust purust-aff parTraverse, concurrent UDS, error propagation, JS/Go, and OctoWireError on captured Aff)."

echo ""
echo "=== Test 29: Hybrid POSIX mmap shm-ring transport (Go <-> Rust, par2/parAll, >64KiB fallback & overflow, timeout/cancel, error recovery, SIGKILL reconnect, 0 leaked .shm) ==="
# 29a: Go -> Rust shm-ring full matrix + exact UDS parity
SHM_G2R="$TMP_DIR/shm-go-to-rust"
mkdir -p "$SHM_G2R/src"
cat > "$SHM_G2R/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$SHM_G2R/src/ShmTestHelper.purs" <<'EOF'
module ShmTestHelper (sleepMs, makeFilledBytes, sumBytes) where

import Prelude
import Effect (Effect)
import Octo (Bytes)

foreign import sleepMs :: Int -> Effect Unit
foreign import makeFilledBytes :: Int -> Int -> Bytes
foreign import sumBytes :: Bytes -> Int
EOF

cat > "$SHM_G2R/src/ShmTestHelper.go" <<'EOF'
package shmtesthelper

import "time"

func SleepMs(ms int64) {
	if ms > 0 {
		time.Sleep(time.Duration(ms) * time.Millisecond)
	}
}

func MakeFilledBytes(n int64, seed int64) []byte {
	out := make([]byte, n)
	for i := int64(0); i < n; i++ {
		out[i] = byte((i + seed) & 0xff)
	}
	return out
}

func SumBytes(b []byte) int64 {
	var s int64
	for _, x := range b {
		s += int64(x)
	}
	return s
}
EOF

cat > "$SHM_G2R/src/ShmTestHelper.rs" <<'EOF'
#![allow(non_snake_case)]

use std::time::Duration;

pub fn sleepMs(ms: i64) {
    if ms > 0 {
        std::thread::sleep(Duration::from_millis(ms as u64));
    }
}

pub fn makeFilledBytes(n: i64, seed: i64) -> Vec<u8> {
    let len = n.max(0) as usize;
    let mut out = Vec::with_capacity(len);
    for i in 0..len {
        out.push(((i as i64 + seed) & 0xff) as u8);
    }
    out
}

pub fn sumBytes(b: &[u8]) -> i64 {
    b.iter().map(|&x| x as i64).sum()
}
EOF

cat > "$SHM_G2R/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Octo (Go, On, Rust, bytesLength, call, liftEffect, par2, parAll, runMain, withTimeout)
import Octo as Octo
import ShmTestHelper as H

main :: Effect Unit
main = runMain @Go do
  -- 1. Unary small call over shm-ring
  u1 <- call @Rust (pure (21 * 2))

  -- 2. Concurrent par2 + parAll over shm-ring (multiple pooled rings)
  Tuple p1 p2 <- par2
    (call @Rust (pure (10 + 1)))
    (call @Rust (pure (20 + 2)))
  many <- parAll (map (\i -> call @Rust (pure (i * i))) [ 1, 2, 3, 4, 5, 6 ])

  -- 3. Large request (> 64 KiB = 131072 B) automatic UDS fallback
  let bigIn = H.makeFilledBytes 131072 7
  bigInSum <- call @Rust (pure (H.sumBytes bigIn))

  -- 4. Large response (> 64 KiB = 131072 B from 4B Int request) via FLAG_OVERFLOW_FILE over shm-ring
  bigOut <- call @Rust (pure (H.makeFilledBytes 131072 13))
  let bigOutLen = bytesLength bigOut
  let bigOutSum = H.sumBytes bigOut

  -- 5. Timeout / cancellation (flags=4) on shm-ring + recovery on subsequent call
  timeoutMsg <- Octo.catch
    (withTimeout 60 (call @Rust do
      liftEffect (H.sleepMs 300)
      pure "SHOULD_TIMEOUT"))
    (\e -> pure (if e == "" then "EMPTY" else "TIMED_OUT"))

  -- 6. Error propagation (Octo.throw / Octo.catch) on shm-ring + recovery on subsequent call
  errMsg <- Octo.catch
    (call @Rust (Octo.throw "rust-shm-boom" :: On Rust String))
    (\e -> pure e)

  afterOk <- call @Rust (pure 9001)

  let summary = "G2R_OK: u1=" <> show u1
        <> " par2=" <> show p1 <> "," <> show p2
        <> " parAll=" <> intercalate "," (map show many)
        <> " bigInSum=" <> show bigInSum
        <> " bigOut=" <> show bigOutLen <> ":" <> show bigOutSum
        <> " timeout=" <> timeoutMsg
        <> " err=" <> errMsg
        <> " after=" <> show afterOk
  liftEffect do
    when (u1 /= 42) (Exn.throw ("bad u1: " <> show u1))
    when (bigInSum /= H.sumBytes bigIn) (Exn.throw "bigInSum mismatch")
    when (bigOutLen /= 131072 || bigOutSum /= H.sumBytes (H.makeFilledBytes 131072 13)) (Exn.throw "bigOut mismatch")
    when (timeoutMsg /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> timeoutMsg))
    when (errMsg /= "rust-shm-boom") (Exn.throw ("err mismatch: " <> errMsg))
    when (afterOk /= 9001) (Exn.throw "afterOk mismatch")
    log summary
EOF

"$BIN" build "$SHM_G2R" --dist -q
SHM_G2R_RUN="$TMP_DIR/shm-g2r-run"
# Test shm-ring's raw >64 KiB UDS fallback & FLAG_OVERFLOW_FILE path (with auto-SHM disabled)
G2R_SHM_OUT="$(OCTO_RUN_DIR="$SHM_G2R_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=shm OCTO_SHM_AUTO_BYTES=0 "$BIN" serve "$SHM_G2R/.octopurs/dist" 2>"$TMP_DIR/g2r-shm.err")"
echo "$G2R_SHM_OUT"
echo "$G2R_SHM_OUT" | grep -q "^G2R_OK: u1=42 par2=11,22 parAll=1,4,9,16,25,36 bigInSum=16711680 bigOut=131072:16711680 timeout=TIMED_OUT err=rust-shm-boom after=9001$"
# Assert [shm] tag was active on go -> rust unary & overflow calls
grep -q "\[ipc\] go -> rust#.* \[shm\]" "$TMP_DIR/g2r-shm.err"
# Assert large >64 KiB request fell back to UDS (no [shm] tag on in=131076B)
grep -q "in=131076B" "$TMP_DIR/g2r-shm.err"
if grep "in=131076B" "$TMP_DIR/g2r-shm.err" | grep -q "\[shm\]"; then
  echo "FAIL: >64 KiB request should have fallen back to UDS!" >&2
  exit 1
fi
# Assert large >64 KiB response flowed over active shm-ring via overflow file
grep "out=131076B" "$TMP_DIR/g2r-shm.err" | grep -q "\[shm\]"
# Assert zero leaked .shm or shm-*.bin files
LEAKED_G2R="$(find "$SHM_G2R_RUN" -maxdepth 1 \( -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
test "$LEAKED_G2R" = "0"

# Exact parity under OCTO_TRANSPORT=uds (and zero [shm] lines)
G2R_UDS_OUT="$(OCTO_RUN_DIR="$SHM_G2R_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=uds "$BIN" serve "$SHM_G2R/.octopurs/dist" 2>"$TMP_DIR/g2r-uds.err")"
test "$G2R_SHM_OUT" = "$G2R_UDS_OUT"
if grep -q "\[shm\]" "$TMP_DIR/g2r-uds.err"; then
  echo "FAIL: OCTO_TRANSPORT=uds unexpectedly used [shm]!" >&2
  exit 1
fi

# 29b: Rust -> Go shm-ring full matrix + exact UDS parity
SHM_R2G="$TMP_DIR/shm-rust-to-go"
mkdir -p "$SHM_R2G/src"
cp "$SHM_G2R/src/ShmTestHelper."* "$SHM_R2G/src/"
cat > "$SHM_R2G/octopurs.toml" <<'EOF'
entry = "Main"
target = "rust"
trace = true
EOF

cat > "$SHM_R2G/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Octo (Go, On, Rust, bytesLength, call, liftEffect, par2, parAll, runMain, withTimeout)
import Octo as Octo
import ShmTestHelper as H

main :: Effect Unit
main = runMain @Rust do
  u1 <- call @Go (pure (21 * 2))
  Tuple p1 p2 <- par2
    (call @Go (pure (10 + 1)))
    (call @Go (pure (20 + 2)))
  many <- parAll (map (\i -> call @Go (pure (i * i))) [ 1, 2, 3, 4, 5, 6 ])

  let bigIn = H.makeFilledBytes 131072 7
  bigInSum <- call @Go (pure (H.sumBytes bigIn))

  bigOut <- call @Go (pure (H.makeFilledBytes 131072 13))
  let bigOutLen = bytesLength bigOut
  let bigOutSum = H.sumBytes bigOut

  timeoutMsg <- Octo.catch
    (withTimeout 60 (call @Go do
      liftEffect (H.sleepMs 300)
      pure "SHOULD_TIMEOUT"))
    (\e -> pure (if e == "" then "EMPTY" else "TIMED_OUT"))

  errMsg <- Octo.catch
    (call @Go (Octo.throw "go-shm-boom" :: On Go String))
    (\e -> pure e)

  afterOk <- call @Go (pure 9002)

  let summary = "R2G_OK: u1=" <> show u1
        <> " par2=" <> show p1 <> "," <> show p2
        <> " parAll=" <> intercalate "," (map show many)
        <> " bigInSum=" <> show bigInSum
        <> " bigOut=" <> show bigOutLen <> ":" <> show bigOutSum
        <> " timeout=" <> timeoutMsg
        <> " err=" <> errMsg
        <> " after=" <> show afterOk
  liftEffect do
    when (u1 /= 42) (Exn.throw ("bad u1: " <> show u1))
    when (bigInSum /= H.sumBytes bigIn) (Exn.throw "bigInSum mismatch")
    when (bigOutLen /= 131072 || bigOutSum /= H.sumBytes (H.makeFilledBytes 131072 13)) (Exn.throw "bigOut mismatch")
    when (timeoutMsg /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> timeoutMsg))
    when (errMsg /= "go-shm-boom") (Exn.throw ("err mismatch: " <> errMsg))
    when (afterOk /= 9002) (Exn.throw "afterOk mismatch")
    log summary
EOF

"$BIN" build "$SHM_R2G" --dist -q
SHM_R2G_RUN="$TMP_DIR/shm-r2g-run"
R2G_SHM_OUT="$(OCTO_RUN_DIR="$SHM_R2G_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=shm OCTO_SHM_AUTO_BYTES=0 "$BIN" serve "$SHM_R2G/.octopurs/dist" 2>"$TMP_DIR/r2g-shm.err")"
echo "$R2G_SHM_OUT"
echo "$R2G_SHM_OUT" | grep -q "^R2G_OK: u1=42 par2=11,22 parAll=1,4,9,16,25,36 bigInSum=16711680 bigOut=131072:16711680 timeout=TIMED_OUT err=go-shm-boom after=9002$"
grep -q "\[ipc\] rust -> go#.* \[shm\]" "$TMP_DIR/r2g-shm.err"
grep -q "in=131076B" "$TMP_DIR/r2g-shm.err"
if grep "in=131076B" "$TMP_DIR/r2g-shm.err" | grep -q "\[shm\]"; then
  echo "FAIL: Rust->Go >64 KiB request should have fallen back to UDS!" >&2
  exit 1
fi
grep "out=131076B" "$TMP_DIR/r2g-shm.err" | grep -q "\[shm\]"
LEAKED_R2G="$(find "$SHM_R2G_RUN" -maxdepth 1 \( -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
test "$LEAKED_R2G" = "0"

R2G_UDS_OUT="$(OCTO_RUN_DIR="$SHM_R2G_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=uds "$BIN" serve "$SHM_R2G/.octopurs/dist" 2>"$TMP_DIR/r2g-uds.err")"
test "$R2G_SHM_OUT" = "$R2G_UDS_OUT"
if grep -q "\[shm\]" "$TMP_DIR/r2g-uds.err"; then
  echo "FAIL: Rust->Go OCTO_TRANSPORT=uds unexpectedly used [shm]!" >&2
  exit 1
fi

# 29c: SIGKILL crash -> supervisor restart -> transparent shm-ring reconnect (both Go->Rust and Rust->Go) + 0 leaked .shm files
SHM_CRASH="$TMP_DIR/shm-crash-proj"
mkdir -p "$SHM_CRASH/src"
cat > "$SHM_CRASH/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "go"
trace = true
http_addr = "127.0.0.1:19514"
healthz_addr = "127.0.0.1:19515"
EOF

cat > "$SHM_CRASH/src/ProcPid.purs" <<'EOF'
module ProcPid (getPid) where

import Effect (Effect)

foreign import getPid :: Effect Int
EOF

cat > "$SHM_CRASH/src/ProcPid.go" <<'EOF'
package procpid

import "os"

func GetPid() int64 { return int64(os.Getpid()) }
EOF

cat > "$SHM_CRASH/src/ProcPid.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn getPid() -> i64 { std::process::id() as i64 }
EOF

cat > "$SHM_CRASH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, Go, Rust, Server, call, liftEffect, runMain)
import ProcPid as ProcPid

main :: Effect Unit
main = runMain @Browser do
  res <- call @Server do
    rp <- call @Rust (liftEffect ProcPid.getPid)
    gp <- call @Go (liftEffect ProcPid.getPid)
    pure { rp, gp }
  liftEffect (log ("SHM_PIDS:" <> show res.rp <> ":" <> show res.gp))
EOF

# First test Go gateway -> Rust worker SIGKILL reconnect over shm-ring
"$BIN" build "$SHM_CRASH" --server go --dist -q
SHM_C1_RUN="$TMP_DIR/shm-c1-run"
OCTO_RUN_DIR="$SHM_C1_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=shm \
  "$BIN" serve "$SHM_CRASH/.octopurs/dist" >"$TMP_DIR/shm-c1.out" 2>"$TMP_DIR/shm-c1.err" &
STANDALONE_PID=$!

for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:19515/healthz" >/dev/null 2>&1 \
     && curl -sf "http://127.0.0.1:19514/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

C1_OUT1="$(node --input-type=module -e "globalThis.__OCTO_API_BASE='http://127.0.0.1:19514'; await import('$SHM_CRASH/.octopurs/dist/public/browser.bundle.mjs?t=1');" | grep "^SHM_PIDS:" | head -n 1)"
IFS=":" read -r _ C1_RP1 C1_GP1 <<< "$C1_OUT1"
test -n "$C1_RP1"
# Unlink-after-map: zero .shm files on disk even while the ring is actively open!
test "$(find "$SHM_C1_RUN" -maxdepth 1 -name '*.shm' 2>/dev/null | wc -l | tr -d ' ')" = "0"
grep -q "\[ipc\] go -> rust#.* \[shm\]" "$TMP_DIR/shm-c1.err"

kill -9 "$C1_RP1"
C1_OUT2="$(node --input-type=module -e "globalThis.__OCTO_API_BASE='http://127.0.0.1:19514'; await import('$SHM_CRASH/.octopurs/dist/public/browser.bundle.mjs?t=2');" | grep "^SHM_PIDS:" | head -n 1)"
IFS=":" read -r _ C1_RP2 C1_GP2 <<< "$C1_OUT2"
test "$C1_RP2" != "$C1_RP1"
test "$C1_GP2" = "$C1_GP1"
test "$(find "$SHM_C1_RUN" -maxdepth 1 -name '*.shm' 2>/dev/null | wc -l | tr -d ' ')" = "0"
echo "Go->Rust SIGKILL reconnect over shm-ring: pid $C1_RP1 -> $C1_RP2"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""

# Second test Rust gateway -> Go worker SIGKILL reconnect over shm-ring
"$BIN" build "$SHM_CRASH" --server rust --dist -q
SHM_C2_RUN="$TMP_DIR/shm-c2-run"
OCTO_RUN_DIR="$SHM_C2_RUN" OCTO_TRACE=1 OCTO_TRANSPORT=shm OCTO_HTTP_ADDR="127.0.0.1:19516" OCTO_HEALTHZ_ADDR="127.0.0.1:19517" \
  "$BIN" serve "$SHM_CRASH/.octopurs/dist" --healthz "127.0.0.1:19517" >"$TMP_DIR/shm-c2.out" 2>"$TMP_DIR/shm-c2.err" &
STANDALONE_PID=$!

for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:19517/healthz" >/dev/null 2>&1 \
     && curl -sf "http://127.0.0.1:19516/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.1
done

C2_OUT1="$(node --input-type=module -e "globalThis.__OCTO_API_BASE='http://127.0.0.1:19516'; await import('$SHM_CRASH/.octopurs/dist/public/browser.bundle.mjs?t=3');" | grep "^SHM_PIDS:" | head -n 1)"
IFS=":" read -r _ C2_RP1 C2_GP1 <<< "$C2_OUT1"
test -n "$C2_GP1"
test "$(find "$SHM_C2_RUN" -maxdepth 1 -name '*.shm' 2>/dev/null | wc -l | tr -d ' ')" = "0"
grep -q "\[ipc\] rust -> go#.* \[shm\]" "$TMP_DIR/shm-c2.err"

kill -9 "$C2_GP1"
C2_OUT2="$(node --input-type=module -e "globalThis.__OCTO_API_BASE='http://127.0.0.1:19516'; await import('$SHM_CRASH/.octopurs/dist/public/browser.bundle.mjs?t=4');" | grep "^SHM_PIDS:" | head -n 1)"
IFS=":" read -r _ C2_RP2 C2_GP2 <<< "$C2_OUT2"
test "$C2_GP2" != "$C2_GP1"
test "$C2_RP2" = "$C2_RP1"
test "$(find "$SHM_C2_RUN" -maxdepth 1 -name '*.shm' 2>/dev/null | wc -l | tr -d ' ')" = "0"
echo "Rust->Go SIGKILL reconnect over shm-ring: pid $C2_GP1 -> $C2_GP2"

kill "$STANDALONE_PID" 2>/dev/null || true
wait "$STANDALONE_PID" 2>/dev/null || true
STANDALONE_PID=""
rm -rf "$SHM_G2R" "$SHM_G2R_RUN" "$SHM_R2G" "$SHM_R2G_RUN" "$SHM_CRASH" "$SHM_C1_RUN" "$SHM_C2_RUN"
echo "PASS: Hybrid POSIX mmap shm-ring verified (Go<->Rust unary, par2/parAll, >64KiB UDS fallback & overflow, timeout/cancel, error recovery, SIGKILL reconnect, UDS parity, 0 leaked .shm)."

echo ""
echo "=== Test 30: First-class @Erlang (BEAM / OTP) target (Go->Erlang->Rust mesh, Erlang entrypoint, OTP FFI, Bytes, par2, Resource, callStream, timeout/error, 0ms cutoff, dist) ==="
# 30c (always runs, even without erl/purs-backend-erl): Zero overhead when unused + Browser -> @Erlang placement rejection
NO_ERL_INSP="$("$BIN" inspect "$ROOT/examples/ffi-migration/step-3-polyglot-rust-go")"
if echo "$NO_ERL_INSP" | grep -qi "erlang"; then
  echo "FAIL: Erlang appeared in inspect of a Go+Rust project!" >&2
  exit 1
fi

ERL_BAD="$TMP_DIR/erlang-bad-placement"
mkdir -p "$ERL_BAD/src"
cat > "$ERL_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Octo (Browser, Erlang, call, runMain)

main :: Effect Unit
main = runMain @Browser do
  _ <- call @Erlang (pure 1)
  pure unit
EOF
set +e
ERL_BAD_OUT="$("$BIN" inspect "$ERL_BAD" --target browser 2>&1)"
ERL_BAD_RC=$?
set -e
test "$ERL_BAD_RC" -ne 0
echo "$ERL_BAD_OUT" | grep -qE "OctoPlacementError|CanCall"
rm -rf "$ERL_BAD"

HAVE_ERL_TOOLCHAIN=0
if command -v erl >/dev/null 2>&1 && command -v erlc >/dev/null 2>&1 \
   && { [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/purescript-backend-erl/bin/purs-backend-erl" ]] || command -v purs-backend-erl >/dev/null 2>&1; }; then
  HAVE_ERL_TOOLCHAIN=1
fi

if [[ "$HAVE_ERL_TOOLCHAIN" -eq 1 ]]; then
# 30a: Go -> Erlang -> Rust direct mesh with OTP FFI (crypto + ETS), Resource, par2, callStream, timeout/error, 0ms cutoff, and dist staging
ERL_MESH="$TMP_DIR/erlang-mesh-proj"
mkdir -p "$ERL_MESH/src"
cat > "$ERL_MESH/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$ERL_MESH/src/ErlOtp.purs" <<'EOF'
module ErlOtp (sha256Hex, otpVersion, etsIncr, sleepMs) where

import Prelude
import Effect (Effect)
import Octo (Bytes)

foreign import sha256Hex :: Bytes -> String
foreign import otpVersion :: Effect String
foreign import etsIncr :: String -> Effect Int
foreign import sleepMs :: Int -> Effect Unit
EOF

cat > "$ERL_MESH/src/ErlOtp.erl" <<'EOF'
-module(erlOtp@foreign).
-export([sha256Hex/1, otpVersion/0, etsIncr/1, sleepMs/1]).

sha256Hex(Bin) ->
    Digest = crypto:hash(sha256, Bin),
    << <<(hex(X bsr 4)):8, (hex(X band 16#0f)):8>> || <<X:8>> <= Digest >>.

hex(N) when N < 10 -> $0 + N;
hex(N) -> $a + (N - 10).

otpVersion() ->
    fun() -> list_to_binary(erlang:system_info(otp_release)) end.

ensure_ets() ->
    case whereis(octo_test30_ets_owner) of
        undefined ->
            Self = self(),
            Pid = spawn(fun() ->
                T = ets:new(octo_test30_counters, [named_table, public, set]),
                Self ! {ets_ready, T},
                receive stop -> ok end
            end),
            try register(octo_test30_ets_owner, Pid) of
                true ->
                    receive {ets_ready, _} -> octo_test30_counters end
            catch
                error:badarg ->
                    Pid ! stop,
                    ensure_ets()
            end;
        _ ->
            octo_test30_counters
    end.

etsIncr(Key) ->
    fun() ->
        Tab = ensure_ets(),
        ets:update_counter(Tab, Key, {2, 1}, {Key, 0})
    end.

sleepMs(Ms) ->
    fun() ->
        if Ms > 0 -> timer:sleep(Ms); true -> ok end,
        unit
    end.
EOF

cat > "$ERL_MESH/src/RustCheck.purs" <<'EOF'
module RustCheck (xorChecksum) where

import Octo (Bytes)

foreign import xorChecksum :: Int -> Bytes -> Int
EOF

cat > "$ERL_MESH/src/RustCheck.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
EOF

cat > "$ERL_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V1"
EOF

cat > "$ERL_MESH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import ErlOtp as ErlOtp
import GoBanner as GoBanner
import Octo (Bytes, Erlang, Go, On, Resource, Rust, bytesFromUtf8, bytesLength, call, callAndForget, callStream, emit, liftEffect, par2, resource, runMain, use, withTimeout)
import Octo as Octo
import RustCheck as RustCheck

data MsgKind
  = FastPath Int
  | Tagged String (Array Int)

warmRes :: Resource Erlang (Ref.Ref Int)
warmRes = resource "erl-warm-counter" (liftEffect (Ref.new 0))

processOnErlang :: MsgKind -> Bytes -> On Erlang { otp :: String, sha :: String, rustSum :: Int, etsHit :: Int, resHit :: Int, parSum :: Int }
processOnErlang kind payload = do
  otp <- liftEffect ErlOtp.otpVersion
  let sha = ErlOtp.sha256Hex payload
  etsHit <- liftEffect (ErlOtp.etsIncr "mesh")
  ref <- use warmRes
  resHit <- liftEffect (Ref.modify (_ + 1) ref)
  let mask = case kind of
        FastPath m -> m
        Tagged _ xs -> Array.length xs + 7
  -- Direct Erlang -> Rust UDS call + concurrent par2 via BEAM spawn_monitor
  rustSum <- call @Rust (pure (RustCheck.xorChecksum mask payload))
  Tuple a b <- par2
    (call @Rust (pure (RustCheck.xorChecksum 1 payload)))
    (call @Rust (pure (RustCheck.xorChecksum 2 payload)))
  pure { otp, sha, rustSum, etsHit, resHit, parSum: a + b }

main :: Effect Unit
main = runMain @Go do
  let payload = bytesFromUtf8 "hello-beam-octopurs"
  r1 <- call @Erlang (processOnErlang (Tagged "alpha" [ 10, 20, 30 ]) payload)
  r2 <- call @Erlang (processOnErlang (FastPath 10) payload)

  -- Credited stream from @Erlang to @Go
  streamAcc <- liftEffect (Ref.new ([] :: Array String))
  callStream @Erlang
    (\sink -> do
      emit sink { seq: 1, label: "beam-a" }
      emit sink { seq: 2, label: "beam-b" }
      emit sink { seq: 3, label: "beam-c" }
    )
    (\row -> liftEffect (Ref.modify_ (\xs -> Array.snoc xs (show row.seq <> ":" <> row.label)) streamAcc))
  streamItems <- liftEffect (Ref.read streamAcc)

  -- Fire-and-forget into @Erlang
  callAndForget @Erlang (liftEffect (void (ErlOtp.etsIncr "forget")))

  -- Timeout + error propagation + recovery on @Erlang
  tRes <- Octo.catch
    (withTimeout 60 (call @Erlang do
      liftEffect (ErlOtp.sleepMs 300)
      pure "NO"))
    (\_ -> pure "TIMED_OUT")
  eRes <- Octo.catch
    (call @Erlang (Octo.throw "erl-boom" :: On Erlang String))
    (\e -> pure e)
  afterOk <- call @Erlang (pure (bytesLength payload))

  liftEffect do
    when (r1.rustSum /= r2.rustSum) (Exn.throw "rustSum mismatch")
    when (r1.etsHit /= 1 || r2.etsHit /= 2) (Exn.throw "ETS counter mismatch")
    when (r1.resHit /= 1 || r2.resHit /= 2) (Exn.throw "Resource counter mismatch")
    when (tRes /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> tRes))
    when (eRes /= "erl-boom") (Exn.throw ("error failed: " <> eRes))
    when (afterOk /= 19) (Exn.throw ("afterOk failed: " <> show afterOk))
    log ("ERL_MESH_OK[" <> GoBanner.banner <> "]: otp=" <> r1.otp
      <> " sha=" <> r1.sha
      <> " rustSum=" <> show r1.rustSum
      <> " parSum=" <> show r1.parSum
      <> " ets=" <> show r1.etsHit <> "," <> show r2.etsHit
      <> " res=" <> show r1.resHit <> "," <> show r2.resHit
      <> " stream=" <> intercalate "|" streamItems
      <> " timeout=" <> tRes
      <> " err=" <> eRes
      <> " after=" <> show afterOk)
EOF

ERL_RUN_DIR="$TMP_DIR/erl-mesh-run"
ERL_MESH_OUT="$(OCTO_RUN_DIR="$ERL_RUN_DIR" "$BIN" run "$ERL_MESH" --trace 2>"$TMP_DIR/erl-mesh.err")"
echo "$ERL_MESH_OUT"
echo "$ERL_MESH_OUT" | grep -q "^ERL_MESH_OK\[V1\]: otp=.* sha=.* rustSum=.* parSum=.* ets=1,2 res=1,2 stream=1:beam-a|2:beam-b|3:beam-c timeout=TIMED_OUT err=erl-boom after=19$"
# Verify direct Erlang -> Rust UDS call occurred (no bounce through Go)
grep -q "\[ipc\] erlang -> rust#" "$TMP_DIR/erl-mesh.err"
grep -q "\[ipc\] go -> erlang#" "$TMP_DIR/erl-mesh.err"

# Verify 0ms early cutoff for Erlang and Rust when editing Go-only module
cat > "$ERL_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V2"
EOF
ERL_INC_OUT="$(OCTO_RUN_DIR="$ERL_RUN_DIR" "$BIN" run "$ERL_MESH" --no-trace 2>"$TMP_DIR/erl-inc.err")"
echo "$ERL_INC_OUT" | grep -q "^ERL_MESH_OK\[V2\]:"
grep -q "slice cache hit: erlang (0ms)" "$TMP_DIR/erl-inc.err"
grep -q "slice cache hit: rust (0ms)" "$TMP_DIR/erl-inc.err"

# Verify --release --dist staging and `octopurs serve` with staged erlang-ebin/
"$BIN" build "$ERL_MESH" --release --dist -q
test -d "$ERL_MESH/.octopurs/dist/runtimes/erlang-ebin"
ERL_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/erl-dist-run" "$BIN" serve "$ERL_MESH/.octopurs/dist")"
echo "$ERL_DIST_OUT" | grep -q "^ERL_MESH_OK\[V2\]:"

# 30b: target = "erlang" entrypoint calling @Rust directly (safe alternative to risky in-process NIFs)
ERL_ENTRY="$TMP_DIR/erlang-entry-proj"
mkdir -p "$ERL_ENTRY/src"
cp "$ERL_MESH/src/RustCheck."* "$ERL_ENTRY/src/"
cat > "$ERL_ENTRY/octopurs.toml" <<'EOF'
entry = "Main"
target = "erlang"
trace = true
EOF
cat > "$ERL_ENTRY/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Erlang, Rust, bytesFromUtf8, call, liftEffect, par2, runMain)
import RustCheck as RustCheck

main :: Effect Unit
main = runMain @Erlang do
  let buf = bytesFromUtf8 "beam-calls-rust"
  Tuple s1 s2 <- par2
    (call @Rust (pure (RustCheck.xorChecksum 7 buf)))
    (call @Rust (pure (RustCheck.xorChecksum 42 buf)))
  liftEffect (log ("ERL_ENTRY_OK: s1=" <> show s1 <> " s2=" <> show s2))
EOF
ERL_ENTRY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/erl-entry-run" "$BIN" run "$ERL_ENTRY" --trace 2>"$TMP_DIR/erl-entry.err")"
echo "$ERL_ENTRY_OUT"
echo "$ERL_ENTRY_OUT" | grep -q "^ERL_ENTRY_OK: s1=[0-9]* s2=[0-9]*$"
grep -q "\[ipc\] erlang -> rust#" "$TMP_DIR/erl-entry.err"

rm -rf "$ERL_MESH" "$ERL_RUN_DIR" "$TMP_DIR/erl-dist-run" "$ERL_ENTRY" "$TMP_DIR/erl-entry-run"
echo "PASS: First-class @Erlang (BEAM / OTP) target verified (Go->Erlang->Rust mesh, Erlang entrypoint, OTP FFI, Bytes, par2, Resource, callStream, timeout/error, 0ms cutoff, dist, zero overhead when unused, and OctoPlacementError)."
else
echo "SKIP (runtime): erl/erlc or purs-backend-erl not installed; compile-time @Erlang placement & zero-overhead checks PASSED."
fi

echo ""
echo "=== Test 31: First-class @Python (pypurs 3.12+) target (Go->Python->Rust mesh, Python entrypoint, idiomatic .py FFI, Bytes, par2, Resource, callStream, timeout/error, 0ms cutoff, dist) ==="
# 31c (always runs, even without pypurs): Zero overhead when unused + Browser -> @Python placement rejection
NO_PY_INSP="$("$BIN" inspect "$ROOT/examples/ffi-migration/step-3-polyglot-rust-go")"
if echo "$NO_PY_INSP" | grep -qi "python"; then
  echo "FAIL: Python appeared in inspect of a Go+Rust project!" >&2
  exit 1
fi

PY_BAD="$TMP_DIR/python-bad-placement"
mkdir -p "$PY_BAD/src"
cat > "$PY_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Octo (Browser, Python, call, runMain)

main :: Effect Unit
main = runMain @Browser do
  _ <- call @Python (pure 1)
  pure unit
EOF
set +e
PY_BAD_OUT="$("$BIN" inspect "$PY_BAD" --target browser 2>&1)"
PY_BAD_RC=$?
set -e
test "$PY_BAD_RC" -ne 0
echo "$PY_BAD_OUT" | grep -qE "OctoPlacementError|CanCall"
rm -rf "$PY_BAD"

HAVE_PY_TOOLCHAIN=0
if { [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/pypurs/pypurs/bin/pypurs" ]] || command -v pypurs >/dev/null 2>&1; }; then
  for pyc in python3 python3.14 python3.13 python3.12 /opt/homebrew/bin/python3.13 /opt/homebrew/bin/python3.12; do
    if command -v "$pyc" >/dev/null 2>&1 && "$pyc" -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)" 2>/dev/null; then
      HAVE_PY_TOOLCHAIN=1
      break
    fi
  done
fi

if [[ "$HAVE_PY_TOOLCHAIN" -eq 1 ]]; then
# 31a: Go -> Python -> Rust direct mesh with idiomatic .py FFI, Resource, par2, callStream, timeout/error, 0ms cutoff, and dist staging
PY_MESH="$TMP_DIR/python-mesh-proj"
mkdir -p "$PY_MESH/src"
cat > "$PY_MESH/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$PY_MESH/src/PyOps.purs" <<'EOF'
module PyOps (sha256Hex, pyVersion, meanScore, sleepMs) where

import Prelude
import Effect (Effect)
import Octo (Bytes)

foreign import sha256Hex :: Bytes -> String
foreign import pyVersion :: Effect String
foreign import meanScore :: Array Number -> Number
foreign import sleepMs :: Int -> Effect Unit
EOF

cat > "$PY_MESH/src/PyOps.py" <<'EOF'
from __future__ import annotations

import hashlib
import statistics
import sys
import time


def sha256Hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def pyVersion() -> str:
    v = sys.version_info
    return f"{v.major}.{v.minor}"


def meanScore(xs: list[float]) -> float:
    return float(statistics.fmean(xs)) if xs else 0.0


def sleepMs(ms: int) -> None:
    if ms > 0:
        time.sleep(ms / 1000.0)
EOF

cat > "$PY_MESH/src/RustCheck.purs" <<'EOF'
module RustCheck (xorChecksum) where

import Octo (Bytes)

foreign import xorChecksum :: Int -> Bytes -> Int
EOF

cat > "$PY_MESH/src/RustCheck.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
EOF

cat > "$PY_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V1"
EOF

cat > "$PY_MESH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import GoBanner as GoBanner
import Octo (Bytes, Go, On, Python, Resource, Rust, bytesFromUtf8, bytesLength, call, callAndForget, callStream, emit, liftEffect, par2, resource, runMain, use, withTimeout)
import Octo as Octo
import PyOps as PyOps
import RustCheck as RustCheck

data PyTask
  = Direct Int
  | Batch String (Array Number)

warmPyRes :: Resource Python (Ref.Ref Int)
warmPyRes = resource "py-warm-counter" (liftEffect (Ref.new 0))

runOnPython :: PyTask -> Bytes -> On Python { pyVer :: String, sha :: String, mean :: Number, rustSum :: Int, parSum :: Int, resHit :: Int }
runOnPython task payload = do
  pyVer <- liftEffect PyOps.pyVersion
  let sha = PyOps.sha256Hex payload
  ref <- use warmPyRes
  resHit <- liftEffect (Ref.modify (_ + 1) ref)
  let
    mean = case task of
      Direct _ -> 0.0
      Batch _ xs -> PyOps.meanScore xs
    mask = case task of
      Direct m -> m
      Batch _ xs -> Array.length xs + 7
  -- Direct Python -> Rust UDS call + concurrent par2
  rustSum <- call @Rust (pure (RustCheck.xorChecksum mask payload))
  Tuple a b <- par2
    (call @Rust (pure (RustCheck.xorChecksum 1 payload)))
    (call @Rust (pure (RustCheck.xorChecksum 2 payload)))
  pure { pyVer, sha, mean, rustSum, parSum: a + b, resHit }

main :: Effect Unit
main = runMain @Go do
  let payload = bytesFromUtf8 "hello-python-octopurs"
  r1 <- call @Python (runOnPython (Batch "scores" [ 1.5, 2.5, 5.0 ]) payload)
  r2 <- call @Python (runOnPython (Direct 10) payload)

  -- Credited stream from @Python to @Go
  streamAcc <- liftEffect (Ref.new ([] :: Array String))
  callStream @Python
    (\sink -> do
      emit sink { seq: 1, label: "py-a" }
      emit sink { seq: 2, label: "py-b" }
      emit sink { seq: 3, label: "py-c" }
    )
    (\row -> liftEffect (Ref.modify_ (\xs -> Array.snoc xs (show row.seq <> ":" <> row.label)) streamAcc))
  streamItems <- liftEffect (Ref.read streamAcc)

  -- Fire-and-forget into @Python
  callAndForget @Python (liftEffect (PyOps.sleepMs 1))

  -- Timeout + error propagation + recovery on @Python
  tRes <- Octo.catch
    (withTimeout 60 (call @Python do
      liftEffect (PyOps.sleepMs 300)
      pure "NO"))
    (\_ -> pure "TIMED_OUT")
  eRes <- Octo.catch
    (call @Python (Octo.throw "py-boom" :: On Python String))
    (\e -> pure e)
  afterOk <- call @Python (pure (bytesLength payload))

  liftEffect do
    when (r1.rustSum /= r2.rustSum) (Exn.throw "rustSum mismatch")
    when (r1.mean /= 3.0) (Exn.throw ("mean mismatch: " <> show r1.mean))
    when (r1.resHit /= 1 || r2.resHit /= 2) (Exn.throw "Resource counter mismatch")
    when (tRes /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> tRes))
    when (eRes /= "py-boom") (Exn.throw ("error failed: " <> eRes))
    when (afterOk /= 21) (Exn.throw ("afterOk failed: " <> show afterOk))
    log ("PY_MESH_OK[" <> GoBanner.banner <> "]: py=" <> r1.pyVer
      <> " sha=" <> r1.sha
      <> " mean=" <> show r1.mean
      <> " rustSum=" <> show r1.rustSum
      <> " parSum=" <> show r1.parSum
      <> " res=" <> show r1.resHit <> "," <> show r2.resHit
      <> " stream=" <> intercalate "|" streamItems
      <> " timeout=" <> tRes
      <> " err=" <> eRes
      <> " after=" <> show afterOk)
EOF

PY_RUN_DIR="$TMP_DIR/py-mesh-run"
PY_MESH_OUT="$(OCTO_RUN_DIR="$PY_RUN_DIR" "$BIN" run "$PY_MESH" --trace 2>"$TMP_DIR/py-mesh.err")"
echo "$PY_MESH_OUT"
echo "$PY_MESH_OUT" | grep -q "^PY_MESH_OK\[V1\]: py=3\.1[2-9] sha=.* mean=3\.0 rustSum=.* parSum=.* res=1,2 stream=1:py-a|2:py-b|3:py-c timeout=TIMED_OUT err=py-boom after=21$"
grep -q "\[ipc\] python -> rust#" "$TMP_DIR/py-mesh.err"
grep -q "\[ipc\] go -> python#" "$TMP_DIR/py-mesh.err"

# Verify 0ms early cutoff for Python and Rust when editing Go-only module
cat > "$PY_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V2"
EOF
PY_INC_OUT="$(OCTO_RUN_DIR="$PY_RUN_DIR" "$BIN" run "$PY_MESH" --no-trace 2>"$TMP_DIR/py-inc.err")"
echo "$PY_INC_OUT" | grep -q "^PY_MESH_OK\[V2\]:"
grep -q "slice cache hit: python (0ms)" "$TMP_DIR/py-inc.err"
grep -q "slice cache hit: rust (0ms)" "$TMP_DIR/py-inc.err"

# Verify --release --dist staging and `octopurs serve` with staged octo-python.py
"$BIN" build "$PY_MESH" --release --dist -q
test -f "$PY_MESH/.octopurs/dist/runtimes/octo-python.py"
PY_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/py-dist-run" "$BIN" serve "$PY_MESH/.octopurs/dist")"
echo "$PY_DIST_OUT" | grep -q "^PY_MESH_OK\[V2\]:"

# 31b: target = "python" entrypoint calling @Rust directly
PY_ENTRY="$TMP_DIR/python-entry-proj"
mkdir -p "$PY_ENTRY/src"
cp "$PY_MESH/src/RustCheck."* "$PY_ENTRY/src/"
cat > "$PY_ENTRY/octopurs.toml" <<'EOF'
entry = "Main"
target = "python"
trace = true
EOF
cat > "$PY_ENTRY/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Python, Rust, bytesFromUtf8, call, liftEffect, par2, runMain)
import RustCheck as RustCheck

main :: Effect Unit
main = runMain @Python do
  let buf = bytesFromUtf8 "python-calls-rust"
  Tuple s1 s2 <- par2
    (call @Rust (pure (RustCheck.xorChecksum 7 buf)))
    (call @Rust (pure (RustCheck.xorChecksum 42 buf)))
  liftEffect (log ("PY_ENTRY_OK: s1=" <> show s1 <> " s2=" <> show s2))
EOF
PY_ENTRY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/py-entry-run" "$BIN" run "$PY_ENTRY" --trace 2>"$TMP_DIR/py-entry.err")"
echo "$PY_ENTRY_OUT"
echo "$PY_ENTRY_OUT" | grep -q "^PY_ENTRY_OK: s1=[0-9]* s2=[0-9]*$"
grep -q "\[ipc\] python -> rust#" "$TMP_DIR/py-entry.err"

rm -rf "$PY_MESH" "$PY_RUN_DIR" "$TMP_DIR/py-dist-run" "$PY_ENTRY" "$TMP_DIR/py-entry-run"
echo "PASS: First-class @Python (pypurs 3.12+) target verified (Go->Python->Rust mesh, Python entrypoint, idiomatic .py FFI, Bytes, par2, Resource, callStream, timeout/error, 0ms cutoff, dist, zero overhead when unused, and OctoPlacementError)."
else
echo "SKIP (runtime): Python 3.12+ or pypurs not installed; compile-time @Python placement & zero-overhead checks PASSED."
fi

echo ""
echo "=== Test 32: Embeddable library mode (octopurs build --lib + globalThis.__OCTO_TRANSPORT__) ==="
LIB_PROJ="$TMP_DIR/embed-lib-proj"
mkdir -p "$LIB_PROJ/src" "$LIB_PROJ/host/src"
cat > "$LIB_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "rust"
mode = "library"
lib_name = "test_octo_embed"
EOF
cat > "$LIB_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, On, Server, StreamSink, call, callStream, catch, emit, liftEffect, runMain, throw)

data Mode = Fast | Precise

type Req = { label :: String, x :: Int, scale :: Number, flag :: Boolean, mode :: Mode }
type Resp = { summary :: String, total :: Number }

compute :: Req -> On Server Resp
compute req = do
  let mult = case req.mode of
        Fast -> 1.0
        Precise -> 2.5
  let bonus = if req.flag then 10 else 0
  if req.x < 0 then throw "negative input"
  else pure { summary: req.label <> ":" <> show (req.x + bonus), total: req.scale * mult }

streamTicks :: StreamSink String -> Int -> On Server Unit
streamTicks sink n = go 1
  where
  go i
    | i > n = pure unit
    | otherwise = do
        emit sink ("tick-" <> show i)
        go (i + 1)

main :: Effect Unit
main = runMain @Browser do
  r1 <- call @Server (compute { label: "cut", x: 5, scale: 4.0, flag: true, mode: Precise })
  liftEffect $ log ("EMBED_OK1=" <> r1.summary <> "|" <> show r1.total)
  errText <- catch
    (do
      _ <- call @Server (compute { label: "bad", x: -1, scale: 1.0, flag: false, mode: Fast })
      pure "UNEXPECTED_OK")
    (\msg -> pure ("EMBED_ERR=" <> msg))
  liftEffect $ log errText
  callStream @Server (\sink -> streamTicks sink 3) \chunk ->
    liftEffect $ log ("EMBED_CHUNK=" <> chunk)
  liftEffect $ log "EMBED_DONE"
EOF

PURUST_LIB_BIN=""
if [ -n "${OCTOPURS_BIN_DIR:-}" ] && [ -x "${OCTOPURS_BIN_DIR}/purust" ]; then
  PURUST_LIB_BIN="${OCTOPURS_BIN_DIR}/purust"
elif [ -x "${OCTOPURS_HTDOCS:-$ROOT/..}/purust/purust/bin/purust" ]; then
  PURUST_LIB_BIN="${OCTOPURS_HTDOCS:-$ROOT/..}/purust/purust/bin/purust"
fi

PURUST_LIB_HELP=""
if [ -n "$PURUST_LIB_BIN" ]; then
  PURUST_LIB_HELP="$("$PURUST_LIB_BIN" --help 2>&1 || true)"
fi
if [ -n "$PURUST_LIB_BIN" ] && printf '%s\n' "$PURUST_LIB_HELP" | grep -q -- "--lib"; then
"$BIN" build "$LIB_PROJ" --dev --lib
test -f "$LIB_PROJ/.octopurs/public/browser.bundle.mjs"
test -f "$LIB_PROJ/.octopurs/lib/rust/Cargo.toml"
test -f "$LIB_PROJ/.octopurs/lib/rust/src/lib.rs"
test -f "$LIB_PROJ/.octopurs/lib/rust/inner/src/lib.rs"
! test -f "$LIB_PROJ/.octopurs/lib/rust/inner/src/main.rs"
! grep -q "mimalloc" "$LIB_PROJ/.octopurs/lib/rust/inner/Cargo.toml"
! grep -q "global_allocator" "$LIB_PROJ/.octopurs/lib/rust/inner/src/lib.rs"

cat > "$LIB_PROJ/host/Cargo.toml" <<'EOF'
[package]
name = "octo_embed_host"
version = "0.1.0"
edition = "2021"

[dependencies]
test_octo_embed = { path = "../.octopurs/lib/rust" }
EOF
cat > "$LIB_PROJ/host/src/main.rs" <<'EOF'
use std::io::{Read, Write};
use std::sync::{Arc, Mutex};

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.get(1).map(|s| s.as_str()) == Some("--test-threads") {
        test_octo_embed::octo_init();
        assert_eq!(test_octo_embed::OCTO_SCHEMA_HASH.len(), 64);
        let handles: Vec<_> = (0..4)
            .map(|i| {
                std::thread::spawn(move || {
                    let res = test_octo_embed::octo_dispatch_with_stack(4 * 1024 * 1024, 999 + i, vec![]);
                    assert!(res.is_err());
                    assert!(res.unwrap_err().contains("unknown endpoint opId"));
                })
            })
            .collect();
        for h in handles {
            h.join().unwrap();
        }
        println!("EMBED_THREADS_OK");
        return;
    }

    let mode = args.get(1).map(|s| s.as_str()).unwrap_or("unary");
    let op_id: i32 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(0);
    let mut payload = Vec::new();
    std::io::stdin().read_to_end(&mut payload).unwrap();

    if mode == "stream" {
        let chunks: Arc<Mutex<Vec<Vec<u8>>>> = Arc::new(Mutex::new(Vec::new()));
        let chunks_c = Arc::clone(&chunks);
        match test_octo_embed::octo_dispatch_stream(op_id, payload, move |c| {
            chunks_c.lock().unwrap().push(c);
        }) {
            Ok(()) => {
                let mut out = std::io::stdout().lock();
                out.write_all(&[0u8]).unwrap();
                for c in chunks.lock().unwrap().iter() {
                    out.write_all(&(c.len() as u32).to_le_bytes()).unwrap();
                    out.write_all(c).unwrap();
                }
            }
            Err(e) => {
                let mut out = std::io::stdout().lock();
                out.write_all(&[1u8]).unwrap();
                out.write_all(e.as_bytes()).unwrap();
            }
        }
    } else {
        match test_octo_embed::octo_dispatch(op_id, payload) {
            Ok(bytes) => {
                let mut out = std::io::stdout().lock();
                out.write_all(&[0u8]).unwrap();
                out.write_all(&bytes).unwrap();
            }
            Err(e) => {
                let mut out = std::io::stdout().lock();
                out.write_all(&[1u8]).unwrap();
                out.write_all(e.as_bytes()).unwrap();
            }
        }
    }
}
EOF

cargo build --quiet --manifest-path "$LIB_PROJ/host/Cargo.toml"
"$LIB_PROJ/host/target/debug/octo_embed_host" --test-threads | grep -q "^EMBED_THREADS_OK$"

EMBED_OUT="$(OCTO_TEST_HOST_BIN="$LIB_PROJ/host/target/debug/octo_embed_host" OCTO_TEST_BUNDLE="$LIB_PROJ/.octopurs/public/browser.bundle.mjs" node --input-type=module <<'EOF'
import { spawnSync } from "node:child_process";
const hostBin = process.env.OCTO_TEST_HOST_BIN;
const bundlePath = process.env.OCTO_TEST_BUNDLE;
globalThis.__OCTO_TRANSPORT__ = {
  async call(opId, payloadBytes) {
    const r = spawnSync(hostBin, ["unary", String(opId)], { input: Buffer.from(payloadBytes) });
    if (r.status !== 0) throw new Error(r.stderr.toString());
    const buf = r.stdout;
    if (buf[0] !== 0) throw new Error(buf.subarray(1).toString("utf8"));
    return new Uint8Array(buf.subarray(1));
  },
  async callStream(opId, payloadBytes, onChunk) {
    const r = spawnSync(hostBin, ["stream", String(opId)], { input: Buffer.from(payloadBytes) });
    if (r.status !== 0) throw new Error(r.stderr.toString());
    const buf = r.stdout;
    if (buf[0] !== 0) throw new Error(buf.subarray(1).toString("utf8"));
    let pos = 1;
    while (pos + 4 <= buf.length) {
      const len = buf.readUInt32LE(pos);
      pos += 4;
      onChunk(new Uint8Array(buf.subarray(pos, pos + len)));
      pos += len;
    }
  },
};
await import(bundlePath);
EOF
)"
echo "$EMBED_OUT"
echo "$EMBED_OUT" | grep -q "^EMBED_OK1=cut:15|10.0$"
echo "$EMBED_OUT" | grep -q "^EMBED_ERR=negative input$"
echo "$EMBED_OUT" | grep -q "^EMBED_CHUNK=tick-1$"
echo "$EMBED_OUT" | grep -q "^EMBED_CHUNK=tick-2$"
echo "$EMBED_OUT" | grep -q "^EMBED_CHUNK=tick-3$"
echo "$EMBED_OUT" | grep -q "^EMBED_DONE$"

# If the Windows MSVC rust-std target is installed, also verify cross-target Windows compilation.
if command -v rustup >/dev/null 2>&1 && rustup target list --installed 2>/dev/null | grep -q "^x86_64-pc-windows-msvc$"; then
  cargo check --quiet --target x86_64-pc-windows-msvc --manifest-path "$LIB_PROJ/.octopurs/lib/rust/Cargo.toml"
  echo "PASS: x86_64-pc-windows-msvc cross-check succeeded."
fi

rm -rf "$LIB_PROJ"
echo "PASS: Embeddable --lib mode + pluggable __OCTO_TRANSPORT__ verified."

echo ""
echo "=== Test 32b: Declarative --lib config (lib_out, lib_stack_mb, browser_out, browser_static, pub mod ops, octo_verify_schema) + octopurs dev --lib watch ==="
DEVLIB_WS="$TMP_DIR/devlib-ws"
mkdir -p "$DEVLIB_WS/app/src" "$DEVLIB_WS/app/static" "$DEVLIB_WS/shared" "$DEVLIB_WS/host/src"
cat > "$DEVLIB_WS/app/static/style.css" <<'EOF'
body { color: #111; }
EOF
cat > "$DEVLIB_WS/shared/Shared.purs" <<'EOF'
module Shared where

import Prelude

tag :: String
tag = "DEVLIB_V1"

combine :: Int -> String
combine n = tag <> ":" <> show (n * 3)
EOF
cat > "$DEVLIB_WS/app/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "rust"
mode = "library"
lib_name = "devlib_backend"
lib_out = "gen/backend"
lib_stack_mb = 16
browser_out = "gen/frontend/app.mjs"
browser_static = "static/style.css"
extra_sources = "../shared/**/*.purs"
EOF
cat > "$DEVLIB_WS/app/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, On, Server, StreamSink, call, callStream, emit, liftEffect, runMain)
import Shared as Shared

type CompactDto = { a :: Int, b :: Int, c :: Int, d :: Int, e :: Int }

compute :: Int -> On Server String
compute n = pure (Shared.combine n)

sumDto :: CompactDto -> On Server Int
sumDto dto = pure (dto.a + dto.b + dto.c + dto.d + dto.e)

streamTag :: StreamSink String -> On Server Unit
streamTag sink = emit sink Shared.tag

main :: Effect Unit
main = runMain @Browser do
  out <- call @Server (compute 7)
  let dto = { a: 1, b: 2, c: 3, d: 4, e: 5 }
  tot <- call @Server (sumDto dto)
  liftEffect $ log ("DEVLIB_RES=" <> out <> "|DTO=" <> show tot <> "|CLIENT=" <> Shared.tag)
  callStream @Server streamTag \chunk ->
    liftEffect $ log ("DEVLIB_STREAM=" <> chunk)
EOF

# Verify inspect prints named endpoints and produces ZERO false-positive [OctoPerfHint] on compact 5-field DTO
DEVLIB_INSPECT="$("$BIN" inspect "$DEVLIB_WS/app")"
echo "$DEVLIB_INSPECT" | grep -q "compute"
echo "$DEVLIB_INSPECT" | grep -q "sumDto"
echo "$DEVLIB_INSPECT" | grep -q "streamTag"
if echo "$DEVLIB_INSPECT" | grep -q "\[OctoPerfHint\]"; then
  echo "FAIL: unexpected [OctoPerfHint] false positive on compact 5-field RPC DTO"
  echo "$DEVLIB_INSPECT"
  exit 1
fi

# Build purely from octopurs.toml (zero --lib / --out / --browser-out CLI flags)
"$BIN" build "$DEVLIB_WS/app" --dev
test -f "$DEVLIB_WS/app/gen/backend/Cargo.toml"
test -f "$DEVLIB_WS/app/gen/backend/src/lib.rs"
test -f "$DEVLIB_WS/app/gen/backend/inner/src/lib.rs"
test -f "$DEVLIB_WS/app/gen/frontend/app.mjs"
test -f "$DEVLIB_WS/app/gen/frontend/style.css"
grep -q "color: #111" "$DEVLIB_WS/app/gen/frontend/style.css"
grep -q "pub const OCTO_DEFAULT_STACK_BYTES: usize = 16 \* 1024 \* 1024;" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "octo_dispatch_with_stack(OCTO_DEFAULT_STACK_BYTES" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "purust_run_with_stack(OCTO_DEFAULT_STACK_BYTES" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub mod ops {" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub const COMPUTE: i32 =" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub const SUM_DTO: i32 =" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub const STREAM_TAG: i32 =" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub const OCTO_ENDPOINTS: &\[(i32, &str)\]" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "pub fn octo_verify_schema(" "$DEVLIB_WS/app/gen/backend/src/lib.rs"
grep -q "globalThis.__OCTO_SCHEMA_HASH =" "$DEVLIB_WS/app/gen/frontend/app.mjs"
grep -q "DEVLIB_V1" "$DEVLIB_WS/app/gen/frontend/app.mjs"

# Verify generated 16 MiB stack facade, pub mod ops, and octo_verify_schema compile & run cleanly
cat > "$DEVLIB_WS/host/Cargo.toml" <<'EOF'
[package]
name = "devlib_host"
version = "0.1.0"
edition = "2021"

[dependencies]
devlib_backend = { path = "../app/gen/backend" }
EOF
cat > "$DEVLIB_WS/host/src/main.rs" <<'EOF'
use std::io::{Read, Write};
use std::sync::{Arc, Mutex};

fn main() {
    assert_eq!(devlib_backend::OCTO_DEFAULT_STACK_BYTES, 16 * 1024 * 1024);
    assert!(devlib_backend::ops::COMPUTE >= 1);
    assert!(devlib_backend::ops::SUM_DTO >= 1);
    assert!(devlib_backend::ops::STREAM_TAG >= 1);
    assert_eq!(devlib_backend::OCTO_ENDPOINTS.len(), 3);
    assert!(devlib_backend::octo_verify_schema(devlib_backend::OCTO_SCHEMA_HASH).is_ok());
    let mismatch = devlib_backend::octo_verify_schema("0000bad").unwrap_err();
    assert!(mismatch.contains("schema hash mismatch"));

    let args: Vec<String> = std::env::args().collect();
    let mode = args.get(1).map(|s| s.as_str()).unwrap_or("unary");
    let op_id: i32 = args.get(2).and_then(|s| s.parse().ok()).unwrap_or(0);
    if let Some(client_hash) = args.get(3) {
        devlib_backend::octo_verify_schema(client_hash).expect("schema hash must match");
    }
    let mut payload = Vec::new();
    std::io::stdin().read_to_end(&mut payload).unwrap();
    if mode == "stream" {
        let chunks: Arc<Mutex<Vec<Vec<u8>>>> = Arc::new(Mutex::new(Vec::new()));
        let chunks_c = Arc::clone(&chunks);
        devlib_backend::octo_dispatch_stream(op_id, payload, move |c| {
            chunks_c.lock().unwrap().push(c);
        }).unwrap();
        let mut out = std::io::stdout().lock();
        out.write_all(&[0u8]).unwrap();
        for c in chunks.lock().unwrap().iter() {
            out.write_all(&(c.len() as u32).to_le_bytes()).unwrap();
            out.write_all(c).unwrap();
        }
    } else {
        let bytes = devlib_backend::octo_dispatch(op_id, payload).unwrap();
        let mut out = std::io::stdout().lock();
        out.write_all(&[0u8]).unwrap();
        out.write_all(&bytes).unwrap();
    }
}
EOF
cargo build --quiet --manifest-path "$DEVLIB_WS/host/Cargo.toml"
DEVLIB_RUN_OUT="$(OCTO_TEST_HOST_BIN="$DEVLIB_WS/host/target/debug/devlib_host" OCTO_TEST_BUNDLE="$DEVLIB_WS/app/gen/frontend/app.mjs" node --input-type=module <<'EOF'
import { spawnSync } from "node:child_process";
const hostBin = process.env.OCTO_TEST_HOST_BIN;
const bundlePath = process.env.OCTO_TEST_BUNDLE;
globalThis.__OCTO_TRANSPORT__ = {
  async call(opId, payloadBytes, meta) {
    if (!meta || typeof meta.schemaHash !== "string" || meta.schemaHash.length !== 64) {
      throw new Error("missing meta.schemaHash in __OCTO_TRANSPORT__.call");
    }
    const r = spawnSync(hostBin, ["unary", String(opId), meta.schemaHash], { input: Buffer.from(payloadBytes) });
    if (r.status !== 0) throw new Error(r.stderr.toString());
    return new Uint8Array(r.stdout.subarray(1));
  },
  async callStream(opId, payloadBytes, onChunk, meta) {
    if (!meta || typeof meta.schemaHash !== "string" || meta.schemaHash.length !== 64) {
      throw new Error("missing meta.schemaHash in __OCTO_TRANSPORT__.callStream");
    }
    const r = spawnSync(hostBin, ["stream", String(opId), meta.schemaHash], { input: Buffer.from(payloadBytes) });
    if (r.status !== 0) throw new Error(r.stderr.toString());
    const buf = r.stdout;
    let pos = 1;
    while (pos + 4 <= buf.length) {
      const len = buf.readUInt32LE(pos);
      pos += 4;
      onChunk(new Uint8Array(buf.subarray(pos, pos + len)));
      pos += len;
    }
  },
};
await import(bundlePath);
EOF
)"
echo "$DEVLIB_RUN_OUT"
echo "$DEVLIB_RUN_OUT" | grep -q "^DEVLIB_RES=DEVLIB_V1:21|DTO=15|CLIENT=DEVLIB_V1$"
echo "$DEVLIB_RUN_OUT" | grep -q "^DEVLIB_STREAM=DEVLIB_V1$"

# Verify `octopurs dev` in library mode watches extra_sources outside projectDir
# and excludes generated outputs inside projectDir (no self-rebuild loop)
DEVLIB_LOG="$TMP_DIR/devlib-watch.log"
"$BIN" dev "$DEVLIB_WS/app" --no-daemon >"$DEVLIB_LOG" 2>&1 &
DEVLIB_PID=$!
EXTRA_PIDS+=("$DEVLIB_PID")

DEVLIB_READY=0
for _ in $(seq 1 120); do
  if grep -q "\[octopurs dev --lib\] ready in" "$DEVLIB_LOG" 2>/dev/null; then
    DEVLIB_READY=1
    break
  fi
  if ! kill -0 "$DEVLIB_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if [ "$DEVLIB_READY" -ne 1 ]; then
  echo "FAIL: octopurs dev --lib did not become ready"
  cat "$DEVLIB_LOG"
  exit 1
fi

sleep 0.4
cat > "$DEVLIB_WS/shared/Shared.purs" <<'EOF'
module Shared where

import Prelude

tag :: String
tag = "DEVLIB_V2"

combine :: Int -> String
combine n = tag <> ":" <> show (n * 3)
EOF

DEVLIB_REBUILT=0
for _ in $(seq 1 120); do
  if grep -q "\[octopurs dev --lib\] rebuilt in" "$DEVLIB_LOG" 2>/dev/null; then
    DEVLIB_REBUILT=1
    break
  fi
  if ! kill -0 "$DEVLIB_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if [ "$DEVLIB_REBUILT" -ne 1 ]; then
  echo "FAIL: octopurs dev --lib did not rebuild after editing extra_sources file"
  cat "$DEVLIB_LOG"
  exit 1
fi
grep -q "DEVLIB_V2" "$DEVLIB_WS/app/gen/frontend/app.mjs"

# Wait 1.1s and verify editing a browser_static file hot-syncs WITHOUT touching Rust lib.rs mtime
sleep 1.1
RUST_LIB_MTIME_BEFORE="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$DEVLIB_WS/app/gen/backend/src/lib.rs")"
cat > "$DEVLIB_WS/app/static/style.css" <<'EOF'
body { color: #222; }
EOF

STATIC_REBUILT=0
for _ in $(seq 1 120); do
  if grep -q "color: #222" "$DEVLIB_WS/app/gen/frontend/style.css" 2>/dev/null; then
    STATIC_REBUILT=1
    break
  fi
  if ! kill -0 "$DEVLIB_PID" 2>/dev/null; then
    break
  fi
  sleep 0.25
done
if [ "$STATIC_REBUILT" -ne 1 ]; then
  echo "FAIL: octopurs dev --lib did not sync browser_static file after edit"
  cat "$DEVLIB_LOG"
  exit 1
fi
RUST_LIB_MTIME_AFTER="$(python3 -c 'import os,sys; print(os.stat(sys.argv[1]).st_mtime_ns)' "$DEVLIB_WS/app/gen/backend/src/lib.rs")"
if [ "$RUST_LIB_MTIME_BEFORE" != "$RUST_LIB_MTIME_AFTER" ]; then
  echo "FAIL: browser_static edit touched Rust lib.rs mtime ($RUST_LIB_MTIME_BEFORE -> $RUST_LIB_MTIME_AFTER)"
  cat "$DEVLIB_LOG"
  exit 1
fi

# Wait 1s and verify generated outputs inside projectDir do NOT trigger a self-rebuild loop
sleep 1.0
REBUILD_COUNT="$(grep -c "\[octopurs dev --lib\] rebuilt in" "$DEVLIB_LOG" || true)"
if [ "$REBUILD_COUNT" -ne 2 ]; then
  echo "FAIL: expected exactly 2 rebuilds in octopurs dev --lib (got $REBUILD_COUNT)"
  cat "$DEVLIB_LOG"
  exit 1
fi

kill -TERM "$DEVLIB_PID" 2>/dev/null || true
DEVLIB_RC=0
wait "$DEVLIB_PID" || DEVLIB_RC=$?
if [ "$DEVLIB_RC" -ne 0 ]; then
  echo "FAIL: octopurs dev --lib exited with code $DEVLIB_RC on SIGTERM"
  cat "$DEVLIB_LOG"
  exit 1
fi
rm -rf "$DEVLIB_WS"
echo "PASS: Declarative --lib config (lib_out, lib_stack_mb, browser_out, browser_static, pub mod ops, octo_verify_schema) + octopurs dev --lib watch verified."
else
  if "$BIN" build "$LIB_PROJ" --dev --lib >"$TMP_DIR/lib-cap.out" 2>"$TMP_DIR/lib-cap.err"; then
    echo "FAIL: expected octopurs build --lib to reject purust without --lib support"
    exit 1
  fi
  grep -q "missing --lib flag" "$TMP_DIR/lib-cap.err"
  rm -rf "$LIB_PROJ"
  echo "SKIP (purust --lib): installed purust does not support --lib yet; capability guard check PASSED."
fi

echo ""
echo "=== Test 32c: Native octopurs fetch (spago.lock without purs/spago) ==="
FETCH_WS="$TMP_DIR/fetch-ws"
mkdir -p "$FETCH_WS/.spago/p/type-equality-4.0.1/src"
cat > "$FETCH_WS/spago.lock" <<'EOF'
{
  "packages": {
    "type-equality": {
      "type": "registry",
      "version": "4.0.1"
    }
  }
}
EOF
FETCH_CACHED_OUT="$(PATH="/usr/bin:/bin" "$BIN" fetch "$FETCH_WS")"
echo "$FETCH_CACHED_OUT" | grep -q "1 package(s) already cached"
rm -rf "$FETCH_WS/.spago"
if curl -fsSL --max-time 5 -o /dev/null https://packages.registry.purescript.org/type-equality/4.0.1.tar.gz 2>/dev/null; then
  FETCH_LIVE_OUT="$(PATH="/usr/bin:/bin" "$BIN" fetch "$FETCH_WS")"
  echo "$FETCH_LIVE_OUT" | grep -q "downloaded 1 package(s)"
  test -f "$FETCH_WS/.spago/p/type-equality-4.0.1/src/Type/Equality.purs"
  echo "PASS: octopurs fetch downloaded PureScript registry package with zero purs/spago/npm."
else
  echo "PASS: octopurs fetch cache path verified (offline environment, skipped live registry download)."
fi
rm -rf "$FETCH_WS"

echo ""
echo "=== Test 33: Transparent zero-copy auto-SHM for large Bytes (> 64 KiB) ==="
AUTOSHM_PROJ="$TMP_DIR/autoshm-proj"
mkdir -p "$AUTOSHM_PROJ/src"
HAS_PY_SHM=0
for pyc in "${OCTO_PYTHON:-}" python3.13 python3.12 /opt/homebrew/bin/python3 python3; do
  if [ -n "$pyc" ] && command -v "$pyc" >/dev/null 2>&1 && "$pyc" -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)" 2>/dev/null; then
    if [ -x "${OCTOPURS_HTDOCS:-$ROOT/..}/pypurs/pypurs/bin/pypurs" ]; then
      HAS_PY_SHM=1
      break
    fi
  fi
done
cat > "$AUTOSHM_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.purs" <<'EOF'
module BufOps where

import Octo (Bytes)

foreign import makePattern :: Int -> Int -> Bytes
foreign import checksumGo :: Bytes -> Int
foreign import xorRust :: Int -> Bytes -> Bytes
foreign import xorJs :: Int -> Bytes -> Bytes
foreign import xorPhp :: Int -> Bytes -> Bytes
foreign import xorPy :: Int -> Bytes -> Bytes
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.go" <<'EOF'
package bufops

func MakePattern(n int64, seed int64) []byte {
	b := make([]byte, int(n))
	s := byte(seed & 0xff)
	for i := range b {
		b[i] = byte((i*31 + int(s)) & 0xff)
	}
	return b
}

func ChecksumGo(b []byte) int64 {
	var acc uint32 = 2166136261
	for _, x := range b {
		acc ^= uint32(x)
		acc *= 16777619
	}
	return int64(int32(acc))
}
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn xorRust(mask: i64, data: &[u8]) -> Vec<u8> {
    let m = (mask & 0xff) as u8;
    data.iter().map(|&b| b ^ m).collect()
}
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.js" <<'EOF'
export const xorJs = (mask) => (data) => {
  const m = mask & 0xff;
  const out = Buffer.allocUnsafe(data.length);
  for (let i = 0; i < data.length; i++) out[i] = data[i] ^ m;
  return out;
};
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.php" <<'EOF'
<?php
declare(strict_types=1);
function xorPhp(int $mask, string $data): string {
    return $data ^ \str_repeat(\chr($mask & 0xff), \strlen($data));
}
EOF
cat > "$AUTOSHM_PROJ/src/BufOps.py" <<'EOF'
# pypurs: raw
def xorPy(mask):
    m = int(mask) & 0xFF
    def _g(data):
        return bytes(b ^ m for b in data)
    return _g
EOF

if [ "$HAS_PY_SHM" -eq 1 ]; then
cat > "$AUTOSHM_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Bytes, Go, JS, PHP, Python, Rust, bytesLength, call, liftEffect, runMain)
import BufOps (checksumGo, makePattern, xorJs, xorPhp, xorPy, xorRust)

data Envelope = Envelope String (Maybe Bytes)

main :: Effect Unit
main = runMain @Go do
  let big1m = makePattern 1048576 17
  let origSum = checksumGo big1m
  r1 <- call @Rust (pure { tag: "rs", env: Envelope "ok" (Just (xorRust 90 big1m)) })
  r2 <- call @Python do
    let inner = case r1.env of
          Envelope _ (Just b) -> b
          _ -> big1m
    pure (xorPy 90 inner)
  r3 <- call @JS (pure (xorJs 90 r2))
  r4 <- call @PHP (pure (xorPhp 90 r3))
  let finalSum = checksumGo r4
  liftEffect $ log ("AUTOSHM_1M len=" <> show (bytesLength r4) <> " orig=" <> show origSum <> " final=" <> show finalSum <> " match=" <> show (origSum == finalSum))
EOF
else
cat > "$AUTOSHM_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Maybe (Maybe(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Bytes, Go, JS, PHP, Rust, bytesLength, call, liftEffect, runMain)
import BufOps (checksumGo, makePattern, xorJs, xorPhp, xorRust)

data Envelope = Envelope String (Maybe Bytes)

main :: Effect Unit
main = runMain @Go do
  let big1m = makePattern 1048576 17
  let origSum = checksumGo big1m
  r1 <- call @Rust (pure { tag: "rs", env: Envelope "ok" (Just (xorRust 90 big1m)) })
  r2 <- call @JS do
    let inner = case r1.env of
          Envelope _ (Just b) -> b
          _ -> big1m
    pure (xorJs 90 inner)
  r3 <- call @PHP (pure (xorPhp 90 r2))
  r4 <- call @Rust (pure (xorRust 90 r3))
  let finalSum = checksumGo r4
  liftEffect $ log ("AUTOSHM_1M len=" <> show (bytesLength r4) <> " orig=" <> show origSum <> " final=" <> show finalSum <> " match=" <> show (origSum == finalSum))
EOF
fi

"$BIN" build "$AUTOSHM_PROJ" --dev
AUTOSHM_RUN="$TMP_DIR/autoshm-run"
mkdir -p "$AUTOSHM_RUN"
AUTOSHM_OUT="$(OCTO_RUN_DIR="$AUTOSHM_RUN" OCTO_TRACE=1 "$BIN" serve "$AUTOSHM_PROJ" 2>"$TMP_DIR/autoshm.err")"
echo "$AUTOSHM_OUT"
echo "$AUTOSHM_OUT" | grep -q "^AUTOSHM_1M len=1048576 .* match=true$"
grep -q "\[auto-shm=1048576B\]" "$TMP_DIR/autoshm.err"
# Verify wire payload was tiny (< 256B, not 1 MiB!)
grep "\[auto-shm=1048576B\]" "$TMP_DIR/autoshm.err" | head -n 1 | grep -qE "in=[0-9]{2,3}B out=[0-9]{2,3}B"
# Verify 0 leaked octo-abuf-*.shm files
LEAKED_ABUF="$(find "$AUTOSHM_RUN" -name 'octo-abuf-*.shm' 2>/dev/null | wc -l | tr -d ' ')"
test "$LEAKED_ABUF" -eq 0

# Verify OCTO_SHM_AUTO_BYTES=0 disables auto-SHM cleanly and sends full 1 MiB inline
AUTOSHM_OFF_OUT="$(OCTO_RUN_DIR="$AUTOSHM_RUN" OCTO_SHM_AUTO_BYTES=0 OCTO_TRACE=1 "$BIN" serve "$AUTOSHM_PROJ" 2>"$TMP_DIR/autoshm-off.err")"
echo "$AUTOSHM_OFF_OUT" | grep -q "^AUTOSHM_1M len=1048576 .* match=true$"
! grep -q "\[auto-shm=" "$TMP_DIR/autoshm-off.err"
grep -q "in=1048580B" "$TMP_DIR/autoshm-off.err"

# Verify Browser HTTP gateway keeps HTTP replies strictly inline while using auto-SHM internally (Go -> Rust)
AUTOSHM_HTTP="$TMP_DIR/autoshm-http"
mkdir -p "$AUTOSHM_HTTP/src"
cat > "$AUTOSHM_HTTP/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "go"
trace = true
EOF
cat > "$AUTOSHM_HTTP/src/BufOps.purs" <<'EOF'
module BufOps where
import Octo (Bytes)
foreign import makeBufRust :: Int -> Bytes
EOF
cat > "$AUTOSHM_HTTP/src/BufOps.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn makeBufRust(n: i64) -> Vec<u8> {
    (0..n as usize).map(|i| ((i * 7 + 3) & 0xff) as u8).collect()
}
EOF
cat > "$AUTOSHM_HTTP/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, Rust, Server, bytesLength, call, liftEffect, runMain)
import BufOps (makeBufRust)

main :: Effect Unit
main = runMain @Browser do
  buf <- call @Server do
    call @Rust (pure (makeBufRust 131072))
  liftEffect $ log ("BROWSER_INLINE_LEN=" <> show (bytesLength buf))
EOF

"$BIN" build "$AUTOSHM_HTTP" --dev
ASH_PORT=19533
ASH_RUN="$TMP_DIR/autoshm-http-run"
mkdir -p "$ASH_RUN"
OCTO_RUN_DIR="$ASH_RUN" OCTO_HTTP_ADDR="127.0.0.1:${ASH_PORT}" OCTO_TRACE=1 \
  "$BIN" serve "$AUTOSHM_HTTP" >"$TMP_DIR/ash-gw.out" 2>"$TMP_DIR/ash-gw.err" &
ASH_PID=$!
for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:${ASH_PORT}/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.1
done
ASH_BR_OUT="$(node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${ASH_PORT}';
await import('${AUTOSHM_HTTP}/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 300));
")"
kill "$ASH_PID" 2>/dev/null || true
wait "$ASH_PID" 2>/dev/null || true
echo "$ASH_BR_OUT"
echo "$ASH_BR_OUT" | grep -q "^BROWSER_INLINE_LEN=131072$"
# Internal Go -> Rust reply used tiny auto-SHM wire token (~60B), while Browser decoded full inline 131072B!
grep -qE "\[ipc\] go -> rust#1 .* out=[0-9]{2,3}B" "$TMP_DIR/ash-gw.err"
LEAKED_ASH="$(find "$ASH_RUN" -name 'octo-abuf-*.shm' 2>/dev/null | wc -l | tr -d ' ')"
test "$LEAKED_ASH" -eq 0

rm -rf "$AUTOSHM_PROJ" "$AUTOSHM_RUN" "$AUTOSHM_HTTP" "$ASH_RUN"
echo "PASS: Transparent auto-SHM for large Bytes (> 64 KiB) verified across all server runtimes, OCTO_SHM_AUTO_BYTES=0 fallback, 0 leaked files, and inline Browser HTTP replies."

echo ""
echo "=== Test 34: Backend --daemon integration & corefn.pack v1 binary IR ==="
DAEMON_PROJ="$TMP_DIR/daemon-pack-proj"
mkdir -p "$DAEMON_PROJ/src"
cat > "$DAEMON_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
corefn_pack = true
EOF
cat > "$DAEMON_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, PHP, Rust, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Go do
  a <- call @Rust (pure (20 + 1))
  b <- call @JS (pure (a * 2))
  c <- call @PHP (pure ("v1:" <> show b))
  liftEffect $ log ("DAEMON_PACK=" <> c)
EOF

DAEMON_SOCK_DIR="$TMP_DIR/bd"
mkdir -p "$DAEMON_SOCK_DIR"

# 1. Cold build with --daemon + corefn_pack = true
OCTO_BACKEND_DAEMON_DIR="$DAEMON_SOCK_DIR" "$BIN" build "$DAEMON_PROJ" --dev --daemon
# Verify corefn.pack v1 ("CFPK") was emitted for every active target
for t in go rust js php; do
  PACK_F="$DAEMON_PROJ/.octopurs/corefn/$t/corefn.pack"
  test -f "$PACK_F"
  head -c 4 "$PACK_F" | grep -q "^CFPK$"
done
# Verify pack-check lossless round-trip JSON parity across all 4 slices
PACK_CHK_OUT="$("$BIN" pack-check "$DAEMON_PROJ")"
echo "$PACK_CHK_OUT"
echo "$PACK_CHK_OUT" | grep -q "\[pack-check\] go: OK"
echo "$PACK_CHK_OUT" | grep -q "\[pack-check\] rust: OK"
echo "$PACK_CHK_OUT" | grep -q "\[pack-check\] js: OK"
echo "$PACK_CHK_OUT" | grep -q "\[pack-check\] php: OK"

# 2. Run built artifacts
D_OUT1="$(OCTO_RUN_DIR="$TMP_DIR/d-run1" "$BIN" serve "$DAEMON_PROJ")"
echo "$D_OUT1" | grep -q "^DAEMON_PACK=v1:42$"

# 3. Check daemon status (at least one backend daemon running if supported) and do a warm dirty rebuild via --daemon
D_STAT="$(OCTO_BACKEND_DAEMON_DIR="$DAEMON_SOCK_DIR" "$BIN" daemon status "$DAEMON_PROJ")"
echo "$D_STAT"
sed -i.bak 's/"v1:"/"v2:"/' "$DAEMON_PROJ/src/Main.purs" && rm -f "$DAEMON_PROJ/src/Main.purs.bak"
OCTO_BACKEND_DAEMON_DIR="$DAEMON_SOCK_DIR" "$BIN" build "$DAEMON_PROJ" --dev --daemon
D_OUT2="$(OCTO_RUN_DIR="$TMP_DIR/d-run2" "$BIN" serve "$DAEMON_PROJ")"
echo "$D_OUT2" | grep -q "^DAEMON_PACK=v2:42$"

# 4. Stop all backend daemons cleanly and confirm zero running sockets left
D_STOP="$(OCTO_BACKEND_DAEMON_DIR="$DAEMON_SOCK_DIR" "$BIN" daemon stop "$DAEMON_PROJ")"
echo "$D_STOP"
D_STAT2="$(OCTO_BACKEND_DAEMON_DIR="$DAEMON_SOCK_DIR" "$BIN" daemon status "$DAEMON_PROJ")"
! echo "$D_STAT2" | grep -q "running"

rm -rf "$DAEMON_PROJ" "$DAEMON_SOCK_DIR" "$TMP_DIR/d-run1" "$TMP_DIR/d-run2"
echo "PASS: Backend --daemon integration, daemon status/stop lifecycle, and lossless corefn.pack v1 (CFPK) binary IR verified."

echo ""
echo "=== Test 35: End-to-end W3C traceparent, complete /metrics, and Python/JS worker pool recycling ==="
OBS_PROJ="$TMP_DIR/obs-recycle-proj"
mkdir -p "$OBS_PROJ/src"
HAS_PY_OBS=0
for pyc in "${OCTO_PYTHON:-}" python3.13 python3.12 /opt/homebrew/bin/python3 python3; do
  if [ -n "$pyc" ] && command -v "$pyc" >/dev/null 2>&1 && "$pyc" -c "import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)" 2>/dev/null; then
    if [ -x "${OCTOPURS_HTDOCS:-$ROOT/..}/pypurs/pypurs/bin/pypurs" ]; then
      HAS_PY_OBS=1
      break
    fi
  fi
done

cat > "$OBS_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "browser"
server = "go"
trace = true
js_pool_size = 2
js_max_requests = 3
python_pool_size = 2
python_max_requests = 3
EOF

cat > "$OBS_PROJ/src/PidFfi.purs" <<'EOF'
module PidFfi where
import Effect (Effect)
foreign import jsPid :: Effect Int
foreign import pyPid :: Effect Int
foreign import phpPid :: Effect Int
EOF
cat > "$OBS_PROJ/src/PidFfi.js" <<'EOF'
export const jsPid = () => process.pid;
EOF
cat > "$OBS_PROJ/src/PidFfi.py" <<'EOF'
# pypurs: raw
import os
def jsPid():
    return os.getpid()
def pyPid():
    return os.getpid()
def phpPid():
    return os.getpid()
EOF
cat > "$OBS_PROJ/src/PidFfi.php" <<'EOF'
<?php
declare(strict_types=1);
function phpPid(): int { return \getmypid() ?: 0; }
EOF

if [ "$HAS_PY_OBS" -eq 1 ]; then
cat > "$OBS_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, JS, PHP, Python, Rust, Server, call, getHttpContext, liftEffect, runMain)
import PidFfi (jsPid, pyPid)

main :: Effect Unit
main = runMain @Browser do
  res <- call @Server do
    goCtx <- getHttpContext
    phpRes <- call @PHP do
      phpCtx <- getHttpContext
      pyRes <- call @Python do
        pyCtx <- getHttpContext
        ppid <- liftEffect pyPid
        jsRes <- call @JS do
          jsCtx <- getHttpContext
          jpid <- liftEffect jsPid
          rsCtx <- call @Rust getHttpContext
          pure { jsTp: jsCtx.traceparent, jsTs: jsCtx.tracestate, jsPid: jpid, rsTp: rsCtx.traceparent, rsTs: rsCtx.tracestate }
        pure { pyTp: pyCtx.traceparent, pyTs: pyCtx.tracestate, pyPid: ppid, js: jsRes }
      pure { phpTp: phpCtx.traceparent, phpTs: phpCtx.tracestate, py: pyRes }
    pure
      { goTp: goCtx.traceparent
      , goTs: goCtx.tracestate
      , phpTp: phpRes.phpTp
      , phpTs: phpRes.phpTs
      , pyTp: phpRes.py.pyTp
      , pyTs: phpRes.py.pyTs
      , pyPid: phpRes.py.pyPid
      , jsTp: phpRes.py.js.jsTp
      , jsTs: phpRes.py.js.jsTs
      , jsPid: phpRes.py.js.jsPid
      , rsTp: phpRes.py.js.rsTp
      , rsTs: phpRes.py.js.rsTs
      }
  liftEffect $ log
    ( "OBS_RES"
        <> " go=" <> res.goTp
        <> " php=" <> res.phpTp
        <> " py=" <> res.pyTp
        <> " js=" <> res.jsTp
        <> " rs=" <> res.rsTp
        <> " ts=" <> res.goTs <> "|" <> res.phpTs <> "|" <> res.pyTs <> "|" <> res.jsTs <> "|" <> res.rsTs
        <> " pypid=" <> show res.pyPid
        <> " jspid=" <> show res.jsPid
    )
EOF
else
cat > "$OBS_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Browser, JS, PHP, Rust, Server, call, getHttpContext, liftEffect, runMain)
import PidFfi (jsPid)

main :: Effect Unit
main = runMain @Browser do
  res <- call @Server do
    goCtx <- getHttpContext
    phpRes <- call @PHP do
      phpCtx <- getHttpContext
      jsRes <- call @JS do
        jsCtx <- getHttpContext
        jpid <- liftEffect jsPid
        rsCtx <- call @Rust getHttpContext
        pure { jsTp: jsCtx.traceparent, jsTs: jsCtx.tracestate, jsPid: jpid, rsTp: rsCtx.traceparent, rsTs: rsCtx.tracestate }
      pure { phpTp: phpCtx.traceparent, phpTs: phpCtx.tracestate, js: jsRes }
    pure
      { goTp: goCtx.traceparent
      , goTs: goCtx.tracestate
      , phpTp: phpRes.phpTp
      , phpTs: phpRes.phpTs
      , jsTp: phpRes.js.jsTp
      , jsTs: phpRes.js.jsTs
      , jsPid: phpRes.js.jsPid
      , rsTp: phpRes.js.rsTp
      , rsTs: phpRes.js.rsTs
      }
  liftEffect $ log
    ( "OBS_RES"
        <> " go=" <> res.goTp
        <> " php=" <> res.phpTp
        <> " js=" <> res.jsTp
        <> " rs=" <> res.rsTp
        <> " ts=" <> res.goTs <> "|" <> res.phpTs <> "|" <> res.jsTs <> "|" <> res.rsTs
        <> " jspid=" <> show res.jsPid
    )
EOF
fi

"$BIN" build "$OBS_PROJ" --dev
OBS_PORT=19535
OBS_HZ=19536
OBS_RUN="$TMP_DIR/obs-run"
mkdir -p "$OBS_RUN"
OCTO_RUN_DIR="$OBS_RUN" OCTO_HTTP_ADDR="127.0.0.1:${OBS_PORT}" OCTO_TRACE=1 \
  "$BIN" serve "$OBS_PROJ" --healthz "127.0.0.1:${OBS_HZ}" >"$TMP_DIR/obs.out" 2>"$TMP_DIR/obs.err" &
OBS_PID=$!
EXTRA_PIDS+=("$OBS_PID")
for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:${OBS_HZ}/healthz" >/dev/null 2>&1 && curl -sf "http://127.0.0.1:${OBS_PORT}/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.1
done

# Run 12 sequential Browser->Server requests carrying a W3C traceparent + tracestate
OBS_TRACE_ID="4bf92f3577b34da6a3ce929d0e0e4736"
OBS_PARENT_SPAN="00f067aa0ba902b7"
OBS_BUNDLE="$OBS_PROJ/.octopurs/public/browser.bundle.mjs"
OBS_NODE_OUT="$(OBS_PORT="$OBS_PORT" OBS_BUNDLE="$OBS_BUNDLE" HAS_PY_OBS="$HAS_PY_OBS" node --input-type=module <<'EOF'
const port = process.env.OBS_PORT;
const bundle = process.env.OBS_BUNDLE;
const hasPy = process.env.HAS_PY_OBS === "1";
const tid = "4bf92f3577b34da6a3ce929d0e0e4736";
const parentSpan = "00f067aa0ba902b7";

const origLog = console.log;
const lines = [];
console.log = (...a) => lines.push(a.join(" "));

const jsPids = new Set();
const pyPids = new Set();

for (let i = 0; i < 12; i++) {
  lines.length = 0;
  globalThis.__OCTO_API_BASE = `http://127.0.0.1:${port}`;
  globalThis.__OCTO_TRACEPARENT = `00-${tid}-${parentSpan}-01`;
  globalThis.__OCTO_TRACESTATE = "octo=v07";
  globalThis.__OCTO_LAST_TRACEPARENT = "";
  await import(`${bundle}?iter=${i}`);
  const deadline = Date.now() + 5000;
  while (lines.length === 0 && Date.now() < deadline) {
    await new Promise((r) => setTimeout(r, 20));
  }
  const line = lines.find((l) => l.startsWith("OBS_RES "));
  if (!line) throw new Error(`iter ${i}: missing OBS_RES line`);
  const respTp = globalThis.__OCTO_LAST_TRACEPARENT || "";
  if (!respTp.startsWith(`00-${tid}-`) || !respTp.endsWith("-01")) {
    throw new Error(`iter ${i}: bad response traceparent=${respTp}`);
  }
  const fields = Object.fromEntries(line.split(" ").slice(1).map((kv) => {
    const idx = kv.indexOf("=");
    return [kv.slice(0, idx), kv.slice(idx + 1)];
  }));
  const hops = hasPy ? ["go", "php", "py", "js", "rs"] : ["go", "php", "js", "rs"];
  const spans = new Set([parentSpan]);
  for (const h of hops) {
    const tp = fields[h] || "";
    const parts = tp.split("-");
    if (parts.length !== 4 || parts[0] !== "00" || parts[1] !== tid || parts[3] !== "01") {
      throw new Error(`iter ${i}: bad ${h} traceparent=${tp}`);
    }
    if (spans.has(parts[2])) {
      throw new Error(`iter ${i}: duplicate span-id ${parts[2]} at hop ${h} (line=${line})`);
    }
    spans.add(parts[2]);
  }
  const expectedTs = hops.map(() => "octo=v07").join("|");
  if (fields.ts !== expectedTs) {
    throw new Error(`iter ${i}: bad tracestate=${fields.ts} want=${expectedTs}`);
  }
  jsPids.add(fields.jspid);
  if (hasPy) pyPids.add(fields.pypid);
}
origLog(`TRACE_AND_POOL_OK jsPids=${jsPids.size} pyPids=${pyPids.size}`);
if (jsPids.size < 3) throw new Error(`expected JS pool recycle (>2 unique PIDs across 12 reqs), got ${jsPids.size}`);
if (hasPy && pyPids.size < 3) throw new Error(`expected Python pool recycle (>2 unique PIDs across 12 reqs), got ${pyPids.size}`);
EOF
)"
echo "$OBS_NODE_OUT"
echo "$OBS_NODE_OUT" | grep -q "^TRACE_AND_POOL_OK"

# Verify Prometheus /metrics: sub-ms latency histograms, worker RSS gauge, and worker recycles counter
METRICS_OBS="$(curl -sf "http://127.0.0.1:${OBS_HZ}/metrics")"
echo "$METRICS_OBS" | grep -q 'octopurs_rpc_duration_seconds_bucket{from="go",to="php",op_id="1",le="0.0001"}'
echo "$METRICS_OBS" | grep -q 'octopurs_rpc_duration_seconds_count{from="go",to="php",op_id="1"}'
echo "$METRICS_OBS" | grep -q 'octopurs_rpc_duration_seconds_count{from="js",to="rust",op_id="1"}'
echo "$METRICS_OBS" | grep -q 'octopurs_worker_rss_bytes{target="js",slot="0"}'
echo "$METRICS_OBS" | grep -qE 'octopurs_worker_recycles_total\{target="js"\} [1-9][0-9]*'
if [ "$HAS_PY_OBS" -eq 1 ]; then
  echo "$METRICS_OBS" | grep -q 'octopurs_rpc_duration_seconds_count{from="python",to="js",op_id="1"}'
  echo "$METRICS_OBS" | grep -q 'octopurs_worker_rss_bytes{target="python",slot="0"}'
  echo "$METRICS_OBS" | grep -qE 'octopurs_worker_recycles_total\{target="python"\} [1-9][0-9]*'
fi
# Verify [ipc] stderr trace lines carry trace=<32hex> span=<16hex>
grep -qE "\[ipc\] go -> php#1 .* trace=${OBS_TRACE_ID} span=[0-9a-f]{16}" "$TMP_DIR/obs.err"
grep -qE "\[ipc\] js -> rust#1 .* trace=${OBS_TRACE_ID} span=[0-9a-f]{16}" "$TMP_DIR/obs.err"

kill "$OBS_PID" 2>/dev/null || true
wait "$OBS_PID" 2>/dev/null || true

# Also verify max_memory_mb RSS recycling on Node.js (js_max_memory_mb = 1 triggers immediate recycle after 1 request)
MEM_PROJ="$TMP_DIR/mem-recycle-proj"
mkdir -p "$MEM_PROJ/src"
cat > "$MEM_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = false
js_pool_size = 2
js_max_memory_mb = 1
EOF
cat > "$MEM_PROJ/src/PidFfi.purs" <<'EOF'
module PidFfi where
import Effect (Effect)
foreign import jsPid :: Effect Int
EOF
cat > "$MEM_PROJ/src/PidFfi.js" <<'EOF'
export const jsPid = () => process.pid;
EOF
cat > "$MEM_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, call, liftEffect, runMain)
import PidFfi (jsPid)

main :: Effect Unit
main = runMain @Go do
  p1 <- call @JS (liftEffect jsPid)
  p2 <- call @JS (liftEffect jsPid)
  p3 <- call @JS (liftEffect jsPid)
  p4 <- call @JS (liftEffect jsPid)
  p5 <- call @JS (liftEffect jsPid)
  p6 <- call @JS (liftEffect jsPid)
  liftEffect $ log ("MEM_PIDS=" <> show p1 <> "," <> show p2 <> "," <> show p3 <> "," <> show p4 <> "," <> show p5 <> "," <> show p6)
EOF
"$BIN" build "$MEM_PROJ" --dev -q
MEM_HZ=19537
MEM_OUT="$(OCTO_RUN_DIR="$TMP_DIR/mem-run" "$BIN" serve "$MEM_PROJ" --healthz "127.0.0.1:${MEM_HZ}")"
echo "$MEM_OUT"
MEM_UNIQ="$(echo "$MEM_OUT" | sed 's/^MEM_PIDS=//' | tr ',' '\n' | sort -u | wc -l | tr -d ' ')"
test "$MEM_UNIQ" -ge 3

rm -rf "$OBS_PROJ" "$OBS_RUN" "$MEM_PROJ" "$TMP_DIR/mem-run"
echo "PASS: End-to-end W3C traceparent/tracestate, Prometheus /metrics (sub-ms histograms + RSS + recycles), and Python/JS max_requests & max_memory_mb worker recycling verified."

echo ""
echo "=== Test 36: Multi-entrypoints ([entries], --entry, --all-entries, --build-dir), shared mu-out cache soundness, and custom manifest paths + NODE_PATH ==="
ME_PROJ="$TMP_DIR/multi-entry-proj"
mkdir -p "$ME_PROJ/src/App" "$ME_PROJ/custom-manifests/js/node_modules/fake-octo-pkg" "$ME_PROJ/custom-manifests/php/vendor"

cat > "$ME_PROJ/custom-manifests/js/package.json" <<'EOF'
{ "name": "multi-entry-test", "type": "module" }
EOF
cat > "$ME_PROJ/custom-manifests/js/node_modules/fake-octo-pkg/package.json" <<'EOF'
{ "name": "fake-octo-pkg", "version": "1.0.0", "main": "index.cjs" }
EOF
cat > "$ME_PROJ/custom-manifests/js/node_modules/fake-octo-pkg/index.cjs" <<'EOF'
module.exports = { magic: () => "FROM_CUSTOM_NM" };
EOF
cat > "$ME_PROJ/custom-manifests/php/composer.json" <<'EOF'
{ "name": "test/multi-entry-php" }
EOF
cat > "$ME_PROJ/custom-manifests/php/vendor/autoload.php" <<'EOF'
<?php
declare(strict_types=1);
function custom_octo_php_tag(): string { return "FROM_CUSTOM_PHP"; }
EOF

cat > "$ME_PROJ/octopurs.toml" <<'EOF'
target = "js"
js_mode = "modular"
trace = false
package_json = "custom-manifests/js/package.json"
node_modules = "custom-manifests/js/node_modules"
composer_json = "custom-manifests/php/composer.json"
php_autoload = "custom-manifests/php/vendor/autoload.php"

[entries]
api = "App.Api"
worker = "App.Worker"
EOF

cat > "$ME_PROJ/src/Shared.purs" <<'EOF'
module Shared where
tag :: String
tag = "V1"
EOF

cat > "$ME_PROJ/src/CustomFfi.purs" <<'EOF'
module CustomFfi where
foreign import jsMagic :: Unit -> String
foreign import phpTag :: Unit -> String
foreign import goTag :: Unit -> String
EOF
cat > "$ME_PROJ/src/CustomFfi.js" <<'EOF'
import fakePkg from "fake-octo-pkg";
export const jsMagic = () => fakePkg.magic();
export const phpTag = () => "UNUSED_JS";
export const goTag = () => "UNUSED_JS";
EOF
cat > "$ME_PROJ/src/CustomFfi.php" <<'EOF'
<?php
declare(strict_types=1);
function jsMagic($u): string { return "UNUSED_PHP"; }
function phpTag($u): string { return \custom_octo_php_tag(); }
function goTag($u): string { return "UNUSED_PHP"; }
EOF
cat > "$ME_PROJ/src/CustomFfi.go" <<'EOF'
package CustomFfi
func JsMagic(_ any) string { return "UNUSED_GO" }
func PhpTag(_ any) string { return "UNUSED_GO" }
func GoTag(_ any) string { return "GO_OK" }
EOF

cat > "$ME_PROJ/src/App/Api.purs" <<'EOF'
module App.Api where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, PHP, call, liftEffect, runMain)
import CustomFfi (jsMagic, phpTag)
import Shared (tag)

main :: Effect Unit
main = runMain @JS do
  p <- call @PHP (pure (phpTag unit))
  liftEffect $ log ("API=" <> tag <> "|" <> jsMagic unit <> "|" <> p)
EOF

cat > "$ME_PROJ/src/App/Worker.purs" <<'EOF'
module App.Worker where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, call, liftEffect, runMain)
import CustomFfi (goTag)
import Shared (tag)

main :: Effect Unit
main = runMain @JS do
  g <- call @Go (pure (goTag unit))
  liftEffect $ log ("WORKER=" <> tag <> "|" <> g)
EOF

# 1. Build all entries in a single shared mu pass (each entry must keep ONLY its own reachable runtimes!)
"$BIN" build "$ME_PROJ" --dev --all-entries
test -d "$ME_PROJ/.octopurs/mu-out"
test -f "$ME_PROJ/.octopurs/entries/api/build-manifest.json"
test -f "$ME_PROJ/.octopurs/entries/worker/build-manifest.json"
grep -q '"Target": "php"' "$ME_PROJ/.octopurs/entries/api/build-manifest.json"
! grep -q '"Target": "go"' "$ME_PROJ/.octopurs/entries/api/build-manifest.json"
# Verify portable relative paths in build-manifest.json (zero absolute host project path!)
! grep -q "$ME_PROJ" "$ME_PROJ/.octopurs/entries/api/build-manifest.json"
grep -q '"nodeModulesDir": "custom-manifests/js/node_modules"' "$ME_PROJ/.octopurs/entries/api/build-manifest.json"
test -L "$ME_PROJ/.octopurs/entries/api/corefn/js/node_modules"
grep -q '"type": "module"' "$ME_PROJ/.octopurs/entries/api/corefn/js/package.json"
grep -q '"Target": "go"' "$ME_PROJ/.octopurs/entries/worker/build-manifest.json"
! grep -q '"Target": "php"' "$ME_PROJ/.octopurs/entries/worker/build-manifest.json"
! grep -q "$ME_PROJ" "$ME_PROJ/.octopurs/entries/worker/build-manifest.json"

ME_API1="$(OCTO_RUN_DIR="$TMP_DIR/me-run-api1" "$BIN" serve "$ME_PROJ" --entry api)"
echo "$ME_API1"
echo "$ME_API1" | grep -q "^API=V1|FROM_CUSTOM_NM|FROM_CUSTOM_PHP$"

ME_WRK1="$(OCTO_RUN_DIR="$TMP_DIR/me-run-wrk1" "$BIN" serve "$ME_PROJ" --entry worker)"
echo "$ME_WRK1"
echo "$ME_WRK1" | grep -q "^WORKER=V1|GO_OK$"

# 2. Shared mu-out cache soundness: edit Shared.purs, rebuild ONLY api, then rebuild worker
#    worker MUST see the digest update in shared mu-out and emit V2 (never stale V1)!
sed -i.bak 's/"V1"/"V2"/' "$ME_PROJ/src/Shared.purs" && rm -f "$ME_PROJ/src/Shared.purs.bak"
"$BIN" build "$ME_PROJ" --dev --entry api
ME_API2="$(OCTO_RUN_DIR="$TMP_DIR/me-run-api2" "$BIN" serve "$ME_PROJ" --entry api)"
echo "$ME_API2" | grep -q "^API=V2|FROM_CUSTOM_NM|FROM_CUSTOM_PHP$"

"$BIN" build "$ME_PROJ" --dev --entry worker
ME_WRK2="$(OCTO_RUN_DIR="$TMP_DIR/me-run-wrk2" "$BIN" serve "$ME_PROJ" --entry worker)"
echo "$ME_WRK2" | grep -q "^WORKER=V2|GO_OK$"

# 2b. Warm no-op --all-entries MUST hit 0ms Octo.Split cache on EVERY entry (verifies non-empty modDigests after full-path reload!)
"$BIN" build "$ME_PROJ" --dev --all-entries -q
WARM_ALL_ERR="$("$BIN" build "$ME_PROJ" --dev --all-entries 2>&1 >/dev/null)"
echo "$WARM_ALL_ERR"
HIT_COUNT="$(echo "$WARM_ALL_ERR" | grep -c "0ms Octo.Split cache hit" || true)"
test "$HIT_COUNT" -eq 2

# 3. Explicit --build-dir + negative unknown --entry check
"$BIN" build "$ME_PROJ" --dev --main App.Worker --build-dir custom-build-out -q
test -f "$ME_PROJ/custom-build-out/build-manifest.json"
ME_CUST="$(OCTO_RUN_DIR="$TMP_DIR/me-run-cust" "$BIN" serve "$ME_PROJ" --build-dir custom-build-out)"
echo "$ME_CUST" | grep -q "^WORKER=V2|GO_OK$"

if "$BIN" build "$ME_PROJ" --dev --entry nonexistent >"$TMP_DIR/me-bad.out" 2>"$TMP_DIR/me-bad.err"; then
  echo "FAIL: expected unknown --entry to fail"
  exit 1
fi
grep -q "unknown --entry 'nonexistent'" "$TMP_DIR/me-bad.err"

rm -rf "$ME_PROJ" "$TMP_DIR"/me-run-*
echo "PASS: Multi-entrypoints ([entries], --entry, --all-entries, --build-dir), shared mu-out cache soundness, and custom manifests + NODE_PATH verified."

echo ""
echo "=== Test 37: Graceful SIGTERM drain (shutdown_grace_ms, workers alive during drain, 503 /healthz) & --single-target collapse mode ==="
GRACE_PROJ="$TMP_DIR/grace-drain-proj"
mkdir -p "$GRACE_PROJ/src"
cat > "$GRACE_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "js"
trace = false
shutdown_grace_ms = 4000
EOF
cat > "$GRACE_PROJ/src/SigFfi.purs" <<'EOF'
module SigFfi where
import Effect (Effect)
foreign import onSigTerm :: Effect Unit -> Effect Unit
foreign import sleepMs :: Int -> Effect Unit -> Effect Unit
foreign import exitZero :: Effect Unit
EOF
cat > "$GRACE_PROJ/src/SigFfi.js" <<'EOF'
export const onSigTerm = (cb) => () => {
  process.on("SIGTERM", () => cb());
  setInterval(() => {}, 60000);
};
export const sleepMs = (ms) => (cb) => () => {
  setTimeout(() => cb(), ms);
};
export const exitZero = () => { process.exit(0); };
EOF
cat > "$GRACE_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, On, call, liftEffect, runMain, runOnCallback)
import SigFfi (exitZero, onSigTerm, sleepMs)

drainCall :: Int -> On JS Unit
drainCall first = do
  v <- call @Go (pure (first * 2))
  liftEffect $ log ("DRAIN_RPC_OK=" <> show v)
  liftEffect exitZero

main :: Effect Unit
main = runMain @JS do
  first <- call @Go (pure (20 + 1))
  liftEffect $ log ("GRACE_READY=" <> show first)
  liftEffect $ onSigTerm do
    log "GOT_SIGTERM"
    sleepMs 900 do
      runOnCallback (drainCall first) \_ -> exitZero
EOF

"$BIN" build "$GRACE_PROJ" --dev -q
GRACE_HZ=19538
GRACE_RUN="$TMP_DIR/grace-run"
mkdir -p "$GRACE_RUN"
OCTO_RUN_DIR="$GRACE_RUN" "$BIN" serve "$GRACE_PROJ" --healthz "127.0.0.1:${GRACE_HZ}" >"$TMP_DIR/grace.out" 2>"$TMP_DIR/grace.err" &
GRACE_PID=$!
for _ in $(seq 1 80); do
  if grep -q "^GRACE_READY=21$" "$TMP_DIR/grace.out" 2>/dev/null && curl -sf "http://127.0.0.1:${GRACE_HZ}/healthz" >/dev/null 2>&1; then break; fi
  sleep 0.05
done
grep -q "^GRACE_READY=21$" "$TMP_DIR/grace.out"
kill -TERM "$GRACE_PID"
# During the 900ms drain, /healthz must immediately report 503 while the Go worker stays alive!
sleep 0.15
DRAIN_HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${GRACE_HZ}/healthz" || true)"
test "$DRAIN_HTTP_CODE" = "503"
wait "$GRACE_PID"
cat "$TMP_DIR/grace.out"
grep -q "^GOT_SIGTERM$" "$TMP_DIR/grace.out"
grep -q "^DRAIN_RPC_OK=42$" "$TMP_DIR/grace.out"

# Part B: --single-target collapse mode (0 IPC, forces all @Target calls into one runtime with its own FFI)
ST_PROJ="$TMP_DIR/single-target-proj"
mkdir -p "$ST_PROJ/src"
cat > "$ST_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "js"
trace = true
EOF
cat > "$ST_PROJ/src/PolyFfi.purs" <<'EOF'
module PolyFfi where
foreign import whoAmI :: Unit -> String
EOF
cat > "$ST_PROJ/src/PolyFfi.js" <<'EOF'
export const whoAmI = () => "JS";
EOF
cat > "$ST_PROJ/src/PolyFfi.go" <<'EOF'
package PolyFfi
func WhoAmI(_ any) string { return "GO" }
EOF
cat > "$ST_PROJ/src/PolyFfi.php" <<'EOF'
<?php
declare(strict_types=1);
function whoAmI($u): string { return "PHP"; }
EOF
cat > "$ST_PROJ/src/PolyFfi.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn whoAmI(_u: ()) -> String { "RUST".to_string() }
EOF
cat > "$ST_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Aff (launchAff_)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Effect.Ref as Ref
import Octo (Go, JS, PHP, Rust, call, callAndForget, callStream, emit, runMain)
import Octo.Aff (callAff)
import PolyFfi (whoAmI)

main :: Effect Unit
main = runMain @JS do
  a <- call @Rust (pure (whoAmI unit))
  b <- call @Go (pure (whoAmI unit))
  callAndForget @PHP (pure unit)
  chunksRef <- liftEffect (Ref.new "")
  callStream @Go
    (\sink -> do
      emit sink "a"
      emit sink "b")
    (\ch -> liftEffect (Ref.modify_ (\s -> if s == "" then ch else s <> "," <> ch) chunksRef))
  chunks <- liftEffect (Ref.read chunksRef)
  liftEffect $ launchAff_ do
    c <- callAff @PHP (pure (whoAmI unit))
    liftEffect $ log ("SINGLE=" <> a <> "|" <> b <> "|" <> c <> "|stream:" <> chunks)
EOF

for st in js go php; do
  EXPECTED="$(echo "$st" | tr '[:lower:]' '[:upper:]')"
  "$BIN" build "$ST_PROJ" --dev --single-target "$st" --build-dir ".octopurs/st-$st"
  # Verify manifest contains ONLY 1 worker (zero external workers!)
  W_COUNT="$(grep -c '"Target":' "$ST_PROJ/.octopurs/st-$st/build-manifest.json")"
  test "$W_COUNT" -eq 1
  grep -q "\"Target\": \"$st\"" "$ST_PROJ/.octopurs/st-$st/build-manifest.json"
  ST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/st-run-$st" "$BIN" serve "$ST_PROJ" --build-dir ".octopurs/st-$st" 2>"$TMP_DIR/st-$st.err")"
  echo "[$st] $ST_OUT"
  echo "$ST_OUT" | grep -q "^SINGLE=${EXPECTED}|${EXPECTED}|${EXPECTED}|stream:a,b$"
  ! grep -q "\[ipc\]" "$TMP_DIR/st-$st.err"
done

# Verify --single-target auto preserves polyglot behavior (default mode)
AUTO_INSPECT="$("$BIN" inspect "$ST_PROJ" --single-target auto)"
echo "$AUTO_INSPECT" | grep -q "Start order:"
echo "$AUTO_INSPECT" | grep -q "rust"
echo "$AUTO_INSPECT" | grep -q "go"
echo "$AUTO_INSPECT" | grep -q "php"

if "$BIN" build "$ST_PROJ" --dev --single-target browser >"$TMP_DIR/st-bad.out" 2>"$TMP_DIR/st-bad.err"; then
  echo "FAIL: expected --single-target browser to be rejected"
  exit 1
fi
grep -q "invalid --single-target 'browser'" "$TMP_DIR/st-bad.err"

rm -rf "$GRACE_PROJ" "$GRACE_RUN" "$ST_PROJ" "$TMP_DIR"/st-run-*
echo "PASS: Graceful SIGTERM drain (shutdown_grace_ms, workers alive during drain, 503 /healthz) and --single-target (js, go, php, 0 IPC) verified."

echo ""
echo "=== Test 38: Dynamic target package overlays (identical .purs remap, differing .purs + extra internal helper module, polyglot call @Target & --single-target) ==="
OV_PROJ="$TMP_DIR/overlay-pkg-proj"
mkdir -p \
  "$OV_PROJ/src" \
  "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme" \
  "$OV_PROJ/.spago/p/acme-diff-1.0.0/src/Acme" \
  "$OV_PROJ/.spago/p/acme-pure-1.0.0/src/Acme" \
  "$OV_PROJ/overlays/gopurs-acme-same/src/Acme" \
  "$OV_PROJ/overlays/gopurs-acme-pure/src/Acme" \
  "$OV_PROJ/overlays/purust-acme-same/src/Acme" \
  "$OV_PROJ/overlays/phpurs-acme-same/src/Acme" \
  "$OV_PROJ/overlays/gopurs-acme-diff/src/Acme/Diff" \
  "$OV_PROJ/overlays/purust-acme-diff/src/Acme/Diff" \
  "$OV_PROJ/overlays/phpurs-acme-diff/src/Acme/Diff"

cat > "$OV_PROJ/octopurs.toml" <<'EOF'
entry = "Main"
target = "js"
trace = false
overlay_dirs = "overlays"
EOF

# 1) acme-same-1.0.0: identical .purs across JS/Go/Rust/PHP (tests 0ms path remap)
cat > "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme/Same.purs" <<'EOF'
module Acme.Same (sameTag) where
foreign import sameTag :: Unit -> String
EOF
cp "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme/Same.purs" "$OV_PROJ/overlays/gopurs-acme-same/src/Acme/Same.purs"
cp "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme/Same.purs" "$OV_PROJ/overlays/purust-acme-same/src/Acme/Same.purs"
cp "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme/Same.purs" "$OV_PROJ/overlays/phpurs-acme-same/src/Acme/Same.purs"

cat > "$OV_PROJ/.spago/p/acme-same-1.0.0/src/Acme/Same.js" <<'EOF'
export const sameTag = () => "SAME_JS";
EOF
cat > "$OV_PROJ/overlays/gopurs-acme-same/src/Acme/Same.go" <<'EOF'
package Acme_Same
func SameTag(_ any) string { return "SAME_GO" }
EOF
cat > "$OV_PROJ/overlays/purust-acme-same/src/Acme/Same.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn sameTag(_u: ()) -> String { "SAME_RUST".to_string() }
EOF
cat > "$OV_PROJ/overlays/phpurs-acme-same/src/Acme/Same.php" <<'EOF'
<?php
declare(strict_types=1);
function sameTag($u): string { return "SAME_PHP"; }
EOF

# 2) acme-diff-1.0.0: differing .purs in Go/Rust/PHP + extra port-internal helper module Acme.Diff.Internal!
cat > "$OV_PROJ/.spago/p/acme-diff-1.0.0/src/Acme/Diff.purs" <<'EOF'
module Acme.Diff (diffTag) where
foreign import diffTag :: Unit -> String
EOF
cat > "$OV_PROJ/.spago/p/acme-diff-1.0.0/src/Acme/Diff.js" <<'EOF'
export const diffTag = () => "DIFF_JS";
EOF

for pair in "go:gopurs:GO" "rust:purust:RUST" "php:phpurs:PHP"; do
  IFS=':' read -r tgt pref label <<< "$pair"
  cat > "$OV_PROJ/overlays/${pref}-acme-diff/src/Acme/Diff/Internal.purs" <<EOF
module Acme.Diff.Internal (internalPrefix) where
internalPrefix :: String
internalPrefix = "INT_${label}:"
EOF
  cat > "$OV_PROJ/overlays/${pref}-acme-diff/src/Acme/Diff.purs" <<'EOF'
module Acme.Diff (diffTag) where
import Prelude
import Acme.Diff.Internal (internalPrefix)
foreign import diffTagNative :: Unit -> String
diffTag :: Unit -> String
diffTag u = internalPrefix <> diffTagNative u
EOF
done

cat > "$OV_PROJ/overlays/gopurs-acme-diff/src/Acme/Diff.go" <<'EOF'
package Acme_Diff
func DiffTagNative(_ any) string { return "DIFF_GO" }
EOF
cat > "$OV_PROJ/overlays/purust-acme-diff/src/Acme/Diff.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn diffTagNative(_u: ()) -> String { "DIFF_RUST".to_string() }
EOF
cat > "$OV_PROJ/overlays/phpurs-acme-diff/src/Acme/Diff.php" <<'EOF'
<?php
declare(strict_types=1);
function diffTagNative($u): string { return "DIFF_PHP"; }
EOF

# 3) acme-pure-1.0.0: 100% pure PureScript package whose Go performance overlay omits `extraPureFn`
#    octopurs MUST skip the incomplete pure-package overlay and keep `.spago/p/acme-pure-1.0.0`!
cat > "$OV_PROJ/.spago/p/acme-pure-1.0.0/src/Acme/Pure.purs" <<'EOF'
module Acme.Pure (basePureFn, extraPureFn) where
basePureFn :: String
basePureFn = "BASE"
extraPureFn :: String
extraPureFn = "PURE_OK"
EOF
cat > "$OV_PROJ/overlays/gopurs-acme-pure/src/Acme/Pure.purs" <<'EOF'
module Acme.Pure (basePureFn) where
basePureFn :: String
basePureFn = "INCOMPLETE_GO_FORK"
EOF

cat > "$OV_PROJ/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, PHP, Rust, call, liftEffect, runMain)
import Acme.Same (sameTag)
import Acme.Diff (diffTag)
import Acme.Pure (extraPureFn)

main :: Effect Unit
main = runMain @JS do
  let jsRes = sameTag unit <> "+" <> diffTag unit
  goRes <- call @Go (pure (sameTag unit <> "+" <> diffTag unit <> "+" <> extraPureFn))
  rsRes <- call @Rust (pure (sameTag unit <> "+" <> diffTag unit))
  phpRes <- call @PHP (pure (sameTag unit <> "+" <> diffTag unit))
  liftEffect $ log ("OV=" <> jsRes <> "|" <> goRes <> "|" <> rsRes <> "|" <> phpRes)
EOF

# Part A: Polyglot mode (single JS .spago/p/, auto-resolving Go/Rust/PHP overlays & extra internal modules!)
"$BIN" build "$OV_PROJ" --dev
OV_POLY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/ov-run-poly" "$BIN" serve "$OV_PROJ")"
echo "[poly] $OV_POLY_OUT"
echo "$OV_POLY_OUT" | grep -q "^OV=SAME_JS+DIFF_JS|SAME_GO+INT_GO:DIFF_GO+PURE_OK|SAME_RUST+INT_RUST:DIFF_RUST|SAME_PHP+INT_PHP:DIFF_PHP$"

# Part B: --single-target across js, go, rust, php from the exact same single spago setup!
for pair in "js:SAME_JS+DIFF_JS" "go:SAME_GO+INT_GO:DIFF_GO" "rust:SAME_RUST+INT_RUST:DIFF_RUST" "php:SAME_PHP+INT_PHP:DIFF_PHP"; do
  IFS=':' read -r st exp_rest <<< "$pair"
  # Reconstruct expected value (may contain ':')
  exp="${pair#*:}"
  "$BIN" build "$OV_PROJ" --dev --single-target "$st" --build-dir ".octopurs/ov-$st"
  OV_ST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/ov-run-$st" "$BIN" serve "$OV_PROJ" --build-dir ".octopurs/ov-$st")"
  echo "[single:$st] $OV_ST_OUT"
  echo "$OV_ST_OUT" | grep -q "^OV=${exp}|${exp}+PURE_OK|${exp}|${exp}$"
done

# Verify per-target mu-out isolation was created for native single-target builds
test -d "$OV_PROJ/.octopurs/mu-out-go"
test -d "$OV_PROJ/.octopurs/mu-out-rust"
test -d "$OV_PROJ/.octopurs/mu-out-php"

rm -rf "$OV_PROJ" "$TMP_DIR"/ov-run-*
echo "PASS: Dynamic target package overlays verified (identical .purs remap, differing .purs + extra internal helper injection, polyglot & --single-target js/go/rust/php)."

echo ""
echo "=== Test 39: Shared modular JS pool (.octopurs/shared/js), opt-in --dist / octopurs package, entry-local Octo.Split isolation, and shared CARGO_TARGET_DIR ==="
POOL_PROJ="$TMP_DIR/shared-pool-proj"
mkdir -p "$POOL_PROJ/src/App" "$POOL_PROJ/node_modules/pool-fake-pkg"

cat > "$POOL_PROJ/package.json" <<'EOF'
{ "name": "shared-pool-test", "type": "module" }
EOF
cat > "$POOL_PROJ/node_modules/pool-fake-pkg/package.json" <<'EOF'
{ "name": "pool-fake-pkg", "version": "1.0.0", "main": "index.cjs" }
EOF
cat > "$POOL_PROJ/node_modules/pool-fake-pkg/index.cjs" <<'EOF'
module.exports = { stamp: () => "NM_OK" };
EOF

cat > "$POOL_PROJ/octopurs.toml" <<'EOF'
target = "js"
js_mode = "modular"
trace = false

[entries]
pureA = "App.PureA"
pureB = "App.PureB"
polyRust = "App.PolyRust"
polyPhp = "App.PolyPhp"
EOF

cat > "$POOL_PROJ/src/CommonLib.purs" <<'EOF'
module CommonLib (versionTag, doubleInt) where

import Prelude

versionTag :: String
versionTag = "V1"

doubleInt :: Int -> Int
doubleInt x = x * 2
EOF

cat > "$POOL_PROJ/src/PoolFfi.purs" <<'EOF'
module PoolFfi (nmStamp, ffiPeer, rustAdd, phpWrap) where

foreign import nmStamp :: Unit -> String
foreign import ffiPeer :: Unit -> Int
foreign import rustAdd :: Int -> Int
foreign import phpWrap :: String -> String
EOF
cat > "$POOL_PROJ/src/PoolFfi.js" <<'EOF'
import pkg from "pool-fake-pkg";
import { doubleInt } from "../CommonLib/index.js";
export const nmStamp = () => pkg.stamp();
export const ffiPeer = () => doubleInt(21);
export const rustAdd = (n) => n + 100;
export const phpWrap = (s) => "JS(" + s + ")";
EOF
cat > "$POOL_PROJ/src/PoolFfi.rs" <<'EOF'
#![allow(non_snake_case)]
pub fn nmStamp(_u: ()) -> String { "UNUSED".to_string() }
pub fn ffiPeer(_u: ()) -> i64 { 0 }
pub fn rustAdd(n: i64) -> i64 { n + 1000 }
pub fn phpWrap(s: String) -> String { s }
EOF
cat > "$POOL_PROJ/src/PoolFfi.php" <<'EOF'
<?php
declare(strict_types=1);
function nmStamp($u): string { return "UNUSED"; }
function ffiPeer($u): int { return 0; }
function rustAdd(int $n): int { return $n; }
function phpWrap(string $s): string { return "PHP(" . $s . ")"; }
EOF

# SharedService exports BOTH a pure helper (used by pureA/pureB without rewriting)
# AND an @Rust call (which triggers Octo.Split rewriting ONLY in entries that reach it).
cat > "$POOL_PROJ/src/SharedService.purs" <<'EOF'
module SharedService (pureGreeting, callRustService) where

import Prelude
import CommonLib (versionTag)
import Octo (JS, On, Rust, call)
import PoolFfi (rustAdd)

pureGreeting :: String -> String
pureGreeting who = who <> ":" <> versionTag

callRustService :: Int -> On JS Int
callRustService n = call @Rust (pure (rustAdd n))
EOF

cat > "$POOL_PROJ/src/App/PureA.purs" <<'EOF'
module App.PureA where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import CommonLib (versionTag)
import PoolFfi (ffiPeer, nmStamp)

main :: Effect Unit
main = log ("PURE_A=A:" <> versionTag <> "|" <> versionTag <> "|" <> show (ffiPeer unit) <> "|" <> nmStamp unit)
EOF

cat > "$POOL_PROJ/src/App/PureB.purs" <<'EOF'
module App.PureB where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import CommonLib (doubleInt, versionTag)

main :: Effect Unit
main = log ("PURE_B=B:" <> versionTag <> "|" <> versionTag <> "|" <> show (doubleInt 11))
EOF

cat > "$POOL_PROJ/src/App/PolyRust.purs" <<'EOF'
module App.PolyRust where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, liftEffect, runMain)
import CommonLib (versionTag)
import PoolFfi (ffiPeer, nmStamp)
import SharedService (callRustService, pureGreeting)

main :: Effect Unit
main = runMain @JS do
  r <- callRustService 7
  liftEffect $ log ("POLY_RUST=" <> pureGreeting "R" <> "|" <> versionTag <> "|" <> show r <> "|" <> show (ffiPeer unit) <> "|" <> nmStamp unit)
EOF

cat > "$POOL_PROJ/src/App/PolyPhp.purs" <<'EOF'
module App.PolyPhp where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, PHP, call, liftEffect, runMain)
import CommonLib (versionTag)
import SharedService (callRustService, pureGreeting)
import PoolFfi (phpWrap)

main :: Effect Unit
main = runMain @JS do
  p <- call @PHP (pure (phpWrap (pureGreeting "P")))
  r <- callRustService 9
  liftEffect $ log ("POLY_PHP=" <> p <> "|" <> versionTag <> "|" <> show r)
EOF

# 1. Cold --all-entries --release (WITHOUT --dist): must build shared pool ONCE, skip dist/, and share CARGO_TARGET_DIR
(unset CARGO_TARGET_DIR; "$BIN" build "$POOL_PROJ" --all-entries --release)
test -d "$POOL_PROJ/.octopurs/shared/js/.purjs-cache"
test "$(cat "$POOL_PROJ/.octopurs/shared/js/.octo-js-profile")" = "release"
test -L "$POOL_PROJ/.octopurs/shared/js/node_modules"
test -f "$POOL_PROJ/.octopurs/shared/js/CommonLib/index.js"
# Opt-in dist: NO dist/ directories created by plain --release!
! test -d "$POOL_PROJ/.octopurs/entries/pureA/dist"
! test -d "$POOL_PROJ/.octopurs/entries/pureB/dist"
! test -d "$POOL_PROJ/.octopurs/entries/polyRust/dist"
! test -d "$POOL_PROJ/.octopurs/entries/polyPhp/dist"
# Pure-shared entries have NO entries/<name>/corefn/js directory (only lightweight octo-entry.mjs!)
! test -d "$POOL_PROJ/.octopurs/entries/pureA/corefn/js"
! test -d "$POOL_PROJ/.octopurs/entries/pureB/corefn/js"
test -f "$POOL_PROJ/.octopurs/entries/pureA/octo-entry.mjs"
test -f "$POOL_PROJ/.octopurs/entries/pureB/octo-entry.mjs"
grep -q "../../shared/js/App.PureA/index.js" "$POOL_PROJ/.octopurs/entries/pureA/octo-entry.mjs"
# Polyglot entries keep ONLY entry-local modules inside entries/<name>/corefn/js (NOT CommonLib/Prelude!)
! test -d "$POOL_PROJ/.octopurs/entries/polyRust/corefn/js/CommonLib"
! test -d "$POOL_PROJ/.octopurs/entries/polyRust/corefn/js/Prelude"
test -f "$POOL_PROJ/.octopurs/entries/polyRust/corefn/js/App.PolyRust/index.js"
test -f "$POOL_PROJ/.octopurs/entries/polyRust/corefn/js/SharedService/index.js"
grep -q "shared/js/Effect.Console/index.js" "$POOL_PROJ/.octopurs/entries/polyRust/corefn/js/App.PolyRust/index.js"
# Shared Cargo target dir across Rust entries (no per-entry purust_output/target!)
test -d "$POOL_PROJ/.octopurs/cache/cargo-target"
! test -d "$POOL_PROJ/.octopurs/entries/polyRust/corefn/rust/purust_output/target"
! test -d "$POOL_PROJ/.octopurs/entries/polyPhp/corefn/rust/purust_output/target"

# Execute all 4 entries and verify exact outputs (no SharedService collision between pure and polyglot entries!)
P_A1="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-a1" "$BIN" serve "$POOL_PROJ" --entry pureA)"
P_B1="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-b1" "$BIN" serve "$POOL_PROJ" --entry pureB)"
P_R1="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-r1" "$BIN" serve "$POOL_PROJ" --entry polyRust)"
P_P1="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-p1" "$BIN" serve "$POOL_PROJ" --entry polyPhp)"
echo "$P_A1"; echo "$P_B1"; echo "$P_R1"; echo "$P_P1"
echo "$P_A1" | grep -q "^PURE_A=A:V1|V1|42|NM_OK$"
echo "$P_B1" | grep -q "^PURE_B=B:V1|V1|22$"
echo "$P_R1" | grep -q "^POLY_RUST=R:V1|V1|1007|42|NM_OK$"
echo "$P_P1" | grep -q "^POLY_PHP=PHP(P:V1)|V1|1009$"

# 2. Profile switch --release -> --dev updates .octo-js-profile cleanly
(unset CARGO_TARGET_DIR; "$BIN" build "$POOL_PROJ" --all-entries --dev -q)
test "$(cat "$POOL_PROJ/.octopurs/shared/js/.octo-js-profile")" = "dev"
P_A_DEV="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-adev" "$BIN" serve "$POOL_PROJ" --entry pureA)"
echo "$P_A_DEV" | grep -q "^PURE_A=A:V1|V1|42|NM_OK$"

# 3. Incremental edit to CommonLib.purs (V1 -> V2): purjs shared pool runs ONCE and all 4 entries hit 0ms Octo.Split cache!
sed -i.bak 's/"V1"/"V2"/' "$POOL_PROJ/src/CommonLib.purs" && rm -f "$POOL_PROJ/src/CommonLib.purs.bak"
INC_POOL_ERR="$(unset CARGO_TARGET_DIR; "$BIN" build "$POOL_PROJ" --all-entries --dev 2>&1 >/dev/null)"
echo "$INC_POOL_ERR"
POOL_JS_RUNS="$(echo "$INC_POOL_ERR" | grep -c "compiling shared js pool" || true)"
test "$POOL_JS_RUNS" -eq 1
POOL_SPLIT_HITS="$(echo "$INC_POOL_ERR" | grep -c "0ms Octo.Split cache hit" || true)"
test "$POOL_SPLIT_HITS" -ge 3

P_A2="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-a2" "$BIN" serve "$POOL_PROJ" --entry pureA)"
P_B2="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-b2" "$BIN" serve "$POOL_PROJ" --entry pureB)"
P_R2="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-r2" "$BIN" serve "$POOL_PROJ" --entry polyRust)"
P_P2="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-p2" "$BIN" serve "$POOL_PROJ" --entry polyPhp)"
echo "$P_A2" | grep -q "^PURE_A=A:V2|V2|42|NM_OK$"
echo "$P_B2" | grep -q "^PURE_B=B:V2|V2|22$"
echo "$P_R2" | grep -q "^POLY_RUST=R:V2|V2|1007|42|NM_OK$"
echo "$P_P2" | grep -q "^POLY_PHP=PHP(P:V2)|V2|1009$"

# 4. Opt-in dist staging via `octopurs package` (pure-shared) and `--release --dist` (polyglot overlay):
#    copy staged dist/ to completely isolated temp dirs outside POOL_PROJ and verify self-contained execution!
(unset CARGO_TARGET_DIR; "$BIN" package "$POOL_PROJ" --entry pureA -q)
(unset CARGO_TARGET_DIR; "$BIN" build "$POOL_PROJ" --release --dist --entry polyRust -q)
test -f "$POOL_PROJ/.octopurs/entries/pureA/dist/runtimes/js-modules/octo-entry.mjs"
test -f "$POOL_PROJ/.octopurs/entries/polyRust/dist/runtimes/js-modules/octo-entry.mjs"
ISO_PURE="$TMP_DIR/iso-pure-dist"
ISO_POLY="$TMP_DIR/iso-poly-dist"
cp -R "$POOL_PROJ/.octopurs/entries/pureA/dist" "$ISO_PURE"
cp -R "$POOL_PROJ/node_modules" "$ISO_PURE/node_modules"
cp -R "$POOL_PROJ/.octopurs/entries/polyRust/dist" "$ISO_POLY"
cp -R "$POOL_PROJ/node_modules" "$ISO_POLY/node_modules"
ISO_A="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-isoa" "$BIN" serve "$ISO_PURE")"
ISO_R="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-isor" "$BIN" serve "$ISO_POLY")"
echo "[iso-pure] $ISO_A"
echo "[iso-poly] $ISO_R"
echo "$ISO_A" | grep -q "^PURE_A=A:V2|V2|42|NM_OK$"
echo "$ISO_R" | grep -q "^POLY_RUST=R:V2|V2|1007|42|NM_OK$"

# 5. Colliding module backup/restore test: place an un-rewritten SharedService in shared/js via --single-target js,
#    then rebuild polyRust in polyglot mode and verify BOTH single-target js (rustAdd -> +100) AND polyglot (rustAdd -> +1000) work!
"$BIN" build "$POOL_PROJ" --dev --single-target js --entry polyRust --build-dir ".octopurs/entries/polyRust-single" -q
test -f "$POOL_PROJ/.octopurs/shared/js/SharedService/index.js"
(unset CARGO_TARGET_DIR; "$BIN" build "$POOL_PROJ" --dev --entry polyRust -q)
test -f "$POOL_PROJ/.octopurs/shared/js/SharedService/index.js"
P_RSINGLE="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-rsingle" "$BIN" serve "$POOL_PROJ" --build-dir ".octopurs/entries/polyRust-single")"
P_RPOLY="$(OCTO_RUN_DIR="$TMP_DIR/pool-run-rpoly" "$BIN" serve "$POOL_PROJ" --entry polyRust)"
echo "[single] $P_RSINGLE"
echo "[poly]   $P_RPOLY"
echo "$P_RSINGLE" | grep -q "^POLY_RUST=R:V2|V2|107|42|NM_OK$"
echo "$P_RPOLY" | grep -q "^POLY_RUST=R:V2|V2|1007|42|NM_OK$"

rm -rf "$POOL_PROJ" "$ISO_PURE" "$ISO_POLY" "$TMP_DIR"/pool-run-*
echo "PASS: Shared modular JS pool, opt-in --dist / octopurs package, entry-local Octo.Split isolation, profile switching, and shared CARGO_TARGET_DIR verified."


echo ""
echo "=== Test 40: 6-Runtime Wire Round-Trip Property Fuzzer (Go <-> Rust <-> JS <-> PHP <-> Erlang <-> Python, SHM/UDS parity, 0..4 MiB Bytes, IEEE-754, UTF-8/NUL/surrogates, extended types, depth guard) ==="
if [[ "$HAVE_ERL_TOOLCHAIN" -eq 1 && "$HAVE_PY_TOOLCHAIN" -eq 1 ]]; then
  FUZZ_SHM_DIR="$TMP_DIR/wire-fuzz-shm"
  FUZZ_AUTOSHM_DIR="$TMP_DIR/wire-fuzz-autoshm"
  FUZZ_UDS_DIR="$TMP_DIR/wire-fuzz-uds"
  # 40a: Disable auto-SHM to verify exact SHM-ring 64 KiB inline/UDS-fallback/FLAG_OVERFLOW_FILE boundaries
  FUZZ_SHM_OUT="$(OCTO_RUN_DIR="$FUZZ_SHM_DIR" OCTO_SHM_AUTO_BYTES=0 OCTO_TRACE=1 OCTO_TRANSPORT=shm "$BIN" run "$ROOT/tests/wire-fuzz-suite" --dev --trace 2>"$TMP_DIR/fuzz-shm.err")" || { echo "FAIL: Test 40 SHM failed:" >&2; cat "$TMP_DIR/fuzz-shm.err" >&2; exit 1; }
  echo "$FUZZ_SHM_OUT"
  echo "$FUZZ_SHM_OUT" | grep -q "^WIRE_FUZZ_6RT_OK:"
  # Assert exact SHM 64 KiB boundary: 65532 B Bytes (65536 B wire) over [shm], 65533 B Bytes (65537 B wire) over UDS, large response via SHM overflow
  grep "in=65536B" "$TMP_DIR/fuzz-shm.err" | grep -q "\[shm\]"
  grep -q "in=65537B" "$TMP_DIR/fuzz-shm.err"
  if grep "in=65537B" "$TMP_DIR/fuzz-shm.err" | grep -q "\[shm\]"; then
    echo "FAIL: 65537B request should have fallen back to UDS!" >&2
    exit 1
  fi
  grep "out=65537B" "$TMP_DIR/fuzz-shm.err" | grep -q "\[shm\]"
  grep "out=4194308B" "$TMP_DIR/fuzz-shm.err" | grep -q "\[shm\]"
  # Assert zero leaked sockets or SHM files after exit
  LEAKED_FUZZ_SHM="$(find "$FUZZ_SHM_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
  test "$LEAKED_FUZZ_SHM" = "0"

  # 40b: Default transparent auto-SHM across all 6 runtimes (4 MiB Bytes via [auto-shm=...], exact stdout parity, 0 leaked files)
  FUZZ_AUTOSHM_OUT="$(OCTO_RUN_DIR="$FUZZ_AUTOSHM_DIR" OCTO_TRACE=1 OCTO_TRANSPORT=shm "$BIN" run "$ROOT/tests/wire-fuzz-suite" --dev --trace 2>"$TMP_DIR/fuzz-autoshm.err")" || { echo "FAIL: Test 40 auto-SHM failed:" >&2; cat "$TMP_DIR/fuzz-autoshm.err" >&2; exit 1; }
  test "$FUZZ_SHM_OUT" = "$FUZZ_AUTOSHM_OUT"
  grep -q "\[auto-shm=" "$TMP_DIR/fuzz-autoshm.err"
  LEAKED_FUZZ_AUTOSHM="$(find "$FUZZ_AUTOSHM_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
  test "$LEAKED_FUZZ_AUTOSHM" = "0"

  # 40c: Exact parity under OCTO_TRANSPORT=uds (with zero [shm] lines and zero leaked files)
  FUZZ_UDS_OUT="$(OCTO_RUN_DIR="$FUZZ_UDS_DIR" OCTO_TRACE=1 OCTO_TRANSPORT=uds "$BIN" run "$ROOT/tests/wire-fuzz-suite" --dev --trace 2>"$TMP_DIR/fuzz-uds.err")" || { echo "FAIL: Test 40 UDS failed:" >&2; cat "$TMP_DIR/fuzz-uds.err" >&2; exit 1; }
  test "$FUZZ_SHM_OUT" = "$FUZZ_UDS_OUT"
  if grep -q "\[shm\]" "$TMP_DIR/fuzz-uds.err"; then
    echo "FAIL: Test 40 OCTO_TRANSPORT=uds unexpectedly used [shm]!" >&2
    exit 1
  fi
  LEAKED_FUZZ_UDS="$(find "$FUZZ_UDS_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
  test "$LEAKED_FUZZ_UDS" = "0"
  rm -rf "$FUZZ_SHM_DIR" "$FUZZ_AUTOSHM_DIR" "$FUZZ_UDS_DIR"
  prune_rust_target "$ROOT/tests/wire-fuzz-suite"
  echo "PASS: Test 40 6-runtime wire property fuzzer verified (forward/reverse rings, star parAll, IEEE-754, i32, UTF-8/NUL/surrogates/256KiB, 0..4MiB Bytes + SHM 64KiB boundary + auto-SHM, extended types + __proto__ + depth-64 guard, exact SHM/UDS parity, 0 leaked files)."
else
  echo "SKIP: Test 40 requires all 6 runtimes including Erlang and Python 3.12+."
fi

echo ""
echo "=== Test 41: 6-Runtime Chaos & Resilience Stress Suite (mid-flight SIGKILL parAll/callStream, OCTO_STREAM_WINDOW=1 x 2000 backpressure, 1..20ms timeout storms, bidirectional Rust<->Go, SHM/UDS parity, 0 leaks, 0 zombies) ==="
if [[ "$HAVE_ERL_TOOLCHAIN" -eq 1 && "$HAVE_PY_TOOLCHAIN" -eq 1 ]]; then
  # 41a: 6-runtime chaos suite (Go orchestrator -> Rust, PHP pool(2), JS, Erlang, Python)
  CHAOS_SHM_DIR="$TMP_DIR/chaos-shm"
  CHAOS_UDS_DIR="$TMP_DIR/chaos-uds"

  CHAOS_SHM_OUT="$(OCTO_RUN_DIR="$CHAOS_SHM_DIR" OCTO_STREAM_WINDOW=1 OCTO_TRANSPORT=shm "$BIN" run "$ROOT/tests/chaos-suite" --dev --no-trace 2>"$TMP_DIR/chaos-shm.err")" || { echo "FAIL: Test 41a SHM failed:" >&2; cat "$TMP_DIR/chaos-shm.err" >&2; exit 1; }
  echo "$CHAOS_SHM_OUT"
  echo "$CHAOS_SHM_OUT" | grep -q "^CHAOS_SUITE_OK:"
  grep -q "worker rust exited unexpectedly (signal: killed)" "$TMP_DIR/chaos-shm.err"
  grep -q "worker php#" "$TMP_DIR/chaos-shm.err"
  grep -q "worker js exited unexpectedly (signal: killed)" "$TMP_DIR/chaos-shm.err"
  grep -q "worker erlang exited unexpectedly (signal: killed)" "$TMP_DIR/chaos-shm.err"
  grep -q "worker python exited unexpectedly (signal: killed)" "$TMP_DIR/chaos-shm.err"
  LEAKED_CHAOS_SHM="$(find "$CHAOS_SHM_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
  test "$LEAKED_CHAOS_SHM" = "0"

  CHAOS_UDS_OUT="$(OCTO_RUN_DIR="$CHAOS_UDS_DIR" OCTO_STREAM_WINDOW=1 OCTO_TRANSPORT=uds "$BIN" run "$ROOT/tests/chaos-suite" --dev --no-trace 2>"$TMP_DIR/chaos-uds.err")" || { echo "FAIL: Test 41a UDS failed:" >&2; cat "$TMP_DIR/chaos-uds.err" >&2; exit 1; }
  echo "$CHAOS_UDS_OUT"
  test "$CHAOS_SHM_OUT" = "$CHAOS_UDS_OUT"
  LEAKED_CHAOS_UDS="$(find "$CHAOS_UDS_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
  test "$LEAKED_CHAOS_UDS" = "0"

  # Assert zero zombie child processes owned by this shell after chaos runs
  ZOMBIE_CNT="$(ps -eo ppid=,stat= | awk -v me="$$" '$1 == me && $2 ~ /Z/ { c++ } END { print c + 0 }')"
  test "$ZOMBIE_CNT" = "0"

  # 41b: Bidirectional Rust -> Go chaos & OCTO_STREAM_WINDOW=1 backpressure (2,000 records + Go worker SIGKILL + timeout storm + SHM/UDS parity)
  R2G_CHAOS="$TMP_DIR/chaos-r2g-proj"
  mkdir -p "$R2G_CHAOS/src"
  cat > "$R2G_CHAOS/octopurs.toml" <<'EOF'
entry = "Main"
target = "rust"
trace = false
EOF
  cp "$ROOT/tests/chaos-suite/src/ChaosOps.purs" "$R2G_CHAOS/src/"
  cp "$ROOT/tests/chaos-suite/src/ChaosOps.go" "$R2G_CHAOS/src/"
  cp "$ROOT/tests/chaos-suite/src/ChaosOps.rs" "$R2G_CHAOS/src/"

  cat > "$R2G_CHAOS/src/ProbeTypes.purs" <<'EOF'
module ProbeTypes (ProbeMsg(..), pmLen) where

import Prelude

data ProbeMsg
  = PMLeaf String
  | PMBranch ProbeMsg

pmLen :: ProbeMsg -> Int
pmLen = case _ of
  PMLeaf _ -> 1
  PMBranch m -> 1 + pmLen m
EOF

  cat > "$R2G_CHAOS/src/ProbeGo.purs" <<'EOF'
module ProbeGo (probeGo) where

import Prelude
import Octo (Go, On, Rust, call)
import ProbeTypes (ProbeMsg, pmLen)

probeGo :: ProbeMsg -> On Rust Int
probeGo m = call @Go (pure (pmLen m))
EOF

  cat > "$R2G_CHAOS/src/RustChaos.purs" <<'EOF'
module RustChaos (killPidAfterMs, countLeakedShmFiles, probeMalformedGo) where

import Prelude
import Effect (Effect)

foreign import killPidAfterMs :: Int -> Int -> Effect Unit
foreign import countLeakedShmFiles :: Effect Int
foreign import probeMalformedGo :: Int -> Effect String
EOF

  cat > "$R2G_CHAOS/src/RustChaos.rs" <<'EOF'
#![allow(non_snake_case)]

use std::io::{Read, Write};
use std::net::TcpStream;
use std::os::unix::net::UnixStream;
use std::time::Duration;

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

pub fn killPidAfterMs(pid: i64, delay_ms: i64) {
    if pid <= 1 {
        return;
    }
    std::thread::spawn(move || {
        if delay_ms > 0 {
            std::thread::sleep(Duration::from_millis(delay_ms as u64));
        }
        unsafe {
            let _ = kill(pid as i32, 9);
        }
    });
}

pub fn countLeakedShmFiles() -> i64 {
    let dir = std::env::var("OCTO_RUN_DIR")
        .ok()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "/tmp/octopurs".to_owned());
    let Ok(entries) = std::fs::read_dir(&dir) else {
        return 0;
    };
    let mut count = 0i64;
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.ends_with(".shm") || (name.starts_with("shm-") && name.ends_with(".bin")) {
            count += 1;
        }
    }
    count
}

enum RawStream {
    Unix(UnixStream),
    Tcp(TcpStream),
}

impl Read for RawStream {
    fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
        match self {
            RawStream::Unix(s) => s.read(buf),
            RawStream::Tcp(s) => s.read(buf),
        }
    }
}

impl Write for RawStream {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        match self {
            RawStream::Unix(s) => s.write(buf),
            RawStream::Tcp(s) => s.write(buf),
        }
    }
    fn flush(&mut self) -> std::io::Result<()> {
        match self {
            RawStream::Unix(s) => s.flush(),
            RawStream::Tcp(s) => s.flush(),
        }
    }
}

fn write_raw_frame(s: &mut RawStream, req_id: u32, op_id: u16, flags: u8, payload: &[u8]) -> std::io::Result<()> {
    let mut hdr = [0u8; 12];
    hdr[0..4].copy_from_slice(&(payload.len() as u32).to_le_bytes());
    hdr[4..8].copy_from_slice(&req_id.to_le_bytes());
    hdr[8..10].copy_from_slice(&op_id.to_le_bytes());
    hdr[10] = flags;
    hdr[11] = 0;
    s.write_all(&hdr)?;
    if !payload.is_empty() {
        s.write_all(payload)?;
    }
    s.flush()
}

fn read_raw_frame(s: &mut RawStream) -> std::io::Result<(u32, u16, u8, u8, String)> {
    let mut hdr = [0u8; 12];
    s.read_exact(&mut hdr)?;
    let p_len = u32::from_le_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
    let req_id = u32::from_le_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]);
    let op_id = u16::from_le_bytes([hdr[8], hdr[9]]);
    let flags = hdr[10];
    let status = hdr[11];
    let mut body = vec![0u8; p_len];
    if p_len > 0 {
        s.read_exact(&mut body)?;
    }
    Ok((req_id, op_id, flags, status, String::from_utf8_lossy(&body).into_owned()))
}

pub fn probeMalformedGo(probe_op_id: i64) -> String {
    let raw_addr = std::env::var("OCTO_ADDR_GO")
        .ok()
        .filter(|s| !s.is_empty())
        .or_else(|| std::env::var("OCTO_SOCK_GO").ok())
        .unwrap_or_default();
    if raw_addr.is_empty() {
        return "FAIL(go): missing OCTO_ADDR_GO".to_owned();
    }
    let mut stream = if let Some(rest) = raw_addr.strip_prefix("tcp://") {
        match TcpStream::connect(rest) {
            Ok(s) => {
                let _ = s.set_read_timeout(Some(Duration::from_secs(5)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(5)));
                RawStream::Tcp(s)
            }
            Err(e) => return format!("FAIL(go): tcp dial: {e}"),
        }
    } else {
        let path = raw_addr.strip_prefix("unix://").unwrap_or(&raw_addr);
        match UnixStream::connect(path) {
            Ok(s) => {
                let _ = s.set_read_timeout(Some(Duration::from_secs(5)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(5)));
                RawStream::Unix(s)
            }
            Err(e) => return format!("FAIL(go): unix dial: {e}"),
        }
    };

    let hash = std::env::var("OCTO_SCHEMA_HASH").unwrap_or_default();
    let hb = hash.as_bytes();
    let mut hs = Vec::with_capacity(7 + hb.len());
    hs.extend_from_slice(b"OCTO");
    hs.push(1);
    hs.extend_from_slice(&(hb.len() as u16).to_le_bytes());
    hs.extend_from_slice(hb);
    if let Err(e) = stream.write_all(&hs) {
        return format!("FAIL(go): write handshake: {e}");
    }
    let mut st = [0u8; 1];
    if let Err(e) = stream.read_exact(&mut st) {
        return format!("FAIL(go): read handshake: {e}");
    }
    if st[0] != 0 {
        return format!("FAIL(go): handshake rejected status={}", st[0]);
    }

    let op = probe_op_id as u16;
    let mut send_recv = |req_id: u32, op_id: u16, flags: u8, payload: &[u8]| -> Result<(u32, u16, u8, u8, String), String> {
        write_raw_frame(&mut stream, req_id, op_id, flags, payload).map_err(|e| e.to_string())?;
        read_raw_frame(&mut stream).map_err(|e| e.to_string())
    };

    // 1. Pre-ping SHM_NEGOTIATE (flags=7) with nonexistent path -> (0, 0, 7, 1, "uds-only")
    match send_recv(0, 0, 7, b"/tmp/octo-nonexistent-go-probe.shm") {
        Ok((0, 0, 7, 1, ref body)) if body == "uds-only" => {}
        other => return format!("FAIL(go): pre flags=7 got={other:?}"),
    }
    // 2. Pre-probe ping
    match send_recv(1, 0, 0, &[]) {
        Ok((_, _, 0, 0, ref body)) if body == "pong" => {}
        other => return format!("FAIL(go): pre-ping got={other:?}"),
    }
    // 3. Post-ping SHM_NEGOTIATE (flags=7) -> (0, 0, 7, 1, "uds-only")
    match send_recv(0, 0, 7, b"/tmp/octo-nonexistent-go-probe2.shm") {
        Ok((0, 0, 7, 1, ref body)) if body == "uds-only" => {}
        other => return format!("FAIL(go): post flags=7 got={other:?}"),
    }
    // 4. Empty/truncated payload -> status=1
    match send_recv(2, op, 0, &[]) {
        Ok((_, _, _, 1, ref body)) if !body.is_empty() => {}
        other => return format!("FAIL(go): empty payload got={other:?}"),
    }
    // 5. Invalid ADT tag 0xFF -> status=1 with "unknown tag"
    match send_recv(3, op, 0, &[0xff]) {
        Ok((_, _, _, 1, ref body)) if body.contains("unknown tag") => {}
        other => return format!("FAIL(go): invalid ADT tag got={other:?}"),
    }
    // 6. Negative string length (-1) -> status=1 with "invalid string length"
    match send_recv(4, op, 0, &[0x00, 0xff, 0xff, 0xff, 0xff]) {
        Ok((_, _, _, 1, ref body)) if body.contains("invalid string length") => {}
        other => return format!("FAIL(go): negative strlen got={other:?}"),
    }
    // 7. Oversized string length -> status=1 with "invalid string length"
    match send_recv(5, op, 0, &[0x00, 0x00, 0x10, 0x00, 0x00, 0x41]) {
        Ok((_, _, _, 1, ref body)) if body.contains("invalid string length") => {}
        other => return format!("FAIL(go): oversized strlen got={other:?}"),
    }
    // 8. Invalid UTF-8 bytes -> no crash / no IO error
    if let Err(e) = send_recv(6, op, 0, &[0x00, 0x04, 0x00, 0x00, 0x00, 0xff, 0xfe, 0x80, 0x81]) {
        return format!("FAIL(go): invalid utf-8 io err={e}");
    }
    // 9. Depth-70 recursive ProbeMsg -> status=1 with "max recursion depth exceeded (64)"
    let mut deep = vec![0u8; 75];
    for b in deep.iter_mut().take(70) {
        *b = 1;
    }
    match send_recv(7, op, 0, &deep) {
        Ok((_, _, _, 1, ref body)) if body.contains("max recursion depth exceeded (64)") => {}
        other => return format!("FAIL(go): depth70 got={other:?}"),
    }
    // 10. Unknown opId 9999 -> status=1 with "unknown endpoint opId"
    match send_recv(8, 9999, 0, &[]) {
        Ok((_, _, _, 1, ref body)) if body.contains("unknown endpoint opId") => {}
        other => return format!("FAIL(go): unknown opId got={other:?}"),
    }
    // 11. Post-probe health ping on same socket
    match send_recv(9, 0, 0, &[]) {
        Ok((_, _, 0, 0, ref body)) if body == "pong" => {}
        other => return format!("FAIL(go): post-ping got={other:?}"),
    }
    "OK".to_owned()
}
EOF

  cat > "$R2G_CHAOS/src/GoOverflow.purs" <<'EOF'
module GoOverflow (makeOverflowBytes) where

import Octo (Bytes)

foreign import makeOverflowBytes :: Int -> Int -> Bytes
EOF

  cat > "$R2G_CHAOS/src/GoOverflow.go" <<'EOF'
package gooverflow

func MakeOverflowBytes(n int64, seed int64) []byte {
	if n <= 0 {
		return []byte{}
	}
	out := make([]byte, n)
	for i := int64(0); i < n; i++ {
		out[i] = byte((i + seed) & 0xff)
	}
	return out
}
EOF

  cat > "$R2G_CHAOS/src/Main.purs" <<'EOF'
module Main where

import Prelude
import ChaosOps as ChaosOps
import Data.Array as Array
import Data.Maybe (Maybe(..))
import Data.String (Pattern(..))
import Data.String as String
import Effect (Effect)
import Effect.Console (log)
import Effect.Ref as Ref
import GoOverflow as GoOverflow
import Octo (Go, On, Rust, StreamSink, bytesLength, call, callStream, catch, emit, liftEffect, parAll, runMain, throw, withTimeout)
import ProbeGo as ProbeGo
import ProbeTypes (ProbeMsg(..))
import RustChaos as RustChaos

type Rec = { seq :: Int, tag :: String, weight :: Number }

data Out = OkVal Int Int | ErrVal String

emitN :: Int -> Int -> StreamSink Rec -> On Go Unit
emitN total delayMs sink = go 1
  where
  go i
    | i > total = pure unit
    | otherwise = do
        when (delayMs > 0) (liftEffect (ChaosOps.sleepMs delayMs))
        emit sink { seq: i, tag: "go-" <> show i, weight: 0.5 }
        go (i + 1)

assertEq :: forall a. Eq a => Show a => String -> a -> a -> On Rust Unit
assertEq lbl e a = if e == a then pure unit else throw ("R2G FAIL [" <> lbl <> "]: expected=" <> show e <> " actual=" <> show a)

assertTrue :: String -> Boolean -> On Rust Unit
assertTrue lbl c = if c then pure unit else throw ("R2G FAIL [" <> lbl <> "]")

waitRestart :: Int -> On Rust Int
waitRestart oldPid = go 0
  where
  go n
    | n >= 40 = throw "R2G FAIL: go worker did not restart"
    | otherwise = do
        mp <- catch (map Just (call @Go (liftEffect ChaosOps.getPid))) (\_ -> pure Nothing)
        case mp of
          Just p | p > 0 && p /= oldPid -> pure p
          _ -> do
            liftEffect (ChaosOps.sleepMs 50)
            go (n + 1)

checkOuts :: String -> Array Out -> On Rust Unit
checkOuts lbl xs = go 0
  where
  go i
    | i >= Array.length xs = pure unit
    | otherwise = case Array.index xs i of
        Just (OkVal e a) -> assertEq (lbl <> "[" <> show i <> "]") e a *> go (i + 1)
        Just (ErrVal m) -> assertTrue (lbl <> ".err[" <> show i <> "]") (m /= "") *> go (i + 1)
        Nothing -> pure unit

checkTimeoutStormOuts :: String -> Array Out -> On Rust Unit
checkTimeoutStormOuts lbl xs = do
  checkOuts lbl xs
  let
    okCnt = Array.length (Array.filter isOk xs)
    toCnt = Array.length (Array.filter isTo xs)
  assertTrue (lbl <> ".okCount>0 (got " <> show okCnt <> ")") (okCnt > 0)
  assertTrue (lbl <> ".timeoutErrCount>0 (got " <> show toCnt <> ")") (toCnt > 0)
  where
  isOk = case _ of
    OkVal _ _ -> true
    ErrVal _ -> false
  isTo = case _ of
    ErrVal m -> String.contains (Pattern "timeout") (String.toLower m)
    OkVal _ _ -> false

assertNoShm :: String -> On Rust Unit
assertNoShm lbl = go 0
  where
  go n = do
    c <- liftEffect RustChaos.countLeakedShmFiles
    if c == 0 then pure unit
    else if n >= 40 then throw ("R2G FAIL [" <> lbl <> "]: leaked " <> show c <> " shm files")
    else liftEffect (ChaosOps.sleepMs 25) *> go (n + 1)

buildProbe :: Int -> ProbeMsg
buildProbe d = if d <= 0 then PMLeaf "end" else PMBranch (buildProbe (d - 1))

main :: Effect Unit
main = runMain @Rust do
  -- 0) Go server panic recovery (Bug 9): depth-40 ok, depth-70 returns exact depth-guard error,
  --    plus raw malformed wire-frame probes against Go worker with zero crashes (unchanged PID).
  gpInit <- call @Go (liftEffect ChaosOps.getPid)
  p1 <- ProbeGo.probeGo (buildProbe 40)
  assertEq "go.depth40" 41 p1
  d70Err <- catch (ProbeGo.probeGo (buildProbe 70) $> "UNEXPECTED_OK") pure
  assertTrue ("go.depth70: " <> d70Err) (String.contains (Pattern "max recursion depth exceeded (64)") d70Err)
  prGo <- liftEffect (RustChaos.probeMalformedGo 1)
  assertEq "go.malformedWire" "OK" prGo
  gpAfterProbe <- call @Go (liftEffect ChaosOps.getPid)
  assertEq "go.probePidUnchanged" gpInit gpAfterProbe

  -- 1) Extreme backpressure: OCTO_STREAM_WINDOW=1, 2000 streamed records Go -> Rust with slow Rust consumer
  cntRef <- liftEffect (Ref.new 0)
  sumRef <- liftEffect (Ref.new 0)
  ordRef <- liftEffect (Ref.new true)
  callStream @Go
    (\s -> emitN 2000 0 s)
    (\r -> liftEffect do
      c <- Ref.modify (_ + 1) cntRef
      when (r.seq /= c) (Ref.write false ordRef)
      Ref.modify_ (_ + r.seq) sumRef
      when (mod c 20 == 0) (ChaosOps.sleepMs 1))
  c1 <- liftEffect (Ref.read cntRef)
  s1 <- liftEffect (Ref.read sumRef)
  o1 <- liftEffect (Ref.read ordRef)
  assertEq "bp.count" 2000 c1
  assertEq "bp.sum" 2001000 s1
  assertTrue "bp.order" o1

  -- 2) Mid-flight SIGKILL of Go worker during concurrent parAll burst
  gp0 <- call @Go (liftEffect ChaosOps.getPid)
  liftEffect (RustChaos.killPidAfterMs gp0 20)
  bOuts <- parAll (map (\i ->
    catch
      (do
        v <- call @Go do
          liftEffect (ChaosOps.sleepMs 35)
          pure (i * 11 + 3)
        pure (OkVal (i * 11 + 3) v))
      (\e -> pure (ErrVal e))
  ) (Array.range 1 10))
  checkOuts "sigkillParAll" bOuts
  gp1 <- waitRestart gp0
  assertTrue "gp1/=gp0" (gp1 /= gp0)
  assertNoShm "afterParAllKill"

  -- 3) Mid-flight SIGKILL of Go worker during active callStream
  scRef <- liftEffect (Ref.new 0)
  sOrdRef <- liftEffect (Ref.new true)
  skRef <- liftEffect (Ref.new false)
  sErr <- catch
    (do
      callStream @Go
        (\s -> emitN 80 5 s)
        (\r -> liftEffect do
          c <- Ref.modify (_ + 1) scRef
          when (r.seq /= c) (Ref.write false sOrdRef)
          k <- Ref.read skRef
          when (c >= 4 && not k) do
            Ref.write true skRef
            RustChaos.killPidAfterMs gp1 0)
      pure "")
    (\e -> pure e)
  gotSc <- liftEffect (Ref.read scRef)
  sOrdOk <- liftEffect (Ref.read sOrdRef)
  assertTrue "streamKill.got>=4" (gotSc >= 4)
  assertTrue "streamKill.monotonicSeq" sOrdOk
  assertTrue ("streamKill.truncated: got=" <> show gotSc) (gotSc < 80)
  assertTrue ("streamKill.mustError: got=" <> show gotSc) (sErr /= "")
  gp2 <- waitRestart gp1
  assertTrue "gp2/=gp1" (gp2 /= gp1)

  -- 4) Tight withTimeout (1..20ms) cancellation storm + SHM >64KiB overflow races
  stormOuts <- parAll (map (\i ->
    let
      toMs =
        if i <= 2 then 200
        else if i <= 6 then 4 + i
        else 1 + mod (i * 3) 20
      slMs =
        if i <= 2 then 0
        else if i <= 6 then 60
        else mod (i * 9) 40
    in
      catch
        (withTimeout toMs do
          bs <- call @Go do
            liftEffect (ChaosOps.sleepMs slMs)
            pure (GoOverflow.makeOverflowBytes 98304 i)
          pure (OkVal 98304 (bytesLength bs)))
        (\e -> pure (ErrVal e))
  ) (Array.range 1 12))
  checkTimeoutStormOuts "timeoutStorm" stormOuts
  liftEffect (ChaosOps.sleepMs 100)
  post <- parAll (map (\i -> call @Go (pure (i * 19 + 5))) (Array.range 1 10))
  assertEq "postHealthy" (map (\i -> i * 19 + 5) (Array.range 1 10)) post
  assertNoShm "final"
  liftEffect (log "CHAOS_R2G_OK: goMalformed+depth70=ok bp=2000@win1 sigkillParAll=go sigkillStream=go timeoutStorm=12shmOv@1..20ms leakedShm=0")
EOF

  R2G_SHM_DIR="$TMP_DIR/chaos-r2g-shm"
  R2G_UDS_DIR="$TMP_DIR/chaos-r2g-uds"
  R2G_SHM_OUT="$(OCTO_RUN_DIR="$R2G_SHM_DIR" OCTO_STREAM_WINDOW=1 OCTO_TRANSPORT=shm "$BIN" run "$R2G_CHAOS" --dev --no-trace 2>"$TMP_DIR/chaos-r2g-shm.err")" || { echo "FAIL: Test 41b SHM failed:" >&2; cat "$TMP_DIR/chaos-r2g-shm.err" >&2; exit 1; }
  echo "$R2G_SHM_OUT"
  echo "$R2G_SHM_OUT" | grep -q "^CHAOS_R2G_OK:"
  test "$(find "$R2G_SHM_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')" = "0"

  R2G_UDS_OUT="$(OCTO_RUN_DIR="$R2G_UDS_DIR" OCTO_STREAM_WINDOW=1 OCTO_TRANSPORT=uds "$BIN" run "$R2G_CHAOS" --dev --no-trace 2>"$TMP_DIR/chaos-r2g-uds.err")" || { echo "FAIL: Test 41b UDS failed:" >&2; cat "$TMP_DIR/chaos-r2g-uds.err" >&2; exit 1; }
  echo "$R2G_UDS_OUT"
  test "$R2G_SHM_OUT" = "$R2G_UDS_OUT"
  test "$(find "$R2G_UDS_DIR" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')" = "0"

  ZOMBIE_CNT2="$(ps -eo ppid=,stat= | awk -v me="$$" '$1 == me && $2 ~ /Z/ { c++ } END { print c + 0 }')"
  test "$ZOMBIE_CNT2" = "0"

  rm -rf "$CHAOS_SHM_DIR" "$CHAOS_UDS_DIR" "$R2G_CHAOS" "$R2G_SHM_DIR" "$R2G_UDS_DIR"
  prune_rust_target "$ROOT/tests/chaos-suite"
  echo "PASS: Test 41 6-runtime chaos & resilience suite verified (Go<->Rust bidirectional + PHP pool + JS + Erlang + Python, mid-flight SIGKILL parAll & callStream, OCTO_STREAM_WINDOW=1 x 2000 backpressure, 1..20ms timeout + SHM overflow storms, exact SHM/UDS parity, 0 leaked sockets/.shm, 0 zombies)."
else
  echo "SKIP: Test 41 requires all 6 runtimes including Erlang and Python 3.12+."
fi

echo ""
echo "=== Test 42: Native backend PATH preference over portable .js wrapper, pruned js-ffi stdlib cache, and bounded GC ==="
T42_DIR="$TMP_DIR/test42"
T42_SELF="$T42_DIR/self-bin"
T42_NATIVE_PATH="$T42_DIR/native-path"
T42_JS_PATH="$T42_DIR/js-path"
T42_CACHE="$T42_DIR/cache"
T42_APP="$T42_DIR/js-ffi-app"
mkdir -p "$T42_SELF" "$T42_NATIVE_PATH" "$T42_JS_PATH" "$T42_APP/src"
T42_SELF="$(cd "$T42_SELF" && pwd -P)"
T42_NATIVE_PATH="$(cd "$T42_NATIVE_PATH" && pwd -P)"
T42_JS_PATH="$(cd "$T42_JS_PATH" && pwd -P)"

NATIVE_STUB="$(type -P true || type -P env)"
test -x "$NATIVE_STUB"
cp "$BIN" "$T42_SELF/octopurs"
chmod +x "$T42_SELF/octopurs"
cat > "$T42_SELF/purjs" <<'EOF'
#!/usr/bin/env sh
exec node "$(dirname "$0")/purjs.js" "$@"
EOF
chmod +x "$T42_SELF/purjs"
echo '// portable stub' > "$T42_SELF/purjs.js"

cp "$NATIVE_STUB" "$T42_NATIVE_PATH/purjs"
chmod +x "$T42_NATIVE_PATH/purjs"
cat > "$T42_JS_PATH/purjs" <<'EOF'
#!/usr/bin/env node
console.log("stub");
EOF
chmod +x "$T42_JS_PATH/purjs"

# 1a. Native binary on PATH wins over portable .js wrapper in selfDir
T42_DOC_NATIVE="$(OCTOPURS_HOME="$ROOT" OCTOPURS_BIN_DIR="" PATH="$T42_NATIVE_PATH:$PATH" "$T42_SELF/octopurs" doctor)"
echo "$T42_DOC_NATIVE" | grep -q "purjs -> $T42_NATIVE_PATH/purjs (native)"

# 1b. Non-native JS script on PATH does NOT override portable wrapper in selfDir
T42_DOC_PORTABLE="$(OCTOPURS_HOME="$ROOT" OCTOPURS_BIN_DIR="" PATH="$T42_JS_PATH:/usr/bin:/bin" "$T42_SELF/octopurs" doctor)"
echo "$T42_DOC_PORTABLE" | grep -q "purjs -> $T42_SELF/purjs (portable)"

# 1c. Explicit OCTOPURS_BIN_DIR always takes precedence over PATH
T42_DOC_OVERRIDE="$(OCTOPURS_HOME="$ROOT" OCTOPURS_BIN_DIR="$T42_SELF" PATH="$T42_NATIVE_PATH:$PATH" "$T42_SELF/octopurs" doctor)"
echo "$T42_DOC_OVERRIDE" | grep -q "purjs -> $T42_SELF/purjs (portable)"

# 1d. Native sibling (<launcher>-native) marks selfDir as native and wins over PATH
cp "$NATIVE_STUB" "$T42_SELF/purjs-native"
chmod +x "$T42_SELF/purjs-native"
T42_DOC_SIBLING="$(OCTOPURS_HOME="$ROOT" OCTOPURS_BIN_DIR="" PATH="$T42_NATIVE_PATH:$PATH" "$T42_SELF/octopurs" doctor)"
echo "$T42_DOC_SIBLING" | grep -q "purjs -> $T42_SELF/purjs (native)"

# 1e. Explicit PURJS_JS=1 disables native detection on launcher script
T42_DOC_FORCE_JS="$(PURJS_JS=1 OCTOPURS_HOME="$ROOT" OCTOPURS_BIN_DIR="" PATH="$T42_JS_PATH:/usr/bin:/bin" "$T42_SELF/octopurs" doctor)"
echo "$T42_DOC_FORCE_JS" | grep -q "purjs -> $T42_SELF/purjs (portable)"

# 2. Pruned js-ffi stdlib cache (Data.UUID + Foreign.Object + Foreign.Object.ST only, no JS.BigInt/Data.DateTime)
#    plus bounded GC verification (must NOT remain at embedded mu's GOGC=-1 / 6 GiB goal).
cat > "$T42_APP/octopurs.toml" <<'EOF'
target = "js"
js_mode = "modular"
trace = false
EOF
cat > "$T42_APP/src/T42Proto.purs" <<'EOF'
module T42Proto (hasOwnMethod, protoIntact) where

import Foreign.Object (Object)

foreign import hasOwnMethod :: forall a. String -> Object a -> Boolean
foreign import protoIntact :: forall a. Object a -> Boolean
EOF
cat > "$T42_APP/src/T42Proto.js" <<'EOF'
export const hasOwnMethod = (k) => (obj) => obj.hasOwnProperty(k);
export const protoIntact = (obj) => Object.getPrototypeOf(obj) === Object.prototype;
EOF
cat > "$T42_APP/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Maybe (fromMaybe)
import Data.UUID as UUID
import Effect (Effect)
import Effect.Console (log)
import Foreign.Object as Obj
import T42Proto (hasOwnMethod, protoIntact)

main :: Effect Unit
main = do
  let obj0 = Obj.empty :: Obj.Object Int
  let obj1 = Obj.insert "__proto__" 7 (Obj.insert "constructor" 8 (Obj.insert "answer" 42 obj0))
  let obj2 = map (_ + 1) obj1
  let ans = fromMaybe 0 (Obj.lookup "answer" obj1)
  let protoVal = fromMaybe 0 (Obj.lookup "__proto__" obj2)
  let ctorVal = fromMaybe 0 (Obj.lookup "constructor" obj2)
  let ok = not (hasOwnMethod "x" obj0) && hasOwnMethod "answer" obj1 && hasOwnMethod "__proto__" obj2 && protoIntact obj0 && protoIntact obj1 && protoIntact obj2
  log ("T42_JS_FFI_OK: " <> UUID.toString UUID.emptyUUID <> " " <> show ans <> " proto=" <> show protoVal <> " ctor=" <> show ctorVal <> " ok=" <> show ok)
EOF

T42_GC_LOG="$T42_DIR/gctrace.log"
T42_OUT="$(OCTOPURS_CACHE_DIR="$T42_CACHE" GODEBUG=gctrace=1 "$BIN" run "$T42_APP" --dev --no-trace 2>"$T42_GC_LOG")"
echo "$T42_OUT"
echo "$T42_OUT" | grep -q "^T42_JS_FFI_OK: 00000000-0000-0000-0000-000000000000 42 proto=8 ctor=9 ok=true$"
test -f "$T42_CACHE/stdlib-corefn/js-ffi/Data.UUID/corefn.json"
test -f "$T42_CACHE/stdlib-corefn/js-ffi/Foreign.Object/corefn.json"
test -f "$T42_CACHE/stdlib-corefn/js-ffi/Foreign.Object.ST/corefn.json"
test ! -e "$T42_CACHE/stdlib-corefn/js-ffi/JS.BigInt/corefn.json"
test ! -e "$T42_CACHE/stdlib-corefn/js-ffi/Data.DateTime/corefn.json"
# Verify Go GC ran with normal GOGC=100 goals (not stuck at 6000 MB / GOGC=-1)
grep -q "gc 1 @" "$T42_GC_LOG"
if grep -E "gc [0-9]+ @.* [4-9][0-9]{3} MB goal" "$T42_GC_LOG" >/dev/null 2>&1; then
  echo "FAIL: octopurs GC goal exceeded 4000 MB on a tiny project (GOGC=-1 leak?):" >&2
  cat "$T42_GC_LOG" >&2
  exit 1
fi
rm -rf "$T42_DIR"
echo "PASS: Test 42 native PATH preference, pruned js-ffi stdlib cache, and bounded GC verified."

echo ""
echo "=== Test 43: Purlog multi-tier analyses (deep capture narrowing, polymorphic On t, octopurs migrate, octopurs lint) ==="
T43_DIR="$TMP_DIR/test43"
mkdir -p "$T43_DIR/deep/src" "$T43_DIR/poly-same/src" "$T43_DIR/poly-browser/src" "$T43_DIR/migrate/src" "$T43_DIR/lint/src"

# 43a. Deep capture narrowing (> level 1: cfg.db.host, cfg.db.port, cfg.meta.region.code)
#      even when sibling fields (cfg.db.handle, cfg.secret) are unserializable Effect Unit!
cat > "$T43_DIR/deep/octopurs.toml" <<'EOF'
target = "go"
trace = false
EOF
cat > "$T43_DIR/deep/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, Rust, call, liftEffect, runMain)

main :: Effect Unit
main = runMain @Go do
  let
    cfg =
      { db: { host: "db.local", port: 5432, handle: pure unit :: Effect Unit }
      , meta: { region: { code: "eu-west", extra: pure unit :: Effect Unit } }
      , sub: { x: 7, y: 8 }
      , secret: pure unit :: Effect Unit
      }
  res <- call @Rust do
    let s = cfg.sub
    pure (cfg.db.host <> ":" <> show cfg.db.port <> "/" <> cfg.meta.region.code <> "/" <> show (s.x + cfg.sub.y))
  liftEffect (log ("T43A_DEEP_CAP_OK: " <> res))
EOF

T43A_INSP="$("$BIN" inspect "$T43_DIR/deep")"
echo "$T43A_INSP" | grep -q "cfg.db.host :: String"
echo "$T43A_INSP" | grep -q "cfg.db.port :: Int"
echo "$T43A_INSP" | grep -q "cfg.meta.region.code :: String"
echo "$T43A_INSP" | grep -q "cfg.sub :: { x :: Int, y :: Int }"
# Prefix subsumption: cfg.sub must subsume cfg.sub.y (cfg.sub.y must NOT appear as a separate capture!)
if echo "$T43A_INSP" | grep -q "cfg.sub.y ::"; then
  echo "FAIL: prefix subsumption failed (cfg.sub.y captured alongside cfg.sub):" >&2
  echo "$T43A_INSP" >&2
  exit 1
fi
T43A_RUN="$("$BIN" run "$T43_DIR/deep" --dev --no-trace)"
echo "$T43A_RUN"
echo "$T43A_RUN" | grep -q "^T43A_DEEP_CAP_OK: db.local:5432/eu-west/15$"
prune_rust_target "$T43_DIR/deep"

# 43b-1. Polymorphic `forall t. On t a` same-target 0-IPC collapse (called only from @Rust -> 0 endpoints!)
cat > "$T43_DIR/poly-same/octopurs.toml" <<'EOF'
target = "rust"
trace = false
EOF
cat > "$T43_DIR/poly-same/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (class CanCall, On, Rust, call, liftEffect, runMain)

polyCompute :: forall t. CanCall t Rust => Int -> On t Int
polyCompute n = call @Rust (pure (n * 3 + 1))

main :: Effect Unit
main = runMain @Rust do
  v <- polyCompute 10
  liftEffect (log ("T43B_POLY_SAME_OK: " <> show v))
EOF

T43B1_INSP="$("$BIN" inspect "$T43_DIR/poly-same")"
echo "$T43B1_INSP" | grep -q "Endpoints (0):"
echo "$T43B1_INSP" | grep -q "Call graph:   (single runtime)"
T43B1_RUN="$("$BIN" run "$T43_DIR/poly-same" --dev --no-trace)"
echo "$T43B1_RUN"
echo "$T43B1_RUN" | grep -q "^T43B_POLY_SAME_OK: 31$"
prune_rust_target "$T43_DIR/poly-same"

# 43b-2. Polymorphic `forall t. On t a` called from @Browser -> exact PUBLIC gateway endpoint + browser -> go edge!
cat > "$T43_DIR/poly-browser/octopurs.toml" <<'EOF'
target = "browser"
server = "go"
trace = false
EOF
cat > "$T43_DIR/poly-browser/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (class CanCall, Browser, On, Server, call, liftEffect, runMain)

polyServerCall :: forall t. CanCall t Server => String -> On t String
polyServerCall s = call @Server (pure ("srv:" <> s))

main :: Effect Unit
main = runMain @Browser do
  r <- polyServerCall "hi"
  liftEffect (log r)
EOF

T43B2_INSP="$("$BIN" inspect "$T43_DIR/poly-browser")"
echo "$T43B2_INSP" | grep -q "\[PUBLIC go#1\]"
echo "$T43B2_INSP" | grep -q "browser -> go"
echo "$T43B2_INSP" | grep -q "Start order:  go -> browser"
"$BIN" build "$T43_DIR/poly-browser" --dev -q

# 43c. Strangler Fig migration planner (`octopurs migrate --to rust` & `--json`)
cat > "$T43_DIR/migrate/octopurs.toml" <<'EOF'
target = "js"
trace = false
EOF
cat > "$T43_DIR/migrate/src/LegacyDb.purs" <<'EOF'
module LegacyDb (rawQuery, loadUser) where

import Prelude
import Effect (Effect)

foreign import rawQuery :: String -> Effect String

loadUser :: String -> Effect String
loadUser uid = rawQuery ("SELECT * FROM users WHERE id = " <> uid)
EOF
cat > "$T43_DIR/migrate/src/LegacyDb.js" <<'EOF'
export const rawQuery = (sql) => () => "row:" + sql;
EOF
cat > "$T43_DIR/migrate/src/PureCalc.purs" <<'EOF'
module PureCalc (score) where

import Prelude

score :: Int -> Int
score x = x * 7 + 3
EOF
cat > "$T43_DIR/migrate/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import LegacyDb as LegacyDb
import PureCalc as PureCalc

main :: Effect Unit
main = do
  u <- LegacyDb.loadUser "42"
  log (u <> " score=" <> show (PureCalc.score 5))
EOF

T43C_TXT="$("$BIN" migrate "$T43_DIR/migrate" --to rust)"
echo "$T43C_TXT"
echo "$T43C_TXT" | grep -q "LegacyDb.rawQuery"
echo "$T43C_TXT" | grep -q "LegacyDb.loadUser"
T43C_JSON="$("$BIN" migrate "$T43_DIR/migrate" --to rust --json)"
node -e '
  const j = JSON.parse(process.argv[1]);
  if (j.target !== "rust") throw new Error("bad target");
  if (j.readyDecls < 1 || j.blockedDecls < 1) throw new Error("bad ready/blocked counts: " + JSON.stringify(j));
  if (!j.leafBlockers.some(b => b.decl === "LegacyDb.rawQuery")) throw new Error("missing LegacyDb.rawQuery blocker");
  if (!j.serializableCuts.some(c => c.callee === "LegacyDb.loadUser" || c.callee === "LegacyDb.rawQuery")) throw new Error("missing serializable cut");
' "$T43C_JSON"

# 43d. Interprocedural distributed lint (`octopurs lint [--strict] [--json]`)
cat > "$T43_DIR/lint/octopurs.toml" <<'EOF'
target = "browser"
server = "go"
trace = false
EOF
cat > "$T43_DIR/lint/src/SqlSink.purs" <<'EOF'
module SqlSink (execRawSql, execSafeId) where

import Effect (Effect)

foreign import execRawSql :: String -> Effect String
foreign import execSafeId :: Int -> Effect String
EOF
cat > "$T43_DIR/lint/src/SqlSink.go" <<'EOF'
package sqlsink

func ExecRawSql(q string) string { return "sql:" + q }
func ExecSafeId(id int64) string { return "safe" }
EOF
cat > "$T43_DIR/lint/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Int as Int
import Data.Maybe (fromMaybe)
import Data.Traversable (traverse)
import Effect (Effect)
import Effect.Console (log)
import Octo (Audience(..), Browser, On, Rust, Server, call, callAndForgetFor, liftEffect, runMain)
import SqlSink as SqlSink

remoteStep :: Int -> On Server Int
remoteStep x = call @Rust (pure (x + 1))

runBatchLoop :: Array Int -> On Server (Array Int)
runBatchLoop xs = traverse remoteStep xs

forwardToSql :: String -> On Server String
forwardToSql raw = liftEffect (SqlSink.execRawSql raw)

validatedSql :: String -> On Server String
validatedSql raw =
  let parsed = fromMaybe 0 (Int.fromString raw)
  in liftEffect (SqlSink.execSafeId parsed)

main :: Effect Unit
main = runMain @Browser do
  let userInput = "untrusted"
  r1 <- call @Server do
    xs <- runBatchLoop [ 1, 2, 3 ]
    q1 <- forwardToSql userInput
    q2 <- validatedSql userInput
    callAndForgetFor All (liftEffect (log userInput))
    pure (q1 <> q2 <> show xs)
  liftEffect (log r1)
EOF

T43D_TXT="$("$BIN" lint "$T43_DIR/lint")"
echo "$T43D_TXT"
echo "$T43D_TXT" | grep -q "\[OctoNPlusOneRpc\]"
echo "$T43D_TXT" | grep -q "\[OctoUntrustedFlow\]"
echo "$T43D_TXT" | grep -q "\[OctoPublicBroadcastTaint\]"
# Validated Int.fromString path must NOT trigger OctoUntrustedFlow on execSafeId
if echo "$T43D_TXT" | grep -q "execSafeId"; then
  echo "FAIL: false positive taint on validated Int.fromString -> execSafeId path!" >&2
  exit 1
fi
# --strict must fail (exit 1) when warnings exist, and pass (exit 0) on clean examples/invoice-pipeline
if "$BIN" lint "$T43_DIR/lint" --strict >/dev/null 2>&1; then
  echo "FAIL: octopurs lint --strict should exit non-zero on findings" >&2
  exit 1
fi
"$BIN" lint "$ROOT/examples/invoice-pipeline" --strict >/dev/null
T43D_JSON="$("$BIN" lint "$T43_DIR/lint" --json)"
node -e '
  const j = JSON.parse(process.argv[1]);
  if (j.warningCount < 3) throw new Error("expected >=3 warnings, got " + j.warningCount);
  const codes = new Set(j.findings.map(f => f.code));
  for (const c of ["OctoNPlusOneRpc", "OctoUntrustedFlow", "OctoPublicBroadcastTaint"]) {
    if (!codes.has(c)) throw new Error("missing code " + c);
  }
' "$T43D_JSON"

rm -rf "$T43_DIR"
echo "PASS: Test 43 Purlog multi-tier analyses verified (deep capture narrowing, polymorphic On t 0-IPC & PUBLIC, octopurs migrate --to/--json, octopurs lint N+1 RPC & taint --strict/--json)."

echo ""
echo "=== Test 44: Cross-entry worker cache, conflict-free JS piggyback/batching, --entries/[entry_groups], and OCTO_MAX_PARALLEL_BACKENDS ==="
T44_PROJ="$TMP_DIR/t44-multi-opt"
T44_WCACHE="$TMP_DIR/t44-worker-cache"
mkdir -p "$T44_PROJ/src/App" "$T44_PROJ/src/Svc"

cat > "$T44_PROJ/octopurs.toml" <<'EOF'
target = "js"
js_mode = "modular"
trace = false

[entries]
api = "App.Api"
worker = "App.Worker"
extra = "App.Extra"
devOnly = "App.DevOnly"

[entry_groups]
prod = "api, worker, extra"
EOF

cat > "$T44_PROJ/src/Svc/GoOp.purs" <<'EOF'
module Svc.GoOp (goTag) where

foreign import goTag :: String -> String
EOF

cat > "$T44_PROJ/src/Svc/GoOp.go" <<'EOF'
package goop

func GoTag(s string) string {
	return "GO_V1(" + s + ")"
}
EOF

cat > "$T44_PROJ/src/Svc/PhpOp.purs" <<'EOF'
module Svc.PhpOp (phpTag, phpExtra) where

foreign import phpTag :: String -> String
foreign import phpExtra :: Int -> String
EOF

cat > "$T44_PROJ/src/Svc/PhpOp.php" <<'EOF'
<?php
declare(strict_types=1);
function phpTag(string $s): string { return "PHP_V1(" . $s . ")"; }
function phpExtra(int $n): string { return "PHP_EXTRA(" . ($n * 3) . ")"; }
EOF

cat > "$T44_PROJ/src/Svc/SharedSvc.purs" <<'EOF'
module Svc.SharedSvc (runGo, runPhp) where

import Prelude
import Octo (Go, JS, On, PHP, call)
import Svc.GoOp as GoOp
import Svc.PhpOp as PhpOp

runGo :: String -> On JS String
runGo s = call @Go (pure (GoOp.goTag s))

runPhp :: String -> On JS String
runPhp s = call @PHP (pure (PhpOp.phpTag s))
EOF

cat > "$T44_PROJ/src/App/Api.purs" <<'EOF'
module App.Api where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, liftEffect, runMain)
import Svc.SharedSvc (runGo, runPhp)

main :: Effect Unit
main = runMain @JS do
  g <- runGo "api"
  p <- runPhp "api"
  liftEffect $ log ("T44_API=" <> g <> "|" <> p)
EOF

cat > "$T44_PROJ/src/App/Worker.purs" <<'EOF'
module App.Worker where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, liftEffect, runMain)
import Svc.SharedSvc (runGo, runPhp)

main :: Effect Unit
main = runMain @JS do
  g <- runGo "worker"
  p <- runPhp "worker"
  liftEffect $ log ("T44_WORKER=" <> g <> "|" <> p)
EOF

cat > "$T44_PROJ/src/App/Extra.purs" <<'EOF'
module App.Extra where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, PHP, call, liftEffect, runMain)
import Svc.PhpOp as PhpOp

main :: Effect Unit
main = runMain @JS do
  p <- call @PHP (pure (PhpOp.phpExtra 7))
  liftEffect $ log ("T44_EXTRA=" <> p)
EOF

cat > "$T44_PROJ/src/App/DevOnly.purs" <<'EOF'
module App.DevOnly where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, liftEffect, runMain)

main :: Effect Unit
main = runMain @JS do
  liftEffect $ log "T44_DEVONLY=OK"
EOF

# 1. Unknown entry in --entries must fail clearly with available entries and groups
set +e
T44_BAD_OUT="$("$BIN" build "$T44_PROJ" --dev --entries nope 2>&1)"
T44_BAD_RC=$?
set -e
test "$T44_BAD_RC" -ne 0
echo "$T44_BAD_OUT" | grep -q "unknown entry 'nope'"
echo "$T44_BAD_OUT" | grep -q "groups: prod"

# 2. Cold --entries prod with OCTO_MAX_PARALLEL_BACKENDS=1 and persistent worker cache:
#    - skips devOnly completely
#    - piggybacks all 3 non-conflicting local JS entries into the single shared JS pool compile (0 separate local JS runs!)
#    - api compiles go + php; worker hits worker cache for BOTH go and php; extra compiles its distinct php slice
T44_COLD_ERR="$(OCTOPURS_WORKER_CACHE_DIR="$T44_WCACHE" OCTO_MAX_PARALLEL_BACKENDS=1 "$BIN" build "$T44_PROJ" --dev --entries prod 2>&1 >/dev/null)"
echo "$T44_COLD_ERR"
! test -d "$T44_PROJ/.octopurs/entries/devOnly"
test -f "$T44_PROJ/.octopurs/entries/api/build-manifest.json"
test -f "$T44_PROJ/.octopurs/entries/worker/build-manifest.json"
test -f "$T44_PROJ/.octopurs/entries/extra/build-manifest.json"
test "$(echo "$T44_COLD_ERR" | grep -c "compiling shared js pool" || true)" -eq 1
test "$(echo "$T44_COLD_ERR" | grep -c "compiling entry-local js" || true)" -eq 0
echo "$T44_COLD_ERR" | grep -q "worker cache hit: go"
echo "$T44_COLD_ERR" | grep -q "worker cache hit: php"

T44_OUT_API="$(OCTO_RUN_DIR="$TMP_DIR/t44-r1" "$BIN" serve "$T44_PROJ" --entry api)"
T44_OUT_WRK="$(OCTO_RUN_DIR="$TMP_DIR/t44-r2" "$BIN" serve "$T44_PROJ" --entry worker)"
T44_OUT_EXT="$(OCTO_RUN_DIR="$TMP_DIR/t44-r3" "$BIN" serve "$T44_PROJ" --entry extra)"
echo "$T44_OUT_API"; echo "$T44_OUT_WRK"; echo "$T44_OUT_EXT"
echo "$T44_OUT_API" | grep -q "^T44_API=GO_V1(api)|PHP_V1(api)$"
echo "$T44_OUT_WRK" | grep -q "^T44_WORKER=GO_V1(worker)|PHP_V1(worker)$"
echo "$T44_OUT_EXT" | grep -q "^T44_EXTRA=PHP_EXTRA(21)$"

# 3. Clean wipe of .octopurs while preserving external OCTOPURS_WORKER_CACHE_DIR:
#    ALL 3 entries must hit the persistent worker cache (0 Go/PHP compiler invocations!)
rm -rf "$T44_PROJ/.octopurs"
T44_CLEAN_ERR="$(OCTOPURS_WORKER_CACHE_DIR="$T44_WCACHE" "$BIN" build "$T44_PROJ" --dev --entries prod 2>&1 >/dev/null)"
echo "$T44_CLEAN_ERR"
test "$(echo "$T44_CLEAN_ERR" | grep -c "worker cache hit: go" || true)" -eq 2
test "$(echo "$T44_CLEAN_ERR" | grep -c "worker cache hit: php" || true)" -eq 3
! echo "$T44_CLEAN_ERR" | grep -q "compiling go"
! echo "$T44_CLEAN_ERR" | grep -q "compiling php"

# 4. Sound invalidation: editing Go FFI (GO_V1 -> GO_V2) MUST miss worker cache on api,
#    recompile Go once, and hit the new worker cache entry on worker!
sed -i.bak 's/GO_V1/GO_V2/' "$T44_PROJ/src/Svc/GoOp.go" && rm -f "$T44_PROJ/src/Svc/GoOp.go.bak"
T44_EDIT_ERR="$(OCTOPURS_WORKER_CACHE_DIR="$T44_WCACHE" "$BIN" build "$T44_PROJ" --dev --entries prod 2>&1 >/dev/null)"
echo "$T44_EDIT_ERR"
echo "$T44_EDIT_ERR" | grep -q "compiling go in parallel"
echo "$T44_EDIT_ERR" | grep -q "worker cache hit: go"
T44_OUT_API2="$(OCTO_RUN_DIR="$TMP_DIR/t44-r4" "$BIN" serve "$T44_PROJ" --entry api)"
T44_OUT_WRK2="$(OCTO_RUN_DIR="$TMP_DIR/t44-r5" "$BIN" serve "$T44_PROJ" --entry worker)"
echo "$T44_OUT_API2" | grep -q "^T44_API=GO_V2(api)|PHP_V1(api)$"
echo "$T44_OUT_WRK2" | grep -q "^T44_WORKER=GO_V2(worker)|PHP_V1(worker)$"

# 5. Incremental edit to a shared entry-local module (SharedSvc.purs):
#    shared JS pool stays up-to-date (0ms), and api + worker compile together in ONE conflict-free local JS batch!
sed -i.bak 's/runGo s = call @Go (pure (GoOp.goTag s))/runGo s = call @Go (pure (GoOp.goTag ("INC:" <> s)))/' "$T44_PROJ/src/Svc/SharedSvc.purs" && rm -f "$T44_PROJ/src/Svc/SharedSvc.purs.bak"
T44_BATCH_ERR="$(OCTOPURS_WORKER_CACHE_DIR="$T44_WCACHE" "$BIN" build "$T44_PROJ" --dev --entries prod 2>&1 >/dev/null)"
echo "$T44_BATCH_ERR"
echo "$T44_BATCH_ERR" | grep -q "compiling entry-local js batch (2 entries"
T44_OUT_API3="$(OCTO_RUN_DIR="$TMP_DIR/t44-r6a" "$BIN" serve "$T44_PROJ" --entry api)"
T44_OUT_WRK3="$(OCTO_RUN_DIR="$TMP_DIR/t44-r6b" "$BIN" serve "$T44_PROJ" --entry worker)"
echo "$T44_OUT_API3" | grep -q "^T44_API=GO_V2(INC:api)|PHP_V1(api)$"
echo "$T44_OUT_WRK3" | grep -q "^T44_WORKER=GO_V2(INC:worker)|PHP_V1(worker)$"

# 6. Explicit --entries devOnly builds ONLY devOnly
"$BIN" build "$T44_PROJ" --dev --entries devOnly -q
T44_OUT_DEV="$(OCTO_RUN_DIR="$TMP_DIR/t44-r6" "$BIN" serve "$T44_PROJ" --entry devOnly)"
echo "$T44_OUT_DEV" | grep -q "^T44_DEVONLY=OK$"

# 7. Release --entries prod activates Purlog multi-root pruning on the shared JS pool
#    and switching to --entry devOnly automatically refreshes the pool (sound .octo-js-roots check)
cat > "$T44_PROJ/src/Svc/DeadHelper.purs" <<'EOF'
module Svc.DeadHelper (liveUsed, deadUnused) where

liveUsed :: String
liveUsed = "LIVE_USED_OK"

deadUnused :: String
deadUnused = "DEAD_SENTINEL_T44"
EOF
cat > "$T44_PROJ/src/App/Api.purs" <<'EOF'
module App.Api where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (JS, liftEffect, runMain)
import Svc.DeadHelper (liveUsed)
import Svc.SharedSvc (runGo, runPhp)

main :: Effect Unit
main = runMain @JS do
  g <- runGo "api"
  p <- runPhp "api"
  liftEffect $ log ("T44_API=" <> g <> "|" <> p <> "|" <> liveUsed)
EOF
T44_REL_ERR="$(OCTOPURS_WORKER_CACHE_DIR="$T44_WCACHE" "$BIN" build "$T44_PROJ" --release --entries prod 2>&1 >/dev/null)"
echo "$T44_REL_ERR"
echo "$T44_REL_ERR" | grep -q "Purlog multi-root: 3 entries"
test "$(cat "$T44_PROJ/.octopurs/shared/js/.octo-js-roots")" = "App.Api,App.Extra,App.Worker"
! grep -rq "DEAD_SENTINEL_T44" "$T44_PROJ/.octopurs/shared/js/" "$T44_PROJ/.octopurs/entries/api/corefn/js/"
T44_REL_API="$(OCTO_RUN_DIR="$TMP_DIR/t44-r7a" "$BIN" serve "$T44_PROJ" --entry api)"
T44_REL_WRK="$(OCTO_RUN_DIR="$TMP_DIR/t44-r7b" "$BIN" serve "$T44_PROJ" --entry worker)"
T44_REL_EXT="$(OCTO_RUN_DIR="$TMP_DIR/t44-r7c" "$BIN" serve "$T44_PROJ" --entry extra)"
echo "$T44_REL_API" | grep -q "^T44_API=GO_V2(INC:api)|PHP_V1(api)|LIVE_USED_OK$"
echo "$T44_REL_WRK" | grep -q "^T44_WORKER=GO_V2(INC:worker)|PHP_V1(worker)$"
echo "$T44_REL_EXT" | grep -q "^T44_EXTRA=PHP_EXTRA(21)$"
# Switching to uncovered entry devOnly in Release must rebuild cleanly without missing modules
"$BIN" build "$T44_PROJ" --release --entry devOnly -q
T44_REL_DEV="$(OCTO_RUN_DIR="$TMP_DIR/t44-r7d" "$BIN" serve "$T44_PROJ" --entry devOnly)"
echo "$T44_REL_DEV" | grep -q "^T44_DEVONLY=OK$"

rm -rf "$T44_PROJ" "$T44_WCACHE"
echo "PASS: Test 44 cross-entry worker cache, shared-pool JS piggyback & Purlog multi-root pruning, conflict-free local batching, --entries/[entry_groups], and bounded parallelism verified."

echo ""
echo "=== Test 45: Per-entry [entry_targets] overrides and trimmed stdlib Go port overlay remapping ==="
T45_PROJ="$TMP_DIR/t45-entry-targets"
mkdir -p "$T45_PROJ/src/App" "$T45_PROJ/src/Svc"

cat > "$T45_PROJ/octopurs.toml" <<'EOF'
target = "js"
js_mode = "modular"
trace = false

[entries]
api = "App.Api"
cli = "App.Cli"

[entry_targets]
api = "go"
EOF

cat > "$T45_PROJ/src/Svc/JsOnly.purs" <<'EOF'
module Svc.JsOnly (jsUpper) where

import Effect.Aff (Aff)
import Effect.Aff.Compat (EffectFnAff, fromEffectFnAff)

foreign import _jsUpper :: String -> EffectFnAff String

jsUpper :: String -> Aff String
jsUpper s = fromEffectFnAff (_jsUpper s)
EOF

cat > "$T45_PROJ/src/Svc/JsOnly.js" <<'EOF'
export const _jsUpper = (s) => (_onError, onSuccess) => {
  onSuccess("JS:" + s.toUpperCase());
  return (_cancelError, _onCancelError, onCancelSuccess) => onCancelSuccess();
};
EOF

cat > "$T45_PROJ/src/Svc/GoOnly.purs" <<'EOF'
module Svc.GoOnly (goTag) where

foreign import goTag :: String -> String
EOF

cat > "$T45_PROJ/src/Svc/GoOnly.go" <<'EOF'
package goonly

func GoTag(s string) string {
	return "GO:" + s
}
EOF

# App.Api runs on Go via [entry_targets], uses trimmed stdlib FFI (Data.String.CodeUnits),
# and offloads an async JS-only FFI module via callAff @JS.
cat > "$T45_PROJ/src/App/Api.purs" <<'EOF'
module App.Api where

import Prelude
import Data.String.CodeUnits as CU
import Effect (Effect)
import Effect.Aff (launchAff_)
import Effect.Class (liftEffect)
import Effect.Console (log)
import Octo (JS)
import Octo.Aff (callAff, fromAff)
import Svc.JsOnly as JsOnly

main :: Effect Unit
main = launchAff_ do
  res <- callAff @JS (fromAff (JsOnly.jsUpper (CU.take 4 "octopurs")))
  liftEffect $ log ("T45_API=" <> res <> "|len=" <> show (CU.length res))
EOF

# App.Cli inherits default target = "js" and offloads a Go-only helper.
cat > "$T45_PROJ/src/App/Cli.purs" <<'EOF'
module App.Cli where

import Prelude
import Effect (Effect)
import Effect.Console (log)
import Octo (Go, JS, call, liftEffect, runMain)
import Svc.GoOnly as GoOnly

main :: Effect Unit
main = runMain @JS do
  res <- call @Go (pure (GoOnly.goTag "cli"))
  liftEffect $ log ("T45_CLI=" <> res)
EOF

# 1. Build both entries together: api orchestrator = go, cli orchestrator = js
PURJS_JS=1 GOWORK=off GOMAXPROCS=2 "$BIN" build "$T45_PROJ" --dev --all-entries -q
grep -E '"IsOrchestrator": true' "$T45_PROJ/.octopurs/entries/api/build-manifest.json" | grep -q '"Target": "go"'
grep -E '"IsOrchestrator": false' "$T45_PROJ/.octopurs/entries/api/build-manifest.json" | grep -q '"Target": "js"'
grep -E '"IsOrchestrator": true' "$T45_PROJ/.octopurs/entries/cli/build-manifest.json" | grep -q '"Target": "js"'
grep -E '"IsOrchestrator": false' "$T45_PROJ/.octopurs/entries/cli/build-manifest.json" | grep -q '"Target": "go"'

T45_API_OUT="$(OCTO_RUN_DIR="$TMP_DIR/t45-api" "$BIN" serve "$T45_PROJ" --entry api)"
T45_CLI_OUT="$(OCTO_RUN_DIR="$TMP_DIR/t45-cli" "$BIN" serve "$T45_PROJ" --entry cli)"
echo "$T45_API_OUT"
echo "$T45_CLI_OUT"
echo "$T45_API_OUT" | grep -q "^T45_API=JS:OCTO|len=7$"
echo "$T45_CLI_OUT" | grep -q "^T45_CLI=GO:cli$"

# 2. Invalid target in [entry_targets] must fail clearly
cat > "$T45_PROJ/octopurs.toml" <<'EOF'
target = "js"

[entries]
api = "App.Api"

[entry_targets]
api = "cobol"
EOF
set +e
T45_BAD_OUT="$("$BIN" build "$T45_PROJ" --dev --entry api 2>&1)"
T45_BAD_RC=$?
set -e
test "$T45_BAD_RC" -ne 0
echo "$T45_BAD_OUT" | grep -qi "cobol"

rm -rf "$T45_PROJ"
echo "PASS: Test 45 per-entry [entry_targets] and trimmed stdlib Go port overlay remapping verified."

echo ""
echo "=== Test 46: First-class @Java (JVM / javapurs) target (Go->Java->Rust mesh, Java entrypoint, --single-target java, .java FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist) ==="
# 46c (always runs, even without javapurs): Zero overhead when unused + Browser -> @Java placement rejection
NO_JAVA_INSP="$("$BIN" inspect "$ROOT/examples/ffi-migration/step-3-polyglot-rust-go")"
if echo "$NO_JAVA_INSP" | grep -qi "java"; then
  echo "FAIL: Java appeared in inspect of a Go+Rust project!" >&2
  exit 1
fi

JAVA_BAD="$TMP_DIR/java-bad-placement"
mkdir -p "$JAVA_BAD/src"
cat > "$JAVA_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Octo (Browser, Java, call, runMain)

main :: Effect Unit
main = runMain @Browser do
  _ <- call @Java (pure 1)
  pure unit
EOF
set +e
JAVA_BAD_OUT="$("$BIN" inspect "$JAVA_BAD" --target browser 2>&1)"
JAVA_BAD_RC=$?
set -e
test "$JAVA_BAD_RC" -ne 0
echo "$JAVA_BAD_OUT" | grep -qE "OctoPlacementError|CanCall"
rm -rf "$JAVA_BAD"

HAVE_JAVA_TOOLCHAIN=0
if { [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/javapurs/javapurs/bin/javapurs" ]] || [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/javapurs/javapurs/bin/javapurs-native" ]] || command -v javapurs >/dev/null 2>&1; }; then
  if command -v java >/dev/null 2>&1 && command -v javac >/dev/null 2>&1; then
    HAVE_JAVA_TOOLCHAIN=1
  fi
fi

if [[ "$HAVE_JAVA_TOOLCHAIN" -eq 1 ]]; then
# 46a: Go -> Java -> Rust direct mesh with .java FFI, Bytes, par2, Resource, callStream, callAndForget, timeout/error, Octo.Aff.fromAff, 0ms cutoff, and dist staging
JAVA_MESH="$TMP_DIR/java-mesh-proj"
mkdir -p "$JAVA_MESH/src"
cat > "$JAVA_MESH/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$JAVA_MESH/src/JavaOps.purs" <<'EOF'
module JavaOps (sha256Hex, jvmFeatureVersion, meanScore, sleepMs) where

import Effect (Effect)
import Octo (Bytes)

foreign import sha256Hex :: Bytes -> String
foreign import jvmFeatureVersion :: Effect Int
foreign import meanScore :: Array Number -> Number
foreign import sleepMs :: Int -> Effect Unit
EOF

cat > "$JAVA_MESH/src/JavaOps.java" <<'EOF'
package ffi;

import java.security.MessageDigest;

public final class JavaOps {
    private JavaOps() {}

    public static String sha256Hex(Object dataObj) {
        byte[] data = (dataObj instanceof byte[] arr) ? arr : new byte[0];
        try {
            byte[] d = MessageDigest.getInstance("SHA-256").digest(data);
            char[] hex = "0123456789abcdef".toCharArray();
            char[] out = new char[d.length * 2];
            for (int i = 0; i < d.length; i++) {
                int v = d[i] & 0xFF;
                out[i * 2] = hex[v >>> 4];
                out[i * 2 + 1] = hex[v & 0x0F];
            }
            return new String(out);
        } catch (Exception e) {
            throw new RuntimeException(e);
        }
    }

    public static int jvmFeatureVersion() {
        return Runtime.version().feature();
    }

    public static double meanScore(Object xsObj) {
        if (xsObj instanceof Object[] arr) {
            if (arr.length == 0) return 0.0;
            double sum = 0.0;
            for (Object item : arr) {
                sum += ((Number) item).doubleValue();
            }
            return sum / arr.length;
        }
        if (xsObj instanceof double[] arr) {
            if (arr.length == 0) return 0.0;
            double sum = 0.0;
            for (double v : arr) sum += v;
            return sum / arr.length;
        }
        return 0.0;
    }

    public static void sleepMs(int ms) {
        if (ms > 0) {
            try {
                Thread.sleep(ms);
            } catch (InterruptedException ie) {
                Thread.currentThread().interrupt();
            }
        }
    }
}
EOF

cat > "$JAVA_MESH/src/RustCheck.purs" <<'EOF'
module RustCheck (xorChecksum) where

import Octo (Bytes)

foreign import xorChecksum :: Int -> Bytes -> Int
EOF

cat > "$JAVA_MESH/src/RustCheck.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
EOF

cat > "$JAVA_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V1"
EOF

cat > "$JAVA_MESH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Time.Duration (Milliseconds(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (delay)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import GoBanner as GoBanner
import JavaOps as JavaOps
import Octo (Bytes, Go, Java, On, Resource, Rust, bytesFromUtf8, bytesLength, call, callAndForget, callStream, emit, liftEffect, par2, resource, runMain, use, withTimeout)
import Octo as Octo
import Octo.Aff (fromAff)
import RustCheck as RustCheck

data JvmTask
  = Direct Int
  | Batch String (Array Number)

warmJavaRes :: Resource Java (Ref.Ref Int)
warmJavaRes = resource "java-warm-counter" (liftEffect (Ref.new 0))

runOnJava :: JvmTask -> Bytes -> On Java { jvmVer :: Int, sha :: String, mean :: Number, affVal :: Int, rustSum :: Int, parSum :: Int, resHit :: Int }
runOnJava task payload = do
  jvmVer <- liftEffect JavaOps.jvmFeatureVersion
  let sha = JavaOps.sha256Hex payload
  ref <- use warmJavaRes
  resHit <- liftEffect (Ref.modify (_ + 1) ref)
  affVal <- fromAff (delay (Milliseconds 5.0) *> pure (bytesLength payload * 2))
  let
    mean = case task of
      Direct _ -> 0.0
      Batch _ xs -> JavaOps.meanScore xs
    mask = case task of
      Direct m -> m
      Batch _ xs -> Array.length xs + 7
  -- Direct Java -> Rust UDS call + concurrent par2
  rustSum <- call @Rust (pure (RustCheck.xorChecksum mask payload))
  Tuple a b <- par2
    (call @Rust (pure (RustCheck.xorChecksum 1 payload)))
    (call @Rust (pure (RustCheck.xorChecksum 2 payload)))
  pure { jvmVer, sha, mean, affVal, rustSum, parSum: a + b, resHit }

main :: Effect Unit
main = runMain @Go do
  let payload = bytesFromUtf8 "hello-java-octopurs"
  r1 <- call @Java (runOnJava (Batch "scores" [ 1.5, 2.5, 5.0 ]) payload)
  r2 <- call @Java (runOnJava (Direct 10) payload)

  -- Credited stream from @Java to @Go
  streamAcc <- liftEffect (Ref.new ([] :: Array String))
  callStream @Java
    (\sink -> do
      emit sink { seq: 1, label: "jvm-a" }
      emit sink { seq: 2, label: "jvm-b" }
      emit sink { seq: 3, label: "jvm-c" }
    )
    (\row -> liftEffect (Ref.modify_ (\xs -> Array.snoc xs (show row.seq <> ":" <> row.label)) streamAcc))
  streamItems <- liftEffect (Ref.read streamAcc)

  -- Fire-and-forget into @Java
  callAndForget @Java (liftEffect (JavaOps.sleepMs 1))

  -- Timeout + error propagation + recovery on @Java
  tRes <- Octo.catch
    (withTimeout 80 (call @Java do
      liftEffect (JavaOps.sleepMs 400)
      pure "NO"))
    (\_ -> pure "TIMED_OUT")
  eRes <- Octo.catch
    (call @Java (Octo.throw "java-boom" :: On Java String))
    (\e -> pure e)
  afterOk <- call @Java (pure (bytesLength payload))

  liftEffect do
    when (r1.rustSum /= r2.rustSum) (Exn.throw "rustSum mismatch")
    when (r1.mean /= 3.0) (Exn.throw ("mean mismatch: " <> show r1.mean))
    when (r1.affVal /= 38) (Exn.throw ("affVal mismatch: " <> show r1.affVal))
    when (r1.resHit /= 1 || r2.resHit /= 2) (Exn.throw "Resource counter mismatch")
    when (tRes /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> tRes))
    when (eRes /= "java-boom") (Exn.throw ("error failed: " <> eRes))
    when (afterOk /= 19) (Exn.throw ("afterOk failed: " <> show afterOk))
    log ("JAVA_MESH_OK[" <> GoBanner.banner <> "]: jvm=" <> show r1.jvmVer
      <> " sha=" <> r1.sha
      <> " mean=" <> show r1.mean
      <> " aff=" <> show r1.affVal
      <> " rustSum=" <> show r1.rustSum
      <> " parSum=" <> show r1.parSum
      <> " res=" <> show r1.resHit <> "," <> show r2.resHit
      <> " stream=" <> intercalate "|" streamItems
      <> " timeout=" <> tRes
      <> " err=" <> eRes
      <> " after=" <> show afterOk)
EOF

JAVA_RUN_DIR="$TMP_DIR/java-mesh-run"
JAVA_MESH_OUT="$(OCTO_RUN_DIR="$JAVA_RUN_DIR" "$BIN" run "$JAVA_MESH" --trace 2>"$TMP_DIR/java-mesh.err")"
echo "$JAVA_MESH_OUT"
echo "$JAVA_MESH_OUT" | grep -q "^JAVA_MESH_OK\[V1\]: jvm=[0-9]* sha=.* mean=3\.0 aff=38 rustSum=.* parSum=.* res=1,2 stream=1:jvm-a|2:jvm-b|3:jvm-c timeout=TIMED_OUT err=java-boom after=19$"
grep -q "\[ipc\] java -> rust#" "$TMP_DIR/java-mesh.err"
grep -q "\[ipc\] go -> java#" "$TMP_DIR/java-mesh.err"

# Verify 0ms early cutoff for Java and Rust when editing Go-only module
cat > "$JAVA_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V2"
EOF
JAVA_INC_OUT="$(OCTO_RUN_DIR="$JAVA_RUN_DIR" "$BIN" run "$JAVA_MESH" --no-trace 2>"$TMP_DIR/java-inc.err")"
echo "$JAVA_INC_OUT" | grep -q "^JAVA_MESH_OK\[V2\]:"
grep -q "slice cache hit: java (0ms)" "$TMP_DIR/java-inc.err"
grep -q "slice cache hit: rust (0ms)" "$TMP_DIR/java-inc.err"

# Verify --release --dist staging and `octopurs serve` with staged octo-java.jar
"$BIN" build "$JAVA_MESH" --release --dist -q
test -f "$JAVA_MESH/.octopurs/dist/runtimes/octo-java.jar"
JAVA_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/java-dist-run" "$BIN" serve "$JAVA_MESH/.octopurs/dist")"
echo "$JAVA_DIST_OUT" | grep -q "^JAVA_MESH_OK\[V2\]:"

# 46b: target = "java" entrypoint calling @Rust directly
JAVA_ENTRY="$TMP_DIR/java-entry-proj"
mkdir -p "$JAVA_ENTRY/src"
cp "$JAVA_MESH/src/RustCheck."* "$JAVA_ENTRY/src/"
cat > "$JAVA_ENTRY/octopurs.toml" <<'EOF'
entry = "Main"
target = "java"
trace = true
EOF
cat > "$JAVA_ENTRY/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Java, Rust, bytesFromUtf8, call, liftEffect, par2, runMain)
import RustCheck as RustCheck

main :: Effect Unit
main = runMain @Java do
  let buf = bytesFromUtf8 "java-calls-rust"
  Tuple s1 s2 <- par2
    (call @Rust (pure (RustCheck.xorChecksum 7 buf)))
    (call @Rust (pure (RustCheck.xorChecksum 42 buf)))
  liftEffect (log ("JAVA_ENTRY_OK: s1=" <> show s1 <> " s2=" <> show s2))
EOF
JAVA_ENTRY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/java-entry-run" "$BIN" run "$JAVA_ENTRY" --trace 2>"$TMP_DIR/java-entry.err")"
echo "$JAVA_ENTRY_OUT"
echo "$JAVA_ENTRY_OUT" | grep -q "^JAVA_ENTRY_OK: s1=[0-9]* s2=[0-9]*$"
grep -q "\[ipc\] java -> rust#" "$TMP_DIR/java-entry.err"

# 46d: --single-target java collapse (0 IPC, pure PureScript across @Go/@Java/@Rust) + octopurs init --targets go,java
JAVA_SINGLE="$TMP_DIR/java-single-proj"
"$BIN" init "$JAVA_SINGLE" --targets go,java,rust >/dev/null
JAVA_SINGLE_OUT="$(OCTO_RUN_DIR="$TMP_DIR/java-single-run" "$BIN" run "$JAVA_SINGLE" --single-target java --no-trace 2>"$TMP_DIR/java-single.err")"
echo "$JAVA_SINGLE_OUT"
echo "$JAVA_SINGLE_OUT" | grep -q "rust got \[java computed 42\]"
grep -q "single-target (java) OK (0 endpoints, 1 runtime, 0 IPC" "$TMP_DIR/java-single.err"

rm -rf "$JAVA_MESH" "$JAVA_RUN_DIR" "$TMP_DIR/java-dist-run" "$JAVA_ENTRY" "$TMP_DIR/java-entry-run" "$JAVA_SINGLE" "$TMP_DIR/java-single-run"
echo "PASS: Test 46 first-class @Java (JVM / javapurs) target verified (Go->Java->Rust mesh, Java entrypoint, --single-target java, .java FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist, zero overhead when unused, and OctoPlacementError)."
else
echo "SKIP (runtime): Java JDK or javapurs not installed; compile-time @Java placement & zero-overhead checks PASSED."
fi

echo ""
echo "=== Test 47: First-class @DotNet (C# + F# / sharpurs) target (Go->DotNet->Rust mesh, DotNet entrypoint, --single-target dotnet, .cs + .fs FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist) ==="
# 47c (always runs, even without sharpurs): Zero overhead when unused + Browser -> @DotNet placement rejection
NO_DOTNET_INSP="$("$BIN" inspect "$ROOT/examples/ffi-migration/step-3-polyglot-rust-go")"
if echo "$NO_DOTNET_INSP" | grep -qi "dotnet"; then
  echo "FAIL: DotNet appeared in inspect of a Go+Rust project!" >&2
  exit 1
fi

DOTNET_BAD="$TMP_DIR/dotnet-bad-placement"
mkdir -p "$DOTNET_BAD/src"
cat > "$DOTNET_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Octo (Browser, DotNet, call, runMain)

main :: Effect Unit
main = runMain @Browser do
  _ <- call @DotNet (pure 1)
  pure unit
EOF
set +e
DOTNET_BAD_OUT="$("$BIN" inspect "$DOTNET_BAD" --target browser 2>&1)"
DOTNET_BAD_RC=$?
set -e
test "$DOTNET_BAD_RC" -ne 0
echo "$DOTNET_BAD_OUT" | grep -qE "OctoPlacementError|CanCall"
rm -rf "$DOTNET_BAD"

HAVE_DOTNET_TOOLCHAIN=0
if { [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/sharpurs/sharpurs/bin/sharpurs" ]] || [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/sharpurs/sharpurs/bin/sharpurs-native" ]] || command -v sharpurs >/dev/null 2>&1; }; then
  if command -v dotnet >/dev/null 2>&1; then
    HAVE_DOTNET_TOOLCHAIN=1
  fi
fi

if [[ "$HAVE_DOTNET_TOOLCHAIN" -eq 1 ]]; then
# 47a: Go -> DotNet (C# + F# FFI) -> Rust direct mesh, Bytes, par2, Resource, callStream, callAndForget, timeout/error, Octo.Aff.fromAff, 0ms cutoff, and dist staging
DOTNET_MESH="$TMP_DIR/dotnet-mesh-proj"
mkdir -p "$DOTNET_MESH/src"
cat > "$DOTNET_MESH/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$DOTNET_MESH/src/CsOps.purs" <<'EOF'
module CsOps (sha256Hex, dotnetMajor, sleepMs) where

import Effect (Effect)
import Octo (Bytes)

foreign import sha256Hex :: Bytes -> String
foreign import dotnetMajor :: Effect Int
foreign import sleepMs :: Int -> Effect Unit
EOF

cat > "$DOTNET_MESH/src/CsOps.cs" <<'EOF'
using System;
using System.Security.Cryptography;
using System.Threading;

namespace CsOps;

public static class FFI
{
    public static string Sha256Hex(byte[] data) =>
        Convert.ToHexString(SHA256.HashData(data ?? Array.Empty<byte>())).ToLowerInvariant();

    public static int DotnetMajor() => Environment.Version.Major;

    public static void SleepMs(int ms)
    {
        if (ms > 0) Thread.Sleep(ms);
    }
}
EOF

cat > "$DOTNET_MESH/src/FsOps.purs" <<'EOF'
module FsOps (meanScore, tagPayload) where

import Octo (Bytes)

foreign import meanScore :: Array Number -> Number
foreign import tagPayload :: String -> Bytes -> String
EOF

cat > "$DOTNET_MESH/src/FsOps.fs" <<'EOF'
module FsOps

let meanScore (xs: float[]) : float =
    if xs.Length = 0 then 0.0
    else
        let mutable total = 0.0
        for x in xs do
            total <- total + x
        total / float xs.Length

let tagPayload (prefix: string) (data: byte[]) : string =
    sprintf "%s:%d" prefix data.Length
EOF

cat > "$DOTNET_MESH/src/RustCheck.purs" <<'EOF'
module RustCheck (xorChecksum) where

import Octo (Bytes)

foreign import xorChecksum :: Int -> Bytes -> Int
EOF

cat > "$DOTNET_MESH/src/RustCheck.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
EOF

cat > "$DOTNET_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V1"
EOF

cat > "$DOTNET_MESH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import CsOps as CsOps
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Time.Duration (Milliseconds(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (delay)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import FsOps as FsOps
import GoBanner as GoBanner
import Octo (Bytes, DotNet, Go, On, Resource, Rust, bytesFromUtf8, bytesLength, call, callAndForget, callStream, emit, liftEffect, par2, resource, runMain, use, withTimeout)
import Octo as Octo
import Octo.Aff (fromAff)
import RustCheck as RustCheck

data NetTask
  = Direct Int
  | Batch String (Array Number)

warmNetRes :: Resource DotNet (Ref.Ref Int)
warmNetRes = resource "dotnet-warm-counter" (liftEffect (Ref.new 0))

runOnDotNet :: NetTask -> Bytes -> On DotNet { netVer :: Int, sha :: String, fsTag :: String, mean :: Number, affVal :: Int, rustSum :: Int, parSum :: Int, resHit :: Int }
runOnDotNet task payload = do
  netVer <- liftEffect CsOps.dotnetMajor
  let sha = CsOps.sha256Hex payload
  let fsTag = FsOps.tagPayload "fs" payload
  ref <- use warmNetRes
  resHit <- liftEffect (Ref.modify (_ + 1) ref)
  affVal <- fromAff (delay (Milliseconds 5.0) *> pure (bytesLength payload * 2))
  let
    mean = case task of
      Direct _ -> 0.0
      Batch _ xs -> FsOps.meanScore xs
    mask = case task of
      Direct m -> m
      Batch _ xs -> Array.length xs + 7
  -- Direct DotNet -> Rust UDS call + concurrent par2
  rustSum <- call @Rust (pure (RustCheck.xorChecksum mask payload))
  Tuple a b <- par2
    (call @Rust (pure (RustCheck.xorChecksum 1 payload)))
    (call @Rust (pure (RustCheck.xorChecksum 2 payload)))
  pure { netVer, sha, fsTag, mean, affVal, rustSum, parSum: a + b, resHit }

main :: Effect Unit
main = runMain @Go do
  let payload = bytesFromUtf8 "hello-dotnet-octopurs"
  r1 <- call @DotNet (runOnDotNet (Batch "scores" [ 1.5, 2.5, 5.0 ]) payload)
  r2 <- call @DotNet (runOnDotNet (Direct 10) payload)

  -- Credited stream from @DotNet to @Go
  streamAcc <- liftEffect (Ref.new ([] :: Array String))
  callStream @DotNet
    (\sink -> do
      emit sink { seq: 1, label: "net-a" }
      emit sink { seq: 2, label: "net-b" }
      emit sink { seq: 3, label: "net-c" }
    )
    (\row -> liftEffect (Ref.modify_ (\xs -> Array.snoc xs (show row.seq <> ":" <> row.label)) streamAcc))
  streamItems <- liftEffect (Ref.read streamAcc)

  -- Fire-and-forget into @DotNet
  callAndForget @DotNet (liftEffect (CsOps.sleepMs 1))

  -- Timeout + error propagation + recovery on @DotNet
  tRes <- Octo.catch
    (withTimeout 80 (call @DotNet do
      liftEffect (CsOps.sleepMs 400)
      pure "NO"))
    (\_ -> pure "TIMED_OUT")
  eRes <- Octo.catch
    (call @DotNet (Octo.throw "dotnet-boom" :: On DotNet String))
    (\e -> pure e)
  afterOk <- call @DotNet (pure (bytesLength payload))

  liftEffect do
    when (r1.rustSum /= r2.rustSum) (Exn.throw "rustSum mismatch")
    when (r1.mean /= 3.0) (Exn.throw ("mean mismatch: " <> show r1.mean))
    when (r1.fsTag /= "fs:21") (Exn.throw ("fsTag mismatch: " <> r1.fsTag))
    when (r1.affVal /= 42) (Exn.throw ("affVal mismatch: " <> show r1.affVal))
    when (r1.resHit /= 1 || r2.resHit /= 2) (Exn.throw "Resource counter mismatch")
    when (tRes /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> tRes))
    when (eRes /= "dotnet-boom") (Exn.throw ("error failed: " <> eRes))
    when (afterOk /= 21) (Exn.throw ("afterOk failed: " <> show afterOk))
    log ("DOTNET_MESH_OK[" <> GoBanner.banner <> "]: net=" <> show r1.netVer
      <> " sha=" <> r1.sha
      <> " fs=" <> r1.fsTag
      <> " mean=" <> show r1.mean
      <> " aff=" <> show r1.affVal
      <> " rustSum=" <> show r1.rustSum
      <> " parSum=" <> show r1.parSum
      <> " res=" <> show r1.resHit <> "," <> show r2.resHit
      <> " stream=" <> intercalate "|" streamItems
      <> " timeout=" <> tRes
      <> " err=" <> eRes
      <> " after=" <> show afterOk)
EOF

DOTNET_RUN_DIR="$TMP_DIR/dotnet-mesh-run"
DOTNET_MESH_OUT="$(OCTO_RUN_DIR="$DOTNET_RUN_DIR" "$BIN" run "$DOTNET_MESH" --trace 2>"$TMP_DIR/dotnet-mesh.err")"
echo "$DOTNET_MESH_OUT"
echo "$DOTNET_MESH_OUT" | grep -q "^DOTNET_MESH_OK\[V1\]: net=[0-9]* sha=.* fs=fs:21 mean=3\.0 aff=42 rustSum=.* parSum=.* res=1,2 stream=1:net-a|2:net-b|3:net-c timeout=TIMED_OUT err=dotnet-boom after=21$"
grep -q "\[ipc\] dotnet -> rust#" "$TMP_DIR/dotnet-mesh.err"
grep -q "\[ipc\] go -> dotnet#" "$TMP_DIR/dotnet-mesh.err"

# Verify 0ms early cutoff for DotNet and Rust when editing Go-only module
cat > "$DOTNET_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V2"
EOF
DOTNET_INC_OUT="$(OCTO_RUN_DIR="$DOTNET_RUN_DIR" "$BIN" run "$DOTNET_MESH" --no-trace 2>"$TMP_DIR/dotnet-inc.err")"
echo "$DOTNET_INC_OUT" | grep -q "^DOTNET_MESH_OK\[V2\]:"
grep -q "slice cache hit: dotnet (0ms)" "$TMP_DIR/dotnet-inc.err"
grep -q "slice cache hit: rust (0ms)" "$TMP_DIR/dotnet-inc.err"

# Verify --release --dist staging and `octopurs serve` with staged dotnet/ (including FFI.FSharp.dll)
"$BIN" build "$DOTNET_MESH" --release --dist -q
test -f "$DOTNET_MESH/.octopurs/dist/runtimes/dotnet/octo-dotnet.dll"
test -f "$DOTNET_MESH/.octopurs/dist/runtimes/dotnet/FFI.FSharp.dll"
DOTNET_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/dotnet-dist-run" "$BIN" serve "$DOTNET_MESH/.octopurs/dist")"
echo "$DOTNET_DIST_OUT" | grep -q "^DOTNET_MESH_OK\[V2\]:"

# 47b: target = "dotnet" entrypoint calling @Rust directly
DOTNET_ENTRY="$TMP_DIR/dotnet-entry-proj"
mkdir -p "$DOTNET_ENTRY/src"
cp "$DOTNET_MESH/src/RustCheck."* "$DOTNET_ENTRY/src/"
cat > "$DOTNET_ENTRY/octopurs.toml" <<'EOF'
entry = "Main"
target = "dotnet"
trace = true
EOF
cat > "$DOTNET_ENTRY/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (DotNet, Rust, bytesFromUtf8, call, liftEffect, par2, runMain)
import RustCheck as RustCheck

main :: Effect Unit
main = runMain @DotNet do
  let buf = bytesFromUtf8 "dotnet-calls-rust"
  Tuple s1 s2 <- par2
    (call @Rust (pure (RustCheck.xorChecksum 7 buf)))
    (call @Rust (pure (RustCheck.xorChecksum 42 buf)))
  liftEffect (log ("DOTNET_ENTRY_OK: s1=" <> show s1 <> " s2=" <> show s2))
EOF
DOTNET_ENTRY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/dotnet-entry-run" "$BIN" run "$DOTNET_ENTRY" --trace 2>"$TMP_DIR/dotnet-entry.err")"
echo "$DOTNET_ENTRY_OUT"
echo "$DOTNET_ENTRY_OUT" | grep -q "^DOTNET_ENTRY_OK: s1=[0-9]* s2=[0-9]*$"
grep -q "\[ipc\] dotnet -> rust#" "$TMP_DIR/dotnet-entry.err"

# 47d: --single-target dotnet collapse (0 IPC) + octopurs init --targets go,dotnet,rust
DOTNET_SINGLE="$TMP_DIR/dotnet-single-proj"
"$BIN" init "$DOTNET_SINGLE" --targets go,dotnet,rust >/dev/null
DOTNET_SINGLE_OUT="$(OCTO_RUN_DIR="$TMP_DIR/dotnet-single-run" "$BIN" run "$DOTNET_SINGLE" --single-target dotnet --no-trace 2>"$TMP_DIR/dotnet-single.err")"
echo "$DOTNET_SINGLE_OUT"
echo "$DOTNET_SINGLE_OUT" | grep -q "rust got \[dotnet computed 42\]"
grep -q "single-target (dotnet) OK (0 endpoints, 1 runtime, 0 IPC" "$TMP_DIR/dotnet-single.err"

rm -rf "$DOTNET_MESH" "$DOTNET_RUN_DIR" "$TMP_DIR/dotnet-dist-run" "$DOTNET_ENTRY" "$TMP_DIR/dotnet-entry-run" "$DOTNET_SINGLE" "$TMP_DIR/dotnet-single-run"
echo "PASS: Test 47 first-class @DotNet (C# + F# / sharpurs) target verified (Go->DotNet->Rust mesh, DotNet entrypoint, --single-target dotnet, .cs + .fs FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist, zero overhead when unused, and OctoPlacementError)."
else
echo "SKIP (runtime): .NET SDK or sharpurs not installed; compile-time @DotNet placement & zero-overhead checks PASSED."
fi

echo ""
echo "=== Test 48: First-class @Ruby (Ruby 3.3+/4.x + YJIT / puruby) target (Go->Ruby->Rust mesh, Ruby entrypoint, --single-target ruby, .rb FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist) ==="
# 48c (always runs, even without puruby): Zero overhead when unused + Browser -> @Ruby placement rejection
NO_RUBY_INSP="$("$BIN" inspect "$ROOT/examples/ffi-migration/step-3-polyglot-rust-go")"
if echo "$NO_RUBY_INSP" | grep -qi "ruby"; then
  echo "FAIL: Ruby appeared in inspect of a Go+Rust project!" >&2
  exit 1
fi

RUBY_BAD="$TMP_DIR/ruby-bad-placement"
mkdir -p "$RUBY_BAD/src"
cat > "$RUBY_BAD/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Effect (Effect)
import Octo (Browser, Ruby, call, runMain)

main :: Effect Unit
main = runMain @Browser do
  _ <- call @Ruby (pure 1)
  pure unit
EOF
set +e
RUBY_BAD_OUT="$("$BIN" inspect "$RUBY_BAD" --target browser 2>&1)"
RUBY_BAD_RC=$?
set -e
test "$RUBY_BAD_RC" -ne 0
echo "$RUBY_BAD_OUT" | grep -qE "OctoPlacementError|CanCall"
rm -rf "$RUBY_BAD"

HAVE_RUBY_TOOLCHAIN=0
if { [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/puruby/puruby/bin/puruby" ]] || [[ -x "${OCTOPURS_HTDOCS:-/Users/0x1/Documents/htdocs}/puruby/puruby/bin/puruby-native" ]] || command -v puruby >/dev/null 2>&1; }; then
  if command -v ruby >/dev/null 2>&1 && ruby -e 'exit(Gem::Version.new(RUBY_VERSION) >= Gem::Version.new("3.3.0") ? 0 : 1)' >/dev/null 2>&1; then
    HAVE_RUBY_TOOLCHAIN=1
  fi
fi

if [[ "$HAVE_RUBY_TOOLCHAIN" -eq 1 ]]; then
# 48a: Go -> Ruby -> Rust direct mesh with .rb FFI, Bytes, par2, Resource, callStream, callAndForget, timeout/error, Octo.Aff.fromAff, 0ms cutoff, and dist staging
RUBY_MESH="$TMP_DIR/ruby-mesh-proj"
mkdir -p "$RUBY_MESH/src"
cat > "$RUBY_MESH/octopurs.toml" <<'EOF'
entry = "Main"
target = "go"
trace = true
EOF

cat > "$RUBY_MESH/src/RubyOps.purs" <<'EOF'
module RubyOps (sha256Hex, rubyMajorVersion, meanScore, sleepMs) where

import Effect (Effect)
import Octo (Bytes)

foreign import sha256Hex :: Bytes -> String
foreign import rubyMajorVersion :: Effect Int
foreign import meanScore :: Array Number -> Number
foreign import sleepMs :: Int -> Effect Unit
EOF

cat > "$RUBY_MESH/src/RubyOps.rb" <<'EOF'
# frozen_string_literal: true

require "digest"

def sha256_hex(data)
  raw = data.is_a?(::String) ? data.b : data.to_s.b
  ::Digest::SHA256.hexdigest(raw)
end

def ruby_major_version
  ::RUBY_VERSION.split(".")[0].to_i
end

def mean_score(xs)
  return 0.0 if xs.nil? || xs.empty?

  sum = 0.0
  xs.each { |v| sum += v.to_f }
  sum / xs.length
end

def sleep_ms(ms)
  ::Kernel.sleep(ms.to_f / 1000.0) if ms.to_i > 0
  nil
end
EOF

cat > "$RUBY_MESH/src/RustCheck.purs" <<'EOF'
module RustCheck (xorChecksum) where

import Octo (Bytes)

foreign import xorChecksum :: Int -> Bytes -> Int
EOF

cat > "$RUBY_MESH/src/RustCheck.rs" <<'EOF'
#![allow(non_snake_case)]

pub fn xorChecksum(mask: i64, data: &[u8]) -> i64 {
    let m = (mask & 0xff) as u8;
    data.iter().fold(0i64, |acc, &b| (acc + ((b ^ m) as i64)) & 0x7fff_ffff)
}
EOF

cat > "$RUBY_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V1"
EOF

cat > "$RUBY_MESH/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Array as Array
import Data.Foldable (intercalate)
import Data.Time.Duration (Milliseconds(..))
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Aff (delay)
import Effect.Console (log)
import Effect.Exception as Exn
import Effect.Ref as Ref
import GoBanner as GoBanner
import Octo (Bytes, Go, On, Resource, Ruby, Rust, bytesFromUtf8, bytesLength, call, callAndForget, callStream, emit, liftEffect, par2, resource, runMain, use, withTimeout)
import Octo as Octo
import Octo.Aff (fromAff)
import RubyOps as RubyOps
import RustCheck as RustCheck

data RbTask
  = Direct Int
  | Batch String (Array Number)

warmRubyRes :: Resource Ruby (Ref.Ref Int)
warmRubyRes = resource "ruby-warm-counter" (liftEffect (Ref.new 0))

runOnRuby :: RbTask -> Bytes -> On Ruby { rbVer :: Int, sha :: String, mean :: Number, affVal :: Int, rustSum :: Int, parSum :: Int, resHit :: Int }
runOnRuby task payload = do
  rbVer <- liftEffect RubyOps.rubyMajorVersion
  let sha = RubyOps.sha256Hex payload
  ref <- use warmRubyRes
  resHit <- liftEffect (Ref.modify (_ + 1) ref)
  affVal <- fromAff (delay (Milliseconds 5.0) *> pure (bytesLength payload * 2))
  let
    mean = case task of
      Direct _ -> 0.0
      Batch _ xs -> RubyOps.meanScore xs
    mask = case task of
      Direct m -> m
      Batch _ xs -> Array.length xs + 7
  -- Direct Ruby -> Rust UDS call + concurrent par2
  rustSum <- call @Rust (pure (RustCheck.xorChecksum mask payload))
  Tuple a b <- par2
    (call @Rust (pure (RustCheck.xorChecksum 1 payload)))
    (call @Rust (pure (RustCheck.xorChecksum 2 payload)))
  pure { rbVer, sha, mean, affVal, rustSum, parSum: a + b, resHit }

main :: Effect Unit
main = runMain @Go do
  let payload = bytesFromUtf8 "hello-ruby-octopurs"
  r1 <- call @Ruby (runOnRuby (Batch "scores" [ 1.5, 2.5, 5.0 ]) payload)
  r2 <- call @Ruby (runOnRuby (Direct 10) payload)

  -- Credited stream from @Ruby to @Go
  streamAcc <- liftEffect (Ref.new ([] :: Array String))
  callStream @Ruby
    (\sink -> do
      emit sink { seq: 1, label: "rb-a" }
      emit sink { seq: 2, label: "rb-b" }
      emit sink { seq: 3, label: "rb-c" }
    )
    (\row -> liftEffect (Ref.modify_ (\xs -> Array.snoc xs (show row.seq <> ":" <> row.label)) streamAcc))
  streamItems <- liftEffect (Ref.read streamAcc)

  -- Fire-and-forget into @Ruby
  callAndForget @Ruby (liftEffect (RubyOps.sleepMs 1))

  -- Timeout + error propagation + recovery on @Ruby
  tRes <- Octo.catch
    (withTimeout 80 (call @Ruby do
      liftEffect (RubyOps.sleepMs 400)
      pure "NO"))
    (\_ -> pure "TIMED_OUT")
  eRes <- Octo.catch
    (call @Ruby (Octo.throw "ruby-boom" :: On Ruby String))
    (\e -> pure e)
  afterOk <- call @Ruby (pure (bytesLength payload))

  liftEffect do
    when (r1.rustSum /= r2.rustSum) (Exn.throw "rustSum mismatch")
    when (r1.mean /= 3.0) (Exn.throw ("mean mismatch: " <> show r1.mean))
    when (r1.affVal /= 38) (Exn.throw ("affVal mismatch: " <> show r1.affVal))
    when (r1.resHit /= 1 || r2.resHit /= 2) (Exn.throw "Resource counter mismatch")
    when (tRes /= "TIMED_OUT") (Exn.throw ("timeout failed: " <> tRes))
    when (eRes /= "ruby-boom") (Exn.throw ("error failed: " <> eRes))
    when (afterOk /= 19) (Exn.throw ("afterOk failed: " <> show afterOk))
    log ("RUBY_MESH_OK[" <> GoBanner.banner <> "]: rb=" <> show r1.rbVer
      <> " sha=" <> r1.sha
      <> " mean=" <> show r1.mean
      <> " aff=" <> show r1.affVal
      <> " rustSum=" <> show r1.rustSum
      <> " parSum=" <> show r1.parSum
      <> " res=" <> show r1.resHit <> "," <> show r2.resHit
      <> " stream=" <> intercalate "|" streamItems
      <> " timeout=" <> tRes
      <> " err=" <> eRes
      <> " after=" <> show afterOk)
EOF

RUBY_RUN_DIR="$TMP_DIR/ruby-mesh-run"
RUBY_MESH_OUT="$(OCTO_RUN_DIR="$RUBY_RUN_DIR" "$BIN" run "$RUBY_MESH" --trace 2>"$TMP_DIR/ruby-mesh.err")"
echo "$RUBY_MESH_OUT"
echo "$RUBY_MESH_OUT" | grep -q "^RUBY_MESH_OK\[V1\]: rb=[0-9]* sha=.* mean=3\.0 aff=38 rustSum=.* parSum=.* res=1,2 stream=1:rb-a|2:rb-b|3:rb-c timeout=TIMED_OUT err=ruby-boom after=19$"
grep -q "\[ipc\] ruby -> rust#" "$TMP_DIR/ruby-mesh.err"
grep -q "\[ipc\] go -> ruby#" "$TMP_DIR/ruby-mesh.err"

# Verify 0ms early cutoff for Ruby and Rust when editing Go-only module
cat > "$RUBY_MESH/src/GoBanner.purs" <<'EOF'
module GoBanner (banner) where

banner :: String
banner = "V2"
EOF
RUBY_INC_OUT="$(OCTO_RUN_DIR="$RUBY_RUN_DIR" "$BIN" run "$RUBY_MESH" --no-trace 2>"$TMP_DIR/ruby-inc.err")"
echo "$RUBY_INC_OUT" | grep -q "^RUBY_MESH_OK\[V2\]:"
grep -q "slice cache hit: ruby (0ms)" "$TMP_DIR/ruby-inc.err"
grep -q "slice cache hit: rust (0ms)" "$TMP_DIR/ruby-inc.err"

# Verify --release --dist staging and `octopurs serve` with staged runtimes/octo-ruby.bundle.rb
"$BIN" build "$RUBY_MESH" --release --dist -q
test -f "$RUBY_MESH/.octopurs/dist/runtimes/octo-ruby.bundle.rb"
RUBY_DIST_OUT="$(OCTO_RUN_DIR="$TMP_DIR/ruby-dist-run" "$BIN" serve "$RUBY_MESH/.octopurs/dist")"
echo "$RUBY_DIST_OUT" | grep -q "^RUBY_MESH_OK\[V2\]:"

# 48b: target = "ruby" entrypoint calling @Rust directly
RUBY_ENTRY="$TMP_DIR/ruby-entry-proj"
mkdir -p "$RUBY_ENTRY/src"
cp "$RUBY_MESH/src/RustCheck."* "$RUBY_ENTRY/src/"
cat > "$RUBY_ENTRY/octopurs.toml" <<'EOF'
entry = "Main"
target = "ruby"
trace = true
EOF
cat > "$RUBY_ENTRY/src/Main.purs" <<'EOF'
module Main where

import Prelude
import Data.Tuple (Tuple(..))
import Effect (Effect)
import Effect.Console (log)
import Octo (Ruby, Rust, bytesFromUtf8, call, liftEffect, par2, runMain)
import RustCheck as RustCheck

main :: Effect Unit
main = runMain @Ruby do
  let buf = bytesFromUtf8 "ruby-calls-rust"
  Tuple s1 s2 <- par2
    (call @Rust (pure (RustCheck.xorChecksum 7 buf)))
    (call @Rust (pure (RustCheck.xorChecksum 42 buf)))
  liftEffect (log ("RUBY_ENTRY_OK: s1=" <> show s1 <> " s2=" <> show s2))
EOF
RUBY_ENTRY_OUT="$(OCTO_RUN_DIR="$TMP_DIR/ruby-entry-run" "$BIN" run "$RUBY_ENTRY" --trace 2>"$TMP_DIR/ruby-entry.err")"
echo "$RUBY_ENTRY_OUT"
echo "$RUBY_ENTRY_OUT" | grep -q "^RUBY_ENTRY_OK: s1=[0-9]* s2=[0-9]*$"
grep -q "\[ipc\] ruby -> rust#" "$TMP_DIR/ruby-entry.err"

# 48d: --single-target ruby collapse (0 IPC) + octopurs init --targets go,ruby,rust
RUBY_SINGLE="$TMP_DIR/ruby-single-proj"
"$BIN" init "$RUBY_SINGLE" --targets go,ruby,rust >/dev/null
RUBY_SINGLE_OUT="$(OCTO_RUN_DIR="$TMP_DIR/ruby-single-run" "$BIN" run "$RUBY_SINGLE" --single-target ruby --no-trace 2>"$TMP_DIR/ruby-single.err")"
echo "$RUBY_SINGLE_OUT"
echo "$RUBY_SINGLE_OUT" | grep -q "rust got \[ruby computed 42\]"
grep -q "single-target (ruby) OK (0 endpoints, 1 runtime, 0 IPC" "$TMP_DIR/ruby-single.err"

rm -rf "$RUBY_MESH" "$RUBY_RUN_DIR" "$TMP_DIR/ruby-dist-run" "$RUBY_ENTRY" "$TMP_DIR/ruby-entry-run" "$RUBY_SINGLE" "$TMP_DIR/ruby-single-run"
echo "PASS: Test 48 first-class @Ruby (Ruby 3.3+/4.x + YJIT / puruby) target verified (Go->Ruby->Rust mesh, Ruby entrypoint, --single-target ruby, .rb FFI, Bytes, par2, Resource, callStream, timeout/error, Octo.Aff.fromAff, 0ms cutoff, dist, zero overhead when unused, and OctoPlacementError)."
else
echo "SKIP (runtime): Ruby 3.3+ or puruby not installed; compile-time @Ruby placement & zero-overhead checks PASSED."
fi

echo ""
echo "All 48 octopurs test suites passed!"
