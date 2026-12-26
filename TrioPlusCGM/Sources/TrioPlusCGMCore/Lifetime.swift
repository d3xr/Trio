// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: sensor lifetime facts. Keeps four things apart that xDrip+ also keeps apart:
//   1. the manufacturer-rated lifetime,
//   2. the lifetime parameter reported or read back from the sensor or cloud,
//   3. an extension request and its transport progress (requested → sent → ACK → parameter read back),
//   4. the actual effect: whether the sensor kept producing data after its original end.
// A record comes from an explicit user request in the app (Ottai or GS1) or from the Debug
// simulation target; simulation records are marked and dropped outside that target.
// A command answer (ACK) is never shown as a confirmed parameter, and a confirmed
// parameter is never shown as an actual extension: only observed data shows the effect.
import Foundation

public enum LifetimeParameterSource: String, Codable, Sendable {
    /// Manufacturer cloud material (Ottai `activeExpireTime`).
    case cloud
    /// Reported by the sensor itself (AiDex wear days, GS1 profile).
    case sensorReport
    /// Read back from the sensor's lifetime characteristic (Ottai maxActive).
    case sensorReadback
}

public struct LifetimeParameter: Codable, Equatable, Sendable {
    public var value: TimeInterval
    public var source: LifetimeParameterSource
    public var observedAt: Date
    public init(value: TimeInterval, source: LifetimeParameterSource, observedAt: Date) {
        self.value = value; self.source = source; self.observedAt = observedAt
    }
}

public enum LifetimeExtensionKind: String, Codable, Sendable {
    /// Ottai: request a longer total lifetime as part of first activation.
    case activationRequest
    /// Ottai: rewrite the total lifetime of an already active sensor.
    case activeRewrite
    /// GS1: keep publishing calculated readings after the 14-day profile.
    case continuedReading
}

public enum LifetimeExtensionStage: String, Codable, Sendable {
    case requested
    /// Written to the transport.
    case sent
    /// Transport-level write acknowledgement only.
    case acknowledged
    /// A separate read returned exactly the requested value. Says nothing about firmware behaviour.
    case parameterConfirmed
    /// No write needed (already at or above target) — read-only result.
    case alreadySatisfied
    case failed
    /// Interrupted (restart, disconnect) with a possible write in flight; only a read may resolve it.
    case uncertain
}

public enum LifetimeExtensionEffect: String, Codable, Sendable {
    /// The original end has not been reached yet.
    case notYetDue
    /// Past the original end, no evidence either way yet.
    case unknown
    /// Valid data with sample times after the original end were observed.
    case continuedPastOriginalEnd
    /// The sensor reported an ended state at or after the original end.
    case stoppedAtOriginalEnd
}

/// Transport progress reported by a driver for one lifetime transaction.
public enum LifetimeTransportProgress: Equatable, Sendable {
    /// A write with this total lifetime was submitted.
    case sent(target: TimeInterval)
    /// The transport acknowledged the write (ATT write response).
    case acknowledged
    /// A read of the lifetime characteristic returned this value.
    case readBack(TimeInterval)
    /// Ended without a parameter result (timeout, disconnect, busy). After a write this is uncertain.
    case failed(String)
    /// Definitive: the sensor refused the write, or a read-back showed a different value.
    case refused(String)
}

public struct LifetimeExtensionRecord: Codable, Equatable, Sendable {
    public let kind: LifetimeExtensionKind
    /// What the user asked for.
    public let requestedTarget: TimeInterval
    /// What the current write carries (a fallback candidate after an ATT refusal can be lower).
    public private(set) var target: TimeInterval
    public let originalLifetime: TimeInterval
    public private(set) var sessionStart: Date
    public let requestedAt: Date
    /// True only for records created inside the Debug simulation target (LifetimeExperiment).
    public let isSimulation: Bool
    public private(set) var stage: LifetimeExtensionStage
    public private(set) var sentAt: Date?
    public private(set) var acknowledgedAt: Date?
    public private(set) var confirmedAt: Date?
    public private(set) var confirmedValue: TimeInterval?
    public private(set) var detail: String?
    public private(set) var writes = 0
    private var stoppedAt: Date?
    private var lastSampleAfterEnd: Date?

