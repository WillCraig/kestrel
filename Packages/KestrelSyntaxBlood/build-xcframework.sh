#!/bin/sh
# Builds the KestrelSyntaxBlood static library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Requires Blood 0.0.24 and Apple SDKs.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelSyntaxBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-syntax-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include"
cat > "$TMP/include/module.modulemap" <<'MM'
module KestrelSyntaxBlood {
    header "kestrel_syntax.h"
    export *
}
MM

cd "$HERE"
blood build kestrel.syntax --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_syntax.h" -o "$TMP/syntax_macos.a"
blood build kestrel.syntax --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/syntax_ios.a"
blood build kestrel.syntax --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/syntax_iossim.a"

for slice in macos ios iossim; do
    # Headers live in a KestrelSyntaxBlood/ subdirectory: SwiftPM copies
    # binary-target modulemaps into a shared include dir, where a bare
    # module.modulemap collides with KestrelEngineBlood's.
    mkdir -p "$TMP/$slice/include/KestrelSyntaxBlood"
    cp "$TMP/syntax_$slice.a" "$TMP/$slice/libkestrel_syntax_blood.a"
    cp "$TMP/include/kestrel_syntax.h" "$TMP/$slice/include/KestrelSyntaxBlood/"
    cp "$TMP/include/module.modulemap" "$TMP/$slice/include/KestrelSyntaxBlood/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_syntax_blood.a" -headers "$TMP/macos/include" \
    -library "$TMP/ios/libkestrel_syntax_blood.a" -headers "$TMP/ios/include" \
    -library "$TMP/iossim/libkestrel_syntax_blood.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
