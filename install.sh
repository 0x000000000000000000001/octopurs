#!/bin/sh
# Standalone POSIX sh installer for octopurs release bundles.
# Requires only POSIX sh + curl (or wget) + tar.
#
# Examples:
#   # Global install (~/.octopurs + symlink in ~/.local/bin/octopurs):
#   curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | sh
#
#   # Try it in a temporary directory without touching ~/.octopurs or ~/.local/bin:
#   mkdir -p /tmp/octopurs-try && cd /tmp/octopurs-try
#   curl -fsSL https://raw.githubusercontent.com/0x000000000000000000001/octopurs/main/install.sh | OCTOPURS_INSTALL_DIR="$PWD" sh
#   ./octopurs init hello && cd hello && ../octopurs run
#
#   # Install from a local release archive:
#   sh install.sh --from-archive dist/octopurs-0.13.1-darwin-arm64-portable.tar.gz --prefix ~/.octopurs
set -eu

REPO="${OCTOPURS_REPO:-0x000000000000000000001/octopurs}"
BASE_URL="${OCTOPURS_RELEASE_BASE_URL:-https://github.com/${REPO}}"
INSTALL_DIR="${OCTOPURS_INSTALL_DIR:-}"
PREFIX="${OCTOPURS_PREFIX:-}"
VERSION="${OCTOPURS_VERSION:-latest}"
MODE="${OCTOPURS_MODE:-portable}"
FROM_ARCHIVE=""
VERIFY=1
NO_SYMLINK="${OCTOPURS_NO_SYMLINK:-0}"
BIN_LINK_DIR="${OCTOPURS_BIN_LINK_DIR:-$HOME/.local/bin}"

usage() {
  cat <<'EOF'
Install octopurs (multi-tier polyglot PureScript compiler and PID 1 supervisor).

Usage:
  install.sh [options]

Options:
  --dir, --install-dir <path>  Self-contained install inside <path> (bundle in <path>/.octopurs,
                               entrypoint symlink at <path>/octopurs; never deletes <path>)
  --prefix <path>              Install bundle contents into <path> (default: ~/.octopurs)
  --version <ver|latest>       Install a specific release version (e.g. 0.13.1 or v0.13.1)
  --mode <portable|native>     Bundle flavor to download (default: portable)
  --from-archive <path>        Install from a local .tar.gz archive instead of downloading
  --base-url <url>             Override GitHub repository base URL
  --no-verify                  Skip SHA-256 checksum verification
  --no-symlink                 Skip creating ~/.local/bin/octopurs symlink on global installs
  -h, --help                   Show this help

Environment variables:
  OCTOPURS_INSTALL_DIR         Same as --dir
  OCTOPURS_PREFIX              Same as --prefix
  OCTOPURS_VERSION             Same as --version
  OCTOPURS_MODE                Same as --mode
  OCTOPURS_RELEASE_BASE_URL    Same as --base-url
  OCTOPURS_NO_SYMLINK          Set to 1 to skip ~/.local/bin/octopurs symlink
EOF
}

say() {
  printf '%s\n' "$*"
}

err() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --dir|--install-dir)
      [ "$#" -ge 2 ] || err "$1 requires a path"
      INSTALL_DIR="$2"
      shift 2
      ;;
    --prefix)
      [ "$#" -ge 2 ] || err "--prefix requires a path"
      PREFIX="$2"
      shift 2
      ;;
    --version)
      [ "$#" -ge 2 ] || err "--version requires a value"
      VERSION="$2"
      shift 2
      ;;
    --mode)
      [ "$#" -ge 2 ] || err "--mode requires portable or native"
      MODE="$2"
      shift 2
      ;;
    --from-archive)
      [ "$#" -ge 2 ] || err "--from-archive requires a path"
      FROM_ARCHIVE="$2"
      shift 2
      ;;
    --base-url)
      [ "$#" -ge 2 ] || err "--base-url requires a URL"
      BASE_URL="$2"
      shift 2
      ;;
    --no-verify)
      VERIFY=0
      shift
      ;;
    --no-symlink)
      NO_SYMLINK=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      err "unknown option: $1 (run with --help for usage)"
      ;;
  esac
