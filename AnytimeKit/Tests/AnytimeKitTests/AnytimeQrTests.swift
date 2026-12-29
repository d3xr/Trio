@testable import AnytimeKit
import XCTest

final class AnytimeQrTests: XCTestCase {
    func testParseAcceptsYuwellProductUdiAsMetadataOnly() {
        let parsed = AnytimeQr.parse("0100000000000001112602191728021910TEST01")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .udi)
        XCTAssertFalse(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.k, 0.30, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 50, accuracy: 0.0001)
        XCTAssertEqual(parsed.lifeTime, AnytimeQr.defaultRatedLifetimeDays)
        XCTAssertEqual(parsed.productMonth, 2)
        XCTAssertEqual(parsed.productYear, 2026)
        XCTAssertEqual(parsed.marketNo, "TEST01")
        XCTAssertEqual(parsed.serialNo, "00000000000001")
        XCTAssertEqual(parsed.voltageFlag, 0)
    }

    func testParseAcceptsParenthesizedYuwellProductUdi() {
        let parsed = AnytimeQr.parse("(01)00000000000001(11)260219(17)280219(10)TEST01")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .udi)
        XCTAssertFalse(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.marketNo, "TEST01")
    }

    func testParseAcceptsOfficialManualCode() {
        let parsed = AnytimeQr.parse("AB34567")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .manual)
        XCTAssertTrue(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.k, 3.45, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 6, accuracy: 0.0001)
    }

    func testParseManualCodeWithLeadingLetterUsesVoltageModeOne() {
        let parsed = AnytimeQr.parse("a61061B")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .manual)
        XCTAssertTrue(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.k, 1.06, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 1, accuracy: 0.0001)
        XCTAssertEqual(parsed.voltageFlag, 1)
    }

    func testParseManualCodeWithLeadingDigitUsesVoltageModeZero() {
        let parsed = AnytimeQr.parse("111061B")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.k, 1.06, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 1, accuracy: 0.0001)
        XCTAssertEqual(parsed.voltageFlag, 0)
    }

    func testParseAcceptsObservedTrailingKrFactoryCode() {
        let parsed = AnytimeQr.parse("a645210000000109100A4")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .c)
        XCTAssertTrue(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.k, 1.09, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 1.0, accuracy: 0.0001)
        XCTAssertEqual(parsed.voltageFlag, 1)
    }

    func testParseAcceptsOfficialScannerPatternD() {
        let parsed = AnytimeQr.parse("Q1B2031234561234567ZZ")
        XCTAssertNotNil(parsed)
        guard let parsed else { return }

        XCTAssertEqual(parsed.format, .d)
        XCTAssertTrue(parsed.isFactoryCalibration)
        XCTAssertEqual(parsed.k, 1.23, accuracy: 0.0001)
        XCTAssertEqual(parsed.r, 45.6, accuracy: 0.0001)
        XCTAssertEqual(parsed.voltageFlag, 1)
    }

    func testParseRejectsGarbage() {
        XCTAssertNil(AnytimeQr.parse("not a qr code at all"))
        XCTAssertNil(AnytimeQr.parse(""))
        XCTAssertNil(AnytimeQr.parse(nil))
    }
}
