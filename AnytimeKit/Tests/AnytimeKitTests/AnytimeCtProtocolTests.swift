@testable import AnytimeKit
import XCTest

final class AnytimeCtFramesTests: XCTestCase {
    private func hex(_ s: String) -> [UInt8] {
        let cleaned = s.replacingOccurrences(of: " ", with: "")
        var out = [UInt8]()
        var i = cleaned.startIndex
        while i < cleaned.endIndex {
            let next = cleaned.index(i, offsetBy: 2)
            out.append(UInt8(cleaned[i ..< next], radix: 16)!)
            i = next
        }
        return out
    }

    func testHandshakeMatchesLiveCapture() {
        XCTAssertEqual(
            [UInt8](AnytimeCtFrames.ct2Handshake(deviceName: "SN08TEST01")),
            [0x48, 0x53, 0x4E, 0x30, 0x38, 0x54, 0x45, 0x53, 0x54, 0x30, 0x31, 0xF2] as [UInt8]
        )
    }

    func testSetDateMatchesLiveCapture() {
        XCTAssertEqual(
            [UInt8](AnytimeCtFrames.ct2SetDate(year: 2026, month: 9, day: 7, hour: 20, minute: 7, second: 24)),
            [0x54, 0x07, 0xEA, 0x09, 0x07, 0x14, 0x07, 0x18, 0x88] as [UInt8]
        )
    }

    func testStaticFrames() {
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2Check()), [0x43, 0x55, 0xAA, 0x42] as [UInt8])
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2Init()), [0x53, 0x55, 0xAA, 0x52] as [UInt8])
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2LowPower()), [0x57, 0x55, 0xAA, 0x56] as [UInt8])
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2Unbind()), [0x58, 0x55, 0xAA, 0x57] as [UInt8])
    }

    func testParseLivePushRecord() {
        let frame = AnytimeCtFrames.parseCt2GlucoseRecord(hex("4400001a0907143b008400151d64d7"))
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.record.glucoseId, 0)
        XCTAssertEqual(frame!.record.iwNa, 13.2, accuracy: 0.01)
        XCTAssertEqual(frame!.record.ibNa, 2.1, accuracy: 0.01)
        XCTAssertEqual(frame!.record.temperatureC, 29, accuracy: 0.01)
        XCTAssertFalse(frame!.isHistorical)
        XCTAssertEqual(frame!.batteryPercent, 100)
    }

    func testParseLivePullResponse() {
        let frame = AnytimeCtFrames.parseCt2GlucoseRecord(hex("47000e1a0907152a008100169efff2"))
        XCTAssertNotNil(frame)
        XCTAssertEqual(frame!.record.glucoseId, 14)
        XCTAssertTrue(frame!.isHistorical)
        XCTAssertNil(frame!.batteryPercent)
    }

    func testChecksumRejectsCorruptedFrame() {
        XCTAssertNil(AnytimeCtFrames.parseCt2GlucoseRecord(hex("4400001a0907143b008400151d64d8")))
    }

    func testRejectsWrongSizeAndOpcode() {
        XCTAssertNil(AnytimeCtFrames.parseCt2GlucoseRecord(hex("4400001a0907143b008400151d64")))
        XCTAssertNil(AnytimeCtFrames.parseCt2GlucoseRecord(hex("4400001a0907143b008400151d64d700")))
        var bytes = hex("4400001a0907143b008400151d64d7")
        bytes[0] = 0x45
        bytes[bytes.count - 1] = AnytimeCtFrames.sum(bytes, from: 0, to: bytes.count - 2)
        XCTAssertNil(AnytimeCtFrames.parseCt2GlucoseRecord(bytes))
    }

    func testParseCheckResponseMatchesLiveCapture() {
        let r = AnytimeCtFrames.parseCt2CheckResponse(hex("43008200171c645c"))
        XCTAssertNotNil(r)
        XCTAssertEqual(r!.iwNa, 13.0, accuracy: 0.01)
        XCTAssertEqual(r!.ibNa, 2.3, accuracy: 0.01)
        XCTAssertEqual(r!.temperatureC, 28.0, accuracy: 0.01)
        XCTAssertEqual(r!.powerByte, 100)
        XCTAssertTrue(r!.passed)
    }

    func testCheckResponseLowPowerFails() {
        var bytes = hex("43008200171c645c")
        bytes[6] = 0x10
        bytes[bytes.count - 1] = AnytimeCtFrames.sum(bytes, from: 0, to: bytes.count - 2)
        XCTAssertFalse(AnytimeCtFrames.parseCt2CheckResponse(bytes)!.passed)
    }

    func testTemperatureDecode() {
        XCTAssertEqual(AnytimeCtFrames.decodeCt2Temperature(0x9C), 28.5, accuracy: 0.01)
        XCTAssertEqual(AnytimeCtFrames.decodeCt2Temperature(0x1C), 28.0, accuracy: 0.01)
    }

    func testBuilders() {
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2PullGlucose(id: 14)), [0x55, 0x00, 0x0E, 0x63] as [UInt8])
        XCTAssertEqual([UInt8](AnytimeCtFrames.ct2InputBgMg(mgdl: 100)), [0x08, 0x00, 0x64, 0x6C] as [UInt8])
    }

    func testEndOfHistorySentinelOnlyOnPull() {
        let pull = AnytimeCtFrames.parseCt2GlucoseRecord(hex("47ffff1a0907143b008400151d64d8"))
        XCTAssertTrue(pull!.isHistorical)
        XCTAssertTrue(pull!.isEndOfHistory)
        let push = AnytimeCtFrames.parseCt2GlucoseRecord(hex("44ffff1a0907143b008400151d64d5"))
        XCTAssertFalse(push!.isHistorical)
        XCTAssertFalse(push!.isEndOfHistory)
    }
}

