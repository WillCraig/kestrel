"""Unit tests for scripts/check-file-size.py (issue #262): the
1,000-line limit for new shipping Swift files and the ratcheting
baseline pins for legacy oversized files. Temp dirs only.
Run: python3 -m unittest discover -s scripts/tests -p 'test_check_file_size.py' -v
"""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

REPO = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location(
    "check_file_size", REPO / "scripts" / "check-file-size.py")
check_file_size = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(check_file_size)


class FileSizeTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="file-size-test-")
        self.root = Path(self.tmp.name)
        self.write("Sources/Kestrel/Small.swift", 10)

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, lines):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("\n".join(f"let x{i} = {i}" for i in range(lines)) + "\n")
        return path

    def test_small_file_passes(self):
        self.assertEqual(check_file_size.check(self.root, {}), [])

    def test_new_oversized_file_fails(self):
        self.write("Sources/Kestrel/Big.swift", 1001)
        failures = check_file_size.check(self.root, {})
        self.assertEqual(len(failures), 1)
        self.assertIn("Big.swift", failures[0])
        self.assertIn("1001", failures[0])

    def test_at_limit_passes(self):
        self.write("Sources/Kestrel/Exact.swift", 1000)
        self.assertEqual(check_file_size.check(self.root, {}), [])

    def test_baselined_file_may_not_grow(self):
        rel = "Sources/Kestrel/Legacy.swift"
        self.write(rel, 1500)
        baseline = {rel: 1500}
        self.assertEqual(check_file_size.check(self.root, baseline), [])
        self.write(rel, 1501)
        failures = check_file_size.check(self.root, baseline)
        self.assertEqual(len(failures), 1)
        self.assertIn("baseline pin of 1500", failures[0])

    def test_stale_baseline_pin_fails(self):
        rel = "Sources/Kestrel/Legacy.swift"
        self.write(rel, 900)  # shrank under the limit: pin is stale
        failures = check_file_size.check(self.root, {rel: 1500})
        self.assertEqual(len(failures), 1)
        self.assertIn("stale pin", failures[0])

    def test_packages_sources_are_scanned_but_tests_are_not(self):
        self.write("Packages/KestrelEngine/Sources/KestrelVim/Big.swift", 1001)
        self.write("Tests/KestrelTests/HugeTests.swift", 5000)
        failures = check_file_size.check(self.root, {})
        self.assertEqual([f.split(":")[0] for f in failures],
                         ["Packages/KestrelEngine/Sources/KestrelVim/Big.swift"])

    def test_write_baseline_pins_only_oversized(self):
        self.write("Sources/Kestrel/Legacy.swift", 1500)
        baseline_path = self.root / "scripts" / "file-size-baseline.json"
        baseline_path.parent.mkdir(parents=True)
        baseline = check_file_size.write_baseline(self.root, baseline_path)
        self.assertEqual(baseline, {"Sources/Kestrel/Legacy.swift": 1500})
        self.assertEqual(json.loads(baseline_path.read_text()), baseline)
        # And the regenerated baseline passes the check.
        self.assertEqual(
            check_file_size.check(self.root,
                                  check_file_size.load_baseline(baseline_path)),
            [])

    def test_cli_exit_codes_and_fix_message(self):
        self.write("Sources/Kestrel/Big.swift", 1001)
        rc = check_file_size.main(["--root", str(self.root),
                                   "--baseline", str(self.root / "none.json")])
        self.assertEqual(rc, 1)
        rc = check_file_size.main(["--root", str(self.root),
                                   "--baseline", str(self.root / "none.json"),
                                   "--write-baseline"])
        self.assertEqual(rc, 0)
        rc = check_file_size.main(["--root", str(self.root),
                                   "--baseline", str(self.root / "none.json")])
        self.assertEqual(rc, 0)


if __name__ == "__main__":
    unittest.main()
