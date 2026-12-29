// Ported from JugglucoNG Common/.../drivers/anytime/AnytimeConstants.kt (family table + resolution).
import Foundation

enum AnytimeFamily: String {
    case ct2 = "CT2"
    case ct2_5 = "CT2.5"
    case ct3 = "CT3"
    case ct3Plus = "CT3-Plus"
    case ct3Yuwell = "CT3-Yuwell"
    case ct3Ultrasonic = "CT3-Ultrasonic"
    case ct4 = "CT4"
    case ct5 = "CT5"
    case unknown = "Unknown"

    var needsLegacyUuids: Bool { self == .ct2 }
}

/// Per-prefix descriptor. `algorithm` is the vendor JNI dispatch id; `endNumber` is the
/// nominal record horizon (20 readings/hour × 24h).
struct AnytimeFamilyEntry: Equatable {
    let prefix: String
    let family: AnytimeFamily
    let algorithm: Int
    let endNumber: Int

    var ratedLifetimeDays: Int { endNumber / 20 / 24 }
    var matchUpper: String { prefix.uppercased() }

    /// How long the sensor's first records are unreliable. Values follow JugglucoNG's
    /// `AnytimeProfileResolver`: CT2 is `initNumber × 3 min` (SN06/SN12 = 60 records,
    /// the rest 20), CT5 is 40 min, everything else 60 min. Only CT2 SN08 = 60 min has
    /// been confirmed on a live sensor.
    var warmupMinutes: Int {
        switch family {
        case .ct2: return (prefix == "SN06" || prefix == "SN12") ? 180 : 60
        case .ct5: return 40
        default: return 60
        }
    }
}

