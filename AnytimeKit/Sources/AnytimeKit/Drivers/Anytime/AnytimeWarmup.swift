import Foundation

/// Warm-up measured in sensor records rather than wall-clock time, so it is right even
/// before the timeline has been anchored to a real date.
///
/// The sensor's record index runs from 0 at the sensor's own start and climbs for its whole
/// life, so "the first N records" is the sensor warming up — which is only true while the
/// index itself is still small. A sensor that has been running for days reports a high index,
/// and every one of its records, oldest and newest alike, is long past warm-up; keying on the
/// absolute index would have called that sensor's newest live reading warm-up and dropped it.
struct AnytimeWarmup: Equatable {
    let minutes: Int
    let recordIntervalMs: Int64

    private var horizonRecords: Int {
        Int((Int64(minutes) * 60000) / max(recordIntervalMs, 1))
    }

    /// How many records the sensor emits during warm-up.
    var warmupRecords: Int { horizonRecords }

    /// True while the newest record the sensor has is still inside its warm-up. `headId` is
    /// the sensor's current record index; once it passes the horizon the sensor is warm, no
    /// matter how many old records a backfill walks through.
    func isWarmingUp(headId: Int) -> Bool {
        headId >= 0 && headId < horizonRecords
    }

    /// A record is unreliable only when it is inside the sensor's warm-up — i.e. while the
    /// whole sensor is still young. Old backfilled records on a warm sensor are not warm-up.
    func suppresses(glucoseId: Int, headId: Int) -> Bool {
        isWarmingUp(headId: headId) && glucoseId < horizonRecords
    }

    func remainingMinutes(glucoseId: Int, headId: Int) -> Int {
        guard isWarmingUp(headId: headId) else { return 0 }
        let remainingRecords = horizonRecords - glucoseId
        guard remainingRecords > 0 else { return 0 }
        return Int((Int64(remainingRecords) * recordIntervalMs + 59999) / 60000)
    }
}
