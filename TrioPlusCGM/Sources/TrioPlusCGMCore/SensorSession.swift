// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: sensor session state that keeps a request, the sensor's
// acknowledgement and the observed sensor state strictly apart.
import Foundation

/// A user-initiated operation on a sensor (activation, stop/disconnect).
public enum SensorCommandKind: String, Codable, Sendable {
    case activate
    case disconnect
}

/// Lifecycle of one command. Only `.confirmed` means the sensor state was read back.
public enum SensorCommandPhase: String, Codable, Sendable {
    /// The user asked for it; nothing has been sent yet.
    case requested
    /// Written to the sensor and acknowledged at the transport level only.
    case acknowledged
    /// A later, independent status read shows the requested state.
    case confirmed
    /// The driver refused or the sensor rejected it.
    case failed
    /// It may or may not have taken effect (lost reply, restart); only a status read may resolve it.
    case uncertain
}

public struct SensorCommandRecord: Codable, Equatable, Sendable {
    public let kind: SensorCommandKind
    public private(set) var phase: SensorCommandPhase
    public let requestedAt: Date
    public private(set) var acknowledgedAt: Date?
    public private(set) var resolvedAt: Date?
    public private(set) var detail: String?

    public init(kind: SensorCommandKind, requestedAt: Date) {
        self.kind = kind
        phase = .requested
        self.requestedAt = requestedAt
    }

    public var isOpen: Bool { phase == .requested || phase == .acknowledged || phase == .uncertain }

    /// Transport-level ACK. Never upgrades a confirmed or failed record.
    public mutating func acknowledge(at date: Date) {
        guard phase == .requested || phase == .uncertain else { return }
        phase = .acknowledged
        acknowledgedAt = date
    }

    public mutating func confirm(at date: Date, detail: String? = nil) {
        guard isOpen else { return }
        phase = .confirmed
        resolvedAt = date
        self.detail = detail
    }

    public mutating func fail(at date: Date, detail: String) {
        guard isOpen else { return }
        phase = .failed
        resolvedAt = date
        self.detail = detail
    }

    /// After an app restart an open command cannot be assumed to have completed or not.
    public mutating func markUncertainAfterRestart() {
        if phase == .requested || phase == .acknowledged { phase = .uncertain }
    }
}

/// What the driver has actually observed about the sensor.
public enum ObservedSensorState: String, Codable, Sendable {
    case unknown
    /// Sensor responds but reports that it was never started.
    case notActivated
    case warmingUp
    case active
    case expired
    /// Sensor reports a terminal state (ended, failed, replaced).
    case ended
}

public enum SensorConnectionState: String, Codable, Sendable {
    case idle, scanning, connecting, connected, disconnected, bluetoothUnavailable
}

/// Persistent session record for one physical sensor.
public struct SensorSession: Codable, Equatable, Sendable {
    public let model: TrioPlusSensorModel
    /// Sensor identity entered by the user (Ottai MAC/cloud ID, GS1 code, AiDex serial).
    public let sensorIdentifier: String
    public var bluetoothIdentifier: UUID?
    /// Start reported/corroborated by the sensor, never the time the user pressed a button.
    public var sensorStart: Date?
    public var sensorStartConfirmed: Bool
    /// Lifetime reported by the sensor or manufacturer; nil when unknown.
    public var reportedLifetime: TimeInterval?
    public var reportedWarmup: TimeInterval?
    public var observedState: ObservedSensorState
    public var observedAt: Date?
    public var lastCommand: SensorCommandRecord?
    public var firmware: String?

    public init(model: TrioPlusSensorModel, sensorIdentifier: String) {
        self.model = model
        self.sensorIdentifier = sensorIdentifier
        sensorStartConfirmed = false
        observedState = .unknown
    }

    public var lifetime: TimeInterval {
        guard let reportedLifetime, reportedLifetime.isFinite, reportedLifetime > 0 else {
            return model.capabilities.ratedLifetime
        }
        return model.family == .ottai ? min(reportedLifetime, 30 * 86400) : reportedLifetime
    }
    public var warmup: TimeInterval { max(reportedWarmup ?? 0, model.capabilities.warmup) }

    public var expiresAt: Date? { sensorStart.map { $0.addingTimeInterval(lifetime) } }
    public var warmupEndsAt: Date? { sensorStart.map { $0.addingTimeInterval(warmup) } }

    /// Derived lifecycle for display. Uses only observed facts.
    public func lifecycle(at now: Date) -> SensorLifecycle {
        switch observedState {
        case .ended: return .ended
        case .notActivated:
            if let command = lastCommand, command.kind == .activate, command.isOpen { return .activationPending(command.phase) }
            return .needsActivation
        case .expired: return .expired
        case .unknown, .warmingUp, .active:
            guard let start = sensorStart else {
                if let command = lastCommand, command.kind == .activate, command.isOpen { return .activationPending(command.phase) }
                return .unknown
            }
            if now < start.addingTimeInterval(warmup) {
                return .warmup(progress: min(1, max(0, now.timeIntervalSince(start) / warmup)), endsAt: start.addingTimeInterval(warmup))
            }
            let end = start.addingTimeInterval(lifetime)
            if now >= end { return .expired }
            return .active(progress: min(1, now.timeIntervalSince(start) / lifetime), expiresAt: end)
        }
    }

    public mutating func restoreAfterRelaunch() {
        lastCommand?.markUncertainAfterRestart()
    }
}

public enum SensorLifecycle: Equatable, Sendable {
    case unknown
    case needsActivation
    case activationPending(SensorCommandPhase)
    case warmup(progress: Double, endsAt: Date)
    case active(progress: Double, expiresAt: Date)
    case expired
    case ended

    public var allowsGlucose: Bool {
        if case .active = self { return true }
        return false
    }
}
