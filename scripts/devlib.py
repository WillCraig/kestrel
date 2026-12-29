#!/usr/bin/env python3
"""Shared logic for scripts/dev.sh (issue #257): fingerprinting and the
xcodegen decision. Kept in Python so both are unit-testable without Xcode.

Modes:
  devlib.py fingerprint ROOT        sha256 of the working tree (tracked +
                                    untracked, uncommitted included)
  devlib.py xcodegen-stamp ROOT     hash of project.yml + source file list
  devlib.py needs-xcodegen ROOT --stamp FILE --project FILE
                                    exit 0 = regeneration needed, 1 = current
  devlib.py art-id ROOT             per-worktree artifact directory name

Fingerprint rules: file paths + contents (and the executable bit) of every
git-tracked or non-ignored untracked file. Generated/artifact paths are
excluded — .git, .build, DerivedData, .derivedData*, *.xcresult,
Kestrel.xcodeproj (regenerated from project.yml; the xcodegen stamp, not
the fingerprint, decides when that must happen), xcuserdata, node_modules,
docs/benchmarks. Any source edit, addition, removal or rename changes the
hash; touching an artifact does not.
"""

import hashlib
import os
from pathlib import Path
import subprocess
import sys

EXCLUDED_PARTS = {
    ".git", ".build", "DerivedData", "node_modules", "xcuserdata",
    "Kestrel.xcodeproj",
}
EXCLUDED_SUFFIXES = (".xcresult",)
SOURCE_ROOTS = ("Sources", "Tests", "UITests", "TestPlans")


def _excluded(rel):
    parts = Path(rel).parts
    if any(part in EXCLUDED_PARTS or part.startswith(".derivedData")
           for part in parts):
        return True
    if any(part.endswith(EXCLUDED_SUFFIXES) for part in parts):
        return True
    return len(parts) >= 2 and parts[0] == "docs" and parts[1] == "benchmarks"


def collect_files(root):
    """Sorted repo-relative paths (forward slashes) that feed the fingerprint."""
    root = Path(root)
    rel_paths = None
    if (root / ".git").exists():
        try:
            out = subprocess.run(
                ["git", "-C", str(root), "ls-files", "--cached", "--others",
                 "--exclude-standard", "-z"],
                capture_output=True, timeout=30)
            if out.returncode == 0:
                rel_paths = [p.decode() for p in out.stdout.split(b"\0") if p]
        except (OSError, subprocess.SubprocessError):
            rel_paths = None
    if rel_paths is None:
        rel_paths = []
        for dirpath, dirnames, filenames in os.walk(root):
            dirnames[:] = [d for d in dirnames
                           if not _excluded(str(Path(dirpath, d).relative_to(root)) + "/x")
                           and not d.endswith(EXCLUDED_SUFFIXES)]
            for name in filenames:
                rel = str(Path(dirpath, name).relative_to(root))
                if not _excluded(rel):
                    rel_paths.append(rel)
    existing = []
    for rel in rel_paths:
        if _excluded(rel):
            continue
        candidate = root / rel
        if candidate.is_symlink() or candidate.is_file():
            existing.append(rel)
    return sorted(set(existing))


def fingerprint(root):
    root = Path(root)
    digest = hashlib.sha256()
    for rel in collect_files(root):
        path = root / rel
        digest.update(rel.encode())
        digest.update(b"\0")
        if path.is_symlink():
            digest.update(b"symlink:")
            digest.update(os.readlink(path).encode())
        else:
            digest.update(b"exec" if os.access(path, os.X_OK) else b"file")
            digest.update(b"\0")
            try:
                with open(path, "rb") as handle:
                    for chunk in iter(lambda: handle.read(1024 * 1024), b""):
                        digest.update(chunk)
            except OSError as error:
                digest.update(f"unreadable:{error}".encode())
        digest.update(b"\0")
    return digest.hexdigest()


def xcodegen_stamp(root):
    """Hash of everything that changes the generated project: project.yml
    contents plus the source/test file *list* (contents are the build
    fingerprint's job, not xcodegen's)."""
    root = Path(root)
    digest = hashlib.sha256()
    project_yml = root / "project.yml"
    digest.update(b"project.yml\0")
    try:
        digest.update(project_yml.read_bytes())
    except OSError:
        digest.update(b"missing")
    digest.update(b"\0")
    for source_root in SOURCE_ROOTS:
        base = root / source_root
        if not base.is_dir():
            continue
        for dirpath, dirnames, filenames in os.walk(base):
            dirnames.sort()
            for name in sorted(filenames):
                if name == ".DS_Store":
                    continue
                rel = str(Path(dirpath, name).relative_to(root))
                digest.update(rel.encode())
                digest.update(b"\n")
    return digest.hexdigest()


def needs_xcodegen(root, stamp_path, project_path):
    if not Path(project_path).exists():
        return True
    try:
        stored = Path(stamp_path).read_text().strip()
    except OSError:
        return True
    return stored != xcodegen_stamp(root)


def art_id(root):
    resolved = str(Path(root).resolve())
    short = hashlib.sha256(resolved.encode()).hexdigest()[:12]
    base = "".join(c if c.isalnum() or c in "-_" else "-"
                   for c in Path(resolved).name) or "worktree"
    return f"{base}-{short}"


USAGE = """Usage:
  devlib.py fingerprint ROOT
  devlib.py xcodegen-stamp ROOT
  devlib.py needs-xcodegen ROOT --stamp FILE --project FILE   (exit 0 = needed)
  devlib.py art-id ROOT
"""


def main(argv=None):
    arguments = list(sys.argv[1:] if argv is None else argv)
    if not arguments or arguments[0] in ("-h", "--help"):
        print(USAGE)
        return 0 if arguments else 2
    mode, rest = arguments[0], arguments[1:]
    if mode == "fingerprint" and len(rest) == 1:
        print(fingerprint(rest[0]))
        return 0
    if mode == "xcodegen-stamp" and len(rest) == 1:
        print(xcodegen_stamp(rest[0]))
        return 0
    if mode == "art-id" and len(rest) == 1:
        print(art_id(rest[0]))
        return 0
    if mode == "needs-xcodegen" and len(rest) == 5:
        parsed = {}
        index = 1
        root = rest[0]
        while index < len(rest):
            if rest[index] in ("--stamp", "--project") and index + 1 < len(rest):
                parsed[rest[index]] = rest[index + 1]
                index += 2
            else:
                print(USAGE, file=sys.stderr)
                return 2
        if "--stamp" not in parsed or "--project" not in parsed:
            print(USAGE, file=sys.stderr)
            return 2
        needed = needs_xcodegen(root, parsed["--stamp"], parsed["--project"])
        print("needed" if needed else "current")
        return 0 if needed else 1
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
