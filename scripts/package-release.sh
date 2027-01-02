#!/usr/bin/env bash
set -euo pipefail

# Package a self-contained octopurs release tarball embedding:
# - bin/octopurs (native compiler + embedded mu + PID 1 supervisor)
# - bin/{gopurs,purust,purjs,phpurs,pypurs,javapurs,sharpurs,puruby,purwgsl} (portable .js bundles OR native binaries)
# - lib/ (Octo.*, Octo.Aff, browser-ffi)
# - share/stdlib/ (pure Spago packages + Go/Rust/PHP/Python/Java/DotNet/Ruby/WGSL stdlib FFI packages)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTDOCS="${OCTOPURS_HTDOCS:-$(cd "$ROOT/.." && pwd)}"
MODE="portable"
VERSION="0.13.1"
OUT_DIR="$ROOT/dist"
TARGET_OS=""
TARGET_ARCH=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --mode)
      MODE="$2"
      shift 2
      ;;
    --version)
      VERSION="$2"
      shift 2
      ;;
    --out-dir)
      OUT_DIR="$2"
      shift 2
      ;;
    --htdocs)
      HTDOCS="$2"
      shift 2
      ;;
    --os)
      TARGET_OS="$2"
      shift 2
      ;;
    --arch)
      TARGET_ARCH="$2"
      shift 2
      ;;
    -h|--help)
      echo "Usage: $0 [--mode portable|native] [--version X.Y.Z] [--os linux|darwin|windows] [--arch amd64|arm64] [--out-dir DIR] [--htdocs DIR]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ "$MODE" != "portable" && "$MODE" != "native" ]]; then
  echo "Invalid --mode '$MODE' (expected portable or native)" >&2
  exit 1
fi

HOST_OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
HOST_ARCH="$(uname -m)"
case "$HOST_ARCH" in
  x86_64|amd64) HOST_ARCH="amd64" ;;
  arm64|aarch64) HOST_ARCH="arm64" ;;
esac

OS="${TARGET_OS:-$HOST_OS}"
ARCH="${TARGET_ARCH:-$HOST_ARCH}"
case "$ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  arm64|aarch64) ARCH="arm64" ;;
esac

if [[ "$MODE" == "native" && ( "$OS" != "$HOST_OS" || "$ARCH" != "$HOST_ARCH" ) ]]; then
  echo "Error: --mode native requires matching host OS/arch ($HOST_OS/$HOST_ARCH); use --mode portable for cross-OS packaging ($OS/$ARCH)." >&2
  exit 1
fi

if [[ "$OS" == "$HOST_OS" && "$ARCH" == "$HOST_ARCH" ]]; then
  if [[ ! -x "$ROOT/bin/octopurs" ]]; then
    echo "[package-release] building bin/octopurs..." >&2
    make -C "$ROOT" build
  fi
else
  if [[ ! -f "$ROOT/output/go.mod" ]]; then
    echo "[package-release] building Go sources in output/..." >&2
    make -C "$ROOT" build
  fi
fi

BUNDLE_NAME="octopurs-${VERSION}-${OS}-${ARCH}-${MODE}"
STAGE_PARENT="$(mktemp -d /tmp/octopurs-release.XXXXXX)"
trap 'rm -rf "$STAGE_PARENT"' EXIT
STAGE="$STAGE_PARENT/$BUNDLE_NAME"

mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/share/stdlib/spago" \
  "$STAGE/share/stdlib/gopurs" "$STAGE/share/stdlib/purust" \
  "$STAGE/share/stdlib/phpurs" "$STAGE/share/stdlib/pypurs" \
  "$STAGE/share/stdlib/javapurs" "$STAGE/share/stdlib/sharpurs" \
  "$STAGE/share/stdlib/puruby" \
  "$STAGE/share/stdlib/purwgsl"

# 1. Native octopurs binary (supports Go cross-compilation, e.g. --os windows --arch amd64)
if [[ "$OS" == "$HOST_OS" && "$ARCH" == "$HOST_ARCH" ]]; then
  if [[ "$OS" == "windows" ]]; then
    cp "$ROOT/bin/octopurs.exe" "$STAGE/bin/octopurs.exe"
  else
    cp "$ROOT/bin/octopurs" "$STAGE/bin/octopurs"
    chmod +x "$STAGE/bin/octopurs"
  fi
else
  EXT=""
  if [[ "$OS" == "windows" ]]; then
    EXT=".exe"
  fi
  GO_MAIN_PKG=""
  if [[ -f "$ROOT/output/Main/main/main.go" ]]; then
    GO_MAIN_PKG="./Main/main"
  elif [[ -f "$ROOT/output/main/main.go" ]]; then
    GO_MAIN_PKG="./main"
  elif [[ -f "$ROOT/output/Main/main.go" ]]; then
    GO_MAIN_PKG="./Main"
  else
    echo "Error: could not locate generated Go main package under $ROOT/output" >&2
    exit 1
  fi
  echo "[package-release] cross-compiling bin/octopurs${EXT} (GOOS=$OS GOARCH=$ARCH pkg=$GO_MAIN_PKG)..." >&2
  (
    cd "$ROOT/output"
    GOOS="$OS" GOARCH="$ARCH" CGO_ENABLED=0 go build -trimpath -ldflags="-s -w" -o "$STAGE/bin/octopurs${EXT}" "$GO_MAIN_PKG"
  )
  if [[ "$OS" != "windows" ]]; then
    chmod +x "$STAGE/bin/octopurs${EXT}"
  fi
