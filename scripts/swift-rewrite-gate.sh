#!/bin/sh
# Local gate for the Swift package, app tests and UI tests.
# Serializes heavy builds under /tmp/kestrel-shell-gate.lock.
set -eu

LOCK=/tmp/kestrel-shell-gate.lock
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
    # macOS shlock: fail cleanly if another gate is running.
    if ! /usr/bin/shlock -f "$LOCK" -p $$; then
        echo "another heavy gate holds $LOCK; retry later" >&2
        exit 75
    fi
    trap 'rm -f "$LOCK"' EXIT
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
