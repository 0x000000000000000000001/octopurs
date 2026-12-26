#!/usr/bin/env bash
set -euo pipefail

# Package a self-contained octopurs release tarball embedding:
# - bin/octopurs (native compiler + embedded mu + PID 1 supervisor)
# - bin/{gopurs,purust,purjs,phpurs,pypurs,purwgsl} (portable .js bundles OR native binaries)
# - lib/ (Octo.*, Octo.Aff, browser-ffi)
# - share/stdlib/ (pure Spago packages + Go/Rust/PHP/Python/WGSL stdlib FFI packages)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HTDOCS="${OCTOPURS_HTDOCS:-$(cd "$ROOT/.." && pwd)}"
MODE="portable"
VERSION="0.6.0"
OUT_DIR="$ROOT/dist"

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
    -h|--help)
      echo "Usage: $0 [--mode portable|native] [--version X.Y.Z] [--out-dir DIR] [--htdocs DIR]"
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

OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|amd64) ARCH="amd64" ;;
  arm64|aarch64) ARCH="arm64" ;;
esac

if [[ ! -x "$ROOT/bin/octopurs" ]]; then
  echo "[package-release] building bin/octopurs..." >&2
  make -C "$ROOT" build
fi

BUNDLE_NAME="octopurs-${VERSION}-${OS}-${ARCH}-${MODE}"
STAGE_PARENT="$(mktemp -d /tmp/octopurs-release.XXXXXX)"
trap 'rm -rf "$STAGE_PARENT"' EXIT
STAGE="$STAGE_PARENT/$BUNDLE_NAME"

mkdir -p "$STAGE/bin" "$STAGE/lib" "$STAGE/share/stdlib/spago" \
  "$STAGE/share/stdlib/gopurs" "$STAGE/share/stdlib/purust" \
  "$STAGE/share/stdlib/phpurs" "$STAGE/share/stdlib/pypurs" \
  "$STAGE/share/stdlib/purwgsl"

# 1. Native octopurs binary
cp "$ROOT/bin/octopurs" "$STAGE/bin/octopurs"
chmod +x "$STAGE/bin/octopurs"

# 2. Backend launchers + artifacts (portable .js bundles or native compilers)
copy_backend() {
  local name="$1"
  local bin_dir="$2"
  local optional="${3:-0}"
  if [[ ! -f "$bin_dir/$name" ]]; then
    if [[ "$optional" == "1" ]]; then
      echo "[package-release] warning: optional backend launcher missing ($bin_dir/$name); skipping $name" >&2
      return 0
    fi
    echo "Missing backend launcher: $bin_dir/$name" >&2
    exit 1
  fi
  if [[ "$MODE" == "native" ]]; then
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
    cp "$bin_dir/$name" "$STAGE/bin/$name"
    chmod +x "$STAGE/bin/$name"
    cp "$bin_dir/${name}.js" "$STAGE/bin/${name}.js"
  fi
}

copy_backend gopurs  "$HTDOCS/gopurs/gopurs/bin"
copy_backend purust  "$HTDOCS/purust/purust/bin"
copy_backend purjs   "$HTDOCS/purjs/bin"
copy_backend phpurs  "$HTDOCS/phpurs/phpurs/bin"
copy_backend pypurs  "$HTDOCS/pypurs/pypurs/bin"
copy_backend purwgsl "$HTDOCS/purwgsl/bin" 1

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

FFI_PKGS=(
  arrays
  console
  datetime
  effect
  enums
  exceptions
  foldable-traversable
  foreign-object
  functions
  integers
  js-bigints
  lazy
  numbers
  ordered-collections
  partial
  prelude
  record
  refs
  st
  strings
  unfoldable
  unsafe-coerce
  uuid
  variant
)

GO_EXTRA_PKGS=(aff)

for pkg in "${FFI_PKGS[@]}" "${GO_EXTRA_PKGS[@]}"; do
  if [[ -d "$HTDOCS/gopurs/gopurs-$pkg/src" ]]; then
    mkdir -p "$STAGE/share/stdlib/gopurs/gopurs-$pkg"
    cp -R "$HTDOCS/gopurs/gopurs-$pkg/src" "$STAGE/share/stdlib/gopurs/gopurs-$pkg/src"
  fi
done

for pkg in "${FFI_PKGS[@]}" "${GO_EXTRA_PKGS[@]}"; do
  if [[ -d "$HTDOCS/purust/purust-$pkg/src" ]]; then
    mkdir -p "$STAGE/share/stdlib/purust/purust-$pkg"
    cp -R "$HTDOCS/purust/purust-$pkg/src" "$STAGE/share/stdlib/purust/purust-$pkg/src"
  fi
  if [[ -d "$HTDOCS/phpurs/phpurs-$pkg/src" ]]; then
    mkdir -p "$STAGE/share/stdlib/phpurs/phpurs-$pkg"
    cp -R "$HTDOCS/phpurs/phpurs-$pkg/src" "$STAGE/share/stdlib/phpurs/phpurs-$pkg/src"
  fi
  if [[ -d "$HTDOCS/pypurs/pypurs-$pkg/src" ]]; then
    mkdir -p "$STAGE/share/stdlib/pypurs/pypurs-$pkg"
    cp -R "$HTDOCS/pypurs/pypurs-$pkg/src" "$STAGE/share/stdlib/pypurs/pypurs-$pkg/src"
  fi
done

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
ARCHIVE="$OUT_DIR/${BUNDLE_NAME}.tar.gz"
tar -czf "$ARCHIVE" -C "$STAGE_PARENT" "$BUNDLE_NAME"

if command -v shasum >/dev/null 2>&1; then
  (cd "$OUT_DIR" && shasum -a 256 "$(basename "$ARCHIVE")" > "${BUNDLE_NAME}.tar.gz.sha256")
else
  (cd "$OUT_DIR" && sha256sum "$(basename "$ARCHIVE")" > "${BUNDLE_NAME}.tar.gz.sha256")
fi

SIZE_H="$(du -h "$ARCHIVE" | awk '{print $1}')"
echo "[package-release] created $ARCHIVE ($SIZE_H)"
echo "[package-release] checksum: $(cat "$OUT_DIR/${BUNDLE_NAME}.tar.gz.sha256")"