final class AnytimeCt14ModelTests: XCTestCase {
    private let sessionStart: Int64 = 1_788_803_940_000

    private func record(iw: Float, ib: Float = 1.1, temp: Float = 30, id: Int = 0) -> AnytimeRawRecord {
        AnytimeRawRecord(glucoseId: id, ibNa: ib, iwNa: iw, temperatureC: temp)
    }

    func testRawIsCurrentAtSessionStart() {
        XCTAssertEqual(
            AnytimeAlgorithm.ct14RawNa(iwNa: 13.2, sampleTimeMs: sessionStart, sensorStartTimeMs: sessionStart),
            13.2,
            accuracy: 0.0001
        )
    }

    func testRawAddsAgingDrift() {
        let raw = AnytimeAlgorithm.ct14RawNa(iwNa: 11.0, sampleTimeMs: 1_789_377_360_000, sensorStartTimeMs: sessionStart)
        XCTAssertEqual(raw, 13.6547, accuracy: 0.002)
    }

    func testDefaultCalibrationAtSessionStart() {
        let r = AnytimeAlgorithm.computeCt14(
            record: record(iw: 13.2, ib: 2.1, temp: 29),
            sampleTimeMs: sessionStart,
            sensorStartTimeMs: sessionStart
        )
        XCTAssertEqual(r.mmol, 5.9208, accuracy: 0.001)
    }

    func testDefaultCalibrationWithAging() {
        let r = AnytimeAlgorithm.computeCt14(
            record: record(iw: 11.0),
            sampleTimeMs: 1_789_377_360_000,
            sensorStartTimeMs: sessionStart
        )
        XCTAssertEqual(r.mmol, 6.1936, accuracy: 0.002)
    }

    func testIbAndTemperatureDoNotChangeTheReading() {
        let a = AnytimeAlgorithm.computeCt14(
            record: record(iw: 11, ib: 1.0),
            sampleTimeMs: sessionStart,
            sensorStartTimeMs: sessionStart
        )
        let b = AnytimeAlgorithm.computeCt14(
            record: record(iw: 11, ib: 1.1),
            sampleTimeMs: sessionStart,
            sensorStartTimeMs: sessionStart
        )
        XCTAssertEqual(a.mmol, b.mmol, accuracy: 0.0001)
        let cold = AnytimeAlgorithm.computeCt14(
            record: record(iw: 12, temp: 20),
            sampleTimeMs: sessionStart,
            sensorStartTimeMs: sessionStart
        )
        let warm = AnytimeAlgorithm.computeCt14(
            record: record(iw: 12, temp: 38),
            sampleTimeMs: sessionStart,
            sensorStartTimeMs: sessionStart
        )
        XCTAssertEqual(cold.mmol, warm.mmol, accuracy: 0.0001)
    }
}

final class AnytimeFamilyTests: XCTestCase {
    func testResolveCt14() {
        let e = AnytimeFamilyTable.resolve("SN08TEST01")
        XCTAssertEqual(e.family, .ct2)
        XCTAssertEqual(e.algorithm, 1)
        XCTAssertEqual(e.endNumber, 6720)
    }

    func testResolveCt4() {
        let e = AnytimeFamilyTable.resolve("SN87xxxx")
        XCTAssertEqual(e.family, .ct4)
        XCTAssertEqual(e.algorithm, 10)
        XCTAssertEqual(e.endNumber, 7220)
    }

    func testResolveCt5() {
        let e = AnytimeFamilyTable.resolve("Anytime 1234")
        XCTAssertEqual(e.family, .ct5)
        XCTAssertEqual(e.algorithm, 11)
    }

    func testResolveUnknown() {
        XCTAssertEqual(AnytimeFamilyTable.resolve("XX").family, .unknown)
        XCTAssertEqual(AnytimeFamilyTable.resolve(nil).family, .unknown)
    }
}