    public init(kind: LifetimeExtensionKind, target: TimeInterval, originalLifetime: TimeInterval,
                sessionStart: Date, requestedAt: Date, isSimulation: Bool) {
        self.kind = kind; requestedTarget = target; self.target = target; self.originalLifetime = originalLifetime
        self.sessionStart = sessionStart; self.requestedAt = requestedAt; self.isSimulation = isSimulation
        stage = .requested
    }

    public var originalEnd: Date { sessionStart.addingTimeInterval(originalLifetime) }

    /// Activation requests are recorded before the sensor reports its start.
    public mutating func adoptSessionStart(_ start: Date) {
        if kind == .activationRequest, stoppedAt == nil, lastSampleAfterEnd == nil { sessionStart = start }
    }
    public var isOpen: Bool { [.requested, .sent, .acknowledged, .uncertain].contains(stage) }

    public mutating func markSent(at date: Date, target newTarget: TimeInterval? = nil) {
        // Activation retries the next candidate after an ATT refusal inside the same request.
        let fallback = kind == .activationRequest && stage == .sent && newTarget != nil && newTarget != target
        guard stage == .requested || stage == .uncertain || fallback else { return }
        if let newTarget { target = newTarget }
        stage = .sent; sentAt = date; writes += 1
    }

    public mutating func apply(_ progress: LifetimeTransportProgress, at date: Date) {
        switch progress {
        case let .sent(target): markSent(at: date, target: target)
        case .acknowledged: acknowledge(at: date)
        case let .readBack(value): readBack(value, at: date)
        case let .failed(message):
            if stage == .sent || stage == .acknowledged { stage = .uncertain; detail = message } else { fail(at: date, detail: message) }
        case let .refused(message): fail(at: date, detail: message)
        }
    }

    public mutating func acknowledge(at date: Date) {
        guard stage == .sent else { return }
        stage = .acknowledged; acknowledgedAt = date
    }

    /// A read-back. Only an exact match after a write confirms the parameter.
    public mutating func readBack(_ value: TimeInterval, at date: Date) {
        switch stage {
        case .requested where value >= target:
            stage = .alreadySatisfied; confirmedValue = value; confirmedAt = date
        case .acknowledged, .uncertain, .sent:
            if abs(value - target) < 1 {
                stage = .parameterConfirmed; confirmedValue = value; confirmedAt = date
            } else {
                fail(at: date, detail: "Read-back \(Int(value / 86400)) d differs from the requested \(Int(target / 86400)) d")
            }
        default: break
        }
    }

    public mutating func fail(at date: Date, detail: String) {
        guard isOpen else { return }
        stage = .failed; self.detail = detail; confirmedAt = date
    }

    public mutating func markUncertainAfterRestart() {
        if stage == .sent || stage == .acknowledged { stage = .uncertain }
    }

    /// GS1: the continued-reading consent is local; nothing is sent to the sensor.
    public private(set) var localConsentAt: Date?
    public mutating func markLocalConsent(at date: Date) {
        guard kind == .continuedReading, stage == .requested else { return }
        localConsentAt = date
    }

    /// A request the driver never started fails; a write without a result becomes uncertain.
    /// Returns true when the stage changed.
    public mutating func resolveStale(at now: Date, driverStatus: String?,
                                      startTimeout: TimeInterval = 30, resultTimeout: TimeInterval = 120) -> Bool {
        switch stage {
        case .requested where now.timeIntervalSince(requestedAt) > startTimeout:
            fail(at: now, detail: driverStatus ?? "The driver did not start the request")
            return true
        case .sent, .acknowledged:
            guard let last = acknowledgedAt ?? sentAt, now.timeIntervalSince(last) > resultTimeout else { return false }
            stage = .uncertain
            return true
        default:
            return false
        }
    }

    /// Feed every valid sample time and every ended report; the effect is derived, never assumed.
    public mutating func observeSample(at sampleDate: Date) {
        if sampleDate > originalEnd { lastSampleAfterEnd = max(lastSampleAfterEnd ?? sampleDate, sampleDate) }
    }

    public mutating func observeEnded(at date: Date) {
        if stoppedAt == nil { stoppedAt = date }
    }

    /// Derived only from observed data, independent of the request stage: a confirmed parameter
    /// does not prove a longer life, and an unconfirmed one does not disprove it.
    public func effect(at now: Date) -> LifetimeExtensionEffect {
        if lastSampleAfterEnd != nil { return .continuedPastOriginalEnd }
        if let stoppedAt, stoppedAt >= originalEnd.addingTimeInterval(-300) { return .stoppedAtOriginalEnd }
        return now < originalEnd ? .notYetDue : .unknown
    }
}

