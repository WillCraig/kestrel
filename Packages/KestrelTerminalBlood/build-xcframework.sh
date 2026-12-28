#!/bin/sh
# Builds the KestrelTerminalBlood static-library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Requires Blood 0.0.24 and Apple SDKs.
# Writes Packages/KestrelEngine/BinaryTargets/KestrelTerminalBlood.xcframework.
set -eu

PKG_DIR=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$PKG_DIR/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelTerminalBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-terminal-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include"
cat > "$TMP/include/module.modulemap" <<'MM'
module KestrelTerminalBlood {
    header "kestrel_terminal.h"
    export *
}
MM

cd "$PKG_DIR"
blood build kestrel.terminal --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_terminal.h" -o "$TMP/terminal_macos.a"
blood build kestrel.terminal --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/terminal_ios.a"
blood build kestrel.terminal --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/terminal_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/include"
    cp "$TMP/$slice.a" "$TMP/$slice/libkestrel_terminal_blood.a" 2>/dev/null || cp "$TMP/terminal_$slice.a" "$TMP/$slice/libkestrel_terminal_blood.a"
    cp "$TMP/include/kestrel_terminal.h" "$TMP/$slice/include/"
    cp "$TMP/include/module.modulemap" "$TMP/$slice/include/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_terminal_blood.a" -headers "$TMP/macos/include" \
    -library "$TMP/ios/libkestrel_terminal_blood.a" -headers "$TMP/ios/include" \
    -library "$TMP/iossim/libkestrel_terminal_blood.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
