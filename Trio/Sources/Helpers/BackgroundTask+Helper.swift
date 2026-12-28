import Foundation
import UIKit

/// Single-owner registry ensuring `endBackgroundTask` is invoked at most once per UIKit ID,
/// even if the expiration handler races with caller cleanup or fires synchronously inside `begin`.
enum BackgroundTaskTracker {
    private final class Token {
        private let lock = NSLock()
        private var id: UIBackgroundTaskIdentifier = .invalid
        private var pendingExpire = false
        private var ended = false

        func attach(_ taskID: UIBackgroundTaskIdentifier) -> Bool {
            lock.lock()
            id = taskID
            let shouldEndImmediately = pendingExpire && !ended && taskID != .invalid
            if shouldEndImmediately {
                ended = true
            }
            lock.unlock()
            return shouldEndImmediately
        }

        func claimExpiration() -> UIBackgroundTaskIdentifier? {
            lock.lock()
            defer { lock.unlock() }
            guard !ended else { return nil }
            if id == .invalid {
                pendingExpire = true
                return nil
            }
            ended = true
            return id
        }

        func claimCallerEnd() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !ended else { return false }
            ended = true
            return true
        }
    }

    private static let registryLock = NSLock()
    private static var tokens: [UIBackgroundTaskIdentifier: Token] = [:]

    static func start(
        name: String,
        begin: (_ name: String, _ handler: @escaping () -> Void) -> UIBackgroundTaskIdentifier = {
            UIApplication.shared.beginBackgroundTask(withName: $0, expirationHandler: $1)
        },
        end: @escaping (UIBackgroundTaskIdentifier) -> Void = {
            UIApplication.shared.endBackgroundTask($0)
        }
    ) -> UIBackgroundTaskIdentifier {
        let token = Token()
        let taskID = begin(name) {
            guard let expiredID = token.claimExpiration() else { return }
            registryLock.lock()
            tokens.removeValue(forKey: expiredID)
            registryLock.unlock()
            end(expiredID)
            debug(.lifecycle, "Background task '\(name)' ended in expiration handler.")
        }
        guard taskID != .invalid else {
            debug(.lifecycle, "Background task '\(name)' started with ID: \(taskID)")
            return .invalid
        }
        if token.attach(taskID) {
            end(taskID)
            debug(.lifecycle, "Background task '\(name)' ended in synchronous expiration handler.")
            return taskID
        }
        registryLock.lock()
        tokens[taskID] = token
        registryLock.unlock()
        debug(.lifecycle, "Background task '\(name)' started with ID: \(taskID)")
        return taskID
    }

    @discardableResult
    static func endOnce(
        _ taskID: UIBackgroundTaskIdentifier,
        taskName: String = "Unnamed Task",
        end: (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
    ) -> Bool {
        guard taskID != .invalid else {
            debug(.lifecycle, "Background task '\(taskName)' was already invalid or ended.")
            return false
        }
        registryLock.lock()
        let token = tokens.removeValue(forKey: taskID)
        registryLock.unlock()
        guard let token, token.claimCallerEnd() else {
            debug(.lifecycle, "Background task '\(taskName)' was already ended.")
            return false
        }
        end(taskID)
        debug(.lifecycle, "Background task '\(taskName)' ended successfully.")
        return true
    }
}

/// Ends a background task safely and ensures it is not called multiple times.
///
/// - Parameter taskID: The background task identifier to be ended.
func endBackgroundTaskSafely(_ taskID: inout UIBackgroundTaskIdentifier, taskName: String = "Unnamed Task") {
    let id = taskID
    taskID = .invalid
    BackgroundTaskTracker.endOnce(id, taskName: taskName)
}

/// Ends a background task identifier at most once without requiring mutable storage.
func endBackgroundTaskOnce(_ taskID: UIBackgroundTaskIdentifier, taskName: String = "Unnamed Task") {
    BackgroundTaskTracker.endOnce(taskID, taskName: taskName)
}

/// Starts a background task and handles its expiration safely.
///
/// - Parameter name: The background task name.
func startBackgroundTask(withName name: String) -> UIBackgroundTaskIdentifier {
    BackgroundTaskTracker.start(name: name)
}
