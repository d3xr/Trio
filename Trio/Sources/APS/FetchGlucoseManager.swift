import Combine
import CoreData
import Foundation
import LoopKit
import LoopKitUI
import SwiftDate
import Swinject
import UIKit

protocol FetchGlucoseManager: AnyObject, SourceInfoProvider {
    var activeSourceGeneration: UInt64 { get }
    func updateGlucoseSource(cgmGlucoseSourceType: CGMType, cgmGlucosePluginId: String, newManager: CGMManagerUI?)
    func updateGlucoseSource(
        cgmGlucoseSourceType: CGMType,
        cgmGlucosePluginId: String,
        newManager: CGMManagerUI?,
        expectedGeneration: UInt64?
    )
    func deleteGlucoseSource() async
    func deleteGlucoseSource(expectedGeneration: UInt64?) async
    func removeCalibrations()
    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose])
    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration: UInt64?)
    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration: UInt64?, stillCurrent: @escaping () -> Bool)
    /// Pulls fresh readings from a non-BLE CGM source (e.g. Nightscout) when woken
    /// by a pump BLE heartbeat, bounded by a timeout so pump reads are never stalled.
    func fetchGlucoseForPumpHeartbeat() async
    /// Notes to Nightscout a sensor state without reliable glucose, once per
    /// state; see `CGMSensorStateLog`. Call on every reading.
    func reportCGMSensorObservation(_ observation: CGMSensorObservation)
    func startCGMSensorSession(startedAt: Date)
    var glucoseSource: GlucoseSource? { get }
    var cgmManager: CGMManagerUI? { get }
    var cgmGlucoseSourceType: CGMType { get set }
    var cgmGlucosePluginId: String { get }
    var settingsManager: SettingsManager! { get }
    var shouldSyncToRemoteService: Bool { get }
    var cgmDisplayState: CurrentValueSubject<CgmDisplayState?, Never> { get }
    var xDrip4iOSCGMState: CurrentValueSubject<XDrip4iOSCGMState?, Never> { get }
    var cgmProgressHighlight: CurrentValueSubject<DeviceLifecycleProgress?, Never> { get }
    /// Routes CGMManager-issued alerts (sensor failure, signal loss, expiry,
    /// etc.) into the unified `TrioAlertManager` pipeline. Read by
    /// `PluginSource.issueAlert` / `retractAlert`.
    var trioAlertManager: TrioAlertManager! { get }
}

extension FetchGlucoseManager {
    var activeSourceGeneration: UInt64 { 0 }

    func updateGlucoseSource(cgmGlucoseSourceType: CGMType, cgmGlucosePluginId: String) {
        updateGlucoseSource(cgmGlucoseSourceType: cgmGlucoseSourceType, cgmGlucosePluginId: cgmGlucosePluginId, newManager: nil)
    }

    func updateGlucoseSource(
        cgmGlucoseSourceType: CGMType,
        cgmGlucosePluginId: String,
        newManager: CGMManagerUI?,
        expectedGeneration _: UInt64?
    ) {
        updateGlucoseSource(
            cgmGlucoseSourceType: cgmGlucoseSourceType,
            cgmGlucosePluginId: cgmGlucosePluginId,
            newManager: newManager
        )
    }

    func deleteGlucoseSource(expectedGeneration _: UInt64?) async {
        await deleteGlucoseSource()
    }

    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration: UInt64?, stillCurrent: @escaping () -> Bool) {
        guard stillCurrent() else { return }
        newGlucoseFromCgmManager(newGlucose: newGlucose, expectedGeneration: expectedGeneration)
    }

    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration _: UInt64?) {
        newGlucoseFromCgmManager(newGlucose: newGlucose)
    }
}

/// Async FIFO serializer replacing blocking DispatchSemaphore.wait() across await boundaries.
private actor GlucosePipelineGate {
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    #if DEBUG
        var pendingCount: Int { waiters.count }
    #endif

    func withLock<T>(_ operation: () async throws -> T) async rethrows -> T {
        if busy {
            await withCheckedContinuation { waiters.append($0) }
        }
        busy = true
        defer {
            if waiters.isEmpty {
                busy = false
            } else {
                let next = waiters.removeFirst()
                next.resume()
            }
        }
        return try await operation()
    }
}

final class BaseFetchGlucoseManager: FetchGlucoseManager, Injectable {
    private let processQueue = DispatchQueue(label: "BaseGlucoseManager.processQueue")

    @Injected() var broadcaster: Broadcaster!
    @Injected() var glucoseStorage: GlucoseStorage!
    @Injected() var nightscoutManager: NightscoutManager!
    @Injected() var settingsManager: SettingsManager!
    @Injected() var healthKitManager: HealthKitManager!
    @Injected() var deviceDataManager: DeviceDataManager!
    @Injected() var pluginCGMManager: PluginManager!
    @Injected() var calibrationService: CalibrationService!
    @Injected() var trioAlertManager: TrioAlertManager!
    @Injected() private var deviceLogStore: DeviceLogStore!

    /// Guarded by `sensorStateLock`.
    @Persisted(key: "cgmSensorStateLog") private var sensorStateLog = CGMSensorStateLog()
    private let sensorStateLock = NSRecursiveLock()

