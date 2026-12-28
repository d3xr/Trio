import Combine
import CoreData
import Foundation
import OSLog
import UIKit

// Only GS1 writes supply this check. Capture it on the calling task before
// Core Data schedules work on its private queue, where task locals can be lost.
enum GS1WriteConsent {
    @TaskLocal static var isCurrent: (() -> Bool)?
}

private final class GS1WriteContext: NSManagedObjectContext {
    var consent: (() -> Bool)?

    // The last synchronous check before submission is the commit boundary.
    // Once submitted, a database write is never undone by deleting history.
    override func save() throws {
        if insertedObjects.contains(where: { $0 is GlucoseStored }), consent?() != true { throw CancellationError() }
        try super.save()
    }

    // Batch inserts (including multiple backfill points) do not call save().
    override func execute(_ request: NSPersistentStoreRequest) throws -> NSPersistentStoreResult {
        if let insert = request as? NSBatchInsertRequest, insert.entityName == "GlucoseStored", consent?() != true { throw CancellationError() }
        return try super.execute(request)
    }
}

/// A remote notification can arrive during an explicit drain. Serialize the
/// entire read/merge, including suspension on the main context and token recovery.
private actor PersistentHistoryDrains {
    private var tail: Task<Void, Never>?

    func run(_ operation: @escaping @Sendable () async -> Void) async {
        let previous = tail
        let next = Task {
            await previous?.value
            await operation()
        }
        tail = next
        await next.value
    }
}

class CoreDataStack: ObservableObject {
    static let shared = CoreDataStack()
    static let identifier = "CoreDataStack"

    private var notificationToken: NSObjectProtocol?
    private let inMemory: Bool
    private let usesAppHistoryToken: Bool
    private let tokenLock = NSLock()
    private var isolatedToken: NSPersistentHistoryToken?

    /// Debounces `NSPersistentStoreRemoteChange` bursts into a single history fetch + merge.
    /// Lossless, since `fetchHistory(after: lastToken)` drains all accumulated transactions.
    private let remoteChangeSubject = PassthroughSubject<Void, Never>()
    private var remoteChangeCancellable: AnyCancellable?
    private let historyQueue = DispatchQueue(label: "CoreDataStack.history", qos: .utility)
    private let historyDrains = PersistentHistoryDrains()

    let persistentContainer: NSPersistentContainer

    private let maxRetries = 3
    private let initializationCoordinator = CoreDataInitializationCoordinator()

    /// Emits the set of changed object IDs from each batch of persistent history transactions.
    /// Sourced from persistent history, so — unlike `NSManagedObjectContextDidSave` — it also
    /// covers `NSBatchInsertRequest`/`NSBatchDeleteRequest` and cross-process changes. App-side
    /// observers subscribe via `entityChangePublisher` and filter with `filteredByEntityName(_:)`.
    private let entityChangeSubject = PassthroughSubject<Set<NSManagedObjectID>, Never>()
    var entityChangePublisher: AnyPublisher<Set<NSManagedObjectID>, Never> {
        entityChangeSubject.eraseToAnyPublisher()
    }

    /// Ignores updates of upload flags only.
    private let contentChangeSubject = PassthroughSubject<Set<NSManagedObjectID>, Never>()
    var contentChangePublisher: AnyPublisher<Set<NSManagedObjectID>, Never> {
        contentChangeSubject.eraseToAnyPublisher()
    }

    private static let uploadFlags: Set<String> = ["isUploadedToNS", "isUploadedToHealth", "isUploadedToTidepool"]

