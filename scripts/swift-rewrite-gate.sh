#!/bin/sh
# Local gate for the Swift rewrite (architecture §12.3).
# Serializes heavy builds under /tmp/kestrel-shell-gate.lock.
set -eu

LOCK=/tmp/kestrel-shell-gate.lock
STEP="${1:-all}"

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
        UDID=$(xcrun simctl list devices available | /usr/bin/grep -E 'iPad' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
        [ -n "$UDID" ] || { echo "no iPad simulator available" >&2; exit 1; }
        xcodebuild test -project Kestrel.xcodeproj -scheme Kestrel \
          -destination "platform=iOS Simulator,id=$UDID" -configuration Debug \
          CODE_SIGNING_ALLOWED=NO -only-testing:KestrelTests
        ;;

    ui)
        xcodegen generate
        UDID=$(xcrun simctl list devices available | /usr/bin/grep -E 'iPad' | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
        [ -n "$UDID" ] || { echo "no iPad simulator available" >&2; exit 1; }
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