    private var lifetime = Lifetime()
    private let timer = DispatchTimer(timeInterval: 1.minutes.timeInterval)

    struct SourceSnapshot {
        var generation: UInt64 = 0
        var type: CGMType = .none
        var pluginId = ""
        var manager: CGMManagerUI?
        var source: GlucoseSource?
    }

    private let sourceLock = NSLock()
    private var sourceState = SourceSnapshot()
    var sourceSnapshot: SourceSnapshot { sourceLock.withLock { sourceState } }
    var cgmGlucoseSourceType: CGMType {
        get { sourceSnapshot.type }
        set { sourceLock.withLock { sourceState.type = newValue } }
    }

    var cgmGlucosePluginId: String { sourceSnapshot.pluginId }
    var cgmManager: CGMManagerUI? { sourceSnapshot.manager }
    var glucoseSource: GlucoseSource? { sourceSnapshot.source }

    // Both source transitions and plist writes take this lock first. Readers
    // of the current CGM can still take sourceLock while the plist is written.
    private let managerCommitLock = NSLock()
    @PersistedProperty(key: "CGMManagerState") private var storedCGMManager: CGMManager.RawValue?
    var rawCGMManager: CGMManager.RawValue? { managerCommitLock.withLock { storedCGMManager } }

    private lazy var simulatorSource = GlucoseSimulatorSource()

    /// Enforce mutual exclusion on calls to glucoseStoreAndHeartDecision without blocking threads.
    private let glucosePipelineGate = GlucosePipelineGate()
    #if DEBUG
        func pendingGlucoseBatchesForTesting() async -> Int { await glucosePipelineGate.pendingCount }
    #endif
    private static let heartbeatGlucoseFetchTimeout: TimeInterval = 12

    var activeSourceGeneration: UInt64 { currentSourceGeneration() }
    var currentSourceGenerationForTesting: UInt64 { currentSourceGeneration() }

    private func currentSourceGeneration() -> UInt64 {
        sourceLock.withLock { sourceState.generation }
    }

    private func updateSourceState(_ generation: UInt64, _ change: (inout SourceSnapshot) -> Void) -> Bool {
        managerCommitLock.withLock {
            sourceLock.withLock {
                guard sourceState.generation == generation else { return false }
                change(&sourceState)
                return true
            }
        }
    }

    // Invalidate the old source and its generation together, before resetting
    // calibrations or calling delegates. No fetch is possible until publication.
    private func detachSource(_ previous: SourceSnapshot) -> Bool {
        let detached = updateSourceState(previous.generation) {
            $0.generation &+= 1
            $0.source = nil
            $0.manager = nil
        }
        guard detached else { return false }
        previous.manager?.cgmManagerDelegate = nil
        publishSourceStatus(nil, generation: previous.generation &+ 1)
        return true
    }

    struct ManagerWrite {
        let generation: UInt64
        let manager: CGMManagerUI?
        let rawValue: CGMManager.RawValue?

        init(_ manager: CGMManagerUI?, generation: UInt64) {
            self.generation = generation
            self.manager = manager
            // Reading plugin state may call into other queues. Do it before either lock.
            rawValue = manager?.rawValue
        }
    }

    @discardableResult
    func persistManager(_ write: ManagerWrite) -> Bool {
        let committed = managerCommitLock.withLock {
            let current = sourceSnapshot
            guard current.generation == write.generation,
                  (current.manager as AnyObject?) === (write.manager as AnyObject?) else { return false }
            storedCGMManager = write.rawValue
            return true
        }
        if committed { UserDefaults.standard.clearLegacyCGMManagerRawValue() }
        return committed
    }

    var shouldSyncToRemoteService: Bool {
        guard let cgmManager = cgmManager else {
            return true
        }
        if cgmManager is TrioPlusCGMManager { return settingsManager.settings.uploadGlucose }
        return cgmManager.shouldSyncToRemoteService
    }

    var shouldSmoothGlucose: Bool = false

    init(resolver: Resolver) {
        injectServices(resolver)
        // init at the start of the app
        sourceState.type = settingsManager.settings.cgm
        sourceState.pluginId = settingsManager.settings.cgmPluginIdentifier
        // load cgmManager
        updateGlucoseSource(
            cgmGlucoseSourceType: settingsManager.settings.cgm,
            cgmGlucosePluginId: settingsManager.settings.cgmPluginIdentifier
        )
        shouldSmoothGlucose = settingsManager.settings.smoothGlucose
        nightscoutManager.glucoseManager = self
        subscribe()
    }

