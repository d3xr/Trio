@testable import AnytimeKit
import XCTest

/// CT-4 wire format, pinned to frames captured from the sensor while JugglucoNG held it
/// (docs/ble-captures/juggluco_ct4_<ble-mac>_20260927.txt — the same physical sensor as
/// iglucco_ct4_<serial>_20260927.log).
///
/// The batch request and both response shapes are the load-bearing part of the CT-4
/// conversation: the sensor had been running ~10.4 days and its history head sat at id 5009,
/// so the only way to reach the rest is the 0x22 batch. One 0x08 record per round trip would
/// need 5009 of them, and the old single-record loop only ever reached id ~27.
final class AnytimeCt4WireFormatTests: XCTestCase {
    // MARK: fixtures, verbatim from the capture

    /// First backfill request: id 420, count 15.
    private static let tx420 = "22 A4 01 0F D6"
    /// id 435, count 15.
    private static let tx435 = "22 B3 01 0F E5"
    /// id 525, count 15 — the cursor has crossed into id 0x0200.
    private static let tx525 = "22 0D 02 0F 40"

    /// 94 bytes: opcode, idLo, idHi, 15 × 6 payload bytes, checksum. Each chunk is
    /// `[ibHi ibLo iwHi iwLo t+40 tFrac]`, so 90 payload bytes is exactly 15 records.
    private static let rx0 =
        "22 A4 01 00 0F 02 D5 46 34 00 0E 02 CF 46 39 00 0E 02 C9 46 4D 00 12 02 BE 46 4E 00 12 02 BB 46 49 00 11 02 B3 46 4D 00 0D 02 AC 46 58 00 12 02 B0 47 06 00 11 02 AB 47 0A 00 11 02 A5 46 50 00 12 02 9D 47 09 00 11 02 97 47 0D 00 0F 02 91 47 24 00 11 02 8A 47 18 00 12 02 80 47 1F D7"
    /// The next batch, id 435 — one past rx0's last id, which is what makes the cursor a plain
    /// "last id + 1" walk with no gap and no overlap.
    private static let rx1 =
        "22 B3 01 00 12 02 84 47 16 00 11 02 80 47 22 00 13 02 79 47 42 00 12 02 6F 47 09 00 0D 02 6D 47 24 00 11 02 76 46 4E 00 11 02 71 46 2A 00 11 02 72 46 1B 00 0F 02 66 46 39 00 12 02 59 47 13 00 0F 02 59 47 39 00 13 02 54 47 36 00 11 02 4C 47 40 00 10 02 59 47 45 00 12 02 63 47 3E F5"
    /// The last batch in the capture, id 810.
    private static let rx26 =
        "22 2A 03 00 1A 02 E1 46 37 00 1B 02 CF 46 27 00 1B 02 B9 46 32 00 1A 02 A4 46 2B 00 1D 02 93 45 48 00 1B 02 8E 45 60 00 1D 02 97 45 56 00 1C 02 9E 46 0A 00 1B 02 B4 46 05 00 1C 02 CB 46 04 00 1A 02 D9 45 61 00 1B 02 E6 45 58 00 1A 02 E7 45 52 00 1A 02 F1 45 4C 00 1B 02 F1 45 5D FF"

    /// The single live push in the capture, at 02:22:51: id 0x1391 = 5009, ib 0x005A/100,
    /// iw 0x0313/100, T = 0x42−40 + 0x36/100 = 26.54 °C.
    private static let push = "07 91 13 00 5A 03 13 42 36 04 00 97"

    // MARK: helpers

    /// The capture prints frames space-separated, two hex digits per byte.
    private func hex(_ s: String) -> [UInt8] {
        s.split(separator: " ").map { UInt8($0, radix: 16)! }
    }

    private func frame(_ d: Data) -> String {
        d.map { String(format: "%02X", $0) }.joined(separator: " ")
    }

    // MARK: - 0x22 batch request

