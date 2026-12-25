#!/usr/bin/env python3
"""Typecheck Adapter/TrioPlusCGMManager.swift against the real LoopKit declarations on Linux.

LoopKit itself needs HealthKit/CoreData/UIKit, so this compiles only the LoopKit files that
declare the CGMManager contract, unchanged except for two HealthKit/Core Data bridging
extensions that are cut off at a fixed marker. HealthKit (HKDevice only), UIKit and LoopKitUI
are empty or minimal stand-ins. The SwiftUI file (TrioPlusCGMManager+UI.swift) is NOT checked.
A deliberately broken copy must fail, so a silently passing setup is detected.

Usage: python3 -I scripts/adapter_typecheck.py --loopkit <LoopKit checkout at 15324ca> [--swiftc PATH]
Needs a prior `swift build` of this package (uses .build/debug/Modules).
"""
import argparse, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = ['Alert.swift', 'AnyCodableEquatable.swift', 'LoopQuantity.swift', 'LoopUnit.swift', 'Pluggable.swift',
         'Extensions/TimeInterval.swift', 'Service/StatefulPluggable.swift',
         'DeviceManager/DeviceManager.swift', 'DeviceManager/CGMManager.swift', 'DeviceManager/CodableDevice.swift',
         'DeviceManager/DeviceLog/DeviceLogEntryType.swift',
         'GlucoseKit/GlucoseTrend.swift', 'GlucoseKit/GlucoseRangeCategory.swift', 'GlucoseKit/PersistedCgmEvent.swift',
         'GlucoseKit/GlucoseCondition.swift', 'GlucoseKit/GlucoseDisplayable.swift', 'GlucoseKit/NewGlucoseSample.swift']
CUT = {'NewGlucoseSample.swift': 'extension NewGlucoseSample {\n    public var quantitySample',
       'PersistedCgmEvent.swift': 'extension PersistedCgmEvent {\n    init?(managedObject'}
HEALTHKIT = '''@_exported import Foundation
open class HKDevice: NSObject, @unchecked Sendable {
    public let name: String?, manufacturer: String?, model: String?, hardwareVersion: String?
    public let firmwareVersion: String?, softwareVersion: String?, localIdentifier: String?, udiDeviceIdentifier: String?
    public init(name: String?, manufacturer: String?, model: String?, hardwareVersion: String?, firmwareVersion: String?,
                softwareVersion: String?, localIdentifier: String?, udiDeviceIdentifier: String?) {
        self.name = name; self.manufacturer = manufacturer; self.model = model; self.hardwareVersion = hardwareVersion
        self.firmwareVersion = firmwareVersion; self.softwareVersion = softwareVersion; self.localIdentifier = localIdentifier
        self.udiDeviceIdentifier = udiDeviceIdentifier
    }
}
'''
LOCALIZED = 'import Foundation\nfunc LocalizedString(_ key: String, tableName: String? = nil, value: String? = nil, comment: String) -> String { value ?? key }\n'


def run(cmd):
    return subprocess.run(cmd, capture_output=True, text=True)


def main():
    p = argparse.ArgumentParser()
    p.add_argument('--loopkit', required=True, type=Path)
    p.add_argument('--swiftc', default='swiftc')
    a = p.parse_args()
    modules = ROOT / '.build/debug/Modules'
    if not (modules / 'XDripDrivers.swiftmodule').exists():
        sys.exit('run `swift build` first')
    with tempfile.TemporaryDirectory() as tmp:
        tmp = Path(tmp); lk = tmp / 'LoopKit'; lk.mkdir()
        for f in FILES:
            text = (a.loopkit / 'LoopKit' / f).read_text()
            name = Path(f).name
            if name in CUT:
                assert text.count(CUT[name]) == 1, f
                text = text[:text.index(CUT[name])]
            (lk / name).write_text(text)
        (lk / 'LinuxStubs.swift').write_text(LOCALIZED)
        (tmp / 'HealthKit.swift').write_text(HEALTHKIT)
        for m in ['UserNotifications', 'UIKit', 'LoopKitUI']:
            (tmp / f'{m}.swift').write_text('@_exported import Foundation\n')
        for m in ['HealthKit', 'UserNotifications', 'UIKit', 'LoopKitUI']:
            r = run([a.swiftc, '-parse-as-library', '-emit-module', '-module-name', m, str(tmp / f'{m}.swift'), '-o', str(tmp / f'{m}.swiftmodule')])
            if r.returncode: sys.exit(r.stderr)
        r = run([a.swiftc, '-parse-as-library', '-emit-module', '-module-name', 'LoopKit', '-I', str(tmp),
                 *map(str, sorted(lk.glob('*.swift'))), '-o', str(tmp / 'LoopKit.swiftmodule')])
        if r.returncode: sys.exit('LoopKit subset failed to build:\n' + r.stderr)
        source = ROOT / 'Adapter/TrioPlusCGMManager.swift'
        check = [a.swiftc, '-typecheck', '-parse-as-library', '-I', str(tmp), '-I', str(modules)]
        r = run(check + [str(source)])
        if r.returncode: sys.exit('adapter typecheck FAILED:\n' + r.stderr)
        broken = tmp / 'Broken.swift'
        broken.write_text(source.read_text().replace('public func fetchNewDataIfNeeded', 'public func fetchNewDataIfNeededBroken', 1))
        if run(check + [str(broken)]).returncode == 0:
            sys.exit('negative control passed: the check is not effective')
        print(f'adapter typecheck ok: {source.relative_to(ROOT)} against LoopKit {len(FILES)} files '
              '(UI file not checked; negative control rejected)')


if __name__ == '__main__':
    main()
