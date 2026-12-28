// SPDX-License-Identifier: AGPL-3.0-or-later
// Empty iOS Simulator app that hosts the TrioPlusCGM package tests. It exists only so the
// tests run inside a process whose Info.plist declares Bluetooth use: the drivers create
// CoreBluetooth managers, and iOS terminates a process that does so without the key.
// The simulator has no Bluetooth radio; no sensor, cloud or pump is contacted.
import SwiftUI

@main
struct TrioPlusCGMTestHostApp: App {
    var body: some Scene { WindowGroup { Text("TrioPlusCGM test host") } }
}
