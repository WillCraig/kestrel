#!/usr/bin/env bash
# Regenerates the iPad app icon PNGs in
# Sources/Kestrel/Assets.xcassets/AppIcon.appiconset/ from the
# 1024x1024 vector master at scripts/AppIcon.svg, using only stock
# macOS tooling (qlmanage rasterizes the SVG, sips downscales).
# Contents.json in the appiconset is hand-maintained; keep its size
# list in sync with the sizes below.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVG="$ROOT/scripts/AppIcon.svg"
DEST="$ROOT/Sources/Kestrel/Assets.xcassets/AppIcon.appiconset"

for tool in qlmanage sips; do
  command -v "$tool" >/dev/null 2>&1 || {
    echo "error: $tool not found; this script needs stock macOS tooling." >&2
    exit 1
  }
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/kestrel-icon.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo "==> Rasterizing $SVG at 1024x1024"
qlmanage -t -s 1024 -o "$TMP" "$SVG" >/dev/null
MASTER="$TMP/AppIcon.svg.png"
[ -f "$MASTER" ] || { echo "error: qlmanage produced no thumbnail" >&2; exit 1; }

mkdir -p "$DEST"
cp "$MASTER" "$DEST/Icon-1024.png"

# "<pixels> <filename>" — mirrors Contents.json (points x scale).
SIZES=(
  "20 Icon-20.png"
  "40 Icon-20@2x.png"
  "29 Icon-29.png"
  "58 Icon-29@2x.png"
  "40 Icon-40.png"
  "80 Icon-40@2x.png"
  "76 Icon-76.png"
  "152 Icon-76@2x.png"
  "167 Icon-83.5@2x.png"
)
for spec in "${SIZES[@]}"; do
  pixels="${spec%% *}"
  name="${spec##* }"
  echo "==> $name (${pixels}x${pixels})"
  sips -z "$pixels" "$pixels" "$MASTER" --out "$DEST/$name" >/dev/null
done

echo "==> Wrote icon set to $DEST"
ls "$DEST"
