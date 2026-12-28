#!/usr/bin/env python3
"""Mac-wide waiting queue for heavy Apple build/test jobs (issue #260).

One heavy Xcode build or simulator run at a time on this Mac, shared by
Kestrel, MacType and every other repo that adopts this wrapper.

Lock protocol (interop with ~/Developer/Cadentri/scripts/with-apple-job-lock.py):
  * The lock file is ~/Library/Caches/com.willcsoftware/apple-test.lock
    (override with APPLE_TEST_LOCK; must be the same absolute path for
    every caller). It is flocked and is NEVER unlinked or replaced:
    two independently locked inodes would permit concurrent sessions.
  * The child inherits the lock fd (env APPLE_TEST_LOCK_FD, pass_fds), so a
    killed wrapper cannot release the lock while its child build is still
    running. Nested wrappers detect the inherited, held lock and reuse it
    instead of deadlocking (see is_lock_held, same probe as Cadentri's).
    Shell nesting inherits the fd naturally; Python callers that nest must
    pass_fds=(int(os.environ["APPLE_TEST_LOCK_FD"]),) or grandchildren
    lose it to close_fds and cannot prove they hold the lock.
  * Because every wrapper flocks the same file, a job holding the lock via
    Cadentri's script blocks this queue and vice versa. Cadentri-script
    jobs do not take queue tickets, so they can occasionally jump ahead of
    a queued ticket-holder that is still polling for flock; mutual
    exclusion always holds. Repos that want strict FIFO should call this
    script (see docs/testing.md, "Adopting the Mac-wide queue").

Fairness among queue-aware callers: each caller takes a numbered ticket in
<lock>.queue.d/ and only the head ticket may flock the lock file. Dead
tickets (holder process gone) are pruned by the remaining waiters; a
cancelled waiter removes its own ticket. Queue state lives next to the
lock file, never in a repo.

Usage:
  with-apple-job-lock.py [--label LABEL] [--timeout SECONDS] [--] cmd...
  with-apple-job-lock.py --check    # exit 0 iff this process inherited the held lock
  with-apple-job-lock.py --status   # JSON: current holder + waiting queue

Env:
  APPLE_TEST_LOCK            lock file path (default above)
  APPLE_TEST_LOCK_FD         inherited lock fd (set for children; do not set by hand)
  APPLE_TEST_LOCK_TIMING_FILE  JSON file receiving {waited_seconds, held_seconds}
  APPLE_JOB_LABEL            holder label if --label is not given
  APPLE_TEST_LOCK_CANCEL_GRACE_SECONDS  SIGTERM->SIGKILL grace (default 15, Cadentri compat)

Exit codes mirror the child (128+signal when killed by a signal, or when
this wrapper is interrupted while waiting/running), 124 on --timeout,
126/127 when the command cannot be started, 2 on usage errors.
"""

import errno
import fcntl
import json
import math
import os
from pathlib import Path
import shlex
import signal
import stat
import subprocess
import sys
import time
import uuid

DEFAULT_LOCK = str(Path.home() / "Library/Caches/com.willcsoftware/apple-test.lock")
POLL_SECONDS = 0.1


def lock_path():
    return Path(os.environ.get("APPLE_TEST_LOCK", DEFAULT_LOCK))


def queue_dir(path):
    return Path(str(path) + ".queue.d")


def holder_path(path):
    return Path(str(path) + ".holder.json")


def inherited_lock_fd():
    try:
        descriptor = int(os.environ["APPLE_TEST_LOCK_FD"])
        return descriptor if descriptor >= 0 else None
    except (KeyError, ValueError):
        return None


