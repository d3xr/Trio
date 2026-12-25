// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: host-side watchdog over a driver's own reconnect logic.
// The imported drivers reconnect by themselves; the supervisor only decides when
// the host must recreate the transmitter (driver stuck), reports signal loss and
// bounds the rate of recreation. Pure and clock-injected for tests.
import Foundation

public struct ConnectionSupervisor: Codable, Equatable, Sendable {
    public struct Policy: Codable, Equatable, Sendable {
        /// No reading and no connection event for this long → signal loss.
        public var signalLossAfter: TimeInterval = 10 * 60
        /// First recreate delay; doubles up to `maximumBackoff`.
        public var initialBackoff: TimeInterval = 60
        public var maximumBackoff: TimeInterval = 15 * 60
        /// Recreate only when the driver has been without data at least this long.
        public var recreateAfter: TimeInterval = 20 * 60
        public init() {}
    }

    public enum Action: Equatable, Sendable {
        case none
        case reportSignalLoss(since: Date)
        /// Tear down and recreate the driver from the persisted session.
        case recreateDriver(attempt: Int)
    }

    public var policy: Policy
    public private(set) var lastReadingAt: Date?
    public private(set) var lastConnectedAt: Date?
    public private(set) var lastActivityAt: Date?
    public private(set) var recreateAttempts = 0
    public private(set) var nextRecreateAllowedAt: Date?
    public private(set) var signalLossReportedFor: Date?
    public private(set) var isUserDisconnected = false

    public init(policy: Policy = .init(), now: Date) {
        self.policy = policy
        lastActivityAt = now
    }

    public mutating func noteReading(at date: Date) {
        lastReadingAt = max(lastReadingAt ?? date, date)
        lastActivityAt = date
        recreateAttempts = 0
        nextRecreateAllowedAt = nil
        signalLossReportedFor = nil
    }

    public mutating func noteConnected(at date: Date) {
        lastConnectedAt = date
        lastActivityAt = date
    }

    public mutating func noteUserDisconnect(_ disconnected: Bool, at date: Date) {
        isUserDisconnected = disconnected
        lastActivityAt = date
        recreateAttempts = 0
        nextRecreateAllowedAt = nil
    }

    /// Called periodically (Trio's 1-minute glucose timer and BLE heartbeats).
    public mutating func tick(now: Date) -> Action {
        guard !isUserDisconnected else { return .none }
        let reference = lastReadingAt ?? lastActivityAt ?? now
        let silent = now.timeIntervalSince(reference)
        if silent >= policy.recreateAfter, nextRecreateAllowedAt.map({ now >= $0 }) ?? true {
            recreateAttempts += 1
            let backoff = min(policy.maximumBackoff, policy.initialBackoff * pow(2, Double(recreateAttempts - 1)))
            nextRecreateAllowedAt = now.addingTimeInterval(backoff)
            return .recreateDriver(attempt: recreateAttempts)
        }
        if silent >= policy.signalLossAfter, signalLossReportedFor != reference {
            signalLossReportedFor = reference
            return .reportSignalLoss(since: reference)
        }
        return .none
    }

    public func inSignalLoss(now: Date) -> Bool {
        guard !isUserDisconnected else { return false }
        let reference = lastReadingAt ?? lastActivityAt ?? now
        return now.timeIntervalSince(reference) >= policy.signalLossAfter
    }
}
