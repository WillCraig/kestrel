#!/usr/bin/env python3
"""Compact report for one test/build run: every failure, nothing truncated.

Modes:
  test-report.py xcresult BUNDLE [--log LOG] [--attachments-dir DIR]
      [--export-attachments DIR] [--phase NAME=SECONDS]... [--exit-code N]
  test-report.py swiftpm LOG [--xunit XML] [--phase NAME=SECONDS] [--exit-code N]
  test-report.py buildlog LOG [--phase NAME=SECONDS] [--exit-code N]

xcresult mode parses `xcrun xcresulttool get test-results summary|tests`
(a tree-only bundle is handled too) and prints pass/fail counts, the
caller-measured time split (--phase queue/build/simulator/tests/...),
every failing test with its message, and screenshot paths ONLY for
failing tests (from an exported attachments manifest and/or Attachment
nodes under failed test cases). Accessibility-audit issues come from the
JSON attachment written by AccessibilityAuditHelper in the UI tests
(file name or content containing "accessibility-audit" / auditType keys);
every issue is printed, including ones with no element.

swiftpm mode merges every failure found in a `swift test` log (XCTest
`Test Case ... failed`, `error: -[Suite test] ...` and Swift Testing `✘`
lines), keyed by test so a test's assertion and its "failed" line become
one entry. With --xunit the structured XML is primary. Nothing is
tail-truncated: the old "last 30 matching lines" summary is gone.

buildlog mode prints every build-error line in a log.

If the result bundle is missing or cannot be parsed, xcresult mode falls
back to the log: it prints the log path and every build-error line. It
never reports success on missing evidence.

Exit code: pass the original command's code with --exit-code (the gate
wrappers do; the report then exits with exactly that code). Without it,
the report exits 0 only on positive evidence of success (parsed Passed
bundle, counted passing tests, or a non-empty error-free build log) and
1 otherwise.

Retry policy (docs/testing.md): on a suspected flake rerun only that test
once against the same build; the same failure after two fix attempts
means stop and inspect the artifacts named here (log, bundle, attachments).
"""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import xml.etree.ElementTree as ET

CANONICAL_PHASES = ["queue", "build", "simulator", "tests"]


def fmt_seconds(value):
    return f"{float(value):.1f}s"


def phase_line(phases):
    if not phases:
        return None
    ordered = [name for name in CANONICAL_PHASES if name in phases]
    ordered += sorted(k for k in phases if k not in CANONICAL_PHASES and k != "total")
    parts = [f"{name} {fmt_seconds(phases[name])}" for name in ordered]
    if "total" in phases:
        parts.append(f"total {fmt_seconds(phases['total'])}")
    return "time: " + " · ".join(parts)


def parse_phases(items, queue_seconds):
    phases = {}
    for item in items or []:
        if "=" not in item:
            raise ValueError(f"--phase needs NAME=SECONDS, got {item!r}")
        name, raw = item.split("=", 1)
        try:
            phases[name] = float(raw)
        except ValueError:
            raise ValueError(f"--phase seconds must be numeric, got {item!r}")
    if queue_seconds is not None:
        phases["queue"] = float(queue_seconds)
    return phases


def indent_block(text, prefix="     "):
    return "\n".join(prefix + line if line else line for line in str(text).splitlines())


def read_lines(path):
    try:
        return Path(path).read_text(errors="replace").splitlines()
    except OSError:
        return None


BUILD_ERROR_RE = re.compile(r"(error:|BUILD FAILED|fatal error:)")


def build_error_lines(lines):
    return [line.strip() for line in lines if BUILD_ERROR_RE.search(line)]


# --- swiftpm log parsing -----------------------------------------------------

XCT_CASE_FAILED_RE = re.compile(r"Test Case '-\[(\S+) (\S+)\]' failed")
XCT_ERROR_RE = re.compile(r"error:\s+-\[(\S+) (\S+)\]\s*:?\s*(.*)")
SWIFT_TESTING_FAIL_RE = re.compile(r"✘\s+(?:Test\s+)?(.+?)(?:\s+failed\b.*)?$")
XCT_PASSED_RE = re.compile(r"Test Case '-\[.*\]' passed")
SWIFT_TESTING_PASSED_RE = re.compile(r"✔\s+Test\b")
EXECUTED_RE = re.compile(r"Executed (\d+) tests, with (\d+) failures?")


