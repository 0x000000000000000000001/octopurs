#!/usr/bin/env bash
set -euo pipefail

# Turnkey installer for octopurs standalone release bundles.
# Examples:
#   curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | sh
#   ./install.sh --from-archive dist/octopurs-0.3.0-darwin-arm64-portable.tar.gz --prefix ~/.octopurs

REPO="${OCTOPURS_REPO:-0x000000000000000000001/octopurs}"
PREFIX="${OCTOPURS_PREFIX:-$HOME/.octopurs}"
VERSION="${OCTOPURS_VERSION:-latest}"
MODE="${OCTOPURS_MODE:-portable}"
FROM_ARCHIVE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --prefix)
      PREFIX="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    --mode)
      MODE="$2"
      shift 2
      ;;
    --from-archive)
      FROM_ARCHIVE="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--prefix DIR] [--version vX.Y.Z|latest] [--mode portable|native] [--from-archive PATH]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  arm64|aarch64) ARCH="arm64" ;;
  *)
    echo "Unsupported architecture: $ARCH" >&2
    exit 1
    ;;
esac

TMP_DIR="$(mktemp -d /tmp/octopurs-install.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

ARCHIVE_PATH="$FROM_ARCHIVE"
if [[ -z "$ARCHIVE_PATH" ]]; then
  if [[ "$VERSION" == "latest" ]]; then
    VERSION="$(curl -fsSL "https://api.github.com/repos/${REPO}/releases/latest" \
      | sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
    if [[ -z "$VERSION" ]]; then
      echo "Failed to resolve latest release tag from GitHub repo ${REPO}" >&2
      exit 1
    fi
  fi
  CLEAN_VER="${VERSION#v}"
  ASSET="octopurs-${CLEAN_VER}-${OS}-${ARCH}-${MODE}.tar.gz"
  BASE_URL="https://github.com/${REPO}/releases/download/${VERSION}"
  ARCHIVE_PATH="$TMP_DIR/$ASSET"
  SHA_PATH="$TMP_DIR/${ASSET}.sha256"

  echo "[octopurs] downloading ${BASE_URL}/${ASSET}..."
  curl -fsSL "${BASE_URL}/${ASSET}" -o "$ARCHIVE_PATH"
  if curl -fsSL "${BASE_URL}/${ASSET}.sha256" -o "$SHA_PATH" 2>/dev/null; then
    echo "[octopurs] verifying SHA-256 checksum..."
    if command -v shasum >/dev/null 2>&1; then
      (cd "$TMP_DIR" && shasum -a 256 -c "$(basename "$SHA_PATH")")
    else
      (cd "$TMP_DIR" && sha256sum -c "$(basename "$SHA_PATH")")
    fi
  fi
fi

if [[ ! -f "$ARCHIVE_PATH" ]]; then
  echo "Archive not found: $ARCHIVE_PATH" >&2
  exit 1
fi

echo "[octopurs] installing into $PREFIX..."
mkdir -p "$TMP_DIR/extract"
tar -xzf "$ARCHIVE_PATH" -C "$TMP_DIR/extract"

TOP_DIR="$(find "$TMP_DIR/extract" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
if [[ -z "$TOP_DIR" || ! -x "$TOP_DIR/bin/octopurs" ]]; then
  echo "Invalid octopurs release archive: missing bin/octopurs" >&2
  exit 1
fi

rm -rf "$PREFIX"
mkdir -p "$(dirname "$PREFIX")"
mv "$TOP_DIR" "$PREFIX"

echo "[octopurs] installed to $PREFIX"
"$PREFIX/bin/octopurs" doctor || true
echo ""
echo "Add octopurs to your PATH:"
echo "  export PATH=\"$PREFIX/bin:\$PATH\""
