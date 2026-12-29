"""Unit tests for scripts/devlib.py (issue #257): fingerprinting, the
xcodegen decision, and per-worktree artifact ids. Temp dirs only.
Run: python3 -m unittest discover -s scripts/tests -p 'test_devlib.py' -v
"""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

REPO = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO / "scripts"))

import devlib  # noqa: E402


class FingerprintTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devlib-test-")
        self.root = Path(self.tmp.name)
        self.write("project.yml", "name: Kestrel\n")
        self.write("Sources/Kestrel/App.swift", "let a = 1\n")
        self.write("Tests/KestrelTests/FooTests.swift", "let b = 2\n")
        self.write("README.md", "hi\n")

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, rel, text):
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        return path

    def test_stable_when_unchanged(self):
        self.assertEqual(devlib.fingerprint(self.root),
                         devlib.fingerprint(self.root))

    def test_content_change_changes_hash(self):
        before = devlib.fingerprint(self.root)
        self.write("Sources/Kestrel/App.swift", "let a = 1 // edited\n")
        self.assertNotEqual(before, devlib.fingerprint(self.root))

    def test_untracked_addition_and_deletion_change_hash(self):
        before = devlib.fingerprint(self.root)
        new = self.write("Sources/Kestrel/New.swift", "let c = 3\n")
        after_add = devlib.fingerprint(self.root)
        self.assertNotEqual(before, after_add)
        new.unlink()
        self.assertEqual(before, devlib.fingerprint(self.root))
        (self.root / "README.md").unlink()
        self.assertNotEqual(before, devlib.fingerprint(self.root))

    def test_rename_changes_hash(self):
        before = devlib.fingerprint(self.root)
        (self.root / "README.md").rename(self.root / "ABOUT.md")
        self.assertNotEqual(before, devlib.fingerprint(self.root))

    def test_artifacts_do_not_change_hash(self):
        before = devlib.fingerprint(self.root)
        self.write("DerivedData/junk.txt", "x")
        self.write(".build/junk.txt", "x")
        self.write("Run.xcresult/junk.txt", "x")
        self.write("Kestrel.xcodeproj/project.pbxproj", "generated")
        self.write("docs/benchmarks/junk.txt", "x")
        self.assertEqual(before, devlib.fingerprint(self.root))

    def test_git_mode_includes_untracked_excludes_ignored(self):
        def git(*args):
            subprocess.run(["git", "-C", str(self.root), *args],
                           check=True, capture_output=True, text=True)
        git("init", "-q")
        git("config", "user.email", "t@example.com")
        git("config", "user.name", "t")
        self.write(".gitignore", ".build/\n")
        git("add", "Sources/Kestrel/App.swift", ".gitignore")
        before = devlib.fingerprint(self.root)  # README etc still untracked: included
        self.write(".build/scratch.txt", "ignored by git")
        self.assertEqual(before, devlib.fingerprint(self.root))
        self.write("Sources/Kestrel/Untracked.swift", "let u = 1\n")
        self.assertNotEqual(before, devlib.fingerprint(self.root))


class XcodegenDecisionTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="devlib-xcodegen-")
        self.root = Path(self.tmp.name)
        self.project = self.root / "Kestrel.xcodeproj" / "project.pbxproj"
        self.stamp = self.root / "art" / "xcodegen.stamp"
        (self.root / "project.yml").write_text("name: Kestrel\n")
        (self.root / "Sources/Kestrel").mkdir(parents=True)
        (self.root / "Sources/Kestrel/App.swift").write_text("let a = 1\n")
        self.generate_and_stamp()

    def tearDown(self):
        self.tmp.cleanup()

    def generate_and_stamp(self):
        self.project.parent.mkdir(parents=True, exist_ok=True)
        self.project.write_text("// generated\n")
        self.stamp.parent.mkdir(parents=True, exist_ok=True)
        self.stamp.write_text(devlib.xcodegen_stamp(self.root) + "\n")

    def needed(self):
        return devlib.needs_xcodegen(self.root, self.stamp, self.project)

    def test_current_when_nothing_changed(self):
        self.assertFalse(self.needed())

    def test_missing_project_needs_generation(self):
        self.project.unlink()
        self.assertTrue(self.needed())

    def test_missing_stamp_needs_generation(self):
        self.stamp.unlink()
        self.assertTrue(self.needed())

    def test_project_yml_change_needs_generation(self):
        (self.root / "project.yml").write_text("name: KestrelRenamed\n")
        self.assertTrue(self.needed())

    def test_source_add_remove_needs_generation_content_edit_does_not(self):
        extra = self.root / "Sources/Kestrel/Extra.swift"
        extra.write_text("let e = 1\n")
        self.assertTrue(self.needed())
        extra.unlink()
        self.assertFalse(self.needed())
        (self.root / "Sources/Kestrel/App.swift").write_text("let a = 2 // edited\n")
        self.assertFalse(self.needed())

    def test_cli_exit_codes(self):
        script = str(REPO / "scripts" / "devlib.py")
        base = [sys.executable, script, "needs-xcodegen", str(self.root),
                "--stamp", str(self.stamp), "--project", str(self.project)]
        self.assertEqual(subprocess.run(base, capture_output=True).returncode, 1)
        self.project.unlink()
        self.assertEqual(subprocess.run(base, capture_output=True).returncode, 0)


class ArtIdTestCase(unittest.TestCase):
    def test_stable_unique_and_sanitized(self):
        with tempfile.TemporaryDirectory() as one, \
                tempfile.TemporaryDirectory() as two:
            first = devlib.art_id(one)
            self.assertEqual(first, devlib.art_id(one))
            self.assertNotEqual(first, devlib.art_id(two))
            self.assertTrue(os.path.basename(one).isalnum() or "-" in first)
            self.assertNotIn("/", first)


if __name__ == "__main__":
    unittest.main()
