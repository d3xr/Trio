@testable import AnytimeKit
import XCTest

/// Reading the record layout off the frame instead of off the family name.
///
/// The bench CT-4 is named `Anytime  4pro`; the ported table files that as CT5 because the name
/// starts with the CT5 prefix, and CT5 means the 9-byte legacy layout. On the real frames that
/// is not a rounding difference — the same bytes decode to two different currents, and the right
/// one is the 11-byte reading.
final class AnytimeRecordLayoutDetectionTests: XCTestCase {
    private func hex(_ s: String) -> [UInt8] {
        s.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    // MARK: - the frames the device actually sent

    /// Every `08` response in iglucco_ct4_<serial>_20260927.log is 12 bytes and its checksum
    /// validates over the first 11 — the wide layout, whatever the name says.
    private static let deviceFrames = [
        "08 00 00 00 00 00 00 44 63 05 3E F2", // id 0
        "08 01 00 00 49 06 B0 46 3B 05 3E CC", // id 1
        "08 02 00 00 3E 02 FD 46 3C 05 3E 0C", // id 2
        "08 03 00 00 35 02 BC 46 3B 05 3E C2", // id 3
        "08 04 00 00 2F 02 9C 46 42 05 3E A4" // id 4
    ]

    func testTheDeviceFramesAreDetectedAsWide() {
        for frame in Self.deviceFrames {
            XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(hex(frame)), .wide, frame)
        }
    }

    /// The reason this matters, in one assertion: the two layouts disagree about the current by
    /// far more than any calibration could absorb.
    func testTheLayoutDecidesWhichCurrentIsRead() {
        let frame = hex("08 02 00 00 3E 02 FD 46 3C 05 3E 0C")
        let wide = AnytimeCtFrames.parseWideRawRecords(frame).first!
        let legacy = AnytimeCtFrames.parseRawRecords(frame).first!
        XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(frame), .wide)
        XCTAssertEqual(wide.iwNa, 7.65, accuracy: 0.01)
        XCTAssertEqual(legacy.iwNa, 4.53, accuracy: 0.01)
        // 7.65 nA sits in the range Juggluco's capture shows for this sensor (6.0–7.5 nA);
        // 4.53 nA does not.
        XCTAssertEqual(
            wide.temperatureC,
            legacy.temperatureC,
            accuracy: 0.001,
            "only the current fields differ, which is why the misparse was quiet"
        )
    }

    // MARK: - the discriminator

    func testALegacySizedFrameIsDetectedAsLegacy() {
        // 9-byte record + checksum.
        var bytes: [UInt8] = [0x08, 0x2A, 0x00, 0x0A, 0x0B, 0x06, 0xB0, 0x46, 0x3B]
        bytes.append(AnytimeCtFrames.sum(bytes, from: 0, to: bytes.count - 1))
        XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(bytes), .legacy)
    }

    func testConcatenatedRecordsAreDetectedByLengthToo() {
        // Two wide records + checksum = 23 bytes; two legacy + checksum = 19. A wide record is
        // op, idLo, idHi, ibHi, ibLo, iwHi, iwLo, t+40, tFrac and two more bytes.
        let wide: [UInt8] = [
            0x08,
            0x00,
            0x00,
            0x0A,
            0x00,
            0x0B,
            0x00,
            0x46,
            0x1E,
            0x05,
            0x3E,
            0x08,
            0x01,
            0x00,
            0x0A,
            0x00,
            0x0B,
            0x00,
            0x46,
            0x1E,
            0x05,
            0x3E
        ]
        var wideFrame = wide
        wideFrame.append(AnytimeCtFrames.sum(wide, from: 0, to: wide.count - 1))
        XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(wideFrame), .wide)

        let legacy: [UInt8] = [
            0x08,
            0x00,
            0x00,
            0x0A,
            0x0B,
            0x06,
            0xB0,
            0x46,
            0x3B,
            0x08,
            0x01,
            0x00,
            0x0A,
            0x0B,
            0x06,
            0xB0,
            0x46,
            0x3B
        ]
        var legacyFrame = legacy
        legacyFrame.append(AnytimeCtFrames.sum(legacy, from: 0, to: legacy.count - 1))
        XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(legacyFrame), .legacy)
    }

    /// A push is a single record in the same layout, so it detects the same way.
    func testAPushFrameIsDetectedAsWide() {
        XCTAssertEqual(AnytimeCtFrames.detectRecordLayout(AnytimeCt4Capture.push), .wide)
    }

    /// A truncated notification must not be read as a different layout — that would turn a
    /// dropped byte into a plausible-looking wrong number.
    func testATruncatedFrameIsNotDetected() {
        var bytes = hex("08 02 00 00 3E 02 FD 46 3C 05 3E 0C")
        bytes.removeLast()
        bytes[bytes.count - 1] ^= 0xFF
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout(bytes))
    }

    func testACorruptChecksumIsNotDetected() {
        var bytes = hex("08 02 00 00 3E 02 FD 46 3C 05 3E 0C")
        bytes[bytes.count - 1] ^= 0xFF
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout(bytes))
    }

    /// Only record frames carry a layout. A handshake answer must not be mistaken for one.
    func testOtherOpcodesHaveNoLayout() {
        let check = hex("05 12 03 B0 00 00 AC 41 37 04 01 05 3E 05 3F 05 16 00 00 95")
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout(check))
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout(hex("22 A4 01 0F D6")))
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout([]))
    }

    /// A length that is a multiple of neither record size is not a record frame at all.
    func testAnImpossibleLengthIsNotDetected() {
        var bytes: [UInt8] = [0x08, 0x00, 0x00, 0x0A, 0x00]
        bytes.append(AnytimeCtFrames.sum(bytes, from: 0, to: bytes.count - 1))
        XCTAssertNil(AnytimeCtFrames.detectRecordLayout(bytes))
    }

    // MARK: - which families the table already places

    func testTheKnownWideFamiliesAreTheOnesTheTablePlacesOnTheWideLayout() {
        for family: AnytimeFamily in [.ct2_5, .ct3Plus, .ct3Yuwell, .ct3Ultrasonic, .ct4] {
            XCTAssertTrue(AnytimeFamilyTable.isKnownWide(family), family.rawValue)
        }
        for family: AnytimeFamily in [.ct2, .ct3, .ct5, .unknown] {
            XCTAssertFalse(AnytimeFamilyTable.isKnownWide(family), family.rawValue)
        }
    }

    /// CT-5 is the family the bench sensor lands on, and it is not one of them — that is what
    /// makes the adoption path reachable for it.
    func testTheBenchSensorsResolvedFamilyIsNotAKnownWideFamily() {
        let entry = AnytimeFamilyTable.resolve("Anytime  4pro")
        XCTAssertEqual(entry.family, .ct5)
        XCTAssertFalse(AnytimeFamilyTable.isKnownWide(entry.family))
    }
}