def parse_swiftpm_log(lines):
    """Ordered {key: [messages]} for every failure in the log (no truncation)."""
    failures = {}
    order = []

    def add(key, message=None):
        if key not in failures:
            failures[key] = []
            order.append(key)
        if message and message not in failures[key]:
            failures[key].append(message)

    for raw in lines:
        line = raw.strip()
        match = XCT_CASE_FAILED_RE.search(line)
        if match:
            add(f"{match.group(1)}/{match.group(2)}")
            continue
        match = XCT_ERROR_RE.search(line)
        if match:
            add(f"{match.group(1)}/{match.group(2)}", match.group(3) or line)
            continue
        if "✘" in line:
            match = SWIFT_TESTING_FAIL_RE.search(line)
            name = (match.group(1).strip() if match else line.replace("✘", "").strip())
            add(name.rstrip("."), line)
            continue
        if "error:" in line and ("failed" in line or ".swift:" in line):
            add(line.split("error:", 1)[1].strip() or line)
    return [(key, failures[key]) for key in order]


def swiftpm_passed_count(lines):
    passed = sum(1 for line in lines if XCT_PASSED_RE.search(line))
    # Exclude per-target summaries ("✔ Test run with N tests in M suites
    # passed"): they recount every test above them.
    passed += sum(1 for line in lines
                  if SWIFT_TESTING_PASSED_RE.search(line) and "Test run with" not in line)
    return passed


def parse_xunit(path):
    """({counts}, [(key, [messages])]) from a JUnit/xUnit XML report."""
    tree = ET.parse(path)
    counts = {"total": 0, "passed": 0, "failed": 0, "skipped": 0}
    failures = []
    for case in tree.getroot().iter("testcase"):
        counts["total"] += 1
        key = case.get("name", "?")
        classname = case.get("classname", "")
        if classname:
            key = f"{classname}/{key}"
        problems = []
        for child in case:
            if child.tag == "failure" or child.tag == "error":
                counts["failed"] += 1
                message = child.get("message", "") or (child.text or "").strip()
                if message:
                    problems.append(message.strip())
            elif child.tag == "skipped":
                counts["skipped"] += 1
        if problems:
            failures.append((key, problems))
        elif not any(c.tag == "skipped" for c in case):
            counts["passed"] += 1
    return counts, failures


# --- xcresult parsing --------------------------------------------------------

def xcresult_json(bundle, subcommand):
    """Run xcresulttool; return (parsed_json_or_None, error_text)."""
    result = subprocess.run(
        ["xcrun", "xcresulttool", "get", "test-results", subcommand,
         "--path", str(bundle), "--compact"],
        capture_output=True, text=True, timeout=120)
    if result.returncode != 0:
        return None, (result.stderr or result.stdout).strip()
    try:
        return json.loads(result.stdout), ""
    except ValueError as error:
        return None, f"invalid JSON from xcresulttool: {error}"


def tree_failures_and_attachments(nodes):
    """Walk a tests tree: failures (name, messages) + attachments of failures only."""
    failures = []
    attachments = []
    seen_attachments = set()

    def visit(node, ancestors):
        name = node.get("name", "")
        result = node.get("result", "")
        path = ancestors + [name] if name else ancestors
        children = node.get("children") or []
        if result == "Failed" and node.get("nodeType") in ("Test Case", "Test Case Run", None):
            messages = []

            def collect(child):
                if child.get("nodeType") == "Failure Message":
                    text = child.get("details") or child.get("name") or ""
                    if text and text not in messages:
                        messages.append(text)
                for kid in child.get("children") or []:
                    collect(kid)

            for kid in children:
                collect(kid)
            failures.append(("/".join(path[-2:]) if len(path) >= 2 else (path[-1] if path else "?"),
                             messages))
        if result == "Failed" or any(a == "Failed" for a in ancestors_results):
            if node.get("nodeType") == "Attachment":
                label = node.get("details") or node.get("name") or ""
                if label and label not in seen_attachments:
                    seen_attachments.add(label)
                    attachments.append(label)
        for kid in children:
            ancestors_results.append(result)
            visit(kid, path)
            ancestors_results.pop()

    ancestors_results = []
    for top in nodes or []:
        visit(top, [])
    return failures, attachments


