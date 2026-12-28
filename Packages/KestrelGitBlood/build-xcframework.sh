#!/bin/sh
# Builds the KestrelGitBlood static library xcframework for macOS arm64,
# iOS arm64 and iOS simulator arm64. Requires the Blood 0.0.24 toolchain
# and Apple SDKs. Modeled on scripts/build-kestrel-engine-blood.sh.
set -eu

REPO=$(cd "$(dirname "$0")/../.." && pwd)
PKG="$REPO/Packages/KestrelGitBlood"
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelGitBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-git-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include"

cd "$PKG"
blood build kestrel.git --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_git.h" -o "$TMP/git_macos.a"
blood build kestrel.git --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/git_ios.a"
blood build kestrel.git --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/git_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/include"
    cp "$TMP/git_$slice.a" "$TMP/$slice/libkestrel_git_blood.a"
    cp "$TMP/include/kestrel_git.h" "$TMP/$slice/include/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_git_blood.a" -headers "$TMP/macos/include" \
    -library "$TMP/ios/libkestrel_git_blood.a" -headers "$TMP/ios/include" \
    -library "$TMP/iossim/libkestrel_git_blood.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
# Keep the C shim target's checked-in header in sync with the
# generated header (see Sources/CKestrelGitBlood).
cp "$TMP/include/kestrel_git.h" "$REPO/Packages/KestrelEngine/Sources/CKestrelGitBlood/include/kestrel_git.h"
echo "built $XCFRAMEWORK"
