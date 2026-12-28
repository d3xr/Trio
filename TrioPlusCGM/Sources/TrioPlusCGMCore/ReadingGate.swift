// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: last check between a driver and Trio. Drivers already apply their
// own sensor-specific checks; this gate enforces the host contract: mg/dL only,
// plausible values, sane timestamps, no duplicates, nothing before the last
// delivered reading, nothing while the session is not active, and it reports gaps.
import Foundation

public struct DriverReading: Equatable, Sendable {
    public let date: Date
    /// Glucose in mg/dL. Drivers convert from mmol/L with 18.0 (as JugglucoNG/xDrip+).
    public let mgdl: Double
    /// True when the reading comes from sensor history (backfill) rather than the live stream.
    public let isHistorical: Bool

    public init(date: Date, mgdl: Double, isHistorical: Bool) {
        self.date = date
        self.mgdl = mgdl
        self.isHistorical = isHistorical
    }
}

public enum ReadingRejection: String, Equatable, Sendable {
    case notFinite
    case outOfRange
    case futureTimestamp
    case tooOld
    case notAfterLastDelivered
    case duplicate
    case sessionNotActive
}

public struct AcceptedReading: Equatable, Sendable {
    public let date: Date
    /// Integer mg/dL, rounded half away from zero, as Trio stores glucose.
    public let mgdl: Int
    public let isHistorical: Bool
    /// mg/dL per minute against the previous accepted reading within 15 minutes.
    public let ratePerMinute: Double?
}

public struct ReadingGap: Equatable, Sendable {
    public let from: Date
    public let to: Date
    public var duration: TimeInterval { to.timeIntervalSince(from) }
}

public struct GateResult: Equatable, Sendable {
    public var accepted: [AcceptedReading] = []
    public var rejected: [(DriverReading, ReadingRejection)] = []
    public var gaps: [ReadingGap] = []

    public static func == (lhs: GateResult, rhs: GateResult) -> Bool {
        lhs.accepted == rhs.accepted && lhs.gaps == rhs.gaps &&
            lhs.rejected.map(\.0) == rhs.rejected.map(\.0) && lhs.rejected.map(\.1) == rhs.rejected.map(\.1)
    }
}

public struct ReadingGate: Sendable {
    public struct Configuration: Sendable {
        /// Sensors report 40…400 mg/dL; values outside 20…600 are transport or decoding errors.
        public var minimumMgdl: Double = 20
        public var maximumMgdl: Double = 600
        public var maximumFutureSkew: TimeInterval = 5 * 60
        /// Trio keeps 24 h; older history is not useful for a new source.
        public var maximumAge: TimeInterval = 24 * 3600
        /// Two readings closer than this are the same measurement.
        public var duplicateWindow: TimeInterval = 30
        /// Gaps longer than this are reported as missed readings.
        public var gapThreshold: TimeInterval = 11 * 60
        public init() {}
    }

    public var configuration: Configuration
    /// Last reading handed to Trio; persisted by the manager.
    public private(set) var lastDeliveredDate: Date?

    public init(configuration: Configuration = .init(), lastDeliveredDate: Date? = nil) {
        self.configuration = configuration
        self.lastDeliveredDate = lastDeliveredDate
    }

    /// - Parameters:
    ///   - lifecycle: function giving the session lifecycle at a reading's timestamp;
    ///     readings are accepted only while the session is `.active`.
    public mutating func evaluate(_ batch: [DriverReading], now: Date,
                                  lifecycle: (Date) -> SensorLifecycle) -> GateResult
    {
        var result = GateResult()
        var previous: (date: Date, mgdl: Double)?
        if let last = lastDeliveredDate { previous = (last, .nan) }
        var acceptedDates: [Date] = []

        for reading in batch.sorted(by: { $0.date < $1.date }) {
            let rejection: ReadingRejection?
            if !reading.mgdl.isFinite || !reading.date.timeIntervalSince1970.isFinite {
                rejection = .notFinite
            } else if reading.mgdl < configuration.minimumMgdl || reading.mgdl > configuration.maximumMgdl {
                rejection = .outOfRange
            } else if reading.date.timeIntervalSince(now) > configuration.maximumFutureSkew {
                rejection = .futureTimestamp
            } else if now.timeIntervalSince(reading.date) > configuration.maximumAge {
                rejection = .tooOld
            } else if acceptedDates.contains(where: { abs($0.timeIntervalSince(reading.date)) < configuration.duplicateWindow }) {
                rejection = .duplicate
            } else if let last = lastDeliveredDate, reading.date.timeIntervalSince(last) < configuration.duplicateWindow {
                rejection = reading.date.timeIntervalSince(last) > -configuration.duplicateWindow ? .duplicate : .notAfterLastDelivered
            } else if !lifecycle(reading.date).allowsGlucose {
                rejection = .sessionNotActive
            } else {
                rejection = nil
            }

            if let rejection {
                result.rejected.append((reading, rejection))
                continue
            }

            if let previous, reading.date.timeIntervalSince(previous.date) > configuration.gapThreshold {
                result.gaps.append(ReadingGap(from: previous.date, to: reading.date))
            }
            var rate: Double?
            if let previous, previous.mgdl.isFinite {
                let minutes = reading.date.timeIntervalSince(previous.date) / 60
                if minutes > 0, minutes <= 15 { rate = (reading.mgdl - previous.mgdl) / minutes }
            }
            result.accepted.append(AcceptedReading(
                date: reading.date,
                mgdl: Int(reading.mgdl.rounded(.toNearestOrAwayFromZero)),
                isHistorical: reading.isHistorical,
                ratePerMinute: rate
            ))
            acceptedDates.append(reading.date)
            previous = (reading.date, reading.mgdl)
        }
        if let newest = acceptedDates.max() { lastDeliveredDate = newest }
        return result
    }

    /// When Trio already holds newer glucose (e.g. after a source switch) never deliver older values.
    public mutating func adoptHostLastGlucose(_ date: Date?) {
        guard let date else { return }
        if lastDeliveredDate.map({ date > $0 }) ?? true { lastDeliveredDate = date }
    }

    /// The newest data is stale when nothing arrived for `threshold` (default 15 min, 3 missed 5-min readings).
    public static func isStale(lastReadingAt: Date?, now: Date, threshold: TimeInterval = 15 * 60) -> Bool {
        guard let lastReadingAt else { return true }
        return now.timeIntervalSince(lastReadingAt) > threshold
    }
}

/// Trend arrow from the rate of change, using the Dexcom/LoopKit thresholds (mg/dL per minute).
public enum GlucoseTrendDirection: String, Sendable {
    case doubleUp, singleUp, fortyFiveUp, flat, fortyFiveDown, singleDown, doubleDown

    public init?(ratePerMinute: Double?) {
        guard let rate = ratePerMinute, rate.isFinite else { return nil }
        switch rate {
        case 3...: self = .doubleUp
        case 2 ..< 3: self = .singleUp
        case 1 ..< 2: self = .fortyFiveUp
        case -1 ..< 1: self = .flat
        case -2 ..< -1: self = .fortyFiveDown
        case -3 ..< -2: self = .singleDown
        default: self = .doubleDown
        }
    }
}
