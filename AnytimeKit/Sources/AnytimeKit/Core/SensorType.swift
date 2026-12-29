import Foundation

/// CGM sensors this kit drives.
public enum SensorType: String, CaseIterable, Codable, Identifiable, Sendable {
    case anytime

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .anytime: return "Anytime"
        }
    }

    public var manufacturer: String {
        switch self {
        case .anytime: return "Yuwell"
        }
    }

    /// Advisory ceiling for sensor life. Readings are never gated on this.
    public var maxLifetimeDays: Int {
        switch self {
        case .anytime: return 16
        }
    }

    public var warmupMinutes: Int {
        switch self {
        case .anytime: return 60 // default only: AnytimeCGMManager overrides it per family (see AnytimeFamilyEntry.warmupMinutes)
        }
    }

    /// Anytime's family/model comes from the device name (`AnytimeFamilyTable.resolve`),
    /// not a QR.
    public var requiresQR: Bool {
        switch self {
        case .anytime: return false
        }
    }

    public var sfSymbol: String {
        switch self {
        case .anytime: return "dot.radiowaves.right"
        }
    }
}

public enum SensorStatus: String, Codable, Sendable {
    case notStarted = "not_started"
    case warmingUp = "warming_up"
    case active
    case expiringSoon = "expiring_soon"
    case expired
    case error
    case unknown

    public var isUsable: Bool {
        switch self {
        case .active,
             .expiringSoon: return true
        default: return false
        }
    }
}
