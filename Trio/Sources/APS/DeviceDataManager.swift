import Combine
import CoreData
import Foundation
import HealthKit
import LoopKit
import LoopKitUI
import MedtrumKit
import MockKit
import MockKitUI
import OmnipodKit
import ShareClient
import SwiftDate
import Swinject
import UserNotifications

protocol DeviceDataManager {
    var pumpManager: PumpManagerUI? { get set }
    var bluetoothManager: BluetoothStateManager { get }
    var loopInProgress: Bool { get set }
    var pumpDisplayState: CurrentValueSubject<PumpDisplayState?, Never> { get }
    var recommendsLoop: PassthroughSubject<Void, Never> { get }
    var bolusTrigger: CurrentValueSubject<BolusStatus, Never> { get }
    var manualTempBasal: PassthroughSubject<Bool, Never> { get }
    var scheduledBasal: PassthroughSubject<Bool?, Never> { get }
    var suspended: PassthroughSubject<Bool, Never> { get }
    var errorSubject: PassthroughSubject<Error, Never> { get }
    var pumpName: CurrentValueSubject<String, Never> { get }
    var pumpExpiresAtDate: CurrentValueSubject<Date?, Never> { get }
    var pumpActivatedAtDate: CurrentValueSubject<Date?, Never> { get }

    func heartbeat(date: Date)
    func updatePumpBLEHeartbeat(lastCGMReadingDate: Date?, expectedCGMReadingInterval: TimeInterval?)
    func updateCGMHeartbeatCapability(providesBLEHeartbeat: Bool)
    func createBolusProgressReporter() -> DoseProgressReporter?
    var alertHistoryStorage: AlertHistoryStorage! { get }
}

private let accessLock = NSRecursiveLock(label: "BaseDeviceDataManager.accessLock")

final class BaseDeviceDataManager: DeviceDataManager, Injectable {
    private let processQueue = DispatchQueue.markedQueue(label: "BaseDeviceDataManager.processQueue", qos: .userInitiated)
    @Injected() private var pumpHistoryStorage: PumpHistoryStorage!
    @Injected() var alertHistoryStorage: AlertHistoryStorage!
    @Injected() private var storage: FileStorage!
    @Injected() private var broadcaster: Broadcaster!
    @Injected() private var glucoseStorage: GlucoseStorage!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var bluetoothProvider: BluetoothStateManager!
    @Injected() private var trioAlertManager: TrioAlertManager!
    // lazy to avoid circular dependency (NightscoutManager → PumpHistoryStorage)
    private var resolver: Resolver?
    private let coreDataStack: CoreDataStack
    // serializes event batches: a PM may report again before the prior store finished
    private var pumpEventsTask: Task<Void, Never>?

    @Persisted(key: "BaseDeviceDataManager.lastEventDate") var lastEventDate: Date? = nil
    @SyncAccess(lock: accessLock) @Persisted(key: "BaseDeviceDataManager.lastHeartBeatTime") var lastHeartBeatTime: Date =
        .distantPast

    let recommendsLoop = PassthroughSubject<Void, Never>()
    let bolusTrigger = CurrentValueSubject<BolusStatus, Never>(.noBolus)
    let errorSubject = PassthroughSubject<Error, Never>()
    let pumpNewStatus = PassthroughSubject<Void, Never>()
    let manualTempBasal = PassthroughSubject<Bool, Never>()
    let scheduledBasal = PassthroughSubject<Bool?, Never>()
    let suspended = PassthroughSubject<Bool, Never>()

    @SyncAccess private var pumpUpdateCancellable: AnyCancellable?
    private var pumpDataUpdateInProgress = false
    private var pumpUpdatePromise: Future<Bool, Never>.Promise?
    private var pumpDataBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @SyncAccess var loopInProgress: Bool = false

    var pumpManager: PumpManagerUI? {
        get { accessLock.withLock { pumpManagerValue } }
        set { accessLock.withLock { pumpManagerValue = newValue } }
    }

