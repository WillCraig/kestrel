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

# 3. Resource bytes must match the Rust core copies (doc §3 byte-identical assets).
for pair in \
  "core/assets/themes/kestrel-day.json:Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-day.json" \
  "core/assets/themes/kestrel-night.json:Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-night.json" \
  "core/assets/themes/kestrel-night-high-contrast.json:Packages/KestrelEngine/Sources/KestrelTheme/Resources/kestrel-night-high-contrast.json" \
  "core/crates/commands/assets/keymaps/default.json:Packages/KestrelEngine/Sources/KestrelCommands/Resources/default.json" \
  "core/crates/commands/assets/keymaps/vim.json:Packages/KestrelEngine/Sources/KestrelCommands/Resources/vim.json" \
  "core/crates/vim/assets/ideavimrc:Packages/KestrelEngine/Sources/KestrelVim/Resources/ideavimrc"
do
    src=${pair%%:*}
    dst=${pair#*:}
    if ! cmp -s "$ROOT/$src" "$ROOT/$dst"; then
        echo "resource drift: $dst differs from $src" >&2
        fail=1
    fi
done

[ "$fail" -eq 0 ] && echo "license/provenance checks passed"
exit "$fail"