    private init(inMemory: Bool = false, storeURL: URL? = nil) {
        self.inMemory = inMemory
        // Explicit test databases and previews must not reuse the app's history cursor.
        usesAppHistoryToken = !inMemory && storeURL == nil

        // Initialize persistent container immediately
        persistentContainer = NSPersistentContainer(
            name: "TrioCoreDataPersistentContainer",
            managedObjectModel: Self.managedObjectModel
        )

        guard let description = persistentContainer.persistentStoreDescriptions.first else {
            fatalError("Failed \(DebuggingIdentifiers.failed) to retrieve a persistent store description")
        }

        if let storeURL {
            description.url = storeURL
        } else if inMemory {
            description.url = URL(fileURLWithPath: "/dev/null")
        }

        // Enable persistent store remote change notifications
        /// - Tag: persistentStoreRemoteChange
        description.setOption(true as NSNumber, forKey: NSPersistentStoreRemoteChangeNotificationPostOptionKey)

        // Enable persistent history tracking
        /// - Tag: persistentHistoryTracking
        description.setOption(true as NSNumber, forKey: NSPersistentHistoryTrackingKey)

        // Enable lightweight migration
        /// - Tag: lightweightMigration
        description.shouldMigrateStoreAutomatically = true
        description.shouldInferMappingModelAutomatically = true

        persistentContainer.viewContext.automaticallyMergesChangesFromParent = false
        persistentContainer.viewContext.name = "viewContext"
        /// - Tag: viewContextmergePolicy
        persistentContainer.viewContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        persistentContainer.viewContext.undoManager = nil
        persistentContainer.viewContext.shouldDeleteInaccessibleFaults = true
    }

    deinit {
        if let observer = notificationToken {
            Foundation.NotificationCenter.default.removeObserver(observer)
        }
    }

    /// A persistent history token used for fetching transactions from the store
    /// Save the last token to User defaults
    private var lastToken: NSPersistentHistoryToken? {
        get {
            if usesAppHistoryToken { return UserDefaults.standard.lastHistoryToken }
            return tokenLock.withLock { isolatedToken }
        }
        set {
            if usesAppHistoryToken {
                UserDefaults.standard.lastHistoryToken = newValue
            } else {
                tokenLock.withLock { isolatedToken = newValue }
            }
        }
    }

    // Factory method for tests
    static func createForTests(storeURL: URL? = nil) async throws -> CoreDataStack {
        let stack = CoreDataStack(inMemory: storeURL == nil, storeURL: storeURL)
        try await stack.initializeStack()
        return stack
    }

    // Used for Canvas Preview
    static func preview() async throws -> CoreDataStack {
        let stack = CoreDataStack(inMemory: true)
        try await stack.initializeStack()
        return stack
    }

    // Shared managed object model
    static var managedObjectModel: NSManagedObjectModel = {
        let bundle = Bundle(for: CoreDataStack.self)
        guard let url = bundle.url(forResource: "TrioCoreDataPersistentContainer", withExtension: "momd") else {
            fatalError("Failed \(DebuggingIdentifiers.failed) to locate momd file")
        }

        // The bundle also carries the 1.0.2, Trio+ 44 and stock 1.1.0 migration sources.
        // Never infer the runtime schema from the ordering of those files.
        let current = url.appendingPathComponent("TrioCoreDataPersistentContainer.mom")
        guard let model = NSManagedObjectModel(contentsOf: current) else {
            fatalError("Failed \(DebuggingIdentifiers.failed) to load momd file")
        }

        return model
    }()

    /// Creates and configures a private queue context
    func newTaskContext() -> NSManagedObjectContext {
        // Create a private queue context
        /// - Tag: newBackgroundContext
        let taskContext: NSManagedObjectContext
        if let consent = GS1WriteConsent.isCurrent {
            let guarded = GS1WriteContext(concurrencyType: .privateQueueConcurrencyType)
            guarded.consent = consent
            guarded.persistentStoreCoordinator = persistentContainer.persistentStoreCoordinator
            taskContext = guarded
        } else {
            taskContext = persistentContainer.newBackgroundContext()
        }

        taskContext.mergePolicy = NSMergeByPropertyObjectTrumpMergePolicy
        taskContext.undoManager = nil
        return taskContext
    }

    func fetchPersistentHistory() async {
        await historyDrains.run { [self] in await drainPersistentHistory() }
    }

    private func drainPersistentHistory() async {
        do {
            try await fetchPersistentHistoryTransactionsAndChanges()
        } catch let error as NSError where error.code == NSPersistentHistoryTokenExpiredError {
            warning(.storage, "Persistent history token expired, replaying available history")
            await recoverFromExpiredHistoryToken()
        } catch {
            warning(.storage, "Fetching persistent history failed", error: error)
        }
    }

