#!/usr/bin/env bash
# Reproducible sequential benchmark harness for Octopurs 6-runtime wire & chaos suites.
# Intended to be run on a quiet machine (single workload, no concurrent CPU contention).
# Compares OCTO_TRANSPORT=shm vs OCTO_TRANSPORT=uds on:
#   1) 6-runtime wire property fuzzer (0..4 MiB Bytes, 64 KiB SHM boundary, extended types)
#   2) 6-runtime chaos & streaming backpressure suite (OCTO_STREAM_WINDOW=1 vs 64)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
RUNS="${BENCH_RUNS:-5}"

if [[ ! -x "$BIN" ]]; then
  echo "Building release bin/octopurs..."
  make -C "$ROOT" build
fi

TMP_DIR="$(mktemp -d /tmp/octopurs-bench.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "=== Pre-building release artifacts (excluded from timing) ==="
"$BIN" build "$ROOT/tests/wire-fuzz-suite" --release -q
"$BIN" build "$ROOT/tests/chaos-suite" --release -q

time_cmd() {
  local label="$1"
  shift
  local times=()
  local i start_ns end_ns elapsed_ms run_dir leaked
  for i in $(seq 1 "$RUNS"); do
    run_dir="$TMP_DIR/run-${label//[^a-zA-Z0-9_-]/_}-${i}"
    mkdir -p "$run_dir"
    start_ns="$(python3 -c 'import time; print(time.perf_counter_ns())')"
    OCTO_RUN_DIR="$run_dir" "$@" >/dev/null 2>"$TMP_DIR/bench.err"
    end_ns="$(python3 -c 'import time; print(time.perf_counter_ns())')"
    leaked="$(find "$run_dir" -maxdepth 1 \( -name '*.sock' -o -name '*.shm' -o -name 'shm-*.bin' \) 2>/dev/null | wc -l | tr -d ' ')"
    if [[ "$leaked" != "0" ]]; then
      echo "ERROR: $label iter $i leaked $leaked files" >&2
      exit 1
    fi
    elapsed_ms="$(python3 -c "print(f'{($end_ns - $start_ns) / 1e6:.2f}')")"
    times+=("$elapsed_ms")
    rm -rf "$run_dir"
  done
  python3 - "$label" "${times[@]}" <<'PYEOF'
import statistics, sys
label = sys.argv[1]
vals = [float(x) for x in sys.argv[2:]]
print(f"{label:42s} runs={len(vals)} min={min(vals):8.2f}ms  median={statistics.median(vals):8.2f}ms  max={max(vals):8.2f}ms")
PYEOF
}

echo ""
echo "=== Benchmark Results (N=$RUNS sequential runs per configuration) ==="
time_cmd "wire-fuzz-suite (OCTO_TRANSPORT=shm)" \
  env OCTO_TRANSPORT=shm "$BIN" run "$ROOT/tests/wire-fuzz-suite" --release --no-trace
time_cmd "wire-fuzz-suite (OCTO_TRANSPORT=uds)" \
  env OCTO_TRANSPORT=uds "$BIN" run "$ROOT/tests/wire-fuzz-suite" --release --no-trace
time_cmd "chaos-suite (shm, window=1)" \
  env OCTO_TRANSPORT=shm OCTO_STREAM_WINDOW=1 "$BIN" run "$ROOT/tests/chaos-suite" --release --no-trace
time_cmd "chaos-suite (uds, window=1)" \
  env OCTO_TRANSPORT=uds OCTO_STREAM_WINDOW=1 "$BIN" run "$ROOT/tests/chaos-suite" --release --no-trace
time_cmd "chaos-suite (shm, window=64)" \
  env OCTO_TRANSPORT=shm OCTO_STREAM_WINDOW=64 "$BIN" run "$ROOT/tests/chaos-suite" --release --no-trace
time_cmd "chaos-suite (uds, window=64)" \
  env OCTO_TRANSPORT=uds OCTO_STREAM_WINDOW=64 "$BIN" run "$ROOT/tests/chaos-suite" --release --no-trace

echo ""
echo "=== Wire Trace Breakdown (SHM 64 KiB boundary & 4 MiB overflow) ==="
TRACE_DIR="$TMP_DIR/trace-shm"
mkdir -p "$TRACE_DIR"
OCTO_RUN_DIR="$TRACE_DIR" OCTO_SHM_AUTO_BYTES=0 OCTO_TRACE=1 OCTO_TRANSPORT=shm \
  "$BIN" run "$ROOT/tests/wire-fuzz-suite" --release --trace >/dev/null 2>"$TMP_DIR/trace-shm.err"
grep -m 16 -E "in=65536B|in=65537B|out=65537B|out=4194308B" "$TMP_DIR/trace-shm.err"
rm -rf "$TRACE_DIR"
echo "Benchmark complete (0 leaked sockets/.shm files)."
