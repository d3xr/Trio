@testable import AnytimeKit
import XCTest

/// CT4 handshake escalation, mirroring JugglucoNG `tryCt4HandshakeFallback`
/// (AnytimeBleManager.kt:2388). A CT4 that ignores the front of the handshake may still
/// answer a differently-framed probe, so the ladder is walked before the link is dropped.
final class AnytimeCt4FallbackTests: XCTestCase {
    private typealias Step = AnytimeSensorManager.Ct4Fallback.Step

    private func bytes(_ data: Data) -> [UInt8] { [UInt8](data) }

    func testLadderOpensWithTheCT4Opener() {
        // The first rung is the frame a CT-4/CT3-Plus expects *first*. It leads because
        // the bench case that motivated this was a CT-4 whose name resolved to CT5, so
        // the opener actually sent was checkSummed and the device ignored it.
        XCTAssertEqual(
            bytes(AnytimeSensorManager.Ct4Fallback.next(step: .check, attempt: 1)!),
            [0x20, 0x55, 0xAA, 0x1F]
        )
        XCTAssertEqual(
            bytes(AnytimeSensorManager.Ct4Fallback.next(step: .check, attempt: 2)!),
            [0x05, 0x55, 0xAA, 0x04]
        )
    }

    /// 0x05 0x55 0xAA sums to 0x04 and 0x20 0x55 0xAA to 0x1F. The last two rungs are
    /// sent plain, with no trailer at all.
    func testPlainFramesCarryNoChecksum() {
        XCTAssertEqual(bytes(AnytimeCtFrames.transmitterFormalPlain()), [0x20])
        XCTAssertEqual(bytes(AnytimeCtFrames.checkPlain()), [0x05])
    }

    func testLadderRunsFromEitherFrontStep() {
        for step in [Step.check, .transmitterFormal] {
            XCTAssertNotNil(AnytimeSensorManager.Ct4Fallback.next(step: step, attempt: 1))
        }
    }

    /// A sensor that reached setDate/init accepted the session; re-probing the front of
    /// the ladder would only restart it.
    func testDoesNotRestartFromSetDateOrInit() {
        for step in [Step.setDate, .initFrame, .none] {
            for attempt in 1 ... 5 {
                XCTAssertNil(
                    AnytimeSensorManager.Ct4Fallback.next(step: step, attempt: attempt),
                    "step \(step) attempt \(attempt) should not fall back"
                )
            }
        }
    }

    func testGivesUpAfterTheLadderIsExhausted() {
        XCTAssertNil(AnytimeSensorManager.Ct4Fallback.next(step: .check, attempt: 5))
        XCTAssertNil(AnytimeSensorManager.Ct4Fallback.next(step: .check, attempt: 0))
    }
}
