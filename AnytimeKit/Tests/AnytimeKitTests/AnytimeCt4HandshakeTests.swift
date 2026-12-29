@testable import AnytimeKit
import XCTest

/// The CT-4 handshake after a healthy check, in the order Juggluco sends it.
///
/// This is the fix for the sensor going silent. A CT-4 will answer `0x22` requests for as long
/// as they keep coming and then stop dead: it only starts pushing on its own once it has been
/// init'd and told to go low power. Driving history straight out of the check response — which
/// this driver used to do — walks to the head of the history and then waits forever on a push
/// that was never asked for.
final class AnytimeCt4HandshakeTests: XCTestCase {
    private typealias Session = AnytimeCt4Session
    private typealias Action = AnytimeCt4Session.Action

    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    /// 2026-09-27 03:04:05 UTC, so the setDate bytes are fixed and checkable.
    private var fixedDate: Date {
        utc.date(from: DateComponents(year: 2026, month: 9, day: 27, hour: 3, minute: 4, second: 5))!
    }

    private func sends(_ actions: [Action]) -> [Data] {
        actions.compactMap { if case let .send(d) = $0 { return d } else { return nil } }
    }

    private func hexes(_ actions: [Action]) -> [String] {
        sends(actions).map { $0.map { String(format: "%02X", $0) }.joined(separator: " ") }
    }

    // MARK: - the order

    /// Exactly three frames, in this order: clock, init, low power. Nothing else may go out
    /// between the check and the first 0x22.
    func testTheThreeHandshakeFramesGoOutInOrder() {
        var s = Session(nextId: 0)
        XCTAssertEqual(hexes(s.checkAccepted(now: fixedDate, calendar: utc)), ["03 7E 09 1B 03 04 05 B1"])
        XCTAssertEqual(hexes(s.initDue()), ["06 55 AA 05"])
        XCTAssertEqual(hexes(s.initAcknowledged()), ["0F 55 AA 0E"])
    }

    /// The clock frame: {0x03, year−1900, month+1, day, hour, minute, second, sum}.
    func testTheClockFrameCarriesTheLocalDate() {
        var s = Session(nextId: 0)
        guard case let .send(d) = s.checkAccepted(now: fixedDate, calendar: utc).first else {
            return XCTFail("expected the clock frame")
        }
        let b = [UInt8](d)
        XCTAssertEqual(b.count, 8)
        XCTAssertEqual(b[0], 0x03)
        XCTAssertEqual(b[1], 126, "2026 − 1900")
        XCTAssertEqual(b[2], 9, "September")
        XCTAssertEqual(b[3], 27)
        XCTAssertEqual(b[4], 3)
        XCTAssertEqual(b[5], 4)
        XCTAssertEqual(b[6], 5)
        XCTAssertEqual(b[7], AnytimeCtFrames.sum(b, from: 0, to: 6))
    }

    /// No history may be requested before the sensor has been init'd and put in low power.
    func testNoBatchIsRequestedBeforeLowPower() {
        var s = Session(nextId: 0)
        _ = s.checkAccepted(now: fixedDate, calendar: utc)
        _ = s.initDue()
        XCTAssertFalse(sends(s.initAcknowledged()).contains { $0.first == 0x22 })
        // The walk only opens once streaming begins, which the driver does after low power.
        XCTAssertEqual(hexes(s.handshakeComplete()), ["22 00 00 0F 31"])
    }

    // MARK: - the init ACK is optional

    /// Some CT-4 transmitters never ACK setDate or init. Juggluco carries on after 650 ms when it
    /// already has a timeline, and waiting is what made it disconnect before the next push.
    func testAnUnacknowledgedInitStillReachesLowPower() {
        var s = Session(nextId: 0)
        _ = s.checkAccepted(now: fixedDate, calendar: utc)
        _ = s.initDue()
        XCTAssertEqual(hexes(s.initAckTimedOut(hasTimeline: true)), ["0F 55 AA 0E"])
    }

    /// With nothing to anchor a timeline on there is no start time to be wrong about, so the
    /// driver waits for the first real push instead of inventing one.
    func testWithoutATimelineTheMissingAckIsNotPushedPast() {
        var s = Session(nextId: 0)
        _ = s.checkAccepted(now: fixedDate, calendar: utc)
        XCTAssertEqual(s.initAckTimedOut(hasTimeline: false), [])
    }

    func testTheAckIsOnlyConsumedOnce() {
        var s = Session(nextId: 0)
        _ = s.checkAccepted(now: fixedDate, calendar: utc)
        _ = s.initDue()
        XCTAssertEqual(hexes(s.initAcknowledged()), ["0F 55 AA 0E"])
        XCTAssertEqual(s.initAcknowledged(), [], "a repeated 0x06 must not repeat low power")
        XCTAssertEqual(s.initAckTimedOut(hasTimeline: true), [])
    }

    /// A stray 0x06 that arrives outside the handshake is ignored rather than sending low power
    /// into a link that never asked for it.
    func testAnInitAckBeforeTheCheckIsIgnored() {
        var s = Session(nextId: 0)
        XCTAssertEqual(s.initAcknowledged(), [])
    }

    func testTheSessionTracksWhetherItIsWaitingForTheAck() {
        var s = Session(nextId: 0)
        XCTAssertFalse(s.awaitingInitAck)
        _ = s.checkAccepted(now: fixedDate, calendar: utc)
        XCTAssertTrue(s.awaitingInitAck)
        _ = s.initAcknowledged()
        XCTAssertFalse(s.awaitingInitAck)
    }

    // MARK: - the gaps

    /// 250 ms between clock and init, 650 ms of grace for the ACK, 750 ms before history, and
    /// the two backstops at 3 and 4 times the 3-minute reading interval.
    func testTheGapsMatchJuggluco() {
        XCTAssertEqual(Session.initDelay, 0.25)
        XCTAssertEqual(Session.initAckGrace, 0.65)
        XCTAssertEqual(Session.backfillDelay, 0.75)
        XCTAssertEqual(Session.pullFallbackDelay, 9 * 60)
        XCTAssertEqual(Session.noDataDelay, 12 * 60)
    }

    /// The backstops are the fallback, not the primary path: both are comfortably longer than the
    /// 3-minute push cadence they exist to cover.
    func testTheBackstopsOutlastThePushCadence() {
        XCTAssertGreaterThan(Session.pullFallbackDelay, 3 * 60)
        XCTAssertGreaterThan(Session.noDataDelay, Session.pullFallbackDelay)
    }
}
