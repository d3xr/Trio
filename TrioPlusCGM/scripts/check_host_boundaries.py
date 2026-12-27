#!/usr/bin/env python3
"""Check Walnut checkout(s) and the immutable parts of the Trio+ build 48 runtime."""
import argparse
from pathlib import Path
import subprocess
import sys

TRIO = Path(__file__).resolve().parents[2]
BUILD_48 = "e3796c4e52c9bbc111298aa5480b4d0423f96114"
GITHUB_BUILD_48 = "5665981769b6f4cc54e4f967db3c0e972802c3dd"
WALNUT_48 = "93455d349a4833d52c85465a84066ae49bfe0d50"
GITHUB_WALNUT_48 = "d42687c44dbf8d0c7b1af4325f369b64e45680e7"
WALNUT_50 = "55f0b365be7b2adb9b77f5115a1f28cd3135b451"
GITHUB_WALNUT_50 = "d0950ca94ec07d64ae88df4980a604cafec6851f"
BUILD_46 = BUILD_48
WALNUT_46 = WALNUT_50
LINK = "Vendor/Walnut"
APS = "Trio/Sources/APS/"
PROTECTED = [APS + "APSManager.swift", APS + "OpenAPS", APS + "OpenAPSSwift",
             "Model/TrioCoreDataPersistentContainer.xcdatamodeld"]


def git(root, *args, data=None):
    return subprocess.check_output(
        ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), *args], input=data
    )


def require(ok, message):
    if not ok:
        raise SystemExit(message)


def verify_tree(root, revision, paths, *, walnut=False):
    # Compare raw bytes with Git blobs even if skip-worktree, assume-unchanged or
    # a clean filter would conceal a modification from git status.
    files = {}
    for entry in git(root, "ls-tree", "-rz", revision).split(b"\0"):
        if not entry:
            continue
        meta, name = entry.split(b"\t", 1)
        name = name.decode()
        if walnut or name.endswith(".entitlements") or any(name == p or name.startswith(p + "/") for p in paths):
            mode, kind, oid = meta.split()
            require(kind == b"blob" and mode in (b"100644", b"100755"), f"Unexpected protected entry: {name}")
            files[name] = oid
    require(files, f"No protected files in {root} at {revision}")
    if not walnut:
        require(all(any(n == p or n.startswith(p + "/") for n in files) for p in paths),
                "Missing APS files in build 48")
        require(any(n.endswith(".entitlements") for n in files), "Missing build 48 entitlements")
    blobs = git(root, "cat-file", "--batch", data=b"\n".join(files.values()) + b"\n")
    pos = 0
    for name, oid in files.items():
        end = blobs.index(b"\n", pos)
        blob, kind, length = blobs[pos:end].split()
        pos = end + 1
        path = root / name
        require(blob == oid and kind == b"blob" and path.is_file() and path.resolve() == path
                and path.read_bytes() == blobs[pos:pos + int(length)], f"Build 48 mismatch: {root.name}/{name}")
        pos += int(length) + 1
    # Reject staged edits and committed HEAD changes to protected paths.
    specs = [*paths, ":(glob)**/*.entitlements"]
    head_diff = git(root, "diff", "--no-ext-diff", "--no-textconv", "--name-only", "-z", revision, "HEAD", "--", *([] if walnut else specs))
    require(not head_diff, f"Committed change in protected file in {root}")
    diff = git(root, "diff", "--no-ext-diff", "--no-textconv", "--cached", "--name-only", "-z", revision, "--", *([] if walnut else specs))
    if diff and not walnut:
        staged = git(root, "diff", "--no-ext-diff", "--no-textconv", "--cached", "--name-only", "-z", "HEAD", "--", *specs)
        diff = set(diff.split(b"\0")[:-1]).intersection(staged.split(b"\0")[:-1])
    added = git(root, "diff", "--no-ext-diff", "--no-textconv", "--name-only", "--diff-filter=A", "-z", revision, "--", *specs)
    extra = git(root, "ls-files", "--others", *(["--exclude-standard"] if walnut else []), "-z", "--", *specs)
    require(not diff and not added and not extra, f"Unexpected staged or untracked protected file in {root}")
    return len(files)


def resolve_baseline(trio, walnut):
    for t_rev, w_base, w_cur in (
        (BUILD_48, WALNUT_48, WALNUT_50),
        (GITHUB_BUILD_48, GITHUB_WALNUT_48, GITHUB_WALNUT_50),
    ):
        try:
            git(trio, "cat-file", "-e", f"{t_rev}^{{commit}}")
            git(walnut, "cat-file", "-e", f"{w_cur}^{{commit}}")
            return t_rev, w_base, w_cur
        except subprocess.CalledProcessError:
            continue
    raise SystemExit("Missing Build 48/50 baseline commits in Trio+ or Walnut")


def check(trio, walnut):
    vendor = trio / LINK
    require(vendor.resolve() != walnut, "The two Walnut checkouts must be distinct")
    for repo in (trio, walnut):
        require((repo / ".git").exists() and Path(git(repo, "rev-parse", "--show-toplevel").decode().strip()).resolve() == repo,
                f"Missing checkout: {repo}")
    base_trio, base_walnut, cur_walnut = resolve_baseline(trio, walnut)
    has_vendor_checkout = (vendor / ".git").exists()
    if has_vendor_checkout:
        require(Path(git(vendor, "rev-parse", "--show-toplevel").decode().strip()).resolve() == vendor,
                f"Invalid vendor checkout: {vendor}")
    require(git(trio, "ls-tree", base_trio, "--", LINK).decode().strip()
            == f"160000 commit {base_walnut}\t{LINK}", f"Wrong Walnut gitlink in {base_trio}")
    require(git(trio, "ls-tree", "HEAD", "--", LINK).decode().strip()
            == f"160000 commit {cur_walnut}\t{LINK}", "Wrong Walnut gitlink in HEAD")
    require(git(trio, "ls-files", "--stage", "--", LINK).decode().strip()
            == f"160000 {cur_walnut} 0\t{LINK}", "Wrong staged Walnut gitlink")
    count = verify_tree(trio, base_trio, PROTECTED)
    walnut_repos = (walnut, vendor) if has_vendor_checkout else (walnut,)
    for repo in walnut_repos:
        require(git(repo, "rev-parse", "HEAD").decode().strip() == cur_walnut, f"Wrong Walnut revision: {repo}")
        require(not git(repo, "status", "--porcelain", "--untracked-files=all"), f"Dirty Walnut checkout: {repo}")
        verify_tree(repo, cur_walnut, ["Sources", "Tests", "ios", "scripts"], walnut=True)
        subprocess.run([sys.executable, "-IB", str(repo / "scripts/guard.py")], check=True)
    mode = "two Walnut trees" if has_vendor_checkout else "Walnut tree + gitlink"
    print(f"Build 48/50 verified: {count} protected Trio files, {mode} ({cur_walnut[:7]})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=TRIO)
    parser.add_argument("--walnut", type=Path)
    args = parser.parse_args()
    root = args.repo.resolve()
    check(root, (args.walnut or root.parent / "Walnut").resolve())
