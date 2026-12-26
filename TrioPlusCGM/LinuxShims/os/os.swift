// SPDX-License-Identifier: AGPL-3.0-or-later
// Linux-only test stand-in for Apple's os.log API surface used by the imported drivers.
// Messages are discarded unless TRIOPLUS_CGM_TEST_LOG=1.
import Foundation

public struct OSLogType: Equatable, Sendable {
    let raw: UInt8
    public static let `default` = OSLogType(raw: 0)
    public static let info = OSLogType(raw: 1)
    public static let debug = OSLogType(raw: 2)
    public static let error = OSLogType(raw: 16)
    public static let fault = OSLogType(raw: 17)
}

public final class OSLog: @unchecked Sendable {
    public let subsystem: String
    public let category: String
    public init(subsystem: String, category: String) { self.subsystem = subsystem; self.category = category }
    public static let `default` = OSLog(subsystem: "", category: "")
    public static let disabled = OSLog(subsystem: "", category: "disabled")
}

private let verbose = ProcessInfo.processInfo.environment["TRIOPLUS_CGM_TEST_LOG"] == "1"

public func os_log(_ message: StaticString, log: OSLog = .default, type: OSLogType = .default, _ args: CVarArg...) {
    guard verbose else { return }
    let format = message.description.replacingOccurrences(of: "{public}", with: "").replacingOccurrences(of: "{private}", with: "")
    print("[\(log.category)] " + String(format: format, arguments: args))
}

public func os_log(_ type: OSLogType, log: OSLog = .default, _ message: StaticString, _ args: CVarArg...) {
    guard verbose else { return }
    print("[\(log.category)] \(message)")
}