def tree_counts(nodes):
    counts = {"total": 0, "passed": 0, "failed": 0, "skipped": 0}

    def visit(node):
        if node.get("nodeType") == "Test Case":
            counts["total"] += 1
            result = node.get("result", "")
            if result == "Passed":
                counts["passed"] += 1
            elif result == "Failed":
                counts["failed"] += 1
            elif result == "Skipped":
                counts["skipped"] += 1
        for kid in node.get("children") or []:
            visit(kid)

    for top in nodes or []:
        visit(top)
    return counts


def manifest_failure_attachments(attachments_dir):
    """Screenshot paths for failing tests from an exported manifest.json."""
    if not attachments_dir:
        return []
    directory = Path(attachments_dir)
    manifest = directory / "manifest.json"
    paths = []
    if not manifest.exists():
        return paths
    try:
        entries = json.loads(manifest.read_text())
    except (OSError, ValueError):
        return paths
    if not isinstance(entries, list):
        return paths
    for entry in entries:
        for attachment in entry.get("attachments") or []:
            if not attachment.get("isAssociatedWithFailure"):
                continue
            exported = attachment.get("exportedFileName", "")
            if exported:
                candidate = directory / exported
                paths.append(str(candidate if candidate.exists() else candidate))
    return paths


def load_audit_issues(attachments_dir):
    """Every accessibility-audit issue from exported JSON attachments."""
    if not attachments_dir:
        return []
    directory = Path(attachments_dir)
    if not directory.is_dir():
        return []
    issues = []
    seen_files = set()
    candidates = []
    manifest_paths = set()
    manifest = directory / "manifest.json"
    if manifest.exists():
        try:
            for entry in json.loads(manifest.read_text()):
                for attachment in entry.get("attachments") or []:
                    name = attachment.get("exportedFileName", "")
                    if name:
                        manifest_paths.add(name)
        except (OSError, ValueError, AttributeError):
            pass
    for candidate in sorted(directory.rglob("*.json")):
        if candidate.name == "manifest.json":
            continue
        if "accessibility-audit" not in candidate.name and candidate.name not in manifest_paths:
            continue
        candidates.append(candidate)
    # Fall back to content sniffing for exports whose file names are opaque.
    if not candidates:
        for candidate in sorted(directory.rglob("*.json")):
            if candidate.name == "manifest.json":
                continue
            try:
                data = json.loads(candidate.read_text())
            except (OSError, ValueError):
                continue
            records = audit_records(data)
            if records:
                candidates.append(candidate)
    for candidate in candidates:
        if candidate in seen_files:
            continue
        seen_files.add(candidate)
        try:
            data = json.loads(candidate.read_text())
        except (OSError, ValueError):
            continue
        issues.extend(audit_records(data))
    return issues


def audit_records(data):
    if isinstance(data, list):
        records = data
    elif isinstance(data, dict) and isinstance(data.get("issues"), list):
        records = data["issues"]
    elif isinstance(data, dict) and "auditType" in data:
        records = [data]
    else:
        return []
    return [r for r in records if isinstance(r, dict) and "auditType" in r]


def format_audit_issues(issues):
    lines = [f"accessibility audit issues ({len(issues)}):"]
    for index, issue in enumerate(issues, 1):
        compact = issue.get("compactDescription") or "(no compact description)"
        lines.append(f"  {index}. [{issue.get('auditType', '?')}] {compact}")
        bits = []
        identifier = issue.get("elementIdentifier")
        label = issue.get("elementLabel")
        frame = issue.get("elementFrame")
        if identifier:
            bits.append(f'id="{identifier}"')
        if label:
            bits.append(f'label="{label}"')
        if isinstance(frame, dict):
            def num(key):
                value = frame.get(key)
                return f"{value:g}" if isinstance(value, (int, float)) else "?"
            bits.append(f"frame=({num('x')},{num('y')},{num('width')}x{num('height')})")
        lines.append("     element: " + (" ".join(bits) if bits else "(none)"))
        detail = issue.get("detailedDescription")
        if detail and detail != compact:
            lines.append(indent_block(detail))
    return lines


