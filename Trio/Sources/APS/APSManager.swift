import Combine
import CoreData
import Foundation
import LoopKit
import LoopKitUI
import SwiftDate
import Swinject

protocol APSManager {
    func heartbeat(date: Date)
    /// Mark the next loop attempt as user-initiated (e.g. force-loop button).
    /// Surfaces transient errors immediately instead of waiting for the
    /// usual dwell threshold — when the user explicitly asks for a loop,
    /// they want feedback even if the underlying error is "transient".
    func markNextLoopUserInitiated()
    /// Reports whether the bolus was enacted, failed, or may have been delivered.
    func enactBolus(amount: Double, isSMB: Bool, completion: ((BolusEnactmentResult) -> Void)?) async
    func enactBolus(amount: Double, activationType: BolusActivationType, expectedPump: PumpManager, callback: ((Bool, String) -> Void)?) async
    var pumpManager: PumpManagerUI? { get set }
    var bluetoothManager: BluetoothStateManager? { get }
    var pumpDisplayState: CurrentValueSubject<PumpDisplayState?, Never> { get }
    var pumpName: CurrentValueSubject<String, Never> { get }
    var isLooping: CurrentValueSubject<Bool, Never> { get }
    var lastLoopDate: Date { get }
    var lastLoopDateSubject: PassthroughSubject<Date, Never> { get }
    var bolusProgress: CurrentValueSubject<Decimal?, Never> { get }
    var pumpExpiresAtDate: CurrentValueSubject<Date?, Never> { get }
    var pumpActivatedAtDate: CurrentValueSubject<Date?, Never> { get }
    var isManualTempBasal: Bool { get }
    var isSuspended: Bool { get }
    /// Runs a determination outside the loop, after a treatment or adjustment changed what the
    /// algorithm reads. Waits for a loop in flight to finish first, since that loop determined
    /// before the change landed. Concurrent calls collapse into the one already running. Algorithm
    /// errors propagate to the caller.
    func determineBasalSync() async throws
    func simulateDetermineBasal(
        simulatedCarbsAmount: Decimal,
        simulatedBolusAmount: Decimal,
        simulatedCarbsDate: Date?
    ) async -> Determination?
    func roundBolus(amount: Decimal) -> Decimal
    var lastError: CurrentValueSubject<Error?, Never> { get }
    func cancelBolus(_ callback: ((Bool, String) -> Void)?) async
    var iobFileDidUpdate: PassthroughSubject<Void, Never> { get }
}

extension APSManager {
    /// `enactBolus(amount:isSMB:completion:)`, reporting success and the message.
    func enactBolus(amount: Double, isSMB: Bool, callback: ((Bool, String) -> Void)?) async {
        await enactBolus(amount: amount, isSMB: isSMB) { (result: BolusEnactmentResult) in
            callback?(result.isSuccess, result.message)
        }
    }
}

enum BolusEnactmentResult {
    case enacted(message: String)
    /// Nothing was delivered. `error` is the pump's error when the pump refused the bolus.
    case failed(message: String, error: Error?)
    /// The command was sent to the pump without a confirmation; the bolus may have been delivered.
    case uncertainDelivery(message: String, error: Error)

    var isSuccess: Bool {
        if case .enacted = self { return true }
        return false
    }

    var message: String {
        switch self {
        case let .enacted(message),
             let .failed(message, _),
             let .uncertainDelivery(message, _):
            return message
        }
    }

    /// The result of a bolus that threw `error`.
    static func failure(message: String, error: Error) -> BolusEnactmentResult {
        if case PumpManagerError.uncertainDelivery = error {
            return .uncertainDelivery(message: message, error: error)
        }
        if case let APSError.pumpError(pumpError) = error, case PumpManagerError.uncertainDelivery = pumpError {
            return .uncertainDelivery(message: message, error: error)
        }
        return .failed(message: message, error: error)
    }
}

/// Notified after a bolus-related failure so observing UI (e.g. the
/// treatment screen's bolus state) can clean up state. Broadcast by
/// `APSManager` from `enactBolus` / `cancelBolus` error paths.
protocol BolusFailureObserver {
    func bolusDidFail()
}

func trioBolusProgress(programmedAmount: Decimal?, actualAmount: Decimal?, progress: Decimal)
    -> (delivered: Decimal, total: Decimal)? {
    guard let total = programmedAmount ?? actualAmount else { return nil }
    return (total * progress, total)
}

enum APSError: LocalizedError {
    case pumpError(Error)
    case invalidPumpState(message: String)
    case glucoseError(message: String)
    case apsError(message: String)
    case manualBasalTemp(message: String)

    var errorDescription: String? {
        switch self {
        case let .pumpError(error):
            return String(localized: "Pump Error (\(error.localizedDescription)).")
        case let .invalidPumpState(message):
            return String(localized: "Invalid Pump State (\(message)).")
        case let .glucoseError(message):
            return String(localized: "Invalid Glucose (\(message)).")
        case let .apsError(message):
            return String(localized: "Invalid Algorithm Response (\(message)).")
        case let .manualBasalTemp(message):
            return String(localized: "Manual Temporary Basal Rate (\(message)). Looping suspended.")
        }
    }
}

// MARK: - Thread-safe loop serialization

