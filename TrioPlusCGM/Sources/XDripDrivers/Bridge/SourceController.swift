// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: everything a Trio CGM manager needs, without LoopKit. Combines the
// driver bridge with the core session, reading gate, connection supervisor and a
// local diagnostics log. The LoopKit manager in Adapter/ is a thin wrapper, so this
// whole path can be exercised on Linux against simulated peripherals.
import Foundation
import TrioPlusCGMCore

public struct SourceState: Codable, Equatable, Sendable {
    public var session: SensorSession
    public var identity: SensorIdentity
    public var lastDeliveredDate: Date?
    public var latest: LatestReading?
    public var batteryPercent: Int?
    public var connection: SensorConnectionState = .idle
    public var userDisconnected = false
    public var gs1StartAuthorized = false
    public var lastGap: Date?
    public var counters = Counters()
    /// Lifetime parameter and the last lifetime request record. Optional for older saved states.
    public var lifetime: LifetimeState?

    public struct LatestReading: Codable, Equatable, Sendable {
        public var date: Date
        public var mgdl: Int
        public var ratePerMinute: Double?
    }

    public struct Counters: Codable, Equatable, Sendable {
        public var accepted = 0
        public var rejected: [String: Int] = [:]
        public var gaps = 0
        public var reconnects = 0
        public var driverRecreations = 0
    }

    public init(model: TrioPlusSensorModel, identity: SensorIdentity) {
        session = SensorSession(model: model, sensorIdentifier: identity.primary)
        self.identity = identity
    }
}

public struct DiagnosticLine: Codable, Equatable, Sendable {
    public let date: Date
    public let text: String
}

public final class SourceController {
    public private(set) var state: SourceState
    public private(set) var diagnostics: [DiagnosticLine] = []
    public var maximumDiagnostics = 500

    /// Accepted glucose, oldest first; called on the main queue.
    public var onGlucose: (([AcceptedReading]) -> Void)?
    /// Any state change worth persisting or redisplaying.
    public var onStateChange: ((SourceState) -> Void)?

    private var bridge: XDripDriverBridge?
    private var gate: ReadingGate
    private var supervisor: ConnectionSupervisor
    private let now: () -> Date
    private let makeBridge: (TrioPlusSensorModel, SensorIdentity, Bool) -> XDripDriverBridge

    public init(state: SourceState, now: @escaping () -> Date = Date.init,
                makeBridge: @escaping (TrioPlusSensorModel, SensorIdentity, Bool) -> XDripDriverBridge = {
                    XDripDriverBridge(model: $0, identity: $1, gs1StartAuthorized: $2)
                })
    {
        var restored = state
        restored.session.restoreAfterRelaunch()
        // A simulation record (Debug test target) never survives into a session where the
        // experiment is closed, including restore from a backup, a cache or a source switch.
        if !LifetimeExperiment.isOpen { restored.lifetime = restored.lifetime?.strippingSimulation() }
        // A write that was in flight when the app stopped can only be resolved by a later read.
        restored.lifetime?.markUncertainAfterRestart()
        self.state = restored
        self.now = now
        self.makeBridge = makeBridge
        gate = ReadingGate(lastDeliveredDate: state.lastDeliveredDate)
        supervisor = ConnectionSupervisor(now: now())
        supervisor.noteUserDisconnect(state.userDisconnected, at: now())
        if let last = state.latest?.date { supervisor.noteReading(at: last) }
    }

    public var model: TrioPlusSensorModel { state.session.model }
    public var isRunning: Bool { bridge?.isRunning == true }
    public var driverStatus: String? { bridge?.driverStatus }
    /// Ottai command byte as last read by the driver (3 active, ≥4 ended, -1 or nil unknown).
    public var ottaiCommandStatus: Int? { bridge?.ottaiCommandStatus }

    /// Recreates the driver so it picks up keys or preparation data saved by an account action
    /// (xDrip+ recreates its transmitter the same way). Sends nothing by itself.
    public func reloadDriver() {
        guard isRunning else { return }
        restartBridge(reason: "Sensor keys or preparation changed")
    }

    public func lifecycle() -> SensorLifecycle { state.session.lifecycle(at: now()) }
    public func inSignalLoss() -> Bool { supervisor.inSignalLoss(now: now()) }

    // MARK: - commands

    /// Starts (or restarts after app launch) the driver. Sends nothing to the sensor
    /// beyond what the driver needs to connect and read.
    @discardableResult
    public func connect() -> DriverStartError? {
        state.userDisconnected = false
        supervisor.noteUserDisconnect(false, at: now())
        return startBridge(reason: "connect")
    }

