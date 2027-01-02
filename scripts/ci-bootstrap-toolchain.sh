#!/usr/bin/env bash
# Fast CI / release toolchain bootstrapper for octopurs.
# Downloads published native binaries + portable JS bundles for gopurs, purust,
# purjs, phpurs, pypurs (and optional javapurs / sharpurs / puruby when releases exist)
# from GitHub Releases, fetches the 26 pure PureScript Registry packages,
# shallow-clones mu + the FFI stdlib repos, and builds purwgsl.js.
set -euo pipefail

HTDOCS=""
OWNER="${OCTOPURS_OWNER:-0x000000000000000000001}"
SKIP_PURWGSL=0
PURS_TAG="${PURS_TAG:-v0.15.15}"
# Pin mu and purlog to commits verified with published gopurs releases.
MU_REF="${MU_REF:-d038385cbb7dc606b134462eee5e11cb8c2763b2}"
PURLOG_REF="${PURLOG_REF:-ab8023cc7a832726b90942d65002c73085f0842d}"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --htdocs)
      HTDOCS="$2"
      shift 2
      ;;
    --owner)
      OWNER="$2"
      shift 2
      ;;
    --skip-purwgsl)
      SKIP_PURWGSL=1
      shift
      ;;
    -h|--help)
      echo "Usage: $0 --htdocs <dir> [--owner <gh-owner>] [--skip-purwgsl]"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$HTDOCS" ]]; then
  echo "Error: --htdocs <dir> is required" >&2
  exit 1
fi

mkdir -p "$HTDOCS"
HTDOCS="$(cd "$HTDOCS" && pwd)"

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
PLATFORM="${OS}-${ARCH}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/octopurs-bootstrap.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

resolve_latest_tag() {
  local repo="$1"
  local optional="${2:-0}"
  local url="https://github.com/${OWNER}/${repo}/releases/latest"
  local final=""
  final="$(curl -fsSL --retry 3 --retry-delay 1 -o /dev/null -w '%{url_effective}' "$url" 2>/dev/null || true)"
  local tag="${final##*/}"
  if [[ "$tag" != v* ]]; then
    if [[ "$optional" == "1" ]]; then
      printf ''
      return 0
    fi
    echo "Failed to resolve latest release tag for ${OWNER}/${repo} (got '$final')" >&2
    exit 1
  fi
  printf '%s' "$tag"
}

