#!/usr/bin/env bash
# Builds kestrel-capi from WillCraig/kestrel-core for iOS device and
# iOS Simulator and packages Frameworks/KestrelCore.xcframework.
#
# Slices: ios-arm64 (device) and ios-arm64_x86_64-simulator (fat, so Xcode
# simulator builds pass on both Apple Silicon and Intel Macs). With
# KESTREL_CORE_SIM_ONLY=1 the output has only ios-arm64-simulator.
#
# Reproducible: the core revision is pinned in CORE_REF below. For local
# development, point KESTREL_CORE_REF at another tag/SHA, or set
# KESTREL_CORE_DIR to an existing kestrel-core checkout to build that tree
# as-is (the pin is then not enforced).
#
# KESTREL_CORE_SIM_ONLY=1 builds only the arm64 iOS Simulator slice
# (aarch64-apple-ios-sim) and packages an XCFramework containing just that
# slice. CI uses this because its runners are Apple Silicon and it only
# builds/tests for the arm64 simulator. Default (0/unset) keeps the full
# device + fat simulator XCFramework used for local and device builds.
set -euo pipefail

CORE_REPO="${KESTREL_CORE_REPO:-https://github.com/WillCraig/kestrel-core.git}"
# Pinned kestrel-core revision: core main @ bafa63f (fold C ABI, core
# #869 / docs/vim-folds.md §7 slice 9), bumping the pin from ec8444c
# (issue #99). The header diff against ec8444c is additive plus
# doc-comment updates; no existing C signature changes, KDL1 stays
# v1 and the wire protocol stays v2:
# - Fold C ABI on the editor handle (`docs/vim-folds.md` §1.4/§10,
#   core slices 3-9): `kestrel_editor_frame_info` (last frame's
#   `FrameInfo` JSON: row mapping, totals, `anchored_first_row`),
#   `kestrel_editor_display_row_count`,
#   `kestrel_editor_logical_line_for_display_row`,
#   `kestrel_editor_display_row_for_logical_line` (all taking the
#   frame's full `width_points`), `kestrel_editor_fold_action`
#   (`FoldAction::as_str` spellings + optional count) and
#   `kestrel_editor_set_fold_ranges` (0-based inclusive row pairs;
#   count 0 clears back to syntax folds). Doc-comment updates:
#   `kestrel_editor_set_selection_line_col` keeps logical-line
#   semantics and now reveals its line (opening covering folds);
#   `kestrel_editor_vim_set_viewport_top` stays logical-line based
#   (a hidden line normalizes to its enclosing closed fold's header).
# - Engine-side: editor-owned folds slices 3-9 (`Editor` fold state /
#   display map, hidden-row frames with background rect + ASCII
#   `  ... N line(s)` suffix and `FrameInfo`, fold-aware motions/
#   operators/visual, Vim `foldenable`/`foldlevel` options + fold
#   snapshot + additive `count` on the `fold` effect JSON, bridge
#   fold sync + hunk-level editor edits, capi syntax fold refresh
#   lifecycle); six #52 Vim engine gaps; wire protocol stays v2.
#   The shell viewport still renders from Swift `EditorFrameBuilder`
#   (core frames feed only the syntax-highlight oracle), so shell
#   fold slice S is held for an architecture decision — the pin bump
#   alone changes no shell behavior (all folds default open).
# Previous pin: core main @ ec8444c (issue #99),
# bumping the pin from wave-2B SSH carrier c258500. The header diff
# against c258500 is purely additive except doc-comment updates
# (task_runner_start_task stdin semantics, core #720/#750):
# - `kestrel_remote_fs_write_bytes`: length-prefixed FsWrite payload
#   (core #738; unblocks the shell #104 interior-NUL paste fix).
# - Vim status gains additive `marks` + `jump_index` (core #841;
#   activates the shell #101 :marks/:jumps panels).
# - `KestrelHighlighter` / `KestrelSyntaxSpan` and the
#   `kestrel_highlighter_*` / `kestrel_syntax_spans_free` /
#   `kestrel_syntax_kind_name` direct highlight-span C ABI
#   (core #834/#842; not wired in the shell yet).
# - Git C ABI additions: `kestrel_git_stage_hunk`,
#   `kestrel_git_unstage_hunk`, `kestrel_git_discard_hunk`,
#   `kestrel_git_discard_file`, `kestrel_git_amend` (core
#   #853/#854; core side of the held #117 follow-ups).
# Engine-side: Vim fixes and mapping bypass for bracket/mark/ZZ
# literal chars (#835 and the wave since c258500), editor fold model
# slices 1-2 (#855/#857), remote fs hardening; wire protocol stays v2.
# Previous pin: wave-2B SSH carrier (core PR #830,
# squash-merged to main @ c258500; pin re-pointed from the PR branch
# tip 9404431 at the merged main SHA during the merge pass, as with
# wave 2A below). Bumped the pin from 808f552;
# the header diff is purely additive: the `kestrel_remote_ssh_*`
# carrier ABI (open/send/host-key-decide/close/last-error/
# failure-kind) plus `KestrelStatus.WouldBlock = 14`
# (docs/remote-security-design.md section 2).
# Previous pin: wave-2A token floor (core PR #829,
# squash-merged to main @ 808f552; pin re-pointed from the PR branch
# tip 27f4485 at the merged main SHA during the merge pass).
# Bumps the pin from 2951209; the header diff is purely additive: the
# `kestrel_remote_hello_with_options` export carrying the daemon
# token in the Hello handshake's additive `auth_token` field
# (docs/remote-security-design.md section 3.1).
# Previous pin note: main 2951209 (2026-12-15). Issue #57
# bumps the pin from 6dd7272 (eight commits); the header diff is
# comment-only (the load-metadata doc gains utf32le/be), no C-ABI
# signature changes. Engine-side Vim gains `:w`/`:wq` ranges with
# E481 for ranged `:noh`/`:q`/`:e` (#711), gp/gP put with the
# cursor after the pasted text (#706), and plain decimal
# <C-a>/<C-x> results (#709); buffer load decodes UTF-32 BOM files
# as UTF-32 (#685); syntax serves committed spans cache-free while
# an edit is pending under a session epoch on incremental jobs
# (#692/#689); project recovery prunes claims by save sequence via
# rename-and-verify (#710/#712). Remote protocol stays v2; the
# Swift side now requests `fs_mutate` in the workspace handshake
# and mirrors protocol 2 in the task-channel hello (RemoteProto).
# Issue #56's pin note follows: it bumps the pin from d2a4c06 to
# main 6dd7272; the header diff is purely additive:
# `kestrel_editor_line_col_for_offset_utf16` (#677),
# `kestrel_editor_set_filename` (#669, editor-owned name; the vim
# filename setter now also succeeds with Vim disabled),
# `kestrel_editor_vim_set_workspace_root` / `kestrel_vim_set_workspace_root`
# (#617, `gf` resolution), and the protocol-v2 remote fs_mutate frame
# builders (`kestrel_remote_fs_copy/rename/create_dir/remove`, #582).
# Engine-side Vim gains the `open_file` effect for gf/gF (#617), the
# `:bd` buffer/range/name/force payload on `buffer.close` (#613),
# ZZ/ZQ (#660), and cmdline <C-U>/<C-W>/<Up>/<Down> history (#665).
# Issue #54's pin note follows: main d2a4c06 (2026-12-15).
# bumps the pin from fd9161c for the additive C-ABI surface that
# landed after it: `kestrel_editor_set_language` clearing to plain
# text for no-grammar path designators (#498, so the shell can call
# it unconditionally on open-file), the in-file find/replace exports
# (`kestrel_editor_find_next/prev/count`,
# `kestrel_editor_replace_next/all`, core #530), the easymotion label
# exports (`kestrel_vim_easymotion_labels/begin`,
# `kestrel_vim_set_easymotion_overlay` and the `easymotion_labels`
# status field, core #550), and the AoC remote-flow exports
# (run-plan builder/start (#543), Diagnostic queue (#546),
# line/col jump-to-error (#537)). The header diff against fd9161c
# is purely additive (new declarations, no signature changes); the
# older surface this pin already carried (remote workspace #202,
# dirty tracking #484, recovery #480/#481, atomic save #495,
# highlightedyank effect #471) is unchanged.
# Bump deliberately, in its own commit, together with any Swift
# bridge changes it requires.
CORE_REF="${KESTREL_CORE_REF:-bafa63fcb8328387d22ceafa6ecae4c1327e38d5}"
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
CORE_DIR="${KESTREL_CORE_DIR:-$ROOT/.build/kestrel-core}"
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