# --- mode implementations ----------------------------------------------------

def report_fallback(bundle, reason, log_path, phases, exit_code):
    print(f"test-report: FAIL — result bundle missing or unparseable: {bundle}")
    print(f"  reason: {reason}")
    line = phase_line(phases)
    if line:
        print(line)
    if log_path:
        print(f"log: {log_path}")
        lines = read_lines(log_path)
        if lines is None:
            print("  (log file could not be read)")
        else:
            errors = build_error_lines(lines)
            print(f"build errors ({len(errors)}):")
            for error in errors:
                print(f"  {error}")
            if not errors:
                print("  (no 'error:' lines in log; see the full log)")
    else:
        print("log: (none given)")
    print("fix the build errors above first, then rerun; full output is in the log.")
    return finish(exit_code, default=1)


def report_xcresult(args):
    bundle = Path(args["bundle"])
    phases = args["phases"]
    export_error = ""
    if args.get("export_attachments"):
        out_dir = Path(args["export_attachments"])
        result = subprocess.run(
            ["xcrun", "xcresulttool", "export", "attachments", "--path", str(bundle),
             "--output-path", str(out_dir), "--only-failures"],
            capture_output=True, text=True, timeout=300)
        if result.returncode == 0:
            args.setdefault("attachments_dir", str(out_dir))
        else:
            export_error = (result.stderr or result.stdout).strip().splitlines()
            export_error = export_error[0] if export_error else "unknown error"
    if not bundle.exists():
        return report_fallback(bundle, "no such result bundle", args.get("log"),
                               phases, args.get("exit_code"))
    summary, summary_error = xcresult_json(bundle, "summary")
    if summary is None:
        return report_fallback(bundle, summary_error or "summary unavailable",
                               args.get("log"), phases, args.get("exit_code"))
    tests_data, _ = xcresult_json(bundle, "tests")
    nodes = (tests_data or {}).get("testNodes") or []
    tree_fails, tree_attachments = tree_failures_and_attachments(nodes)

    failures = []  # (name, [messages])
    seen = set()
    for failure in summary.get("testFailures") or []:
        name = failure.get("testName", "?")
        text = failure.get("failureText", "")
        key = (name, text)
        if key in seen:
            continue
        seen.add(key)
        failures.append((name, [text] if text else []))
    if not failures:
        failures = tree_fails
    else:
        known_names = {name for name, _ in failures}
        for name, messages in tree_fails:
            leaf = name.split("/")[-1]
            if leaf not in known_names and name not in known_names:
                failures.append((name, messages))

    total = summary.get("totalTestCount")
    passed = summary.get("passedTests")
    failed = summary.get("failedTests")
    skipped = summary.get("skippedTests")
    if total is None:
        counts = tree_counts(nodes)
        total, passed, failed, skipped = (counts["total"], counts["passed"],
                                          counts["failed"], counts["skipped"])
    if failed is None:
        failed = len(failures)

    screenshots = []
    for candidate in manifest_failure_attachments(args.get("attachments_dir") or ""):
        if candidate not in screenshots:
            screenshots.append(candidate)
    for candidate in tree_attachments:
        if candidate not in screenshots:
            screenshots.append(candidate)

    audit_issues = load_audit_issues(args.get("attachments_dir"))

    verdict = "PASS" if failed == 0 and (total or 0) > 0 else "FAIL"
    print(f"test-report: {verdict} — {passed} passed, {failed} failed, "
          f"{skipped} skipped ({total} total)")
    line = phase_line(phases)
    if line:
        print(line)
    if failures:
        print(f"failures ({len(failures)}):")
        for index, (name, messages) in enumerate(failures, 1):
            print(f"  {index}. {name}")
            for message in messages:
                if message:
                    print(indent_block(message))
    if screenshots:
        print("screenshots (failing tests only):")
        for shot in screenshots:
            print(f"  {shot}")
    if audit_issues:
        for line in format_audit_issues(audit_issues):
            print(line)
    if export_error:
        print(f"attachments export failed: {export_error}")
    if (total or 0) == 0 and args.get("log"):
        # Parseable bundle but no tests ran (e.g. xcodebuild rejected the
        # invocation): the log's error lines are the actual failure.
        log_lines = read_lines(args["log"]) or []
        errors = build_error_lines(log_lines)
        if errors:
            print(f"log errors ({len(errors)}):")
            for error in errors:
                print(f"  {error}")
    if args.get("log"):
        print(f"log: {args['log']}")
    print(f"result bundle: {bundle}")
    if verdict == "FAIL":
        print("retry: suspected flake? rerun only that test once on the same build; "
              "same failure twice means inspect the artifacts above (docs/testing.md).")
    inferred = 0 if verdict == "PASS" else 1
    return finish(args.get("exit_code"), default=inferred)


