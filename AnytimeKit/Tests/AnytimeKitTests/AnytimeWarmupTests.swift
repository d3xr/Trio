@testable import AnytimeKit
import XCTest

final class AnytimeWarmupTests: XCTestCase {
    private func entry(_ name: String) -> AnytimeFamilyEntry { AnytimeFamilyTable.resolve(name) }

    func testCt2WarmupIsSixtyMinutesExceptSn06AndSn12() {
        XCTAssertEqual(entry("SN08X0001").warmupMinutes, 60)
        XCTAssertEqual(entry("SN04X0001").warmupMinutes, 60)
        XCTAssertEqual(entry("SN06X0001").warmupMinutes, 180)
        XCTAssertEqual(entry("SN12X0001").warmupMinutes, 180)
    }

    func testCt5WarmupIsFortyMinutes() {
        let ct5 = AnytimeFamilyTable.table.first { $0.family == .ct5 }
        XCTAssertEqual(ct5?.warmupMinutes, 40)
    }

    func testOtherFamiliesAndUnknownDefaultToSixtyMinutes() {
        XCTAssertEqual(entry("SN16X0001").warmupMinutes, 60)
        XCTAssertEqual(AnytimeFamilyTable.unknown.warmupMinutes, 60)
    }

    func testRecordsBeforeTheWarmupHorizonAreSuppressed() {
        let warmup = AnytimeWarmup(minutes: 60, recordIntervalMs: 3 * 60000)
        // A young sensor (head still inside the horizon): its first records are warm-up.
        XCTAssertTrue(warmup.suppresses(glucoseId: 0, headId: 5))
        XCTAssertTrue(warmup.suppresses(glucoseId: 19, headId: 19))
        XCTAssertFalse(warmup.suppresses(glucoseId: 20, headId: 20))
    }

    /// A sensor that has been running for days is warm even though a backfill walks its old
    /// low-id records. Keying on the absolute id dropped the newest live reading of exactly
    /// such a sensor (2026-09-28 bench: head 5686, walk restarted from id 0).
    func testAWarmSensorSuppressesNothing() {
        let warmup = AnytimeWarmup(minutes: 60, recordIntervalMs: 3 * 60000)
        XCTAssertFalse(warmup.suppresses(glucoseId: 0, headId: 5686))
        XCTAssertFalse(warmup.suppresses(glucoseId: 19, headId: 5686))
        XCTAssertFalse(warmup.isWarmingUp(headId: 5686))
        XCTAssertTrue(warmup.isWarmingUp(headId: 5))
    }

    func testRemainingMinutesCountsDownFromTheRecordAge() {
        let warmup = AnytimeWarmup(minutes: 60, recordIntervalMs: 3 * 60000)
        XCTAssertEqual(warmup.remainingMinutes(glucoseId: 5, headId: 10), 45)
        XCTAssertEqual(warmup.remainingMinutes(glucoseId: 20, headId: 20), 0)
        XCTAssertEqual(warmup.remainingMinutes(glucoseId: 5, headId: 5686), 0)
    }

    /// Before the sensor has said anything the head is unknown. A reading must not be hidden
    /// behind a warm-up the driver cannot confirm (a fresh pairing on a running CT-2 starts the
    /// cursor at 0, which is exactly the case that used to be mistaken for a new sensor).
    func testAnUnknownHeadSuppressesNothing() {
        let warmup = AnytimeWarmup(minutes: 60, recordIntervalMs: 3 * 60000)
        XCTAssertFalse(warmup.isWarmingUp(headId: -1))
        XCTAssertFalse(warmup.suppresses(glucoseId: 0, headId: -1))
    }

    // MARK: - Manager

    private func anytimeManager(serial: String = "SN08X0001") throws -> AnytimeCGMManager {
        try XCTUnwrap(AnytimeCGMManager(rawState: SensorCGMManagerState(sensorSerial: serial).rawValue))
    }

    func testManagerWarmupFollowsTheSensorFamily() throws {
        XCTAssertEqual(try anytimeManager(serial: "SN08X0001").warmupMinutes, 60)
        XCTAssertEqual(try anytimeManager(serial: "SN06X0001").warmupMinutes, 180)
    }

    func testAVerifiedStartDateReplacesTheProvisionalOne() throws {
        let manager = try anytimeManager()
        let paired = Date()
        let realStart = paired.addingTimeInterval(-5 * 86400)

        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime, startDate: paired, startDateVerified: false
        ))
        XCTAssertEqual(manager.state.sensorStartDate, paired)

        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime, startDate: realStart, startDateVerified: true
        ))
        XCTAssertEqual(manager.state.sensorStartDate, realStart)
    }

    func testAnUnverifiedStartDateNeverOverwritesAKnownOne() throws {
        let manager = try anytimeManager()
        let realStart = Date().addingTimeInterval(-5 * 86400)
        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime, startDate: realStart, startDateVerified: true
        ))
        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime, startDate: Date(), startDateVerified: false
        ))
        XCTAssertEqual(manager.state.sensorStartDate, realStart)
    }

    func testSnapshotReportsWarmingUpWithAnEndDate() throws {
        let manager = try anytimeManager()
        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime,
            startDate: Date().addingTimeInterval(-20 * 60), startDateVerified: true
        ))
        let info = try XCTUnwrap(manager.snapshot().sensorInfo)
        XCTAssertEqual(info.status, .warmingUp)
        XCTAssertNotNil(manager.warmupEndDate)
    }

    func testSnapshotIsActiveOncePastWarmup() throws {
        let manager = try anytimeManager()
        manager.driver.onSensorInfo?(SensorInfo(
            serial: "SN08X0001", type: .anytime,
            startDate: Date().addingTimeInterval(-90 * 60), startDateVerified: true
        ))
        XCTAssertEqual(manager.snapshot().sensorInfo?.status, .active)
        XCTAssertNil(manager.warmupEndDate)
    }
}
