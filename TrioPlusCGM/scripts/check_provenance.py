#!/usr/bin/env python3
"""Check (or with --update, rewrite) PROVENANCE.json for Sources/XDripDrivers/Vendor.

Every vendored file is tied to its path and SHA-256 in d3xr/xdrip-plus be10b6a.
A file whose current content differs from the source must be listed in
`patchedFiles` with a reason, so no silent edits slip in. With an xdrip-plus
checkout (argument --source), the recorded source hashes are re-verified too.
"""
import argparse, hashlib, json, os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
VENDOR = os.path.join(ROOT, 'Sources/XDripDrivers/Vendor')
MANIFEST = os.path.join(ROOT, 'PROVENANCE.json')

PATCHED = {
    'Generic/BluetoothTransmitter.swift': 'Portable release hook and powered-only discovery on first connection or a missing cached peripheral',
    'Sibionics/CGMSibionicsTransmitter.swift': 'Wait for Device Information before history, reject a conflicting MAC and avoid diagnostic ID files',
    'Sibionics/GS1PeripheralScanner.swift': 'Avoid unpowered cancellation and complete a pending MAC probe on Bluetooth loss',
    'Sibionics/GS1Session.swift': 'GS1Native import made optional; keep upstream per-checkpoint consent',
    'Ottai/Core/OttaiCloudUploader.swift': 'Require signed-in Syai consent and live sensor binding, retain account ownership and reject stale retries',
    'Ottai/CGMOttaiTransmitter.swift': 'Syai opt-in, verified lifetime evidence, session status and start observers, test fixtures',
    'Aidex/CGMAidexTransmitter.swift': 'Serial-scoped scan and key, telemetry and connected-only reset and unpair',
    'Aidex/AidexProtocol/AidexSensor.swift': 'Bind sensor to selected UUID and validate command submission',
    'Aidex/AidexProtocol/AidexSensorDelegates.swift': 'Confirm the new session anchor after reset and reject stale callbacks',
}
REMOVED = {
    'Generic/CGMTransmitter.swift': 'replaced by Compat/XDripCompat.swift (trimmed to the three imported families)',
    'Generic/CGMSensorType.swift': 'not used by Trio++',
    'Generic/TransmitterBatteryInfo.swift': 'replaced by Compat/XDripCompat.swift (UI text removed)',
}
# Declarations extracted verbatim from a larger xDrip file: (source, first line, last line, prefix).
EXTRACTED = {
    'UIPolicy/OttaiNewSensorPreparationPolicy.swift': (
        'xDrip/SwiftUIViews/BluetoothPeripherals/BluetoothPeripheralDetailState.swift', 3166, 3174, 'import Foundation\n\n'),
}
SOURCES = {
    'Generic/BluetoothTransmitter.swift': 'xDrip/BluetoothTransmitter/Generic/BluetoothTransmitter.swift',
    'Generic/BluetoothTransmitterDelegate.swift': 'xDrip/BluetoothTransmitter/Generic/BluetoothTransmitterDelegate.swift',
    'Generic/CBManagerState.swift': 'xDrip/Extensions/CBManagerState.swift',
    'Generic/CBPeripheralState.swift': 'xDrip/Extensions/CBPeripheralState.swift',
    'Generic/ConstantsAidex.swift': 'xDrip/Constants/ConstantsAidex.swift',
}


def sha(path):
    return hashlib.sha256(open(path, 'rb').read()).hexdigest()


def source_for(rel):
    if rel in SOURCES:
        return SOURCES[rel]
    if rel.startswith('Generic/'):
        return 'xDrip/BluetoothTransmitter/CGM/Generic/' + rel.split('/', 1)[1]
    return 'xDrip/BluetoothTransmitter/CGM/' + rel


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--update', action='store_true')
    ap.add_argument('--source', help='xdrip-plus checkout at the pinned commit')
    args = ap.parse_args()
    manifest = json.load(open(MANIFEST))
    previous = {f['path']: f for f in manifest['files']}
    current = sorted(os.path.relpath(os.path.join(d, f), VENDOR) for d, _, fs in os.walk(VENDOR) for f in fs)
    errors = []
    files = []
    for rel in current:
        entry = previous.get(rel)
        src = entry['source'] if entry else source_for(rel)
        if rel in EXTRACTED:
            src_file, first, last, prefix = EXTRACTED[rel]
            src = f'{src_file}#L{first}-L{last}'
        if args.source and rel in EXTRACTED:
            lines = open(os.path.join(args.source, src_file), encoding='utf-8').read().split('\n')
            text = prefix + '\n'.join(lines[first - 1:last]) + '\n'
            source_sha = hashlib.sha256(text.encode()).hexdigest()
        elif args.source:
            source_sha = sha(os.path.join(args.source, src))
        elif entry:
            source_sha = entry['sha256']
        else:
            errors.append(f'{rel}: new file without --source'); continue
        if entry and entry['sha256'] != source_sha:
            errors.append(f'{rel}: recorded source hash differs from checkout')
        now = sha(os.path.join(VENDOR, rel))
        item = {'path': rel, 'source': src, 'sha256': source_sha}
        if now != source_sha:
            if rel not in PATCHED:
                errors.append(f'{rel}: differs from source but is not declared as patched')
            item['patched'] = PATCHED.get(rel, '')
            item['currentSha256'] = now
        elif rel in PATCHED:
            errors.append(f'{rel}: declared patched but identical to source')
        files.append(item)
    for rel in REMOVED:
        if rel in current:
            errors.append(f'{rel}: declared removed but present')
    if args.update:
        manifest['files'] = files
        manifest['removed'] = [{'path': k, 'reason': v} for k, v in sorted(REMOVED.items())]
        with open(MANIFEST, 'w') as fh:
            json.dump(manifest, fh, indent=2)
            fh.write('\n')
    else:
        recorded = {f['path']: f for f in manifest['files']}
        for item in files:
            if recorded.get(item['path']) != item:
                errors.append(f"{item['path']}: PROVENANCE.json is out of date")
    if errors:
        print('\n'.join(errors)); sys.exit(1)
    print(f'provenance ok: {len(files)} files, {sum(1 for f in files if "patched" in f)} patched, {len(REMOVED)} removed')


if __name__ == '__main__':
    main()