/// Ensures only one loop runs at a time via actor isolation
private actor LoopGuard {
    private var isRunning = false
    private var isDeterminingStandalone = false
    private var loopWaiters: [CheckedContinuation<Void, Never>] = []

    /// Atomically checks whether a new loop can start and marks it as running if so.
    func tryStart(minInterval: TimeInterval, lastLoopDate: Date, lastLoopStartDate: Date) -> Bool {
        // If the last loop completed after it started, enforce minimum interval
        if lastLoopDate > lastLoopStartDate {
            guard lastLoopStartDate.addingTimeInterval(minInterval) < Date() else { return false }
        }
        guard !isRunning else { return false }
        isRunning = true
        return true
    }

    func finish() {
        isRunning = false
        let waiters = loopWaiters
        loopWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Returns once no loop is running.
    func waitForLoop() async {
        guard isRunning else { return }
        await withCheckedContinuation { loopWaiters.append($0) }
    }

    /// Claims the guard for a determination that runs outside the loop. Refuses while another one
    /// runs, since it computes the same state. `tryStart` ignores this claim: a skipped loop has a
    /// therapy cost, an overlapping determination only wastes work.
    func tryStartStandaloneDetermination() -> Bool {
        guard !isDeterminingStandalone else { return false }
        isDeterminingStandalone = true
        return true
    }

    func finishStandaloneDetermination() {
        isDeterminingStandalone = false
    }
}

final class BaseAPSManager: APSManager, Injectable {
    private let processQueue = DispatchQueue(label: "BaseAPSManager.processQueue")
    private let therapyProfileManagerLock = NSLock()
    private var resolvedTherapyProfileManager: TherapyProfileManager?
    private let coreDataStack: CoreDataStack
    @Injected() private var storage: FileStorage!
    @Injected() private var pumpHistoryStorage: PumpHistoryStorage!
    @Injected() private var carbsStorage: CarbsStorage!
    @Injected() private var glucoseStorage: GlucoseStorage!
    @Injected() private var deviceDataManager: DeviceDataManager!
    @Injected() private var settingsManager: SettingsManager!
    @Injected() private var tddStorage: TDDStorage!
    @Injected() private var broadcaster: Broadcaster!
    @Injected() private var trioAlertManager: TrioAlertManager!
    @Persisted(key: "lastLoopStartDate") private var lastLoopStartDate: Date = .distantPast
    private let basalTransition = BasalTestingTransition()
    @Persisted(key: "lastLoopDate") var lastLoopDate: Date = .distantPast {
        didSet {
            lastLoopDateSubject.send(lastLoopDate)
        }
    }

    private var openAPS: OpenAPS!

    private var lifetime = Lifetime()

    private let loopGuard = LoopGuard()
    /// All reads/writes are dispatched onto `processQueue` so the bolus
    /// trigger sink, `cancelBolus`, and the `DoseProgressReporter`
    /// callback (which the pump manager already invokes on
    /// `processQueue`) all serialize through one queue
    private var bolusReporter: DoseProgressReporter?

    /// Set when the user adds a pump; the app's launch sets the pump on the device data manager.
    var pumpManager: PumpManagerUI? {
        get { deviceDataManager.pumpManager }
        set {
            deviceDataManager.pumpManager = newValue
            if newValue != nil {
                therapyProfileManager?.alertProfilesNotActivatableWithPump()
            }
        }
    }

    var bluetoothManager: BluetoothStateManager? { deviceDataManager.bluetoothManager }

    @Persisted(key: "isManualTempBasal") var isManualTempBasal: Bool = false

    @Persisted(key: "isSuspended") var isSuspended: Bool = false

    let isLooping = CurrentValueSubject<Bool, Never>(false)
    let lastLoopDateSubject = PassthroughSubject<Date, Never>()
    let lastError = CurrentValueSubject<Error?, Never>(nil)
    let iobFileDidUpdate = PassthroughSubject<Void, Never>()

    let bolusProgress = CurrentValueSubject<Decimal?, Never>(nil)

    var pumpDisplayState: CurrentValueSubject<PumpDisplayState?, Never> {
        deviceDataManager.pumpDisplayState
    }

    var pumpName: CurrentValueSubject<String, Never> {
        deviceDataManager.pumpName
    }

    var pumpExpiresAtDate: CurrentValueSubject<Date?, Never> {
        deviceDataManager.pumpExpiresAtDate
    }

    var pumpActivatedAtDate: CurrentValueSubject<Date?, Never> {
        deviceDataManager.pumpActivatedAtDate
    }

    var settings: TrioSettings {
        get { settingsManager.settings }
        set { settingsManager.settings = newValue }
    }

    /// The profile manager depends on this manager, so it is resolved on first use instead of injected.
    private var therapyProfileManager: TherapyProfileManager? {
        therapyProfileManagerLock.lock()
        defer { therapyProfileManagerLock.unlock() }
        if resolvedTherapyProfileManager == nil {
            resolvedTherapyProfileManager = TrioApp.resolver.resolve(TherapyProfileManager.self)
        }
        return resolvedTherapyProfileManager
    }

    init(resolver: Resolver, coreDataStack: CoreDataStack = .shared) {
        self.coreDataStack = coreDataStack
        injectServices(resolver)
        openAPS = OpenAPS(
            storage: storage, tddStorage: tddStorage, glucoseStorage: glucoseStorage, carbsStorage: carbsStorage,
            coreDataStack: coreDataStack
        )
        _ = basalTransition.changed(to: settingsManager.settings.dosingMode, pump: nil)
        broadcaster.register(SettingsObserver.self, observer: self)
        subscribe()
        lastLoopDateSubject.send(lastLoopDate)

        isLooping
            .weakAssign(to: \.deviceDataManager.loopInProgress, on: self)
            .store(in: &lifetime)
    }

    static func requestNightscoutUploadAfterSuccessfulLoop() {
        requestNightscoutUpload(
            [.carbs, .pumpHistory, .overrides, .tempTargets, .profiles],
            source: "APSManager"
        )
    }

    private func subscribe() {
        if settingsManager.settings.units == .mmolL {
            let wasParsed = storage.parseOnFileSettingsToMgdL()
            if wasParsed {
                Task {
                    do {
                        try await openAPS.createProfiles(for: self.settingsManager.settings.dosingMode)
                    } catch {
                        warning(.algorithm, "Creating profiles after unit conversion failed", error: error)
                    }
                }
            }
        }

        deviceDataManager.recommendsLoop
            .receive(on: processQueue)
            .sink { [weak self] in
                self?.loop()
            }
            .store(in: &lifetime)

        deviceDataManager.errorSubject
            .receive(on: processQueue)
            .map { APSError.pumpError($0) }
            .sink { [weak self] in
                self?.processError($0)
            }
            .store(in: &lifetime)

        deviceDataManager.bolusTrigger
            .receive(on: processQueue)
            .sink { [weak self] bolusState in
                switch bolusState {
                case .initiating,
                     .inProgress:
                    self?.createBolusReporter()
                case .noBolus:
                    self?.clearBolusReporter()
                }
            }
            .store(in: &lifetime)

        deviceDataManager.suspended
            .receive(on: DispatchQueue.main)
            .sink { [weak self] suspended in
                self?.isSuspended = suspended
            }
            .store(in: &lifetime)

        // manage a manual Temp Basal from PumpManager - force loop() after manual temp basal is cancelled or finishes
        deviceDataManager.manualTempBasal
            .receive(on: DispatchQueue.main)
            .sink { [weak self] manualBasal in
                if manualBasal {
                    self?.isManualTempBasal = true
                } else {
                    guard let self, self.isManualTempBasal else { return }
                    self.isManualTempBasal = false
                    Self.resumeAfterManualTempBasal(
                        pump: self.pumpManager, heartbeat: { self.heartbeat(date: Date()) }, loop: { self.loop() }
                    )
                }
            }
            .store(in: &lifetime)
    }

    func heartbeat(date: Date) {
        deviceDataManager.heartbeat(date: date)
    }

    static func resumeAfterManualTempBasal(pump: PumpManager?, heartbeat: () -> Void, loop: () -> Void) {
        guard let pump else { return }
        // A status notification is not a published Walnut read. Let the usual
        // heartbeat path call ensureCurrentPumpData before requesting a loop.
        if pump is WalnutPumpManager { heartbeat() } else { loop() }
    }

    // Loop entry point
    private func loop() {
        Task { [weak self] in
            guard let self else { return }

            // Consume the user-initiated flag unconditionally — it was set
            // for the loop the user just triggered. If the guards below block
            // (suspended, too-soon, no pump), the next scheduled tick must
            // not inherit it and bypass dwell suppression for an error the
            // user didn't request.
            let userInitiated = self.nextLoopUserInitiated
            self.nextLoopUserInitiated = false

            // Don't try to run a loop while pump setup / pod pairing is in
            // progress — `verifyStatus` would throw `invalidPumpState("Pump
            // not set")` and surface a modal banner on top of the pod
            // activation sheet, closing the sheet (reported by tester during
            // O5 pairing).
            guard self.pumpManager != nil else {
                debug(.loop, "Loop skipped: no pump configured")
                return
            }

            // Before the loop starts, so the loop doses with the new profile.
            await self.therapyProfileManager?.runDueScheduledSwitch()

            // Atomic check-and-set via actor — eliminates the race between
            // checking isLooping.value and sending isLooping(true).
            guard await loopGuard.tryStart(
                minInterval: Config.loopInterval,
                lastLoopDate: lastLoopDate,
                lastLoopStartDate: lastLoopStartDate
            ) else {
                debug(.loop, "Loop skipped: already running or too soon")
                return
            }

            // Affects whether transient errors surface immediately instead of
            // dwell-suppressed (see `surfaceErrorIfNeeded`).
            self.currentLoopUserInitiated = userInitiated
            defer { self.currentLoopUserInitiated = false }

            // Start background task
            // we probably need to refactor this when implementing Swift 6 due to mutation of a captured var in an async context
            var taskID: UIBackgroundTaskIdentifier = .invalid
            taskID = await UIApplication.shared.beginBackgroundTask(withName: "Loop starting") {
                // closure runs on the Main Thread
                // removed the Task that provided no guarantee to end the background task
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }

            isLooping.send(true)
            info(.loop, "Loop started, mode \(settings.dosingMode.rawValue)\(userInitiated ? ", requested by user" : "")")

            let loopStartDate = Date()
            lastLoopStartDate = loopStartDate
            let interval = await calculateLoopInterval(loopStartDate: loopStartDate)

            var loopStatRecord = LoopStats(
                start: loopStartDate,
                loopStatus: "Starting",
                interval: interval
            )

            let calculatedMode = settings.dosingMode
            var determinationID: NSManagedObjectID?
            do {
                let outcome = try await executeLoop(
                    mode: calculatedMode, loopStatRecord: &loopStatRecord, determinationID: &determinationID
                )
                Self.requestNightscoutUploadAfterSuccessfulLoop()
                await finalizeLoop(
                    calculatedMode: calculatedMode, outcome: outcome, loopStatRecord: loopStatRecord, determinationID: determinationID
                )
            } catch {
                let partial = error as? BolusFailureAfterBasal
                let cancellation = error as? CancellationFailureAfterBasal
                let loopError = partial?.underlying ?? cancellation?.underlying ?? error
                let endDate = Date()
                loopStatRecord.end = endDate
                loopStatRecord.duration = roundDouble((endDate - loopStatRecord.start).timeInterval / 60, 2)
                loopStatRecord.loopStatus = loopError.localizedDescription
                await finalizeLoop(
                    calculatedMode: calculatedMode,
                    outcome: cancellation == nil ? (partial?.outcome ?? .notEnacted) : .basalCancellationFailed,
                    error: loopError, loopStatRecord: loopStatRecord, determinationID: determinationID
                )
                debug(.loop, "\(DebuggingIdentifiers.failed) Failed to complete Loop: \(loopError)")
            }

            // End the background task
            if taskID != .invalid {
                await UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
    }

    // A settings notification may arrive before the pump publishes its new
    // basal. Hand off that one cancellation to the command completion instead
    // of checking the old status or queuing a second, unconditional cancel.
    final class BasalTestingTransition {
        private let lock = NSLock()
        private var mode: DosingMode?
        private var running: (pump: ObjectIdentifier, mode: DosingMode)?
        private var generation = UUID()

        var revision: UUID {
            lock.lock()
            defer { lock.unlock() }
            return generation
        }
        private var cancelling: ObjectIdentifier?
        private var request: (pump: ObjectIdentifier, id: UUID)?

        func changed(to next: DosingMode, pump: ObjectIdentifier?) -> UUID? {
            lock.lock()
            defer { lock.unlock() }
            guard mode != next else { return nil }
            mode = next
            generation = UUID()
            request = nil
            guard next == .basalTesting, cancelling == nil, let pump else { return nil }
            // Re-entering testing must not remove a protective temp calculated
            // by testing itself, even if an intermediate mode was observed.
            if let running, running.pump != pump || running.mode == .basalTesting { return nil }
            let id = UUID()
            request = (pump, id)
            return running == nil ? id : nil
        }

        func begin(on pump: ObjectIdentifier, for expected: DosingMode) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard cancelling == nil, running == nil, mode == expected else { return false }
            // A new decision in basal testing may itself be a protective low
            // temp. An older settings callback must never remove it.
            request = nil
            running = (pump, expected)
            return true
        }

        func finish(checkActiveTemp: Bool, liveMode: DosingMode? = nil) -> UUID? {
            lock.lock()
            defer { lock.unlock() }
            // Settings notifications are delivered asynchronously. Account for
            // re-entry before removing the origin of this protective temp.
            if running?.mode == .basalTesting, liveMode == .basalTesting, mode != liveMode {
                mode = liveMode
                generation = UUID()
                request = nil
            }
            running = nil
            if !checkActiveTemp { request = nil }
            return request?.id
        }

        func take(_ id: UUID, on pump: ObjectIdentifier) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard cancelling == nil, running == nil, mode == .basalTesting, request?.id == id,
                  request?.pump == pump else { return false }
            cancelling = pump
            request = nil
            return true
        }

        // A return to testing during the read still applies to this reserved
        // program. No loop can begin another temp until the reservation ends.
        // generation continues to invalidate the originating loop's SMB.
        func stillRequestsCancellation(on pump: ObjectIdentifier) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return mode == .basalTesting && cancelling == pump
        }

        func finishCancellation() {
            lock.lock()
            defer { lock.unlock() }
            cancelling = nil
        }

        func cancelIfRequested(_ id: UUID, on pump: ObjectIdentifier, cancel: () async throws -> Void) async rethrows {
            guard take(id, on: pump) else { return }
            defer { finishCancellation() }
            try await cancel()
        }
    }

    private struct ModeChangedBeforeBasal: Error {}
    struct CancellationFailureAfterBasal: Error {
        let underlying: Error
    }

    enum AutomaticEnactment: Equatable {
        case notEnacted
        case enacted
        case basalOnlyAfterModeChange
        case basalCancellationFailed
        case basalConfirmedBolusUncertain
        case basalConfirmedBolusFailed
        case skippedAfterModeChange
    }

    struct BolusFailureAfterBasal: Error {
        let underlying: Error

        var outcome: AutomaticEnactment {
            if case .uncertainDelivery = BolusEnactmentResult.failure(message: "", error: underlying) {
                return .basalConfirmedBolusUncertain
            }
            return .basalConfirmedBolusFailed
        }
    }

    private func executeLoop(
        mode: DosingMode,
        loopStatRecord: inout LoopStats,
        determinationID: inout NSManagedObjectID?
    ) async throws -> AutomaticEnactment {
        determinationID = nil
        let selectedPump = pumpManager
        let modeRevision = basalTransition.revision
        let savedID = try await calculateAndSaveDetermination(for: mode)
        determinationID = savedID

        // A recommendation calculated in open loop stays a recommendation.
        var outcome = AutomaticEnactment.notEnacted
        if mode.automation != .off {
            outcome = try await enactDetermination(
                determinationID: savedID, selectedPump: selectedPump, mode: mode, modeRevision: modeRevision
            )
        }

        let endDate = Date()
        loopStatRecord.end = endDate
        loopStatRecord.duration = roundDouble((endDate - loopStatRecord.start).timeInterval / 60, 2)
        loopStatRecord.loopStatus = outcome == .skippedAfterModeChange ? "Dosing mode changed" : "Success"
        return outcome
    }

    private func calculateLoopInterval(loopStartDate: Date) async -> Double? {
        let context = coreDataStack.newTaskContext()
        context.name = "calculateLoopInterval"
        do {
            return try await context.perform { [weak self] in
                guard let self else { return nil }
                let requestStats = LoopStatRecord.fetchRequest() as NSFetchRequest<LoopStatRecord>
                let sortStats = NSSortDescriptor(key: "end", ascending: false)
                requestStats.sortDescriptors = [sortStats]
                requestStats.fetchLimit = 1
                let previousLoop = try context.fetch(requestStats)

                if (previousLoop.first?.end ?? .distantFuture) < loopStartDate {
                    return self.roundDouble(
                        (loopStartDate - (previousLoop.first?.end ?? Date())).timeInterval / 60,
                        1
                    )
                }
                return nil
            }
        } catch {
            warning(.storage, "Fetching the last loop for its interval failed", error: error)
            return nil
        }
    }

    static func enactmentToReport(
        calculatedMode: DosingMode, outcome: AutomaticEnactment, error: Error?
    ) -> AutomaticEnactment? {
        guard calculatedMode.automation != .off else { return nil }
        if outcome == .basalConfirmedBolusUncertain || outcome == .basalConfirmedBolusFailed ||
            outcome == .basalCancellationFailed { return outcome }
        return error == nil ? outcome : .notEnacted
    }

    /// Single exit point for loop — replaces the old `loopCompleted()`.
    private func finalizeLoop(
        calculatedMode: DosingMode,
        outcome: AutomaticEnactment = .notEnacted,
        error: Error? = nil,
        loopStatRecord: LoopStats,
        determinationID: NSManagedObjectID?
    ) async {
        await loopGuard.finish()
        isLooping.send(false)

        if let error = error {
            warning(.loop, "Loop failed", error: error)
            processError(error)
        } else if outcome == .skippedAfterModeChange {
            info(.loop, "Dosing mode changed. No automatic command sent")
        } else {
            info(.loop, "Loop finished in \(String(format: "%.1f", Date().timeIntervalSince(loopStatRecord.start))) s")
            lastLoopDate = Date()
            lastError.send(nil)
            transientCategoryFirstSeen.removeAll()
            transientCategoryCount.removeAll()
        }

        loopStats(loopStatRecord: loopStatRecord)

        if let determinationID,
           let report = Self.enactmentToReport(calculatedMode: calculatedMode, outcome: outcome, error: error) {
            await reportEnacted(determinationID: determinationID, outcome: report)
        }
    }

    private func verifyStatus(_ pump: PumpManagerUI?) -> Error? {
        guard let pump else {
            return APSError.invalidPumpState(message: String(localized: "Pump not set"))
        }
        let status = pump.status.pumpStatus

        guard !status.bolusing else {
            return APSError.invalidPumpState(message: String(localized: "Pump is bolusing"))
        }

        guard !status.suspended else {
            return APSError.invalidPumpState(message: String(localized: "Pump suspended"))
        }

        return nil
    }

    private func autosense(using preparedProfile: OpenAPS.PreparedProfile) async throws -> Bool {
        guard let autosense = await storage.retrieveAsync(OpenAPS.Settings.autosense, as: Autosens.self),
              let timestamp = autosense.timestamp, timestamp <= Date(),
              timestamp.addingTimeInterval(30.minutes.timeInterval) > Date()
        else {
            let result = try await openAPS.autosense(
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                preparedProfile: preparedProfile
            )
            return result != nil
        }

        return false
    }

    /// Calculates and stores the Total Daily Dose (TDD)
    private func calculateAndStoreTDD() async throws {
        guard let pumpManager else { return }
        let basalProfile = storage.retrieve(OpenAPS.Settings.basalProfile, as: [BasalProfileEntry].self) ?? []

        // Calculate TDD; uncovered gaps are inferred from the basal profile in memory
        let tddResult = try await tddStorage.calculateTDD(
            pumpManager: pumpManager,
            pumpHistory: pumpHistoryStorage.getPumpHistory(),
            basalProfile: basalProfile
        )

        // Store TDD in Core Data
        guard self.pumpManager === pumpManager else { return }
        await tddStorage.storeTDD(tddResult)
    }

    func determineBasal() async throws {
        _ = try await calculateAndSaveDetermination(for: settings.dosingMode)
    }

    private func calculateAndSaveDetermination(for mode: DosingMode) async throws -> NSManagedObjectID {
        debug(.loop, "Start determine basal")

        try await calculateAndStoreTDD()

        var invalidGlucoseError: String?

        // Fetch glucose and run validation on the same context to avoid cross-context property access.
        let validationContext = coreDataStack.newTaskContext()
        validationContext.name = "determineBasal.validation"

        let isValidGlucoseData = await validationContext.perform { [weak self] in
            guard let self else { return false }

            let glucose: [GlucoseStored]
            do {
                glucose = try self.fetchGlucose(
                    on: validationContext,
                    predicate: NSPredicate.predicateForOneHourAgo,
                    fetchLimit: 6
                )
            } catch {
                warning(.loop, "Fetching glucose for validation failed", error: error)
                return false
            }

            guard glucose.count > 2 else {
                debug(.loop, "Glucose check failed: \(glucose.count) readings in the last hour, need 3")
                invalidGlucoseError =
                    String(
                        localized: "Not enough glucose data. You need at least three glucose readings in the last six hours to run the algorithm."
                    )
                return false
            }

            let dateOfLastGlucose = glucose.first?.date
            guard dateOfLastGlucose ?? Date() >= Date().addingTimeInterval(-12.minutes.timeInterval) else {
                debug(.loop, "Glucose check failed: latest reading older than 12 min")
                invalidGlucoseError =
                    String(localized: "Glucose data is stale. The most recent glucose reading is from more than 12 minutes ago.")
                return false
            }

            info(.loop, "Glucose ready: BG \(glucose.first?.glucose ?? 0) mg/dL, \(glucose.count) recent readings")
            return true
        }

        do {
            let now = Date()

            // put profile creation up front since autosens needs it
            let preparedProfile = try await openAPS.createProfiles(for: mode)
            let currentTemp = try await fetchCurrentTempBasal(date: now)
            _ = try await autosense(using: preparedProfile)

            let (determination, savedID) = try await openAPS.determineBasal(
                for: mode,
                preparedProfile: preparedProfile,
                currentTemp: currentTemp,
                supportedBasalRates: supportedBasalRates,
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                clock: now
            )
            iobFileDidUpdate.send(())

            guard isValidGlucoseData else {
                throw APSError.glucoseError(message: "Glucose validation failed")
            }

            guard let savedID else { throw APSError.apsError(message: "Determination not saved") }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.broadcaster.notify(DeterminationObserver.self, on: .main) {
                    $0.determinationDidUpdate(determination)
                }
            }
            return savedID
        } catch {
            iobFileDidUpdate.send(())

            // if we have a glucose validation error we might still run
            // determineBasal to try to get IoB and CoB updates but we
            // know that it will fail, so the invalidGlucoseError always
            // takes priority
            if let invalidGlucoseError = invalidGlucoseError {
                throw APSError.apsError(message: invalidGlucoseError)
            } else {
                throw APSError.apsError(message: "Error determining basal: \(error.localizedDescription)")
            }
        }
    }

    func determineBasalSync() async throws {
        await loopGuard.waitForLoop()
        guard await loopGuard.tryStartStandaloneDetermination() else {
            debug(.loop, "Standalone determination skipped: one is already running")
            return
        }
        do {
            try await determineBasal()
        } catch {
            await loopGuard.finishStandaloneDetermination()
            throw error
        }
        await loopGuard.finishStandaloneDetermination()
    }

    func simulateDetermineBasal(
        simulatedCarbsAmount: Decimal,
        simulatedBolusAmount: Decimal,
        simulatedCarbsDate: Date? = nil
    ) async -> Determination? {
        do {
            let temp = try await fetchCurrentTempBasal(date: Date.now)
            let (determination, _) = try await openAPS.determineBasal(
                for: settingsManager.settings.dosingMode,
                currentTemp: temp,
                supportedBasalRates: supportedBasalRates,
                shouldSmoothGlucose: settingsManager.settings.smoothGlucose,
                clock: Date(),
                simulatedCarbsAmount: simulatedCarbsAmount,
                simulatedBolusAmount: simulatedBolusAmount,
                simulatedCarbsDate: simulatedCarbsDate,
                simulation: true
            )
            return determination
        } catch {
            warning(.algorithm, "Simulated determination failed", error: error)
            return nil
        }
    }

    /// The paired pump's deliverable basal rates, for the algorithm to round against.
    /// Rounded to 3 dp because the kits build their tables as `Double(n) / 20` and similar, and the
    /// resulting binary error would push an entry just above the clean rate it is meant to match.
    private var supportedBasalRates: [Decimal] {
        (pumpManager?.supportedBasalRates ?? []).map { Decimal($0).rounded(scale: 3) }
    }

    func roundBolus(amount: Decimal) -> Decimal {
        guard let pump = pumpManager else { return amount }
        let rounded = Decimal(pump.roundToSupportedBolusVolume(units: Double(amount)))
        let maxBolus = Decimal(pump.roundToSupportedBolusVolume(units: Double(settingsManager.pumpSettings.maxBolus)))
        return min(rounded, maxBolus)
    }

    func enactBolus(amount: Double, isSMB: Bool, completion: ((BolusEnactmentResult) -> Void)?) async {
        // Answer every caller: a silent return here left the watch waiting on "Processing…" forever
        guard amount.isFinite, amount > 0 else {
            completion?(.failed(message: Self.invalidBolusAmountMessage, error: nil))
            return
        }
        guard let selectedPump = pumpManager else {
            completion?(.failed(message: String(localized: "Pump not set"), error: nil))
            return
        }
        await enactSelectedBolus(amount: amount, activationType: isSMB ? .automatic : .manualRecommendationAccepted,
                                 expectedPump: selectedPump, completion: completion)
    }

    func enactBolus(amount: Double, activationType: BolusActivationType, expectedPump: PumpManager,
                    callback: ((Bool, String) -> Void)?) async {
        await enactSelectedBolus(amount: amount, activationType: activationType, expectedPump: expectedPump) { result in
            callback?(result.isSuccess, result.message)
        }
    }

    private func enactSelectedBolus(amount: Double, activationType: BolusActivationType, expectedPump: PumpManager,
                                    completion: ((BolusEnactmentResult) -> Void)?) async {
        guard amount.isFinite, amount > 0 else {
            completion?(.failed(message: Self.invalidBolusAmountMessage, error: nil))
            return
        }

        guard let pump = pumpManager, pump === expectedPump else {
            let error = APSError.invalidPumpState(message: String(localized: "Pump changed before the decision was enacted"))
            processError(error)
            completion?(.failed(message: error.localizedDescription, error: error))
            return
        }
        let isSMB = activationType == .automatic
        if let error = verifyStatus(pump) {
            processError(error)
            // Capture broadcaster and queue before async context
            let broadcaster = self.broadcaster
            Task { @MainActor in
                broadcaster?.notify(BolusFailureObserver.self, on: .main) {
                    $0.bolusDidFail()
                }
            }
            completion?(.failed(
                message: String(localized: "Error! Failed to enact bolus.", comment: "Error message for enacting a bolus"),
                error: nil
            ))
            return
        }

        let roundedAmount = pump.roundToSupportedBolusVolume(units: amount)

        guard roundedAmount > 0 else {
            warning(.bolus, "Bolus of \(amount) U not enacted, rounds to 0 U on this pump")
            completion?(.failed(message: Self.invalidBolusAmountMessage, error: nil))
            return
        }

        debug(.bolus, "Enacting bolus \(roundedAmount) U, \(isSMB ? "automatic" : "manual")")

        do {
            try validateSelectedPump(pump)
            try await pump.enactBolus(units: roundedAmount, activation: activationType)
            debug(.loop, "Bolus succeeded")
            bolusProgress.send(0)
            completion?(.enacted(
                message: String(localized: "Bolus enacted successfully.", comment: "Success message for enacting a bolus")
            ))
            if !isSMB {
                do {
                    try await determineBasalSync()
                } catch {
                    warning(.loop, "Determination after manual bolus failed", error: error)
                }
            }
        } catch let bolusError {
            error(.bolus, "Bolus of \(roundedAmount) U failed", error: bolusError)
            lastError.send(APSError.pumpError(bolusError))
            issueAlertForCategory(
                .bolusFailed,
                title: String(localized: "Bolus failed"),
                body: String(localized: "Check pump history before repeating.")
                    + "\n\n\(bolusError.localizedDescription)"
            )
            if !isSMB {
                let broadcaster = self.broadcaster
                Task { @MainActor in
                    broadcaster?.notify(BolusFailureObserver.self, on: .main) {
                        $0.bolusDidFail()
                    }
                }
            }
            completion?(.failure(
                message: String(localized: "Error! Bolus failed with error: \(bolusError.localizedDescription)"),
                error: bolusError
            ))
        }
    }

    static let invalidBolusAmountMessage = String(
        localized: "Error! Bolus amount must be greater than 0 U.",
        comment: "Error message when a bolus of zero or less is requested"
    )

    func cancelBolus(_ callback: ((Bool, String) -> Void)?) async {
        guard let pump = pumpManager, pump.status.pumpStatus.bolusing else { return }
        debug(.bolus, "Cancelling bolus")
        do {
            _ = try await pump.cancelBolus()
            info(.bolus, "Bolus cancelled")
            callback?(true, String(localized: "Bolus cancelled successfully.", comment: "Success message for canceling a bolus"))
        } catch let cancelError {
            error(.bolus, "Bolus cancellation failed", error: cancelError)
            lastError.send(APSError.pumpError(cancelError))
            issueAlertForCategory(
                .bolusFailed,
                title: String(localized: "Bolus cancellation failed"),
                body: String(localized: "Try again.") + "\n\n\(cancelError.localizedDescription)"
            )
            callback?(
                false,
                String(
                    localized: "Error! Bolus cancellation failed with error: \(cancelError.localizedDescription)",
                    comment: "Error message for canceling a bolus"
                )
            )
        }
        clearBolusReporter()
    }

    private func fetchCurrentTempBasal(date: Date) async throws -> TempBasal {
        let context = coreDataStack.newTaskContext()
        context.name = "fetchCurrentTempBasal"
        let results = try await coreDataStack.fetchEntitiesAsync(
            ofType: PumpEventStored.self,
            onContext: context,
            predicate: NSPredicate.recentPumpHistory,
            key: "timestamp",
            ascending: false,
            fetchLimit: 1,
            relationshipKeyPathsForPrefetching: ["tempBasal"]
        )

        let fetchedTempBasal = await context.perform {
            guard let fetchedResults = results as? [PumpEventStored],
                  let tempBasalEvent = fetchedResults.first,
                  let tempBasal = tempBasalEvent.tempBasal,
                  let eventTimestamp = tempBasalEvent.timestamp
            else {
                return TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: date)
            }

            let delta = Int((date.timeIntervalSince1970 - eventTimestamp.timeIntervalSince1970) / 60)
            let duration = max(0, Int(tempBasal.duration) - delta)
            let rate = tempBasal.rate as? Decimal ?? 0
            return TempBasal(duration: duration, rate: rate, temp: .absolute, timestamp: date)
        }

        guard let state = pumpManager?.status.basalDeliveryState else { return fetchedTempBasal }

        switch state {
        case .active,
             .pumpInoperable:
            return TempBasal(duration: 0, rate: 0, temp: .absolute, timestamp: date)
        case let .tempBasal(dose):
            let rate = Decimal(dose.unitsPerHour)
            let durationMin = max(0, Int((dose.endDate.timeIntervalSince1970 - date.timeIntervalSince1970) / 60))
            return TempBasal(duration: durationMin, rate: rate, temp: .absolute, timestamp: date)
        default:
            return fetchedTempBasal
        }
    }

    private func enactDetermination(
        determinationID: NSManagedObjectID, selectedPump: PumpManager?, mode: DosingMode, modeRevision: UUID
    ) async throws -> AutomaticEnactment {
        guard let activePump = selectedPump else {
            throw APSError.apsError(message: "Pump not set")
        }
        try validateSelectedPump(activePump)

        if activePump.status.pumpStatus.suspended {
            info(.loop, "Determination not enacted: pump suspended")
            return .notEnacted
        }

        // Unable to do temp basal during manual temp basal 😁
        if isManualTempBasal {
            throw APSError.manualBasalTemp(message: "Loop not possible during the manual basal temp")
        }

        let values = try await setValues(determinationID: determinationID)
        return try await Self.enactAutomaticCommands(
            for: mode,
            currentMode: { self.settings.dosingMode },
            sameModeRevision: { self.basalTransition.revision == modeRevision },
            values: values,
            basal: { try await self.performBasal(pump: activePump, mode: mode, rate: $0, duration: $1) },
            bolus: { try await self.performBolus(pump: activePump, smbToDeliver: $0) }
        )
    }

    @discardableResult static func enactAutomaticCommands(
        for mode: DosingMode,
        currentMode: () -> DosingMode,
        sameModeRevision: () -> Bool = { true },
        values: (rate: NSDecimalNumber?, duration: TimeInterval?, smb: NSDecimalNumber?),
        basal: (NSDecimalNumber, TimeInterval) async throws -> Void,
        bolus: (NSDecimalNumber) async throws -> Void
    ) async throws -> AutomaticEnactment {
        guard mode.automation != .off, currentMode() == mode, sameModeRevision() else {
            return .skippedAfterModeChange
        }
        var basalConfirmed = false
        if let rate = values.rate, let duration = values.duration {
            do {
                try await basal(rate, duration)
            } catch is ModeChangedBeforeBasal {
                return .skippedAfterModeChange
            }
            basalConfirmed = true
            info(.loop, "Temp basal enacted: \(rate) U/h for \(Int(duration / 60)) min")
        }

        // The user can change modes while the pump is confirming the temp basal.
        guard currentMode() == mode, sameModeRevision() else {
            return basalConfirmed ? .basalOnlyAfterModeChange : .skippedAfterModeChange
        }
        if let smb = values.smb, smb.compare(NSDecimalNumber(value: 0)) == .orderedDescending {
            guard mode.automation == .full else {
                throw APSError.invalidPumpState(message: String(localized: "The current dosing mode does not allow this automatic bolus"))
            }
            do {
                try await bolus(smb)
            } catch {
                if basalConfirmed {
                    throw BolusFailureAfterBasal(underlying: error)
                }
                throw error
            }
            info(.loop, "SMB enacted: \(smb) U")
        }
        return .enacted
    }

    private func setValues(determinationID: NSManagedObjectID) async throws
        -> (NSDecimalNumber?, TimeInterval?, NSDecimalNumber?)
    {
        let context = coreDataStack.newTaskContext()
        context.name = "setValues"
        return try await context.perform {
            guard let determination = try context.existingObject(with: determinationID) as? OrefDetermination else {
                throw APSError.apsError(message: "Determination not found")
            }
            let duration = determination.duration.map { TimeInterval(truncating: $0) * 60 }
            return (determination.rate, duration, determination.smbToDeliver)
        }
    }

    func performBasal(
        pump: PumpManager,
        mode: DosingMode,
        rate: NSDecimalNumber,
        duration: TimeInterval
    ) async throws {
        // the algorithm already floored this against the pump's own table, so don't floor it
        // again here: the Decimal -> Double hop can land a hair low and cost a whole increment
        let unitsPerHour = rate.decimalValue.nearestDouble
        if pump.roundToSupportedBasalRate(unitsPerHour: unitsPerHour) != unitsPerHour {
            debug(.pump, "Temp basal \(unitsPerHour) U/h is not on the pump's rate table")
        }
        guard settings.dosingMode == mode, basalTransition.begin(on: ObjectIdentifier(pump), for: mode) else {
            throw ModeChangedBeforeBasal()
        }
        let prior = pump.status.basalDeliveryState
        do {
            try validateAutomaticPump(pump)
            try await pump.enactTempBasal(unitsPerHour: unitsPerHour, for: duration)
        } catch {
            // A rejected replacement can leave the prior automatic temp active.
            // Never retry a cancellation or act on an uncertain delivery.
            let checkPrior = Self.canCheckPreviousTemp(after: error, duration: duration, prior: prior)
            if let request = basalTransition.finish(checkActiveTemp: checkPrior, liveMode: settings.dosingMode),
               case let .tempBasal(previous) = prior {
                do {
                    try await cancelAutomaticTempBasal(on: pump, request: request, matching: previous)
                } catch {
                    warning(.pump, "Could not clear previous temp basal for basal testing", error: error)
                }
            }
            throw error
        }
        if let request = basalTransition.finish(checkActiveTemp: duration > 0, liveMode: settings.dosingMode) {
            do {
                try await cancelAutomaticTempBasal(on: pump, request: request)
            } catch {
                throw CancellationFailureAfterBasal(underlying: error)
            }
        }
    }

    static func canCheckPreviousTemp(
        after error: Error, duration: TimeInterval, prior: PumpManagerStatus.BasalDeliveryState?
    ) -> Bool {
        guard duration > 0, case let .tempBasal(previous) = prior, previous.automatic == true else { return false }
        if case .uncertainDelivery = BolusEnactmentResult.failure(message: "", error: error) { return false }
        return true
    }

    private func performBolus(
        pump: PumpManager,
        smbToDeliver: NSDecimalNumber
    ) async throws {
        try validateAutomaticPump(pump)
        try await pump.enactBolus(
            units: smbToDeliver.decimalValue.nearestDouble,
            activation: .automatic
        )
        bolusProgress.send(0)
    }

    private func validateSelectedPump(_ pump: PumpManager) throws {
        guard pumpManager === pump else {
            throw APSError.invalidPumpState(message: String(localized: "Pump changed before the decision was enacted"))
        }
    }

    private func validateAutomaticPump(_ pump: PumpManager) throws {
        try validateSelectedPump(pump)
        try Self.validateAutomaticDelivery(status: pump.status, manualTempBasal: isManualTempBasal)
    }

    static func validateAutomaticDelivery(status: PumpManagerStatus, manualTempBasal: Bool) throws {
        guard !status.deliveryIsUncertain else {
            throw APSError.invalidPumpState(message: String(localized: "Pump delivery is uncertain"))
        }
        guard !manualTempBasal, status.basalDeliveryState?.isManualTempBasal != true else {
            throw APSError.manualBasalTemp(message: "Loop not possible during the manual basal temp")
        }
    }

    static func applyEnactment(_ outcome: AutomaticEnactment, to determination: OrefDetermination, at date: Date) {
        // Core Data has a single enacted flag. Only the confirmed command may
        // be present when marking the determination enacted for UI and export.
        if outcome == .basalCancellationFailed {
            determination.smbToDeliver = nil
            determination.reason = OpenAPS.reasonWithoutAutomaticBolus(
                determination.reason ?? "", note: "Temp basal confirmed. Cancellation for basal testing not confirmed."
            )
        } else if outcome == .basalOnlyAfterModeChange {
            let hadBolus = (determination.smbToDeliver?.decimalValue ?? 0) > 0
            determination.smbToDeliver = nil
            let note = hadBolus ? "Temp basal confirmed. Automatic bolus skipped after dosing mode changed." :
                "Temp basal confirmed during dosing mode change."
            determination.reason = OpenAPS.reasonWithoutAutomaticBolus(determination.reason ?? "", note: note)
        } else if outcome == .basalConfirmedBolusFailed {
            // The pump confirmed the basal, but the bolus was definitively
            // rejected. Keep the loop error without reporting an undelivered SMB.
            determination.smbToDeliver = nil
            determination.reason = OpenAPS.reasonWithoutAutomaticBolus(
                determination.reason ?? "", note: "Temp basal confirmed. Automatic bolus failed."
            )
        } else if outcome == .skippedAfterModeChange {
            determination.reason = OpenAPS.reasonWithoutAutomaticBolus(
                determination.reason ?? "", note: "Dosing mode changed. No automatic command sent."
            )
        } else if outcome == .basalConfirmedBolusUncertain {
            determination.reason = OpenAPS.reasonWithoutAutomaticBolus(
                determination.reason ?? "", note: "Temp basal confirmed. Automatic bolus delivery uncertain."
            )
        }
        determination.timestamp = date
        determination.enacted = outcome == .enacted || outcome == .basalOnlyAfterModeChange ||
            outcome == .basalCancellationFailed || outcome == .basalConfirmedBolusFailed
        determination.isUploadedToNS = false
    }

    // Both writers read the row and save under this lock. When an unchanged
    // false upload flag is not dirty, a property-level merge can otherwise
    // retain a receipt committed for the old suggestion during finalization.
    static let determinationCommitLock = NSLock()

    private func reportEnacted(determinationID: NSManagedObjectID, outcome: AutomaticEnactment) async {
        do {
            let context = coreDataStack.newTaskContext()
            context.name = "reportEnacted"
            try await context.perform {
                Self.determinationCommitLock.lock()
                defer { Self.determinationCommitLock.unlock() }
                guard let determinationUpdated = try context
                    .existingObject(with: determinationID) as? OrefDetermination
                else {
                    debug(.loop, "Determination to mark as enacted no longer exists")
                    return
                }

                Self.applyEnactment(outcome, to: determinationUpdated, at: Date())

                guard context.hasChanges else { return }
                try context.save()
                debug(.loop, "Determination enactment: \(outcome)")
            }
        } catch {
            warning(.storage, "Saving the enacted status failed", error: error)
        }
    }

    private func roundDouble(_ double: Double, _ digits: Double) -> Double {
        let rounded = round(Double(double) * pow(10, digits)) / pow(10, digits)
        return rounded
    }

    /// Synchronously fetches glucose on the given context. Must be called from within a `perform`/`performAndWait` block of that context
    private func fetchGlucose(
        on context: NSManagedObjectContext,
        predicate: NSPredicate,
        fetchLimit: Int? = nil,
        batchSize: Int? = nil
    ) throws -> [GlucoseStored] {
        let results = try coreDataStack.fetchEntities(
            ofType: GlucoseStored.self,
            onContext: context,
            predicate: predicate,
            key: "date",
            ascending: false,
            fetchLimit: fetchLimit,
            batchSize: batchSize
        )
        guard let glucoseResults = results as? [GlucoseStored] else {
            throw CoreDataError.fetchError(function: #function, file: #file)
        }
        return glucoseResults
    }

    private func loopStats(loopStatRecord: LoopStats) {
        let context = coreDataStack.newTaskContext()
        context.name = "loopStats.save"
        context.perform {
            let nLS = LoopStatRecord(context: context)
            nLS.start = loopStatRecord.start
            nLS.end = loopStatRecord.end ?? Date()
            nLS.loopStatus = loopStatRecord.loopStatus
            nLS.duration = loopStatRecord.duration ?? 0.0
            nLS.interval = loopStatRecord.interval ?? 0.0

            do {
                guard context.hasChanges else { return }
                try context.save()
            } catch {
                warning(.storage, "Saving loop statistics failed", error: error)
            }
        }
    }

    private var transientCategoryFirstSeen: [String: Date] = [:]
    private var transientCategoryCount: [String: Int] = [:]
    private static let transientDwellThreshold: TimeInterval = 60
    private static let transientCountThreshold = 2

    /// Set by `markNextLoopUserInitiated()` (e.g. force-loop button), consumed
    /// on the next entry into `loop()` so that errors during a user-initiated
    /// loop surface immediately instead of being suppressed by dwell logic.
    @SyncAccess private var nextLoopUserInitiated: Bool = false
    private var currentLoopUserInitiated: Bool = false

    func markNextLoopUserInitiated() {
        nextLoopUserInitiated = true
    }

    private func processError(_ error: Error) {
        lastError.send(error)
        surfaceErrorIfNeeded(error)
    }

    private func surfaceErrorIfNeeded(_ error: Error) {
        let category = TrioAlertClassifier.categorize(error: error)
        let key = String(describing: category)

        if category.shouldFireImmediately || currentLoopUserInitiated {
            transientCategoryFirstSeen.removeValue(forKey: key)
            transientCategoryCount.removeValue(forKey: key)
            issueAlertForError(error, category: category)
            return
        }

        let now = Date()
        let firstSeen = transientCategoryFirstSeen[key] ?? now
        let count = (transientCategoryCount[key] ?? 0) + 1
        let dwellElapsed = now.timeIntervalSince(firstSeen)
        let dwellMet = dwellElapsed >= Self.transientDwellThreshold
        let countMet = count >= Self.transientCountThreshold

        if dwellMet || countMet {
            transientCategoryFirstSeen.removeValue(forKey: key)
            transientCategoryCount.removeValue(forKey: key)
            issueAlertForError(error, category: category)
        } else {
            transientCategoryFirstSeen[key] = firstSeen
            transientCategoryCount[key] = count
            debug(
                .alerts,
                "Alert for transient \(category) held back: \(count) of \(Self.transientCountThreshold) occurrences, \(Int(dwellElapsed)) of \(Int(Self.transientDwellThreshold)) s"
            )
        }
    }

    private func issueAlertForCategory(_ category: TrioAlertCategory, title: String, body: String) {
        let content = Alert.Content(
            title: title,
            body: body,
            acknowledgeActionButtonLabel: String(localized: "OK")
        )
        let alert = Alert(
            identifier: Alert.Identifier(managerIdentifier: "trio.aps", alertIdentifier: category.alertIdentifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: category.interruptionLevel
        )
        trioAlertManager?.issueAlert(alert)
    }

    private func issueAlertForError(_ error: Error, category: TrioAlertCategory) {
        let (title, body) = describeForAlert(error)
        let content = Alert.Content(
            title: title,
            body: body,
            acknowledgeActionButtonLabel: "OK"
        )
        let alert = Alert(
            identifier: Alert.Identifier(managerIdentifier: "trio.aps", alertIdentifier: category.alertIdentifier),
            foregroundContent: content,
            backgroundContent: content,
            trigger: .immediate,
            interruptionLevel: category.interruptionLevel
        )
        trioAlertManager?.issueAlert(alert)
    }

    private func describeForAlert(_ error: Error) -> (title: String, body: String) {
        if let apsError = error as? APSError {
            switch apsError {
            case let .pumpError(inner):
                return (
                    String(localized: "Pump Error"),
                    String(localized: "Trio could not communicate with the pump. Check the pump and try again.")
                        + "\n\n\(inner.localizedDescription)"
                )
            case let .invalidPumpState(message): return (String(localized: "Pump State Error"), message)
            case let .glucoseError(message): return (String(localized: "Glucose Error"), message)
            case let .apsError(message): return (String(localized: "Algorithm Error"), message)
            case let .manualBasalTemp(message): return (String(localized: "Manual Temp Basal Active"), message)
            }
        }
        return ("Trio", error.localizedDescription)
    }

    /// Called from the `bolusTrigger` Combine sink (already on
    /// `processQueue`) and from `doseProgressReporterDidUpdate` (the
    /// pump manager schedules the callback on `processQueue` too).
    /// Mutations are dispatched onto the queue regardless, so a future
    /// caller from another context (e.g. `cancelBolus`) stays safe.
    private func createBolusReporter() {
        if bolusReporter != nil {
            return
        }

        processQueue.async {
            self.bolusReporter = self.pumpManager?.createBolusProgressReporter(reportingOn: self.processQueue)
            self.bolusReporter?.addObserver(self)
        }
    }

    private func clearBolusReporter() {
        processQueue.async {
            self.bolusReporter?.removeObserver(self)
            self.bolusReporter = nil
            self.bolusProgress.send(nil)
        }
    }
}

private extension PumpManager {
    func enactTempBasal(
        unitsPerHour: Double,
        for duration: TimeInterval
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion: (PumpManagerError?) -> Void = { error in
                if let error = error {
                    debug(.pump, "Temp basal command failed: \(unitsPerHour) U/h for \(Int(duration / 60)) min")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
            enactTempBasal(decisionId: nil, unitsPerHour: unitsPerHour, for: duration, completion: completion)
        }
    }

    func enactBolus(units: Double, activation: BolusActivationType) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let completion: (PumpManagerError?) -> Void = { error in
                if let error = error {
                    debug(.pump, "Bolus command failed: \(units) U")
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
            enactBolus(decisionId: nil, units: units, activationType: activation, completion: completion)
        }
    }

    func cancelBolus() async throws -> DoseEntry? {
        try await withCheckedThrowingContinuation { continuation in
            self.cancelBolus { result in
                switch result {
                case let .success(dose):
                    continuation.resume(returning: dose)
                case let .failure(error):
                    continuation.resume(throwing: APSError.pumpError(error))
                }
            }
        }
    }
}

extension BaseAPSManager: SettingsObserver {
    func settingsDidChange(_ settings: TrioSettings) {
        let pump = pumpManager
        guard let request = basalTransition.changed(to: settings.dosingMode, pump: pump.map({ ObjectIdentifier($0) })),
              let pump else { return }
        Task {
            do {
                try await cancelAutomaticTempBasal(on: pump, request: request)
            } catch {
                processError(error)
            }
        }
    }

    static func canCancelForBasalTesting(status: PumpManagerStatus, manualTempBasal: Bool, matching previous: DoseEntry? = nil) throws -> Bool {
        // Preserve the host's legacy nil semantics for drivers without the
        // automatic flag. Recovery after a rejected replacement requires an
        // explicitly automatic, identical prior dose in canCheckPreviousTemp.
        guard case let .tempBasal(dose) = status.basalDeliveryState, dose.automatic ?? true else { return false }
        if let previous, dose != previous { return false }
        try validateAutomaticDelivery(status: status, manualTempBasal: manualTempBasal)
        return true
    }

    /// Only basal testing requests this transition. In other modes the temp may
    /// be protecting against a low.
    private func cancelAutomaticTempBasal(on pump: PumpManager, request: UUID, matching previous: DoseEntry? = nil) async throws {
        let identity = ObjectIdentifier(pump)
        try await basalTransition.cancelIfRequested(request, on: identity) {
            guard settings.dosingMode == .basalTesting, pumpManager === pump, !isManualTempBasal else { return }
            let initial = pump.status
            guard try Self.canCancelForBasalTesting(status: initial, manualTempBasal: isManualTempBasal, matching: previous),
                  case let .tempBasal(target) = initial.basalDeliveryState else { return }
            let program = (pump as? WalnutPumpManager)?.automaticTempBasalTarget(matching: target)
            if let walnut = pump as? WalnutPumpManager {
                guard let program else {
                    throw APSError.invalidPumpState(message: String(localized: "Pump history could not be verified"))
                }
                // A replacement can finalize the preceding temp in 0x0B, invalidating
                // the old loop decision. This mode transition is a separate decision.
                // Keep the reservation while refreshing. Never retry a sent command.
                let published: Date? = await withCheckedContinuation { continuation in
                    pump.ensureCurrentPumpData { continuation.resume(returning: $0) }
                }
                guard basalTransition.stillRequestsCancellation(on: identity), settings.dosingMode == .basalTesting,
                      pumpManager === pump, !isManualTempBasal else { return }
                guard published != nil else {
                    throw APSError.invalidPumpState(message: String(localized: "Pump history could not be verified"))
                }
                guard try Self.canCancelForBasalTesting(status: pump.status, manualTempBasal: isManualTempBasal),
                      walnut.automaticTempBasalTarget() == program else { return }
            }
            try validateSelectedPump(pump)
            guard settings.dosingMode == .basalTesting, basalTransition.stillRequestsCancellation(on: identity), !isManualTempBasal else { return }
            do {
                if let walnut = pump as? WalnutPumpManager, let program {
                    try await walnut.cancelAutomaticTempBasal(matching: program)
                } else {
                    try await pump.enactTempBasal(unitsPerHour: 0, for: 0)
                }
                info(.pump, "Temp basal cancelled for basal testing")
            } catch {
                warning(.pump, "Cancelling temp basal for basal testing failed", error: error)
                throw APSError.pumpError(error)
            }
        }
    }
}

extension BaseAPSManager: DoseProgressObserver {
    func doseProgressReporterDidUpdate(_ doseProgressReporter: DoseProgressReporter) {
        bolusProgress.send(Decimal(doseProgressReporter.progress.percentComplete))
        if doseProgressReporter.progress.isComplete {
            clearBolusReporter()
        }
    }
}

extension PumpManagerStatus {
    var pumpStatus: PumpStatus {
        let bolusing = bolusState != .noBolus
        // A halted patch or faulted pod reports .pumpInoperable; never loop against it.
        let suspended = basalDeliveryState.map { $0.isSuspended || $0 == .pumpInoperable } ?? true
        let type = suspended ? StatusType.suspended : (bolusing ? .bolusing : .normal)
        return PumpStatus(status: type, bolusing: bolusing, suspended: suspended, timestamp: Date())
    }
}
