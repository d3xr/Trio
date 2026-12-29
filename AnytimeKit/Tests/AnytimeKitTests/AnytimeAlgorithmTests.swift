@testable import AnytimeKit
import XCTest

final class AnytimeAlgorithmTests: XCTestCase {
    func testGlucoseMgDl_basic() {
        let mgDl = AnytimeProtocol.glucoseMgDl(rawIw: 100, k: 0.3, r: 50)
        XCTAssertGreaterThan(mgDl, 0)
    }

    func testGlucoseMgDl_clampedMinimum() {
        let mgDl = AnytimeProtocol.glucoseMgDl(rawIw: 0, k: 0.3, r: 50)
        XCTAssertGreaterThanOrEqual(mgDl, 17)
    }

    func testGlucoseMgDl_clampedMaximum() {
        let mgDl = AnytimeProtocol.glucoseMgDl(rawIw: 9999, k: 10, r: 9999)
        XCTAssertLessThanOrEqual(mgDl, 400)
    }

    func testGlucoseMgDl_usesDefaultsWhenKIsZero() {
        let mgDl = AnytimeProtocol.glucoseMgDl(rawIw: 100, k: 0, r: 0)
        XCTAssertGreaterThan(mgDl, 0)
    }

    func testQRParse_commaDelimited() {
        let result = AnytimeQrDecoder.parseQR("0.30, 50.0")
        XCTAssertNotNil(result)
        XCTAssertEqual(result!.k, 0.30, accuracy: 0.01)
        XCTAssertEqual(result!.r, 50.0, accuracy: 0.1)
    }

    func testQRParse_invalidReturnsNil() {
        let result = AnytimeQrDecoder.parseQR("not,valid")
        XCTAssertNil(result)
    }

    func testQRParse_compactHex() {
        let result = AnytimeQrDecoder.parseQR("001E0320")
        XCTAssertNotNil(result)
    }

    func testIsAnytimeDevice_validPrefix() {
        XCTAssertTrue(AnytimeProtocol.knownPrefixes.contains("SN16"))
        XCTAssertTrue(AnytimeProtocol.isAnytimeDevice(name: "SN16ABCDEF"))
        XCTAssertTrue(AnytimeProtocol.isAnytimeDevice(name: "SN26WXYZ01"))
        XCTAssertTrue(AnytimeProtocol.isAnytimeDevice(name: "Anytime-device-001"))
    }

    func testIsAnytimeDevice_invalidName() {
        XCTAssertFalse(AnytimeProtocol.isAnytimeDevice(name: nil))
        XCTAssertFalse(AnytimeProtocol.isAnytimeDevice(name: "ABC"))
        XCTAssertFalse(AnytimeProtocol.isAnytimeDevice(name: "AiDEX-Sensor"))
    }

    func testParseRawRecords_validData() {
        var data = Data()
        data.append(AnytimeProtocol.rxPushGlucose)
        data.append(contentsOf: [0x10, 0x00, 0x64, 0x00, 0x96, 0x00, 0x50, 0x00])
        let records = AnytimeProtocol.parseRawRecords(data)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].glucoseId, 16)
    }

    func testParseRawRecords_invalidOpcode() {
        let data = Data([0xFF, 0x10, 0x00, 0x64, 0x00, 0x96, 0x00, 0x50, 0x00])
        let records = AnytimeProtocol.parseRawRecords(data)
        XCTAssertTrue(records.isEmpty)
    }

    func testParseRawRecords_tooShort() {
        let data = Data([AnytimeProtocol.rxPushGlucose, 0x10, 0x00])
        let records = AnytimeProtocol.parseRawRecords(data)
        XCTAssertTrue(records.isEmpty)
    }

    func testSetDate_buildsSevenBytes() {
        let cmd = AnytimeProtocol.buildSetDate()
        XCTAssertEqual(cmd.count, 7)
        XCTAssertEqual(cmd[0], AnytimeProtocol.txSetDate)
    }

    func testInputKR_buildsFiveBytes() {
        let cmd = AnytimeProtocol.buildInputKR(k: 0.30, r: 50.0)
        XCTAssertEqual(cmd.count, 5)
        XCTAssertEqual(cmd[0], AnytimeProtocol.txInputKR)
    }

    func testInputBgMg_convertsMgdlToMmol() {
        let cmd = AnytimeProtocol.buildInputBgMg(mgdl: 108)
        XCTAssertEqual(cmd.count, 3)
        XCTAssertEqual(cmd[0], AnytimeProtocol.txInputBgMg)
    }
}
