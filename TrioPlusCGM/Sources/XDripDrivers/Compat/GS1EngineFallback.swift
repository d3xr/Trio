// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++: GS1Native (the Kotlin/Native V115G calculation) is an optional binary,
// fetched by scripts/fetch-gs1native.sh. When it is absent, these stand-ins keep
// GS1Session compiling with the same API. The default engine reports
// `.invalidConfiguration`, so GS1Session never publishes glucose. Tests install a
// synthetic engine through `GS1EngineFallbackFactory`.
#if !canImport(GS1Native)
import Foundation

public final class KotlinByteArray {
    private var bytes: [Int8]
    public init(size: Int32) { bytes = [Int8](repeating: 0, count: Int(max(0, size))) }
    public var size: Int32 { Int32(bytes.count) }
    public func get(index: Int32) -> Int8 { bytes[Int(index)] }
    public func set(index: Int32, value: Int8) { bytes[Int(index)] = value }
}

public final class KotlinFloat {
    public let floatValue: Float
    public init(value: Float) { floatValue = value }
}

public final class GS1CoreStatus: Equatable {
    public let name: String
    private init(_ name: String) { self.name = name }
    public static let correction = GS1CoreStatus("CORRECTION")
    public static let noCorrection = GS1CoreStatus("NO_CORRECTION")
    public static let invalidConfiguration = GS1CoreStatus("INVALID_CONFIGURATION")
    public static let invalidInput = GS1CoreStatus("INVALID_INPUT")
    public static let nonContiguousIndex = GS1CoreStatus("NON_CONTIGUOUS_INDEX")
    public static func == (lhs: GS1CoreStatus, rhs: GS1CoreStatus) -> Bool { lhs === rhs }
}

public final class GS1CoreResult {
    public let status: GS1CoreStatus
    public let sensorIndex: Int32
    public let finalMmol: KotlinFloat?
    public init(status: GS1CoreStatus, sensorIndex: Int32, finalMmol: Float?) {
        self.status = status; self.sensorIndex = sensorIndex; self.finalMmol = finalMmol.map { KotlinFloat(value: $0) }
    }
}

/// Minimal interface of the native V115G engine.
public protocol GS1CalculationEngine: AnyObject {
    var lastAcceptedIndex: Int32 { get }
    func accept(rawMmol: Float, temperatureC: Float, index: Int32) -> GS1CoreResult
    func snapshot() -> [UInt8]?
    func restore(snapshot: [UInt8]) -> Bool
}

public enum GS1EngineFallbackFactory {
    /// Replaced only by tests. Production without GS1Native has no engine.
    nonisolated(unsafe) public static var make: ((String, Float) -> GS1CalculationEngine)? = nil
    public static var isNativeAvailable: Bool { false }
}

public final class GS1V115GEngine {
    private let backing: GS1CalculationEngine?
    public init(sensorIdentity: String, factorySensitivity: Float) {
        backing = GS1EngineFallbackFactory.make?(sensorIdentity, factorySensitivity)
    }
    public var lastAcceptedIndex: Int32 { backing?.lastAcceptedIndex ?? 0 }
    public func accept(rawMmol: Float, temperatureC: Float, index: Int32) -> GS1CoreResult {
        backing?.accept(rawMmol: rawMmol, temperatureC: temperatureC, index: index)
            ?? GS1CoreResult(status: .invalidConfiguration, sensorIndex: index, finalMmol: nil)
    }
    public func snapshot() -> KotlinByteArray? {
        guard let bytes = backing?.snapshot() else { return nil }
        let array = KotlinByteArray(size: Int32(bytes.count))
        for (i, b) in bytes.enumerated() { array.set(index: Int32(i), value: Int8(bitPattern: b)) }
        return array
    }
    public func restore(snapshot: KotlinByteArray) -> Bool {
        backing?.restore(snapshot: (0 ..< snapshot.size).map { UInt8(bitPattern: snapshot.get(index: $0)) }) ?? false
    }
}
#else
public enum GS1EngineFallbackFactory {
    public static var isNativeAvailable: Bool { true }
}
#endif