    /// Stops Bluetooth for this sensor. Local only: nothing is written to the sensor.
    public func disconnect() {
        var command = SensorCommandRecord(kind: .disconnect, requestedAt: now())
        bridge?.stop()
        bridge = nil
        command.confirm(at: now(), detail: "Bluetooth released locally")
        state.session.lastCommand = command
        state.userDisconnected = true
        state.connection = .idle
        supervisor.noteUserDisconnect(true, at: now())
        log("Disconnected by user")
        changed()
    }

    /// Records the user's activation request and passes it to the driver. The record stays
    /// `.requested` until the sensor itself reports a start; a driver refusal is shown as failed.
    public func requestActivation() -> Bool {
        guard model.capabilities.activation.isOffered else { return false }
        var command = SensorCommandRecord(kind: .activate, requestedAt: now())
        guard let bridge, bridge.requestActivation() else {
            command.fail(at: now(), detail: "This sensor has no separate start command in Trio++")
            state.session.lastCommand = command
            changed()
            return false
        }
        state.session.lastCommand = command
        log("Activation requested by user")
        beginActivationLifetimeRecord()
        changed()
        return true
    }

    /// Ottai: as in xDrip+, activation first requests 30 days total (lower candidates after a
    /// sensor refusal, down to the manufacturer value) and needs a matching read-back. The
    /// record keeps the request apart from the sensor's answer and from the observed effect.
    func beginActivationLifetimeRecord() {
        guard TrioPlusDriverPolicy.allowsOttaiLifetimeRequest, model == .ottaiCN || model == .ottaiGlobal else { return }
        var lifetime = state.lifetime ?? LifetimeState()
        lifetime.begin(LifetimeExtensionRecord(kind: .activationRequest, target: TimeInterval(OttaiConstants.extendedLifetimeMs) / 1000,
                                               originalLifetime: model.capabilities.ratedLifetime, sessionStart: now(),
                                               requestedAt: now(), isSimulation: LifetimeExperiment.isOpen))
        state.lifetime = lifetime
        log("\(Self.simulationPrefix)Activation lifetime request recorded (up to 30 days total)")
    }

    // MARK: - lifetime requests

    public enum LifetimeAction: Equatable, Sendable {
        /// xDrip+ "Request 30 days total".
        case request
        /// xDrip+ "Read lifetime request result": reads only, never writes again.
        case readResult
    }

    /// What the lifetime button does now, and why it is disabled (nil reason = enabled).
    /// Mirrors xDrip+: offered for Ottai; enabled only while connected and the sensor
    /// freshly reports itself active (command status 3).
    public func lifetimeAction() -> (action: LifetimeAction, disabledReason: String?)? {
        guard model.capabilities.lifetimeExtension.isOffered, TrioPlusDriverPolicy.allowsOttaiLifetimeRequest,
              model == .ottaiCN || model == .ottaiGlobal else { return nil }
        // As in xDrip+, only the driver's durable intent makes the next tap read-only.
        let action: LifetimeAction = XDripDriverBridge.ottaiLifetimeResultPending(model: model, identity: state.identity)
            ? .readResult : .request
        if let record = state.lifetime?.extensionRecord, record.isOpen, record.stage != .uncertain {
            return (action, "A lifetime request is in progress")
        }
        guard let bridge, state.connection == .connected else { return (action, "Connect to the active sensor first") }
        guard bridge.ottaiCommandStatus == 3 else { return (action, "The sensor must freshly report an active state") }
        guard state.session.sensorStart != nil else { return (action, "The sensor start is not known yet") }
        return (action, nil)
    }

    /// Ottai: "Request 30 days total" on the active sensor (total from the original start, not
    /// 30 more days), or reading the result of an earlier, interrupted request. GS1: continued
    /// reading after 14 days, only inside the Debug simulation target. Returns false and records
    /// nothing when the model or the moment does not allow it.
    @discardableResult
    public func requestLifetimeExtension() -> Bool {
        guard let start = state.session.sensorStart, let bridge else { return false }
        let kind: LifetimeExtensionKind
        let target: TimeInterval
        switch model {
        case .ottaiCN, .ottaiGlobal:
            guard TrioPlusDriverPolicy.allowsOttaiLifetimeRequest else { return false }
            kind = .activeRewrite
            target = TimeInterval(OttaiConstants.extendedLifetimeMs) / 1000
        case .sibionicsGS1CN:
            guard TrioPlusDriverPolicy.allowsGS1ExtendedReading else { return false }
            kind = .continuedReading
            target = GS1Policy.extendedLifetime
        case .aidex:
            return false
        }
        if let existing = state.lifetime?.extensionRecord, existing.isOpen, existing.stage != .uncertain { return false }
        // An uncertain earlier request is resolved by the driver's read-only reconciliation;
        // the record keeps its original request time so the history is not rewritten.
        var record = state.lifetime?.extensionRecord.flatMap { $0.stage == .uncertain ? $0 : nil }
            ?? LifetimeExtensionRecord(kind: kind, target: target, originalLifetime: state.session.lifetime,
                                       sessionStart: start, requestedAt: now(), isSimulation: LifetimeExperiment.isOpen)
        guard bridge.requestLifetimeExtension(true) else { return false }
        if kind == .continuedReading { record.markLocalConsent(at: now()) }
        var lifetime = state.lifetime ?? LifetimeState()
        lifetime.begin(record)
        state.lifetime = lifetime
        log("\(Self.simulationPrefix)Lifetime request by user (\(kind.rawValue))")
        changed()
        return true
    }