def report_swiftpm(args):
    lines = read_lines(args["log"]) if args.get("log") else None
    if lines is None:
        print(f"test-report: FAIL — log missing or unreadable: {args.get('log')}")
        return finish(args.get("exit_code"), default=1)
    failures = parse_swiftpm_log(lines)
    counts = None
    used_xunit = []
    if args.get("xunit"):
        # SwiftPM splits --xunit-output into <name>.xml (XCTest) and
        # <name>-swift-testing.xml (Swift Testing; suites carry counts but
        # no testcase elements in Xcode 27, and the base file is absent
        # entirely when only Swift Testing tests ran). Merge whichever
        # files exist and actually contain cases; the log stays primary
        # for Swift Testing counts.
        xunit_path = Path(args["xunit"])
        candidates = [xunit_path,
                      xunit_path.with_name(xunit_path.stem + "-swift-testing.xml")]
        any_exist = any(c.exists() for c in candidates)
        merged_counts = {"total": 0, "passed": 0, "failed": 0, "skipped": 0}
        xunit_failures = []
        for candidate in candidates:
            if not candidate.exists():
                continue
            try:
                cand_counts, cand_failures = parse_xunit(candidate)
            except (OSError, ET.ParseError) as error:
                print(f"test-report: warning: xunit report unreadable ({candidate}: {error}); using log")
                continue
            if cand_counts["total"] == 0:
                continue
            used_xunit.append(str(candidate))
            for key in merged_counts:
                merged_counts[key] += cand_counts[key]
            xunit_failures.extend(cand_failures)
        if used_xunit:
            counts = merged_counts
        elif not any_exist:
            print(f"test-report: warning: xunit report missing ({args['xunit']}); using log")
        if counts is not None:
            known = {key for key, _ in xunit_failures}
            merged = list(xunit_failures)
            for key, messages in failures:
                leaf = key.split("/")[-1]
                if key not in known and leaf not in {k.split("/")[-1] for k in known}:
                    merged.append((key, messages))
            failures = merged
    # Display counts: trust xUnit only when it covers at least the passes
    # visible in the log. Xcode 27's SwiftPM xUnit sibling is partial
    # shells (2 cases for a 2603-pass run), and a mixed log's last
    # "Executed N tests" is a per-suite XCTest count, not a grand total —
    # both otherwise produce nonsense like "2603 passed, 91 total".
    log_passed = swiftpm_passed_count(lines)
    swift_testing_ran = any("Test run with" in line for line in lines)
    if counts and counts["total"] >= log_passed:
        passed, executed = counts["passed"], counts["total"]
    else:
        passed, executed = log_passed, None
        if not swift_testing_ran:
            matches = EXECUTED_RE.findall("\n".join(lines))
            if matches:
                executed = int(matches[-1][0])
    has_evidence = bool(passed or executed or (counts and counts["total"]))
    verdict = "FAIL" if failures or not has_evidence or (counts and counts["failed"]) else "PASS"
    if counts and counts["failed"] and not failures:
        verdict = "FAIL"
    if failures:
        print(f"test-report: FAIL — {len(failures)} failing test(s)"
              + (f" ({passed} passed, {executed} total)" if executed else "")
              + f"  log: {args['log']}")
    elif verdict == "PASS":
        detail = f" ({passed} passed" + (f", {executed} total" if executed else "") + ")"
        print(f"test-report: PASS — swift test{detail}  log: {args['log']}")
    else:
        print(f"test-report: FAIL — no test evidence in log: {args['log']}")
    line = phase_line(args["phases"])
    if line:
        print(line)
    for used in used_xunit:
        print(f"xunit: {used}")
    if failures:
        print(f"failures ({len(failures)}):")
        for index, (name, messages) in enumerate(failures, 1):
            print(f"  {index}. {name}")
            for message in messages:
                if message and message.strip() != name:
                    print(indent_block(message))
    inferred = 0 if verdict == "PASS" else 1
    return finish(args.get("exit_code"), default=inferred)


