#!/usr/bin/env bash
# Builds kestrel-capi from the monorepo's core/ directory (the Rust engine,
# formerly WillCraig/kestrel-core; history preserved under core/) for iOS
# device and iOS Simulator and packages Frameworks/KestrelCore.xcframework.
#
# Slices: ios-arm64 (device) and ios-arm64_x86_64-simulator (fat, so Xcode
# simulator builds pass on both Apple Silicon and Intel Macs). With
# KESTREL_CORE_SIM_ONLY=1 the output has only ios-arm64-simulator.
#
# Local sources only: nothing is cloned, fetched or pinned. The built core
# revision is the core/ tree checked out in this repository. To build a
# different kestrel-core checkout or worktree instead, set
# KESTREL_CORE_DIR=<path> (default: <repo>/core).
#
# KESTREL_CORE_SIM_ONLY=1 builds only the arm64 iOS Simulator slice
# (aarch64-apple-ios-sim) and packages an XCFramework containing just that
# slice. CI uses this because its runners are Apple Silicon and it only
# builds/tests for the arm64 simulator. Default (0/unset) keeps the full
# device + fat simulator XCFramework used for local and device builds.
set -euo pipefail

DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-17.0}"
SIM_ONLY="${KESTREL_CORE_SIM_ONLY:-0}"
case "$SIM_ONLY" in
  0|1) ;;
  *)
    echo "error: KESTREL_CORE_SIM_ONLY must be 0 or 1 (got '$SIM_ONLY')" >&2
    exit 1
    ;;
esac
# x86_64-apple-ios is Rust's x86_64 *simulator* triple (there is no x86_64
# iOS device); the -sim suffix exists only for aarch64.
if [ "$SIM_ONLY" = "1" ]; then
  TARGETS=(aarch64-apple-ios-sim)
else
  TARGETS=(aarch64-apple-ios aarch64-apple-ios-sim x86_64-apple-ios)
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CORE_DIR="${KESTREL_CORE_DIR:-$ROOT/core}"
OUT="$ROOT/Frameworks/KestrelCore.xcframework"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-xcframework.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

command -v xcodebuild >/dev/null 2>&1 || {
  echo "error: xcodebuild not found; install Xcode." >&2
  exit 1
}
command -v lipo >/dev/null 2>&1 || {
  echo "error: lipo not found; install the Xcode command line tools." >&2
  exit 1
}

# Prefer the rustup-managed toolchain when rustup is present: a Homebrew
# cargo/rustc earlier in PATH cannot see rustup-installed targets (and vice
# versa), and some rustup installs do not prepend the toolchain to PATH, so
# resolve the toolchain binaries directly and pin RUSTC for cargo.
# `rustup target add` is non-fatal — the cargo build below fails with a clear
# message if a target really is missing.
CARGO_BIN=cargo
if command -v rustup >/dev/null 2>&1; then
  rustup target add "${TARGETS[@]}" \
    || echo "warning: rustup target add failed; continuing with installed targets" >&2
  CARGO_BIN="$(rustup which cargo)"
  export RUSTC="$(rustup which rustc)"
elif ! command -v cargo >/dev/null 2>&1; then
  echo "error: cargo/rustup not found; install Rust from https://rustup.rs" >&2
  exit 1
fi

# --- Use the local core tree (no clone / fetch / pin) ------------------------
if [ ! -f "$CORE_DIR/Cargo.toml" ] \
  || [ ! -f "$CORE_DIR/crates/capi/include/kestrel.h" ]; then
  echo "error: $CORE_DIR does not look like the kestrel core tree (missing Cargo.toml or crates/capi/include/kestrel.h)" >&2
  if [ -n "${KESTREL_CORE_DIR:-}" ]; then
    echo "error: check KESTREL_CORE_DIR=$CORE_DIR" >&2
  else
    echo "error: core/ is missing from this checkout; run this script from the Kestrel monorepo" >&2
  fi
  exit 1
fi
if [ -n "${KESTREL_CORE_DIR:-}" ]; then
  echo "==> kestrel-core sources: $CORE_DIR (KESTREL_CORE_DIR override)"
