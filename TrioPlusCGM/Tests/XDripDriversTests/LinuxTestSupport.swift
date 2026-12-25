// SPDX-License-Identifier: AGPL-3.0-or-later
// Lets the owner's xDrip+ tests compile on Linux, where UIKit is absent.
import Foundation

#if os(Linux)
import CoreBluetooth
enum CBSimulationSupport {
    static func reset() { CBSimulation.shared.reset() }
    static func operations() -> [String] { CBSimulation.shared.operations }
}
#else
/// On Apple platforms tests never create a real Bluetooth session.
enum CBSimulationSupport {
    static func reset() {}
    static func operations() -> [String] { [] }
}
#endif

#if !canImport(UIKit)
enum UIApplication {
    static let didEnterBackgroundNotification = Notification.Name("UIApplicationDidEnterBackgroundNotification")
    static let willEnterForegroundNotification = Notification.Name("UIApplicationWillEnterForegroundNotification")
}
#endif
