#!/bin/sh
# Benchmarks the Blood-backed fuzzy matcher against the pre-rewrite Swift
# implementation (baseline commit 95103759 by default).
# Usage: scripts/bench-kestrel-fuzzy.sh [baseline-commit]
set -eu

REPO=$(cd "$(dirname "$0")/.." && pwd)
BASELINE=${1:-95103759}
TMP=$(mktemp -d "${TMPDIR:-/tmp}/kestrel-fuzzy-bench.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/Sources/OldFuzzy" "$TMP/Sources/Bench"
git -C "$REPO" show "$BASELINE:Packages/KestrelEngine/Sources/KestrelSearch/Fuzzy.swift" \
    > "$TMP/Sources/OldFuzzy/Fuzzy.swift"
cp "$REPO/Packages/KestrelFuzzyBlood/bench/main.swift" "$TMP/Sources/Bench/main.swift"

cat > "$TMP/Package.swift" <<PKG
// swift-tools-version: 6.0
import PackageDescription
let package = Package(
    name: "FuzzyBench",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(name: "KestrelEngine", path: "$REPO/Packages/KestrelEngine"),
    ],
    targets: [
        .target(name: "OldFuzzy", path: "Sources/OldFuzzy"),
        .executableTarget(
            name: "Bench",
            dependencies: [
                "OldFuzzy",
                .product(name: "KestrelSearch", package: "KestrelEngine"),
            ],
            path: "Sources/Bench"
        ),
    ],
    swiftLanguageModes: [.v5]
)
PKG

swift build -c release --package-path "$TMP" >/dev/null
BIN=$(find "$TMP/.build" -type f -name Bench -perm +111 2>/dev/null | head -1)
"$BIN"
