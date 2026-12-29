#!/bin/bash
# Kestrel fast inner-loop wrapper (issue #257). The full strict gate stays
# scripts/test-gate.sh; this is for the edit/test cycles in between.
#
# Usage: scripts/dev.sh [--dry-run] <command> [filter]
#   engine <filter>   swift test (KestrelEngine) filtered, no simulator
#   unit <filter>     one filtered unit test on the gate iPad simulator
#   ui <filter>       one filtered UI test on the gate iPad simulator
#   build             compile only (build-for-testing, reused while fresh)
#   reset             erase the dedicated gate simulator (explicit only)
#   --dry-run         print the commands that would run, execute nothing
#
# Filters look like KestrelThemeTests, KestrelTests/AccessibilityTests or
# KestrelUITests/MarksJumpsPanelTests/testJumpListShowsMarkers.
#
# Behaviour:
#   * Heavy work runs under the Mac-wide queue (scripts/with-apple-job-lock.py,
#     issue #260): this script re-execs itself --locked under the queue, so
#     fingerprint/xcodegen/build decisions are made inside the lock.
#   * Per-worktree DerivedData + artifacts under
#     ${KESTREL_DEV_ARTIFACTS:-$TMPDIR/kestrel-dev}/<worktree-id>/ — concurrent
#     worktrees never share build products.
#   * The dedicated "Kestrel Gate iPad Air 4" simulator is left booted
#     between runs, appearance/content size pinned via simctl. UI test
#     suites reset app state themselves via --kestrel-uitest-reset-state
#     (see UITests setUp); the simulator is erased only by `reset` here or
#     by the final gate (test-gate.sh ui). simctl has no orientation pin in
#     this Xcode: a freshly booted gate sim is portrait and the smoke test
#     restores portrait after rotating.
#   * Builds are reused while the working-tree fingerprint (scripts/devlib.py,
#     uncommitted + untracked included) is unchanged: test-without-building
#     against the existing .xctestrun. Any source change rebuilds.
#   * xcodegen generate runs only when project.yml, the source file list, or
#     the generated project says so (devlib stamp), not on every run.
#   * Full logs/results land in the artifact dir; the compact report
#     (scripts/test-report.py, issue #258) prints every failure. The
#     original exit code is always preserved.
#   * Disk guardrails are preserved: simulator/build commands refuse below
#     8 GiB free, and the queue forbids parallel heavy work at any disk size.
#
# Env: KESTREL_DEV_ARTIFACTS, KESTREL_GATE_SIM_NAME (as test-gate.sh),
#      APPLE_TEST_LOCK[_FD|_TIMING_FILE] (queue, see with-apple-job-lock.py).
set -uo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO" || exit 1
# Kestrel's gate intentionally keeps its own dedicated "Kestrel Gate iPad Air 4"
# simulator (never renamed to or shared with the standard pair): the gate
# erases and hard-boots it for deterministic UI runs (docs/testing.md,
# issue #268). Leave this device out of shared-simulator cleanup.
SIM_NAME="${KESTREL_GATE_SIM_NAME:-Kestrel Gate iPad Air 4}"
QUEUE="$REPO/scripts/with-apple-job-lock.py"
REPORT="$REPO/scripts/test-report.py"
DEVLIB="$REPO/scripts/devlib.py"
ART_BASE="${KESTREL_DEV_ARTIFACTS:-${TMPDIR:-/tmp}/kestrel-dev}"

usage() {
  cat <<'EOF'
Usage: scripts/dev.sh [--dry-run] <command> [filter]
  engine <filter>   filtered swift test (Packages/KestrelEngine, no simulator)
  unit <filter>     one filtered unit test (gate iPad simulator)
  ui <filter>       one filtered UI test (gate iPad simulator)
  build             compile only (build-for-testing)
  reset             erase the dedicated gate simulator (explicit only)
  --dry-run         print commands that would run; execute nothing

Examples:
  scripts/dev.sh engine KestrelThemeTests
  scripts/dev.sh unit KestrelTests/AccessibilityTests
  scripts/dev.sh ui KestrelUITests/MarksJumpsPanelTests/testJumpListShowsMarkers
  scripts/dev.sh build
Finish with the strict gate: scripts/test-gate.sh all
EOF
}