    /// The function used to start the timer sync - Function of the variable defined in config
    private func subscribe() {
        timer.publisher
            .receive(on: processQueue)
            .flatMap { [self] _ -> AnyPublisher<(UInt64, [BloodGlucose]), Never> in
                debug(.nightscout, "FetchGlucoseManager timer heartbeat")
                let snapshot = self.sourceSnapshot
                let generation = snapshot.generation
                if let glucoseSource = snapshot.source {
                    return glucoseSource.fetch(self.timer).map { (generation, $0) }.eraseToAnyPublisher()
                } else {
                    return Empty(completeImmediately: true).eraseToAnyPublisher()
                }
            }
            .sink { [weak self] generation, glucose in
                guard let self else { return }
                debug(.nightscout, "FetchGlucoseManager callback sensor")
                Task {
                    await self.glucosePipelineGate.withLock {
                        guard self.currentSourceGeneration() == generation else { return }
                        let syncDate = self.glucoseStorage.syncDate()
                        do {
                            try await self.glucoseStoreAndHeartDecision(
                                syncDate: syncDate,
                                glucose: glucose,
                                generation: generation
                            )
                        } catch {
                            warning(.cgm, "Storing glucose failed", error: error)
                        }
                    }
                }
            }
            .store(in: &lifetime)
        timer.fire()
        timer.resume()

        broadcaster.register(SettingsObserver.self, observer: self)
    }

