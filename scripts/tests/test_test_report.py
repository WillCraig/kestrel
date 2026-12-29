"""Fixture tests for scripts/test-report.py (issue #258).

No real .xcresult bundles and no Xcode: a stub `xcrun` on PATH serves
fixture JSON for `xcresulttool get test-results summary|tests` and copies
a fixture export directory for `export attachments`. Run:
python3 -m unittest discover -s scripts/tests -p 'test_test_report.py' -v
"""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
REPORT = REPO / "scripts" / "test-report.py"

FAKE_XCRUN = """
import json, os, shutil, sys
args = sys.argv[1:]
if os.environ.get("FAKE_XCRUN_MODE") == "fail-tool":
    print("fake xcresulttool: bundle is garbage", file=sys.stderr)
    sys.exit(3)
if args[:2] == ["xcresulttool", "export"]:
    if os.environ.get("FAKE_EXPORT_FAIL"):
        print("fake export failure", file=sys.stderr)
        sys.exit(2)
    out = args[args.index("--output-path") + 1]
    src = os.environ.get("FAKE_EXPORT_DIR", "")
    if src:
        shutil.copytree(src, out, dirs_exist_ok=True)
    else:
        os.makedirs(out, exist_ok=True)
        with open(os.path.join(out, "manifest.json"), "w") as f:
            f.write("[]")
    sys.exit(0)
sub = args[3] if len(args) > 3 else ""
fixture = os.environ.get("FAKE_SUMMARY" if sub == "summary" else "FAKE_TESTS", "")
if fixture:
    sys.stdout.write(open(fixture).read())
else:
    print(json.dumps({}))
"""


def summary(total, passed, failed, skipped=0, failures=()):
    return {
        "title": "Kestrel", "environmentDescription": "plan",
        "topInsights": [], "result": "Passed" if failed == 0 else "Failed",
        "totalTestCount": total, "passedTests": passed,
        "failedTests": failed, "skippedTests": skipped, "expectedFailures": 0,
        "statistics": [], "devicesAndConfigurations": {},
        "testFailures": [
            {"testName": name, "targetName": "KestrelTests",
             "failureText": text, "testIdentifier": 1,
             "testIdentifierString": name}
            for name, text in failures
        ],
        "runtimeWarnings": [],
    }


def case(name, result, children=()):
    return {"nodeType": "Test Case", "name": name, "result": result,
            "children": list(children)}


def attachment_node(name, details):
    return {"nodeType": "Attachment", "name": name, "details": details,
            "result": "unknown", "children": []}


def tree(cases):
    return {"testPlanConfigurations": [], "devices": [], "testNodes": [
        {"nodeType": "Test Plan", "name": "Plan", "children": [
            {"nodeType": "Test Suite", "name": "Suite", "children": cases}]}]}


AUDIT_ISSUES = [
    {"auditType": "dynamicType",
     "compactDescription": "Dynamic Type font sizes are unsupported",
     "detailedDescription": "The element does not support Dynamic Type.",
     "elementIdentifier": "sidebar.title", "elementLabel": "Files",
     "elementFrame": {"x": 1, "y": 2, "width": 300, "height": 44}},
    {"auditType": "contrast",
     "compactDescription": "Contrast failed",
     "detailedDescription": "Contrast failed",
     "elementIdentifier": "", "elementLabel": "Save",
     "elementFrame": None},
    {"auditType": "textClipped",
     "compactDescription": "Text clipped",
     "detailedDescription": "Element text is clipped at larger sizes.",
     "elementIdentifier": None, "elementLabel": None,
     "elementFrame": None},
]


class ReportTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="test-report-test-")
        self.root = Path(self.tmp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        stub = self.bin / "xcrun"
        stub.write_text("#!" + sys.executable + "\n" + FAKE_XCRUN)
        stub.chmod(0o755)
        self.bundle = self.root / "Run.xcresult"
        self.bundle.mkdir()
        self.env = dict(os.environ, PATH=str(self.bin) + os.pathsep + os.environ["PATH"])

    def tearDown(self):
        self.tmp.cleanup()

    def write_json(self, name, payload):
        path = self.root / name
        path.write_text(json.dumps(payload))
        return path

    def run_report(self, args, env_extra=None):
        env = dict(self.env, **(env_extra or {}))
        return subprocess.run([sys.executable, str(REPORT), *args],
                              capture_output=True, text=True, timeout=30, env=env)

    def serve(self, summary_payload, tests_payload):
        return {
            "FAKE_SUMMARY": str(self.write_json("summary.json", summary_payload)),
            "FAKE_TESTS": str(self.write_json("tests.json", tests_payload)),
        }

    def make_attachments_dir(self):
        directory = self.root / "attachments"
        directory.mkdir()
        (directory / "manifest.json").write_text(json.dumps([
            {"testIdentifier": "KestrelUITests/Suite/testAlpha", "attachments": [
                {"exportedFileName": "shot-fail.png",
                 "suggestedHumanReadableName": "01-launch-workspace",
                 "isAssociatedWithFailure": True},
                {"exportedFileName": "shot-pass.png",
                 "suggestedHumanReadableName": "passed-shot",
                 "isAssociatedWithFailure": False}]}]))
        (directory / "shot-fail.png").write_bytes(b"png")
        (directory / "shot-pass.png").write_bytes(b"png")
        (directory / "kestrel-accessibility-audit.json").write_text(
            json.dumps(AUDIT_ISSUES))
        return directory

    # --- xcresult success -------------------------------------------------
    def test_success_short_summary_no_screenshots(self):
        tests = tree([
            case("testOne", "Passed", [attachment_node("a", "passed-shot.png")]),
            case("testTwo", "Passed"),
        ])
        env = self.serve(summary(3, 3, 0), tests)
        result = self.run_report(
            ["xcresult", str(self.bundle), "--phase", "queue=2.5",
             "--phase", "simulator=4", "--phase", "tests=38.2",
             "--exit-code", "0"], env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("PASS — 3 passed, 0 failed, 0 skipped (3 total)", result.stdout)
        self.assertIn("time: queue 2.5s · simulator 4.0s · tests 38.2s", result.stdout)
        self.assertNotIn("passed-shot", result.stdout)
        self.assertNotIn("failures", result.stdout)

    # --- xcresult multiple failures + screenshots + audit ------------------
    def test_every_failure_screenshot_only_for_failures_and_all_audit_issues(self):
        failures = [
            ("testAlpha", "XCTAssertTrue failed at Smoke:81"),
            ("testBeta", "editor should appear\nsecond line of the message"),
            ("testGamma", "accessibility audit failed"),
        ]
        tests = tree([
            case("testAlpha", "Failed", [
                {"nodeType": "Failure Message", "name": "XCTAssertTrue failed",
                 "details": "XCTAssertTrue failed at Smoke:81", "children": []},
                attachment_node("01-launch-workspace", "01-launch-workspace.png"),
            ]),
            case("testPassing", "Passed", [
                attachment_node("b", "should-not-appear.png")]),
        ])
        env = self.serve(summary(5, 2, 3, failures=failures), tests)
        attachments = self.make_attachments_dir()
        result = self.run_report(
            ["xcresult", str(self.bundle), "--attachments-dir", str(attachments)], env)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("FAIL — 2 passed, 3 failed, 0 skipped (5 total)", result.stdout)
        for name, text in failures:
            self.assertIn(name, result.stdout)
            self.assertIn(text.splitlines()[0], result.stdout)
        self.assertIn("second line of the message", result.stdout)
        self.assertIn("failures (3):", result.stdout)
        # Manifest failure screenshot exported; passing ones never printed.
        self.assertIn(str(attachments / "shot-fail.png"), result.stdout)
        self.assertIn("01-launch-workspace.png", result.stdout)
        self.assertNotIn("shot-pass.png", result.stdout.replace("shot-fail.png", ""))
        self.assertNotIn("should-not-appear", result.stdout)
        # Every audit issue, including the one with no element at all.
        self.assertIn("accessibility audit issues (3):", result.stdout)
        self.assertIn("[dynamicType] Dynamic Type font sizes are unsupported",
                      result.stdout)
        self.assertIn('id="sidebar.title"', result.stdout)
        self.assertIn('label="Files"', result.stdout)
        self.assertIn("frame=(1,2,300x44)", result.stdout)
        self.assertIn("[contrast] Contrast failed", result.stdout)
        self.assertIn('[textClipped] Text clipped', result.stdout)
        self.assertIn("element: (none)", result.stdout)
        self.assertIn("Element text is clipped at larger sizes.", result.stdout)

    def test_export_attachments_flag_feeds_report(self):
        env = self.serve(summary(2, 1, 1, failures=[("testAlpha", "boom")]),
                         tree([case("testAlpha", "Failed")]))
        env["FAKE_EXPORT_DIR"] = str(self.make_attachments_dir())
        out_dir = self.root / "exported"
        result = self.run_report(
            ["xcresult", str(self.bundle), "--export-attachments", str(out_dir)], env)
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(str(out_dir / "shot-fail.png"), result.stdout)
        self.assertIn("[contrast] Contrast failed", result.stdout)

    def test_zero_test_bundle_shows_log_errors(self):
        # Parseable bundle, zero tests (xcodebuild rejected the run):
        # the log's error lines are the failure and must be printed.
        env = self.serve(summary(0, 0, 0), tree([]))
        log = self.root / "zero.log"
        log.write_text("xcodebuild: error: not a member of the test plan\n")
        result = self.run_report(
            ["xcresult", str(self.bundle), "--log", str(log), "--exit-code", "70"], env)
        self.assertEqual(result.returncode, 70, result.stdout)
        self.assertIn("log errors (1):", result.stdout)
        self.assertIn("not a member of the test plan", result.stdout)

    def test_exit_code_is_preserved_never_turns_failure_into_success(self):
        env = self.serve(summary(1, 0, 1, failures=[("t", "boom")]), tree([]))
        result = self.run_report(
            ["xcresult", str(self.bundle), "--exit-code", "65"], env)
        self.assertEqual(result.returncode, 65)

    # --- missing / malformed bundle fallback --------------------------------
    def make_error_log(self):
        log = self.root / "build.log"
        lines = [f"noise passed line {i}" for i in range(5)]
        lines += [
            "File.swift:10:1: error: cannot find 'thing' in scope",
            "Linker.swift:2:1: error: witness failed",
            "** BUILD FAILED **",
        ]
        log.write_text("\n".join(lines) + "\n")
        return log

    def test_missing_bundle_shows_all_build_errors_and_log_path(self):
        log = self.make_error_log()
        missing = self.root / "Nope.xcresult"
        result = self.run_report(
            ["xcresult", str(missing), "--log", str(log), "--exit-code", "65"])
        self.assertEqual(result.returncode, 65)
        self.assertIn("result bundle missing or unparseable", result.stdout)
        self.assertIn(f"log: {log}", result.stdout)
        self.assertIn("error: cannot find 'thing' in scope", result.stdout)
        self.assertIn("error: witness failed", result.stdout)
        self.assertIn("BUILD FAILED", result.stdout)

    def test_missing_bundle_without_exit_code_is_failure(self):
        log = self.make_error_log()
        result = self.run_report(
            ["xcresult", str(self.root / "Nope.xcresult"), "--log", str(log)])
        self.assertEqual(result.returncode, 1)

    def test_malformed_bundle_falls_back_to_log(self):
        log = self.make_error_log()
        env = {"FAKE_XCRUN_MODE": "fail-tool"}
        result = self.run_report(
            ["xcresult", str(self.bundle), "--log", str(log),
             "--exit-code", "65"], env)
        self.assertEqual(result.returncode, 65, result.stdout)
        self.assertIn("bundle is garbage", result.stdout)
        self.assertIn("error: witness failed", result.stdout)
        self.assertNotIn("PASS", result.stdout)

    # --- swiftpm log ---------------------------------------------------------
    def make_swiftpm_log(self):
        lines = ["Test Suite 'All tests' started at 2026-01-01"]
        lines.append("Test Case '-[KestrelTests.AlphaTests testOne]' passed (0.01 seconds).")
        lines.append("/x/AlphaTests.swift:10: error: -[KestrelTests.AlphaTests testTwo] "
                     ": XCTAssertTrue failed - first failure message")
        lines.append("Test Case '-[KestrelTests.AlphaTests testTwo]' failed (0.02 seconds).")
        # More passing tests than any last-30-lines tail would keep, with a
        # failure *after* them that must still be reported.
        for i in range(35):
            lines.append(f"Test Case '-[KestrelTests.FillerTests test{i}]' passed (0.01 seconds).")
        lines.append('✘ Test "testThree" failed after 0.03 seconds with 1 issue.')
        lines.append("Test Case '-[KestrelTests.BetaTests testFour]' passed (0.01 seconds).")
        lines.append("/x/BetaTests.swift:20: error: -[KestrelTests.BetaTests testFive] "
                     ": failed: got 1 want 2")
        lines.append("Test Case '-[KestrelTests.BetaTests testFive]' failed (0.01 seconds).")
        log = self.root / "swift.log"
        log.write_text("\n".join(lines) + "\n")
        return log

    def test_swiftpm_reports_every_failure_merged_by_test(self):
        log = self.make_swiftpm_log()
        result = self.run_report(["swiftpm", str(log)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("failures (3):", result.stdout)
        self.assertIn("KestrelTests.AlphaTests/testTwo", result.stdout)
        self.assertIn("first failure message", result.stdout)
        self.assertIn("testThree", result.stdout)
        self.assertIn("KestrelTests.BetaTests/testFive", result.stdout)
        self.assertIn("got 1 want 2", result.stdout)

    def test_swiftpm_xunit_failures_merge_with_log(self):
        log = self.make_swiftpm_log()
        xunit = self.root / "xunit.xml"
        xunit.write_text(
            '<testsuites><testsuite name="s" tests="3" failures="1">'
            '<testcase classname="KestrelTests.AlphaTests" name="testTwo">'
            '<failure message="xunit two message">stack</failure></testcase>'
            '<testcase classname="KestrelTests.ZetaTests" name="testSix">'
            '<failure message="only in xunit">stack</failure></testcase>'
            '<testcase classname="KestrelTests.AlphaTests" name="testOne"/>'
            '</testsuite></testsuites>')
        result = self.run_report(["swiftpm", str(log), "--xunit", str(xunit)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("xunit two message", result.stdout)
        self.assertIn("only in xunit", result.stdout)
        self.assertIn("testFive", result.stdout)  # log-only failure kept

    def test_swiftpm_swift_testing_sibling_xunit(self):
        # Xcode 27 SwiftPM: Swift-Testing-only runs write an empty
        # <name>-swift-testing.xml and no base file. Log counts must be
        # used, with no spurious "unreadable" warning. A sibling that
        # does carry cases merges its failures with the log's.
        log = self.root / "st.log"
        log.write_text(
            "Test Case '-[S testOne]' passed (0.01 seconds).\n"
            "/x/S.swift:3: error: -[S testTwo] : failed: sibling bad\n"
            "Test Case '-[S testTwo]' failed (0.01 seconds).\n")
        base = self.root / "out.xml"
        sibling = self.root / "out-swift-testing.xml"
        sibling.write_text(
            '<testsuites><testsuite name="TestResults" tests="0" failures="0">'
            '</testsuite></testsuites>')
        result = self.run_report(["swiftpm", str(log), "--xunit", str(base)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("testTwo", result.stdout)
        self.assertIn("sibling bad", result.stdout)
        self.assertNotIn("unreadable", result.stdout)
        self.assertNotIn("xunit:", result.stdout)

        sibling.write_text(
            '<testsuites><testsuite name="s" tests="1" failures="1">'
            '<testcase classname="ST" name="testThree">'
            '<failure message="sibling only">x</failure></testcase>'
            '</testsuite></testsuites>')
        result = self.run_report(["swiftpm", str(log), "--xunit", str(base)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("sibling only", result.stdout)
        self.assertIn("testTwo", result.stdout)
        self.assertIn(f"xunit: {sibling}", result.stdout)

    def test_swiftpm_partial_xunit_does_not_override_log_counts(self):
        # Regression (live gate run): sibling xUnit with 2 cases vs 2603
        # log passes, plus a per-suite "Executed 91" line, must not
        # produce "2603 passed, 91 total".
        log = self.root / "mixed.log"
        log.write_text(
            "Test Case '-[S testOne]' passed (0.01 seconds).\n"
            '✔ Test "testTwo" passed after 0.001 seconds.\n'
            '✔ Test "testThree" passed after 0.001 seconds.\n'
            '✔ Test run with 2 tests in 1 suite passed after 0.001 seconds.\n'
            "Executed 91 tests, with 0 failures (0 unexpected) in 0.5 seconds\n")
        base = self.root / "engine-xunit.xml"
        sibling = self.root / "engine-xunit-swift-testing.xml"
        sibling.write_text(
            '<testsuites><testsuite name="s" tests="2" failures="0">'
            '<testcase classname="S" name="a"/><testcase classname="S" name="b"/>'
            '</testsuite></testsuites>')
        result = self.run_report(["swiftpm", str(log), "--xunit", str(base)])
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("(3 passed)", result.stdout)
        self.assertNotIn("91 total", result.stdout)

    def test_swiftpm_success_and_empty_log(self):
        log = self.root / "ok.log"
        log.write_text(
            "Test Case '-[S testOne]' passed (0.01 seconds).\n"
            "Executed 1 test, with 0 failures (0 unexpected) in 0.02 seconds\n")
        result = self.run_report(["swiftpm", str(log)])
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("PASS — swift test", result.stdout)

        empty = self.root / "empty.log"
        empty.write_text("")
        result = self.run_report(["swiftpm", str(empty)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("no test evidence", result.stdout)

    # --- buildlog -------------------------------------------------------------
    def test_buildlog_all_errors_and_exit_preservation(self):
        log = self.make_error_log()
        result = self.run_report(["buildlog", str(log)])
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("error: cannot find 'thing' in scope", result.stdout)
        self.assertIn("error: witness failed", result.stdout)

        clean = self.root / "clean.log"
        clean.write_text("Build succeeded\n")
        result = self.run_report(["buildlog", str(clean)])
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("build OK", result.stdout)
        result = self.run_report(["buildlog", str(clean), "--exit-code", "65"])
        self.assertEqual(result.returncode, 65)


if __name__ == "__main__":
    unittest.main()