public struct LifetimeState: Codable, Equatable, Sendable {
    public var parameter: LifetimeParameter?
    public private(set) var extensionRecord: LifetimeExtensionRecord?
    /// Earlier, closed records of this sensor session, oldest first.
    public private(set) var history: [LifetimeExtensionRecord] = []
    public static let historyLimit = 20

    public init(parameter: LifetimeParameter? = nil, extensionRecord: LifetimeExtensionRecord? = nil) {
        self.parameter = parameter; self.extensionRecord = extensionRecord
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        parameter = try c.decodeIfPresent(LifetimeParameter.self, forKey: .parameter)
        extensionRecord = try c.decodeIfPresent(LifetimeExtensionRecord.self, forKey: .extensionRecord)
        history = try c.decodeIfPresent([LifetimeExtensionRecord].self, forKey: .history) ?? []
    }

    /// Starts a new record; the previous one is kept in the history.
    public mutating func begin(_ record: LifetimeExtensionRecord) {
        if let current = extensionRecord, current != record {
            history.append(current)
            if history.count > Self.historyLimit { history.removeFirst(history.count - Self.historyLimit) }
        }
        extensionRecord = record
    }

    /// Updates the current record in place.
    public mutating func update(_ change: (inout LifetimeExtensionRecord) -> Void) {
        guard var record = extensionRecord else { return }
        change(&record)
        extensionRecord = record
    }

    /// Outside an experiment, simulation records must not survive a restore, a cache or a source switch.
    public func strippingSimulation() -> LifetimeState {
        var copy = self
        if copy.extensionRecord?.isSimulation == true { copy.extensionRecord = nil }
        copy.history.removeAll { $0.isSimulation }
        return copy
    }

    public mutating func markUncertainAfterRestart() { extensionRecord?.markUncertainAfterRestart() }
}

// MARK: - Presentation

