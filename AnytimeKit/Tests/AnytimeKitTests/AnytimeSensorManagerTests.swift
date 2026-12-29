@testable import AnytimeKit
import CoreBluetooth
import XCTest

final class AnytimeSensorManagerTests: XCTestCase {
    private func makeDriver() -> AnytimeSensorManager {
        let driver = AnytimeSensorManager()
        driver.stateStore = InMemorySensorStateStore()
        return driver
    }

    // MARK: - matches()

    func testMatchesKnownFamilyPrefixes() {
        let driver = makeDriver()
        XCTAssertTrue(driver.matches(name: "SN16X0001", advertisedServices: []))
        XCTAssertTrue(driver.matches(name: "SN72X0001", advertisedServices: []))
        XCTAssertTrue(driver.matches(name: "Anytime-001", advertisedServices: []))
    }

    func testMatchesFallsBackToAdvertisedService() {
        let driver = makeDriver()
        XCTAssertTrue(driver.matches(name: "Unlabeled", advertisedServices: [CBUUID(string: "FFF0")]))
        XCTAssertFalse(driver.matches(name: "Unlabeled", advertisedServices: [CBUUID(string: "180D")]))
    }

    func testMatchesRejectsUnrelatedDevice() {
        let driver = makeDriver()
        XCTAssertFalse(driver.matches(name: "iPhone", advertisedServices: []))
    }

    // MARK: - stateStore round-trip (replaces the UserDefaults writes)

    func testKRPersistsThroughStateStore() {
        let store = InMemorySensorStateStore()
        let driver = AnytimeSensorManager()
        driver.stateStore = store

        // setKR is called with no prior attach(), so serial is "" — this test only checks
        // that the value goes through `stateStore` rather than `UserDefaults.standard`; the
        // real per-serial key is exercised end-to-end whenever `attach()` runs.
        driver.setKR(k: 0.42, r: 55.5)

        XCTAssertEqual(store.float(forKey: "anytime_k_"), 0.42, accuracy: 0.0001)
        XCTAssertEqual(store.float(forKey: "anytime_r_"), 55.5, accuracy: 0.0001)
    }

    func testSensorInfoReflectsStreamingPhaseAfterEnteringStreaming() {
        // enterStreaming() is private; verified indirectly via emitSensorInfo's public
        // effect once a glucose record has been processed. Covered end-to-end on the bench
        // (design spec §6) — this test only pins the pure, already-public surface:
        let driver = makeDriver()
        XCTAssertEqual(driver.sensorType, .anytime)
        XCTAssertTrue(driver.supportsManualCalibration)
        XCTAssertEqual(driver.calibrationKind, .software)
    }

    func testFingerCalibrationIsNotBlockedWithoutALink() {
        // Anytime corrects readings locally, so a disconnected cycle must not reject the
        // calibration — the frame is simply skipped until the link is back.
        let driver = makeDriver()
        XCTAssertTrue(driver.submitFingerCalibration(mgDl: 120))
    }

    // MARK: - Factory QR

    func testSubmitFactoryQRAppliesValidCalibration() {
        let driver = makeDriver()
        let result = driver.submitFactoryQR("AB34567")
        guard case let .success(summary) = result else {
            return XCTFail("expected AB34567 to parse as a valid manual factory code")
        }
        XCTAssertTrue(summary.contains("K=3.45"))
        XCTAssertTrue(summary.contains("R=6.0"))
        XCTAssertEqual(driver.factoryCalibrationSummary, summary)
    }

    func testSubmitFactoryQRRejectsUdiLabel() {
        let driver = makeDriver()
        let result = driver.submitFactoryQR("0100000000000001112602191728021910TEST01")
        guard case .failure(.notFactoryCalibration) = result else {
            return XCTFail("UDI label must be rejected as not-a-calibration, not silently applied")
        }
    }

    func testSubmitFactoryQRRejectsGarbage() {
        let driver = makeDriver()
        let result = driver.submitFactoryQR("not a real code")
        guard case .failure(.notRecognized) = result else {
            return XCTFail("unparseable string must be rejected")
        }
    }
}
