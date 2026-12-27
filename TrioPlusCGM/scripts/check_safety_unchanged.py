#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Check the build 48 host boundaries and remaining host dosing paths."""
import argparse
import hashlib
from pathlib import Path
import subprocess
import sys

# Keep imports local even when invoked with python3 -I.
sys.path.insert(0, str(Path(__file__).resolve().parent))
from check_host_boundaries import TRIO, check, resolve_baseline

HOST_PATHS = [
    "Trio/Sources/APS/Storage/GlucoseStorage.swift",
    "Trio/Sources/APS/DeviceDataManager.swift",
    ":(glob)Trio/Sources/**/Bolus*/**",
    ":(glob)Trio/Sources/**/*Bolus*.swift",
]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", type=Path, default=TRIO)
    parser.add_argument("--walnut", type=Path)
    args = parser.parse_args()
    root = args.repo.resolve()
    walnut = (args.walnut or root.parent / "Walnut").resolve()
    base_trio, _, _ = resolve_baseline(root, walnut)
    check(root, walnut)
    git = ["git", "-c", "core.hooksPath=/dev/null", "-C", str(root)]
    subprocess.run([*git, "diff", "--no-ext-diff", "--no-textconv", "--exit-code", "--stat", base_trio, "--", *HOST_PATHS], check=True)
    subprocess.run([*git, "diff", "--no-ext-diff", "--no-textconv", "--exit-code", "--stat", base_trio, "HEAD", "--", *HOST_PATHS], check=True)
    if subprocess.check_output([*git, "ls-files", "--others", "--", *HOST_PATHS]):
        raise SystemExit("Untracked file in protected host paths")
    # Trio++ revalidates the session of each queued batch and preserves the host Nightscout opt-in.
    fetch = root / "Trio/Sources/APS/FetchGlucoseManager.swift"
    if fetch.is_symlink() or hashlib.sha256(fetch.read_bytes()).hexdigest() != "cf12cca3a8116762ba77df36e5d7c6bbcf2bdb2b05a4115c0394567c95c08d0c":
        raise SystemExit("Unexpected change to the session-aware glucose fetch path")
    print("Build 48 storage, device manager and bolus paths unchanged. Session-aware glucose fetch matches reference.")


if __name__ == "__main__":
    main()