def is_lock_held():
    """Whether this process inherited an exclusive lock on the configured file.

    Identical probe to Cadentri's with-apple-job-lock.py: the inherited fd
    must name the configured lock file, a fresh probe fd must be blocked,
    and flocking the inherited description must succeed (proving we share
    the holder's open file description). Never unlock the inherited fd.
    """
    descriptor = inherited_lock_fd()
    path = lock_path()
    if descriptor is None or not path.is_absolute():
        return False
    probe = None
    try:
        inherited_stat = os.fstat(descriptor)
        path_stat = path.stat()
        if not stat.S_ISREG(inherited_stat.st_mode):
            return False
        identity = (inherited_stat.st_dev, inherited_stat.st_ino)
        if identity != (path_stat.st_dev, path_stat.st_ino):
            return False
        probe = os.open(path, os.O_RDWR)
        probe_stat = os.fstat(probe)
        if identity != (probe_stat.st_dev, probe_stat.st_ino):
            return False
        try:
            fcntl.flock(probe, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno not in (errno.EACCES, errno.EAGAIN):
                return False
        else:
            # Nothing held the lock before this probe; close only our probe.
            return False
        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except (OSError, ValueError):
        return False
    finally:
        if probe is not None:
            os.close(probe)


def log(event, **fields):
    print(json.dumps({"event": event, "pid": os.getpid(), **fields}),
          file=sys.stderr, flush=True)


def exit_code(returncode):
    return 128 - returncode if returncode < 0 else returncode


def command_text(arguments):
    text = shlex.join(arguments)
    return text if len(text) <= 500 else text[:497] + "..."


def worktree_of(cwd):
    try:
        out = subprocess.run(
            ["git", "rev-parse", "--show-toplevel"], cwd=cwd,
            capture_output=True, text=True, timeout=5)
        if out.returncode == 0 and out.stdout.strip():
            return out.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return cwd


def pid_alive(pid):
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return True  # conservative: only prune provably dead pids
    return True


def atomic_write_json(path, payload):
    tmp = path.with_name(path.name + f".tmp{os.getpid()}")
    with open(tmp, "w") as handle:
        json.dump(payload, handle, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, path)


def read_json(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except (OSError, ValueError):
        return None


def parse_ticket_name(name):
    # "<seq:020d>-<pid>-<token>.json"
    parts = name.split("-")
    if len(parts) < 3 or not parts[0].isdigit():
        return None
    try:
        return int(parts[0]), int(parts[1])
    except ValueError:
        return None


def list_tickets(path, prune_dead=False):
    """Tickets in queue order. Optionally unlink tickets whose pid is dead."""
    directory = queue_dir(path)
    tickets = []
    try:
        names = os.listdir(directory)
    except OSError:
        return tickets
    for name in names:
        if not name.endswith(".json"):
            continue
        parsed = parse_ticket_name(name)
        if parsed is None:
            continue
        seq, pid = parsed
        ticket_path = directory / name
        if prune_dead and pid != os.getpid() and not pid_alive(pid):
            try:
                ticket_path.unlink()
            except OSError:
                pass
            continue
        data = read_json(ticket_path) or {}
        tickets.append({
            "seq": seq, "pid": data.get("pid", pid), "path": str(ticket_path),
            "label": data.get("label", ""), "worktree": data.get("worktree", ""),
            "command": data.get("command", ""),
            "enqueued_at": data.get("enqueued_at"),
        })
    tickets.sort(key=lambda t: t["seq"])
    return tickets


def current_holder(path):
    data = read_json(holder_path(path))
    return data if isinstance(data, dict) else None


def lock_busy(path):
    """Whether some process currently flocks the lock file. Holders that
    do not write a holder record (e.g. Cadentri's script) show up here
    even though current_holder() is None. status is read-only reporting:
    a successful probe flock is released immediately, before any waiter
    can be meaningfully delayed, and no command runs under it."""
    if not path.exists():
        return False
    try:
        descriptor = os.open(path, os.O_RDWR)
    except OSError:
        return False
    try:
        try:
            fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            if error.errno in (errno.EACCES, errno.EAGAIN):
                return True
            return False
        fcntl.flock(descriptor, fcntl.LOCK_UN)
        return False
    except OSError:
        return False
    finally:
        os.close(descriptor)


def status_report(path):
    return {
        "lock": str(path),
        "lock_busy": lock_busy(path),
        "queue_dir": str(queue_dir(path)),
        "held_by_me": is_lock_held(),
        "holder": current_holder(path),
        "queue": [
            {k: t[k] for k in ("seq", "pid", "label", "worktree", "command", "enqueued_at")}
            for t in list_tickets(path)
        ],
    }


def allocate_seq(path):
    """Next ticket number, allocated under a short-lived allocator flock."""
    directory = queue_dir(path)
    directory.mkdir(parents=True, exist_ok=True)
    seq_file = directory / "seq"
    alloc_fd = os.open(directory / "seq.lock", os.O_CREAT | os.O_RDWR, 0o666)
    try:
        fcntl.flock(alloc_fd, fcntl.LOCK_EX)
        try:
            current = int(seq_file.read_text().strip())
        except (OSError, ValueError):
            current = 0
        seq = current + 1
        seq_file.write_text(f"{seq}\n")
        return seq
    finally:
        os.close(alloc_fd)  # releases the allocator flock; files stay in place


def write_timing(path, waited, held=None):
    timing_file = os.environ.get("APPLE_TEST_LOCK_TIMING_FILE")
    if not timing_file:
        return
    payload = {"lock": str(path), "pid": os.getpid(),
               "waited_seconds": round(waited, 3)}
    if held is not None:
        payload["held_seconds"] = round(held, 3)
    try:
        target = Path(timing_file)
        target.parent.mkdir(parents=True, exist_ok=True)
        atomic_write_json(target, payload)
    except OSError as error:
        log("timing_write_failed", error=str(error))


def parse_args(arguments):
    """Return (options dict, command list) or raise ValueError for usage."""
    options = {"check": False, "status": False, "label": None, "timeout": 0.0}
    index = 0
    while index < len(arguments):
        arg = arguments[index]
        if arg == "--":
            index += 1
            break
        if arg == "--check":
            options["check"] = True
            index += 1
        elif arg == "--status":
            options["status"] = True
            index += 1
        elif arg == "--label":
            if index + 1 >= len(arguments):
                raise ValueError("--label needs a value")
            options["label"] = arguments[index + 1]
            index += 2
        elif arg.startswith("--label="):
            options["label"] = arg.split("=", 1)[1]
            index += 1
        elif arg == "--timeout":
            if index + 1 >= len(arguments):
                raise ValueError("--timeout needs a value")
            options["timeout"] = float(arguments[index + 1])
            index += 2
        elif arg.startswith("--timeout="):
            options["timeout"] = float(arg.split("=", 1)[1])
            index += 1
        elif arg in ("-h", "--help"):
            options["help"] = True
            index += 1
        elif arg.startswith("-"):
            raise ValueError(f"unknown option {arg}")
        else:
            break
    return options, arguments[index:]


USAGE = ("Usage: with-apple-job-lock.py [--label LABEL] [--timeout SECONDS] [--] command [arguments...]\n"
         "       with-apple-job-lock.py --check\n"
         "       with-apple-job-lock.py --status")


def main(argv=None):
    arguments = list(sys.argv[1:] if argv is None else argv)
    try:
        options, command = parse_args(arguments)
    except ValueError as error:
        print(f"with-apple-job-lock: {error}\n{USAGE}", file=sys.stderr)
        return 2
    if options.get("help"):
        print(__doc__)
        return 0
    if options["timeout"] < 0 or not math.isfinite(options["timeout"]):
        print("with-apple-job-lock: --timeout must be a finite nonnegative number",
              file=sys.stderr)
        return 2
    if options["check"]:
        return 0 if is_lock_held() else 1
    if options["status"]:
        print(json.dumps(status_report(lock_path()), indent=2, sort_keys=True))
        return 0
    if not command:
        print(USAGE, file=sys.stderr)
        return 2

    path = lock_path()
    if not path.is_absolute():
        print("APPLE_TEST_LOCK must be the same absolute path for every caller",
              file=sys.stderr)
        return 2
    try:
        grace = float(os.environ.get("APPLE_TEST_LOCK_CANCEL_GRACE_SECONDS", "15"))
        if grace < 0 or not math.isfinite(grace):
            raise ValueError
    except ValueError:
        print("APPLE_TEST_LOCK_CANCEL_GRACE_SECONDS must be a finite nonnegative number",
              file=sys.stderr)
        return 2

    cwd = os.getcwd()
    worktree = worktree_of(cwd)
    label = (options["label"] or os.environ.get("APPLE_JOB_LABEL")
             or Path(worktree).name or "job")
    command_str = command_text(command)

    stopping = 0

    def stop(signum, _frame):
        nonlocal stopping
        if not stopping:
            stopping = signal.Signals(signum).value

    signal.signal(signal.SIGINT, stop)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGHUP, stop)

    nested = is_lock_held()
    descriptor = inherited_lock_fd() if nested else None
    owns_descriptor = not nested
    ticket_path = None
    waited = 0.0
    command_started = None
    child = None

    def remove_ticket():
        if ticket_path is not None:
            try:
                ticket_path.unlink()
            except OSError:
                pass

    def remove_holder_if_mine():
        current = current_holder(path)
        if current is not None and current.get("pid") == os.getpid():
            try:
                holder_path(path).unlink()
            except OSError:
                pass

    def send_signal(signum):
        try:
            if nested:
                # The outer wrapper owns the shared process group. Never kill
                # that group (or release its lock) from a nested invocation.
                child.send_signal(signum)
            else:
                os.killpg(child.pid, signum)
        except ProcessLookupError:
            pass

    def group_exists():
        try:
            os.killpg(child.pid, 0)
            return True
        except ProcessLookupError:
            return False

    try:
        if stopping:
            return 128 + stopping
        if nested:
            log("lock_reused", lock=str(path), lock_fd=descriptor, label=label)
        else:
            path.parent.mkdir(parents=True, exist_ok=True)
            queue_dir(path).mkdir(parents=True, exist_ok=True)
            seq = allocate_seq(path)
            ticket_name = f"{seq:020d}-{os.getpid()}-{uuid.uuid4().hex[:8]}.json"
            ticket_path = queue_dir(path) / ticket_name
            atomic_write_json(ticket_path, {
                "seq": seq, "pid": os.getpid(), "label": label,
                "worktree": worktree, "cwd": cwd, "command": command_str,
                "enqueued_at": time.time(),
            })
            descriptor = os.open(path, os.O_CREAT | os.O_RDWR, 0o666)
            started = time.monotonic()
            last_reported = None
            while not stopping:
                tickets = list_tickets(path, prune_dead=True)
                mine = [i for i, t in enumerate(tickets) if t["path"] == str(ticket_path)]
                position = mine[0] + 1 if mine else 0  # 1-based; 0 = pruned unexpectedly
                if position == 0:
                    # Our ticket vanished (e.g. pruned as dead by a peer that
                    # saw a reused-pid race). Re-take a ticket at the back.
                    seq = allocate_seq(path)
                    ticket_name = f"{seq:020d}-{os.getpid()}-{uuid.uuid4().hex[:8]}.json"
                    ticket_path = queue_dir(path) / ticket_name
                    atomic_write_json(ticket_path, {
                        "seq": seq, "pid": os.getpid(), "label": label,
                        "worktree": worktree, "cwd": cwd, "command": command_str,
                        "enqueued_at": time.time(),
                    })
                    continue
                if position == 1:
                    try:
                        fcntl.flock(descriptor, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except OSError as error:
                        if error.errno not in (errno.EACCES, errno.EAGAIN):
                            raise
                        report_key = ("head-busy",)
                        if report_key != last_reported:
                            last_reported = report_key
                            log("lock_wait", lock=str(path), label=label,
                                position=1, queue=len(tickets),
                                holder=current_holder(path),
                                waited_seconds=round(time.monotonic() - started, 3))
                    if options["timeout"] and time.monotonic() - started >= options["timeout"]:
                        waited = time.monotonic() - started
                        remove_ticket()
                        log("lock_wait_timeout", lock=str(path), label=label,
                            waited_seconds=round(waited, 3))
                        return 124
                    time.sleep(POLL_SECONDS)
                    continue
                report_key = ("position", position)
                if report_key != last_reported:
                    last_reported = report_key
                    log("lock_wait", lock=str(path), label=label,
                        position=position, queue=len(tickets),
                        holder=current_holder(path),
                        waited_seconds=round(time.monotonic() - started, 3))
                if options["timeout"] and time.monotonic() - started >= options["timeout"]:
                    waited = time.monotonic() - started
                    remove_ticket()
                    log("lock_wait_timeout", lock=str(path), label=label,
                        waited_seconds=round(waited, 3))
                    return 124
                time.sleep(POLL_SECONDS)
            waited = time.monotonic() - started
            if stopping:
                remove_ticket()
                log("lock_wait_cancelled", waited_seconds=round(waited, 3))
                return 128 + stopping
            # Head of queue and flock held: publish holder info for waiters.
            atomic_write_json(holder_path(path), {
                "pid": os.getpid(), "label": label, "worktree": worktree,
                "cwd": cwd, "command": command_str, "started_at": time.time(),
                "lock": str(path),
            })
            log("lock_acquired", lock=str(path), label=label,
                waited_seconds=round(waited, 3))
            write_timing(path, waited)
        if stopping:
            return 128 + stopping
        environment = dict(os.environ, APPLE_TEST_LOCK=str(path),
                           APPLE_TEST_LOCK_FD=str(descriptor))
        command_started = time.monotonic()
        try:
            child = subprocess.Popen(command, env=environment,
                                     start_new_session=not nested,
                                     pass_fds=(descriptor,))
        except OSError as error:
            log("command_failed_to_start", error=str(error))
            return 127 if error.errno == errno.ENOENT else 126
        cancelled_at = None
        while child.poll() is None:
            if stopping:
                if cancelled_at is None:
                    cancelled_at = time.monotonic()
                    send_signal(signal.SIGTERM)
                elif time.monotonic() - cancelled_at >= grace:
                    send_signal(signal.SIGKILL)
            time.sleep(0.1)
        returncode = child.wait()
        if not nested and group_exists():
            # Descendants may outlive the command. Keep the reservation until
            # this invocation's group is gone, including during cancellation.
            send_signal(signal.SIGTERM)
            deadline = time.monotonic() + grace
            while group_exists() and time.monotonic() < deadline:
                time.sleep(0.1)
            if group_exists():
                send_signal(signal.SIGKILL)
                log("waiting_for_killed_group")
                while group_exists():
                    time.sleep(0.1)
        result = 128 + stopping if stopping else exit_code(returncode)
        held = time.monotonic() - command_started
        write_timing(path, waited, held=held)
        log("command_completed" if nested else "lock_released",
            label=label, held_seconds=round(held, 3), exit_code=result)
        return result
    except OSError as error:
        log("lock_error", lock=str(path), error=str(error))
        return 1
    finally:
        remove_ticket()
        if owns_descriptor and descriptor is not None:
            # Remove our holder record before closing; the pid check stops
            # us deleting a successor's record. The lock file itself is
            # never unlinked (see module docstring).
            remove_holder_if_mine()
            os.close(descriptor)


if __name__ == "__main__":
    sys.exit(main())