    /// Recovers the change-merge pipeline after the persistent history token expires.
    private func recoverFromExpiredHistoryToken() async {
        lastToken = nil
        do {
            try await fetchPersistentHistoryTransactionsAndChanges()
        } catch {
            warning(.storage, "Replaying persistent history failed, jumping to current token", error: error)
            let viewContext = persistentContainer.viewContext
            let currentToken = persistentContainer.persistentStoreCoordinator
                .currentPersistentHistoryToken(fromStores: nil)
            await viewContext.perform {
                viewContext.refreshAllObjects()
            }
            lastToken = currentToken
        }
    }

    // Materialize the history while its task context is alive and on its own
    // queue. The view context needs only ID notifications, ID sets and a cursor.
    private struct HistoryBatch {
        let notifications: [Foundation.Notification]
        let changedIDs: Set<NSManagedObjectID>
        let contentChangedIDs: Set<NSManagedObjectID>
        let token: NSPersistentHistoryToken

        init?(_ history: [NSPersistentHistoryTransaction]) {
            guard let last = history.last else { return nil }
            notifications = history.map { $0.objectIDNotification() }
            let changes = history.flatMap { $0.changes ?? [] }
            changedIDs = Set(changes.map(\.changedObjectID))
            contentChangedIDs = Set(
                changes.filter { change in
                    guard change.changeType == .update, let updated = change.updatedProperties else { return true }
                    return !updated.allSatisfy { CoreDataStack.uploadFlags.contains($0.name) }
                }.map(\.changedObjectID)
            )
            token = last.token
        }
    }

    private func fetchPersistentHistoryTransactionsAndChanges() async throws {
        let taskContext = newTaskContext()
        taskContext.name = "persistentHistoryContext"
//        debug(.coreData,"Start fetching persistent history changes from the store ... \(DebuggingIdentifiers.inProgress)")

        let batch = try await taskContext.perform {
            // Execute the persistent history change since the last transaction
            /// - Tag: fetchHistory
            let changeRequest = NSPersistentHistoryChangeRequest.fetchHistory(after: self.lastToken)
            let historyResult = try taskContext.execute(changeRequest) as? NSPersistentHistoryResult
            return HistoryBatch(historyResult?.result as? [NSPersistentHistoryTransaction] ?? [])
        }
        if let batch { await mergePersistentHistoryChanges(from: batch) }
    }

    private func mergePersistentHistoryChanges(from batch: HistoryBatch) async {
        // Update view context with objectIDs from history change request
        /// - Tag: mergeChanges
        let viewContext = persistentContainer.viewContext
        let changedObjectIDs = batch.changedIDs
        let contentChangedObjectIDs = batch.contentChangedIDs

        await viewContext.perform {
            for notification in batch.notifications {
                viewContext.mergeChanges(fromContextDidSave: notification)
            }

            // Updating only BolusStored/TempBasalStored fields does not dirty the parent
            // PumpEventStored row in SQLite, so NSFetchedResultsController/FetchRequest
            // watching PumpEventStored can stay stale until the parent is refreshed.
            // Work strictly on objects already registered in viewContext to avoid
            // synchronous SQLite faulting on the main thread for unloaded events.
            var notifiedObjectIDs = changedObjectIDs
            var unmatchedBolusIDs = Set<NSManagedObjectID>()
            var unmatchedTempBasalIDs = Set<NSManagedObjectID>()
            for objectID in changedObjectIDs {
                guard let entityName = objectID.entity.name,
                      entityName == "BolusStored" || entityName == "TempBasalStored"
                else { continue }
                if let child = viewContext.registeredObject(for: objectID), !child.isFault, !child.isDeleted {
                    for parentID in child.objectIDs(forRelationshipNamed: "pumpEvent") {
                        if let parent = viewContext.registeredObject(for: parentID), !parent.isFault, !parent.isDeleted {
                            viewContext.refresh(parent, mergeChanges: true)
                            notifiedObjectIDs.insert(parentID)
                        }
                    }
                } else if entityName == "BolusStored" {
                    unmatchedBolusIDs.insert(objectID)
                } else {
                    unmatchedTempBasalIDs.insert(objectID)
                }
            }
            if !unmatchedBolusIDs.isEmpty || !unmatchedTempBasalIDs.isEmpty {
                for case let parent as PumpEventStored in viewContext.registeredObjects where !parent.isFault && !parent.isDeleted {
                    let matchesBolus = !unmatchedBolusIDs.isEmpty &&
                        parent.objectIDs(forRelationshipNamed: "bolus").contains(where: unmatchedBolusIDs.contains)
                    let matchesTempBasal = !unmatchedTempBasalIDs.isEmpty &&
                        parent.objectIDs(forRelationshipNamed: "tempBasal").contains(where: unmatchedTempBasalIDs.contains)
                    if matchesBolus || matchesTempBasal {
                        viewContext.refresh(parent, mergeChanges: true)
                        notifiedObjectIDs.insert(parent.objectID)
                    }
                }
            }

            self.lastToken = batch.token

            // Notify app-side observers (services) about which objects changed. This history-sourced
            // change feed replaces the hand-rolled changedObjectsOnManagedObjectContextDidSavePublisher.
            if !notifiedObjectIDs.isEmpty {
                self.entityChangeSubject.send(notifiedObjectIDs)
            }
            if !contentChangedObjectIDs.isEmpty {
                self.contentChangeSubject.send(contentChangedObjectIDs)
            }
        }
    }