write_js_or_native_launcher() {
  local name="$1"
  local env_prefix="$2"
  local dest="$3"
  cat > "$dest" <<EOF
#!/usr/bin/env bash
set -euo pipefail
SOURCE="\${BASH_SOURCE[0]}"
while [[ -L "\$SOURCE" ]]; do
  DIR="\$(cd -P "\$(dirname "\$SOURCE")" && pwd)"
  SOURCE="\$(readlink "\$SOURCE")"
  if [[ "\$SOURCE" != /* ]]; then SOURCE="\$DIR/\$SOURCE"; fi
done
DIR="\$(cd -P "\$(dirname "\$SOURCE")" && pwd)"

if [[ "\${${env_prefix}_JS:-0}" == "1" ]]; then
  exec node --stack-size=4096 --expose-gc "\$DIR/${name}.js" "\$@"
fi

if [[ -x "\$DIR/${name}-native" ]]; then
  exec "\$DIR/${name}-native" "\$@"
fi

exec node --stack-size=4096 --expose-gc "\$DIR/${name}.js" "\$@"
EOF
  chmod +x "$dest"
}

bootstrap_backend() {
  local repo="$1"
  local target_dir="$2"
  local tgz_prefix="$3"
  local tag_override="$4"
  local env_prefix="$5"
  local optional="${6:-0}"

  local tag="$tag_override"
  if [[ -z "$tag" ]]; then
    tag="$(resolve_latest_tag "$repo" "$optional")"
  fi
  if [[ -z "$tag" ]]; then
    echo "[bootstrap] warning: no published GitHub release for ${OWNER}/${repo} yet; skipping optional backend" >&2
    return 0
  fi
  local ver="${tag#v}"
  local base_url="https://github.com/${OWNER}/${repo}/releases/download/${tag}"

  mkdir -p "$target_dir/bin"
  echo "[bootstrap] ${repo} ${tag} (${PLATFORM}) -> ${target_dir}"

  if [[ ! -x "$target_dir/bin/${repo}-native" ]]; then
    if ! curl -fsSL --retry 3 --retry-delay 1 \
      "${base_url}/${repo}-${ver}-${PLATFORM}" \
      -o "$target_dir/bin/${repo}-native"; then
      rm -f "$target_dir/bin/${repo}-native"
      if [[ "$optional" == "1" ]]; then
        echo "[bootstrap] warning: optional native asset missing for ${repo} ${tag} (${PLATFORM}); continuing" >&2
      else
        exit 1
      fi
    else
      chmod +x "$target_dir/bin/${repo}-native"
    fi
  fi

  if [[ ! -f "$target_dir/bin/${repo}.js" ]]; then
    local tgz_path="$TMP_DIR/${tgz_prefix}-${ver}.tgz"
    local unpack_dir="$TMP_DIR/unpack-${repo}"
    rm -rf "$unpack_dir"
    mkdir -p "$unpack_dir"
    if ! curl -fsSL --retry 3 --retry-delay 1 \
      "${base_url}/${tgz_prefix}-${ver}.tgz" \
      -o "$tgz_path"; then
      rm -f "$tgz_path"
      if [[ "$optional" == "1" ]]; then
        echo "[bootstrap] warning: optional portable tarball missing for ${repo} ${tag}; continuing" >&2
      else
        exit 1
      fi
    else
      tar -xzf "$tgz_path" -C "$unpack_dir"
      if [[ -d "$unpack_dir/package/bin" ]]; then
        cp -R "$unpack_dir/package/bin/." "$target_dir/bin/"
      fi
      if [[ -d "$unpack_dir/package/tools" ]]; then
        mkdir -p "$target_dir/tools"
        cp -R "$unpack_dir/package/tools/." "$target_dir/tools/"
      fi
    fi
  fi

  if [[ -x "$target_dir/bin/${repo}-native" || -f "$target_dir/bin/${repo}.js" ]]; then
    if [[ ! -f "$target_dir/bin/${repo}" ]]; then
      write_js_or_native_launcher "$repo" "$env_prefix" "$target_dir/bin/${repo}"
    fi
    chmod +x "$target_dir/bin/${repo}"
  fi
}

echo "[bootstrap] 1/5 Downloading published backends (gopurs, purust, purjs, phpurs, pypurs; optional javapurs, sharpurs, puruby)..."
bootstrap_backend "gopurs"   "$HTDOCS/gopurs/gopurs"     "gopurs"        "${GOPURS_TAG:-}"   "GOPURS"
bootstrap_backend "purust"   "$HTDOCS/purust/purust"     "purust"        "${PURUST_TAG:-}"   "PURUST"
bootstrap_backend "purjs"    "$HTDOCS/purjs"             "keywinf-purjs" "${PURJS_TAG:-}"    "PURJS"
bootstrap_backend "phpurs"   "$HTDOCS/phpurs/phpurs"     "phpurs"        "${PHPURS_TAG:-}"   "PHPURS"
bootstrap_backend "pypurs"   "$HTDOCS/pypurs/pypurs"     "pypurs"        "${PYPURS_TAG:-}"   "PYPURS"
bootstrap_backend "javapurs" "$HTDOCS/javapurs/javapurs" "javapurs"      "${JAVAPURS_TAG:-}" "JAVAPURS" 1
bootstrap_backend "sharpurs" "$HTDOCS/sharpurs/sharpurs" "sharpurs"      "${SHARPURS_TAG:-}" "SHARPURS" 1
bootstrap_backend "puruby"   "$HTDOCS/puruby/puruby"     "puruby"        "${PURUBY_TAG:-}"   "PURUBY"   1

echo "[bootstrap] 2/5 Cloning mu (${MU_REF}), purlog (${PURLOG_REF}) and purwgsl..."
if [[ ! -d "$HTDOCS/mu/.git" ]]; then
  if [[ -n "$MU_REF" && "$MU_REF" != "main" ]]; then
    GIT_TERMINAL_PROMPT=0 git clone --quiet "https://github.com/${OWNER}/mu.git" "$HTDOCS/mu"
    git -C "$HTDOCS/mu" checkout --quiet "$MU_REF"
  else
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet "https://github.com/${OWNER}/mu.git" "$HTDOCS/mu"
  fi
fi
if [[ ! -d "$HTDOCS/purlog/.git" ]]; then
  if [[ -n "$PURLOG_REF" && "$PURLOG_REF" != "main" ]]; then
    GIT_TERMINAL_PROMPT=0 git clone --quiet "https://github.com/${OWNER}/purlog.git" "$HTDOCS/purlog"
    git -C "$HTDOCS/purlog" checkout --quiet "$PURLOG_REF"
  else
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet "https://github.com/${OWNER}/purlog.git" "$HTDOCS/purlog"
  fi
fi
if [[ ! -d "$HTDOCS/purwgsl/.git" ]]; then
  GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet "https://github.com/${OWNER}/purwgsl.git" "$HTDOCS/purwgsl"
fi

echo "[bootstrap] 3/5 Fetching 26 pure PureScript Registry stdlib packages..."
SPAGO_P="$HTDOCS/gopurs/gopurs/.spago/p"
mkdir -p "$SPAGO_P"

PURE_PKGS=(
  "arraybuffer-types 3.0.2"
  "bifunctors 6.1.0"
  "const 6.0.0"
  "contravariant 6.0.0"
  "control 6.0.0"
  "distributive 6.0.0"
  "either 6.1.0"
  "exists 6.0.0"
  "functors 5.0.0"
  "gen 4.0.0"
  "identity 6.0.0"
  "invariant 6.0.0"
  "lists 7.0.0"
  "maybe 6.0.0"
  "newtype 5.0.0"
  "nonempty 7.0.0"
  "ordered-collections 3.2.0"
  "orders 6.0.0"
  "parallel 7.0.0"
  "profunctor 6.0.1"
  "safe-coerce 2.0.0"
  "tailrec 6.1.0"
  "transformers 6.1.0"
  "tuples 7.0.0"
  "type-equality 4.0.1"
  "typelevel-prelude 7.0.0"
)

printf '%s\n' "${PURE_PKGS[@]}" | xargs -P 8 -I {} bash -c '
  set -euo pipefail
  read -r name ver <<< "$1"
  dest="'"$SPAGO_P"'/${name}-${ver}"
  if [[ -d "${dest}/src" ]]; then exit 0; fi
  curl -fsSL --retry 3 --retry-delay 1 "https://packages.registry.purescript.org/${name}/${ver}.tar.gz" \
    | tar -xz -C "'"$SPAGO_P"'"
' _ {}

echo "[bootstrap] 4/5 Shallow-cloning FFI stdlib packages (gopurs-*, purust-*, phpurs-*, pypurs-*)..."
FFI_PKGS=(
  arrays console datetime effect enums exceptions foldable-traversable
  foreign-object functions integers js-bigints lazy numbers ordered-collections
  partial prelude record refs st strings unfoldable unsafe-coerce uuid variant
)
AFF_PKGS=(aff)

CLONE_LIST="$TMP_DIR/ffi-repos.txt"
: > "$CLONE_LIST"
for pkg in "${FFI_PKGS[@]}" "${AFF_PKGS[@]}"; do
  echo "gopurs-${pkg} ${HTDOCS}/gopurs/gopurs-${pkg}" >> "$CLONE_LIST"
  echo "purust-${pkg} ${HTDOCS}/purust/purust-${pkg}" >> "$CLONE_LIST"
  echo "phpurs-${pkg} ${HTDOCS}/phpurs/phpurs-${pkg}" >> "$CLONE_LIST"
  echo "pypurs-${pkg} ${HTDOCS}/pypurs/pypurs-${pkg}" >> "$CLONE_LIST"
done

xargs -P 8 -I {} bash -c '
  set -euo pipefail
  read -r repo dest <<< "$1"
  if [[ -d "${dest}/src" ]]; then exit 0; fi
  mkdir -p "$(dirname "$dest")"
  GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet "https://github.com/'"$OWNER"'/${repo}.git" "$dest"
' _ {} < "$CLONE_LIST"

# Also shallow-clone optional ecosystem package ports (best-effort per backend)
# so dynamic target overlays cover Node, JSON, AVar, Spec, Foreign, Run, etc.
EXTRA_OVERLAY_PKGS=(
  argonaut-codecs argonaut-core arraybuffer-types assert avar catenable-lists
  control exists foreign free js-date js-promise js-promise-aff js-uri
  node-buffer node-event-emitter node-fs node-http node-net node-path
  node-process node-streams now nullable quickcheck random run spec spec-node
  strings-extra yoga-json
)
OPT_CLONE_LIST="$TMP_DIR/opt-ffi-repos.txt"
: > "$OPT_CLONE_LIST"
for pkg in "${FFI_PKGS[@]}" "${AFF_PKGS[@]}"; do
  echo "javapurs-${pkg} ${HTDOCS}/javapurs/javapurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "sharpurs-${pkg} ${HTDOCS}/sharpurs/sharpurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "puruby-${pkg} ${HTDOCS}/puruby/puruby-${pkg}" >> "$OPT_CLONE_LIST"
done
for pkg in "${EXTRA_OVERLAY_PKGS[@]}"; do
  echo "gopurs-${pkg} ${HTDOCS}/gopurs/gopurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "purust-${pkg} ${HTDOCS}/purust/purust-${pkg}" >> "$OPT_CLONE_LIST"
  echo "phpurs-${pkg} ${HTDOCS}/phpurs/phpurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "pypurs-${pkg} ${HTDOCS}/pypurs/pypurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "javapurs-${pkg} ${HTDOCS}/javapurs/javapurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "sharpurs-${pkg} ${HTDOCS}/sharpurs/sharpurs-${pkg}" >> "$OPT_CLONE_LIST"
  echo "puruby-${pkg} ${HTDOCS}/puruby/puruby-${pkg}" >> "$OPT_CLONE_LIST"
done
xargs -P 8 -I {} bash -c '
  read -r repo dest <<< "$1"
  if [[ -d "${dest}/src" ]]; then exit 0; fi
  mkdir -p "$(dirname "$dest")"
  GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet "https://github.com/'"$OWNER"'/${repo}.git" "$dest" 2>/dev/null || rm -rf "$dest"
' _ {} < "$OPT_CLONE_LIST"

if [[ "$SKIP_PURWGSL" == "0" && ! -f "$HTDOCS/purwgsl/bin/purwgsl.js" ]]; then
  echo "[bootstrap] 5/5 Building optional purwgsl/bin/purwgsl.js..."
  if [[ ! -d "$HTDOCS/purescript-backend-optimizer/.git" ]]; then
    GIT_TERMINAL_PROMPT=0 git clone --depth 1 --quiet \
      "https://github.com/${OWNER}/purescript-backend-optimizer.git" \
      "$HTDOCS/purescript-backend-optimizer"
  fi

  case "$PLATFORM" in
    linux-amd64)  PURS_ASSET="linux64.tar.gz" ;;
    linux-arm64)  PURS_ASSET="linux-arm64.tar.gz" ;;
    darwin-arm64) PURS_ASSET="macos-arm64.tar.gz" ;;
    darwin-amd64) PURS_ASSET="macos.tar.gz" ;;
    *)
      echo "[bootstrap] unsupported platform for purs $PURS_TAG: $PLATFORM; skipping purwgsl.js" >&2
      exit 0
      ;;
  esac

  PURS_DIR="$TMP_DIR/purs"
  mkdir -p "$PURS_DIR"
  curl -fsSL --retry 3 --retry-delay 1 \
    "https://github.com/purescript/purescript/releases/download/${PURS_TAG}/${PURS_ASSET}" \
    | tar -xz -C "$PURS_DIR"
  PURS_BIN="$PURS_DIR/purescript/purs"

  WGSL_SPAGO="$HTDOCS/purwgsl/.spago/p"
  mkdir -p "$WGSL_SPAGO"
  python3 - "$HTDOCS/purwgsl/spago.lock" <<'PY' \
    | xargs -P 8 -I {} bash -c '
      set -euo pipefail
      read -r name ver <<< "$1"
      dest="'"$WGSL_SPAGO"'/${name}-${ver}"
      if [[ -d "${dest}/src" ]]; then exit 0; fi
      curl -fsSL --retry 3 --retry-delay 1 "https://packages.registry.purescript.org/${name}/${ver}.tar.gz" \
        | tar -xz -C "'"$WGSL_SPAGO"'"
    ' _ {}
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
for name, info in sorted(data.get("packages", {}).items()):
    if isinstance(info, dict) and info.get("type") == "registry":
        print(f"{name} {info['version']}")
PY

  (
    cd "$HTDOCS/purwgsl"
    "$PURS_BIN" compile \
      "src/**/*.purs" \
      "kernel/src/**/*.purs" \
      "../mu/src/**/*.purs" \
      "../purlog/src/**/*.purs" \
      "../purescript-backend-optimizer/src/**/*.purs" \
      ".spago/p/*/src/**/*.purs"
    npm ci --no-audit --no-fund --silent
    node tools/bundle.mjs
  )
else
  echo "[bootstrap] 5/5 purwgsl.js skipped or already present."
fi

echo "[bootstrap] Toolchain ready in $HTDOCS"
