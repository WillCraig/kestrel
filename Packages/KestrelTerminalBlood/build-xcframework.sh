#!/bin/sh
# Builds the KestrelTerminalBlood static library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Headers live under Headers/KestrelTerminalBlood/
# so SwiftPM's shared include dir does not collide with KestrelEngineBlood's modulemap.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelTerminalBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-terminal-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/Headers/KestrelTerminalBlood"
cat > "$TMP/Headers/KestrelTerminalBlood/module.modulemap" <<'MM'
module KestrelTerminalBlood {
    header "kestrel_terminal.h"
    export *
}
MM

cd "$HERE"
blood build kestrel.terminal --emit staticlib --opt 3 \
    --emit-header "$TMP/Headers/KestrelTerminalBlood/kestrel_terminal.h" -o "$TMP/terminal_macos.a"
blood build kestrel.terminal --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/terminal_ios.a"
blood build kestrel.terminal --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/terminal_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/Headers/KestrelTerminalBlood"
    cp "$TMP/terminal_$slice.a" "$TMP/$slice/libkestrel_terminal_blood.a"
    cp "$TMP/Headers/KestrelTerminalBlood/kestrel_terminal.h" "$TMP/$slice/Headers/KestrelTerminalBlood/"
    cp "$TMP/Headers/KestrelTerminalBlood/module.modulemap" "$TMP/$slice/Headers/KestrelTerminalBlood/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_terminal_blood.a" -headers "$TMP/macos/Headers" \
    -library "$TMP/ios/libkestrel_terminal_blood.a" -headers "$TMP/ios/Headers" \
    -library "$TMP/iossim/libkestrel_terminal_blood.a" -headers "$TMP/iossim/Headers" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
