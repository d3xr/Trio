// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: LoopKit CGM managers for the sensors imported from xDrip+.
// One subclass per sensor family gives each its own plugin identifier and picker
// row. All logic lives in XDripDrivers.SourceController; this file only maps it
// onto LoopKit's CGMManager contract. Compiled into the Trio app target (iOS only).
import Foundation
import HealthKit
import LoopKit
import LoopKitUI
import TrioPlusCGMCore
import UIKit
import XDripDrivers

open class TrioPlusCGMManager: CGMManager, @unchecked Sendable {
    // MARK: identity — overridden per family

    open class var pluginIdentifierValue: String { "TrioPlusCGM" }
    open class var family: CGMFamily { .ottai }
    open class var title: String { "Trio++ CGM" }
    open class var defaultModel: TrioPlusSensorModel { .ottaiGlobal }

    public var pluginIdentifier: String { Self.pluginIdentifierValue }
    public var localizedTitle: String { "\(Self.title) — \(snapshot.state.session.model.displayName)" }
    public func initializationComplete(for _: [Pluggable]) {}

    // MARK: state

    public weak var cgmManagerDelegate: CGMManagerDelegate?
    public var delegateQueue: DispatchQueue!
    /// Main-thread confined (driver events arrive on main). Other threads read `snapshot`.
    public let controller: SourceController
    private let lock = NSLock()
    /// Copy of the controller state for LoopKit/Trio callers on other queues
    /// (status, highlight, raw state). Updated on main after every change and tick.
    private struct Snapshot { var state: SourceState; var inSignalLoss: Bool; var isRunning: Bool }
    private var snapshotValue: Snapshot
    private var snapshot: Snapshot { lock.lock(); defer { lock.unlock() }; return snapshotValue }
    /// Lifecycle from the snapshot; safe on any thread.
    public func lifecycle(at date: Date = Date()) -> SensorLifecycle { snapshot.state.session.lifecycle(at: date) }
    public var stateSnapshot: SourceState { snapshot.state }
    private var statusObservers: [(CGMManagerStatusObserver, DispatchQueue)] = []
    /// UI refresh hook (main queue).
    public var onChange: (() -> Void)?

    public required init(model: TrioPlusSensorModel, identity: SensorIdentity, gs1StartAuthorized: Bool = false) {
        var state = SourceState(model: model, identity: identity)
        state.gs1StartAuthorized = gs1StartAuthorized
        controller = SourceController(state: state)
        snapshotValue = Snapshot(state: controller.state, inSignalLoss: false, isRunning: false)
        wire()
    }

    public required init?(rawState: RawStateValue) {
        guard let data = rawState["state"] as? Data,
              let state = try? JSONDecoder().decode(SourceState.self, from: data),
              state.session.model.family == Self.family else { return nil }
        controller = SourceController(state: state)
        snapshotValue = Snapshot(state: controller.state, inSignalLoss: false, isRunning: false)
        wire()
        if !state.userDisconnected { onMain { [weak self] in self?.controller.connect() } }
    }

    public var rawState: RawStateValue {
        ["state": (try? JSONEncoder().encode(snapshot.state)) ?? Data(), "version": 1]
    }

    private func onMain(_ work: @escaping () -> Void) {
        if Thread.isMainThread { work() } else { DispatchQueue.main.async(execute: work) }
    }

    /// Main thread only.
    private func refreshSnapshot() {
        let value = Snapshot(state: controller.state, inSignalLoss: controller.inSignalLoss(), isRunning: controller.isRunning)
        lock.lock(); snapshotValue = value; lock.unlock()
    }

    private func wire() {
        XDripTraceSink.handler = { line in
            // Driver traces stay on device: only errors reach Trio's local device log, without identifiers.
            guard line.level == .error || line.level == .fault else { return }
            NSLog("[TrioPlusCGM] %@ %@", line.category, PrivacyRedaction.redact(line.message))
        }
        controller.onGlucose = { [weak self] readings in self?.deliver(readings) }
        controller.onStateChange = { [weak self] _ in self?.refreshSnapshot(); self?.stateDidChange() }
    }

    // MARK: CGMManager

