import Foundation
import XCTest
import TrioPlusCGMCore
@testable import XDripDrivers

// Regression checks for session-start revocation and host-watermark recovery after failed save/relaunch.
final class DeliveryBoundaryReviewTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_798_000_000)
    var reading: DriverReading { DriverReading(date: now.addingTimeInterval(-300), mgdl: 101, isHistorical: false) }

    func activeController() -> SourceController {
        let c = SourceController(state: SourceState(model: .aidex, identity: SensorIdentity(primary: "SYNTHETIC")), now: { [now] in now })
        c.handle(.sensorStart(now.addingTimeInterval(-86400), confirmed: true))
        return c
    }

    func testControlDisconnectRevokesQueuedBatch() throws {
        let c = activeController()
        let token = try XCTUnwrap(c.deliveryGeneration)
        c.disconnect()
        XCTAssertFalse(c.canDeliver(token))
    }

    func testRestartTimeRevokesPreStartBatch() throws {
        let c = activeController()
        var queued: UInt64?
        c.onGlucose = { [weak c] values in
            XCTAssertEqual(values.count, 1)
            queued = c?.deliveryGeneration
        }
        c.handle(.readings([reading]))
        let token = try XCTUnwrap(queued)
        c.handle(.sensorStart(now.addingTimeInterval(-60), confirmed: true))
        XCTAssertEqual(c.state.session.sensorStart, now.addingTimeInterval(-60))
        XCTAssertFalse(c.lifecycle().allowsGlucose)
        XCTAssertFalse(c.canDeliver(token), "Queued reading predating the newly confirmed start must be revoked during warmup")
    }

    func testConfirmingSameStartKeepsDeliveryTokenValid() throws {
        let c = activeController()
        let token = try XCTUnwrap(c.deliveryGeneration)
        c.handle(.sensorStart(now.addingTimeInterval(-86400), confirmed: true))
        XCTAssertTrue(c.canDeliver(token))
    }

    func testFailedSaveAndRelaunchAllowsRetryOfMissingReading() throws {
        let c = activeController()
        var attempts = 0
        c.onGlucose = { attempts += $0.count } // Callback returns, storage has not committed this value.
        c.handle(.readings([reading]))
        XCTAssertEqual(attempts, 1)
        let data = try JSONEncoder().encode(c.state)
        let restored = SourceController(state: try JSONDecoder().decode(SourceState.self, from: data), now: { [now] in now })
        restored.adoptHostLastGlucose(now.addingTimeInterval(-600))
        restored.onGlucose = { attempts += $0.count }
        XCTAssertTrue(restored.lifecycle().allowsGlucose)
        restored.handle(.readings([reading]))
        XCTAssertEqual(attempts, 2, "Older host watermark must recover the missing reading after relaunch")
    }

    func testFailedFirstSaveAndRelaunchWithNilHostWatermarkAllowsRetry() throws {
        let c = activeController()
        var attempts = 0
        c.onGlucose = { attempts += $0.count }
        c.handle(.readings([reading]))
        XCTAssertEqual(attempts, 1)
        let data = try JSONEncoder().encode(c.state)
        let restored = SourceController(state: try JSONDecoder().decode(SourceState.self, from: data), now: { [now] in now })
        restored.adoptHostLastGlucose(nil)
        restored.onGlucose = { attempts += $0.count }
        restored.handle(.readings([reading]))
        XCTAssertEqual(attempts, 2, "Nil host watermark after relaunch must recover the missing first reading")
    }

    func testControlHostHasAlreadySavedReading() {
        let c = activeController()
        c.adoptHostLastGlucose(reading.date)
        c.onGlucose = { _ in XCTFail("Already persisted duplicate delivered") }
        c.handle(.readings([reading]))
    }
}
