"""Lightweight tests for scripts/with-apple-job-lock.py (issue #260).

Fake commands only (short sleeps that stamp start/end times); no Xcode,
no simulator. Each test gets its own APPLE_TEST_LOCK in a temp dir, so the
queue directory (<lock>.queue.d) is isolated exactly as on the real Mac.
Run: python3 -m unittest scripts.tests.test_with_apple_job_lock -v
(or discover -s scripts/tests)
"""

import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time
import unittest

REPO = Path(__file__).resolve().parents[2]
QUEUE = REPO / "scripts" / "with-apple-job-lock.py"
CADENTRI = Path.home() / "Developer/Cadentri/scripts/with-apple-job-lock.py"

WORKER = """
import os, sys, time
label, duration, out = sys.argv[1], float(sys.argv[2]), sys.argv[3]
code = int(sys.argv[4]) if len(sys.argv) > 4 else 0
with open(out, "a") as f:
    f.write(f"start {label} {time.time():.3f} {os.getpid()}\\n")
if duration:
    time.sleep(duration)
with open(out, "a") as f:
    f.write(f"end {label} {time.time():.3f} {os.getpid()}\\n")
sys.exit(code)
"""

NESTED = """
import os, subprocess, sys
queue, py, worker, stamps, check_out = sys.argv[1:6]
# Python nesting must pass the inherited lock fd explicitly: subprocess
# close_fds would otherwise drop it in grandchildren. Shell nesting
# (dev.sh/test-gate.sh calling this script) inherits it naturally.
fd = int(os.environ["APPLE_TEST_LOCK_FD"])
check = subprocess.run([py, queue, "--check"], pass_fds=(fd,))
with open(check_out, "w") as f:
    f.write(str(check.returncode))
inner = subprocess.run([py, queue, "--label", "inner", "--",
                        py, worker, "inner", "0.2", stamps], pass_fds=(fd,))
sys.exit(inner.returncode)
"""


def stamps(path):
    if not Path(path).exists():
        return []
    rows = []
    for line in Path(path).read_text().splitlines():
        kind, label, when, pid = line.split()
        rows.append((kind, label, float(when), int(pid)))
    return rows


