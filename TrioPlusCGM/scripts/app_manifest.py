#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Describe and check a built (unsigned) Trio++ app bundle. Run by mac-verify.sh after the
Release build; never signs, installs or launches anything.

Checks (exit 1 if any fails):
  - Info.plist declares Bluetooth use and the bluetooth-central background mode;
  - the executable contains the Trio++ CGM plugin identifiers (the module is linked);
  - no Debug lifetime test seams are present (Release);
  - GS1Native presence is reported (absent = GS1 shows no glucose; not a failure).
Writes a JSON manifest with SHA-256 of the executable and the source revisions.

Usage: app_manifest.py --app <Trio.app> --trio-root <Trio+ checkout> --output <manifest.json>
"""
import argparse, hashlib, json, plistlib, subprocess, sys
from pathlib import Path

SEAMS = [b'configureLifetimeTest', b'beginLifetimeTest', b'lifetimeTestWrite']
PLUGINS = [b'TrioPlusOttaiCGM', b'TrioPlusGS1CGM', b'TrioPlusAidexCGM']


def git(root, *args):
    r = subprocess.run(['git', '-C', str(root), *args], capture_output=True, text=True)
    return r.stdout.strip() if r.returncode == 0 else None


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--app', required=True, type=Path)
    p.add_argument('--trio-root', required=True, type=Path)
    p.add_argument('--output', required=True, type=Path)
    a = p.parse_args()
    info = plistlib.loads((a.app / 'Info.plist').read_bytes())
    executable = a.app / info['CFBundleExecutable']
    data = executable.read_bytes()
    problems = []
    if not info.get('NSBluetoothAlwaysUsageDescription'):
        problems.append('Info.plist: NSBluetoothAlwaysUsageDescription missing')
    if 'bluetooth-central' not in info.get('UIBackgroundModes', []):
        problems.append('Info.plist: UIBackgroundModes lacks bluetooth-central')
    missing = [p.decode() for p in PLUGINS if p not in data]
    if missing:
        problems.append('Trio++ CGM plugin identifiers not in the executable: ' + ', '.join(missing))
    seams = [s.decode() for s in SEAMS if s in data]
    if seams:
        problems.append('Debug lifetime test seams in a Release executable: ' + ', '.join(seams))
    frameworks = sorted(x.name for x in (a.app / 'Frameworks').glob('*.framework')) if (a.app / 'Frameworks').is_dir() else []
    gs1 = any('GS1Native' in name for name in frameworks) or b'GS1Native' in data
    manifest = {
        'app': str(a.app),
        'bundleIdentifier': info.get('CFBundleIdentifier'),
        'version': info.get('CFBundleShortVersionString'),
        'build': info.get('CFBundleVersion'),
        'minimumOS': info.get('MinimumOSVersion'),
        'executableSHA256': hashlib.sha256(data).hexdigest(),
        'signed': (a.app / '_CodeSignature').exists(),
        'frameworks': frameworks,
        'gs1NativeLinked': gs1,
        'revisions': {
            'trioPlus': git(a.trio_root, 'rev-parse', 'HEAD'),
            'trioPlusDirty': bool(git(a.trio_root, 'status', '--porcelain', '--untracked-files=no')),
            'walnut': git(a.trio_root / 'Vendor/Walnut', 'rev-parse', 'HEAD'),
            'loopKit': git(a.trio_root / 'LoopKit', 'rev-parse', 'HEAD'),
        },
        'checks': {'ok': not problems, 'problems': problems},
        'installed': False,
    }
    a.output.write_text(json.dumps(manifest, indent=2) + '\n')
    print(json.dumps(manifest, indent=2))
    if problems:
        print('app manifest FAILED:\n  ' + '\n  '.join(problems), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
