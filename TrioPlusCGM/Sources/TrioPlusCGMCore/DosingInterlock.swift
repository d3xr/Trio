// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: keeps glucose from not-yet-verified sources away from automatic
// insulin delivery. It does not change any dosing calculation: Trio still
// computes and stores its determination; only enactment (temp basal / SMB) is
// skipped, exactly as if automation were switched off for that cycle.
import Foundation

public enum TrioPlusDosingInterlock {
    /// Plugin identifiers of Trio++ sources. Kept here so Trio's APSManager needs no
    /// knowledge of individual drivers.
    public static let unverifiedSourceIdentifiers: Set<String> = [
        "TrioPlusOttaiCGM", "TrioPlusGS1CGM", "TrioPlusAidexCGM"
    ]

    /// No Trio++ source has passed independent verification. Changing this requires
    /// a reviewed code change and a hardware validation record.
    public static let independentlyVerifiedSources: Set<String> = []

    /// Readings from an unverified source still influence oref through glucose deltas
    /// and averages for this long after the source was switched away.
    public static let carryOver: TimeInterval = 60 * 60

    public enum Decision: Equatable, Sendable {
        case allowed
        case blocked(reason: String)
    }

    /// - Parameters:
    ///   - activeCGMIdentifier: plugin identifier of the current CGM manager (nil for non-plugin sources).
    ///   - lastUnverifiedReading: newest glucose date that an unverified source delivered to Trio.
    public static func decision(activeCGMIdentifier: String?, lastUnverifiedReading: Date?, now: Date) -> Decision {
        if let id = activeCGMIdentifier, unverifiedSourceIdentifiers.contains(id), !independentlyVerifiedSources.contains(id) {
            return .blocked(reason: "Trio++ CGM source \(id) is not verified for automatic delivery")
        }
        if let last = lastUnverifiedReading, now.timeIntervalSince(last) < carryOver, last.timeIntervalSince(now) < 5 * 60 {
            return .blocked(reason: "Glucose from an unverified Trio++ CGM source is less than 60 minutes old")
        }
        return .allowed
    }

    // MARK: - shared record of the newest unverified reading

    public static let lastUnverifiedReadingKey = "TrioPlusCGM.lastUnverifiedReadingDate"

    public static func recordDelivered(_ date: Date, sourceIdentifier: String, defaults: UserDefaults = .standard) {
        guard unverifiedSourceIdentifiers.contains(sourceIdentifier), !independentlyVerifiedSources.contains(sourceIdentifier) else { return }
        let previous = defaults.object(forKey: lastUnverifiedReadingKey) as? Date
        if previous.map({ date > $0 }) ?? true { defaults.set(date, forKey: lastUnverifiedReadingKey) }
    }

    public static func lastUnverifiedReading(defaults: UserDefaults = .standard) -> Date? {
        defaults.object(forKey: lastUnverifiedReadingKey) as? Date
    }
}

/// Feature switch for the experimental sources. Off by default; when off, the
/// sources are not offered in the CGM picker. An already configured source keeps
/// working so a user is never silently disconnected.
public enum TrioPlusCGMFeature {
    public static let enabledKey = "TrioPlusCGM.experimentalSourcesEnabled"
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool { defaults.bool(forKey: enabledKey) }
    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) { defaults.set(enabled, forKey: enabledKey) }
}
