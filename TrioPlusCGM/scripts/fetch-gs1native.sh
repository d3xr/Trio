#!/bin/sh
# Install only the public, pinned GS1 runtime. Never write into a tracked directory.
set -eu
cd "$(dirname "$0")/.."
exec python3 -IB - "$@" <<'PY'
import hashlib, json, os, re, shutil, subprocess, sys, tempfile
from pathlib import Path

source = "https://github.com/d3xr/xdrip-plus"
lock = json.loads(Path("scripts/gs1native.lock.json").read_text())
pin = lock["commit"]
expected = lock["files"]
if (lock["source"] != source or lock["path"] != "Vendor/GS1Native"
    or not re.fullmatch("[0-9a-f]{40}", pin) or len(expected) != 11
    or not {"LICENSE.txt", "NOTICE.md", "GS1Native.xcframework/Info.plist"} <= set(expected)
    or not all(re.fullmatch("[0-9a-f]{64}", digest) for digest in expected.values())):
    raise SystemExit("Invalid GS1Native source lock")
dest = Path(lock["path"])
if dest.parent.is_symlink() or dest.is_symlink():
    raise SystemExit("Refusing symbolic links in the GS1Native installation path")

def verify(base, *, upstream=False):
    if base.is_symlink() or not base.is_dir():
        raise SystemExit("Missing or linked GS1Native directory")
    actual = {}
    for p in base.rglob("*"):
        # The source repository also ships source code, examples and rebuild tools.
        if upstream and p.relative_to(base).parts[0] not in ("GS1Native.xcframework", "NOTICE.md", "LICENSE.txt"):
            continue
        if p.is_symlink() or not (p.is_dir() or p.is_file()):
            raise SystemExit("Unexpected link or special file in GS1Native")
        if p.is_file():
            actual[p.relative_to(base).as_posix()] = hashlib.sha256(p.read_bytes()).hexdigest()
    if actual != expected:
        raise SystemExit("GS1Native does not match the SHA-256 lock. Check the source revision.")

def fetch(repo):
    def git(*args):
        return subprocess.check_output(["git", "-c", "core.hooksPath=/dev/null", "-c",
            "credential.helper=", "-C", str(repo), *args], env=dict(os.environ, GIT_TERMINAL_PROMPT="0"))
    git("init", "--quiet")
    git("remote", "add", "origin", source)
    git("fetch", "--quiet", "--no-tags", "--depth=1", "--filter=blob:none", "origin", pin)
    if git("rev-parse", "FETCH_HEAD").decode().strip() != pin:
        raise SystemExit("Unexpected GS1Native source revision")
    git("sparse-checkout", "set", "--no-cone", "/Vendor/GS1Native/GS1Native.xcframework/",
        "/Vendor/GS1Native/LICENSE.txt", "/Vendor/GS1Native/NOTICE.md")
    git("checkout", "--quiet", "--detach", pin)

args = sys.argv[1:]
if len(args) > 1 or (args and args[0].startswith("-") and args != ["--verify"]):
    raise SystemExit("Usage: fetch-gs1native.sh [--verify | xdrip-plus-checkout]")
if args == ["--verify"] or (not args and dest.exists()):
    verify(dest)
else:
    if dest.exists():
        raise SystemExit("Refusing to overwrite an existing GS1Native directory")
    dest.parent.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory() as repo, tempfile.TemporaryDirectory(dir=dest.parent) as stage:
        if args:
            repo = args[0]
        else:
            fetch(repo)
        base = Path(repo) / lock["path"]
        verify(base, upstream=True)
        result = Path(stage) / "GS1Native"
        result.mkdir()
        name = "GS1Native.xcframework"
        shutil.copytree(base / name, result / name, symlinks=True)
        for notice in ("LICENSE.txt", "NOTICE.md"):
            shutil.copyfile(base / notice, result / notice, follow_symlinks=False)
        verify(result)
        result.rename(dest)
    verify(dest)
print(f"GS1Native matches the SHA-256 lock ({len(expected)} files, {pin[:12]})")
PY