    // Clean old Persistent History
    /// - Tag: clearHistory
    func cleanupPersistentHistoryTokens(before date: Date) async {
        let taskContext = newTaskContext()
        taskContext.name = "cleanPersistentHistoryTokensContext"

        await taskContext.perform {
            let deleteHistoryTokensRequest = NSPersistentHistoryChangeRequest.deleteHistory(before: date)
            do {
                try taskContext.execute(deleteHistoryTokensRequest)
                debug(.storage, "Deleted persistent history before \(date)")
            } catch {
                warning(.storage, "Deleting persistent history before \(date) failed", error: error)
            }
        }
    }

    private func setupPersistentStoreChangeNotifications() {
        // Observe Core Data remote change notifications on the queue where the changes were made
        notificationToken = Foundation.NotificationCenter.default.addObserver(
            forName: .NSPersistentStoreRemoteChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            // Just signal here; fetching happens in the debounced pipeline below. Notifications
            // arrive on arbitrary threads, so serialize the sends via `historyQueue`.
            guard let self else { return }
            self.historyQueue.async { self.remoteChangeSubject.send() }
        }

        remoteChangeCancellable = remoteChangeSubject
            .debounce(for: .milliseconds(200), scheduler: historyQueue)
            .sink { [weak self] in
                Task { await self?.fetchPersistentHistory() }
            }

        debug(.storage, "Set up persistent store change notifications")
    }

    /// Loads the persistent stores asynchronously.
    ///
    /// Converts the synchronous NSPersistentContainer loading process into an async/await compatible
    /// function using a continuation.
    ///
    /// - Throws: Any errors encountered during the loading of persistent stores.
    /// - Returns: Void once stores are loaded successfully
    private func loadPersistentStores() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            persistentContainer.loadPersistentStores { storeDescription, error in
                if let error = error {
                    warning(.storage, "Loading persistent stores failed", error: error)
                    continuation.resume(throwing: error)
                } else {
                    debug(.storage, "Loaded persistent store \(storeDescription.url?.lastPathComponent ?? "unknown")")
                    continuation.resume(returning: ())
                }
            }
        }
    }

    /// Public entry point for initializing the CoreData stack.
    ///
    /// Uses the initialization coordinator to ensure initialization happens only once,
    /// even with concurrent calls. Subsequent calls will wait for the original initialization
    /// to complete.
    ///
    /// - Throws: Any errors that occur during initialization.
    /// - Returns: Void once initialization is complete.
    func initializeStack() async throws {
        try await initializationCoordinator.ensureInitialized {
            try await self.initializeStack(retryCount: 0)
        }
    }

    /// Private implementation of the initialization process with retry capability.
    ///
    /// Handles the actual initialization work including store loading, verification,
    /// notification setup, and error handling with retry logic.
    ///
    /// - Parameter retryCount: The current retry attempt number, starting at 0.
    /// - Throws: CoreDataError or any other error if initialization fails after all retries.
    /// - Returns: Void when initialization completes successfully.
    private func initializeStack(retryCount: Int) async throws {
        do {
            // Load stores asynchronously
            try await loadPersistentStores()

            // Verify the store is loaded
            guard persistentContainer.persistentStoreCoordinator.persistentStores.isEmpty == false else {
                let error = CoreDataError.storeNotInitializedError(function: #function, file: #file)
                throw error
            }

            setupPersistentStoreChangeNotifications()

            info(.storage, "Core Data stack initialized")

        } catch let initError {
            warning(.storage, "Core Data stack initialization failed", error: initError)

            // If we still have retries left, try again after a delay
            if retryCount < maxRetries {
                debug(.storage, "Retrying Core Data initialization (\(retryCount + 1)/\(maxRetries))")

                // Before the first unlock after a restart the store is unreadable, so wait for the unlock
                if Self.isProtectedDataUnavailableError(initError) {
                    await Self.waitForProtectedData()
                } else {
                    try await Task.sleep(for: .seconds(1))
                }

                // Retry the initialization
                try await initializeStack(retryCount: retryCount + 1)
            } else {
                // We've exhausted our retries
                error(.storage, "Core Data initialization failed after \(maxRetries) attempts")
                throw initError
            }
        }
    }
}