# --- Fetch / check out the pinned core --------------------------------------
if [ ! -d "$CORE_DIR/.git" ]; then
  if [ -n "${KESTREL_CORE_DIR:-}" ]; then
    echo "error: KESTREL_CORE_DIR=$CORE_DIR is not a git checkout" >&2
    exit 1
  fi
  echo "==> Cloning $CORE_REPO into $CORE_DIR"
  mkdir -p "$(dirname "$CORE_DIR")"
  git clone --filter=blob:none --no-checkout "$CORE_REPO" "$CORE_DIR"
fi

if [ -z "${KESTREL_CORE_DIR:-}" ]; then
  # Pinned build (also when reusing a previous clone): fetch the exact
  # revision, falling back to fetching all refs if the server will not
  # serve a bare SHA fetch.
  git -C "$CORE_DIR" fetch --depth 1 origin "$CORE_REF" 2>/dev/null \
    || git -C "$CORE_DIR" fetch origin
  git -C "$CORE_DIR" checkout --detach "$CORE_REF"
fi
echo "==> kestrel-core $(git -C "$CORE_DIR" rev-parse HEAD) (pin: $CORE_REF)"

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
# Workaround (issue #41): older pinned headers' doc comment for
# kestrel_editor_vim_set_commentstring contained a literal
# `"/* %s */"`, whose `*/` closes the C comment early and breaks
# clang module compilation. Break the inner closer in our copy
# when present; current pins ship the header without it.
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
