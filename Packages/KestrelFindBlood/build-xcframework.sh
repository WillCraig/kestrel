#!/bin/sh
# Builds KestrelFindBlood for macOS arm64, iOS arm64 and iOS simulator
# arm64 and merges it into the combined KestrelEngineBlood.xcframework
# (one modulemap declaring the KestrelRegexBlood, KestrelFuzzyBlood and
# KestrelFindBlood modules).
#
# Why not a standalone KestrelFindBlood.xcframework binaryTarget?
# SwiftPM flattens every xcframework's Headers/module.modulemap to
# Products/<config>/include/module.modulemap, so two binary targets in
# one build graph fail with "duplicate output file ... module.modulemap"
# (verified with Swift 6.4 llbuild). Renaming the modulemap breaks
# clang module resolution. The combined xcframework is therefore the
# only buildable packaging; this script leaves
# scripts/build-kestrel-engine-blood.sh untouched — run that first for
# a clean combined binary, then this script to fold find in.
# Requires the Blood 0.0.24 toolchain and Apple SDKs.
set -eu

REPO=$(cd "$(dirname "$0")/../.." && pwd)
COMB="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelEngineBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-find-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

if nm "$COMB/macos-arm64/libkestrel_engine_blood.a" 2>/dev/null | grep -q "kestrel_find_literal"; then
    echo "kestrel_find_literal already merged into $COMB; nothing to do"
    echo "(rebuild the combined xcframework with scripts/build-kestrel-engine-blood.sh to redo the merge)"
    exit 0
fi

cd "$REPO/Packages/KestrelFindBlood"
blood build kestrel.find --emit staticlib --opt 3 \
    --emit-header "$TMP/kestrel_find.h" -o "$TMP/find_macos.a"
blood build kestrel.find --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/find_ios.a"
blood build kestrel.find --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/find_iossim.a"

cat > "$TMP/module.modulemap" <<'MM'
module KestrelRegexBlood {
    header "kestrel_regex.h"
    export *
}
module KestrelFuzzyBlood {
    header "kestrel_fuzzy.h"
    export *
}
module KestrelFindBlood {
    header "kestrel_find.h"
    export *
}
MM

for pair in "macos-arm64 find_macos.a" "ios-arm64 find_ios.a" "ios-arm64-simulator find_iossim.a"; do
    set -- $pair
    slice=$1
    lib=$2
    /usr/bin/libtool -static -o "$TMP/merged.a" \
        "$COMB/$slice/libkestrel_engine_blood.a" "$TMP/$lib" >/dev/null
    mv "$TMP/merged.a" "$COMB/$slice/libkestrel_engine_blood.a"
    cp "$TMP/kestrel_find.h" "$COMB/$slice/Headers/"
    cp "$TMP/module.modulemap" "$COMB/$slice/Headers/module.modulemap"
done
echo "merged KestrelFindBlood into $COMB"
