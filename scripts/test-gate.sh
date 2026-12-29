#!/bin/bash
# Kestrel headless test gate — the single local gate while CI is paused.
# See docs/testing.md for the design and tool evaluations.
#
# Usage: scripts/test-gate.sh <step> [options]
#   doctor      Check tools, versions, simulators and disk; run nothing.
#   engine      swift test for Packages/KestrelEngine (xUnit report written).
#   engine-cov  engine tests + line coverage + baseline ratchet.
#   daemon      swift test for Packages/KestrelRemoteDaemon.
#   blood       blood test for both Blood packages.
#   licenses    vendored-source license/provenance check.
#   file-size   shipping-Swift file-size lint + baseline ratchet (#262).
#   app         KestrelTests on the gate iPad simulator (test plan, coverage).
#   ui          KestrelUITests, serial, on a freshly erased gate simulator.
#   fast        engine + daemon + blood + licenses + file-size (no simulator).
#   all         fast (with engine coverage) + file-size + app + ui. Serialized by lock.
#
# Env: KESTREL_GATE_ARTIFACTS  artifact dir (default $TMPDIR/kestrel-gate)
#      KESTREL_GATE_SIM_NAME   dedicated simulator (never a personal one)
#      UPDATE_BASELINE=1       rewrite scripts/coverage-baseline.json
#      APPLE_TEST_LOCK         Mac-wide queue lock file (issue #260; same
#                              default as Cadentri/MacType — do not diverge)
#
# Heavy steps serialize on the Mac-wide waiting queue
# (scripts/with-apple-job-lock.py): the gate re-execs itself under the
# queue once, so `all` and nested steps share one reservation and other
# repos' heavy jobs wait their turn instead of colliding. Failures are
# reported by scripts/test-report.py (issue #258) from the full logs and
# .xcresult bundles saved under $ART.
set -euo pipefail

REPO=$(cd "$(dirname "$0")/.." && pwd)
cd "$REPO"
ART="${KESTREL_GATE_ARTIFACTS:-${TMPDIR:-/tmp}/kestrel-gate}"
# Kestrel's gate intentionally keeps its own dedicated "Kestrel Gate iPad Air 4"
# simulator (never renamed to or shared with the standard pair): the gate
# erases and hard-boots it for deterministic UI runs (docs/testing.md,
# issue #268). Leave this device out of shared-simulator cleanup.
SIM_NAME="${KESTREL_GATE_SIM_NAME:-Kestrel Gate iPad Air 4}"
QUEUE_SCRIPT="$REPO/scripts/with-apple-job-lock.py"
REPORT_SCRIPT="$REPO/scripts/test-report.py"
LOCK_TIMING="${APPLE_TEST_LOCK_TIMING_FILE:-$ART/queue-timing.json}"
mkdir -p "$ART"

say() { printf "\n=== %s ===\n" "$*"; }
die() { echo "test-gate: $*" >&2; exit 1; }
now_s() { python3 -c 'import time; print(time.time())'; }
elapsed_since() { python3 -c 'import sys, time; print(f"{time.time() - float(sys.argv[1]):.3f}")' "$1"; }

ensure_locked() { # $1 = step name; re-exec under the Mac-wide queue once
  if python3 "$QUEUE_SCRIPT" --check >/dev/null 2>&1; then
    return 0 # nested: an outer wrapper (dev.sh / `all`) already holds it
  fi
  export APPLE_TEST_LOCK_TIMING_FILE="$LOCK_TIMING"
  echo "test-gate: waiting for the Mac-wide job queue (see: python3 $QUEUE_SCRIPT --status)" >&2
  exec python3 "$QUEUE_SCRIPT" --label "kestrel-test-gate:$1" \
    -- bash "$REPO/scripts/test-gate.sh" "$1"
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

check_disk() {
  free_kb=$(df -Pk . | awk 'NR==2 {print $4}')
  free_gb=$((free_kb / 1048576))
  if [ "$free_gb" -lt 8 ]; then
    die "only ${free_gb} GiB free; simulator builds need headroom (see AGENTS.md)"
  fi
  echo "disk: ${free_gb} GiB free"
}

# --- dedicated deterministic simulator --------------------------------------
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
  udid=$(gate_sim_udid)
  if [ -z "$udid" ]; then
    device_type=$(xcrun simctl list devicetypes | grep -E '^iPad Air \(4th generation\) ' | head -1 | sed -E 's/.*\(([^)]+)\).*/\1/')
    runtime=$(xcrun simctl list runtimes available | grep -E '^iOS ' | tail -1 | sed -E 's/.*- (com\.apple\.CoreSimulator\.SimRuntime\.[^ ]+).*/\1/')
    [ -n "$device_type" ] && [ -n "$runtime" ] || die "no iPad Air 4 device type / iOS runtime; run: xcodebuild -downloadPlatform iOS"
    udid=$(xcrun simctl create "$SIM_NAME" "$device_type" "$runtime")
    echo "created gate simulator $SIM_NAME ($udid)" >&2
  fi
  echo "$udid"
}