// MARK: - Protected Data

extension CoreDataStack {
    /// After a restart, iOS can launch Trio in the background before the first unlock, when the store file
    /// is unreadable and SQLite reports SQLITE_AUTH (23). `isProtectedDataAvailable` alone can't tell this
    /// apart from an ordinary lock, during which the store stays readable.
    static func isProtectedDataUnavailableError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if (nsError.userInfo[NSSQLiteErrorDomain] as? Int) == 23 {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isProtectedDataUnavailableError(underlying)
        }
        return false
    }

    /// Waits until protected data is available, i.e. the device has been unlocked.
    @MainActor static func waitForProtectedData(
        isAvailable: @MainActor() -> Bool = { UIApplication.shared.isProtectedDataAvailable },
        notificationCenter: Foundation.NotificationCenter = .default
    ) async {
        guard !isAvailable() else { return }
        info(.storage, "Waiting for the first unlock before opening the Core Data store")

        final class Waiter {
            var observer: NSObjectProtocol?
            var continuation: CheckedContinuation<Void, Never>?
        }
        let waiter = Waiter()

        await withCheckedContinuation { continuation in
            waiter.continuation = continuation
            let finish = {
                guard let continuation = waiter.continuation else { return }
                waiter.continuation = nil
                if let observer = waiter.observer {
                    notificationCenter.removeObserver(observer)
                }
                continuation.resume()
            }
            waiter.observer = notificationCenter.addObserver(
                forName: UIApplication.protectedDataDidBecomeAvailableNotification,
                object: nil,
                queue: .main
            ) { _ in
                MainActor.assumeIsolated { finish() }
            }
            // An unlock between the first check and adding the observer would otherwise be missed
            if isAvailable() {
                finish()
            }
        }
        info(.storage, "Device unlocked, opening the Core Data store")
    }
}

// MARK: - Delete

extension CoreDataStack {
    /// Synchronously delete entry with specified object IDs
    ///  - Tag: synchronousDelete
    func deleteObject(identifiedBy objectID: NSManagedObjectID) async {
        let viewContext = persistentContainer.viewContext

        await viewContext.perform {
            do {
                let entryToDelete = viewContext.object(with: objectID)
                viewContext.delete(entryToDelete)

                guard viewContext.hasChanges else { return }
                try viewContext.save()
                debug(.storage, "Deleted object")
            } catch {
                warning(.storage, "Deleting object failed", error: error)
            }
        }
    }

