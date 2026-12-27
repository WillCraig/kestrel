#!/bin/sh
# Rebuilds the Blood-backed KestrelRegexBlood.xcframework for macOS, iOS and
# the iOS simulator. Run from anywhere; requires the Blood 0.0.24 toolchain
# and the Apple SDKs.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
ENGINE=$(cd "$HERE/../KestrelEngine" && pwd)
XCFRAMEWORK="$ENGINE/BinaryTargets/KestrelRegexBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-regex-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include" "$TMP/macos/include" "$TMP/ios/include" "$TMP/iossim/include"
cp "$HERE/include/module.modulemap" "$TMP/include/"

cd "$HERE"
blood build kestrel.regex --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_regex.h" \
    -o "$TMP/libkestrel_regex_macos.a"
blood build kestrel.regex --emit staticlib --opt 3 --target ios-arm64 \
    -o "$TMP/libkestrel_regex_ios.a"
blood build kestrel.regex --emit staticlib --opt 3 --target ios-sim-arm64 \
    -o "$TMP/libkestrel_regex_iossim.a"

cp "$TMP/libkestrel_regex_macos.a" "$TMP/macos/libkestrel_regex.a"
cp "$TMP/libkestrel_regex_ios.a" "$TMP/ios/libkestrel_regex.a"
cp "$TMP/libkestrel_regex_iossim.a" "$TMP/iossim/libkestrel_regex.a"
cp "$TMP/include/kestrel_regex.h" "$TMP/macos/include/"
cp "$TMP/include/kestrel_regex.h" "$TMP/ios/include/"
cp "$TMP/include/kestrel_regex.h" "$TMP/iossim/include/"
cp "$HERE/include/module.modulemap" "$TMP/macos/include/"
cp "$HERE/include/module.modulemap" "$TMP/ios/include/"
cp "$HERE/include/module.modulemap" "$TMP/iossim/include/"

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_regex.a" -headers "$TMP/macos/include" \
    -library "$TMP/ios/libkestrel_regex.a" -headers "$TMP/ios/include" \
    -library "$TMP/iossim/libkestrel_regex.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