done

case "$MODE" in
  portable|native) ;;
  *) err "invalid mode '$MODE' (expected portable or native)" ;;
esac

detect_platform() {
  os="$(uname -s)"
  arch="$(uname -m)"
  case "$os" in
    Darwin) os_id="darwin" ;;
    Linux)  os_id="linux" ;;
    *)      err "unsupported operating system: $os (supported: darwin, linux)" ;;
  esac
  case "$arch" in
    arm64|aarch64) arch_id="arm64" ;;
    x86_64|amd64)  arch_id="amd64" ;;
    *)             err "unsupported CPU architecture: $arch (supported: amd64, arm64)" ;;
  esac
  printf '%s-%s' "$os_id" "$arch_id"
}

download() {
  url="$1"
  dest="$2"
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --retry 3 --retry-delay 1 "$url" -o "$dest"
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$dest" "$url"
  else
    err "neither curl nor wget is installed"
  fi
}

resolve_latest_version() {
  latest_url="${BASE_URL%/}/releases/latest"
  if command -v curl >/dev/null 2>&1; then
    final_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' "$latest_url")" || err "failed to resolve latest release from $latest_url"
  elif command -v wget >/dev/null 2>&1; then
    final_url="$(wget --server-response --spider "$latest_url" 2>&1 | awk '/^[[:space:]]*Location:/ { loc=$2 } END { gsub(/\r$/, "", loc); print loc }')" || true
    [ -n "$final_url" ] || err "failed to resolve latest release from $latest_url"
  else
    err "neither curl nor wget is installed"
  fi
  tag="${final_url##*/}"
  case "$tag" in
    v[0-9]*) printf '%s' "${tag#v}" ;;
    *) err "could not determine release version from redirect URL: $final_url (pass --version X.Y.Z explicitly)" ;;
  esac
}

compute_sha256() {
  file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{ print $1 }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{ print $1 }'
  else
    err "neither sha256sum nor shasum is installed (cannot verify checksum; pass --no-verify to skip)"
  fi
}

# Safely replace only the bundle's managed subdirectories/files inside $dest.
# Never runs `rm -rf "$dest"` so installing into $PWD or an existing directory is always safe.
install_bundle_into() {
  src_dir="$1"
  dest="$2"
  case "$dest" in
    ""|"/"|"$HOME")
      err "refusing to install bundle directly into '$dest'"
      ;;
  esac
  mkdir -p "$dest"
  for item in bin lib share tools VERSION LICENSE; do
    if [ -e "$dest/$item" ] || [ -L "$dest/$item" ]; then
      rm -rf "$dest/$item"
    fi
    if [ -e "$src_dir/$item" ]; then
      mv "$src_dir/$item" "$dest/$item"
    fi
  done
}

TMP_DIR=""
cleanup() {
  if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
}
trap cleanup EXIT INT TERM

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/octopurs-install.XXXXXX")"