    private var pumpManagerValue: PumpManagerUI? {
        didSet {
            if let oldValue = oldValue {
                trioAlertManager?.unregister(managerIdentifier: oldValue.pluginIdentifier)
            }
            if let pumpManager = pumpManagerValue {
                if let walnut = pumpManager as? WalnutPumpManager {
                    walnut.trioBasalScheduleProvider = { [weak self] in
                        guard let self else { return nil }
                        let entries = self.storage.retrieve(
                            OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self
                        ) ?? [BasalProfileEntry](from: OpenAPS.defaults(for: OpenAPS.Settings.basalProfile)) ?? []
                        guard !entries.isEmpty else { return nil }
                        return BasalRateSchedule(dailyItems: entries.map {
                            RepeatingScheduleValue(startTime: TimeInterval($0.minutes * 60), value: Double($0.rate))
                        })
                    }
                }
                pumpManager.pumpManagerDelegate = self
                pumpManager.delegateQueue = processQueue

                // Re-apply the latest CGM-aligned heartbeat request to a freshly set pump
                if let heartbeatRequest = lastPumpHeartbeatRequest {
                    pumpManager.setBLEHeartbeatRequest(heartbeatRequest)
                }

                trioAlertManager?.register(responder: pumpManager, for: pumpManager.pluginIdentifier)
                trioAlertManager?.register(soundVendor: pumpManager, for: pumpManager.pluginIdentifier)

                /// Since the pump manager has been successfully instantiated from its saved state,
                /// copy its rawValue to rawPumpManager which will be saved to persistant storage.
                rawPumpManager = pumpManager.rawValue
                UserDefaults.standard.clearLegacyPumpManagerRawValue()

                pumpDisplayState.value = PumpDisplayState(name: pumpManager.localizedTitle, image: pumpManager.smallImage)
                pumpName.send(pumpManager.localizedTitle)

                var modifiedPreferences = settingsManager.preferences
                let bolusIncrement = Decimal(
                    pumpManager.supportedBolusVolumes.first ??
                        Double(
                            settingsManager.preferences
                                .bolusIncrement
                        )
                )
                modifiedPreferences
                    .bolusIncrement = bolusIncrement > 0 ? bolusIncrement : 0.1
                storage.save(modifiedPreferences, as: OpenAPS.Settings.preferences)

                // Ensure the pump manager's delivery limits always reflect the user's
                // current settings. Without this, the active pump manager instance
                // may use a stale or default value from deserialized state
                // — silently rejecting temp basals that oref correctly
                // determines are within the user's configured maxBasal.
                let pumpSettings = settingsManager.pumpSettings
                let deliveryLimits = DeliveryLimits(
                    maximumBasalRate: HKQuantity(unit: .internationalUnitsPerHour, doubleValue: Double(pumpSettings.maxBasal)),
                    maximumBolus: HKQuantity(unit: .internationalUnit(), doubleValue: Double(pumpSettings.maxBolus))
                )

                processQueue.async {
                    pumpManager.syncDeliveryLimits(limits: deliveryLimits) { result in
                        if case let .failure(error) = result {
                            debug(.deviceManager, "syncDeliveryLimits on pump manager init failed: \(error)")
                        }
                    }
                }

                if let medtrumPump = pumpManager as? MedtrumPumpManager {
                    // Medtrum's state.patchExpiresAt is actually lifespan + grace
                    // keeping this in line with omnipod, we will use just the lifetime
                    // i.e., state.patchGracePeriodFrom
                    guard let endTime = medtrumPump.state.patchGracePeriodFrom else {
                        pumpExpiresAtDate.send(nil)
                        return
                    }
                    pumpExpiresAtDate.send(endTime)

                    switch medtrumPump.state.expiryMode {
                    case .default:
                        pumpActivatedAtDate.send(nil)
                    case .extended:
                        pumpActivatedAtDate.send(medtrumPump.state.patchActivatedAt)
                    }
                }
                if let omni = pumpManager as? OmniPumpManager {
                    guard let endTime = omni.state.podState?.expiresAt else {
                        pumpExpiresAtDate.send(nil)
                        return
                    }
                    pumpExpiresAtDate.send(endTime)
                }
                if let simulatorPump = pumpManager as? MockPumpManager {
                    pumpDisplayState.value = PumpDisplayState(name: simulatorPump.localizedTitle, image: simulatorPump.smallImage)
                    pumpName.send(simulatorPump.localizedTitle)
                    storage.save(Decimal(simulatorPump.pumpReservoirCapacity), as: OpenAPS.Monitor.reservoir)
                    DispatchQueue.main.async {
                        self.broadcaster.notify(PumpReservoirObserver.self, on: .main) {
                            $0.pumpReservoirDidChange(Decimal(simulatorPump.state.reservoirUnitsRemaining))
                        }
                    }
                    // Seed the battery row so the simulator shows one before its first status
                    // update; `pumpManager(_:didUpdate:oldStatus:)` keeps it current from here.
                    storeBatteryStatus(simulatorPump.status)
                }
            } else {
                pumpDisplayState.value = nil
                pumpExpiresAtDate.send(nil)
                pumpActivatedAtDate.send(nil)
                pumpName.send("")
                // Reset bolusIncrement setting to default value, which is 0.1 U
                var modifiedPreferences = settingsManager.preferences
                modifiedPreferences.bolusIncrement = 0.1
                storage.save(modifiedPreferences, as: OpenAPS.Settings.preferences)
                // Remove OpenAPS_Battery entries
                Task {
                    let context = coreDataStack.newTaskContext()
                    context.name = "deleteBatteryEntries"
                    await context.perform {
                        let fetchRequest: NSFetchRequest<OpenAPS_Battery> = OpenAPS_Battery.fetchRequest()

                        do {
                            let batteryEntries = try context.fetch(fetchRequest)

                            for entry in batteryEntries {
                                context.delete(entry)
                            }

                            guard context.hasChanges else { return }
                            try context.save()

                        } catch {
                            debug(.deviceManager, "Failed to delete OpenAPS_Battery entries: \(error)")
                        }
                    }
                }
            }
        }
    }