prepare_gate_sim() { # $1=udid $2=erase(0|1)
  udid="$1"
  if [ "${2:-0}" = "1" ]; then
    xcrun simctl shutdown "$udid" 2>/dev/null || true
    xcrun simctl erase "$udid"
    echo "erased gate simulator for a deterministic UI run"
  fi
  xcrun simctl boot "$udid" 2>/dev/null || true
  xcrun simctl bootstatus "$udid" -b >/dev/null
  # Determinism: fixed appearance and status bar in every screenshot.
  xcrun simctl ui "$udid" appearance light || true
  xcrun simctl status_bar "$udid" override --time "9:41" --wifiBars 3 \
    --batteryState charged --batteryLevel 100 || true
}

# --- steps -------------------------------------------------------------------
doctor() {
  say "doctor"
  xcodebuild -version
  swift --version | head -1
  for t in xcodegen xcbeautify mobilebuildmcp opencode blood idb maestro tear; do
    printf "%-16s %s\n" "$t" "$(command -v "$t" || echo 'MISSING (see docs/testing.md)')"
  done
  xcrun mcp-server status 2>&1 | head -2 || true
  existing=$(gate_sim_udid)
  echo "gate simulator: $SIM_NAME -> ${existing:-not created yet (app/ui steps create it)}"
  python3 "$QUEUE_SCRIPT" --status 2>/dev/null | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    holder = data.get('holder')
    if holder:
        who = f\"{holder.get('label')} pid {holder.get('pid')}\"
    elif data.get('lock_busy'):
        who = 'held by a non-queue-aware job (no holder record)'
    else:
        who = 'none'
    print(f\"job queue: holder {who}; waiting {len(data.get('queue') or [])}\")
except Exception:
    print('job queue: status unavailable')
" || echo "job queue: status unavailable"
  xcrun simctl list devices available | grep -E 'iPad' || die "no iPad simulator; run: xcodebuild -downloadPlatform iOS"
  check_disk
  echo "artifacts: $ART"
}

swift_test_logged() { # $1=log-name $2=xunit-path; rest: swift test args.
  # Full log kept on disk; test-report.py prints *every* failure merged
  # by test (the old tail-30 grep once hid a failing test's name).
  local log_name="$1" xunit="$2" log rc=0 t0
  shift 2
  log="$ART/$log_name"
  t0=$(now_s)
  swift test "$@" > "$log" 2>&1 || rc=$?
  if [ -f "$xunit" ]; then
    python3 "$REPORT_SCRIPT" swiftpm "$log" --xunit "$xunit" \
      --phase "queue=$(queue_seconds)" --phase "tests=$(elapsed_since "$t0")" \
      --exit-code "$rc" || true
  else
    python3 "$REPORT_SCRIPT" swiftpm "$log" \
      --phase "queue=$(queue_seconds)" --phase "tests=$(elapsed_since "$t0")" \
      --exit-code "$rc" || true
  fi
  return "$rc"
}

engine() {
  say "engine: swift test (KestrelEngine)"
  swift_test_logged engine.log "$ART/engine-xunit.xml" \
    --package-path Packages/KestrelEngine --xunit-output "$ART/engine-xunit.xml"
}

engine_cov() {
  say "engine: swift test with coverage (KestrelEngine)"
  swift_test_logged engine.log "$ART/engine-xunit.xml" \
    --package-path Packages/KestrelEngine \
    --enable-code-coverage --xunit-output "$ART/engine-xunit.xml"
  cov_path=$(swift test --package-path Packages/KestrelEngine --show-code-coverage-path)
  say "engine coverage vs baseline"
  if [ "${UPDATE_BASELINE:-0}" = "1" ]; then
    python3 scripts/coverage-summary.py swiftpm "$cov_path" --write-baseline scripts/coverage-baseline.json
  else
    python3 scripts/coverage-summary.py swiftpm "$cov_path" --baseline scripts/coverage-baseline.json
  fi
}

daemon() {
  say "daemon: swift test (KestrelRemoteDaemon)"
  swift_test_logged daemon.log "$ART/daemon-xunit.xml" \
    --package-path Packages/KestrelRemoteDaemon --xunit-output "$ART/daemon-xunit.xml"
}

blood_tests() {
  say "blood: package tests"
  command -v blood >/dev/null || die "blood toolchain not on PATH"
  (cd Packages/KestrelRegexBlood && blood test)
  (cd Packages/KestrelFuzzyBlood && blood test)
  (cd Packages/KestrelFindBlood && blood test)
  (cd Packages/KestrelBufferBlood && blood test)
  (cd Packages/KestrelSyntaxBlood && blood test)
  (cd Packages/KestrelGitBlood && blood test)
  (cd Packages/KestrelTasksBlood && blood test)
  (cd Packages/KestrelTerminalBlood && blood test)
}

licenses() { say "licenses"; scripts/check-vendored-licenses.sh; }

file_sizes() {
  say "file-size lint (shipping Swift sources, baseline ratchet)"
  python3 scripts/check-file-size.py
}

xcode_test() { # $1=plan $2=result-name $3=erase $4..=extra args
  local plan="$1" name="$2" erase="$3" udid rc t0 sim_seconds test_seconds
  local -a attach_args
  shift 3
  check_disk
  xcodegen generate
  t0=$(now_s)
  udid=$(ensure_gate_sim)
  prepare_gate_sim "$udid" "$erase"
  sim_seconds=$(elapsed_since "$t0")
  rm -rf "$ART/$name.xcresult" "$ART/$name-attachments"
  say "xcodebuild test -testPlan $plan on $SIM_NAME ($udid) (full log: $ART/$name.log)"
  t0=$(now_s)
  rc=0
  xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
    -testPlan "$plan" \
    -destination "platform=iOS Simulator,id=$udid" -configuration Debug \
    -resultBundlePath "$ART/$name.xcresult" \
    ARCHS=arm64 ONLY_ACTIVE_ARCH=YES CODE_SIGNING_ALLOWED=NO "$@" \
    >"$ART/$name.log" 2>&1 || rc=$?
  test_seconds=$(elapsed_since "$t0")
  attach_args=()
  if [ -d "$ART/$name.xcresult" ] && \
     xcrun xcresulttool export attachments --path "$ART/$name.xcresult" \
       --output-path "$ART/$name-attachments" --only-failures \
       >"$ART/$name-export.log" 2>&1; then
    attach_args=(--attachments-dir "$ART/$name-attachments")
  fi
  python3 "$REPORT_SCRIPT" xcresult "$ART/$name.xcresult" --log "$ART/$name.log" \
    ${attach_args[@]+"${attach_args[@]}"} \
    --phase "queue=$(queue_seconds)" --phase "simulator=$sim_seconds" \
    --phase "build+tests=$test_seconds" --exit-code "$rc" || true
  return "$rc"
}

app() {
  xcode_test Kestrel-Unit app-unit 0
  say "app coverage vs baseline (Kestrel.app)"
  xcrun xccov view --report --json "$ART/app-unit.xcresult" > "$ART/app-xccov.json"
  if [ "${UPDATE_BASELINE:-0}" = "1" ]; then
    python3 scripts/coverage-summary.py xccov "$ART/app-xccov.json" --write-baseline scripts/coverage-baseline.json
  else
    python3 scripts/coverage-summary.py xccov "$ART/app-xccov.json" --baseline scripts/coverage-baseline.json
  fi
}

ui() {
  # UI smoke only: retry a failed test once. XCUITest on a loaded Mac
  # intermittently stalls a launch (observed Dec 2026: different test
  # each time, always green alone). Retries are recorded as flaky in
  # the .xcresult — inspect them; a test that flakes twice is a bug.
  # Unit/engine steps never retry.
  xcode_test Kestrel-UI app-ui 1 -parallel-testing-enabled NO \
    -retry-tests-on-failure -test-iterations 2 \
    -test-repetition-relaunch-enabled YES
}

step="${1:-all}"
case "$step" in
  doctor) doctor ;;
  engine) ensure_locked engine; engine ;;
  engine-cov) ensure_locked engine-cov; engine_cov ;;
  daemon) ensure_locked daemon; daemon ;;
  blood) ensure_locked blood; blood_tests ;;
  licenses) licenses ;;
  file-size) file_sizes ;;
  app) ensure_locked app; app ;;
  ui) ensure_locked ui; ui ;;
  fast) ensure_locked fast; engine; daemon; blood_tests; licenses; file_sizes ;;
  all) ensure_locked all; engine_cov; daemon; blood_tests; licenses; file_sizes; app; ui ;;
  *) echo "usage: $0 [doctor|engine|engine-cov|daemon|blood|licenses|file-size|app|ui|fast|all]" >&2; exit 2 ;;
esac
say "PASS: $step (artifacts in $ART)"