    func testBatchRequestMatchesTheCapturedFrames() {
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 420, count: 15)), Self.tx420)
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 435, count: 15)), Self.tx435)
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 525, count: 15)), Self.tx525)
    }

    /// The count is a wire field, not decoration: the sensor returns as many records as were
    /// asked for, and 15 is what Juggluco uses.
    func testBatchCountIsCarriedOnTheWire() {
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 420, count: 15)), "22 A4 01 0F D6")
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 420, count: 1)), "22 A4 01 01 C8")
    }

    /// Ids cross the 0xFF byte boundary during a real backfill, so the id must be split into
    /// two little-endian bytes rather than carried as one running counter.
    func testBatchRequestSplitsTheIdAcrossTwoBytes() {
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 255, count: 15)), "22 FF 00 0F 30")
        XCTAssertEqual(frame(AnytimeCtFrames.pullGlucoseSeriesSummed(nextId: 256, count: 15)), "22 00 01 0F 32")
    }

    // MARK: - 0x22 batch response

    func testBatchResponseYieldsFifteenRecordsStartingAtTheHeaderId() {
        let records = AnytimeCtFrames.parseWideRawSeriesRecords(hex(Self.rx0))
        XCTAssertEqual(records.count, 15)
        XCTAssertEqual(records.first?.glucoseId, 420)
        XCTAssertEqual(records.last?.glucoseId, 434)
    }

    /// The currents are unsigned big-endian shorts / 100 nA, and the temperature is
    /// `byte − 40 + frac/100`. First chunk of rx0: ib 0.15, iw 7.25, 30.52 °C.
    func testBatchResponseDecodesTheCurrentAndTemperatureFields() {
        let records = AnytimeCtFrames.parseWideRawSeriesRecords(hex(Self.rx0))
        let first = records[0]
        XCTAssertEqual(first.ibNa, 0.15, accuracy: 0.0001)
        XCTAssertEqual(first.iwNa, 7.25, accuracy: 0.0001)
        XCTAssertEqual(first.temperatureC, 30.52, accuracy: 0.0001)
        // Last chunk, id 434: ib 0.18, iw 6.40, 31.31 °C.
        let last = records[14]
        XCTAssertEqual(last.ibNa, 0.18, accuracy: 0.0001)
        XCTAssertEqual(last.iwNa, 6.40, accuracy: 0.0001)
        XCTAssertEqual(last.temperatureC, 31.31, accuracy: 0.0001)
    }

    /// rx1 starts one past rx0's last id. The backfill walk depends on this being exact.
    func testConsecutiveBatchesTileWithoutAGapOrAnOverlap() {
        let first = AnytimeCtFrames.parseWideRawSeriesRecords(hex(Self.rx0))
        let second = AnytimeCtFrames.parseWideRawSeriesRecords(hex(Self.rx1))
        XCTAssertEqual(second.first?.glucoseId, first.last!.glucoseId + 1)
    }

    /// Every captured batch decodes to a full 15 records, so a short batch is meaningful
    /// rather than routine: it means the sensor ran out of history.
    func testTheLastCapturedBatchIsAlsoFull() {
        let records = AnytimeCtFrames.parseWideRawSeriesRecords(hex(Self.rx26))
        XCTAssertEqual(records.count, 15)
        XCTAssertEqual(records.first?.glucoseId, 810)
        XCTAssertEqual(records.last?.glucoseId, 824)
        // Terminal chunk, id 824: ib 0.27, iw 7.53, 29.93 °C.
        XCTAssertEqual(records[14].ibNa, 0.27, accuracy: 0.0001)
        XCTAssertEqual(records[14].iwNa, 7.53, accuracy: 0.0001)
        XCTAssertEqual(records[14].temperatureC, 29.93, accuracy: 0.0001)
    }

    /// A bad checksum is a corrupted notification, not history to be guessed at.
    func testBatchResponseWithABadChecksumIsRejected() {
        var bytes = hex(Self.rx1)
        bytes[bytes.count - 1] ^= 0xFF
        XCTAssertTrue(AnytimeCtFrames.parseWideRawSeriesRecords(bytes).isEmpty)
    }

    // MARK: - 0x07 live push

    func testLivePushDecodesToIdFiveThousandNine() {
        let records = AnytimeCtFrames.parseWideRawRecords(hex(Self.push))
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.glucoseId, 5009)
    }

    func testLivePushDecodesTheReadingItself() {
        let record = AnytimeCtFrames.parseWideRawRecords(hex(Self.push)).first!
        XCTAssertEqual(record.ibNa, 0.90, accuracy: 0.0001)
        XCTAssertEqual(record.iwNa, 7.87, accuracy: 0.0001)
        XCTAssertEqual(record.temperatureC, 26.54, accuracy: 0.0001)
    }

    /// The raw decode is the part that can be checked without Juggluco's MODEL history: the
    /// linear K/R path turns iw 7.87 nA into 51.5 mg/dL, and Juggluco logged rawLinear 51.5
    /// for this very reading. Only the CT4 MODEL on top of it (81.5 mg/dL) is unverifiable
    /// offline — see the plan's "Known limits".
    func testLivePushLinearDecodeMatchesJugglucoRawLinear() {
        let record = AnytimeCtFrames.parseWideRawRecords(hex(Self.push)).first!
        let linear = AnytimeAlgorithm.computeLinear(record: record, k: 0, r: 0)
        XCTAssertEqual(linear.rawMgdl, 51.5, accuracy: 0.1)
    }
}
