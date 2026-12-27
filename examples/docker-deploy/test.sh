#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

RUN_DIR="$(mktemp -d /tmp/octopurs-docker-deploy.XXXXXX)"
trap 'rm -rf "$RUN_DIR"' EXIT

"$BIN" build "$EXAMPLE_DIR" --release --dist -q
OCTO_RUN_DIR="$RUN_DIR" exec "$BIN" serve "$EXAMPLE_DIR/.octopurs/dist"