    /// GS1: withdraws the local continued-reading consent.
    func cancelLifetimeExtension() {
        guard state.lifetime?.extensionRecord != nil else { return }
        _ = bridge?.requestLifetimeExtension(false)
        let date = now()
        state.lifetime?.update { $0.fail(at: date, detail: "Withdrawn by user") }
        changed()
    }

    /// AiDex: xDrip+ "Unpair Sensor" (DELETE_BOND). Explicit user action only.
    @discardableResult
    public func unpairAidex() -> Bool {
        guard model == .aidex else { return false }
        guard let bridge, state.connection == .connected, bridge.unpairAidex() else {
            log("Unpair not sent: connect to the AiDex sensor first")
            changed()
            return false
        }
        log("Unpair Sensor (DELETE_BOND) sent by user; the sensor must be paired again to reconnect")
        changed()
        return true
    }

    private static var simulationPrefix: String { LifetimeExperiment.isOpen ? "SIMULATION: " : "" }

    /// GS1 only: the user accepts that the first history request may start an unused sensor.
    public func authorizeGS1Start(_ authorized: Bool) {
        guard model == .sibionicsGS1CN else { return }
        state.gs1StartAuthorized = authorized
        if isRunning { restartBridge(reason: "GS1 start authorization changed") }
        changed()
    }

    public func forgetBluetoothIdentifier() {
        state.session.bluetoothIdentifier = nil
        if isRunning { restartBridge(reason: "Bluetooth identifier forgotten") }
        changed()
    }

    public func selectBluetoothIdentifier(_ id: UUID) {
        state.session.bluetoothIdentifier = id
        if isRunning { restartBridge(reason: "Bluetooth identifier selected") }
        changed()
    }

    /// Adopt the newest glucose date Trio already holds (source switch or restore).
    public func adoptHostLastGlucose(_ date: Date?) {
        gate.adoptHostLastGlucose(date)
        state.lastDeliveredDate = gate.lastDeliveredDate
    }

    /// Called every minute by the host and on BLE heartbeats.
    public func tick() {
        let date = now(), status = driverStatus
        var stale = false
        state.lifetime?.update { record in
            if record.kind != .continuedReading { stale = record.resolveStale(at: date, driverStatus: status) }
        }
        if stale, let record = state.lifetime?.extensionRecord {
            log("\(Self.simulationPrefix)Lifetime request \(record.stage.rawValue) without a driver result")
            changed()
        }
        switch supervisor.tick(now: now()) {
        case .none: break
        case let .reportSignalLoss(since):
            log("Signal loss: no data since \(Self.time(since))")
            changed()
        case let .recreateDriver(attempt):
            state.counters.driverRecreations += 1
            restartBridge(reason: "No data for \(Int(supervisor.policy.recreateAfter / 60)) min, recovery attempt \(attempt)")
        }
    }

    public func shutdown() {
        bridge?.stop()
        bridge = nil
    }

    // MARK: - events

