@testable import AnytimeKit
import XCTest

/// The CT-4 conversation as a state machine, replayed from the JugglucoNG capture
/// (docs/ble-captures/juggluco_ct4_<ble-mac>_20260927.txt).
///
/// The invariant everything else serves: the CT4 model is a stateful filter over ascending
/// ids, so every id must reach it exactly once and in order. The old driver violated that by
/// replaying from id 0 on every connection (the cursor was never persisted), which is why a
/// sensor that had been running 10.4 days never got past id ~27.
final class AnytimeCt4SessionTests: XCTestCase {
    private typealias Action = AnytimeCt4Session.Action
    private typealias Session = AnytimeCt4Session

    private func frame(_ d: Data) -> String {
        d.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    private func hex(_ s: String) -> [UInt8] {
        s.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    /// A batch the sensor would answer with: `22 idLo idHi`, 15 × [ib, iw, T], checksum.
    private func batch(startId: Int, count: Int = 15) -> [UInt8] {
        var b: [UInt8] = [0x22, UInt8(startId & 0xFF), UInt8((startId >> 8) & 0xFF)]
        for i in 0 ..< count {
            let id = startId + i
            b += [0x0A, 0x00, 0x0B, 0x00, 0x46, 0x1E] // ib 2.56, iw 2.56, 30.30 °C
            _ = id
        }
        b.append(AnytimeCtFrames.sum(b, from: 0, to: b.count - 1))
        return b
    }

    /// A batch whose later chunks are the `FF` placeholder the sensor returns past the head.
    private func batchWithPlaceholder(startId: Int, valid: Int, count: Int = 15) -> [UInt8] {
        var b: [UInt8] = [0x22, UInt8(startId & 0xFF), UInt8((startId >> 8) & 0xFF)]
        for i in 0 ..< count {
            if i < valid {
                b += [0x0A, 0x00, 0x0B, 0x00, 0x46, 0x1E]
            } else {
                b += [0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]
            }
        }
        b.append(AnytimeCtFrames.sum(b, from: 0, to: b.count - 1))
        return b
    }

    private func push(id: Int) -> [UInt8] {
        var b: [UInt8] = [
            0x07,
            UInt8(id & 0xFF),
            UInt8((id >> 8) & 0xFF),
            0x00,
            0x5A,
            0x03,
            0x13,
            0x42,
            0x36,
            0x04,
            0x00
        ]
        b.append(AnytimeCtFrames.sum(b, from: 0, to: b.count - 1))
        return b
    }

    private func records(_ actions: [Action]) -> [Int] {
        actions.flatMap { action -> [Int] in
            switch action {
            case let .history(rs): return rs.map(\.glucoseId)
            case let .live(r): return [r.glucoseId]
            default: return []
            }
        }
    }

    // MARK: - handshake

    func testHandshakeAsksForTheCursorFirstWhenTheHeadIsUnknown() {
        var s = Session(nextId: 420)
        s.begin()
        XCTAssertEqual(s.handshakeComplete(), [.ready, .send(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 420, count: 15))])
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 420, count: 15)), "22 A4 01 0F D6")
    }

    /// The cursor must be honoured, not reset: id 420 is where the capture's walk began.
    func testHandshakeResumesFromThePersistedCursor() {
        var s = Session(nextId: 4000)
        s.begin()
        let actions = s.handshakeComplete()
        guard case let .send(d) = actions.last! else { return XCTFail("expected a request") }
        XCTAssertEqual(frame(d), "22 A0 0F 0F E0")
    }

    /// Already holding the newest thing the sensor has: nothing to ask for.
    func testHandshakeWithNothingToBackfillJustAnnouncesReady() {
        var s = Session(nextId: 5010)
        s.begin()
        s.receive(push(id: 5009)) // learns the head
        s.begin() // reconnect
        XCTAssertEqual(s.handshakeComplete(), [.ready, .caughtUp])
    }

    // MARK: - 0x22 walk

    func testABatchIsDeliveredAsHistoryInAscendingOrderAndAdvancesTheCursor() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        let actions = s.receive(AnytimeCt4Capture.batches[0])
        XCTAssertEqual(records(actions), Array(420 ... 434))
        XCTAssertEqual(s.nextId, 435)
        guard case let .history(rs) = actions.first else { return XCTFail("expected history") }
        XCTAssertEqual(rs.count, 15)
    }

    /// The walk is the whole point: a full batch means "ask for the next one", indefinitely.
    func testAFullBatchIsFollowedByTheNextRequest() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        let actions = s.receive(AnytimeCt4Capture.batches[0])
        guard case let .send(d) = actions.last! else { return XCTFail("expected the next request") }
        XCTAssertEqual(frame(d), "22 B3 01 0F E5")
    }

    /// Regression: the old loop incremented past the `FF` placeholder and pulled forever. A
    /// placeholder means the head, and the walk stops there.
    func testAPlaceholderEndsTheBackfillAndNoFurtherRequestIsSent() {
        var s = Session(nextId: 100)
        s.begin()
        _ = s.handshakeComplete()
        let actions = s.receive(batchWithPlaceholder(startId: 100, valid: 4))
        XCTAssertEqual(records(actions), [100, 101, 102, 103])
        XCTAssertTrue(actions.contains(.caughtUp))
        XCTAssertFalse(actions.contains { if case .send = $0 { return true } else { return false } })
        XCTAssertEqual(s.step, .holding)
    }

    func testAnAllPlaceholderBatchEndsTheBackfill() {
        var s = Session(nextId: 100)
        s.begin()
        _ = s.handshakeComplete()
        let actions = s.receive(batchWithPlaceholder(startId: 100, valid: 0))
        XCTAssertTrue(actions.contains(.caughtUp))
        XCTAssertEqual(records(actions), [])
        XCTAssertFalse(actions.contains { if case .send = $0 { return true } else { return false } })
    }

    /// A header with no payload at all: the sensor had nothing to say for that range.
    func testAnEmptyBatchEndsTheBackfill() {
        var s = Session(nextId: 100)
        s.begin()
        _ = s.handshakeComplete()
        let frame: [UInt8] = [0x22, 0x64, 0x00, AnytimeCtFrames.sum([0x22, 0x64, 0x00], from: 0, to: 2)]
        let actions = s.receive(frame)
        XCTAssertTrue(actions.contains(.caughtUp))
    }

    /// Once the cursor passes a known head there is nothing left to fetch, even if the last
    /// batch happened to be full.
    func testTheWalkStopsOnceTheCursorPassesTheHead() {
        var s = Session(nextId: 0)
        s.begin()
        _ = s.handshakeComplete()
        _ = s.receive(push(id: 5)) // head = 5, behind the cursor's batch
        let actions = s.receive(batch(startId: 0, count: 6)) // delivers 0…5
        XCTAssertTrue(actions.contains(.caughtUp))
        XCTAssertFalse(actions.contains { if case .send = $0 { return true } else { return false } })
        XCTAssertEqual(s.nextId, 6)
    }

    // MARK: - duplicates and late frames

    func testARepeatedBatchIsNeitherDeliveredTwiceNorAnsweredTwice() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        _ = s.receive(AnytimeCt4Capture.batches[0])
        let actions = s.receive(AnytimeCt4Capture.batches[0])
        XCTAssertEqual(records(actions), [])
        XCTAssertFalse(actions.contains { if case .send = $0 { return true } else { return false } })
    }

    func testALateBatchBelowTheCursorIsIgnored() {
        var s = Session(nextId: 435)
        s.begin()
        _ = s.handshakeComplete()
        let actions = s.receive(AnytimeCt4Capture.batches[0]) // ids 420…434, all behind
        XCTAssertEqual(records(actions), [])
    }

    func testAPushWeAlreadyHaveOnlyReAnchors() {
        var s = Session(nextId: 5010)
        s.begin()
        _ = s.receive(push(id: 5009))
        XCTAssertEqual(s.nextId, 5010)
        let actions = s.receive(push(id: 5009))
        XCTAssertEqual(records(actions), [])
    }

    // MARK: - live push

    /// The push arrives when we are caught up, so it is the current value straight away.
    func testAPushAtTheCursorIsDeliveredLiveAndAnchors() {
        var s = Session(nextId: 5009)
        s.begin()
        let actions = s.receive(push(id: 5009))
        XCTAssertEqual(records(actions), [5009])
        XCTAssertTrue(actions.contains { if case .anchor = $0 { return true } else { return false } })
        XCTAssertEqual(s.nextId, 5010)
        XCTAssertEqual(s.headId, 5009)
    }

    /// Behind the cursor, the pushed record must not jump the queue — the model would see a
    /// gap. It is fetched through a batch and only shown live if it is still the newest.
    func testAPushBehindTheCursorBackfillsInsteadOfEmitting() {
        var s = Session(nextId: 420)
        s.begin()
        let actions = s.receive(push(id: 5009))
        XCTAssertEqual(records(actions), [], "the pushed record must wait for its turn")
        XCTAssertEqual(s.headId, 5009)
        guard case let .send(d) = actions.last else { return XCTFail("expected a backfill request") }
        XCTAssertEqual(frame(d), "22 A4 01 0F D6")
    }

    /// A batch is already on the wire when the push lands, so no second request goes out —
    /// the answer to the one in flight covers the pushed id too.
    func testAPushBehindTheCursorDoesNotQueueASecondRequestWhileOneIsInFlight() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete() // 22 for 420 is now in flight
        let actions = s.receive(push(id: 5009))
        XCTAssertEqual(records(actions), [])
        XCTAssertFalse(actions.contains { if case .send = $0 { return true } else { return false } })
    }

    /// The end of that walk: the batch reaches the pushed id, which is then both the last
    /// history record and the current value.
    func testTheRecordThatCatchesUpWithAPushIsDeliveredLive() {
        var s = Session(nextId: 0)
        s.begin()
        _ = s.handshakeComplete()
        _ = s.receive(push(id: 4))
        let actions = s.receive(batch(startId: 0, count: 5))
        XCTAssertEqual(records(actions), [0, 1, 2, 3, 4])
        XCTAssertTrue(actions.contains(.caughtUp))
        let live = actions.compactMap { action -> Int? in
            if case let .live(r) = action { return r.glucoseId } else { return nil }
        }
        XCTAssertEqual(live, [4], "only the newest may become the current value")
    }

    /// A push that arrives twice must not double-feed the model.
    func testTwoPushesOfTheSameIdDeliverOnce() {
        var s = Session(nextId: 5009)
        s.begin()
        _ = s.receive(push(id: 5009))
        let actions = s.receive(push(id: 5009))
        XCTAssertEqual(records(actions), [])
    }

    // MARK: - the captured walk, end to end

    /// The invariant, on 27 real batches: ids 420…824, each exactly once, ascending.
    func testReplayingTheCapturedBatchesFeedsEveryIdExactlyOnceInOrder() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        var delivered: [Int] = []
        for batch in AnytimeCt4Capture.batches {
            delivered += records(s.receive(batch))
        }
        XCTAssertEqual(delivered, Array(420 ... 824))
        XCTAssertEqual(Set(delivered).count, delivered.count, "no id may be delivered twice")
        XCTAssertEqual(delivered, delivered.sorted(), "ids must be strictly ascending")
        XCTAssertEqual(s.nextId, 825)
    }

    /// The capture's own request sequence is reproduced exactly: 420 to open the walk, then
    /// one request per batch response, so the walk never re-reads or skips a range.
    func testReplayingTheCaptureReproducesItsRequestSequence() {
        var s = Session(nextId: 420)
        s.begin()
        var sent: [Int] = []
        for action in s.handshakeComplete() {
            if case let .send(d) = action { sent.append(Int(d[1]) | (Int(d[2]) << 8)) }
        }
        for batch in AnytimeCt4Capture.batches {
            for action in s.receive(batch) {
                if case let .send(d) = action { sent.append(Int(d[1]) | (Int(d[2]) << 8)) }
            }
        }
        XCTAssertEqual(sent, AnytimeCt4Capture.requests)
    }

    /// After the captured walk the head is still unknown, so the session keeps asking — the
    /// capture stopped mid-walk, and that is not a reason to stop for good.
    func testTheWalkIsStillGoingAfterTheLastCapturedBatch() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        var last: [Action] = []
        for batch in AnytimeCt4Capture.batches { last = s.receive(batch) }
        XCTAssertFalse(last.contains(.caughtUp))
        guard case let .send(d) = last.last else { return XCTFail("expected a request for 825") }
        XCTAssertEqual(frame(d), "22 39 03 0F 6D")
    }

    /// The real situation at the end of the capture: batches have reached 824, so a request for
    /// 825 is in flight, and then the sensor pushes 5009. The push is queued behind the gap and
    /// no second request goes out.
    func testTheCapturedPushAtFiveThousandNineQueuesBehindTheGap() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        var inFlight: Data?
        for batch in AnytimeCt4Capture.batches {
            for action in s.receive(batch) {
                if case let .send(d) = action { inFlight = d }
            }
        }
        XCTAssertEqual(s.nextId, 825)
        XCTAssertEqual(frame(inFlight!), "22 39 03 0F 6D")

        let actions = s.receive(AnytimeCt4Capture.push)
        XCTAssertEqual(records(actions), [], "5009 is 4185 ids ahead; it cannot be delivered yet")
        XCTAssertEqual(s.headId, 5009)
        XCTAssertTrue(actions.contains { if case .anchor = $0 { return true } else { return false } })
        XCTAssertFalse(
            actions.contains { if case .send = $0 { return true } else { return false } },
            "the request for 825 is already on the wire"
        )
    }

    /// A corrupt frame is not history to be guessed at.
    func testABadChecksumIsIgnored() {
        var s = Session(nextId: 420)
        s.begin()
        _ = s.handshakeComplete()
        var bytes = AnytimeCt4Capture.batches[0]
        bytes[bytes.count - 1] ^= 0xFF
        XCTAssertEqual(s.receive(bytes), [])
    }
}