    /// Store new glucose readings from the CGM manager
    ///
    /// This function enables plugin CGM managers to send new glucose readings directly
    /// to the FetchGlucoseManager, bypassing the Combine pipeline. By bypassing the
    /// Combine pipeline CGM managers can send backfill glucose readings, which come
    /// right after a new glucose reading, typically.
    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose]) {
        newGlucoseFromCgmManager(newGlucose: newGlucose, expectedGeneration: nil)
    }

    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration: UInt64?) {
        newGlucoseFromCgmManager(newGlucose: newGlucose, expectedGeneration: expectedGeneration, stillCurrent: { true })
    }

    // A sensor session may change without replacing the CGM manager while this batch waits.
    func newGlucoseFromCgmManager(newGlucose: [BloodGlucose], expectedGeneration: UInt64?, stillCurrent: @escaping () -> Bool) {
        let generation = expectedGeneration ?? currentSourceGeneration()
        guard currentSourceGeneration() == generation, stillCurrent() else { return }
        Task { await storeCGMGlucose(newGlucose, generation: generation, stillCurrent: stillCurrent) }
    }

    func storeCGMGlucose(_ newGlucose: [BloodGlucose], generation: UInt64, stillCurrent: @escaping () -> Bool = { true }) async {
        await glucosePipelineGate.withLock {
            guard currentSourceGeneration() == generation, stillCurrent() else { return }
            let syncDate = glucoseStorage.syncDate()
            do {
                try await glucoseStoreAndHeartDecision(
                    syncDate: syncDate,
                    glucose: newGlucose,
                    generation: generation,
                    stillCurrent: stillCurrent
                )
            } catch {
                debug(.pump, "Failed to store glucose from CGM manager: \(error)")
                if currentSourceGeneration() == generation, stillCurrent(),
                   let trioPlus = sourceSnapshot.manager as? TrioPlusCGMManager {
                    let durableLast = glucoseStorage.lastGlucoseDate()
                    let expectedDelivery = trioPlus.controller.deliveryGeneration
                    let failedThrough = newGlucose.map(\.dateString).max()
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.currentSourceGeneration() == generation, stillCurrent() else { return }
                        if let expectedDelivery, !trioPlus.controller.canDeliver(expectedDelivery) { return }
                        // An older failed write must not erase a later accepted batch
                        // that is waiting on this same session's storage queue.
                        if let failedThrough, let newest = trioPlus.stateSnapshot.lastDeliveredDate,
                           newest > failedThrough { return }
                        trioPlus.controller.noteHostWriteFailure(fallbackLastGlucoseDate: durableLast)
                    }
                }
            }
        }
    }

    func fetchGlucoseForPumpHeartbeat() async {
        let snapshot = sourceSnapshot
        let cgmProvidesHeartbeat = snapshot.type == .plugin && (snapshot.manager?.providesBLEHeartbeat ?? false)
        guard !cgmProvidesHeartbeat, let source = snapshot.source else { return }
        let generation = snapshot.generation

        let readings = await Self.fetchWithTimeout(
            from: source,
            timer: timer,
            timeout: Self.heartbeatGlucoseFetchTimeout
        )
        guard let readings, readings.isNotEmpty else { return }
        await glucosePipelineGate.withLock {
            guard currentSourceGeneration() == generation else { return }
            let syncDate = glucoseStorage.syncDate()
            do {
                try await glucoseStoreAndHeartDecision(
                    syncDate: syncDate,
                    glucose: readings,
                    generation: generation,
                    triggerHeartbeat: false
                )
            } catch {
                debug(.pump, "Failed to store heartbeat glucose: \(error)")
            }
        }
    }

    static func fetchWithTimeout(
        from source: GlucoseSource,
        timer: DispatchTimer?,
        timeout: TimeInterval
    ) async -> [BloodGlucose]? {
        await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var cancellable: AnyCancellable?
            let finish: ([BloodGlucose]?) -> Void = { value in
                lock.lock()
                guard !finished else {
                    lock.unlock()
                    return
                }
                finished = true
                let sub = cancellable
                cancellable = nil
                lock.unlock()
                sub?.cancel()
                continuation.resume(returning: value)
            }
            let timeoutWork = DispatchWorkItem { finish(nil) }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
            let sub = source.fetch(timer)
                .prefix(1)
                .sink(
                    receiveCompletion: { _ in
                        timeoutWork.cancel()
                        finish(nil)
                    },
                    receiveValue: { values in
                        timeoutWork.cancel()
                        finish(values)
                    }
                )
            lock.lock()
            if finished {
                lock.unlock()
                sub.cancel()
            } else {
                cancellable = sub
                lock.unlock()
            }
        }
    }

    let cgmDisplayState = CurrentValueSubject<CgmDisplayState?, Never>(nil)
    let xDrip4iOSCGMState = CurrentValueSubject<XDrip4iOSCGMState?, Never>(nil)
    let cgmProgressHighlight = CurrentValueSubject<DeviceLifecycleProgress?, Never>(nil)
    private var cgmStatusSubscriptions = Set<AnyCancellable>()

    private func publishSourceStatus(_ glucoseSource: GlucoseSource?, generation: UInt64) {
        guard currentSourceGeneration() == generation else { return }
        // Build and cancel subscriptions outside the source lock. Emissions
        // already enqueued on main must still belong to this generation.
        var subscriptions = Set<AnyCancellable>()
        defer {
            sourceLock.withLock {
                if sourceState.generation == generation { swap(&subscriptions, &cgmStatusSubscriptions) }
            }
            subscriptions.removeAll()
        }
        let appGroupSource = glucoseSource as? AppGroupSource
        // Clear bridge metadata immediately when switching away from the app group.
        xDrip4iOSCGMState.value = appGroupSource?.xDrip4iOSCGMState.value
        appGroupSource?.xDrip4iOSCGMState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.currentSourceGeneration() == generation else { return }
                self.xDrip4iOSCGMState.value = state
            }
            .store(in: &subscriptions)
        cgmDisplayState.value = glucoseSource?.cgmDisplayState.value
        cgmProgressHighlight.value = glucoseSource?.cgmProgressHighlight.value
        guard let glucoseSource else { return }
        glucoseSource.cgmDisplayState
            .receive(on: DispatchQueue.main)
            .sink { [weak self] state in
                guard let self, self.currentSourceGeneration() == generation else { return }
                self.cgmDisplayState.value = state
            }
            .store(in: &subscriptions)
        glucoseSource.cgmProgressHighlight
            .receive(on: DispatchQueue.main)
            .sink { [weak self] progress in
                guard let self, self.currentSourceGeneration() == generation else { return }
                self.cgmProgressHighlight.value = progress
            }
            .store(in: &subscriptions)
    }

    func removeCalibrations() {
        calibrationService.removeAllCalibrations()
    }

    func reportCGMSensorObservation(_ observation: CGMSensorObservation) {
        let settings = settingsManager.settings
        guard settings.isUploadEnabled, settings.uploadCGMSensorStates else { return }
        let pending = sensorStateLock.perform { sensorStateLog.observe(observation) }
        guard let pending else { return }

        Task {
            let note = "CGM: " + pending
            if await nightscoutManager.uploadNoteTreatment(note: note) {
                debug(.nightscout, "CGM sensor state uploaded: \(note)")
            } else {
                self.sensorStateLock.perform { self.sensorStateLog.uploadFailed(pending) }
                warning(.nightscout, "CGM sensor state upload failed, will retry: \(note)")
            }
        }
    }

    func startCGMSensorSession(startedAt: Date) {
        sensorStateLock.perform { sensorStateLog.startSensor(startedAt: startedAt) }
    }

    @MainActor func deleteGlucoseSource() async {
        await deleteGlucoseSource(expectedGeneration: nil)
    }

    @MainActor func deleteGlucoseSource(expectedGeneration: UInt64?) async {
        let previous = sourceSnapshot
        if let expectedGeneration, previous.generation != expectedGeneration { return }
        guard detachSource(previous) else { return }
        persistManager(ManagerWrite(nil, generation: previous.generation &+ 1))
        settingsManager.settings.cgm = cgmDefaultModel.type
        settingsManager.settings.cgmPluginIdentifier = cgmDefaultModel.id
        updateGlucoseSource(
            cgmGlucoseSourceType: cgmDefaultModel.type,
            cgmGlucosePluginId: cgmDefaultModel.id
        )
    }

    func saveConfigManager() {
        let snapshot = sourceSnapshot
        guard let cgmM = snapshot.manager,
              persistManager(ManagerWrite(cgmM, generation: snapshot.generation)) else { return }

        // The user controls Nightscout upload in Trio when the plugin has no such switch.
        if !(cgmM is TrioPlusCGMManager) {
            settingsManager.settings.uploadGlucose = cgmM.shouldSyncToRemoteService
        }
    }

    private func updateManagerUnits(_ manager: CGMManagerUI?) {
        let units = settingsManager.settings.units
        let managerName = cgmManager.map { "\(type(of: $0))" } ?? "nil"
        let loopkitUnits: LoopUnit = units == .mgdL ? .milligramsPerDeciliter : .millimolesPerLiter
        debug(.cgm, "\(managerName) units set to \(loopkitUnits.unitString)")
        manager?.unitDidChange(to: loopkitUnits)
    }

    func updateGlucoseSource(cgmGlucoseSourceType: CGMType, cgmGlucosePluginId: String, newManager: CGMManagerUI?) {
        updateGlucoseSource(
            cgmGlucoseSourceType: cgmGlucoseSourceType,
            cgmGlucosePluginId: cgmGlucosePluginId,
            newManager: newManager,
            expectedGeneration: nil
        )
    }

    func updateGlucoseSource(
        cgmGlucoseSourceType: CGMType,
        cgmGlucosePluginId: String,
        newManager: CGMManagerUI?,
        expectedGeneration: UInt64?
    ) {
        let previous = sourceSnapshot
        let configChanged = previous.type != cgmGlucoseSourceType || previous.pluginId != cgmGlucosePluginId
        let managerChanged = newManager.map { ($0 as AnyObject) !== (previous.manager as AnyObject?) } ?? false
        if let expectedGeneration {
            // A plugin callback can refresh its manager, never install a different
            // source if the settings UI has already started switching to it.
            guard previous.generation == expectedGeneration, !configChanged, !managerChanged else { return }
        }

        var generation = previous.generation
        if configChanged || managerChanged {
            guard detachSource(previous) else { return }
            generation &+= 1
            if configChanged {
                info(
                    .cgm,
                    "Glucose source changed to \(cgmGlucoseSourceType.rawValue)\(cgmGlucosePluginId.isEmpty ? "" : ", \(cgmGlucosePluginId)")"
                )
                persistManager(ManagerWrite(nil, generation: generation))
            }
            removeCalibrations()
            if previous.manager is TrioPlusCGMManager || newManager is TrioPlusCGMManager {
                Self.notifySensorChange()
            }
            let configured = updateSourceState(generation) {
                $0.type = cgmGlucoseSourceType
                $0.pluginId = cgmGlucosePluginId
                $0.manager = newManager
            }
            guard configured else { return }
        }

        // PluginSource also passes the current instance on a state update. Persist its
        // state without clearing calibrations. Sensor starts have their own reset.
        if let manager = newManager {
            guard persistManager(ManagerWrite(manager, generation: generation)) else { return }
        } else if cgmGlucoseSourceType == .plugin, cgmManager == nil, let rawCGMManager {
            let manager = cgmManagerFromRawValue(rawCGMManager)
            guard updateSourceState(generation, { $0.manager = manager }) else { return }
            guard persistManager(ManagerWrite(manager, generation: generation)) else { return }
            updateManagerUnits(manager)
        } else {
            saveConfigManager()
        }

        guard generation == currentSourceGeneration() else { return }
        if configChanged || managerChanged || previous.source == nil {
            let source: GlucoseSource?
            switch cgmGlucoseSourceType {
            case .none:
                source = nil
            case .xdrip:
                source = AppGroupSource(from: "xDrip", cgmType: .xdrip)
            case .nightscout:
                source = nightscoutManager
            case .simulator:
                source = simulatorSource
            case .plugin:
                source = PluginSource(
                    glucoseStorage: glucoseStorage,
                    glucoseManager: self,
                    deviceLogStore: deviceLogStore
                )
            }
            guard updateSourceState(generation, { $0.source = source }) else { return }
            publishSourceStatus(source, generation: generation)
        }

        // Only an active plugin CGM with its own BLE connection can wake the app; otherwise the pump must heartbeat
        let cgmProvidesHeartbeat = cgmGlucoseSourceType == .plugin && (cgmManager?.providesBLEHeartbeat ?? false)
        deviceDataManager.updateCGMHeartbeatCapability(providesBLEHeartbeat: cgmProvidesHeartbeat)
    }

    /// Upload cgmManager from raw value
    func cgmManagerFromRawValue(_ rawValue: [String: Any]) -> CGMManagerUI? {
        guard let rawState = rawValue["state"] as? CGMManager.RawStateValue,
              let Manager = pluginCGMManager.getCGMManagerTypeByIdentifier(cgmGlucosePluginId)
        else {
            return nil
        }
        return Manager.init(rawState: rawState)
    }

    private func glucoseStoreAndHeartDecision(
        syncDate: Date,
        glucose: [BloodGlucose],
        generation: UInt64,
        triggerHeartbeat: Bool = true,
        stillCurrent: @escaping () -> Bool = { true }
    ) async throws {
        func isCurrent() -> Bool { self.currentSourceGeneration() == generation && stillCurrent() }
        // Keep the original session predicate through a suspended Core Data write.
        // Other CGMs retain their normal write semantics.
        let consent: (() -> Bool)? = sourceSnapshot.manager is TrioPlusGS1CGMManager ? isCurrent : nil
        // calibration add if required only for sensor
        let newGlucose = overcalibrate(entries: glucose.filter { $0.sgv != nil })
        // A swap during syncDate() or calibration must not mix two sensors.
        guard isCurrent() else { return }

        var filteredByDate: [BloodGlucose] = []
        var filtered: [BloodGlucose] = []

        // Start background task
        var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
        backgroundTaskID = startBackgroundTask(withName: "Glucose Store and Heartbeat Decision")
        defer {
            endBackgroundTaskSafely(&backgroundTaskID, taskName: "Glucose Store and Heartbeat Decision")
        }

        // Check if sensor emitted calibrations
        let calibrations = glucose.filter { $0.mbg != nil }
        if calibrations.isNotEmpty {
            debug(.cgm, "Storing \(calibrations.count) calibrations")
            guard isCurrent() else { return }
            try await GS1WriteConsent.$isCurrent.withValue(consent) {
                try await self.glucoseStorage.storeGlucose(calibrations)
            }
            guard isCurrent() else { return }
        }

        guard newGlucose.isNotEmpty else {
            return
        }

        let backfillGlucose = newGlucose.filter { $0.dateString <= syncDate }
        if backfillGlucose.isNotEmpty {
            debug(.cgm, "Backfilling \(backfillGlucose.count) glucose readings")
            do {
                guard isCurrent() else { return }
                try await GS1WriteConsent.$isCurrent.withValue(consent) {
                    try await self.glucoseStorage.backfillGlucose(backfillGlucose)
                }
            } catch {
                warning(.cgm, "Backfilling glucose failed", error: error)
            }
            guard isCurrent() else { return }
        }

        filteredByDate = newGlucose.filter { $0.dateString > syncDate }
        filtered = glucoseStorage.filterTooFrequentGlucose(filteredByDate, at: syncDate)
        if filtered.count < filteredByDate.count {
            debug(
                .cgm,
                "Skipped \(filteredByDate.count - filtered.count) glucose readings too close to last CGM reading at \(syncDate)"
            )
        }

        guard filtered.isNotEmpty else {
            return
        }
        debug(.cgm, "Storing \(filtered.count) new glucose readings")

        // Let an in-flight write finish. Do not start another side effect for
        // a source or sensor session that was replaced while storage was suspended.
        guard isCurrent() else { return }
        try await GS1WriteConsent.$isCurrent.withValue(consent) {
            try await self.glucoseStorage.storeGlucose(filtered)
        }
        guard isCurrent() else { return }

        if settingsManager.settings.smoothGlucose {
            let smoothingContext = CoreDataStack.shared.newTaskContext()
            smoothingContext.name = "smoothingGlucose"
            await applyGlucoseSmoothing(context: smoothingContext, generation: generation, stillCurrent: stillCurrent)
        }

        // Read timing from the same generation, including after smoothing.
        let snapshot = sourceSnapshot
        guard snapshot.generation == generation, stillCurrent() else { return }
        let interval = snapshot.manager?.expectedGlucoseSampleInterval
        let lastReadingDate = filtered.map(\.dateString).max()
        guard isCurrent() else { return }
        deviceDataManager.updatePumpBLEHeartbeat(
            lastCGMReadingDate: lastReadingDate,
            expectedCGMReadingInterval: interval
        )

        if triggerHeartbeat {
            guard isCurrent() else { return }
            deviceDataManager.heartbeat(date: Date())
        }

        TelemetryClient.shared.checkAndSendIfOverdueInBackground()
    }

    func sourceInfo() -> [String: Any]? {
        glucoseSource?.sourceInfo()
    }

    private func overcalibrate(entries: [BloodGlucose]) -> [BloodGlucose] {
        guard let calibrate = calibrationService?.calibrationSnapshot() else { return entries }
        return entries.map { entry in
            var entry = entry
            guard let glucose = entry.glucose, let sgv = entry.sgv else { return entry }
            entry.glucose = Int(calibrate(glucose))
            entry.sgv = Int(calibrate(sgv))
            return entry
        }
    }
}