    /// Asynchronously deletes records for entities
    ///  - Tag: batchDelete
    func batchDeleteOlderThan<T: NSManagedObject>(
        _ objectType: T.Type,
        dateKey: String,
        days: Int,
        isPresetKey: String? = nil,
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) async throws {
        let taskContext = newTaskContext()
        taskContext.name = "deleteContext"
        taskContext.transactionAuthor = "batchDelete"

        // Get the number of days we want to keep the data
        guard let targetDate = Calendar.current.date(byAdding: .day, value: -days, to: Date()) else {
            throw CoreDataError.validationError(function: callingFunction, file: callingClass)
        }

        do {
            // Execute the Fetch Request
            let objectIDs = try await taskContext.perform {
                // Fetch all the objects that are older than the specified days
                let fetchRequest = NSFetchRequest<NSManagedObjectID>(entityName: String(describing: objectType))

                // Construct the predicate
                var predicates: [NSPredicate] = [NSPredicate(format: "%K < %@", dateKey, targetDate as NSDate)]
                if let isPresetKey = isPresetKey {
                    predicates.append(NSPredicate(format: "%K == NO", isPresetKey))
                }
                fetchRequest.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: predicates)
                fetchRequest.resultType = .managedObjectIDResultType

                return try taskContext.fetch(fetchRequest)
            }

            // Guard check if there are NSManagedObjects older than the specified days
            guard !objectIDs.isEmpty else {
//                debug(.coreData,"No objects found older than \(days) days.")
                return
            }

            // Execute the Batch Delete
            try await taskContext.perform {
                let batchDeleteRequest = NSBatchDeleteRequest(objectIDs: objectIDs)
                guard let fetchResult = try? taskContext.execute(batchDeleteRequest),
                      let batchDeleteResult = fetchResult as? NSBatchDeleteResult,
                      let success = batchDeleteResult.result as? Bool, success
                else {
                    throw CoreDataError.batchDeleteError(function: callingFunction, file: callingClass)
                }
            }

            debug(.storage, "Deleted \(objectType) older than \(days) days")
        } catch {
            warning(.storage, "Deleting \(objectType) older than \(days) days failed", error: error)
            throw CoreDataError.unexpectedError(error: error, function: callingFunction, file: callingClass)
        }
    }

    func batchDeleteOlderThan<Parent: NSManagedObject, Child: NSManagedObject>(
        parentType: Parent.Type,
        childType: Child.Type,
        dateKey: String,
        days: Int,
        relationshipKey: String, // The key of the Child Entity that links to the parent Entity
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) async throws {
        let taskContext = newTaskContext()
        taskContext.name = "deleteContext"
        taskContext.transactionAuthor = "batchDelete"

        // Get the target date
        guard let targetDate = Calendar.current.date(byAdding: .day, value: -days, to: Date()) else {
            throw CoreDataError.validationError(function: callingFunction, file: callingClass)
        }

        do {
            let parentObjectIDs = try await taskContext.perform {
                // Fetch Parent objects older than the target date
                let fetchParentRequest = NSFetchRequest<NSManagedObjectID>(entityName: String(describing: parentType))
                fetchParentRequest.predicate = NSPredicate(format: "%K < %@", dateKey, targetDate as NSDate)
                fetchParentRequest.resultType = .managedObjectIDResultType

                return try taskContext.fetch(fetchParentRequest)
            }

            guard !parentObjectIDs.isEmpty else {
//                debug(.coreData,"No \(parentType) objects found older than \(days) days.")
                return
            }

            let childObjectIDs = try await taskContext.perform {
                // Fetch Child objects related to the fetched Parent objects
                let fetchChildRequest = NSFetchRequest<NSManagedObjectID>(entityName: String(describing: childType))
                fetchChildRequest.predicate = NSPredicate(format: "ANY %K IN %@", relationshipKey, parentObjectIDs)
                fetchChildRequest.resultType = .managedObjectIDResultType

                return try taskContext.fetch(fetchChildRequest)
            }

            guard !childObjectIDs.isEmpty else {
//                debug(.coreData,"No \(childType) objects found related to \(parentType) objects older than \(days) days.")
                return
            }

            // Execute the batch delete for Child objects
            try await taskContext.perform {
                let batchDeleteRequest = NSBatchDeleteRequest(objectIDs: childObjectIDs)
                guard let fetchResult = try? taskContext.execute(batchDeleteRequest),
                      let batchDeleteResult = fetchResult as? NSBatchDeleteResult,
                      let success = batchDeleteResult.result as? Bool, success
                else {
                    throw CoreDataError.batchDeleteError(function: callingFunction, file: callingClass)
                }
            }

            debug(.storage, "Deleted \(childType) of \(parentType) older than \(days) days")
        } catch {
            warning(.storage, "Deleting \(childType) of \(parentType) older than \(days) days failed", error: error)
            throw CoreDataError.unexpectedError(error: error, function: callingFunction, file: callingClass)
        }
    }
}

// MARK: - Fetch Requests