fi

# 2. Backend launchers + artifacts (portable .js bundles or native compilers)
copy_backend() {
  local name="$1"
  local bin_dir="$2"
  local optional="${3:-0}"
  if [[ "$MODE" == "native" ]]; then
    if [[ ! -f "$bin_dir/$name" ]]; then
      if [[ "$optional" == "1" ]]; then
        echo "[package-release] warning: optional backend launcher missing ($bin_dir/$name); skipping $name" >&2
        return 0
      fi
      echo "Missing backend launcher: $bin_dir/$name" >&2
      exit 1
    fi
    if [[ ! -x "$bin_dir/${name}-native" ]]; then
      if [[ "$optional" == "1" ]]; then
        echo "[package-release] warning: optional native compiler missing ($bin_dir/${name}-native); skipping $name" >&2
        return 0
      fi
      echo "Missing native compiler: $bin_dir/${name}-native" >&2
      exit 1
    fi
    cp "$bin_dir/$name" "$STAGE/bin/$name"
    chmod +x "$STAGE/bin/$name"
    cp "$bin_dir/${name}-native" "$STAGE/bin/${name}-native"
    chmod +x "$STAGE/bin/${name}-native"
  else
    if [[ ! -f "$bin_dir/${name}.js" ]]; then
      if [[ "$optional" == "1" ]]; then
        echo "[package-release] warning: optional portable compiler bundle missing ($bin_dir/${name}.js); skipping $name" >&2
        return 0
      fi
      echo "Missing portable compiler bundle: $bin_dir/${name}.js" >&2
      exit 1
    fi
    cp "$bin_dir/${name}.js" "$STAGE/bin/${name}.js"
    if [[ "$OS" == "windows" ]]; then
      # Emit Windows .cmd wrapper for manual shell usage; octopurs.exe invokes .js via Node directly.
      printf '@echo off\r\nnode --stack-size=4096 --expose-gc "%%~dp0%s.js" %%*\r\n' "$name" > "$STAGE/bin/${name}.cmd"
    else
      if [[ ! -f "$bin_dir/$name" ]]; then
        if [[ "$optional" == "1" ]]; then
          echo "[package-release] warning: optional backend launcher missing ($bin_dir/$name); skipping $name" >&2
          return 0
        fi
        echo "Missing backend launcher: $bin_dir/$name" >&2
        exit 1
      fi
      cp "$bin_dir/$name" "$STAGE/bin/$name"
      chmod +x "$STAGE/bin/$name"
    fi
  fi
}

copy_backend gopurs   "$HTDOCS/gopurs/gopurs/bin"
copy_backend purust   "$HTDOCS/purust/purust/bin"
copy_backend purjs    "$HTDOCS/purjs/bin"
copy_backend phpurs   "$HTDOCS/phpurs/phpurs/bin"
copy_backend pypurs   "$HTDOCS/pypurs/pypurs/bin"
copy_backend javapurs "$HTDOCS/javapurs/javapurs/bin" 1
copy_backend sharpurs "$HTDOCS/sharpurs/sharpurs/bin" 1
copy_backend puruby   "$HTDOCS/puruby/puruby/bin" 1
copy_backend purwgsl  "$HTDOCS/purwgsl/bin" 1

