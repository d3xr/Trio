// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import XCTest
@testable import XDripDrivers

/// Exercise discovery and the read policy without instantiating a BLE central.
final class AidexSessionGATTTests: XCTestCase {
    private let start = Data([0xEA, 0x07, 3, 1, 9, 0, 0, 0, 0])
    private let zero = Data(repeating: 0, count: 9)
    private let now: Int64 = 1_800_000_000_000

    func testDelayedRadioReadinessConsumesChosenIdentifierOnlyOnce() {
        let id = UUID()
        var pending = AidexPendingConnection(identifier: id)
        // Fifteen 200 ms intervals exceed the old two-second retry budget.
        for _ in 0..<15 { XCTAssertNil(pending.take(powered: false)) }
        XCTAssertEqual(pending.take(powered: true), id)
        XCTAssertNil(pending.take(powered: true))
    }

    func testSessionCharacteristicsAreDiscoveredOnCGMOnly() {
        XCTAssertEqual(AidexSessionGATT.cgm, [AidexUUID.charF003, AidexUUID.charF002, AidexUUID.charF001,
                                             AidexUUID.charSessionStart, AidexUUID.charSessionRun])
        XCTAssertEqual(AidexSessionGATT.deviceInformation,
                       [AidexUUID.charModelNumber, AidexUUID.charSoftwareRev, AidexUUID.charManufacturer])
    }

    func testReadableStartRequiresNoLegacyResponse() throws {
        var route = AidexSessionGATT()
        XCTAssertNil(route.request)
        XCTAssertEqual(route.afterKeyExchange(readableStart: true), .readStart)
        XCTAssertNil(route.afterStartupInfo())
        let time = try XCTUnwrap(AidexSessionGATT.decode(start, resetPending: false, nowMs: now))
        XCTAssertEqual(time.year, 2026)
        XCTAssertEqual(time.day, 1)
        XCTAssertEqual(route.request, .readStart)
    }

    func testGX01SRequestsLegacyTimeOnlyAfterStartupInfo() {
        var route = AidexSessionGATT()
        XCTAssertNil(route.afterKeyExchange(readableStart: false))
        XCTAssertNil(route.request)
        XCTAssertEqual(route.afterStartupInfo(), .legacy)
        XCTAssertNil(route.afterStartupInfo())
        XCTAssertEqual(route.request, .legacy)
    }

    func testFailedReadFallsBackOnceAndCannotStartAnUnusedSensor() {
        XCTAssertNil(AidexSessionGATT.decode(nil, resetPending: false, nowMs: now))
        XCTAssertNil(AidexSessionGATT.decode(start.prefix(6), resetPending: false, nowMs: now))
        XCTAssertNil(AidexSessionGATT.decode(zero, resetPending: false, nowMs: now))
        XCTAssertNil(AidexSessionGATT.decode(start, resetPending: false, nowMs: 1))
        var unknownZone = start
        unknownZone[7] = 0x80
        XCTAssertNil(AidexSessionGATT.decode(unknownZone, resetPending: false, nowMs: now))
        var incompleteReset = zero
        incompleteReset[8] = 0xff
        XCTAssertNil(AidexSessionGATT.decode(incompleteReset, resetPending: true, nowMs: now))
        for infoFirst in [true, false] {
            var route = AidexSessionGATT()
            XCTAssertEqual(route.afterKeyExchange(readableStart: true), .readStart)
            if infoFirst { XCTAssertNil(route.afterStartupInfo()) }
            XCTAssertEqual(route.readFailed(), .legacy)
            XCTAssertNil(route.readFailed())
            XCTAssertNil(route.afterStartupInfo())
            XCTAssertEqual(route.request, .legacy)
        }
    }

    func testRestoredResetWithZeroStartAllowsOneExplicitResumeOnly() throws {
        let time = try XCTUnwrap(AidexSessionGATT.decode(zero, resetPending: true, nowMs: now))
        XCTAssertTrue(time.isAllZeros)
        let boundary = AidexResetBoundary(previousStartMs: 0, requestedAtMs: now)
        var reset = AidexPendingReset(boundary)
        reset.observe(time, nowMs: now, generation: 1)
        XCTAssertTrue(reset.canResume(generation: 1))
        XCTAssertFalse(reset.canResume(generation: 2))
        reset.markSubmitted()
        reset.observe(time, nowMs: now, generation: 1)
        XCTAssertFalse(reset.canResume(generation: 1))
        XCTAssertNil(time.toEpochMs())
    }
}
