@testable import AnytimeKit
import XCTest

/// On the 2026-09-27 bench every CT-4 frame went through the 2 s batch pacer, whose single slot
/// let each queued frame cancel the one before: setDate, init and low power never reached the
/// sensor, only the 0x22 walk did (docs/ble-captures/device_test_ct4_ican_20260927.log).
final class AnytimeCt4SendPacingTests: XCTestCase {
    func testHandshakeFramesGoOutImmediately() {
        var session = AnytimeCt4Session(nextId: 5074)
        var sent: [Data] = []
        for action in session.checkAccepted() + session.initDue() + session.initAcknowledged() {
            if case let .send(data) = action { sent.append(data) }
        }
        XCTAssertEqual(sent.map(\.first), [0x03, 0x06, 0x0F])
        XCTAssertTrue(sent.allSatisfy { !AnytimeSensorManager.ct4SendIsPaced($0) })
    }

    func testOnlyTheHistoryWalkIsPaced() {
        XCTAssertTrue(AnytimeSensorManager.ct4SendIsPaced(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 5074, count: 15)))
        XCTAssertFalse(AnytimeSensorManager.ct4SendIsPaced(AnytimeCtFrames.pullGlucoseSummed(nextId: 5074)))
        XCTAssertFalse(AnytimeSensorManager.ct4SendIsPaced(Data()))
    }
}
