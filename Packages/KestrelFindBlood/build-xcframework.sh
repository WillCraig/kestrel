#!/bin/sh
# Builds the KestrelFindBlood static-library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Standalone counterpart of
# scripts/build-kestrel-engine-blood.sh scoped to this package only, so
# parallel Blood-port worktrees never fight over the combined binary.
# Requires the Blood 0.0.24 toolchain and Apple SDKs.
set -eu

REPO=$(cd "$(dirname "$0")/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelFindBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-find-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include"
cat > "$TMP/include/module.modulemap" <<'MM'
module KestrelFindBlood {
    header "kestrel_find.h"
    export *
}
MM

cd "$REPO/Packages/KestrelFindBlood"
blood build kestrel.find --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_find.h" -o "$TMP/find_macos.a"
blood build kestrel.find --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/find_ios.a"
blood build kestrel.find --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/find_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/include"
    cp "$TMP/include/kestrel_find.h" "$TMP/$slice/include/"
    cp "$TMP/include/module.modulemap" "$TMP/$slice/include/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/find_macos.a" -headers "$TMP/macos/include" \
    -library "$TMP/find_ios.a" -headers "$TMP/ios/include" \
    -library "$TMP/find_iossim.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
