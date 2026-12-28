#!/bin/sh
# Builds the KestrelTasksBlood static library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Modelled on scripts/build-kestrel-engine-blood.sh.
# Requires the Blood 0.0.24 toolchain and Apple SDKs.
# NOTE: headers live in a `Headers` directory (not `include`) so SwiftPM does
# not collide with KestrelEngineBlood.xcframework's module.modulemap output.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelTasksBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-tasks-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/Headers/KestrelTasksBlood"
cat > "$TMP/Headers/KestrelTasksBlood/module.modulemap" <<'MM'
module KestrelTasksBlood {
    header "kestrel_tasks.h"
    export *
}
MM

cd "$HERE"
blood build kestrel.tasks --emit staticlib --opt 3 \
    --emit-header "$TMP/Headers/KestrelTasksBlood/kestrel_tasks.h" -o "$TMP/tasks_macos.a"
blood build kestrel.tasks --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/tasks_ios.a"
blood build kestrel.tasks --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/tasks_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/Headers/KestrelTasksBlood"
    cp "$TMP/tasks_$slice.a" "$TMP/$slice/libkestrel_tasks_blood.a"
    cp "$TMP/Headers/KestrelTasksBlood/kestrel_tasks.h" "$TMP/$slice/Headers/KestrelTasksBlood/"
    cp "$TMP/Headers/KestrelTasksBlood/module.modulemap" "$TMP/$slice/Headers/KestrelTasksBlood/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_tasks_blood.a" -headers "$TMP/macos/Headers" \
    -library "$TMP/ios/libkestrel_tasks_blood.a" -headers "$TMP/ios/Headers" \
    -library "$TMP/iossim/libkestrel_tasks_blood.a" -headers "$TMP/iossim/Headers" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