    @PersistedProperty(key: "PumpManagerState") var rawPumpManager: PumpManager.RawValue?

    @SyncAccess private var lastPumpHeartbeatRequest: PumpHeartbeatRequest?
    @SyncAccess private var cgmProvidesBLEHeartbeat = false
    private var appActiveCancellable: AnyCancellable?

    var bluetoothManager: BluetoothStateManager { bluetoothProvider }

    var hasBLEHeartbeat: Bool {
        (pumpManager as? MockPumpManager) == nil
    }

    let pumpDisplayState = CurrentValueSubject<PumpDisplayState?, Never>(nil)
    let pumpExpiresAtDate = CurrentValueSubject<Date?, Never>(nil)
    let pumpActivatedAtDate = CurrentValueSubject<Date?, Never>(nil)
    let pumpName = CurrentValueSubject<String, Never>("Pump")

    init(resolver: Resolver, coreDataStack: CoreDataStack = .shared) {
        self.resolver = resolver
        self.coreDataStack = coreDataStack
        injectServices(resolver)
        setupPumpManager()
        UIDevice.current.isBatteryMonitoringEnabled = true

        // Refresh the pump's heartbeat schedule on foreground, matching Loop's didBecomeActive
        appActiveCancellable = Foundation.NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.updatePumpBLEHeartbeat(
                    lastCGMReadingDate: self.glucoseStorage.lastGlucoseDate(),
                    expectedCGMReadingInterval: self.lastPumpHeartbeatRequest?.expectedCGMReadingInterval
                )
            }
    }

    func setupPumpManager() {
        let shouldArmHeartbeat: Bool = accessLock.withLock {
            let saved = rawPumpManager ?? UserDefaults.standard.legacyPumpManagerRawValue
            pumpManager = saved.flatMap { pumpManagerFromRawValue($0) }
            return pumpManager != nil && !cgmProvidesBLEHeartbeat
        }
        if shouldArmHeartbeat {
            updatePumpBLEHeartbeat(
                lastCGMReadingDate: glucoseStorage.lastGlucoseDate(),
                expectedCGMReadingInterval: lastPumpHeartbeatRequest?.expectedCGMReadingInterval
            )
        }
    }

    func createBolusProgressReporter() -> DoseProgressReporter? {
        pumpManager?.createBolusProgressReporter(reportingOn: processQueue)
    }

    func updateCGMHeartbeatCapability(providesBLEHeartbeat: Bool) {
        cgmProvidesBLEHeartbeat = providesBLEHeartbeat
        // A CGM with its own heartbeat relieves the pump; retract any standing request
        if providesBLEHeartbeat {
            lastPumpHeartbeatRequest = nil
            pumpManager?.setBLEHeartbeatRequest(nil)
        } else if lastPumpHeartbeatRequest == nil {
            updatePumpBLEHeartbeat(
                lastCGMReadingDate: glucoseStorage.lastGlucoseDate(),
                expectedCGMReadingInterval: nil
            )
        }
    }

    func updatePumpBLEHeartbeat(lastCGMReadingDate: Date?, expectedCGMReadingInterval: TimeInterval?) {
        guard !cgmProvidesBLEHeartbeat else {
            lastPumpHeartbeatRequest = nil
            pumpManager?.setBLEHeartbeatRequest(nil)
            return
        }
        // Tell the pump when the next CGM reading is due so it can align its BLE heartbeat (LoopKit#599)
        let request = PumpHeartbeatRequest(
            lastCGMReadingDate: lastCGMReadingDate,
            expectedCGMReadingInterval: expectedCGMReadingInterval ?? .minutes(5)
        )
        lastPumpHeartbeatRequest = request
        pumpManager?.setBLEHeartbeatRequest(request)
    }

    func heartbeat(date: Date) {
        guard pumpUpdateCancellable == nil else {
            warning(.deviceManager, "Pump updating already in progress. Skip updating.")
            return
        }

        guard !loopInProgress else {
            warning(.deviceManager, "Loop in progress. Skip updating.")
            return
        }

        func update(_: Future<Bool, Never>.Promise?) {}

        processQueue.safeSync {
            guard !pumpDataUpdateInProgress else { return }
            pumpDataUpdateInProgress = true
            lastHeartBeatTime = date
            updatePumpData()
        }
    }

    private func updatePumpData() {
        guard let pumpManager = pumpManager else {
            debug(.deviceManager, "Pump is not set, skip updating")
            updateUpdateFinished(false)
            return
        }

        debug(.deviceManager, "Start updating the pump data")
        processQueue.safeSync {
            endBackgroundTaskSafely(&pumpDataBackgroundTaskID, taskName: "Pump Data Update")
            pumpDataBackgroundTaskID = startBackgroundTask(withName: "Pump Data Update")
            pumpManager.ensureCurrentPumpData { [weak self] _ in
                guard let self else { return }
                self.processQueue.async {
                    guard self.pumpManager === pumpManager else {
                        self.pumpDataUpdateInProgress = false
                        endBackgroundTaskSafely(&self.pumpDataBackgroundTaskID, taskName: "Pump Data Update")
                        return
                    }
                    debug(.deviceManager, "Pump data updated.")
                    self.updateUpdateFinished(true)
                }
            }
        }
    }

    private func updateUpdateFinished(_ recommendsLoop: Bool) {
        pumpDataUpdateInProgress = false
        pumpUpdateCancellable = nil
        pumpUpdatePromise = nil
        if !recommendsLoop {
            warning(.deviceManager, "Loop recommendation time out or got error. Trying to loop right now.")
        }
        self.recommendsLoop.send()
        endBackgroundTaskSafely(&pumpDataBackgroundTaskID, taskName: "Pump Data Update")
    }

    public func pumpManagerTypeByIdentifier(_ identifier: String) -> PumpManagerUI.Type? {
        DeviceCatalog.pumpManagersByIdentifier[identifier]
    }

    private func pumpManagerFromRawValue(_ rawValue: [String: Any]) -> PumpManagerUI? {
        guard let rawState = rawValue["state"] as? PumpManager.RawStateValue,
              let Manager = pumpManagerTypeFromRawValue(rawValue)
        else {
            return nil
        }

        return Manager.init(rawState: rawState) as? PumpManagerUI
    }

    private func pumpManagerTypeFromRawValue(_ rawValue: [String: Any]) -> PumpManager.Type? {
        guard let managerIdentifier = rawValue["managerIdentifier"] as? String else {
            return nil
        }

        /// Falls back to `legacyIdentifierPrefixes`, which is how state persisted by the retired "Omnipod"
        /// (OmniKit) and "Omnipod-DASH" (OmniBLE) managers still resolves to the universal OmnipodKit manager.
        return DeviceCatalog.pumpEntry(forPersistedIdentifier: managerIdentifier)?.manager
    }
}

