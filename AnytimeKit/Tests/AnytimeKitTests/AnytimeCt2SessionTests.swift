@testable import AnytimeKit
import XCTest

/// Replays frames recorded from the official Poctech app talking to a CT-14 sensor (its
/// serial is replaced with a placeholder; the frames themselves are the capture)
/// (iglucco-libre2-dev/docs/ble-captures/poctech_ct14_trio_20260926.pklg, FFF1 write 0x0025 / FFF2 notify 0x0028).
final class AnytimeCt2SessionTests: XCTestCase {
    private typealias Action = AnytimeCt2Session.Action

    private let sensorName = "SN08TEST01"

    private func hex(_ s: String) -> [UInt8] {
        stride(from: 0, to: s.count, by: 2).map {
            let start = s.index(s.startIndex, offsetBy: $0)
            return UInt8(s[start ..< s.index(start, offsetBy: 2)], radix: 16)!
        }
    }

    private func sent(_ s: String) -> Action { .send(Data(hex(s))) }

    /// 2026-09-26 15:56:42, the clock the first-bind T frame in the capture carried.
    private var bindTime: (date: Date, calendar: Calendar) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = calendar.date(from: DateComponents(year: 2026, month: 9, day: 26, hour: 15, minute: 56, second: 42))!
        return (date, calendar)
    }

    private func receive(_ session: inout AnytimeCt2Session, _ frame: String) -> [Action] {
        session.receive(hex(frame), now: bindTime.date, calendar: bindTime.calendar)
    }

    private func record(_ frame: String) -> AnytimeRawRecord {
        AnytimeCtFrames.parseCt2GlucoseRecord(hex(frame))!.record
    }

    // MARK: first bind: H, C, T, S, then wait for the push

    func testFirstBindFollowsPoctechOrderAndDoesNotPullBeforeThePush() {
        var s = AnytimeCt2Session(isBound: false, nextId: 0)

        XCTAssertEqual(s.begin(deviceName: sensorName), [sent("48534e3038544553543031f2")])
        XCTAssertEqual(receive(&s, "4855aa47"), [sent("4355aa42")])
        XCTAssertEqual(receive(&s, "4300a1000b1c646f"), [sent("5407ea091a0f382ad9")])
        XCTAssertEqual(receive(&s, "5455aa53"), [sent("5355aa52")])
        XCTAssertEqual(receive(&s, "5355aa52"), [.markBound, .ready])
        XCTAssertTrue(s.isBound)
        XCTAssertEqual(s.step, .holding)
    }

    func testPushIsAcknowledgedByPullingItThenPullsTheNextIdThenLowPower() {
        var s = AnytimeCt2Session(isBound: true, nextId: 0)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a10009f")
        _ = receive(&s, "47ffff1a091a0f38f342f34200ff32")

        let push = "4400001a091a0f3b006a000b1c64c0"
        XCTAssertEqual(receive(&s, push), [.emit(record(push)), sent("55000055")])

        // The pull response repeats the record we already have: no second emit, next id.
        XCTAssertEqual(receive(&s, "4700001a091a0f3b006a000b1cff5e"), [sent("55000156")])

        // 47 ff ff = nothing newer. Poctech then sends W.
        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])
        XCTAssertEqual(s.step, .holding)

        XCTAssertEqual(receive(&s, "5755aa56"), [])
    }

    // MARK: reconnect: H, R, pull next, W

    func testReconnectUsesRestoreInsteadOfCheckSetDateInit() {
        var s = AnytimeCt2Session(isBound: true, nextId: 1)

        XCTAssertEqual(s.begin(deviceName: sensorName), [sent("48534e3038544553543031f2")])
        XCTAssertEqual(receive(&s, "4855aa47"), [sent("5255aa51")])
        XCTAssertEqual(receive(&s, "521a091a10009f"), [.ready, sent("55000156")])
        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])
    }

    func testReconnectPullsFromTheStoredNextId() {
        var s = AnytimeCt2Session(isBound: true, nextId: 2)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        XCTAssertEqual(receive(&s, "521a091a1004a3"), [.ready, sent("55000257")])
    }

    // MARK: push on a held link (ids 2 and 3 from the 696 s..1197 s connection)

    func testPushOnHeldLinkRepeatsTheCycle() {
        var s = AnytimeCt2Session(isBound: true, nextId: 2)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a1004a3")
        _ = receive(&s, "47ffff1a091a0f38f342f34200ff32")

        let push2 = "4400021a091a10050067000a9b6408"
        XCTAssertEqual(receive(&s, push2), [.emit(record(push2)), sent("55000257")])
        XCTAssertEqual(receive(&s, "4700021a091a10050067000a9bffa6"), [sent("55000358")])
        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])

        let push3 = "4400031a091a1008005e000b9b6404"
        XCTAssertEqual(receive(&s, push3), [.emit(record(push3)), sent("55000358")])
    }

    func testHistoricalRecordWeHaveNotSeenIsEmittedAndTheChainContinues() {
        var s = AnytimeCt2Session(isBound: true, nextId: 2)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a1004a3")

        let missed = "4700021a091a10050067000a9bffa6"
        XCTAssertEqual(receive(&s, missed), [.emit(record(missed)), sent("55000358")])
        XCTAssertEqual(s.nextId, 3)
    }

    // MARK: gaps: a push while ids are missing (Poctech answered push 30 with U(5))

    private func frame(opcode: UInt8, id: Int, iwTimes10: Int = 80) -> String {
        var bytes: [UInt8] = [
            opcode,
            UInt8(id >> 8),
            UInt8(id & 0xFF),
            0x1A,
            0x09,
            0x1A,
            0x11,
            0x00,
            UInt8(iwTimes10 >> 8),
            UInt8(iwTimes10 & 0xFF),
            0x00,
            0x0B,
            0x1C,
            0x64,
            0x00
        ]
        bytes[14] = AnytimeCtFrames.sum(bytes, from: 0, to: 13)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func syncedSession(nextId: Int) -> AnytimeCt2Session {
        var s = AnytimeCt2Session(isBound: true, nextId: nextId)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a10009f")
        _ = receive(&s, "47ffff1a091a0f38f342f34200ff32")
        return s
    }

    func testPushWhileBehindPullsTheFirstMissingIdNotThePushedOne() {
        var s = syncedSession(nextId: 5)
        let push = frame(opcode: 0x44, id: 30)

        XCTAssertEqual(receive(&s, push), [.emit(record(push)), sent("5500055a")])
        XCTAssertEqual(s.nextId, 5, "a push must not move the pull cursor")
    }

    func testMissedRecordsAreBackfilledInOrderAndNothingIsDeliveredTwice() {
        var s = syncedSession(nextId: 5)
        let push = frame(opcode: 0x44, id: 8)
        let r5 = frame(opcode: 0x47, id: 5), r6 = frame(opcode: 0x47, id: 6)
        let r7 = frame(opcode: 0x47, id: 7), r8 = frame(opcode: 0x47, id: 8)

        var delivered: [Int] = []
        for f in [push, r5, r6, r7, r8] {
            delivered += receive(&s, f).compactMap {
                if case let .emit(record) = $0 { return record.glucoseId }
                return nil
            }
        }

        XCTAssertEqual(delivered, [8, 5, 6, 7], "each id exactly once; 8 arrived first as the push")
        XCTAssertEqual(s.nextId, 9)
        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])
    }

    func testAnUnavailableGapIsGivenUpOnceTheSensorShowedSomethingNewer() {
        var s = syncedSession(nextId: 5)
        _ = receive(&s, frame(opcode: 0x44, id: 30))

        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])
        XCTAssertEqual(s.nextId, 31)

        // The next push is now in step, so it is answered with its own id again.
        let next = frame(opcode: 0x44, id: 31)
        XCTAssertEqual(receive(&s, next), [.emit(record(next)), sent("55001f74")])
    }

    func testNoPushMeansNothingToGiveUpOn() {
        var s = syncedSession(nextId: 5)
        XCTAssertEqual(s.nextId, 5)
    }

    // MARK: duplicated and late notifications (17:52 device log)

    func testACopyOfAPullResponseDoesNotTriggerAnotherRequest() {
        var s = syncedSession(nextId: 2)
        let push = frame(opcode: 0x44, id: 2)
        _ = receive(&s, push)
        let response = frame(opcode: 0x47, id: 2)

        XCTAssertEqual(receive(&s, response), [sent("55000358")])
        XCTAssertEqual(receive(&s, response), [], "the repeat must not send U(3) a second time")
        XCTAssertEqual(receive(&s, response), [])
    }

    func testACopyOfEndOfHistoryDoesNotRepeatLowPower() {
        var s = syncedSession(nextId: 2)
        _ = receive(&s, frame(opcode: 0x44, id: 2))
        _ = receive(&s, frame(opcode: 0x47, id: 2))
        let end = "47ffff1a091a0f38f342f34200ff32"

        XCTAssertEqual(receive(&s, end), [.caughtUp, sent("5755aa56")])
        XCTAssertEqual(receive(&s, end), [])
    }

    func testACopyOfAPushWhileAPullIsOutstandingIsNotRequestedAgain() {
        var s = syncedSession(nextId: 5)
        let push = frame(opcode: 0x44, id: 30)

        XCTAssertEqual(receive(&s, push), [.emit(record(push)), sent("5500055a")])
        XCTAssertEqual(receive(&s, push), [])
    }

    func testALateRecordAfterEndOfHistoryIsStillDelivered() {
        var s = AnytimeCt2Session(isBound: true, nextId: 30)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a1134d4")
        XCTAssertEqual(receive(&s, "47ffff1a091a0f38f342f34200ff32"), [.caughtUp, sent("5755aa56")])

        let late = frame(opcode: 0x47, id: 30)
        XCTAssertEqual(receive(&s, late), [.emit(record(late)), sent("55001f74")])
    }

    // MARK: robustness

    func testCorruptedFrameIsIgnored() {
        var s = AnytimeCt2Session(isBound: true, nextId: 0)
        _ = s.begin(deviceName: sensorName)
        XCTAssertEqual(receive(&s, "4855aa48"), [])
        XCTAssertEqual(s.step, .awaitHandshake)
    }

    func testOutOfOrderFramesAreIgnored() {
        var s = AnytimeCt2Session(isBound: false, nextId: 0)
        _ = s.begin(deviceName: sensorName)
        XCTAssertEqual(receive(&s, "5455aa53"), [], "T ack before the handshake must not advance the bind")
        XCTAssertEqual(receive(&s, "5355aa52"), [], "S ack before the handshake must not mark the sensor bound")
        XCTAssertFalse(s.isBound)
    }

    func testBeginResetsTheHandshakeForANewConnection() {
        var s = AnytimeCt2Session(isBound: true, nextId: 1)
        _ = s.begin(deviceName: sensorName)
        _ = receive(&s, "4855aa47")
        _ = receive(&s, "521a091a10009f")
        XCTAssertEqual(s.step, .syncing)

        XCTAssertEqual(s.begin(deviceName: sensorName), [sent("48534e3038544553543031f2")])
        XCTAssertEqual(s.step, .awaitHandshake)
    }

    // MARK: calibration is local for CT2

    func testCt2FingerstickHasNoFrame() {
        XCTAssertNil(AnytimeSensorManager.fingerstickFrame(mgDl: 99, for: AnytimeFamilyTable.resolve(sensorName)))
    }

    func testOtherFamiliesStillHandTheFingerstickToTheTransmitter() {
        let ct4 = AnytimeFamilyTable.resolve("SN87xxxx")
        XCTAssertEqual(
            AnytimeSensorManager.fingerstickFrame(mgDl: 99, for: ct4),
            AnytimeProtocol.buildInputBgMg(mgdl: 99)
        )
    }

    // MARK: frame helpers

    func testRestoreFrameAndReplyMatchCapture() {
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2Restore()), hex("5255aa51"))
        let clock = AnytimeCtFrames.parseCt2RestoreReply(hex("521a091a10009f"))
        XCTAssertEqual(clock?.year, 2026)
        XCTAssertEqual(clock?.month, 9)
        XCTAssertEqual(clock?.day, 26)
        XCTAssertEqual(clock?.hour, 16)
        XCTAssertEqual(clock?.minute, 0)
        XCTAssertNil(AnytimeCtFrames.parseCt2RestoreReply(hex("521a091a10009e")))
    }

    func testCapturedRecordsDecode() {
        let first = AnytimeCtFrames.parseCt2GlucoseRecord(hex("4400001a091a0f3b006a000b1c64c0"))
        XCTAssertEqual(first?.record.glucoseId, 0)
        XCTAssertEqual(first?.record.iwNa ?? 0, 10.6, accuracy: 0.01)
        XCTAssertEqual(first?.isHistorical, false)

        let end = AnytimeCtFrames.parseCt2GlucoseRecord(hex("47ffff1a091a0f38f342f34200ff32"))
        XCTAssertEqual(end?.isEndOfHistory, true, "the capture's real 'no more' frame must pass the checksum")
    }
}
