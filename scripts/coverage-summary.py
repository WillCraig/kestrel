#!/usr/bin/env python3
"""Summarize coverage and enforce a ratchet baseline.

Modes:
  coverage-summary.py swiftpm <llvm-cov-export.json> --baseline FILE
  coverage-summary.py swiftpm <llvm-cov-export.json> --write-baseline FILE
  coverage-summary.py xccov   <xccov-report.json>    --baseline FILE
  coverage-summary.py xccov   <xccov-report.json>    --write-baseline FILE

Baseline floors are measured coverage minus MARGIN points. The gate fails
when a module drops below its floor, so coverage can only ratchet up.
Regenerate deliberately with UPDATE_BASELINE=1 and review the diff.
"""
import json
import os
import sys

MARGIN = 2.0  # percentage points of slack under measured coverage


def swiftpm_modules(path):
    with open(path) as f:
        data = json.load(f)
    modules = {}
    for entry in data.get("data", []):
        for file in entry.get("files", []):
            name = file.get("filename", "")
            marker = "/Sources/"
            if marker not in name:
                continue
            module = name.split(marker, 1)[1].split("/", 1)[0]
            lines = file.get("summary", {}).get("lines", {})
            m = modules.setdefault(module, [0, 0])
            m[0] += lines.get("covered", 0)
            m[1] += lines.get("count", 0)
    return {m: round(100.0 * c / n, 2) if n else 100.0 for m, (c, n) in modules.items()}


def xccov_targets(path):
    with open(path) as f:
        data = json.load(f)
    out = {}
    for target in data.get("targets", []):
        if target.get("name", "").endswith(".app"):
            out[target["name"]] = round(100.0 * target.get("lineCoverage", 0.0), 2)
    if data.get("lineCoverage") is not None:
        out["__overall__"] = round(100.0 * data["lineCoverage"], 2)
    return out


def load_baseline(path):
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)
    return {"engine": {}, "app": {}}


def main():
    if len(sys.argv) != 5 or sys.argv[3] not in ("--baseline", "--write-baseline"):
        print(__doc__, file=sys.stderr)
        return 2
    mode, report, flag, baseline_path = sys.argv[1:5]
    baseline = load_baseline(baseline_path)

    if mode == "swiftpm":
        measured, section = swiftpm_modules(report), "engine"
    elif mode == "xccov":
        measured, section = xccov_targets(report), "app"
    else:
        print(f"unknown mode {mode}", file=sys.stderr)
        return 2

    for name in sorted(measured):
        print(f"  {name:28} {measured[name]:6.2f}%")

    if flag == "--write-baseline":
        baseline[section] = {
            name: max(0.0, round(pct - MARGIN, 2)) for name, pct in sorted(measured.items())
        }
        with open(baseline_path, "w") as f:
            json.dump(baseline, f, indent=2, sort_keys=True)
            f.write("\n")
        print(f"baseline written to {baseline_path} (measured - {MARGIN} pts)")
        return 0

    floors = baseline.get(section, {})
    failures = []
    for name, floor in sorted(floors.items()):
        pct = measured.get(name)
        if pct is None:
            failures.append(f"{name}: in baseline but missing from report")
        elif pct + 1e-9 < floor:
            failures.append(f"{name}: {pct:.2f}% < floor {floor:.2f}%")
    if not floors:
        print("no baseline floors for this section; generate with UPDATE_BASELINE=1")
        return 0
    if failures:
        print("coverage ratchet FAILED:", file=sys.stderr)
        for failure in failures:
            print(f"  {failure}", file=sys.stderr)
        return 1
    print("coverage ratchet OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
