#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-or-later
"""Describe and check a built (unsigned) Trio++ app bundle. Run by mac-verify.sh after the
Release build; never signs, installs or launches anything.

Checks (exit 1 if any fails):
  - Info.plist declares Bluetooth use and the bluetooth-central background mode;
  - the executable contains the Trio++ CGM plugin identifiers (the module is linked);
  - no Debug lifetime test seams are present (Release);
  - the pinned GS1Native binary is installed and its native classes are linked,
  - the four compiled Core Data models and the active model match Frosty.
Writes a JSON manifest with SHA-256 of the executable and the source revisions.

Usage: app_manifest.py --app <Trio.app> --trio-root <Trio+ checkout> --output <manifest.json>
"""
import argparse, hashlib, json, plistlib, re, subprocess, sys
from pathlib import Path

SEAMS = [b'configureLifetimeTest', b'beginLifetimeTest', b'lifetimeTestWrite', b'aidexTestSubmit', b'pendingGlucoseBatchesForTesting', b'simulateProcessRestartForUkfTesting', b'testEngineInstalled', b'GS1EngineAvailability']
PLUGINS = [b'WalnutPumpManager', b'TrioPlusOttaiCGM', b'TrioPlusGS1CGM', b'TrioPlusAidexCGM']


MODEL = 'TrioCoreDataPersistentContainer'
MODELS = {MODEL, 'Trio102', 'Trio110', 'LegacyTrioPlus44'}
GS1_CLASSES = {'GSNGS1CoreResult', 'GSNGS1CoreStatus', 'GSNGS1V115GEngine'}


def native_classes(executable):
    # GS1Native is a static archive. A fallback error message also contains
    # "GS1Native", so inspect the Objective-C class names of the arm64 image.
    result = subprocess.run(
        ['xcrun', 'otool', '-arch', 'arm64', '-v', '-s', '__TEXT', '__objc_classname', str(executable)],
        capture_output=True, text=True, errors='replace'
    )
    if result.returncode:
        return set()
    return GS1_CLASSES.intersection(re.findall(r'^[0-9a-fA-F]+\s+(GSNGS1\w+)$', result.stdout, re.M))


def check_models(app, problems):
    folder = app / (MODEL + '.momd')
    info = {}
    try:
        info = plistlib.loads((folder / 'VersionInfo.plist').read_bytes())
    except (OSError, plistlib.InvalidFileException, ValueError):
        problems.append('Core Data: unreadable VersionInfo.plist')
    active = info.get('NSManagedObjectModel_CurrentVersionName')
    if active != MODEL:
        problems.append('Core Data: incorrect active model')
    hashes = info.get('NSManagedObjectModel_VersionHashes', {})
    if set(hashes) != MODELS or not all(hashes.values()):
        problems.append('Core Data: incomplete version hashes')
    if {f.stem for f in folder.glob('*.mom')} != MODELS:
        problems.append('Core Data: expected exactly the four Frosty .mom files')
    digests = {}
    for name in sorted(MODELS):
        try:
            content = (folder / (name + '.mom')).read_bytes()
            archive = plistlib.loads(content)
            if archive.get('$archiver') != 'NSKeyedArchiver' or not any(
                isinstance(x, dict) and x.get('$classname') == 'NSManagedObjectModel'
                for x in archive.get('$objects', [])
            ):
                raise ValueError('Not a compiled Core Data model')
            digests[name + '.mom'] = hashlib.sha256(content).hexdigest()
        except (OSError, plistlib.InvalidFileException, ValueError, AttributeError):
            problems.append(f'Core Data: missing or invalid {name}.mom')
    if len(set(digests.values())) != len(digests):
        problems.append('Core Data: duplicate model contents')
    return {'active': active, 'sha256': digests}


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
    expected = {'CFBundleShortVersionString': '1.1.0', 'CFBundleVersion': '51',
                'CFBundleIdentifier': 'org.nightscout.LOCALCHECK.trio', 'AppGroupID': 'group.org.nightscout.LOCALCHECK.trio.trio-app-group',
                'DTPlatformName': 'iphoneos'}
    for key, value in expected.items():
        if info.get(key) != value:
            problems.append(f'Unexpected {key} in the Frosty iOS app')
    schemes = [scheme for item in info.get('CFBundleURLTypes', []) for scheme in item.get('CFBundleURLSchemes', [])]
    if 'Trio' not in schemes:
        problems.append('Missing the host URL scheme')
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
    cgm = a.trio_root / 'TrioPlusCGM'
    verified = subprocess.run(['sh', str(cgm / 'scripts/fetch-gs1native.sh'), '--verify'],
                              capture_output=True).returncode == 0
    if not verified:
        problems.append('GS1Native: installed files do not match the SHA-256 lock')
    classes = native_classes(executable)
    if classes != GS1_CLASSES:
        problems.append('GS1Native: absent arm64 classes ' + ', '.join(sorted(GS1_CLASSES - classes)))
    models = check_models(a.app, problems)
    signed = (a.app / '_CodeSignature').exists()
    if signed or (a.app / 'embedded.mobileprovision').exists():
        problems.append('Expected unsigned, unprovisioned Release')
    manifest = {
        'app': a.app.name,
        'bundleIdentifier': info.get('CFBundleIdentifier'),
        'appGroup': info.get('AppGroupID'),
        'platform': info.get('DTPlatformName'),
        'version': info.get('CFBundleShortVersionString'),
        'build': info.get('CFBundleVersion'),
        'minimumOS': info.get('MinimumOSVersion'),
        'executableSHA256': hashlib.sha256(data).hexdigest(),
        'signed': signed,
        'frameworks': frameworks,
        'gs1NativeLinked': classes == GS1_CLASSES,
        'gs1NativeLockVerified': verified,
        'gs1NativeClasses': sorted(classes),
        'coreDataModels': models,
        'revisions': {
            'trioPlus': git(a.trio_root, 'rev-parse', 'HEAD'),
            'trioPlusDirty': bool(git(a.trio_root, 'status', '--porcelain', '--untracked-files=normal')),
            'walnut': git(a.trio_root, 'rev-parse', 'HEAD:Vendor/Walnut'),
            'loopKit': git(a.trio_root, 'rev-parse', 'HEAD:LoopKit'),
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
