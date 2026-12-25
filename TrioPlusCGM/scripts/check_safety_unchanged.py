#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Stage 3 guard: dosing, pump-safety and reading-admission code must be byte-identical to
the stage baseline (Trio+ 18ec71d). Lists the protected files and fails on any difference.

Usage: check_safety_unchanged.py [--repo <Trio+ checkout>] [--base 18ec71d] [--walnut <Walnut checkout> --walnut-base 5617406]
"""
import argparse, subprocess, sys

PROTECTED = [
    # Trio dosing path and its Trio++ interlock site
    'Trio/Sources/APS/APSManager.swift',
    'Trio/Sources/APS/OpenAPS/OpenAPS.swift',
    'Trio/Sources/APS/Storage/GlucoseStorage.swift',
    'Trio/Sources/APS/CGM/PluginSource.swift',
    'Trio/Sources/APS/DeviceDataManager.swift',
    'Trio/Sources/APS/FetchGlucoseManager.swift',
    # Trio++ interlock and reading admission
    'TrioPlusCGM/Sources/TrioPlusCGMCore/DosingInterlock.swift',
    'TrioPlusCGM/Sources/TrioPlusCGMCore/ReadingGate.swift',
    'TrioPlusCGM/Sources/TrioPlusCGMCore/SensorSession.swift',
]
PROTECTED_GLOBS = ['Trio/Sources/APS/OpenAPS/**', 'Trio/Sources/APS/OpenAPSSwift/**', 'Trio/Sources/**/Bolus*/**', 'Trio/Sources/**/*Bolus*.swift']


def run(repo, *args):
    return subprocess.run(['git', '-C', repo, *args], capture_output=True, text=True)


def check(repo, base, paths):
    missing = [p for p in paths if '*' not in p and p != '.' and run(repo, 'cat-file', '-e', f'{base}:{p}').returncode != 0]
    diff = run(repo, 'diff', '--stat', base, '--', *paths)
    if diff.returncode != 0:
        print(diff.stderr, file=sys.stderr)
        return False
    changed = diff.stdout.strip()
    for p in missing:
        print(f'note: {p} does not exist at {base} (checked for presence only)')
    if changed:
        print(f'FAILED: protected files differ from {base} in {repo}:\n{changed}')
        return False
    return True


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--repo', default=subprocess.run(['git', 'rev-parse', '--show-toplevel'], capture_output=True, text=True).stdout.strip())
    ap.add_argument('--base', default='18ec71d')
    ap.add_argument('--walnut')
    ap.add_argument('--walnut-base', default='5617406')
    a = ap.parse_args()
    ok = check(a.repo, a.base, PROTECTED + [f':(glob){g}' for g in PROTECTED_GLOBS])
    # Working tree too (uncommitted edits).
    if ok and run(a.repo, 'diff', '--quiet', '--', *PROTECTED).returncode != 0:
        print('FAILED: uncommitted changes in protected files'); ok = False
    if a.walnut:
        ok = check(a.walnut, a.walnut_base, ['.']) and ok
    print('safety-unchanged ok' if ok else 'safety-unchanged FAILED')
    return 0 if ok else 1


if __name__ == '__main__':
    sys.exit(main())