// MARK: - PumpManagerDelegate

extension BaseDeviceDataManager: PumpManagerDelegate {
    var automaticDosingEnabled: Bool {
        settingsManager.settings.dosingMode.automation != .off // Trio may command the pump
    }

    func pumpManager(
        _ manager: LoopKit.PumpManager,
        didRequestBasalRateScheduleChange schedule: LoopKit.BasalRateSchedule,
        completion: @escaping (Error?) -> Void
    ) {
        guard manager is WalnutPumpManager else {
            debug(.deviceManager, "pumpManagerBasalRateChange")
            return
        }
        dispatchPrecondition(condition: .onQueue(processQueue))
        let items = schedule.items
        guard pumpManager === manager, items.count <= 48, items.first?.startTime == 0,
              zip(items, items.dropFirst()).allSatisfy({ $0.startTime < $1.startTime }),
              items.allSatisfy({
                  $0.startTime.isFinite && (0 ..< 86400).contains($0.startTime) &&
                      $0.startTime.truncatingRemainder(dividingBy: 1800) == 0 &&
                      $0.value.isFinite && $0.value > 0
              })
        else {
            completion(WalnutManagerError.message(String(localized: "Unable to adopt the pump's basal schedule")))
            return
        }

        let profile = items.map { item in
            let minutes = Int(item.startTime / 60)
            return BasalProfileEntry(
                start: String(format: "%02d:%02d:00", minutes / 60, minutes % 60),
                minutes: minutes,
                rate: Decimal(item.value)
            )
        }
        var saved = false
        storage.transaction { storage in
            storage.save(profile, as: OpenAPS.Settings.basalProfile)
            saved = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) == profile
        }
        guard saved else {
            completion(WalnutManagerError.message(String(localized: "Unable to save the basal schedule")))
            return
        }
        DispatchQueue.main.async { [weak self] in
            self?.broadcaster.notify(BasalProfileObserver.self, on: .main) { $0.basalProfileDidChange(profile) }
        }
        completion(nil)
    }

    func pumpManagerPumpWasReplaced(_: PumpManager) {
        debug(.deviceManager, "pumpManagerPumpWasReplaced")
    }

    var detectedSystemTimeOffset: TimeInterval {
        // trustedTimeChecker.detectedSystemTimeOffset
        0
    }

    func pumpManager(_: PumpManager, didAdjustPumpClockBy adjustment: TimeInterval) {
        debug(.deviceManager, "didAdjustPumpClockBy \(adjustment)")
    }

    func pumpManagerDidUpdateState(_ pumpManager: PumpManager) {
        accessLock.withLock {
            guard !(pumpManager is WalnutPumpManager) || pumpManagerValue === pumpManager else { return }
            rawPumpManager = pumpManager.rawValue
            if pumpManagerValue == nil, let newPumpManager = pumpManager as? PumpManagerUI {
                pumpManagerValue = newPumpManager
            }
            pumpName.send(pumpManager.localizedTitle)
        }
    }

    func pumpManagerBLEHeartbeatDidFire(_ manager: PumpManager) {
        processQueue.safeSync {
            guard manager is WalnutPumpManager, pumpManager === manager else { return }
            guard !cgmProvidesBLEHeartbeat,
                  let fetchGlucose = resolver?.resolve(FetchGlucoseManager.self)
            else {
                heartbeat(date: Date())
                return
            }
            let heartbeatBGTask = startBackgroundTask(withName: "Pump BLE Heartbeat")
            Task { [weak self] in
                await fetchGlucose.fetchGlucoseForPumpHeartbeat()
                guard let self else {
                    endBackgroundTaskOnce(heartbeatBGTask, taskName: "Pump BLE Heartbeat")
                    return
                }
                self.processQueue.async {
                    guard self.pumpManager === manager else {
                        endBackgroundTaskOnce(heartbeatBGTask, taskName: "Pump BLE Heartbeat")
                        return
                    }
                    self.heartbeat(date: Date())
                    endBackgroundTaskOnce(heartbeatBGTask, taskName: "Pump BLE Heartbeat")
                }
            }
        }
    }

    func pumpManagerMustProvideBLEHeartbeat(_: PumpManager) -> Bool {
        !cgmProvidesBLEHeartbeat
    }

    /// Persists the pump's battery level for the home-screen battery pill.
    ///
    /// Updates the most recent row from the last 30 minutes rather than appending one per status
    /// update. A pump that does not report a battery (e.g. a pod) still writes a row, with
    /// `display` false, which is what hides the pill.
    private func storeBatteryStatus(_ status: PumpManagerStatus, pumpManager: PumpManager? = nil) {
        let percent = Int((status.pumpBatteryChargeRemaining ?? 1) * 100)
        let display = status.pumpBatteryChargeRemaining != nil
        // Home shows this row's date as the last pump communication. Walnut reports status without
        // contacting the pump (attach, history publication), so use the time the pump last answered.
        var contactDate = Date()
        if let walnut = pumpManager as? WalnutPumpManager {
            guard let answeredAt = walnut.snapshot?.readAt else { return }
            contactDate = answeredAt
        }

        let context = coreDataStack.newTaskContext()
        context.name = "storeBatteryStatus"
        context.perform {
            let fetchRequest: NSFetchRequest<OpenAPS_Battery> = OpenAPS_Battery.fetchRequest()
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
            fetchRequest.predicate = NSPredicate.predicateFor30MinAgo
            fetchRequest.fetchLimit = 1

            do {
                if pumpManager is WalnutPumpManager {
                    let newest: NSFetchRequest<OpenAPS_Battery> = OpenAPS_Battery.fetchRequest()
                    newest.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
                    newest.fetchLimit = 1
                    if let stored = try context.fetch(newest).first?.date, stored >= contactDate { return }
                }
                let results = try context.fetch(fetchRequest)
                let batteryToStore: OpenAPS_Battery

                if let existingBattery = results.first {
                    batteryToStore = existingBattery
                } else {
                    batteryToStore = OpenAPS_Battery(context: context)
                    batteryToStore.id = UUID()
                }

                batteryToStore.date = contactDate
                batteryToStore.percent = Double(percent)
                batteryToStore.voltage = nil
                batteryToStore.status = percent > 10 ? BatteryState.normal.rawValue : BatteryState.low.rawValue
                batteryToStore.display = display

                guard context.hasChanges else { return }
                try context.save()
            } catch {
                debug(.deviceManager, "Failed to fetch or save battery: \(error)")
            }
        }
    }

    func pumpManager(_ pumpManager: PumpManager, didUpdate status: PumpManagerStatus, oldStatus: PumpManagerStatus) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        guard !(pumpManager is WalnutPumpManager) || self.pumpManager === pumpManager else { return }
        debug(.deviceManager, "New pump status Bolus: \(status.bolusState)")
        debug(.deviceManager, "New pump status Basal: \(String(describing: status.basalDeliveryState))")

        // Before any of the pump-specific branches below, which return early.
        storeBatteryStatus(status, pumpManager: pumpManager)
        // TODO: - remove this after ensuring that NS still gets the same infos from Core Data
        storage.save(status.pumpStatus, as: OpenAPS.Monitor.status)

        switch status.bolusState {
        case .initiating:
            bolusTrigger.send(.initiating)
        case let .inProgress(dose):
            bolusTrigger.send(.inProgress)
        default:
            bolusTrigger.send(.noBolus)
        }

        switch status.basalDeliveryState {
        case let .active(at):
            if at == .distantPast {
                scheduledBasal.send(nil) // pump is not currently available
            } else {
                suspended.send(false)
                scheduledBasal.send(true)
            }
        case .suspended:
            suspended.send(true)
            scheduledBasal.send(false)
        default:
            suspended.send(false)
            scheduledBasal.send(false)
        }

        if status.insulinType != oldStatus.insulinType {
            settingsManager.updateInsulinCurve(status.insulinType)
        }

        // Check if manual temp basal is active
        let manualTempBasalActive = status.basalDeliveryState?.isManualTempBasal ?? false
        if manualTempBasalActive {
            debug(.deviceManager, "manual temp basal")
        }
        manualTempBasal.send(manualTempBasalActive)

        if let medtrumPump = pumpManager as? MedtrumPumpManager {
            storage.save(Decimal(medtrumPump.state.reservoir), as: OpenAPS.Monitor.reservoir)
            broadcaster.notify(PumpReservoirObserver.self, on: processQueue) {
                $0.pumpReservoirDidChange(Decimal(medtrumPump.state.reservoir))
            }

            // Medtrum's state.patchExpiresAt is actually lifespan + grace
            // keeping this in line with omnipod, we will use just the lifetime
            // i.e., state.patchGracePeriodFrom
            guard let endTime = medtrumPump.state.patchGracePeriodFrom else {
                pumpExpiresAtDate.send(nil)
                return
            }
            pumpExpiresAtDate.send(endTime)

            switch medtrumPump.state.expiryMode {
            case .default:
                pumpActivatedAtDate.send(nil)
            case .extended:
                pumpActivatedAtDate.send(medtrumPump.state.patchActivatedAt)
            }
        }

        if let omni = pumpManager as? OmniPumpManager {
            let reservoirVal = omni.state.podState?.lastInsulinMeasurements?.reservoirLevel ?? 0xDEAD_BEEF
            // TODO: find the value Pod.maximumReservoirReading
            let reservoir = Decimal(reservoirVal) > 50.0 ? 0xDEAD_BEEF : reservoirVal

            storage.save(Decimal(reservoir), as: OpenAPS.Monitor.reservoir)
            broadcaster.notify(PumpReservoirObserver.self, on: processQueue) {
                $0.pumpReservoirDidChange(Decimal(reservoir))
            }

            guard let endTime = omni.state.podState?.expiresAt else {
                pumpExpiresAtDate.send(nil)
                return
            }
            pumpExpiresAtDate.send(endTime)

            if let startTime = omni.state.podState?.activatedAt {
                storage.save(startTime, as: OpenAPS.Monitor.podAge)
            }
        }

        if let simulatorPump = pumpManager as? MockPumpManager {
            broadcaster.notify(PumpReservoirObserver.self, on: processQueue) {
                $0.pumpReservoirDidChange(Decimal(simulatorPump.state.reservoirUnitsRemaining))
            }
        }
    }

    func pumpManagerWillDeactivate(_ manager: PumpManager) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        let removed = accessLock.withLock {
            if manager is WalnutPumpManager {
                guard pumpManagerValue === manager else { return false }
                rawPumpManager = nil
                UserDefaults.standard.clearLegacyPumpManagerRawValue()
            }
            pumpManagerValue = nil
            return true
        }
        guard removed else { return }
        broadcaster.notify(PumpDeactivatedObserver.self, on: processQueue) {
            $0.pumpDeactivatedDidChange()
        }
    }

    func pumpManager(_: PumpManager, didUpdatePumpRecordsBasalProfileStartEvents _: Bool) {}

    func pumpManager(_: PumpManager, didError error: PumpManagerError) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        debug(.deviceManager, "error: \(error), reason: \(String(describing: error.failureReason))")
        errorSubject.send(error)
    }

    func pumpManager(
        _ manager: PumpManager,
        hasNewPumpEvents events: [NewPumpEvent],
        lastReconciliation _: Date?,
        replacePendingEvents: Bool,
        completion: @escaping (_ error: Error?) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(processQueue))

        let isWalnut = manager is WalnutPumpManager
        guard !isWalnut || pumpManager === manager else {
            completion(CancellationError())
            return
        }
        let suppressedExternalUploadEventIDs: Set<String> = []
        pumpEventsTask = Task { [previousBatch = pumpEventsTask] in
            await previousBatch?.value
            do {
                // A configured command limit cannot discard Walnut's measured delivery.
                let events = isWalnut ? events : events.filter {
                    // Filter invalid TBR history from MDT.
                    guard let type = $0.type, type == .tempBasal else { return true }
                    return $0.dose?.unitsPerHour ?? 0 <= Double(settingsManager.pumpSettings.maxBasal)
                }
                debug(.deviceManager, "Storing \(events.count) new pump events: \(events)")
                let purgedUploadedIds = try await pumpHistoryStorage.storePumpEvents(
                    events,
                    replacePendingEvents: replacePendingEvents,
                    suppressedExternalUploadEventIDs: suppressedExternalUploadEventIDs
                )
                lastEventDate = events.last?.date
                completion(nil)
                // the pump withdrew these events; remove their NS treatments
                if !purgedUploadedIds.isEmpty, let nightscoutManager = resolver?.resolve(NightscoutManager.self) {
                    // detached: remote cleanup must not delay the next event batch
                    Task {
                        for id in purgedUploadedIds {
                            await nightscoutManager.deleteInsulin(withID: id)
                        }
                    }
                }
            } catch {
                debug(.deviceManager, "\(DebuggingIdentifiers.failed) Failed to store pump events: \(error)")
                completion(error)
            }
        }
    }

    func pumpManager(
        _ manager: PumpManager,
        didReadReservoirValue units: Double,
        at date: Date,
        completion: @escaping (Result<
            (newValue: ReservoirValue, lastValue: ReservoirValue?, areStoredValuesContinuous: Bool),
            Error
        >) -> Void
    ) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        guard !(manager is WalnutPumpManager) || pumpManager === manager else {
            completion(.failure(CancellationError()))
            return
        }
        debug(.deviceManager, "Reservoir Value \(units), at: \(date)")
        storage.save(Decimal(units), as: OpenAPS.Monitor.reservoir)
        broadcaster.notify(PumpReservoirObserver.self, on: processQueue) {
            $0.pumpReservoirDidChange(Decimal(units))
        }

        completion(.success((
            newValue: Reservoir(startDate: Date(), unitVolume: units),
            lastValue: nil,
            areStoredValuesContinuous: true
        )))
    }

    func pumpManagerRecommendsLoop(_: PumpManager) {
        dispatchPrecondition(condition: .onQueue(processQueue))
        debug(.deviceManager, "Pump recommends loop")
        guard let promise = pumpUpdatePromise else {
            warning(.deviceManager, "We do not waiting for loop recommendation at this time.")
            return
        }
        promise(.success(true))
    }

    func startDateToFilterNewPumpEvents(for _: PumpManager) -> Date {
        lastEventDate?.addingTimeInterval(-15.minutes.timeInterval) ?? Date().addingTimeInterval(-2.hours.timeInterval)
    }
}

