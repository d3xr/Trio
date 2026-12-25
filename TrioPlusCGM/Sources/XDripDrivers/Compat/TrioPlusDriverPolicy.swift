// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
// Trio++ policy applied on top of the imported xDrip+ drivers.
//
// The xDrip+ lifetime features (Ottai: request 30 days at activation and rewrite the
// lifetime of an active sensor; GS1: keep publishing after the 14-day factory period)
// override a factory limit and are unconfirmed on hardware. Trio++ keeps their code
// intact and runs it only inside `LifetimeExperiment`, which can be opened exclusively
// from a test target, in a Debug build, on Linux or the iOS Simulator (no radio).
// On a physical iPhone and in every Release build it is closed at compile time.
public enum TrioPlusDriverPolicy {
    /// True only while a simulation-only lifetime experiment is open.
    public static var allowsLifetimeOverride: Bool { LifetimeExperiment.isOpen }
    /// Ottai/Syai: xDrip+ can upload accepted readings to the manufacturer cloud.
    /// Trio++ keeps glucose on the phone.
    public static let allowsManufacturerCloudUpload = false
    /// AiDex: CLEAR_STORAGE (0xF3) and DELETE_BOND (0xF2) sensor commands are not offered.
    public static let allowsDestructiveSensorCommands = false

    static let lifetimeOverrideRefusal = "Trio++ does not change the sensor lifetime set by the manufacturer."
}

/// Gate for the experimental lifetime paths of the imported drivers.
///
/// - Opening requires `@testable import XDripDrivers` (the function is internal), which
///   only compiles against a Debug build with testing enabled.
/// - On an iOS device the gate cannot open at all (compile-time), so no experimental
///   write can reach a real sensor. The iOS Simulator has no Bluetooth radio.
/// - While open, every driver write must go through a simulated transport: the
///   Ottai transmitter refuses experimental writes unless its test transport seam is set.
public enum LifetimeExperiment {
    public enum Transport: String, Sendable {
        /// Owner's xDrip+ test seams (`lifetimeTestWrite` …) or the Linux GATT simulation.
        case simulated
    }

    fileprivate static let lock = NSLock()
    nonisolated(unsafe) private static var openCount = 0

    /// Compile-time: can this build ever run an experiment?
    public static var isPossibleInThisBuild: Bool {
        #if DEBUG && (os(Linux) || targetEnvironment(simulator))
        return true
        #else
        return false
        #endif
    }

    public static var isOpen: Bool {
        guard isPossibleInThisBuild else { return false }
        lock.lock(); defer { lock.unlock() }
        return openCount > 0
    }

    /// Opens the experiment until `close()`. Internal on purpose: only `@testable` test targets reach it.
    static func open(transport: Transport) -> Session {
        precondition(isPossibleInThisBuild, "Lifetime experiments exist only in Debug simulation builds")
        precondition(transport == .simulated)
        lock.lock(); openCount += 1; lock.unlock()
        return Session()
    }

    final class Session {
        private var closed = false
        fileprivate init() {}
        func close() {
            guard !closed else { return }
            closed = true
            LifetimeExperiment.lock.lock(); LifetimeExperiment.openCount -= 1; LifetimeExperiment.lock.unlock()
        }
        deinit { close() }
    }

    /// Whether a transmitter's writes are simulated: Linux GATT simulation, or the
    /// owner's Debug transport seam. A real CoreBluetooth peripheral never qualifies.
    static func transportIsSimulated(testSeamInstalled: Bool) -> Bool {
        #if os(Linux)
        return true
        #elseif DEBUG && targetEnvironment(simulator)
        return testSeamInstalled
        #else
        return false
        #endif
    }
}