die() { echo "dev.sh: $*" >&2; exit 1; }

now_s() { python3 -c 'import time; print(time.time())'; }
elapsed_since() { python3 -c 'import sys, time; print(f"{time.time() - float(sys.argv[1]):.3f}")' "$1"; }

check_disk() {
  local free_kb free_gb
  free_kb=$(df -Pk . | awk 'NR==2 {print $4}')
  free_gb=$((free_kb / 1048576))
  if [ "$free_gb" -lt 8 ]; then
    die "only ${free_gb} GiB free; simulator builds need headroom (see AGENTS.md) — refusing to build"
  fi
  echo "disk: ${free_gb} GiB free"
}

queue_seconds() {
  python3 -c '
import json, sys
try:
    print(json.load(open(sys.argv[1]))["waited_seconds"])
except Exception:
    print(0)
' "$LOCK_TIMING" 2>/dev/null || echo 0
}

print_cmd() { printf '+'; printf ' %q' "$@"; printf '\n'; }

# --- argument parsing ---------------------------------------------------------
DRY_RUN=0
LOCKED=0
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1; shift ;;
    --locked) LOCKED=1; shift ;;   # internal: re-execed under the queue lock
    *) break ;;
  esac
done

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac
CMD="${1:-}"
FILTER="${2:-}"
if [ -n "${3:-}" ]; then
  echo "dev.sh: unexpected extra argument: $3" >&2; usage >&2; exit 2
fi
case "$CMD" in
  engine|unit|ui)
    if [ -z "$FILTER" ]; then
      echo "dev.sh: $CMD needs a filter argument" >&2; usage >&2; exit 2
    fi
    case "$FILTER" in
      -*)
        echo "dev.sh: filter must not start with '-'" >&2; usage >&2; exit 2 ;;
    esac
    if ! grep -Eq '^[A-Za-z0-9_./:()*+-]+$' <<<"$FILTER" || grep -q '\.\.' <<<"$FILTER"; then
      echo "dev.sh: invalid filter: $FILTER" >&2; usage >&2; exit 2
    fi
    ;;
  build|reset)
    if [ -n "$FILTER" ]; then
      echo "dev.sh: $CMD takes no filter argument" >&2; usage >&2; exit 2
    fi
    ;;
  *)
    echo "dev.sh: unknown or missing command: ${CMD:-<none>}" >&2; usage >&2; exit 2
    ;;
esac

# --- per-worktree artifact layout (after validation: --help stays clean) -----
ART_ID=$(python3 "$DEVLIB" art-id "$REPO") || die "could not compute worktree artifact id"
ART="$ART_BASE/$ART_ID"
DD="$ART/DerivedData"
LOCK_TIMING="${APPLE_TEST_LOCK_TIMING_FILE:-$ART/queue-timing.json}"
mkdir -p "$ART" || die "could not create artifact dir $ART"

