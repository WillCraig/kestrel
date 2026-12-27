#!/bin/sh
# License/provenance check for vendored code and package resources (architecture §12.5).
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
fail=0

# 1. Vendored tree-sitter sources must carry MIT header/license provenance when present.
if [ -d "$ROOT/Packages/KestrelEngine/Sources/CTreeSitter" ]; then
    if [ ! -f "$ROOT/Packages/KestrelEngine/Sources/CTreeSitter/PROVENANCE.md" ]; then
        echo "missing Packages/KestrelEngine/Sources/CTreeSitter/PROVENANCE.md" >&2
        fail=1
    fi
fi

# 2. No forbidden GPL/LGPL/AGPL/SSPL markers in package sources.
if [ -d "$ROOT/Packages" ]; then
    if /usr/bin/grep -R -n -E 'libgit2|SPDX-License-Identifier: (A?GPL|LGPL)' \
        --include='*.swift' --include='*.c' --include='*.h' --include='Package.swift' \
        "$ROOT/Packages" 2>/dev/null | /usr/bin/grep -v 'SPDX-License-Identifier: MIT'; then
        echo "possible non-permissive dependency marker found (review required)" >&2
        fail=1
    fi
fi

# 3. The Swift engine's bundled resources (formerly byte-identical copies
# of the Rust core's assets; the Swift copies are canonical since S11)
# must be present and non-empty.
for dst in \
  "Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-day.json" \
  "Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-night.json" \
  "Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-night-high-contrast.json" \
  "Packages/KestrelEngine/Sources/KestrelCommands/Resources/default.json" \
  "Packages/KestrelEngine/Sources/KestrelCommands/Resources/vim.json" \
  "Packages/KestrelEngine/Sources/KestrelVim/Resources/ideavimrc"
do
    if [ ! -s "$ROOT/$dst" ]; then
        echo "missing or empty resource: $dst" >&2
        fail=1
    fi
done

[ "$fail" -eq 0 ] && echo "license/provenance checks passed"
exit "$fail"
