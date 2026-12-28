// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import XCTest
@testable import XDripDrivers

/// Exercise the reset decision without creating a CoreBluetooth central.
final class AidexPendingResetTests: XCTestCase {
    private func start(day: UInt8) throws -> LocalStartTime {
        try XCTUnwrap(AidexParser.parseLocalStartTimePayload(Data([0xEA, 0x07, 3, day, 9, 0, 0, 0, 0])))
    }

    func testRestorationNeedsTheActualPreviousStartOnThisConnection() throws {
        let previous = try start(day: 1)
        let oldMs = try XCTUnwrap(previous.toEpochMs())
        let now = oldMs + 14 * 86_400_000
        let boundary = AidexResetBoundary(previousStartMs: oldMs, requestedAtMs: now)
        let connection = CGMDeliveryGate()
        var reset = AidexPendingReset(boundary)
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        reset.observe(try start(day: 2), nowMs: now, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()), "A different stale session is not evidence")
        reset.observe(previous, nowMs: now, generation: connection.token())
        XCTAssertTrue(reset.canResume(generation: connection.token()))
        XCTAssertFalse(boundary.accepts(oldMs, nowMs: now))

        connection.invalidate()
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        reset.observe(previous, nowMs: now, generation: connection.token())
        XCTAssertTrue(reset.canResume(generation: connection.token()))
        let fresh = try start(day: 15)
        reset.observe(fresh, nowMs: now, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        XCTAssertTrue(boundary.accepts(try XCTUnwrap(fresh.toEpochMs()), nowMs: now))
    }

    func testZeroStartOffersExplicitResumeOnlyOnceAndNeverConfirmsAStart() throws {
        let zero = try XCTUnwrap(AidexParser.parseLocalStartTimePayload(Data(repeating: 0, count: 9)))
        let now: Int64 = 1_800_000_000_000
        let boundary = AidexResetBoundary(previousStartMs: 0, requestedAtMs: now)
        var reset = AidexPendingReset(boundary)
        let connection = CGMDeliveryGate()
        reset.observe(try start(day: 1), nowMs: now, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        reset.observe(zero, nowMs: now, generation: connection.token())
        XCTAssertTrue(reset.canResume(generation: connection.token()))
        XCTAssertFalse(boundary.accepts(0, nowMs: now))
        reset.markSubmitted()
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        reset.observe(zero, nowMs: now, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        connection.invalidate()
        reset.observe(zero, nowMs: now + 60_000, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
    }

    func testFutureRequestAndReleasedTransportCannotOfferAResume() throws {
        let previous = try start(day: 1)
        let oldMs = try XCTUnwrap(previous.toEpochMs())
        let now = oldMs + 86_400_000
        var reset = AidexPendingReset(AidexResetBoundary(previousStartMs: oldMs, requestedAtMs: now))
        let connection = CGMDeliveryGate()
        reset.observe(previous, nowMs: now - 1, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
        connection.release()
        reset.observe(previous, nowMs: now, generation: connection.token())
        XCTAssertFalse(reset.canResume(generation: connection.token()))
    }
}
