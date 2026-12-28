#!/bin/sh
# Builds the KestrelBufferBlood static-library xcframework (macOS arm64,
# iOS arm64, iOS simulator arm64) into Packages/KestrelEngine/BinaryTargets/.
# Requires the Blood 0.0.24 toolchain and Apple SDKs. Modeled on
# scripts/build-kestrel-engine-blood.sh, scoped to this package only.
set -eu

REPO=$(cd "$(dirname "$0")/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelBufferBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-buffer-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include/KestrelBufferBlood"
cat > "$TMP/include/KestrelBufferBlood/module.modulemap" <<'MM'
module KestrelBufferBlood {
    header "kestrel_buffer.h"
    export *
}
MM

cd "$REPO/Packages/KestrelBufferBlood"
blood build kestrel.buffer --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_buffer.h" -o "$TMP/buffer_macos.a"
blood build kestrel.buffer --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/buffer_ios.a"
blood build kestrel.buffer --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/buffer_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/include/KestrelBufferBlood"
    cp "$TMP/include/kestrel_buffer.h" "$TMP/$slice/include/KestrelBufferBlood/"
    cp "$TMP/include/KestrelBufferBlood/module.modulemap" "$TMP/$slice/include/KestrelBufferBlood/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/buffer_macos.a" -headers "$TMP/macos/include" \
    -library "$TMP/buffer_ios.a" -headers "$TMP/ios/include" \
    -library "$TMP/buffer_iossim.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
