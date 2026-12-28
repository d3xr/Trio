// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
/// Capabilities of the integrated drivers. Consent and connection checks are per operation.
public enum TrioPlusDriverPolicy {
    public static let allowsOttaiLifetimeRequest = true
    public static let allowsGS1ExtendedReading = true
    public static var allowsManufacturerCloudUpload: Bool { OttaiRegistry.loadCloudUploadEnabled() }
    public static let allowsAidexReset = true
}

/// Isolates synthetic transport fixtures from persisted app records.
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
