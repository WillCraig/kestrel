#!/bin/sh
# Swift benchmark gate runner (architecture §8 / §12.4).
# Usage: scripts/swift-rewrite-bench-gate.sh [--filter NAME] [--baseline FILE]
#
# Runs KestrelEngineBench in release mode, writes a timestamped JSON report
# under docs/benchmarks/ (gitignored? reports are optional artifacts) and
# checks a small set of absolute budgets plus optional >5% regression against
# a previous report when --baseline is supplied.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRATCH="${KESTREL_BENCH_SCRATCH:-/private/var/folders/r3/tcm7plvn161fhf4fxqysqyjc0000gq/T/opencode/kestrel-bench-build}"
OUT_DIR="$ROOT/docs/benchmarks"
mkdir -p "$OUT_DIR"
STAMP=$(date +%Y%m%d-%H%M%S)
OUT="$OUT_DIR/$STAMP.json"
FILTER=""
BASELINE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --filter) FILTER="$2"; shift 2 ;;
    --baseline) BASELINE="$2"; shift 2 ;;
    --out) OUT="$2"; shift 2 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done
ARGS="--iterations 10 --warmup 2 --json $OUT"
[ -n "$FILTER" ] && ARGS="$ARGS --filter $FILTER"
# shellcheck disable=SC2086
swift run -c release --package-path "$ROOT/Packages/KestrelEngine" \
  --scratch-path "$SCRATCH" KestrelEngineBench $ARGS
python3 - "$OUT" "${BASELINE:-}" <<'PY'
import json, sys
out = json.load(open(sys.argv[1]))
samples = {s['name']: s for s in out['samples']}
# Absolute budgets (ms -> ns) from architecture §1 / core benches.
budgets_ms = {
    'frame_encode_60_rows': 0.5,
    'fuzzy_top_k_100k_paths': 16.0,
}
fail = False
for name, budget in budgets_ms.items():
    if name in samples and samples[name]['p50Ns'] > budget * 1e6:
        print(f"BUDGET FAIL {name}: p50 {samples[name]['p50Ns']/1e6:.3f} ms > {budget} ms")
        fail = True
if len(sys.argv) > 2 and sys.argv[2]:
    base = {s['name']: s for s in json.load(open(sys.argv[2]))['samples']}
    for name, cur in samples.items():
        if name in base:
            old = base[name]['p50Ns']
            if old > 0 and cur['p50Ns'] > old * 1.05:
                print(f"REGRESSION {name}: p50 {cur['p50Ns']/1e6:.3f} ms vs baseline {old/1e6:.3f} ms (>5%)")
                fail = True
print("benchmark gate passed" if not fail else "benchmark gate failed")
sys.exit(1 if fail else 0)
PY
