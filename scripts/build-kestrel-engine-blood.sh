#!/bin/sh
# Builds the combined Blood static library xcframework (KestrelRegexBlood +
# KestrelFuzzyBlood) for macOS arm64, iOS arm64 and iOS simulator arm64.
# Requires the Blood 0.0.24 toolchain and Apple SDKs.
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
XCFRAMEWORK="$REPO/Packages/KestrelEngine/BinaryTargets/KestrelEngineBlood.xcframework"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-engine-blood.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/include"
cat > "$TMP/include/module.modulemap" <<'MM'
module KestrelRegexBlood {
    header "kestrel_regex.h"
    export *
}
module KestrelFuzzyBlood {
    header "kestrel_fuzzy.h"
    export *
}
MM

cd "$REPO/Packages/KestrelRegexBlood"
blood build kestrel.regex --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_regex.h" -o "$TMP/regex_macos.a"
blood build kestrel.regex --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/regex_ios.a"
blood build kestrel.regex --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/regex_iossim.a"

cd "$REPO/Packages/KestrelFuzzyBlood"
blood build kestrel.fuzzy --emit staticlib --opt 3 \
    --emit-header "$TMP/include/kestrel_fuzzy.h" -o "$TMP/fuzzy_macos.a"
blood build kestrel.fuzzy --emit staticlib --opt 3 --target ios-arm64 -o "$TMP/fuzzy_ios.a"
blood build kestrel.fuzzy --emit staticlib --opt 3 --target ios-sim-arm64 -o "$TMP/fuzzy_iossim.a"

for slice in macos ios iossim; do
    mkdir -p "$TMP/$slice/include"
    /usr/bin/libtool -static -o "$TMP/$slice/libkestrel_engine_blood.a" \
        "$TMP/regex_$slice.a" "$TMP/fuzzy_$slice.a" >/dev/null
    cp "$TMP/include/kestrel_regex.h" "$TMP/$slice/include/"
    cp "$TMP/include/kestrel_fuzzy.h" "$TMP/$slice/include/"
    cp "$TMP/include/module.modulemap" "$TMP/$slice/include/"
done

rm -rf "$XCFRAMEWORK"
mkdir -p "$(dirname "$XCFRAMEWORK")"
xcodebuild -create-xcframework \
    -library "$TMP/macos/libkestrel_engine_blood.a" -headers "$TMP/macos/include" \
    -library "$TMP/ios/libkestrel_engine_blood.a" -headers "$TMP/ios/include" \
    -library "$TMP/iossim/libkestrel_engine_blood.a" -headers "$TMP/iossim/include" \
    -output "$XCFRAMEWORK"
echo "built $XCFRAMEWORK"