# --- dry run ------------------------------------------------------------------
if [ "$DRY_RUN" = "1" ]; then
  echo "# dry-run: commands that would run (nothing executed)"
  print_cmd python3 "$QUEUE" --label "kestrel-dev:$CMD" -- bash "$REPO/scripts/dev.sh" --locked "$CMD" ${FILTER:+"$FILTER"}
  case "$CMD" in
    engine)
      print_cmd swift test --package-path Packages/KestrelEngine --filter "$FILTER" \
        --scratch-path "$ART/KestrelEngine.scratch" --xunit-output "$ART/engine-xunit.xml"
      ;;
    build|unit|ui)
      echo "# xcodegen generate (only when project inputs changed)"
      print_cmd xcodebuild build-for-testing -project Kestrel.xcodeproj -scheme Kestrel \
        -destination "platform=iOS Simulator,id=<gate-sim-udid>" -configuration Debug \
        -derivedDataPath "$DD" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO
      if [ "$CMD" != "build" ]; then
        echo "# test-without-building reuses the build above while the tree is unchanged"
        if [ "$CMD" = "ui" ]; then
          print_cmd xcodebuild test-without-building -xctestrun "<derivedData>/Build/Products/Kestrel_Kestrel-UI_*.xctestrun" \
            -destination "platform=iOS Simulator,id=<gate-sim-udid>" -configuration Debug \
            -resultBundlePath "$ART/$CMD.xcresult" -only-testing:"$FILTER" \
            -parallel-testing-enabled NO
        else
          print_cmd xcodebuild test-without-building -xctestrun "<derivedData>/Build/Products/Kestrel_Kestrel-Unit_*.xctestrun" \
            -destination "platform=iOS Simulator,id=<gate-sim-udid>" -configuration Debug \
            -resultBundlePath "$ART/$CMD.xcresult" -only-testing:"$FILTER"
        fi
      fi
      ;;
    reset)
      print_cmd xcrun simctl erase "<gate-sim-udid>"
      ;;
  esac
  echo "# then: scripts/test-report.py summary (original exit code preserved)"
  exit 0
fi

# --- lock orchestration --------------------------------------------------------
case "$CMD" in
  build|unit|ui) check_disk || exit 1 ;;  # fast pre-check; re-checked inside the lock
esac

if [ "$LOCKED" = "0" ] && ! python3 "$QUEUE" --check >/dev/null 2>&1; then
  export APPLE_TEST_LOCK_TIMING_FILE="${APPLE_TEST_LOCK_TIMING_FILE:-$LOCK_TIMING}"
  echo "dev.sh: waiting for Mac-wide queue (artifacts: $ART)…"
  if [ -n "$FILTER" ]; then
    exec python3 "$QUEUE" --label "kestrel-dev:$CMD" -- bash "$REPO/scripts/dev.sh" --locked "$CMD" "$FILTER"
  else
    exec python3 "$QUEUE" --label "kestrel-dev:$CMD" -- bash "$REPO/scripts/dev.sh" --locked "$CMD"
  fi
fi
INNER_T0=$(now_s)

# --- helpers used inside the lock ---------------------------------------------
gate_sim_udid() {
  xcrun simctl list devices available -j | python3 -c "
import json,sys
want=sys.argv[1]
data=json.load(sys.stdin)
for runtime, devices in data.get('devices',{}).items():
    for d in devices:
        if d.get('name')==want and d.get('isAvailable',True):
            print(d['udid']); raise SystemExit
" "$SIM_NAME" || true
}

ensure_gate_sim() {
  local udid device_type runtime
  udid=$(gate_sim_udid)
  if [ -z "$udid" ]; then
    device_type=$(xcrun simctl list devicetypes | grep -E '^iPad Air \(4th generation\) ' | head -1 | sed -E 's/.*\(([^)]+)\).*/\1/')
    runtime=$(xcrun simctl list runtimes available | grep -E '^iOS ' | tail -1 | sed -E 's/.*- (com\.apple\.CoreSimulator\.SimRuntime\.[^ ]+).*/\1/')
    if [ -z "$device_type" ] || [ -z "$runtime" ]; then
      die "no iPad Air 4 device type / iOS runtime; run: xcodebuild -downloadPlatform iOS"
    fi
    udid=$(xcrun simctl create "$SIM_NAME" "$device_type" "$runtime") || die "could not create gate simulator"
    echo "created gate simulator $SIM_NAME ($udid)" >&2
  fi
  printf '%s' "$udid"
}