// MARK: - DeviceManagerDelegate

extension BaseDeviceDataManager: DeviceManagerDelegate {
    func issueAlert(_ alert: Alert) {
        debug(.deviceManager, "issueAlert \(alert.identifier.value)")
        trioAlertManager.issueAlert(alert)
    }

    func retractAlert(identifier: Alert.Identifier) {
        debug(.deviceManager, "retractAlert \(identifier.value)")
        trioAlertManager.retractAlert(identifier: identifier)
    }

    func doesIssuedAlertExist(identifier _: Alert.Identifier, completion _: @escaping (Result<Bool, Error>) -> Void) {
        debug(.deviceManager, "doesIssueAlertExist")
    }

    func lookupAllUnretracted(managerIdentifier _: String, completion _: @escaping (Result<[PersistedAlert], Error>) -> Void) {
        debug(.deviceManager, "lookupAllUnretracted")
    }

    func lookupAllUnacknowledgedUnretracted(
        managerIdentifier _: String,
        completion _: @escaping (Result<[PersistedAlert], Error>) -> Void
    ) {}

    func recordRetractedAlert(_: Alert, at _: Date) {}

    func removeNotificationRequests(for _: DeviceManager, identifiers: [String]) {
        DispatchQueue.main.async {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: identifiers)
        }
    }

    func deviceManager(
        _: DeviceManager,
        logEventForDeviceIdentifier _: String?,
        type _: DeviceLogEntryType,
        message: String,
        completion _: ((Error?) -> Void)?
    ) {
        debug(.deviceManager, "Device message: \(message)")
    }
}

// extension BaseDeviceDataManager: AlertPresenter {
//    func issueAlert(_: Alert) {}
//    func retractAlert(identifier _: Alert.Identifier) {}
// }

// MARK: Others

protocol PumpReservoirObserver {
    func pumpReservoirDidChange(_ reservoir: Decimal)
}

protocol PumpDeactivatedObserver {
    func pumpDeactivatedDidChange()
}
