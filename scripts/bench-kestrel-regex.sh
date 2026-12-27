#!/bin/sh
# Benchmarks the Blood-backed KestrelRegex against the pre-rewrite Swift
# implementation (baseline commit 7f0bb0b9 by default).
# Usage: scripts/bench-kestrel-regex.sh [baseline-commit]
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
BASELINE=${1:-7f0bb0b9}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-regex-bench.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/Sources/OldRegex" "$TMP/Sources/Bench"
for f in Compiler Parser PikeVM Regex RegexTypes UnicodeSupport; do
    git -C "$REPO" show "$BASELINE:Packages/KestrelEngine/Sources/KestrelRegex/$f.swift" \
        > "$TMP/Sources/OldRegex/$f.swift"
done
cp "$REPO/Packages/KestrelRegexBlood/bench/main.swift" "$TMP/Sources/Bench/main.swift"

cat > "$TMP/Package.swift" <<EOF
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "RegexBench",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "KestrelEngine", path: "$REPO/Packages/KestrelEngine"),
    ],
    targets: [
        .target(name: "OldRegex", path: "Sources/OldRegex"),
        .executableTarget(
            name: "Bench",
            dependencies: [
                "OldRegex",
                .product(name: "KestrelRegex", package: "KestrelEngine"),
            ],
            path: "Sources/Bench"
        ),
    ],
    swiftLanguageModes: [.v5]
)
EOF

swift build -c release --package-path "$TMP" >/dev/null
BIN=$(find "$TMP/.build" -type f -name Bench -perm +111 2>/dev/null | head -1)
"$BIN"