prepare_gate_sim() { # $1=udid — boot + pin; never erases (inner loop stays booted)
  local udid="$1"
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b >/dev/null || die "gate simulator $udid did not finish booting"
  xcrun simctl ui "$udid" appearance light || true
  # Large is the erased-simulator default the final gate runs with; pinning
  # any other size changes text metrics (and geometry tests) vs the gate.
  xcrun simctl ui "$udid" content_size large || true
  xcrun simctl status_bar "$udid" override --time "9:41" --wifiBars 3 \
    --batteryState charged --batteryLevel 100 || true
}

ensure_xcodegen() {
  if python3 "$DEVLIB" needs-xcodegen "$REPO" --stamp "$ART/xcodegen.stamp" \
       --project "$REPO/Kestrel.xcodeproj/project.pbxproj" >/dev/null 2>&1; then
    echo "xcodegen: project inputs changed — regenerating"
    if ! xcodegen generate >"$ART/xcodegen.log" 2>&1; then
      cat "$ART/xcodegen.log" >&2
      die "xcodegen generate failed (log: $ART/xcodegen.log)"
    fi
    python3 "$DEVLIB" xcodegen-stamp "$REPO" >"$ART/xcodegen.stamp" || die "could not write xcodegen stamp"
  fi
}

find_xctestrun() { # $1=unit|ui|build — build-for-testing emits one
  # .xctestrun per test plan (Kestrel-Unit / Kestrel-UI); picking the wrong
  # plan fails with "isn't a member of the specified test plan".
  case "$1" in
    unit) find "$DD/Build/Products" -name '*Kestrel-Unit*.xctestrun' -print 2>/dev/null | head -1 ;;
    ui) find "$DD/Build/Products" -name '*Kestrel-UI*.xctestrun' -print 2>/dev/null | head -1 ;;
    *) find "$DD/Build/Products" -name '*.xctestrun' -print 2>/dev/null | head -1 ;;
  esac
}

BUILD_SECONDS=0
BUILD_REUSED=0
XCTESTRUN=""
ensure_build() { # $1=udid $2=unit|ui|build; sets BUILD_SECONDS/BUILD_REUSED/XCTESTRUN; exits on failure
  local udid="$1" kind="${2:-build}" fingerprint run_file rc t0
  fingerprint=$(python3 "$DEVLIB" fingerprint "$REPO") || die "could not fingerprint the working tree"
  run_file=$(find_xctestrun "$kind")
  if [ -f "$ART/build-fingerprint" ] && [ "$(cat "$ART/build-fingerprint")" = "$fingerprint" ] \
     && [ -n "$run_file" ] && [ -f "$run_file" ]; then
    BUILD_SECONDS=0; BUILD_REUSED=1; XCTESTRUN="$run_file"
    return 0
  fi
  t0=$(now_s)
  xcodebuild build-for-testing -project Kestrel.xcodeproj -scheme Kestrel \
    -destination "platform=iOS Simulator,id=$udid" -configuration Debug \
    -derivedDataPath "$DD" ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO \
    >"$ART/build.log" 2>&1
  rc=$?
  BUILD_SECONDS=$(elapsed_since "$t0")
  if [ "$rc" != "0" ]; then
    python3 "$REPORT" buildlog "$ART/build.log" \
      --phase "queue=$(queue_seconds)" --phase "build=$BUILD_SECONDS" --exit-code "$rc" || true
    exit "$rc"
  fi
  run_file=$(find_xctestrun "$kind")
  if [ -z "$run_file" ] || [ ! -f "$run_file" ]; then
    die "build-for-testing succeeded but no $kind .xctestrun found under $DD (log: $ART/build.log)"
  fi
  XCTESTRUN="$run_file"
  # Only mark fresh if the tree did not change under the build.
  if [ "$(python3 "$DEVLIB" fingerprint "$REPO")" = "$fingerprint" ]; then
    printf '%s' "$fingerprint" >"$ART/build-fingerprint"
  fi
}

