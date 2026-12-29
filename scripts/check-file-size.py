#!/usr/bin/env python3
"""File-size lint for shipping Swift sources (issue #262).

Swift files under ``Sources/`` and ``Packages/*/Sources/`` may not
exceed MAX_LINES lines. Files that were already oversized when the
lint landed are pinned at their then-current size in
``scripts/file-size-baseline.json`` and may not grow past that pin;
once such a file shrinks to the limit (or disappears) its baseline
entry is stale and must be removed, so the ratchet only ever tightens.

Usage:
  check-file-size.py [--root DIR] [--baseline FILE] [--max-lines N]
                     [--write-baseline]

``--write-baseline`` regenerates the baseline from the current tree
(oversized files only) — a deliberate, reviewed change, exactly like
regenerating the coverage floors. Prefer splitting the file; only
re-baseline growth you have consciously accepted in the PR diff.
"""
import argparse
import json
import sys
from pathlib import Path

MAX_LINES = 1000
EXCLUDE_DIRS = {".git", ".build", "DerivedData"}


def scan_roots(root):
    roots = [root / "Sources"]
    packages = root / "Packages"
    if packages.is_dir():
        roots.extend(sorted(p / "Sources" for p in packages.iterdir()
                            if (p / "Sources").is_dir()))
    return [r for r in roots if r.is_dir()]


def swift_file_lines(root):
    """Map repo-relative path -> line count for shipping Swift files."""
    sizes = {}
    for scan in scan_roots(root):
        for path in sorted(scan.rglob("*.swift")):
            if any(part in EXCLUDE_DIRS or part.endswith(".xcresult")
                   for part in path.parts):
                continue
            rel = path.relative_to(root).as_posix()
            sizes[rel] = len(path.read_text(errors="ignore").splitlines())
    return sizes


def load_baseline(path):
    if path and Path(path).exists():
        with open(path) as f:
            return json.load(f)
    return {}


def check(root, baseline, max_lines=MAX_LINES):
    """Return a list of failure strings (empty when the tree passes)."""
    sizes = swift_file_lines(root)
    failures = []
    for rel, lines in sorted(sizes.items()):
        if rel in baseline:
            if lines > baseline[rel]:
                failures.append(
                    f"{rel}: {lines} lines exceeds its baseline pin of "
                    f"{baseline[rel]} lines (grew by {lines - baseline[rel]})")
        elif lines > max_lines:
            failures.append(
                f"{rel}: {lines} lines exceeds the {max_lines}-line limit")
    for rel in sorted(baseline):
        if rel not in sizes:
            failures.append(
                f"{rel}: baseline entry but no such Swift file (stale pin)")
        elif sizes[rel] <= max_lines:
            failures.append(
                f"{rel}: baseline pin of {baseline[rel]} lines but the file "
                f"is now {sizes[rel]} lines, under the {max_lines}-line "
                f"limit (stale pin)")
    return failures


def write_baseline(root, path, max_lines=MAX_LINES):
    sizes = swift_file_lines(root)
    baseline = {rel: n for rel, n in sorted(sizes.items()) if n > max_lines}
    with open(path, "w") as f:
        json.dump(baseline, f, indent=2, sort_keys=True)
        f.write("\n")
    return baseline


FIX = """file-size lint FAILED. How to fix:
  Split the file: move a cohesive section (a view, type or helper
  group) into its own file next to it, and pass state in explicitly
  (inputs/bindings/callbacks) instead of widening access.
  Oversized legacy files are pinned in scripts/file-size-baseline.json
  and cannot grow; if growth is truly deliberate, regenerate with
  `python3 scripts/check-file-size.py --write-baseline` and review
  the baseline diff in your PR like a coverage-floor change."""

STALE_FIX = """  Stale baseline pins: regenerate with
  `python3 scripts/check-file-size.py --write-baseline` (entries for
  files that shrank under the limit or were deleted drop out)."""


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", default=str(Path(__file__).resolve().parent.parent),
                        help="repo root to scan (default: this script's repo)")
    parser.add_argument("--baseline", default=None,
                        help="baseline JSON (default: <root>/scripts/file-size-baseline.json)")
    parser.add_argument("--max-lines", type=int, default=MAX_LINES)
    parser.add_argument("--write-baseline", action="store_true",
                        help="regenerate the baseline from the current tree")
    args = parser.parse_args(argv)
    root = Path(args.root)
    baseline_path = args.baseline or str(root / "scripts" / "file-size-baseline.json")

    if args.write_baseline:
        baseline = write_baseline(root, baseline_path, args.max_lines)
        print(f"file-size baseline written to {baseline_path}: "
              f"{len(baseline)} oversized file(s) pinned at the "
              f"{args.max_lines}-line limit")
        for rel, n in baseline.items():
            print(f"  {n:6d} {rel}")
        return 0

    failures = check(root, load_baseline(baseline_path), args.max_lines)
    if failures:
        print(FIX, file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        if any("stale pin" in f for f in failures):
            print(STALE_FIX, file=sys.stderr)
        return 1
    print(f"file-size lint OK (limit {args.max_lines} lines, "
          f"{len(load_baseline(baseline_path))} baseline pin(s))")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
