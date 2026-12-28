#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Check Frosty inputs without private refs, a sibling project, or a full history."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys

TRIO = Path(__file__).resolve().parents[2]
LINK = "Vendor/Walnut"
LOCK = "scripts/trio-plus.lock.json"
ROOTS = ("Trio/Sources/APS/", "Model/", "AlgorithmPackage/", "trio-oref/",
         "TrioPlusCGM/Sources/", "TrioPlusCGM/Adapter/")


def git(root, *args):
    return subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", "-C", root, *args])


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def entries(root, *args):
    result = {}
    for row in git(root, *args, "-z").split(b"\0"):
        if not row:
            continue
        meta, name = row.split(b"\t", 1)
        fields = meta.decode().split()
        if args[0] == "ls-files":
            require(fields[2] == "0", "Unmerged index")
            mode, oid = fields[:2]
        else:
            mode, _, oid = fields
        result[name.decode()] = (mode, oid)
    return result


def checked_bytes(root, path, item):
    mode, oid = item
    p = root / path
    require(p.parent.resolve() == p.parent, f"Linked parent: {path}")
    if mode == "120000":
        require(p.is_symlink() and p.resolve().is_relative_to(root), f"Invalid symlink: {path}")
        data = os.fsencode(os.readlink(p))
    else:
        require(mode in ("100644", "100755") and p.is_file() and not p.is_symlink(), f"Missing file: {path}")
        require(bool(p.stat().st_mode & 0o111) == (mode == "100755"), f"Mode mismatch: {path}")
        data = p.read_bytes()
    actual = hashlib.sha1(b"blob %d\0" % len(data) + data).hexdigest()
    require(actual == oid, f"Worktree differs from committed content: {path}")
    return data


BUILD_INPUTS = {
    ".github/actions/explain-missing-runner/action.yml",
    "Gemfile",
    "Gemfile.lock",
    "Trio.xcodeproj/xcshareddata/xcschemes/TrioCGMRelease.xcscheme",
    "TrioPlusCGM/PROVENANCE.json",
    "TrioPlusCGM/scripts/check_host_boundaries.py",
    "TrioPlusCGM/scripts/check_provenance.py",
    "TrioPlusCGM/scripts/check_safety_unchanged.py",
    "TrioPlusCGM/scripts/mac-verify.sh",
    "scripts/capture-build-details.sh",
    "scripts/capture-release-notes.sh",
    ".github/workflows/add_identifiers.yml",
    ".github/workflows/build_trio.yml",
    ".github/workflows/create_certs.yml",
    ".github/workflows/unit_tests.yml",
    ".github/workflows/validate_secrets.yml",
    "Config.xcconfig",
    "Trio.xcodeproj/project.pbxproj",
    "Trio.xcodeproj/xcshareddata/xcschemes/Trio.xcscheme",
    "Trio.xcworkspace/xcshareddata/swiftpm/Package.resolved",
    "Trio/Resources/Info.plist",
    "TrioPlusCGM/Package.swift",
    "TrioPlusCGM/scripts/app_manifest.py",
    "TrioPlusCGM/scripts/fetch-gs1native.sh",
    "fastlane/Fastfile",
    "fastlane/Matchfile",
    "scripts/check-archive.py",
    "scripts/configure-signing.sh",
    "scripts/swiftformat.sh",
    "scripts/verify-trio-plus.sh",
}


def protected(path):
    return (path in BUILD_INPUTS or path.startswith(ROOTS) or path.endswith(".entitlements")
            or ("Bolus" in path and path.endswith(".swift"))
            or path in (".gitmodules", "TrioPlusCGM/scripts/gs1native.lock.json"))


def check(trio, walnut=None, *, build_files_only=False):
    head = entries(trio, "ls-tree", "-r", "HEAD")
    index = entries(trio, "ls-files", "--stage")
    require(head.get(LOCK) and head[LOCK] == index.get(LOCK), "Uncommitted input lock")
    lock = json.loads(checked_bytes(trio, LOCK, head[LOCK]))
    expected = lock["sha256"]
    for snapshot in (head, index):
        require({p for p in snapshot if protected(p)} == set(expected), "Changed protected file list")
        require({n: oid for n, (mode, oid) in snapshot.items() if mode == "160000"}
                == lock["submodules"], "Changed submodule list or revision")
        require(not any(p.startswith("TrioPlusCGM/Vendor/GS1Native/") for p in snapshot),
                "GS1Native must stay outside Git")
    for p, sha in expected.items():
        require(head[p] == index[p], f"Staged change: {p}")
        data = checked_bytes(trio, p, head[p])
        require(hashlib.sha256(data).hexdigest() == sha, f"Frosty baseline changed: {p}")
    if build_files_only:
        print(f"Checked {len(expected)} host files and the submodule index. No build products inspected.")
        return
    for raw in git(trio, "ls-files", "--others", "-z", "--", "Trio", "Model", "TrioPlusCGM/Adapter",
                   "TrioPlusCGM/Sources", "AlgorithmPackage", "trio-oref", "LiveActivity",
                   "Trio Watch App Extension", "Trio Watch Complication").split(b"\0"):
        path = raw.decode()
        if path and not path.startswith("AlgorithmPackage/.build/"):
            require(not protected(path), f"New protected file: {path}")
    urls = git(trio, "config", "-f", ".gitmodules", "--get-regexp", r"^submodule\..*\.url$").decode().splitlines()
    require(len(urls) == 18 and all(row.split()[-1].startswith("https://github.com/") for row in urls),
            "Expected 18 HTTPS submodules")
    for name, revision in lock["submodules"].items():
        repo = trio / name
        require(repo.resolve() == repo and (repo / ".git").exists(), f"Initialize {name} with git submodule update --init --recursive")
        require(git(repo, "rev-parse", "HEAD").decode().strip() == revision, f"Wrong revision: {name}")
        require(not git(repo, "status", "--porcelain", "--untracked-files=all"), f"Dirty dependency: {name}")
    for repo in {trio / LINK, walnut or trio / LINK}:
        require(git(repo, "rev-parse", "HEAD").decode().strip() == lock["submodules"][LINK], "Wrong Walnut revision")
        current = entries(repo, "ls-tree", "-r", "HEAD")
        require(current == entries(repo, "ls-files", "--stage"), "Staged Walnut changes")
        require(not git(repo, "status", "--porcelain", "--untracked-files=all"), "Dirty Walnut checkout")
        for path, item in current.items():
            checked_bytes(repo, path, item)
        subprocess.run([sys.executable, "-IB", str(repo / "scripts/guard.py")], check=True)
    print(f"Frosty: {len(expected)} protected files, 18 pinned submodules, Walnut {lock['submodules'][LINK][:12]}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=TRIO)
    parser.add_argument("--walnut", type=Path)
    parser.add_argument("--build-files-only", action="store_true", help="Before Fastlane setup, without initializing submodules")
    args = parser.parse_args()
    check(args.repo.resolve(), args.walnut.resolve() if args.walnut else None, build_files_only=args.build_files_only)