    func handle(_ event: DriverEvent) {
        let date = now()
        switch event {
        case let .readings(readings):
            state.lifetime?.update { record in
                for reading in readings where reading.mgdl > 0 { record.observeSample(at: reading.date) }
            }
            let result = gate.evaluate(readings, now: date) { [state] in state.session.lifecycle(at: $0) }
            state.lastDeliveredDate = gate.lastDeliveredDate
            state.counters.accepted += result.accepted.count
            for (_, reason) in result.rejected { state.counters.rejected[reason.rawValue, default: 0] += 1 }
            if !result.rejected.isEmpty {
                let reasons = Dictionary(grouping: result.rejected.map(\.1.rawValue), by: { $0 }).map { "\($0.key)×\($0.value.count)" }.sorted()
                log("Withheld \(result.rejected.count) reading(s): \(reasons.joined(separator: ", "))")
            }
            for gap in result.gaps {
                state.counters.gaps += 1
                state.lastGap = gap.to
                log("Missed readings: \(Int(gap.duration / 60)) min gap ending \(Self.time(gap.to))")
            }
            if let newest = result.accepted.last {
                state.latest = .init(date: newest.date, mgdl: newest.mgdl, ratePerMinute: newest.ratePerMinute)
                supervisor.noteReading(at: newest.date)
                if state.session.observedState == .unknown || state.session.observedState == .warmingUp {
                    state.session.observedState = .active
                }
                state.session.observedAt = date
                onGlucose?(result.accepted)
            }
        case let .sensorStart(start, confirmed):
            guard start <= date.addingTimeInterval(300) else { log("Ignored a sensor start in the future"); break }
            if state.session.sensorStart != start || (confirmed && !state.session.sensorStartConfirmed) {
                log("Sensor start \(Self.time(start))\(confirmed ? " (confirmed by sensor)" : " (reported)")")
            }
            state.session.sensorStart = start
            state.lifetime?.update { $0.adoptSessionStart(start) }
            state.session.sensorStartConfirmed = state.session.sensorStartConfirmed || confirmed
            state.session.observedAt = date
            let inWarmup = date < start.addingTimeInterval(state.session.warmup)
            if state.session.observedState != .ended, state.session.observedState != .expired {
                state.session.observedState = inWarmup ? .warmingUp : .active
            }
            if var command = state.session.lastCommand, command.kind == .activate, command.isOpen, start >= command.requestedAt.addingTimeInterval(-120) {
                command.confirm(at: date, detail: "Sensor reports a session start")
                state.session.lastCommand = command
                log("Activation confirmed by sensor status")
            }
        case let .lifetime(lifetime):
            guard lifetime > 0 else { break }
            // AiDex reports its own factory wear days. For Ottai/GS1 a longer value can only come
            // from an earlier xDrip+ override, so Trio++ keeps the rated lifetime as the limit.
            let rated = model.capabilities.ratedLifetime
            state.session.reportedLifetime = model == .aidex ? lifetime : min(lifetime, rated)
        case let .lifetimeParameter(value, source):
            guard value > 0 else { break }
            var lifetime = state.lifetime ?? LifetimeState()
            if lifetime.parameter?.value != value || lifetime.parameter?.source != source {
                log("Lifetime parameter: \(Int(value / 86400)) d (\(source.rawValue))")
            }
            lifetime.parameter = LifetimeParameter(value: value, source: source, observedAt: date)
            state.lifetime = lifetime
        case let .lifetimeProgress(progress):
            guard state.lifetime?.extensionRecord != nil else {
                log("Ignored lifetime progress without a user request")
                break
            }
            state.lifetime?.update { $0.apply(progress, at: date) }
            log("\(Self.simulationPrefix)Lifetime request: \(state.lifetime?.extensionRecord?.stage.rawValue ?? "")")
        case let .warmup(warmup):
            state.session.reportedWarmup = warmup
        case let .batteryPercent(percent):
            state.batteryPercent = percent
        case let .sensorState(observed):
            if observed == .ended || observed == .expired { state.lifetime?.update { $0.observeEnded(at: date) } }
            if observed != .unknown || state.session.observedState == .notActivated {
                state.session.observedState = observed
                state.session.observedAt = date
                log("Sensor state: \(observed.rawValue)")
            }
        case let .connection(connection):
            if connection == .connected, state.connection != .connected {
                state.counters.reconnects += 1
                supervisor.noteConnected(at: date)
            }
            if state.connection != connection { log("Connection: \(connection.rawValue)") }
            state.connection = connection
        case let .bluetoothIdentifier(id):
            state.session.bluetoothIdentifier = id
        case let .firmware(firmware):
            state.session.firmware = firmware
        case let .driverMessage(message):
            log(message)
        }
        changed()
    }

    // MARK: - private

    @discardableResult
    private func startBridge(reason: String) -> DriverStartError? {
        guard bridge == nil else { return nil }
        let bridge = makeBridge(model, state.identity, state.gs1StartAuthorized)
        bridge.onEvent = { [weak self] in self?.handle($0) }
        do {
            try bridge.start(bluetoothIdentifier: state.session.bluetoothIdentifier)
        } catch let error as DriverStartError {
            log("Cannot start: \(error)")
            changed()
            return error
        } catch {
            return .unavailable("\(error)")
        }
        self.bridge = bridge
        log("Driver started (\(reason))")
        changed()
        return nil
    }

    private func restartBridge(reason: String) {
        bridge?.stop()
        bridge = nil
        guard !state.userDisconnected else { return }
        startBridge(reason: reason)
    }

    func log(_ text: String) {
        diagnostics.append(DiagnosticLine(date: now(), text: text))
        if diagnostics.count > maximumDiagnostics { diagnostics.removeFirst(diagnostics.count - maximumDiagnostics) }
    }

    private func changed() { onStateChange?(state) }

    static func time(_ date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: date)
    }
}
