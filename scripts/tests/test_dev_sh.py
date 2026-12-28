"""dev.sh tests with stubbed heavy tools (issue #257), real queue wrapper.

A minimal skeleton repo (scripts/ + a few sources) is copied to a temp
dir; `swift`, `xcodebuild`, `xcrun`, `xcodegen` and `df` are stubs on
PATH that log their arguments. The Mac-wide queue and report scripts run
for real against a temp APPLE_TEST_LOCK. No Xcode build ever happens.
Run: python3 -m unittest discover -s scripts/tests -p 'test_dev_sh.py' -v
"""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
SCRIPTS = REPO / "scripts"

XCRUN_STUB = """
import json, os, sys
args = sys.argv[1:]
with open(os.environ["STUB_LOG"], "a") as f:
    f.write("xcrun " + " ".join(args) + "\\n")
if args[:1] == ["simctl"]:
    if "devices" in args and "-j" in args:
        print(json.dumps({"devices": {"iOS": [
            {"name": "Kestrel Gate iPad Air 4", "udid": "GATE-UDID",
             "isAvailable": True}]}}))
    sys.exit(0)
if args[:2] == ["xcresulttool", "export"]:
    out = args[args.index("--output-path") + 1]
    os.makedirs(out, exist_ok=True)
    with open(os.path.join(out, "manifest.json"), "w") as f:
        f.write("[]")
    sys.exit(0)
if args[:3] == ["xcresulttool", "get", "test-results"]:
    env_key = "FAKE_SUMMARY_FILE" if args[3] == "summary" else "FAKE_TESTS_FILE"
    sys.stdout.write(open(os.environ[env_key]).read())
    sys.exit(0)
sys.exit(0)
"""

XCODEBUILD_STUB = """
import os, sys
args = sys.argv[1:]
with open(os.environ["STUB_LOG"], "a") as f:
    f.write("xcodebuild " + " ".join(args) + "\\n")
def value_after(flag):
    return args[args.index(flag) + 1] if flag in args else ""
if "build-for-testing" in args:
    dd = value_after("-derivedDataPath")
    products = os.path.join(dd, "Build/Products")
    os.makedirs(products, exist_ok=True)
    # Real xcodebuild emits one .xctestrun per test plan; dev.sh must
    # pick Kestrel-Unit for unit runs and Kestrel-UI for ui runs.
    for plan in ("Unit", "UI"):
        name = f"Kestrel_Kestrel-{plan}_fake.xctestrun"
        with open(os.path.join(products, name), "w") as f:
            f.write("fake xctestrun")
    sys.exit(0)
if "test-without-building" in args:
    bundle = value_after("-resultBundlePath")
    if bundle:
        os.makedirs(bundle, exist_ok=True)
    sys.exit(int(os.environ.get("FAKE_XCODEBUILD_TEST_EXIT", "0")))
sys.exit(0)
"""

SWIFT_STUB = """
import os, sys
args = sys.argv[1:]
with open(os.environ["STUB_LOG"], "a") as f:
    f.write("swift " + " ".join(args) + "\\n")
if "--xunit-output" in args:
    out = args[args.index("--xunit-output") + 1]
    os.makedirs(os.path.dirname(out), exist_ok=True)
    with open(out, "w") as f:
        f.write('<testsuites><testsuite name="s" tests="1" failures="0">'
                '<testcase classname="S" name="testOne"/></testsuite></testsuites>')
code = int(os.environ.get("FAKE_SWIFT_EXIT", "0"))
if code:
    print("Test Case '-[S testOne]' failed (0.01 seconds).")
else:
    print("Test Case '-[S testOne]' passed (0.01 seconds).")
sys.exit(code)
"""

XCODEGEN_STUB = """#!/bin/sh
echo "xcodegen $*" >> "$STUB_LOG"
mkdir -p Kestrel.xcodeproj
: > Kestrel.xcodeproj/project.pbxproj
"""

DF_STUB = """#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted-on\\n'
printf '/dev/disk 100000000 1 99999999 1%% /\\n'
"""

SUMMARY_OK = {"title": "t", "environmentDescription": "e", "topInsights": [],
              "result": "Passed", "totalTestCount": 1, "passedTests": 1,
              "failedTests": 0, "skippedTests": 0, "expectedFailures": 0,
              "testFailures": [], "runtimeWarnings": []}
SUMMARY_FAIL = dict(SUMMARY_OK, result="Failed", passedTests=0, failedTests=1,
                    testFailures=[{"testName": "testOne", "targetName": "KestrelTests",
                                   "failureText": "boom", "testIdentifier": 1,
                                   "testIdentifierString": "testOne"}])
TESTS_OK = {"testPlanConfigurations": [], "devices": [], "testNodes": []}