run_engine() {
  local rc t0
  t0=$(now_s)
  rm -f "$ART/engine-xunit.xml"
  swift test --package-path Packages/KestrelEngine --filter "$FILTER" \
    --scratch-path "$ART/KestrelEngine.scratch" \
    --xunit-output "$ART/engine-xunit.xml" >"$ART/engine.log" 2>&1
  rc=$?
  python3 "$REPORT" swiftpm "$ART/engine.log" --xunit "$ART/engine-xunit.xml" \
    --phase "queue=$(queue_seconds)" --phase "tests=$(elapsed_since "$t0")" \
    --exit-code "$rc" || true
  exit "$rc"
}

run_build() {
  local udid rc
  check_disk || exit 1
  ensure_xcodegen
  udid=$(ensure_gate_sim) || exit 1
  prepare_gate_sim "$udid"
  ensure_build "$udid" build
  if [ "$BUILD_REUSED" = "1" ]; then
    echo "build: products current (working tree unchanged) — no compile needed"
    echo "build: test products at $XCTESTRUN"
    exit 0
  fi
  python3 "$REPORT" buildlog "$ART/build.log" \
    --phase "queue=$(queue_seconds)" --phase "build=$BUILD_SECONDS" --exit-code 0 || true
  rc=0
  exit "$rc"
}

run_xcode_test() { # $1=kind(unit|ui)
  local kind="$1" udid sim_seconds t0 rc test_seconds
  local -a test_args attach_args
  check_disk || exit 1
  ensure_xcodegen
  t0=$(now_s)
  udid=$(ensure_gate_sim) || exit 1
  prepare_gate_sim "$udid"
  sim_seconds=$(elapsed_since "$t0")
  ensure_build "$udid" "$kind"
  rm -rf "$ART/$kind.xcresult" "$ART/$kind-attachments"
  test_args=(test-without-building -xctestrun "$XCTESTRUN"
    -destination "platform=iOS Simulator,id=$udid" -configuration Debug
    -resultBundlePath "$ART/$kind.xcresult" -only-testing:"$FILTER")
  if [ "$kind" = "ui" ]; then
    test_args+=(-parallel-testing-enabled NO)
  fi
  t0=$(now_s)
  xcodebuild "${test_args[@]}" >"$ART/$kind.log" 2>&1
  rc=$?
  test_seconds=$(elapsed_since "$t0")
  attach_args=()
  if [ -d "$ART/$kind.xcresult" ] && \
     xcrun xcresulttool export attachments --path "$ART/$kind.xcresult" \
       --output-path "$ART/$kind-attachments" --only-failures \
       >"$ART/$kind-export.log" 2>&1; then
    attach_args=(--attachments-dir "$ART/$kind-attachments")
  fi
  python3 "$REPORT" xcresult "$ART/$kind.xcresult" --log "$ART/$kind.log" \
    ${attach_args[@]+"${attach_args[@]}"} \
    --phase "queue=$(queue_seconds)" --phase "build=$BUILD_SECONDS" \
    --phase "simulator=$sim_seconds" --phase "tests=$test_seconds" \
    --phase "total=$(elapsed_since "$INNER_T0")" --exit-code "$rc" || true
  exit "$rc"
}

run_reset() {
  local udid
  udid=$(ensure_gate_sim) || exit 1
  xcrun simctl shutdown "$udid" 2>/dev/null || true
  xcrun simctl erase "$udid" || die "could not erase gate simulator $udid"
  prepare_gate_sim "$udid"
  echo "reset: gate simulator $SIM_NAME ($udid) erased and re-booted clean"
}

# --- dispatch (inside the lock / nested) ---------------------------------------
echo "=== dev.sh $CMD ${FILTER} (artifacts: $ART) ==="
case "$CMD" in
  engine) run_engine ;;
  build) run_build ;;
  unit) run_xcode_test unit ;;
  ui) run_xcode_test ui ;;
  reset) run_reset ;;
esac
