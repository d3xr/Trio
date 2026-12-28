#!/usr/bin/env python3
"""Typecheck Adapter/TrioPlusCGMManager.swift against the real LoopKit declarations on Linux.

LoopKit itself needs HealthKit/CoreData/UIKit, so this compiles only the LoopKit files that
declare the CGMManager contract, unchanged except for two HealthKit/Core Data bridging
extensions that are cut off at a fixed marker. HealthKit (HKDevice only) is a minimal stand-in.

Second step: the SwiftUI file (TrioPlusCGMManager+UI.swift) together with the manager, against
the real LoopKitUI contract files (CGMManagerUI, CompletionNotifying, SetupUIResult, ...) and
stand-ins for SwiftUI/Combine/UIKit in scripts/typecheck-stubs. The stand-ins reproduce SwiftUI's
generic shapes (View/body, ViewBuilder, Binding, ObservedObject), not its full API: a pass means
the file is consistent with Trio++/LoopKit types and the listed SwiftUI calls; only Xcode proves
the real SwiftUI API. Each step has a deliberately broken copy that must fail.

Usage: python3 -I scripts/adapter_typecheck.py --loopkit <LoopKit checkout at 15324ca> [--swiftc PATH]
Needs a prior `swift build` of this package (uses .build/debug/Modules).
"""
import argparse, shutil, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = ['Alert.swift', 'AnyCodableEquatable.swift', 'LoopQuantity.swift', 'LoopUnit.swift', 'Pluggable.swift',
         'Extensions/TimeInterval.swift', 'Service/StatefulPluggable.swift',
         'DeviceManager/DeviceManager.swift', 'DeviceManager/CGMManager.swift', 'DeviceManager/CodableDevice.swift',
         'DeviceManager/DeviceLog/DeviceLogEntryType.swift', 'DeviceManager/DeviceLifecycleProgress.swift', 'DeviceManager/DeviceStatusHighlight.swift',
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
UI_FILES = ['CGMManagerUI.swift', 'CompletionNotifying.swift', 'SetupUIResult.swift', 'DeviceManagerUI.swift',
            'DeviceStatusBadge.swift', 'DisplayGlucoseUnitObserver.swift']
LOOPKITUI_STUBS = '''import Foundation\nimport Combine\nimport LoopKit\npublic struct LoopUIColorPalette {}\npublic class DisplayGlucosePreference: ObservableObject { public init() {} }\n'''
LOOPKIT_UI_STUBS = 'import Foundation\npublic protocol BluetoothProvider: AnyObject {}\npublic protocol GlucoseSampleValue {}\n'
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
        stubs = ROOT / 'scripts/typecheck-stubs'
        (tmp / 'UserNotifications.swift').write_text('@_exported import Foundation\n')
        for m in ['Combine', 'UIKit', 'SwiftUI']:
            shutil.copy(stubs / f'{m}.swift', tmp / f'{m}.swift')
        for m in ['HealthKit', 'UserNotifications', 'Combine', 'UIKit', 'SwiftUI']:
            r = run([a.swiftc, '-parse-as-library', '-emit-module', '-module-name', m, '-I', str(tmp), '-I', str(modules), str(tmp / f'{m}.swift'), '-o', str(tmp / f'{m}.swiftmodule')])
            if r.returncode: sys.exit(f'{m} stand-in failed:\n' + r.stderr)
        (lk / 'UIStubs.swift').write_text(LOOPKIT_UI_STUBS)
        r = run([a.swiftc, '-parse-as-library', '-emit-module', '-module-name', 'LoopKit', '-I', str(tmp), '-I', str(modules),
                 *map(str, sorted(lk.glob('*.swift'))), '-o', str(tmp / 'LoopKit.swiftmodule')])
        if r.returncode: sys.exit('LoopKit subset failed to build:\n' + r.stderr)
        lkui = tmp / 'LoopKitUI'; lkui.mkdir()
        for f in UI_FILES:
            shutil.copy(a.loopkit / 'LoopKitUI' / f, lkui / f)
        (lkui / 'Stubs.swift').write_text(LOOPKITUI_STUBS)
        r = run([a.swiftc, '-parse-as-library', '-emit-module', '-module-name', 'LoopKitUI', '-I', str(tmp), '-I', str(modules),
                 *map(str, sorted(lkui.glob('*.swift'))), '-o', str(tmp / 'LoopKitUI.swiftmodule')])
        if r.returncode: sys.exit('LoopKitUI contract files failed to build:\n' + r.stderr)
        source = ROOT / 'Adapter/TrioPlusCGMManager.swift'
        ui = ROOT / 'Adapter/TrioPlusCGMManager+UI.swift'
        check = [a.swiftc, '-typecheck', '-parse-as-library', '-swift-version', '5', '-I', str(tmp), '-I', str(modules)]
        r = run(check + [str(source)])
        if r.returncode: sys.exit('adapter typecheck FAILED:\n' + r.stderr)
        broken = tmp / 'Broken.swift'
        broken.write_text(source.read_text().replace('public func fetchNewDataIfNeeded', 'public func fetchNewDataIfNeededBroken', 1))
        if run(check + [str(broken)]).returncode == 0:
            sys.exit('negative control passed: the check is not effective')
        r = run(check + [str(source), str(ui)])
        if r.returncode: sys.exit('adapter UI typecheck FAILED:\n' + r.stderr)
        broken_ui = tmp / 'BrokenUI.swift'
        broken_ui.write_text(ui.read_text().replace('model.controller.requestLifetimeExtension()', 'model.controller.requestLifetimeExtensionBroken()', 1))
        if run(check + [str(source), str(broken_ui)]).returncode == 0:
            sys.exit('UI negative control passed: the UI check is not effective')
        print(f'adapter typecheck ok: {source.relative_to(ROOT)} against LoopKit {len(FILES)} files; '
              f'{ui.relative_to(ROOT)} against LoopKitUI {len(UI_FILES)} files and SwiftUI stand-ins '
              '(both negative controls rejected)')


if __name__ == '__main__':
    main()