extension CoreDataStack {
    // Fetch in background thread
    /// - Tag: backgroundFetch
    func fetchEntities<T: NSManagedObject>(
        ofType type: T.Type,
        onContext context: NSManagedObjectContext,
        predicate: NSPredicate,
        key: String,
        ascending: Bool,
        fetchLimit: Int? = nil,
        batchSize: Int? = nil,
        propertiesToFetch: [String]? = nil,
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) throws -> [Any] {
        let request = NSFetchRequest<NSFetchRequestResult>(entityName: String(describing: type))
        request.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        request.predicate = predicate
        if let limit = fetchLimit {
            request.fetchLimit = limit
        }
        if let batchSize = batchSize {
            request.fetchBatchSize = batchSize
        }
        if let propertiesToFetch = propertiesToFetch {
            request.propertiesToFetch = propertiesToFetch
            request.resultType = .dictionaryResultType
        } else {
            request.resultType = .managedObjectResultType
        }

        /// we need to ensure that the fetch immediately returns a value as long as the whole app does not use the async await pattern, otherwise we could perform this asynchronously with backgroundContext.perform and not block the thread
        return try context.performAndWait {
            do {
                if propertiesToFetch != nil {
                    return try context.fetch(request) as? [[String: Any]] ?? []
                } else {
                    return try context.fetch(request) as? [T] ?? []
                }
            } catch {
                throw CoreDataError.fetchError(
                    function: callingFunction,
                    file: callingClass
                )
            }
        }
    }

    // Fetch Async
    func fetchEntitiesAsync<T: NSManagedObject>(
        ofType type: T.Type,
        onContext context: NSManagedObjectContext,
        predicate: NSPredicate,
        key: String,
        ascending: Bool,
        fetchLimit: Int? = nil,
        batchSize: Int? = nil,
        propertiesToFetch: [String]? = nil,
        relationshipKeyPathsForPrefetching: [String]? = nil,
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) async throws -> Any {
        let request: NSFetchRequest<NSFetchRequestResult> = NSFetchRequest(entityName: String(describing: type))
        request.sortDescriptors = [NSSortDescriptor(key: key, ascending: ascending)]
        request.predicate = predicate

        if let limit = fetchLimit {
            request.fetchLimit = limit
        }
        if let batchSize = batchSize {
            request.fetchBatchSize = batchSize
        }
        if let propertiesToFetch = propertiesToFetch {
            request.propertiesToFetch = propertiesToFetch
            request.resultType = .dictionaryResultType
        } else {
            request.resultType = .managedObjectResultType
        }
        if let prefetchKeyPaths = relationshipKeyPathsForPrefetching {
            request.relationshipKeyPathsForPrefetching = prefetchKeyPaths
        }

        return try await context.perform {
            do {
                if propertiesToFetch != nil {
                    return try context.fetch(request) as? [[String: Any]] ?? []
                } else {
                    return try context.fetch(request) as? [T] ?? []
                }
            } catch let error as NSError {
                throw CoreDataError.unexpectedError(
                    error: error,
                    function: callingFunction,
                    file: callingClass
                )
            }
        }
    }

    // Get NSManagedObject
    func getNSManagedObject<T: NSManagedObject>(
        with ids: [NSManagedObjectID],
        context: NSManagedObjectContext,
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) async throws -> [T] {
        try await context.perform {
            var objects = [T]()
            do {
                for id in ids {
                    if let object = try context.existingObject(with: id) as? T {
                        objects.append(object)
                    }
                }
                return objects
            } catch {
                throw CoreDataError.fetchError(
                    function: callingFunction,
                    file: callingClass
                )
            }
        }
    }
}

// MARK: - Save

/// This function is used when terminating the App to ensure any unsaved changes on the view context made their way to the persistent container
extension CoreDataStack {
    func save() {
        let context = persistentContainer.viewContext

        guard context.hasChanges else { return }

        do {
            try context.save()
        } catch let saveError {
            error(.storage, "Saving view context failed", error: saveError)
        }
    }
}

extension NSManagedObjectContext {
    // takes a context as a parameter to be executed either on the main thread or on a background thread
    /// - Tag: save
    func saveContext(
        onContext: NSManagedObjectContext,
        callingFunction: String = #function,
        callingClass: String = #fileID
    ) throws {
        do {
            guard onContext.hasChanges else { return }
            try onContext.save()
            debug(.storage, "Saved context in \(callingClass) \(callingFunction)")
        } catch let error as NSError {
            warning(.storage, "Saving context in \(callingClass) \(callingFunction) failed", error: error)
            throw error
        }
    }
}
