// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++: Linux-only stand-ins for Objective-C runtime and Combine features that
// Apple's Foundation makes implicitly available to the imported drivers.
#if os(Linux)
import Foundation

public protocol ObservableObject: AnyObject {}

@propertyWrapper
public struct Published<Value> {
    public var wrappedValue: Value
    public init(wrappedValue: Value) { self.wrappedValue = wrappedValue }
}

enum objc_AssociationPolicy { case OBJC_ASSOCIATION_RETAIN_NONATOMIC, OBJC_ASSOCIATION_ASSIGN }

private final class AssociatedStore: @unchecked Sendable {
    let lock = NSLock()
    var values: [ObjectIdentifier: [UnsafeRawPointer: Any]] = [:]
}
private let associated = AssociatedStore()

func objc_setAssociatedObject(_ object: AnyObject, _ key: UnsafeRawPointer, _ value: Any?, _ policy: objc_AssociationPolicy) {
    associated.lock.lock(); defer { associated.lock.unlock() }
    associated.values[ObjectIdentifier(object), default: [:]][key] = value
}

func objc_getAssociatedObject(_ object: AnyObject, _ key: UnsafeRawPointer) -> Any? {
    associated.lock.lock(); defer { associated.lock.unlock() }
    return associated.values[ObjectIdentifier(object)]?[key]
}
#endif