enum AnytimeFamilyTable {
    static let table: [AnytimeFamilyEntry] = [
        // CT2 (legacy 0xFFF0 chip) — "CT-14" is the product among these prefixes.
        .init(prefix: "SN04", family: .ct2, algorithm: 8, endNumber: 6740),
        .init(prefix: "SN06", family: .ct2, algorithm: 6, endNumber: 3420),
        .init(prefix: "SN08", family: .ct2, algorithm: 1, endNumber: 6720),
        .init(prefix: "SN12", family: .ct2, algorithm: 1, endNumber: 4800),
        .init(prefix: "SN18", family: .ct2, algorithm: 7, endNumber: 3380),
        .init(prefix: "SN20", family: .ct2, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN22", family: .ct2, algorithm: 1, endNumber: 4800),
        .init(prefix: "SN48", family: .ct2, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN50", family: .ct2, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN52", family: .ct2, algorithm: 7, endNumber: 6740),
        // CT2.5
        .init(prefix: "SN30", family: .ct2_5, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN32", family: .ct2_5, algorithm: 7, endNumber: 3380),
        .init(prefix: "SN36", family: .ct2_5, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN38", family: .ct2_5, algorithm: 7, endNumber: 6740),
        .init(prefix: "SN40", family: .ct2_5, algorithm: 7, endNumber: 6740),
        // CT3
        .init(prefix: "SN16", family: .ct3, algorithm: 3, endNumber: 6740),
        // CT3 Yuwell
        .init(prefix: "SN26", family: .ct3Yuwell, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN28", family: .ct3Yuwell, algorithm: 3, endNumber: 3380),
        .init(prefix: "SN42", family: .ct3Yuwell, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN46", family: .ct3Yuwell, algorithm: 3, endNumber: 6740),
        // CT3 Plus
        .init(prefix: "SN56", family: .ct3Plus, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN58", family: .ct3Plus, algorithm: 3, endNumber: 3380),
        .init(prefix: "SN60", family: .ct3Plus, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN62", family: .ct3Plus, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN66", family: .ct3Plus, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN68", family: .ct3Plus, algorithm: 3, endNumber: 6740),
        .init(prefix: "SN70", family: .ct3Plus, algorithm: 12, endNumber: 6740),
        // CT3 Ultrasonic
        .init(prefix: "SN17", family: .ct3Ultrasonic, algorithm: 9, endNumber: 6740),
        .init(prefix: "SN27", family: .ct3Ultrasonic, algorithm: 12, endNumber: 6740),
        .init(prefix: "SN29", family: .ct3Ultrasonic, algorithm: 12, endNumber: 3380),
        .init(prefix: "SN43", family: .ct3Ultrasonic, algorithm: 9, endNumber: 6740),
        .init(prefix: "SN47", family: .ct3Ultrasonic, algorithm: 9, endNumber: 6740),
        .init(prefix: "SN96", family: .ct3Ultrasonic, algorithm: 12, endNumber: 6740),
        .init(prefix: "SN98", family: .ct3Ultrasonic, algorithm: 12, endNumber: 6740),
        // CT4 (voltage-switching)
        .init(prefix: "SN72", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN76", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN78", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN80", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN82", family: .ct4, algorithm: 10, endNumber: 3860),
        .init(prefix: "SN86", family: .ct4, algorithm: 10, endNumber: 3860),
        .init(prefix: "SN87", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN88", family: .ct4, algorithm: 10, endNumber: 7220),
        .init(prefix: "SN90", family: .ct4, algorithm: 10, endNumber: 4820),
        // CT5
        .init(prefix: "Anytime", family: .ct5, algorithm: 11, endNumber: 7695)
    ]

    static let unknown = AnytimeFamilyEntry(prefix: "UNKNOWN", family: .unknown, algorithm: 3, endNumber: 6740)

    static func resolve(_ deviceName: String?) -> AnytimeFamilyEntry {
        let trimmed = (deviceName ?? "").trimmingCharacters(in: .whitespaces)
        if trimmed.count < 4 { return unknown }
        let upper = trimmed.uppercased()
        return table.first { upper.hasPrefix($0.matchUpper) } ?? unknown
    }

    static func isCt2(_ entry: AnytimeFamilyEntry) -> Bool { entry.family == .ct2 }
    static func isCt4(_ entry: AnytimeFamilyEntry) -> Bool { entry.family == .ct4 }

    /// Families the ported table places on the wide record layout. A sensor that turns out to be
    /// wide but is not one of these is a sensor the table could not place — see
    /// `AnytimeCtFrames.detectRecordLayout`.
    static func isKnownWide(_ family: AnytimeFamily) -> Bool {
        [.ct2_5, .ct3Plus, .ct3Yuwell, .ct3Ultrasonic, .ct4].contains(family)
    }

    /// iOS does not guarantee `peripheral.name` at connect time: it can be the generic
    /// advertisement ("CGM Sensor") even when discovery/`serial` saw the SN## name.
    /// Pick the first candidate that resolves to a known family; fall back to the first
    /// non-blank one. Mirrors JugglucoNG's `resolveHandshakeName`.
    static func resolveHandshakeName(_ candidates: String?...) -> String {
        let trimmed = candidates.map { ($0 ?? "").trimmingCharacters(in: .whitespaces) }
        if let known = trimmed.first(where: { resolve($0).family != .unknown }) {
            return known
        }
        return trimmed.first(where: { !$0.isEmpty }) ?? ""
    }

    /// Only the CT2/CT-14 generation answers the on-demand electrode-current self-test.
    static func supportsSelfTest(_ family: AnytimeFamily) -> Bool { family == .ct2 }

    /// Whether a name is authoritative enough to be remembered for a peripheral.
    ///
    /// A serial-shaped name (`SN87…`) names a real row in the table. A marketing name does not:
    /// "Anytime  4pro" resolves to CT5 only because it happens to start with the CT5 prefix
    /// "Anytime", and caching that is exactly how a CT-4 gets filed as a CT-5 and handed a CT-5
    /// opener. Plan step 6: never fall back to the cached generic name for family resolution.
    static func isAuthoritativeName(_ name: String) -> Bool {
        let upper = name.trimmingCharacters(in: .whitespaces).uppercased()
        guard upper.count >= 4, upper.hasPrefix("SN") else { return false }
        return upper.dropFirst(2).prefix(2).allSatisfy(\.isNumber)
    }
}

/// The family resolved for a transmitter, remembered across connections by its iOS peripheral
/// UUID.
///
/// iOS hands out a cached GAP name that is often worse than what the sensor advertises, and a
/// reconnect may carry no advertisement at all — the CT-4 bench capture shows
/// `advName="nil"`, so every reconnect re-derived the family from the cached name alone. Once a
/// serial-shaped name has resolved to a real family, keeping it means later connections do not
/// have to rediscover it from a name that may be missing.
enum AnytimeResolvedFamilyCache {
    private static func key(_ identifier: UUID) -> String { "anytime_family_\(identifier.uuidString)" }

    static func entry(for identifier: UUID, store: SensorStateStore) -> AnytimeFamilyEntry? {
        guard let prefix = store.string(forKey: key(identifier)) else { return nil }
        return AnytimeFamilyTable.table.first { $0.prefix == prefix }
    }

    /// Only call this for a name `AnytimeFamilyTable.isAuthoritativeName` accepted.
    static func remember(prefix: String, for identifier: UUID, store: SensorStateStore) {
        store.setString(prefix, forKey: key(identifier))
    }

    static func forget(_ identifier: UUID, store: SensorStateStore) {
        store.removeValue(forKey: key(identifier))
    }
}

// ---- CT-14 / CT4 model constants (AnytimeConstants.kt) ----

enum AnytimeAlgo {
    static let mgdlMinTimes10 = 170
    static let mgdlMaxTimes10 = 4000
    static let mmolFloor: Float = 2.2

    /// CT-14 empirical model (Apex/Blueberry reference).
    static let ct14AgingNaPerDay: Float = 0.4
    static let ct14DefaultSlope: Float = 1.667
    static let ct14DefaultIntercept: Float = 3.33

    /// CT4 has no factory QR, so K0 falls back to the MK4 reference value.
    static let ct4DefaultK0: Float = 1.13
}