/// Rows shown in the CGM settings screen; computed here so they can be tested without UIKit.
public struct LifetimePresentation: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let id: String
        public let title: String
        public let value: String
        public init(id: String, title: String, value: String) { self.id = id; self.title = title; self.value = value }
    }
    public let rows: [Row]
    /// The model offers a lifetime request in the app (Ottai). Whether it can be sent now
    /// depends on the live sensor state; the source controller decides that.
    public let extensionActionAvailable: Bool

    public static func make(session: SensorSession, lifetime: LifetimeState?, now: Date,
                            timeZone: TimeZone = .current) -> LifetimePresentation {
        let model = session.model
        let rated = model.capabilities.ratedLifetime
        var rows: [Row] = []
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "d MMM yyyy, HH:mm"
        rows.append(Row(id: "rated", title: "Manufacturer lifetime", value: days(model == .aidex ? session.lifetime : rated)))
        if model != .aidex, session.lifetime != rated {
            rows.append(Row(id: "effective", title: "Session lifetime", value: days(session.lifetime)))
        }
        if let start = session.sensorStart {
            rows.append(Row(id: "start", title: "Sensor start", value: formatter.string(from: start) + (session.sensorStartConfirmed ? "" : " (not confirmed)")))
            let end = start.addingTimeInterval(session.lifetime)
            rows.append(Row(id: "end", title: "Ends", value: formatter.string(from: end)))
            let remaining = end.timeIntervalSince(now)
            rows.append(Row(id: "remaining", title: "Remaining", value: remaining > 0 ? remainingText(remaining) : "expired"))
        }
        if let parameter = lifetime?.parameter {
            let source: String
            switch parameter.source {
            case .cloud: source = "manufacturer cloud"
            case .sensorReport: source = "reported by sensor"
            case .sensorReadback: source = "read from sensor"
            }
            let value = "\(days(parameter.value)), \(source)"
            rows.append(Row(id: "parameter", title: "Lifetime parameter", value: value))
        }
        rows.append(Row(id: "extension", title: "Extension", value: extensionText(model: model)))
        if let record = lifetime?.extensionRecord {
            if record.isSimulation {
                rows.append(Row(id: "simulation", title: "SIMULATION (not a physical sensor)", value: simulationText(record, now: now)))
            } else {
                rows.append(Row(id: "request", title: requestTitle(record.kind), value: stageText(record)))
                rows.append(Row(id: "effect", title: "Data after the original end", value: effectText(record, now: now)))
            }
        }
        let previous = (lifetime?.history ?? []).filter { !$0.isSimulation }
        if let last = previous.last {
            rows.append(Row(id: "history", title: "Earlier requests", value: "\(previous.count); last: \(stageText(last))"))
        }
        return LifetimePresentation(rows: rows, extensionActionAvailable: model.capabilities.lifetimeExtension.isOffered)
    }

    static func requestTitle(_ kind: LifetimeExtensionKind) -> String {
        switch kind {
        case .activationRequest: return "Lifetime requested at activation"
        case .activeRewrite: return "30 days total request"
        case .continuedReading: return "Continued reading"
        }
    }

    /// Transport and parameter stages only; never the actual effect.
    static func stageText(_ r: LifetimeExtensionRecord) -> String {
        switch r.stage {
        case .requested: return r.kind == .continuedReading ? "local consent on, nothing sent to the sensor" : "requested, not sent yet"
        case .sent: return "write sent, no answer yet"
        case .acknowledged: return "write acknowledged by Bluetooth, parameter not read back yet"
        case .parameterConfirmed:
            let value = r.confirmedValue.map(days) ?? "?"
            return r.confirmedValue.map { abs($0 - r.requestedTarget) < 1 } ?? true
                ? "parameter read back from the sensor: \(value)" : "parameter read back: \(value) (requested \(days(r.requestedTarget)))"
        case .alreadySatisfied: return "parameter already at or above the target, nothing written"
        case .failed: return "failed: \(r.detail ?? "")"
        case .uncertain: return "unknown (interrupted); nothing is written again automatically, the result can be read"
        }
    }

    static func effectText(_ r: LifetimeExtensionRecord, now: Date) -> String {
        switch r.effect(at: now) {
        case .notYetDue: return "original end not reached yet"
        case .unknown: return "not observed"
        case .continuedPastOriginalEnd: return "valid readings received after the original end"
        case .stoppedAtOriginalEnd: return "the sensor stopped at the original end"
        }
    }

    static func days(_ t: TimeInterval) -> String {
        let d = t / 86400
        return d == d.rounded() ? "\(Int(d)) d" : String(format: "%.1f d", d)
    }

    static func remainingText(_ t: TimeInterval) -> String {
        let total = Int(t / 60)
        let d = total / 1440, h = (total % 1440) / 60, m = total % 60
        if d > 0 { return "\(d) d \(h) h" }
        if h > 0 { return "\(h) h \(m) min" }
        return "\(m) min"
    }

    static func extensionText(model: TrioPlusSensorModel) -> String {
        switch model.capabilities.lifetimeExtension {
        case let .hardwareVerified(note): return "Verified: \(note)"
        case let .unverified(note): return note
        case let .notSupported(note): return note
        case let .withheld(note): return note
        }
    }

    static func simulationText(_ r: LifetimeExtensionRecord, now: Date) -> String {
        let stage: String
        switch r.stage {
        case .requested: stage = r.kind == .continuedReading ? "local consent on, nothing sent to the sensor" : "requested"
        case .sent: stage = "write sent"
        case .acknowledged: stage = "write acknowledged (ATT), parameter not yet read back"
        case .parameterConfirmed:
            let value = r.confirmedValue.map(days) ?? "?"
            stage = r.confirmedValue.map { abs($0 - r.requestedTarget) < 1 } ?? true
                ? "parameter read back: \(value)" : "parameter read back: \(value) (requested \(days(r.requestedTarget)))"
        case .alreadySatisfied: stage = "parameter already at or above the target, nothing written"
        case .failed: stage = "failed: \(r.detail ?? "")"
        case .uncertain: stage = "unknown (interrupted); only a read-only check may resolve it"
        }
        let effect: String
        switch r.effect(at: now) {
        case .notYetDue: effect = "original end not reached yet"
        case .unknown: effect = "actual extension not observed"
        case .continuedPastOriginalEnd: effect = "simulated data continued after the original end"
        case .stoppedAtOriginalEnd: effect = "simulated sensor stopped at the original end"
        }
        return "\(stage); \(effect)"
    }
}
