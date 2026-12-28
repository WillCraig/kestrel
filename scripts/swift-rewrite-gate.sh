#!/bin/sh
# Local gate for the Swift package, app tests and UI tests.
# Superseded by scripts/test-gate.sh; kept working. Its `all` step waits
# on the Mac-wide job queue (scripts/with-apple-job-lock.py, issue #260)
# instead of the old fail-fast /tmp shlock.
set -eu

REPO=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
QUEUE="$REPO/scripts/with-apple-job-lock.py"
STEP="${1:-all}"

resolve_ipad_udid() {
    # Prefer an existing "iPad Air (4th generation)" simulator, creating one
    # against the first available iOS runtime if none exists; fall back to
    # any available iPad simulator.
    UDID=$(xcrun simctl list devices available \
        | /usr/bin/grep -E 'iPad Air \(4th generation\)' | head -1 \
        | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
    if [ -z "$UDID" ]; then
        DEVICE_TYPE=$(xcrun simctl list devicetypes \
            | /usr/bin/grep -E '^iPad Air \(4th generation\) ' | head -1 \
            | sed -E 's/.*\(([^)]+)\).*/\1/')
        RUNTIME=$(xcrun simctl list runtimes available \
            | /usr/bin/grep -E '^iOS ' | head -1 \
            | sed -E 's/.*- (com\.apple\.CoreSimulator\.SimRuntime\.[^ ]+).*/\1/')
        if [ -n "$DEVICE_TYPE" ] && [ -n "$RUNTIME" ]; then
            UDID=$(xcrun simctl create "Kestrel iPad Air 4" \
                "$DEVICE_TYPE" "$RUNTIME" 2>/dev/null || true)
        fi
    fi
    if [ -z "$UDID" ]; then
        UDID=$(xcrun simctl list devices available \
            | /usr/bin/grep -E 'iPad' | head -1 \
            | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
    fi
    [ -n "$UDID" ] || { echo "no iPad simulator available" >&2; exit 1; }
    echo "$UDID"
}

run_locked() {
    # Re-exec once under the Mac-wide waiting queue; nested calls reuse it.
    if python3 "$QUEUE" --check >/dev/null 2>&1; then
        return 0
    fi
    exec python3 "$QUEUE" --label "kestrel-swift-rewrite-gate:$STEP" \
        -- sh "$REPO/scripts/swift-rewrite-gate.sh" "$STEP"
}

case "$STEP" in
    package)
        swift build --package-path Packages/KestrelEngine
        swift test --package-path Packages/KestrelEngine
        ;;
    app)
        xcodegen generate
        UDID=$(resolve_ipad_udid)
        xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
          -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
          CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests
        ;;

    ui)
        xcodegen generate
        UDID=$(resolve_ipad_udid)
        xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
          -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
          CODE_SIGNING_ALLOWED=NO -only-testing:KestrelUITests -parallel-testing-enabled NO
        ;;
    all)
        run_locked "$@"
        swift build --package-path Packages/KestrelEngine
        swift test --package-path Packages/KestrelEngine
        scripts/check-vendored-licenses.sh
        ;;
    *)
        echo "usage: $0 [package|app|ui|all]" >&2
        exit 2
        ;;
esac
