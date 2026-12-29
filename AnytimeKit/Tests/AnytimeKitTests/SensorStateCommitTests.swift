@testable import AnytimeKit
import XCTest

final class SensorStateCommitTests: XCTestCase {
    func testCommitInvokesTheOwnersHook() {
        let store = InMemorySensorStateStore()
        var calls = 0
        store.onCommit = { calls += 1 }

        store.commit()

        XCTAssertEqual(calls, 1)
    }

    func testCommitWithNoOwnerIsHarmless() {
        InMemorySensorStateStore().commit()
    }

    func testCommittingADriversStateReachesTheManagersRawState() throws {
        let manager = try XCTUnwrap(
            AnytimeCGMManager(rawState: SensorCGMManagerState(sensorSerial: "SN08TEST01").rawValue)
        )
        let driver = try XCTUnwrap(manager.driver as? AnytimeSensorManager)
        XCTAssertNil(manager.state.driverState["anytime_last_id_SN08TEST01"])

        driver.stateStore.setInteger(76, forKey: "anytime_last_id_SN08TEST01")
        XCTAssertNil(
            manager.state.driverState["anytime_last_id_SN08TEST01"],
            "without a commit the value stays in memory only"
        )
        driver.stateStore.commit()

        XCTAssertEqual(
            manager.state.driverState["anytime_last_id_SN08TEST01"].flatMap { String(data: $0, encoding: .utf8) },
            "76.0"
        )
    }
}
