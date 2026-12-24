#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

PORT="${OCTO_TEST_PORT:-18080}"
RUN_DIR="$(mktemp -d /tmp/octopurs-fullstack.XXXXXX)"
SERVER_PID=""
cleanup() {
  if [[ -n "$SERVER_PID" ]]; then
    kill -TERM "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$RUN_DIR"
}
trap cleanup EXIT

"$BIN" build "$EXAMPLE_DIR" -q
OCTO_RUN_DIR="$RUN_DIR" OCTO_HTTP_ADDR="127.0.0.1:${PORT}" "$BIN" serve "$EXAMPLE_DIR" &
SERVER_PID=$!

for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:${PORT}/healthz" >/dev/null 2>&1; then
    break
  fi
  sleep 0.15
done

echo "[fullstack-browser] running compiled browser bundle over binary HTTP against Go -> Rust..."
node --input-type=module -e "
globalThis.__OCTO_API_BASE = 'http://127.0.0.1:${PORT}';
await import('${EXAMPLE_DIR}/.octopurs/public/browser.bundle.mjs');
await new Promise(r => setTimeout(r, 250));
"