else
  echo "==> kestrel-core sources: $CORE_DIR (monorepo core/)"
fi

# --- Build the static libraries ----------------------------------------------
export IPHONEOS_DEPLOYMENT_TARGET="$DEPLOYMENT_TARGET"
for target in "${TARGETS[@]}"; do
  echo "==> cargo build -p kestrel-capi --release --target $target"
  "$CARGO_BIN" build --manifest-path "$CORE_DIR/Cargo.toml" \
    -p kestrel-capi --release --target "$target"
done

if [ "$SIM_ONLY" = "0" ]; then
  # Fat simulator library (arm64 + x86_64) mirroring what Xcode builds for the
  # generic iOS Simulator destination.
  lipo -create \
    "$CORE_DIR/target/aarch64-apple-ios-sim/release/libkestrel_capi.a" \
    "$CORE_DIR/target/x86_64-apple-ios/release/libkestrel_capi.a" \
    -output "$WORK/libKestrelCore-sim.a"
fi

# --- Package the XCFramework ---------------------------------------------------
# Hand-assemble one KestrelCore.framework per slice (binary + Headers +
# Modules/module.modulemap + Info.plist) and let xcodebuild wrap them. The
# -library packaging mode leaves headers where Swift/clang module scanning
# cannot resolve the umbrella header, so framework slices are used instead.
HEADER_DIR="$WORK/headers"
mkdir -p "$HEADER_DIR"
cp "$CORE_DIR/crates/capi/include/kestrel.h" "$HEADER_DIR/kestrel.h"
# Workaround (issue #41): older headers' doc comment for
# kestrel_editor_vim_set_commentstring contained a literal
# `"/* %s */"`, whose `*/` closes the C comment early and breaks
# clang module compilation. Break the inner closer in our copy
# when present; the current header ships without it.
if grep -qF '"/* %s */"' "$HEADER_DIR/kestrel.h"; then
  perl -pi -e 's{"\/\* %s \*/"}{"/* %s * /"}' "$HEADER_DIR/kestrel.h"
  grep -q '"\/\* %s \* /"' "$HEADER_DIR/kestrel.h"
fi
cat > "$HEADER_DIR/module.modulemap" <<'EOF'
framework module KestrelCore {
  umbrella header "kestrel.h"
  export *
  module * { export * }
}
EOF

make_framework() { # $1 = slice name, $2 = static library to embed as the binary
  local fw="$WORK/$1/KestrelCore.framework"
  mkdir -p "$fw/Headers" "$fw/Modules"
  cp "$2" "$fw/KestrelCore"
  cp "$HEADER_DIR/kestrel.h" "$fw/Headers/kestrel.h"
  cp "$HEADER_DIR/module.modulemap" "$fw/Modules/module.modulemap"
  cat > "$fw/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key>
  <string>KestrelCore</string>
  <key>CFBundleIdentifier</key>
  <string>com.willcraig.kestrel-core</string>
  <key>CFBundleName</key>
  <string>KestrelCore</string>
  <key>CFBundlePackageType</key>
  <string>FMWK</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
</dict>
</plist>
EOF
}

if [ "$SIM_ONLY" = "1" ]; then
  make_framework simulator "$CORE_DIR/target/aarch64-apple-ios-sim/release/libkestrel_capi.a"

  rm -rf "$OUT"
  mkdir -p "$(dirname "$OUT")"
  xcodebuild -create-xcframework \
    -framework "$WORK/simulator/KestrelCore.framework" \
    -output "$OUT"
else
  make_framework device "$CORE_DIR/target/aarch64-apple-ios/release/libkestrel_capi.a"
  make_framework simulator "$WORK/libKestrelCore-sim.a"

  rm -rf "$OUT"
  mkdir -p "$(dirname "$OUT")"
  xcodebuild -create-xcframework \
    -framework "$WORK/device/KestrelCore.framework" \
    -framework "$WORK/simulator/KestrelCore.framework" \
    -output "$OUT"
fi

echo "==> Wrote $OUT"
find "$OUT" -maxdepth 2 | sort
