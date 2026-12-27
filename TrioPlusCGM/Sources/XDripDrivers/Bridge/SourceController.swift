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
    public var modelName: String?
    public var batteryMillivolts: Int?
    public var sensorAgeHours: Int?
    public var sensorRemainingHours: Int?
    public var wearDays: Int?
    public var aidexResetRequestedAt: Date?
    public var gs1Checkpoint: String? {
        guard session.model == .sibionicsGS1CN, let id = session.bluetoothIdentifier,
              let mac = identity.secondary,
              let gs1 = try? GS1CNIdentity(sensorCode: identity.primary, mac: GS1MAC(mac)) else { return nil }
        return gs1.checkpointIdentity(peripheralID: id)
    }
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
        var identity = identity
        if model.family == .ottai { identity.primary = OttaiAccountService.canonicalSensorId(identity.primary) }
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
    private var stopped = false
    private var gate: ReadingGate
    private var needsHostWatermarkReconciliation: Bool
    private var liveAcceptedMaxDate: Date?
    // Protected separately from main-queue state so a queued LoopKit delivery can be revoked.
    private let delivery = CGMDeliveryGate()
    public var deliveryGeneration: UInt64? { delivery.token() }
    public func canDeliver(_ generation: UInt64) -> Bool { delivery.allows(generation) }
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
        restored.connection = .idle
        // A persisted duration is not proof of consent or hardware read-back.
        switch restored.session.model.family {
        case .ottai:
            restored.session.reportedLifetime = XDripDriverBridge.ottaiLifetimeParameter(restored.identity)?.0
        case .sibionics:
            restored.session.reportedLifetime = restored.gs1Checkpoint.map(GS1ExtendedReadingConsent.isEnabled) == true
                ? GS1Policy.extendedLifetime : GS1Policy.lifetime
        case .aidex: break
        }
        self.state = restored
        self.now = now
        self.makeBridge = makeBridge
        gate = ReadingGate(lastDeliveredDate: state.lastDeliveredDate)
        needsHostWatermarkReconciliation = state.lastDeliveredDate != nil
        supervisor = ConnectionSupervisor(now: now())
        supervisor.noteUserDisconnect(state.userDisconnected, at: now())
        if let last = state.latest?.date { supervisor.noteReading(at: last) }
    }

    public var model: TrioPlusSensorModel { state.session.model }
    public var isRunning: Bool { bridge?.isRunning == true }
    public var driverStatus: String? { bridge?.driverStatus }
    /// Ottai command byte as last read by the driver (3 active, ≥4 ended, -1 or nil unknown).
    public var ottaiCommandStatus: Int? { bridge?.ottaiCommandStatus }

    public var readOnlyDetectedMAC: GS1MAC? { bridge?.readOnlyDetectedMAC }
    public var gs1ExtendedReadingEnabled: Bool {
        state.gs1Checkpoint.map(GS1ExtendedReadingConsent.isEnabled) == true
    }

    /// Keep the host watermark but drop all observations, commands and BLE state of the old sensor.
    @discardableResult
    public func changeOttaiSensor(_ entered: String) -> Bool {
        let id = OttaiAccountService.canonicalSensorId(entered)
        guard !stopped, model.family == .ottai, OttaiConstants.looksLikeMac(id),
              id != OttaiConstants.canonicalSensorId(state.identity.primary) else { return false }
        let currentModel = model
        stopBridge()
        state = SourceState(model: currentModel, identity: SensorIdentity(primary: id))
        state.lastDeliveredDate = gate.lastDeliveredDate
        needsHostWatermarkReconciliation = false
        liveAcceptedMaxDate = gate.lastDeliveredDate
        diagnostics.removeAll()
        supervisor = ConnectionSupervisor(now: now())
        return startBridge(reason: "Sensor changed") == nil
    }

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
        guard !stopped else { return .unavailable("This manager was deleted") }
        if state.userDisconnected, bridge != nil { stopBridge() }
        state.userDisconnected = false
        supervisor.noteUserDisconnect(false, at: now())
        return startBridge(reason: "connect")
    }

    /// Stops Bluetooth for this sensor. Local only: nothing is written to the sensor.
    public func disconnect() {
        var command = SensorCommandRecord(kind: .disconnect, requestedAt: now())
        stopBridge()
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
        guard model.capabilities.activation.isOffered, state.session.observedState != .ended,
              state.session.observedState != .expired else { return false }
        var command = SensorCommandRecord(kind: .activate, requestedAt: now())
        guard state.connection == .connected, let bridge, bridge.requestActivation() else {
            command.fail(at: now(), detail: "Check the sensor status, account and preparation before activation")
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
        guard state.session.observedState != .ended, bridge.ottaiCommandStatus == 3 else { return (action, "The sensor must freshly report an active state") }
        guard state.session.sensorStart != nil else { return (action, "The sensor start is not known yet") }
        return (action, nil)
    }

    /// Recheck eligibility at confirmation time, including after a reconnect while the alert was open.
    @discardableResult
    public func requestLifetimeExtension() -> Bool {
        if model == .sibionicsGS1CN { return setGS1ExtendedReading(true) }
        guard let action = lifetimeAction(), action.disabledReason == nil,
              let start = state.session.sensorStart, let bridge else { return false }
        let record = state.lifetime?.extensionRecord.flatMap { $0.stage == .uncertain ? $0 : nil }
            ?? LifetimeExtensionRecord(kind: .activeRewrite, target: TimeInterval(OttaiConstants.extendedLifetimeMs) / 1000,
                                       originalLifetime: model.capabilities.ratedLifetime,
                                       sessionStart: start, requestedAt: now(), isSimulation: LifetimeExperiment.isOpen)
        guard bridge.requestLifetimeExtension() else { return false }
        var lifetime = state.lifetime ?? LifetimeState()
        lifetime.begin(record)
        state.lifetime = lifetime
        log("\(Self.simulationPrefix)Lifetime request by user (activeRewrite)")
        changed()
        return true
    }

    /// Local consent belongs to the code, MAC and selected peripheral, including when offline.
    @discardableResult
    public func setGS1ExtendedReading(_ enabled: Bool) -> Bool {
        guard !stopped, let checkpoint = state.gs1Checkpoint, enabled != gs1ExtendedReadingEnabled else { return false }
        if enabled && (state.session.observedState == .ended || !TrioPlusDriverPolicy.allowsGS1ExtendedReading) { return false }
        delivery.invalidate()
        if let bridge {
            guard bridge.requestLifetimeExtension(enabled) else { return false }
        } else {
            GS1ExtendedReadingConsent.setEnabled(enabled, identity: checkpoint)
        }
        guard gs1ExtendedReadingEnabled == enabled else { return false }
        state.session.reportedLifetime = enabled ? GS1Policy.extendedLifetime : GS1Policy.lifetime
        let date = now()
        if enabled, let start = state.session.sensorStart {
            var record = LifetimeExtensionRecord(kind: .continuedReading, target: GS1Policy.extendedLifetime,
                                                  originalLifetime: GS1Policy.lifetime, sessionStart: start,
                                                  requestedAt: date, isSimulation: LifetimeExperiment.isOpen)
            record.markLocalConsent(at: date)
            var lifetime = state.lifetime ?? LifetimeState()
            lifetime.begin(record)
            state.lifetime = lifetime
        } else if !enabled {
            state.lifetime?.update { $0.fail(at: date, detail: "Withdrawn by user") }
        }
        changed()
        return true
    }

    func cancelLifetimeExtension() { setGS1ExtendedReading(false) }

    @discardableResult
    public func resetAidex() -> Bool {
        guard model == .aidex, state.connection == .connected, state.aidexResetRequestedAt == nil,
              let bridge, bridge.resetAidex() else { return false }
        beginAidexReset()
        return true
    }

    public var canResumeAidexReset: Bool {
        model == .aidex && state.connection == .connected && !state.userDisconnected &&
            state.aidexResetRequestedAt != nil && bridge?.canResumeAidexReset == true
    }

    /// The sensor still has the old start after relaunch. Never repeat CLEAR_STORAGE.
    @discardableResult
    public func resumeAidexReset() -> Bool {
        guard canResumeAidexReset, bridge?.resumeAidexReset() == true else { return false }
        log("Session start requested after interrupted reset. Awaiting a new start time.")
        changed()
        return true
    }

    /// A submitted reset is not a new session. Keep the old start for comparison on reconnect.
    func beginAidexReset() {
        delivery.invalidate()
        state.aidexResetRequestedAt = now()
        state.session.observedState = .ended
        state.latest = nil
        state.sensorAgeHours = nil
        state.sensorRemainingHours = nil
        log("Reset requested. Waiting for the sensor to report a new start.")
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
        // Do not tear down the transport before the bond deletion reaches the sensor.
        // Retire it for this manager immediately, including pending LoopKit callbacks.
        delivery.invalidate()
        state.userDisconnected = true
        state.connection = .idle
        supervisor.noteUserDisconnect(true, at: now())
        bridge.onEvent = { [weak self, weak bridge] event in
            guard let self, let bridge, self.bridge === bridge, case .connection(.disconnected) = event else { return }
            self.stopBridge()
            self.changed()
        }
        log("Unpair submitted. Reconnect manually to pair again.")
        changed()
        return true
    }

    private static var simulationPrefix: String { LifetimeExperiment.isOpen ? "SIMULATION: " : "" }

    /// GS1 only: the user accepts that the first history request may start an unused sensor.
    public func authorizeGS1Start(_ authorized: Bool) {
        guard model == .sibionicsGS1CN else { return }
        delivery.invalidate()
        state.gs1StartAuthorized = authorized
        if isRunning { restartBridge(reason: "GS1 start authorization changed") }
        changed()
    }

    public func forgetBluetoothIdentifier() {
        if model == .sibionicsGS1CN { clearGS1Selection() }
        state.session.bluetoothIdentifier = nil
        if isRunning { restartBridge(reason: "Bluetooth identifier forgotten") }
        changed()
    }

    private func clearGS1Selection() {
        delivery.invalidate()
        needsHostWatermarkReconciliation = false
        liveAcceptedMaxDate = nil
        state.gs1StartAuthorized = false
        state.session = SensorSession(model: .sibionicsGS1CN, sensorIdentifier: state.identity.primary)
        state.latest = nil
        state.lifetime = nil
    }

    public func selectBluetoothIdentifier(_ id: UUID) {
        if model == .sibionicsGS1CN, let old = state.session.bluetoothIdentifier, old != id { clearGS1Selection() }
        state.session.bluetoothIdentifier = id
        if model == .sibionicsGS1CN {
            state.session.reportedLifetime = gs1ExtendedReadingEnabled ? GS1Policy.extendedLifetime : GS1Policy.lifetime
        }
        if isRunning { restartBridge(reason: "Bluetooth identifier selected") }
        changed()
    }

    /// Adopt the newest glucose date Trio already holds (source switch or restore).
    public func adoptHostLastGlucose(_ date: Date?) {
        if needsHostWatermarkReconciliation {
            needsHostWatermarkReconciliation = false
            let effective = [date, liveAcceptedMaxDate].compactMap { $0 }.max()
            gate = ReadingGate(configuration: gate.configuration, lastDeliveredDate: effective)
            state.lastDeliveredDate = gate.lastDeliveredDate
            return
        }
        gate.adoptHostLastGlucose(date)
        state.lastDeliveredDate = gate.lastDeliveredDate
    }

    /// Rolls back the delivery watermark after a live host storage error so the missed reading can retry.
    public func noteHostWriteFailure(fallbackLastGlucoseDate: Date?) {
        needsHostWatermarkReconciliation = false
        liveAcceptedMaxDate = fallbackLastGlucoseDate
        gate = ReadingGate(configuration: gate.configuration, lastDeliveredDate: fallbackLastGlucoseDate)
        state.lastDeliveredDate = fallbackLastGlucoseDate
        if let latest = state.latest, fallbackLastGlucoseDate.map({ latest.date > $0 }) ?? true {
            state.latest = nil
        }
        changed()
    }

    /// Called every minute by the host and on BLE heartbeats.
    public func tick() {
        guard !stopped else { return }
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
        stopped = true
        delivery.release()
        stopBridge()
    }

    private func stopBridge() {
        delivery.invalidate()
        bridge?.onEvent = nil
        let previous = bridge
        bridge = nil
        state.connection = .idle
        state.lifetime?.markUncertainAfterRestart()
        previous?.stop()
    }

    // MARK: - events

    func handle(_ event: DriverEvent) {
        let date = now()
        switch event {
        case let .readings(readings):
            let session = state.session
            let active = session.lifecycle(at: date).allowsGlucose
            let result = gate.evaluate(readings, now: date) { active ? session.lifecycle(at: $0) : .ended }
            state.lifetime?.update { record in
                for reading in result.accepted where reading.date <= date { record.observeSample(at: reading.date) }
            }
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
                liveAcceptedMaxDate = max(liveAcceptedMaxDate ?? newest.date, newest.date)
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
            let previousStart = state.session.sensorStart
            if let requested = state.aidexResetRequestedAt {
                guard model == .aidex, confirmed, start >= requested.addingTimeInterval(-120),
                      start > (state.session.sensorStart ?? .distantPast) else { break }
                delivery.invalidate()
                state.aidexResetRequestedAt = nil
                state.session.observedState = .unknown
                state.session.lastCommand = nil
                state.session.sensorStartConfirmed = false
                // The new start + warm-up excludes history from before reset. Preserve host deduplication.
                gate = ReadingGate(lastDeliveredDate: gate.lastDeliveredDate.flatMap { $0 <= date ? $0 : nil })
                state.lastDeliveredDate = gate.lastDeliveredDate
                supervisor = ConnectionSupervisor(now: date)
            }
            guard state.session.observedState != .ended, state.session.observedState != .expired else { break }
            if state.session.sensorStartConfirmed, !confirmed { break }
            if state.session.observedState == .notActivated && !confirmed { break }
            if state.session.sensorStart != start || (confirmed && !state.session.sensorStartConfirmed) {
                log("Sensor start \(Self.time(start))\(confirmed ? " (confirmed by sensor)" : " (reported)")")
            }
            state.session.sensorStart = start
            state.lifetime?.update { $0.adoptSessionStart(start) }
            state.session.sensorStartConfirmed = confirmed
            state.session.observedAt = date
            let inWarmup = date < start.addingTimeInterval(state.session.warmup)
            if state.session.observedState != .ended, state.session.observedState != .expired {
                state.session.observedState = inWarmup ? .warmingUp : .active
            }
            let startChanged = previousStart.map { abs($0.timeIntervalSince(start)) > 120 } == true
            if startChanged || (previousStart == nil && !state.session.lifecycle(at: date).allowsGlucose) {
                delivery.invalidate()
            }
            if confirmed, var command = state.session.lastCommand, command.kind == .activate, command.isOpen, start >= command.requestedAt.addingTimeInterval(-120) {
                command.confirm(at: date, detail: "Sensor reports a session start")
                state.session.lastCommand = command
                log("Activation confirmed by sensor status")
            }
        case let .lifetime(lifetime):
            guard lifetime.isFinite, lifetime > 0 else { break }
            switch model.family {
            case .ottai:
                // A raw duration (or an ATT acknowledgement) alone cannot extend the session.
                let parameter = XDripDriverBridge.ottaiLifetimeParameter(state.identity)
                state.session.reportedLifetime = parameter?.0 ?? min(model.capabilities.ratedLifetime, lifetime)
            case .sibionics:
                state.session.reportedLifetime = gs1ExtendedReadingEnabled ? GS1Policy.extendedLifetime : GS1Policy.lifetime
            case .aidex:
                state.session.reportedLifetime = lifetime
                state.wearDays = Int(exactly: lifetime / 86400)
            }
        case let .lifetimeParameter(value, source):
            guard value.isFinite, value > 0, value <= 365 * 86400 else { break }
            if model.family == .ottai, source == .cloud || source == .sensorReadback,
               value >= 10 * 86400, value <= 45 * 86400 {
                state.session.reportedLifetime = min(value, 30 * 86400)
            }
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
        case let .modelName(name): state.modelName = name
        case let .batteryMillivolts(mv): state.batteryMillivolts = mv
        case let .wearHours(age, remaining):
            guard state.aidexResetRequestedAt == nil else { break }
            state.sensorAgeHours = max(0, age)
            state.sensorRemainingHours = max(0, remaining)
        case let .sensorState(observed):
            if state.session.observedState == .ended || state.session.observedState == .expired { break }
            if observed == .ended || observed == .expired || observed == .notActivated { delivery.invalidate() }
            if observed == .ended || observed == .expired { state.lifetime?.update { $0.observeEnded(at: date) } }
            if observed != .unknown {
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
        if model == .aidex, let requested = state.aidexResetRequestedAt {
            guard let previousMs = Int64(exactly: ((state.session.sensorStart?.timeIntervalSince1970 ?? 0) * 1000).rounded()),
                  let requestMs = Int64(exactly: (requested.timeIntervalSince1970 * 1000).rounded()),
                  requestMs > 0 else { return .unavailable("Invalid saved AiDex reset boundary") }
            bridge.aidexResetBoundary = AidexResetBoundary(previousStartMs: previousMs, requestedAtMs: requestMs)
        }
        self.bridge = bridge
        bridge.onEvent = { [weak self, weak bridge] event in
            guard let self, let bridge, self.bridge === bridge, !self.state.userDisconnected else { return }
            self.handle(event)
        }
        do {
            try bridge.start(bluetoothIdentifier: state.session.bluetoothIdentifier)
        } catch let error as DriverStartError {
            stopBridge()
            log("Cannot start: \(error)")
            changed()
            return error
        } catch {
            stopBridge()
            return .unavailable("\(error)")
        }
        log("Driver started (\(reason))")
        changed()
        return nil
    }

    private func restartBridge(reason: String) {
        stopBridge()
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
