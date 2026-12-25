// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
// Trio++ policy applied on top of the imported xDrip+ drivers, per model, for the
// single Trio++ app. Sensor-management functions of the owner's xDrip+ be10b6a are
// kept as in xDrip+ unless their effect would change which readings reach Trio, or
// would restart a sensor's manufacturer lifetime. Reading admission (ReadingGate:
// warm-up, manufacturer lifetime, ordering, plausibility) is not affected by any of them.
public enum TrioPlusDriverPolicy {
    /// Ottai: xDrip+'s lifetime requests, unchanged: activation asks for up to 30 days total
    /// (lower candidates after a sensor refusal), and "Request 30 days total" on an active sensor
    /// with a durable intent, ACK and read-back. The sensor firmware accepts or refuses.
    /// Readings after the manufacturer lifetime still do not reach Trio.
    public static let allowsOttaiLifetimeRequest = true
    /// GS1: xDrip+'s "Extend sensor session (testing)" only lets readings after 14 days into
    /// the main graph and Trio, i.e. it changes reading admission. Not offered in the app;
    /// available only inside a Debug `LifetimeExperiment`.
    public static var allowsGS1ExtendedReading: Bool { LifetimeExperiment.isOpen }
    /// Ottai/Syai: xDrip+ can upload accepted readings to the manufacturer cloud.
    /// Trio++ keeps glucose on the phone.
    public static let allowsManufacturerCloudUpload = false
    /// AiDex "Reset Sensor": CLEAR_STORAGE (0xF3), then SET_NEW_SENSOR (0x20) with the current
    /// time. On a worn sensor this starts a new session and a new factory lifetime, so it is
    /// not offered. "Unpair Sensor" (DELETE_BOND 0xF2) is offered as in xDrip+.
    public static let allowsAidexReset = false

    static let gs1ExtendedReadingRefusal = "Trio++ stops GS1 readings at the 14-day manufacturer lifetime."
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
