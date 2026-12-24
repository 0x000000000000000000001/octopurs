#!/usr/bin/env bash
set -euo pipefail

EXAMPLE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$EXAMPLE_DIR/../.." && pwd)"
BIN="$ROOT/bin/octopurs"

if [[ ! -x "$BIN" ]]; then
  make -C "$ROOT" build
fi

if [[ ! -d "$EXAMPLE_DIR/node_modules/ms" ]]; then
  (cd "$EXAMPLE_DIR" && npm install --no-audit --no-fund)
fi

if [[ ! -f "$EXAMPLE_DIR/vendor/autoload.php" ]]; then
  COMPOSER_BIN="$(command -v composer || true)"
  if [[ -n "$COMPOSER_BIN" ]]; then
    (cd "$EXAMPLE_DIR" && "$COMPOSER_BIN" install --no-interaction --no-progress)
  else
    COMPOSER_PHAR="${HOME}/.cache/octopurs/composer.phar"
    mkdir -p "$(dirname "$COMPOSER_PHAR")"
    if [[ ! -f "$COMPOSER_PHAR" ]]; then
      echo "[ecosystem-packages] downloading composer.phar to $COMPOSER_PHAR..." >&2
      curl -fsSL https://getcomposer.org/composer-stable.phar -o "$COMPOSER_PHAR"
    fi
    (cd "$EXAMPLE_DIR" && php "$COMPOSER_PHAR" install --no-interaction --no-progress)
  fi
fi

exec "$BIN" run "$EXAMPLE_DIR" --trace
