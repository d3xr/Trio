@testable import AnytimeKit
import CoreBluetooth
import XCTest

/// The CT4 write characteristic (00001002-…) advertises only write-without-response (0x04);
/// a with-response write to it never reaches the sensor.
final class AnytimeWriteTypeTests: XCTestCase {
    func testWriteWithoutResponseOnlyCharacteristicIsWrittenWithoutResponse() {
        XCTAssertEqual(AnytimeSensorManager.writeType(for: [.writeWithoutResponse]), .withoutResponse)
    }

    func testWritableCharacteristicIsWrittenWithResponse() {
        XCTAssertEqual(AnytimeSensorManager.writeType(for: [.write]), .withResponse)
        XCTAssertEqual(AnytimeSensorManager.writeType(for: [.write, .writeWithoutResponse]), .withResponse)
    }

    func testUnknownPropertiesKeepTheDefault() {
        XCTAssertEqual(AnytimeSensorManager.writeType(for: []), .withResponse)
    }
}