    public var isOnboarded: Bool { true }
    public var providesBLEHeartbeat: Bool { snapshot.isRunning }
    public var managedDataInterval: TimeInterval? { nil }
    /// Uploading follows Trio's own Nightscout setting; nothing goes to a manufacturer cloud.
    public var shouldSyncToRemoteService: Bool { true }
    public var isSearchingForSensor: Bool { snapshot.state.connection == .scanning }

    public var inSignalLoss: Bool { snapshot.inSignalLoss }

    public var isInoperable: Bool {
        switch lifecycle() {
        case .expired, .ended: return true
        default: return false
        }
    }

    public var cgmManagerStatus: CGMManagerStatus {
        let state = snapshot.state
        let lifecycle = state.session.lifecycle(at: Date())
        let valid: Bool
        switch lifecycle {
        case .active, .warmup, .activationPending: valid = !state.userDisconnected
        default: valid = false
        }
        var warmup = false
        if case .warmup = lifecycle { warmup = true }
        return CGMManagerStatus(hasValidSensorSession: valid, inSensorWarmup: warmup, isInoperable: isInoperable,
                                lastCommunicationDate: state.latest?.date, device: device)
    }

    public var device: HKDevice? {
        HKDevice(name: Self.title, manufacturer: manufacturer, model: snapshot.state.session.model.displayName,
                 hardwareVersion: nil, firmwareVersion: snapshot.state.session.firmware,
                 softwareVersion: "TrioPlusCGM", localIdentifier: nil, udiDeviceIdentifier: nil)
    }

    private var manufacturer: String {
        switch snapshot.state.session.model.family {
        case .ottai: return "Ottai"
        case .sibionics: return "Sibionics"
        case .aidex: return "Microtech"
        }
    }

    public var glucoseDisplay: GlucoseDisplayable? {
        guard let latest = snapshot.state.latest, Date().timeIntervalSince(latest.date) < 15 * 60 else { return nil }
        return TrioPlusGlucoseDisplay(latest: latest)
    }

    public func fetchNewDataIfNeeded(_ completion: @escaping (CGMReadingResult) -> Void) {
        // Trio calls this every minute: let the supervisor recover a stuck driver.
        DispatchQueue.main.async { [weak self] in
            self?.controller.tick()
            self?.refreshSnapshot()
            completion(.noData)
        }
    }

    public func addStatusObserver(_ observer: CGMManagerStatusObserver, queue: DispatchQueue) {
        lock.lock(); statusObservers.append((observer, queue)); lock.unlock()
    }

    public func removeStatusObserver(_ observer: CGMManagerStatusObserver) {
        lock.lock(); statusObservers.removeAll { $0.0 === observer }; lock.unlock()
    }

    public func delete() async {
        await MainActor.run { controller.shutdown() }
        await cgmManagerDelegate?.cgmManagerWantsDeletion(self)
    }

    public var debugDescription: String {
        let s = snapshot.state
        return """
        ## \(Self.pluginIdentifierValue)
        * model: \(s.session.model.rawValue)
        * lifecycle: \(lifecycle())
        * connection: \(s.connection.rawValue), userDisconnected: \(s.userDisconnected)
        * sensorStart: \(String(describing: s.session.sensorStart)) confirmed: \(s.session.sensorStartConfirmed)
        * lastCommand: \(String(describing: s.session.lastCommand))
        * counters: \(s.counters)
        """
    }

    // MARK: AlertResponder / AlertSoundVendor

    public func acknowledgeAlert(alertIdentifier _: Alert.AlertIdentifier) async throws {}
    public func handleAlertAction(actionIdentifier _: String, from _: Alert) async throws {}
    public func getSoundBaseURL() -> URL? { nil }
    public func getSounds() -> [Alert.Sound] { [] }

    // MARK: delivery

