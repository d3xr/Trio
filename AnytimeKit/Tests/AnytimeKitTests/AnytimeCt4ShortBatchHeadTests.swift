@testable import AnytimeKit
import XCTest

/// Fix for the 2026-09-27b device run: the sensor delivered new ids (5156, 5157, ...) through
/// `onHistoryReadings` instead of `onGlucoseReading`, so the dashboard's current value never
/// advanced past the one push it managed to send before going into low power.
///
/// `AnytimeCt4Session` is reconstructed fresh on every reconnect (`AnytimeSensorManager.attach`),
/// so `headId` starts at -1 each time — it is not carried over from a previous connection. A CT-4
/// that sleeps between sessions may never push again in the new connection; the only way to learn
/// the head has moved is a short `0x22` batch answer (fewer records than requested, the parser
/// having stopped at the first `FF` placeholder). Before this fix, `isHead` only ever matched a
/// push seen in *this* connection, so every pulled record — including the newest one a short
/// batch just proved is the head — was delivered as history.
///
/// Frames captured verbatim from `docs/ble-captures/device_test_ct4_20260927b.log`.
final class AnytimeCt4ShortBatchHeadTests: XCTestCase {
    private typealias Action = AnytimeCt4Session.Action

    private func hex(_ s: String) -> [UInt8] {
        s.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    /// TX `22 24 14 0F 69` → RX one real record (id 5156) then `FF` padding out to the batch size.
    private let batchWithOneRecordThenFF =
        "22 24 14 00 2A 02 89 43 36 FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF 34"

    /// The all-`FF` reply that follows once nothing new has arrived (no real record at all).
    private let allPlaceholderBatch =
        "22 25 14 FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF 01"

    /// The same id (5157) once the sensor did have something new to report.
    private let batchWithId5157ThenFF =
        "22 25 14 00 26 02 9F 43 51 FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF FF FF FF FF FF FF FF FF FF FF FF FF" +
        " FF FF FF 62"

    func testTheOnlyRecordInAShortBatchIsDeliveredLiveNotHistory() {
        var session = AnytimeCt4Session(nextId: 5156)
        let actions = session.receive(hex(batchWithOneRecordThenFF))

        var liveIds: [Int] = []
        var historyIds: [Int] = []
        for action in actions {
            switch action {
            case let .live(record): liveIds.append(record.glucoseId)
            case let .history(records): historyIds.append(contentsOf: records.map(\.glucoseId))
            default: break
            }
        }
        XCTAssertEqual(liveIds, [5156], "the single new record must be the current value")
        XCTAssertEqual(historyIds, [], "nothing else to backdate as history")
        XCTAssertTrue(actions.contains(.caughtUp))
        XCTAssertEqual(session.nextId, 5157)
    }

    func testAnAllPlaceholderBatchDeliversNothing() {
        var session = AnytimeCt4Session(nextId: 5157)
        let actions = session.receive(hex(allPlaceholderBatch))
        XCTAssertEqual(actions, [.caughtUp])
        XCTAssertEqual(session.nextId, 5157, "the cursor must not move past a batch with nothing real in it")
    }

    func testANewIdFoundOnAReconnectStillGoesOutAsLive() {
        var session = AnytimeCt4Session(nextId: 5157)
        let actions = session.receive(hex(batchWithId5157ThenFF))
        guard case let .live(record)? = actions.first else {
            return XCTFail("expected a single .live action, got \(actions)")
        }
        XCTAssertEqual(actions.count, 2, "the live record plus caughtUp, nothing else")
        XCTAssertEqual(record.glucoseId, 5157)
        XCTAssertEqual(record.ibNa, Float(0x0026) / 100, accuracy: 0.001)
        XCTAssertEqual(record.iwNa, Float(0x029F) / 100, accuracy: 0.001)
        XCTAssertEqual(record.temperatureC, Float(0x43 - 40) + Float(0x51) / 100, accuracy: 0.001)
        XCTAssertEqual(session.nextId, 5158)
    }
}