# 2b. gopurs helper tools needed by gopurs.js (build-cache, c1c, ffi-gen, wasm_exec)
GOPURS_TOOLS="$HTDOCS/gopurs/gopurs/tools"
if [[ -d "$GOPURS_TOOLS" ]]; then
  mkdir -p "$STAGE/tools/build-cache" "$STAGE/tools/c1c" "$STAGE/tools/ffi-gen"
  for f in "$GOPURS_TOOLS"/*.mjs "$GOPURS_TOOLS/ffi_gen.wasm" "$GOPURS_TOOLS/wasm_exec.js"; do
    if [[ -f "$f" ]]; then
      cp "$f" "$STAGE/tools/"
    fi
  done
  for subdir in build-cache c1c ffi-gen; do
    for f in "$GOPURS_TOOLS/$subdir"/*.go "$GOPURS_TOOLS/$subdir"/go.mod "$GOPURS_TOOLS/$subdir"/go.sum; do
      [[ -f "$f" ]] && [[ "$f" != *_test.go ]] && cp "$f" "$STAGE/tools/$subdir/"
    done
  done
fi

# 3. Octo PureScript library + multi-target FFI + browser shims
cp -R "$ROOT/lib/src" "$STAGE/lib/src"
cp -R "$ROOT/lib/aff" "$STAGE/lib/aff"
cp -R "$ROOT/lib/browser-ffi" "$STAGE/lib/browser-ffi"
cp -R "$ROOT/lib/js-ffi" "$STAGE/lib/js-ffi"
cp -R "$ROOT/lib/erl-ffi" "$STAGE/lib/erl-ffi"

# 4. Bundled PureScript stdlib (pure Spago packages + target FFI packages)
PURE_PKGS=(
  arraybuffer-types-3.0.2
  bifunctors-6.1.0
  const-6.0.0
  contravariant-6.0.0
  control-6.0.0
  distributive-6.0.0
  either-6.1.0
  exists-6.0.0
  functors-5.0.0
  gen-4.0.0
  identity-6.0.0
  invariant-6.0.0
  lists-7.0.0
  maybe-6.0.0
  newtype-5.0.0
  nonempty-7.0.0
  ordered-collections-3.2.0
  orders-6.0.0
  parallel-7.0.0
  profunctor-6.0.1
  safe-coerce-2.0.0
  tailrec-6.1.0
  transformers-6.1.0
  tuples-7.0.0
  type-equality-4.0.1
  typelevel-prelude-7.0.0
)

SPAGO_SRC="$HTDOCS/gopurs/gopurs/.spago/p"
for pkg in "${PURE_PKGS[@]}"; do
  mkdir -p "$STAGE/share/stdlib/spago/$pkg"
  cp -R "$SPAGO_SRC/$pkg/src" "$STAGE/share/stdlib/spago/$pkg/src"
done

# Bundle every available native package port (`<backend>-*/src` containing `.purs` files)
# so standalone releases support dynamic target package overlays without sibling checkouts.
copy_backend_ports() {
  local backend="$1"
  local src_root="$HTDOCS/$backend"
  local dst_root="$STAGE/share/stdlib/$backend"
  [[ -d "$src_root" ]] || return 0
  for pkg_dir in "$src_root/${backend}-"*; do
    [[ -d "$pkg_dir/src" ]] || continue
    if find "$pkg_dir/src" -name '*.purs' -print -quit | grep -q .; then
      local base
      base="$(basename "$pkg_dir")"
      mkdir -p "$dst_root/$base"
      cp -R "$pkg_dir/src" "$dst_root/$base/src"
    fi
  done
}

copy_backend_ports gopurs
copy_backend_ports purust
copy_backend_ports phpurs
copy_backend_ports pypurs
copy_backend_ports javapurs
copy_backend_ports sharpurs
copy_backend_ports puruby

if [[ -d "$HTDOCS/purwgsl/lib/src" ]]; then
  mkdir -p "$STAGE/share/stdlib/purwgsl/lib"
  cp -R "$HTDOCS/purwgsl/lib/src" "$STAGE/share/stdlib/purwgsl/lib/src"
fi

# 5. Copy license and minimal bundle README
cp "$ROOT/LICENSE" "$STAGE/LICENSE"
cat > "$STAGE/VERSION" <<EOF
version=$VERSION
os=$OS
arch=$ARCH
mode=$MODE
EOF

mkdir -p "$OUT_DIR"
if [[ "$OS" == "windows" ]]; then
  ARCHIVE_NAME="${BUNDLE_NAME}.zip"
  ARCHIVE="$OUT_DIR/$ARCHIVE_NAME"
  rm -f "$ARCHIVE"
  if command -v zip >/dev/null 2>&1; then
    (cd "$STAGE_PARENT" && zip -qr "$ARCHIVE" "$BUNDLE_NAME")
  else
    python3 -c '
import os, sys, zipfile
root, name, out = sys.argv[1], sys.argv[2], sys.argv[3]
with zipfile.ZipFile(out, "w", zipfile.ZIP_DEFLATED) as zf:
    base = os.path.join(root, name)
    for dirpath, _, filenames in os.walk(base):
        for fn in sorted(filenames):
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root)
            zf.write(full, rel)
' "$STAGE_PARENT" "$BUNDLE_NAME" "$ARCHIVE"
  fi
else
  ARCHIVE_NAME="${BUNDLE_NAME}.tar.gz"
  ARCHIVE="$OUT_DIR/$ARCHIVE_NAME"
  tar -czf "$ARCHIVE" -C "$STAGE_PARENT" "$BUNDLE_NAME"
fi

if command -v shasum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && shasum -a 256 "$ARCHIVE_NAME" > "${ARCHIVE_NAME}.sha256")
else
  (cd "$OUT_DIR" && sha256sum "$ARCHIVE_NAME" > "${ARCHIVE_NAME}.sha256")
fi

SIZE_H="$(du -h "$ARCHIVE" | awk '{print $1}')"
echo "[package-release] created $ARCHIVE ($SIZE_H)"
echo "[package-release] checksum: $(cat "$OUT_DIR/${ARCHIVE_NAME}.sha256")"