def make_skeleton(root):
    scripts = root / "scripts"
    scripts.mkdir(parents=True)
    for name in ("dev.sh", "devlib.py", "test-report.py", "with-apple-job-lock.py",
                 "test-gate.sh"):
        shutil.copy(SCRIPTS / name, scripts / name)
    (scripts / "dev.sh").chmod(0o755)
    (root / "project.yml").write_text("name: Kestrel\n")
    (root / "Sources/Kestrel").mkdir(parents=True)
    (root / "Sources/Kestrel/App.swift").write_text("let a = 1\n")
    (root / "Tests/KestrelTests").mkdir(parents=True)
    (root / "Tests/KestrelTests/FooTests.swift").write_text("let b = 2\n")
    (root / "UITests/KestrelUITests").mkdir(parents=True)
    (root / "UITests/KestrelUITests/BarTests.swift").write_text("let c = 3\n")
    return root


class DevShTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devsh-test-")
        self.root = Path(self.tmp.name)
        self.repo = make_skeleton(self.root / "repo")
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.write_stub("xcrun", XCRUN_STUB, python=True)
        self.write_stub("xcodebuild", XCODEBUILD_STUB, python=True)
        self.write_stub("swift", SWIFT_STUB, python=True)
        self.write_stub_text("xcodegen", XCODEGEN_STUB)
        self.write_stub_text("df", DF_STUB)
        self.stub_log = self.root / "stub.log"
        self.stub_log.write_text("")
        self.artifacts = self.root / "artifacts"
        self.summary_ok = self.root / "summary-ok.json"
        self.summary_ok.write_text(json.dumps(SUMMARY_OK))
        self.summary_fail = self.root / "summary-fail.json"
        self.summary_fail.write_text(json.dumps(SUMMARY_FAIL))
        self.tests_ok = self.root / "tests-ok.json"
        self.tests_ok.write_text(json.dumps(TESTS_OK))
        self.base_env = dict(
            os.environ,
            PATH=str(self.bin) + os.pathsep + os.environ["PATH"],
            STUB_LOG=str(self.stub_log),
            KESTREL_DEV_ARTIFACTS=str(self.artifacts),
            APPLE_TEST_LOCK=str(self.root / "apple-test.lock"),
            FAKE_SUMMARY_FILE=str(self.summary_ok),
            FAKE_TESTS_FILE=str(self.tests_ok),
        )

    def tearDown(self):
        self.tmp.cleanup()

    def write_stub(self, name, body, python=False):
        path = self.bin / name
        path.write_text("#!" + sys.executable + "\n" + body)
        path.chmod(0o755)

    def write_stub_text(self, name, body):
        path = self.bin / name
        path.write_text(body)
        path.chmod(0o755)

    def run_dev(self, args, env_extra=None, repo=None):
        env = dict(self.base_env, **(env_extra or {}))
        return subprocess.run(
            ["bash", str((repo or self.repo) / "scripts" / "dev.sh"), *args],
            capture_output=True, text=True, timeout=60, env=env, cwd=repo or self.repo)

    def stub_lines(self, prefix):
        return [l for l in self.stub_log.read_text().splitlines()
                if l.startswith(prefix)]

    # --- dry run / argument validation ------------------------------------
    def test_dry_run_command_selection(self):
        cases = {
            "engine": (["engine", "KestrelThemeTests"],
                       ["swift test", "--filter", "KestrelThemeTests",
                        "--scratch-path", "with-apple-job-lock.py"]),
            "unit": (["unit", "KestrelTests/AccessibilityTests"],
                     ["build-for-testing", "test-without-building",
                      "-only-testing:KestrelTests/AccessibilityTests",
                      "-derivedDataPath"]),
            "ui": (["ui", "KestrelUITests/MarksJumpsPanelTests/testJump"],
                   ["-only-testing:KestrelUITests/MarksJumpsPanelTests/testJump",
                    "-parallel-testing-enabled NO"]),
            "build": (["build"], ["build-for-testing", "-derivedDataPath"]),
            "reset": (["reset"], ["simctl erase"]),
        }
        for name, (args, needles) in cases.items():
            with self.subTest(command=name):
                result = self.run_dev(["--dry-run", *args])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                for needle in needles:
                    self.assertIn(needle, result.stdout)
        self.assertEqual(self.stub_log.read_text(), "")  # nothing executed

    def test_invalid_arguments_fail_with_usage(self):
        for args in ([], ["engine"], ["unit"], ["bogus"], ["build", "extra"],
                     ["unit", "-bad"], ["unit", "a b"],
                     ["unit", "KestrelTests/X", "extra"]):
            with self.subTest(args=args):
                result = self.run_dev(args)
                self.assertEqual(result.returncode, 2, result.stdout)
                self.assertIn("Usage:", result.stdout + result.stderr)
        result = self.run_dev(["--help"])
        self.assertEqual(result.returncode, 0)
        self.assertIn("Usage:", result.stdout)

    # --- fake engine execution ----------------------------------------------
    def test_engine_fake_run_and_exit_code(self):
        result = self.run_dev(["engine", "KestrelThemeTests"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS — swift test", result.stdout)
        swift_lines = self.stub_lines("swift ")
        self.assertEqual(len(swift_lines), 1)
        self.assertIn("--filter KestrelThemeTests", swift_lines[0])
        self.assertIn(str(self.artifacts), swift_lines[0])  # per-worktree scratch
        self.assertIn("--xunit-output", swift_lines[0])

        result = self.run_dev(["engine", "KestrelThemeTests"],
                              {"FAKE_SWIFT_EXIT": "7"})
        self.assertEqual(result.returncode, 7)
        self.assertIn("FAIL", result.stdout)
        self.assertIn("testOne", result.stdout)

    # --- fake unit run: build reuse, fingerprint, xcodegen -------------------
    def test_unit_reuses_build_until_tree_changes(self):
        args = ["unit", "KestrelTests/FooTests/testOne"]
        first = self.run_dev(args)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertIn("PASS", first.stdout)
        self.assertEqual(len(self.stub_lines("xcodegen")), 1)
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "build-for-testing" in l]), 1)
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "test-without-building" in l]), 1)
        # Per-worktree DerivedData under the artifacts root.
        derived = list(self.artifacts.glob("*/DerivedData"))
        self.assertEqual(len(derived), 1)
        self.assertIn(str(derived[0]), self.stub_lines("xcodebuild")[0])
        # Gate simulator was booted and pinned, never erased.
        xcrun_log = "\n".join(self.stub_lines("xcrun "))
        self.assertIn("boot GATE-UDID", xcrun_log)
        self.assertIn("appearance light", xcrun_log)
        self.assertIn("content_size medium", xcrun_log)
        self.assertNotIn("erase", xcrun_log)

        second = self.run_dev(args)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertEqual(len(self.stub_lines("xcodegen")), 1)  # still once
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "build-for-testing" in l]), 1)  # reused
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "test-without-building" in l]), 2)

        (self.repo / "Sources/Kestrel/App.swift").write_text("let a = 2 // edit\n")
        third = self.run_dev(args)
        self.assertEqual(third.returncode, 0, third.stdout + third.stderr)
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "build-for-testing" in l]), 2)  # rebuilt
        self.assertEqual(len(self.stub_lines("xcodegen")), 1)  # content ≠ regen

        (self.repo / "Sources/Kestrel/NewFile.swift").write_text("let n = 1\n")
        fourth = self.run_dev(args)
        self.assertEqual(fourth.returncode, 0, fourth.stdout + fourth.stderr)
        self.assertEqual(len(self.stub_lines("xcodegen")), 2)  # file list changed
        self.assertEqual(len([l for l in self.stub_lines("xcodebuild")
                               if "build-for-testing" in l]), 3)

    def test_second_worktree_gets_own_derived_data(self):
        other = make_skeleton(self.root / "repo-other")
        result = self.run_dev(["unit", "KestrelTests/FooTests/testOne"], repo=other)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        result = self.run_dev(["unit", "KestrelTests/FooTests/testOne"])
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(len(list(self.artifacts.glob("*/DerivedData"))), 2)
        builds = [l for l in self.stub_lines("xcodebuild") if "build-for-testing" in l]
        self.assertEqual(len(builds), 2)  # neither reused the other's products
        self.assertNotEqual(builds[0].split("-derivedDataPath ")[1].split(" ")[0],
                            builds[1].split("-derivedDataPath ")[1].split(" ")[0])

    def test_test_gate_engine_reports_and_preserves_failure_code(self):
        # Regression guard: under test-gate's `set -e`, the swift rc must be
        # captured with `|| rc=$?` so the report runs before the gate exits.
        env = dict(self.base_env, FAKE_SWIFT_EXIT="7",
                   KESTREL_GATE_ARTIFACTS=str(self.root / "gate-artifacts"))
        result = subprocess.run(
            ["bash", str(self.repo / "scripts" / "test-gate.sh"), "engine"],
            capture_output=True, text=True, timeout=60, env=env, cwd=self.repo)
        self.assertEqual(result.returncode, 7, result.stdout + result.stderr)
        self.assertIn("FAIL", result.stdout)
        self.assertIn("testOne", result.stdout)

        env["FAKE_SWIFT_EXIT"] = "0"
        result = subprocess.run(
            ["bash", str(self.repo / "scripts" / "test-gate.sh"), "engine"],
            capture_output=True, text=True, timeout=60, env=env, cwd=self.repo)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("PASS — swift test", result.stdout)

    def test_unit_failure_preserves_exit_code(self):
        env = {"FAKE_XCODEBUILD_TEST_EXIT": "65",
               "FAKE_SUMMARY_FILE": str(self.summary_fail)}
        result = self.run_dev(["unit", "KestrelTests/FooTests/testOne"], env)
        self.assertEqual(result.returncode, 65)
        self.assertIn("FAIL", result.stdout)
        self.assertIn("boom", result.stdout)


if __name__ == "__main__":
    unittest.main()