ARCHIVE_PATH="$FROM_ARCHIVE"
if [ -z "$ARCHIVE_PATH" ]; then
  PLATFORM="$(detect_platform)"
  if [ "$VERSION" = "latest" ] || [ -z "$VERSION" ]; then
    CLEAN_VER="$(resolve_latest_version)"
  else
    CLEAN_VER="${VERSION#v}"
  fi
  case "$CLEAN_VER" in
    ""|*/*|*" "*) err "invalid version: $VERSION" ;;
  esac
  TAG="v${CLEAN_VER}"
  ASSET="octopurs-${CLEAN_VER}-${PLATFORM}-${MODE}.tar.gz"
  RELEASE_URL="${BASE_URL%/}/releases/download/${TAG}"
  ARCHIVE_PATH="${TMP_DIR}/${ASSET}"
  SHA_PATH="${TMP_DIR}/${ASSET}.sha256"

  say "[octopurs] downloading ${ASSET} (${TAG})..."
  download "${RELEASE_URL}/${ASSET}" "$ARCHIVE_PATH"

  if [ "$VERIFY" = "1" ]; then
    download "${RELEASE_URL}/${ASSET}.sha256" "$SHA_PATH"
    expected="$(awk -v asset="$ASSET" '$2 == asset || $2 == "*"asset { print $1; exit } NR == 1 && NF >= 1 { fallback = $1 } END { if (fallback != "") print fallback }' "$SHA_PATH" | head -n 1)"
    [ -n "$expected" ] || err "checksum entry for ${ASSET} not found in ${ASSET}.sha256"
    actual="$(compute_sha256 "$ARCHIVE_PATH")"
    if [ "$actual" != "$expected" ]; then
      err "SHA-256 mismatch for ${ASSET} (expected ${expected}, got ${actual})"
    fi
    say "[octopurs] verified SHA-256 checksum."
  fi
fi

[ -f "$ARCHIVE_PATH" ] || err "archive not found: $ARCHIVE_PATH"

mkdir -p "$TMP_DIR/extract"
tar -xzf "$ARCHIVE_PATH" -C "$TMP_DIR/extract"

TOP_DIR=""
for d in "$TMP_DIR/extract"/*; do
  if [ -d "$d" ] && [ -x "$d/bin/octopurs" ]; then
    TOP_DIR="$d"
    break
  fi
done
[ -n "$TOP_DIR" ] || err "invalid octopurs release archive: missing bin/octopurs"

if [ -n "$INSTALL_DIR" ]; then
  case "$INSTALL_DIR" in
    "/") err "refusing to use / as --dir" ;;
  esac
  mkdir -p "$INSTALL_DIR"
  BUNDLE_DIR="${INSTALL_DIR%/}/.octopurs"
  say "[octopurs] installing self-contained bundle into $BUNDLE_DIR..."
  install_bundle_into "$TOP_DIR" "$BUNDLE_DIR"
  ln -sfn ".octopurs/bin/octopurs" "${INSTALL_DIR%/}/octopurs"
  OCTO_BIN="${INSTALL_DIR%/}/octopurs"
  say "[octopurs] installed to $OCTO_BIN (bundle in $BUNDLE_DIR)"
  "$OCTO_BIN" doctor || true
  say ""
  say "Get started:"
  say "  ${OCTO_BIN} init hello && cd hello"
  say "  ../octopurs run"
else
  GLOBAL_DEFAULT=0
  if [ -z "$PREFIX" ]; then
    PREFIX="$HOME/.octopurs"
    GLOBAL_DEFAULT=1
  fi
  say "[octopurs] installing into $PREFIX..."
  install_bundle_into "$TOP_DIR" "$PREFIX"
  OCTO_BIN="${PREFIX%/}/bin/octopurs"
  say "[octopurs] installed to $PREFIX"

  LINKED=""
  if [ "$GLOBAL_DEFAULT" = "1" ] && [ "$NO_SYMLINK" != "1" ]; then
    if mkdir -p "$BIN_LINK_DIR" 2>/dev/null && ln -sfn "$OCTO_BIN" "${BIN_LINK_DIR%/}/octopurs" 2>/dev/null; then
      LINKED="${BIN_LINK_DIR%/}/octopurs"
      say "[octopurs] linked $LINKED -> $OCTO_BIN"
    fi
  fi

  "$OCTO_BIN" doctor || true

  case ":${PATH}:" in
    *":${PREFIX%/}/bin:"*) ;;
    *":${BIN_LINK_DIR%/}:"*)
      if [ -z "$LINKED" ]; then
        say ""
        say "Add octopurs to your PATH:"
        say "  export PATH=\"${PREFIX%/}/bin:\$PATH\""
      fi
      ;;
    *)
      say ""
      say "Add octopurs to your PATH:"
      if [ -n "$LINKED" ]; then
        say "  export PATH=\"${BIN_LINK_DIR%/}:\$PATH\""
      else
        say "  export PATH=\"${PREFIX%/}/bin:\$PATH\""
      fi
      ;;
  esac

  say ""
  say "Get started:"
  say "  octopurs init hello && cd hello && octopurs run"
fi