extension FetchGlucoseManager {
    /// Dispatches given `functionToInvoke` to the CGM manager's queue (if any).
    func performOnCGMManagerQueue(_ functionToInvoke: @escaping () -> Void) {
        // If a CGM manager exists and it defines a delegate queue, use it
        if let cgmManager = self.cgmManager,
           let managerQueue = cgmManager.delegateQueue
        {
            managerQueue.async {
                functionToInvoke()
            }
        } else {
            // If there's no cgmManager or no queue, just run the block immediately
            // This possibly executes `functionToInvoke` on main thread
            functionToInvoke()
        }
    }
}

extension CGMManager {
    typealias RawValue = [String: Any]

    var rawValue: [String: Any] {
        [
            "managerIdentifier": pluginIdentifier,
            "state": rawState
        ]
    }
}

extension BaseFetchGlucoseManager: SettingsObserver {
    /// Smooth glucose data when smoothing is turned on.
    func settingsDidChange(_: TrioSettings) {
        let smoothingWasEnabled = shouldSmoothGlucose
        let smoothingIsEnabled = settingsManager.settings.smoothGlucose
        shouldSmoothGlucose = smoothingIsEnabled

        guard smoothingIsEnabled, !smoothingWasEnabled else { return }

        let generation = currentSourceGeneration()
        let revision = Self.smoothingRevision()
        processQueue.async { [weak self] in
            guard let self else { return }
            Task {
                await self.glucosePipelineGate.withLock {
                    let context = CoreDataStack.shared.newTaskContext()
                    context.name = "applyGlucoseSmoothing"
                    await self.applyGlucoseSmoothing(context: context, generation: generation, revision: revision)
                }
            }
        }
    }
}