def report_buildlog(args):
    lines = read_lines(args["log"]) if args.get("log") else None
    if lines is None:
        print(f"test-report: FAIL — log missing or unreadable: {args.get('log')}")
        return finish(args.get("exit_code"), default=1)
    errors = build_error_lines(lines)
    if errors:
        print(f"test-report: FAIL — {len(errors)} build error(s)  log: {args['log']}")
        for error in errors:
            print(f"  {error}")
    else:
        print(f"test-report: build OK (no errors in log)  log: {args['log']}")
    line = phase_line(args["phases"])
    if line:
        print(line)
    inferred = 1 if errors or not lines else 0
    return finish(args.get("exit_code"), default=inferred)


def finish(exit_code, default):
    if exit_code is not None:
        return exit_code
    return default


USAGE = """Usage:
  test-report.py xcresult BUNDLE [--log LOG] [--attachments-dir DIR]
      [--export-attachments DIR] [--phase NAME=SECONDS]... [--queue-seconds S]
      [--exit-code N]
  test-report.py swiftpm LOG [--xunit XML] [--phase NAME=SECONDS] [--exit-code N]
  test-report.py buildlog LOG [--phase NAME=SECONDS] [--exit-code N]
"""


def parse_mode_args(rest):
    args = {"phases_raw": []}
    positional = []
    index = 0
    flags = {"--log": "log", "--xunit": "xunit", "--attachments-dir": "attachments_dir",
             "--export-attachments": "export_attachments", "--exit-code": "exit_code",
             "--queue-seconds": "queue_seconds"}
    while index < len(rest):
        arg = rest[index]
        if arg == "--phase":
            index += 1
            if index >= len(rest):
                raise ValueError("--phase needs NAME=SECONDS")
            args["phases_raw"].append(rest[index])
        elif arg.startswith("--phase="):
            args["phases_raw"].append(arg.split("=", 1)[1])
        elif arg in flags:
            index += 1
            if index >= len(rest):
                raise ValueError(f"{arg} needs a value")
            args[flags[arg]] = rest[index]
        elif any(arg.startswith(flag + "=") for flag in flags):
            flag, value = arg.split("=", 1)
            args[flags[flag]] = value
        elif arg.startswith("-"):
            raise ValueError(f"unknown option {arg}")
        else:
            positional.append(arg)
        index += 1
    return positional, args


def main(argv=None):
    arguments = list(sys.argv[1:] if argv is None else argv)
    if not arguments or arguments[0] in ("-h", "--help"):
        print(USAGE)
        return 0 if arguments else 2
    mode, rest = arguments[0], arguments[1:]
    if mode not in ("xcresult", "swiftpm", "buildlog"):
        print(f"test-report: unknown mode {mode}\n{USAGE}", file=sys.stderr)
        return 2
    try:
        positional, args = parse_mode_args(rest)
        if len(positional) != 1:
            raise ValueError(f"{mode} needs exactly one path argument")
        args["phases"] = parse_phases(args["phases_raw"],
                                      args.pop("queue_seconds", None))
        if args.get("exit_code") is not None:
            args["exit_code"] = int(args["exit_code"])
            if not 0 <= args["exit_code"] <= 255:
                raise ValueError("--exit-code must be 0..255")
    except ValueError as error:
        print(f"test-report: {error}\n{USAGE}", file=sys.stderr)
        return 2
    if mode == "xcresult":
        args["bundle"] = positional[0]
        return report_xcresult(args)
    args["log"] = positional[0]
    if mode == "swiftpm":
        return report_swiftpm(args)
    return report_buildlog(args)


if __name__ == "__main__":
    sys.exit(main())
