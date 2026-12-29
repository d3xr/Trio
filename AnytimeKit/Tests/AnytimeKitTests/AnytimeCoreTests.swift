@testable import AnytimeKit
import XCTest

final class AnytimeCoreTests: XCTestCase {
    func testAnytimeSensorTypeMetadata() {
        XCTAssertEqual(SensorType.anytime.displayName, "Anytime")
        XCTAssertEqual(SensorType.anytime.manufacturer, "Yuwell")
        XCTAssertEqual(SensorType.anytime.maxLifetimeDays, 16)
        XCTAssertFalse(SensorType.anytime.requiresQR)
    }

    func testAnytimeDiscoveryConfig() {
        let config = SensorType.anytime.discoveryConfig
        // nil = unfiltered scan; Anytime is matched by device name, not advertised service.
        XCTAssertNil(config.scanServices)
        XCTAssertFalse(config.usesBroadcast)
        XCTAssertEqual(config.heartbeat?.service, SensorUUID.anytimePrimary)
        XCTAssertEqual(config.heartbeat?.notify, SensorUUID.anytimeNotify)
    }

    func testResolveHandshakeNamePrefersKnownFamilyOverGenericAdvert() {
        // iOS may report "CGM Sensor" at connect even though the serial carries the SN## name.
        XCTAssertEqual(
            AnytimeFamilyTable.resolveHandshakeName("CGM Sensor", "SN08TEST01", ""),
            "SN08TEST01"
        )
        XCTAssertEqual(
            AnytimeFamilyTable.resolveHandshakeName("CGM Sensor", nil, "SN08TEST01"),
            "SN08TEST01"
        )
        XCTAssertEqual(
            AnytimeFamilyTable.resolveHandshakeName("SN16ABCDEF", "CGM Sensor"),
            "SN16ABCDEF"
        )
        XCTAssertEqual(AnytimeFamilyTable.resolveHandshakeName("CGM Sensor", nil), "CGM Sensor")
    }
}