extension BaseFetchGlucoseManager {
    func fetchGlucose(context: NSManagedObjectContext) async throws -> [NSManagedObjectID] {
        // 34 h (24 h + 10 h maximum DIA), the history AndroidAPS feeds its smoother.
        let timePredicate = NSPredicate.predicateForThirtyFourHoursAgo
        let manualPredicate = NSPredicate.cgmGlucose
        let datePredicate = NSPredicate(format: "date != nil")

        let compoundPredicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            timePredicate,
            manualPredicate,
            datePredicate
        ])

        let results = try await CoreDataStack.shared.fetchEntitiesAsync(
            ofType: GlucoseStored.self,
            onContext: context,
            // Newest first so the cap keeps the most recent; reversed below. 500 covers 34 h at 5-min spacing
            // (408 readings); a 1-min CGM gets its newest 8 h.
            predicate: compoundPredicate,
            key: "date",
            ascending: false,
            fetchLimit: 500
        )

        guard let glucoseArray = results as? [GlucoseStored] else {
            throw CoreDataError.fetchError(function: #function, file: #file)
        }

        return Array(glucoseArray.map(\.objectID).reversed())
    }

    /// Writes the UKF's values to `smoothedGlucose` and logs them beside the exponential smoother's for
    /// comparison. UI and alerts keep using `glucose`.
    func applyGlucoseSmoothing(context: NSManagedObjectContext, generation: UInt64? = nil,
                               revision: UInt64? = nil, stillCurrent: @escaping () -> Bool = { true }) async {
        let startTime = Date()
        let expected = revision ?? Self.smoothingRevision()
        do {
            let objectIDs = try await fetchGlucose(context: context)

            try await context.perform {
                if let generation, self.currentSourceGeneration() != generation { return }
                let glucoseReadings = objectIDs.compactMap {
                    context.object(with: $0) as? GlucoseStored
                }
                guard !glucoseReadings.isEmpty else { return }
                let valid = { (generation == nil || self.currentSourceGeneration() == generation) && stillCurrent() }
                // This background context is dedicated to a single smoothing pass.
                defer { if context.hasChanges { context.rollback() } }
                try Self.applySmoothingAndStore(glucoseReadings: glucoseReadings, revision: expected, stillCurrent: valid) {
                    try context.save()
                }
            }

            let duration = Date().timeIntervalSince(startTime)
            debug(.cgm, String(format: "Glucose smoothing took %.3f s", duration))
        } catch {
            warning(.cgm, "Glucose smoothing failed", error: error)
        }
    }

    /// The UKF keeps learned state across cycles (as AAPS does), so one shared instance, serialised by
    /// `smootherLock` and saved under `ukfStateKey` so it survives a restart.
    // Serialize smoothing passes without blocking sensor-change notifications during a store write.
    private static let smoothingPassLock = NSLock()
    private static let smootherLock = NSLock()
    private static var resetRevision: UInt64 = 0
    private static let ukfStateKey = "adaptiveSmoothing.ukfPersistedState"
    private static let ukfPendingResetKey = "adaptiveSmoothing.ukfPendingSensorChange"
    /// Set from the CGM sensor-start path; the next pass resets learning, as AAPS does on SENSOR_CHANGE.
    private static var pendingSensorChange = false
    private static var didRestoreUkfState = false
    private static var sharedSmoother = makeSharedSmoother()

    private static func makeSharedSmoother() -> UnscentedKalmanFilter {
        UnscentedKalmanFilter(sensorChangedSinceLastCall: {
            pendingSensorChange || UserDefaults.standard.bool(forKey: ukfPendingResetKey)
        })
    }

    static func smoothingRevision() -> UInt64 {
        smootherLock.lock()
        defer { smootherLock.unlock() }
        return resetRevision
    }

    static func notifySensorChange() {
        smootherLock.lock()
        resetRevision &+= 1
        pendingSensorChange = true
        UserDefaults.standard.removeObject(forKey: ukfStateKey)
        UserDefaults.standard.set(true, forKey: ukfPendingResetKey)
        smootherLock.unlock()
    }

    /// Clean-start smoother with no persisted state, for test isolation.
    static func resetSharedSmoother() {
        smootherLock.lock()
        resetRevision &+= 1
        sharedSmoother = makeSharedSmoother()
        pendingSensorChange = false
        didRestoreUkfState = true
        UserDefaults.standard.removeObject(forKey: ukfStateKey)
        UserDefaults.standard.removeObject(forKey: ukfPendingResetKey)
        smootherLock.unlock()
    }

    #if DEBUG
        static func simulateProcessRestartForUkfTesting() {
            smootherLock.lock()
            resetRevision &+= 1
            sharedSmoother = makeSharedSmoother()
            pendingSensorChange = false
            didRestoreUkfState = false
            smootherLock.unlock()
        }
    #endif

    /// `data` is oldest-first. Runs on the context queue; static to avoid capturing self.
    #if DEBUG
        static func applySmoothingAndStore(glucoseReadings data: [GlucoseStored]) {
            applySmoothingAndStore(glucoseReadings: data, revision: smoothingRevision(), stillCurrent: { true }, save: {})
        }
    #endif

    private static func applySmoothingAndStore(
        glucoseReadings data: [GlucoseStored], revision: UInt64, stillCurrent: () -> Bool, save: () throws -> Void
    ) rethrows {
        smoothingPassLock.lock()
        defer { smoothingPassLock.unlock() }
        let exponential = ExponentialSmoother.smooth(values: data.map { Int($0.glucose) }, dates: data.map(\.date))
        guard let ukf = ukfSmoothed(data, revision: revision, stillCurrent: stillCurrent) else { return }
        var committed = false
        defer {
            smootherLock.lock()
            if let state = ukf.state {
                if committed, resetRevision == ukf.revision, let encoded = try? JSONEncoder().encode(state) {
                    UserDefaults.standard.set(encoded, forKey: ukfStateKey)
                    pendingSensorChange = false
                    UserDefaults.standard.removeObject(forKey: ukfPendingResetKey)
                } else {
                    // Discard the failed pass, including its non-persisted innovation windows.
                    // A concurrent sensor change owns the pending reset and must survive.
                    sharedSmoother = makeSharedSmoother()
                    didRestoreUkfState = false
                }
            }
            smootherLock.unlock()
        }
        guard stillCurrent() else { return }

        for (stored, value) in zip(data, ukf.values) {
            // A 38 holds no smoothed value, clearing one an earlier build wrote, so oref reads the raw error value
            if stored.glucose == 38 {
                stored.smoothedGlucose = nil
                continue
            }
            guard let value else { continue }
            stored.smoothedGlucose = value as NSDecimalNumber
        }

        smootherLock.lock()
        let current = resetRevision == ukf.revision
        smootherLock.unlock()
        guard current, stillCurrent() else { return }
        try save()
        committed = true

        func describe(_ values: [Decimal?]) -> String {
            guard let now = values.last ?? nil else { return "nil" }
            let previous = values.count > 1 ? values[values.count - 2] : nil
            return "\(now)" + (previous.map { " (delta \(now - $0))" } ?? "")
        }
        debug(
            .cgm,
            "Smoothing in mg/dL (ukf feeds oref): raw=\(data.last.map { Int($0.glucose) } ?? 0) " +
                "exponential=\(describe(exponential)) ukf=\(describe(ukf.values)) " +
                "ukfWindow=\(ukf.windowCount) points learnedR=\(String(format: "%.1f", ukf.learnedR)) (mg/dL)²" +
                (ukf.didReset ? " ukfLearningReset" : "")
        )
    }

    /// UKF values aligned with `data` (oldest-first): nil for rows before the newest gap of 12 min or
    /// more or the newest 38, floored raw while fewer than 4 readings follow it (as the exponential
    /// smoother does).
    private static func ukfSmoothed(_ data: [GlucoseStored], revision: UInt64, stillCurrent: () -> Bool)
        -> (values: [Decimal?], windowCount: Int, learnedR: Double, didReset: Bool,
            state: UnscentedKalmanFilter.PersistedState?, revision: UInt64)?
    {
        let minimumSmoothedGlucose: Decimal = 39
        let timestamps = data.map { $0.date.map { Int64($0.timeIntervalSince1970 * 1000) } }
        let newestFirst = zip(data, timestamps).reversed().compactMap { stored, ts in
            ts.map { InMemoryGlucoseValue(timestamp: $0, value: Double(stored.glucose)) }
        }
        let window = GlucoseBucketing.recentWindow(newestFirst)
        var values = [Decimal?](repeating: nil, count: data.count)

        smootherLock.lock()
        defer { smootherLock.unlock() }
        guard revision == resetRevision, stillCurrent() else { return nil }
        if !didRestoreUkfState {
            if let saved = UserDefaults.standard.data(forKey: ukfStateKey),
               let state = try? JSONDecoder().decode(UnscentedKalmanFilter.PersistedState.self, from: saved)
            {
                sharedSmoother.restore(state)
            }
            didRestoreUkfState = true
        }

        // A merge keeps the newest timestamp, so absorbed rows sit up to 2 min before the oldest point.
        guard let oldest = window.last?.timestamp else {
            return (values, 0, sharedSmoother.persistedState.learnedR, false, nil, resetRevision)
        }
        let cutoff = oldest - 2 * 60000
        let rows = data.indices.filter { (timestamps[$0] ?? .min) >= cutoff && data[$0].glucose > 38 }

        // Count stored readings, as the exponential smoother does, not merged points.
        guard rows.count >= 4 else {
            for i in rows { values[i] = max(Decimal(Int(data[i].glucose)), minimumSmoothedGlucose) }
            return (values, window.count, sharedSmoother.persistedState.learnedR, false, nil, resetRevision)
        }

        let sessionBefore = sharedSmoother.persistedState.sensorSessionId
        let grid = sharedSmoother.smooth(window)
        let state = sharedSmoother.persistedState

        for i in rows {
            guard let ts = timestamps[i], let s = GlucoseBucketing.interpolatedSmoothed(at: ts, grid: grid) else { continue }
            values[i] = max(Decimal(s).rounded(toPlaces: 0), minimumSmoothedGlucose)
        }
        return (values, window.count, state.learnedR, state.sensorSessionId != sessionBefore, state, resetRevision)
    }
}