    private func deliver(_ readings: [AcceptedReading]) {
        let samples = readings.map { reading -> NewGlucoseSample in
            let trend = GlucoseTrendDirection(ratePerMinute: reading.ratePerMinute).map(Self.loopTrend)
            let condition: GlucoseCondition? = reading.mgdl < 40 ? .belowRange : (reading.mgdl > 400 ? .aboveRange : nil)
            return NewGlucoseSample(
                date: reading.date,
                quantity: LoopQuantity(unit: .milligramsPerDeciliter, doubleValue: Double(reading.mgdl)),
                condition: condition,
                trend: trend,
                trendRate: reading.ratePerMinute.map { LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) },
                isDisplayOnly: false,
                wasUserEntered: false,
                syncIdentifier: "\(Self.pluginIdentifierValue)-\(Int(reading.date.timeIntervalSince1970))",
                device: device,
                isBackfill: reading.isHistorical
            )
        }
        guard let newest = readings.map(\.date).max() else { return }
        TrioPlusDosingInterlock.recordDelivered(newest, sourceIdentifier: Self.pluginIdentifierValue)
        let queue: DispatchQueue = delegateQueue ?? .main
        queue.async { [weak self] in
            guard let self, let delegate = self.cgmManagerDelegate else { return }
            // Trio's newest stored glucose (possibly from another source): never send older values.
            let hostLast = delegate.startDateToFilterNewData(for: self)
            let fresh = samples.filter { sample in hostLast.map { sample.date > $0 } ?? true }
            if let hostLast { DispatchQueue.main.async { self.controller.adoptHostLastGlucose(hostLast) } }
            guard !fresh.isEmpty else { return }
            delegate.cgmManager(self, hasNew: .newData(fresh))
        }
    }

    private func stateDidChange() {
        let queue: DispatchQueue = delegateQueue ?? .main
        let status = cgmManagerStatus
        queue.async { [weak self] in
            guard let self else { return }
            self.cgmManagerDelegate?.cgmManagerDidUpdateState(self)
            self.cgmManagerDelegate?.cgmManager(self, didUpdate: status)
        }
        lock.lock(); let observers = statusObservers; lock.unlock()
        for (observer, q) in observers { q.async { observer.cgmManager(self, didUpdate: status) } }
        DispatchQueue.main.async { [weak self] in self?.onChange?() }
    }

    static func loopTrend(_ direction: GlucoseTrendDirection) -> GlucoseTrend {
        switch direction {
        case .doubleUp: return .upUpUp
        case .singleUp: return .upUp
        case .fortyFiveUp: return .up
        case .flat: return .flat
        case .fortyFiveDown: return .down
        case .singleDown: return .downDown
        case .doubleDown: return .downDownDown
        }
    }
}

struct TrioPlusGlucoseDisplay: GlucoseDisplayable {
    let latest: SourceState.LatestReading
    var isStateValid: Bool { true }
    var trendType: GlucoseTrend? { GlucoseTrendDirection(ratePerMinute: latest.ratePerMinute).map(TrioPlusCGMManager.loopTrend) }
    var trendRate: LoopQuantity? { latest.ratePerMinute.map { LoopQuantity(unit: .milligramsPerDeciliterPerMinute, doubleValue: $0) } }
    var isLocal: Bool { true }
    var glucoseRangeCategory: GlucoseRangeCategory? { nil }
}

// MARK: - families

public final class TrioPlusOttaiCGMManager: TrioPlusCGMManager, @unchecked Sendable {
    override public class var pluginIdentifierValue: String { "TrioPlusOttaiCGM" }
    override public class var family: CGMFamily { .ottai }
    override public class var title: String { "Ottai (Trio++)" }
    override public class var defaultModel: TrioPlusSensorModel { .ottaiGlobal }
}

public final class TrioPlusGS1CGMManager: TrioPlusCGMManager, @unchecked Sendable {
    override public class var pluginIdentifierValue: String { "TrioPlusGS1CGM" }
    override public class var family: CGMFamily { .sibionics }
    override public class var title: String { "Sibionics GS1 CN (Trio++)" }
    override public class var defaultModel: TrioPlusSensorModel { .sibionicsGS1CN }
}

public final class TrioPlusAidexCGMManager: TrioPlusCGMManager, @unchecked Sendable {
    override public class var pluginIdentifierValue: String { "TrioPlusAidexCGM" }
    override public class var family: CGMFamily { .aidex }
    override public class var title: String { "AiDex / LinX / LumiFlex (Trio++)" }
    override public class var defaultModel: TrioPlusSensorModel { .aidex }
}