class QueueTestCase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="apple-job-lock-test-")
        self.root = Path(self.tmp.name)
        self.lock = self.root / "apple-test.lock"
        self.env = dict(os.environ, APPLE_TEST_LOCK=str(self.lock))
        self.worker = self.root / "worker.py"
        self.worker.write_text(WORKER)
        self.stamp_file = self.root / "stamps.txt"

    def tearDown(self):
        self.tmp.cleanup()

    def launch(self, label, duration, cwd_name="repo-a", code=0, extra=()):
        cwd = self.root / cwd_name
        cwd.mkdir(parents=True, exist_ok=True)
        return subprocess.Popen(
            [sys.executable, str(QUEUE), "--label", label, *extra, "--",
             sys.executable, str(self.worker), label, str(duration),
             str(self.stamp_file), str(code)],
            cwd=cwd, env=self.env, stderr=subprocess.PIPE, text=True)


    def finish(self, proc, expected=0):
        rc = proc.wait(timeout=20)
        err = proc.stderr.read() if proc.stderr else ""
        if proc.stderr:
            proc.stderr.close()
        self.assertEqual(rc, expected, err)

    def run_status(self):
        out = subprocess.run([sys.executable, str(QUEUE), "--status"],
                             env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(out.returncode, 0, out.stderr)
        return json.loads(out.stdout)

    def assert_runs_in_order(self, labels):
        rows = stamps(self.stamp_file)
        starts = [label for kind, label, _, _ in rows if kind == "start"]
        self.assertEqual(starts, labels, rows)
        intervals = {}
        for kind, label, when, _ in rows:
            intervals.setdefault(label, {})[kind] = when
        ordered = [intervals[label] for label in labels]
        for prev, nxt in zip(ordered, ordered[1:]):
            self.assertGreaterEqual(nxt["start"] + 0.05, prev["end"], rows)

    def test_multiple_processes_from_different_dirs_run_in_queue_order(self):
        procs = [self.launch("one", 1.2, "repo-a")]
        time.sleep(0.35)
        procs.append(self.launch("two", 0.3, "repo-b"))
        time.sleep(0.35)
        procs.append(self.launch("three", 0.3, "repo-c"))
        for proc in procs:
            self.finish(proc)
        self.assert_runs_in_order(["one", "two", "three"])

    def test_exit_code_propagates(self):
        result = subprocess.run(
            [sys.executable, str(QUEUE), "--", sys.executable, str(self.worker),
             "seven", "0.05", str(self.stamp_file), "7"],
            env=self.env, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 7)

    def test_nested_wrapper_reuses_lock_without_deadlock(self):
        nested = self.root / "nested.py"
        nested.write_text(NESTED)
        check_out = self.root / "check.txt"
        result = subprocess.run(
            [sys.executable, str(QUEUE), "--label", "outer", "--",
             sys.executable, str(nested), str(QUEUE), sys.executable,
             str(self.worker), str(self.stamp_file), str(check_out)],
            env=self.env, capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(check_out.read_text(), "0")  # --check sees inherited lock
        self.assert_runs_in_order(["inner"])

    def test_waiter_cancellation_removes_ticket_and_queue_moves_on(self):
        holder = self.launch("holder", 2.0, "repo-a")
        time.sleep(0.35)
        waiter = self.launch("cancelled", 0.2, "repo-b")
        time.sleep(0.45)
        waiter.send_signal(signal.SIGINT)
        self.assertEqual(waiter.wait(timeout=10), 130)
        labels = [t["label"] for t in self.run_status()["queue"]]
        self.assertNotIn("cancelled", labels)
        follower = self.launch("follower", 0.2, "repo-c")
        self.finish(holder)
        self.finish(follower)
        self.assert_runs_in_order(["holder", "follower"])

    def test_holder_crash_keeps_lock_until_child_exits(self):
        holder = self.launch("crashy", 3.0, "repo-a")
        time.sleep(0.5)
        contender = self.launch("contender", 0.2, "repo-b")
        time.sleep(0.4)
        holder.kill()  # wrapper dies; orphan child still holds the inherited fd
        self.assertEqual(holder.wait(timeout=10), -9)
        time.sleep(0.6)
        started = [label for kind, label, _, _ in stamps(self.stamp_file) if kind == "start"]
        self.assertEqual(started, ["crashy"], "contender must not start under the orphan")
        self.finish(contender)
        self.assert_runs_in_order(["crashy", "contender"])

    def test_wait_timeout(self):
        holder = self.launch("holder", 1.5, "repo-a")
        time.sleep(0.35)
        waiter = self.launch("impatient", 0.1, "repo-b", extra=["--timeout", "0.3"])
        self.finish(waiter, expected=124)
        self.finish(holder)
        self.assert_runs_in_order(["holder"])

    def test_status_reports_holder_and_queue(self):
        holder = self.launch("repoX:job", 1.8, "repo-a")
        time.sleep(0.4)
        waiter = self.launch("repoY:job", 0.1, "repo-b")
        time.sleep(0.4)
        status = self.run_status()
        self.assertEqual(status["lock"], str(self.lock))
        self.assertTrue(status["lock_busy"])  # holder above really holds flock
        self.assertIsNotNone(status["holder"], status)
        self.assertEqual(status["holder"]["pid"], holder.pid)
        self.assertEqual(status["holder"]["label"], "repoX:job")
        self.assertTrue(status["holder"]["worktree"].endswith("repo-a"))
        self.assertEqual([t["label"] for t in status["queue"]],
                         ["repoX:job", "repoY:job"])
        self.finish(holder)
        self.finish(waiter)
        self.assertFalse(self.run_status()["lock_busy"])

    def test_lock_file_is_never_unlinked(self):
        cmd = [sys.executable, str(QUEUE), "--", sys.executable, "-c", "pass"]
        subprocess.run(cmd, env=self.env, check=True, capture_output=True, timeout=10)
        inode = self.lock.stat().st_ino
        subprocess.run(cmd, env=self.env, check=True, capture_output=True, timeout=10)
        self.assertEqual(self.lock.stat().st_ino, inode)

    def test_default_lock_matches_cadentri(self):
        source = QUEUE.read_text()
        self.assertIn("Library/Caches/com.willcsoftware/apple-test.lock", source)
        if CADENTRI.exists():
            match = re.search(r'DEFAULT_LOCK = "([^"]+)"', CADENTRI.read_text())
            self.assertIsNotNone(match)
            self.assertEqual(match.group(1),
                             str(Path.home() / "Library/Caches/com.willcsoftware/apple-test.lock"))

    @unittest.skipUnless(CADENTRI.exists(), "Cadentri lock script not present on this Mac")
    def test_interop_with_cadentri_script_both_directions(self):
        # Cadentri holder blocks a Kestrel queue contender (same lock file).
        cad = subprocess.Popen(
            [sys.executable, str(CADENTRI), "--", sys.executable, str(self.worker),
             "cadentri", "1.2", str(self.stamp_file)],
            env=self.env, stderr=subprocess.PIPE, text=True)
        time.sleep(0.4)
        kes = self.launch("kestrel", 0.2, "repo-a")
        self.finish(cad)
        self.finish(kes)
        self.assert_runs_in_order(["cadentri", "kestrel"])

        # And the reverse: Kestrel holder blocks a Cadentri contender.
        self.stamp_file.unlink()
        kes = self.launch("kestrel", 1.2, "repo-a")
        time.sleep(0.4)
        cad = subprocess.Popen(
            [sys.executable, str(CADENTRI), "--", sys.executable, str(self.worker),
             "cadentri", "0.2", str(self.stamp_file)],
            env=self.env, stderr=subprocess.PIPE, text=True)
        self.finish(kes)
        self.finish(cad)
        self.assert_runs_in_order(["kestrel", "cadentri"])


if __name__ == "__main__":
    unittest.main()
