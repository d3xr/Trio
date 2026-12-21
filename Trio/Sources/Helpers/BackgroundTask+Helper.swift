import UIKit

/// Thread-safe holder so `beginBackgroundTask`'s expiration handler always sees
/// the real identifier returned by UIKit rather than a pre-captured `.invalid`.
private final class BackgroundTaskBox {
    private let lock = NSLock()
    var id: UIBackgroundTaskIdentifier = .invalid

    func set(_ newID: UIBackgroundTaskIdentifier) {
        lock.lock()
        id = newID
        lock.unlock()
    }

    func take() -> UIBackgroundTaskIdentifier {
        lock.lock()
        let current = id
        id = .invalid
        lock.unlock()
        return current
    }
}

/// Ends a background task safely and ensures it is not called multiple times.
///
/// - Parameter taskID: The background task identifier to be ended.
func endBackgroundTaskSafely(_ taskID: inout UIBackgroundTaskIdentifier, taskName: String = "Unnamed Task") {
    if taskID != .invalid {
        UIApplication.shared.endBackgroundTask(taskID)
        debug(.default, "Background task '\(taskName)' ended successfully.")
        taskID = .invalid
    } else {
        debug(.default, "Background task '\(taskName)' was already invalid or ended.")
    }
}

/// Starts a background task and handles its expiration safely.
///
/// - Parameter name: The background task name.
func startBackgroundTask(withName name: String) -> UIBackgroundTaskIdentifier {
    let box = BackgroundTaskBox()
    let taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
        let current = box.take()
        if current != .invalid {
            UIApplication.shared.endBackgroundTask(current)
            debug(.default, "Background task '\(name)' ended in expiration handler.")
        }
    }
    box.set(taskID)
    debug(.default, "Background task '\(name)' started with ID: \(taskID)")
    return taskID
}
