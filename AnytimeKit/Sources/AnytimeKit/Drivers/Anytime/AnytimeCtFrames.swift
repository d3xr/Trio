// Ported from JugglucoNG Common/.../drivers/anytime/AnytimeFrames.kt — CT-14 (CT2) and CT4/CT2.5 framing.
import Foundation

struct AnytimeCt2GlucoseFrame {
    let record: AnytimeRawRecord
    let isHistorical: Bool
    let batteryPercent: Int?
    let isEndOfHistory: Bool
}

struct AnytimeCt2CheckResult {
    let iwNa: Float
    let ibNa: Float
    let temperatureC: Float
    let powerByte: Int
    let passed: Bool
}

struct AnytimeWideCheckStatus {
    enum Failure { case malformed, lowBattery }
    let sensorAgeReadings: Int
    let workingElectrodeCurrentNa: Float
    let batteryVolts: Float
    let isHealthy: Bool
    let failure: Failure?
}

enum AnytimeCtFrames {
    // ---- opcodes (CT2 ASCII-letter family) ----
    static let txCt2Version: UInt8 = 0x03
    static let txCt2Handshake: UInt8 = 0x48
    static let txCt2SetDate: UInt8 = 0x54
    static let txCt2Init: UInt8 = 0x53
    static let txCt2Check: UInt8 = 0x43
    static let txCt2LowPower: UInt8 = 0x57
    static let txCt2Restore: UInt8 = 0x52
    static let txCt2Unbind: UInt8 = 0x58
    static let txCt2PullGlucose: UInt8 = 0x55
    static let txCt2InputBgMg: UInt8 = 0x08
    static let rxCt2HandshakeAck: UInt8 = 0x48
    static let rxCt2SetDateAck: UInt8 = 0x54
    static let rxCt2InitAck: UInt8 = 0x53
    static let rxCt2RestoreReply: UInt8 = 0x52
    static let rxCt2LowPowerAck: UInt8 = 0x57
    static let rxCt2Check: UInt8 = 0x43
    static let rxCt2PushGlucose: UInt8 = 0x44
    static let rxCt2PullResponse: UInt8 = 0x47
    static let rxUnbindAckGeneric: UInt8 = 0x58

    static let rawRecordSize = 9
    static let wideRawRecordSize = 11
    static let wideRawSeriesChunkSize = 6
    static let tempIntOffset = 40

    // ---- integrity ----

    static func sum(_ bytes: [UInt8], from: Int = 0, to: Int? = nil) -> UInt8 {
        let end = to ?? (bytes.count - 2)
        var acc = 0
        var i = from
        while i <= end, i < bytes.count {
            acc += Int(bytes[i])
            i += 1
        }
        return UInt8(acc & 0xFF)
    }

    static func verifySum(_ bytes: [UInt8]) -> Bool {
        if bytes.count < 2 { return false }
        return bytes[bytes.count - 1] == sum(bytes, from: 0, to: bytes.count - 2)
    }

    private static func withSum(_ values: [Int]) -> [UInt8] {
        var frame = values.map { UInt8($0 & 0xFF) }
        frame.append(sum(frame, from: 0, to: frame.count - 1))
        return frame
    }

    // ---- CT2 builders ----

    static func ct2Version() -> Data { Data([txCt2Version]) }

    static func ct2Handshake(deviceName: String) -> Data {
        let name = [UInt8](deviceName.utf8)
        var frame = [UInt8](repeating: 0, count: 2 + name.count)
        frame[0] = txCt2Handshake
        for (i, b) in name.enumerated() { frame[1 + i] = b }
        frame[frame.count - 1] = sum(frame, from: 0, to: frame.count - 2)
        return Data(frame)
    }

    static func ct2SetDate(year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int) -> Data {
        let y = year & 0xFFFF
        return Data(withSum([
            Int(txCt2SetDate),
            (y >> 8) & 0xFF,
            y & 0xFF,
            month,
            day,
            hour,
            minute,
            second
        ]))
    }

    static func ct2Init() -> Data { Data([0x53, 0x55, 0xAA, 0x52]) }
    static func ct2Check() -> Data { Data([0x43, 0x55, 0xAA, 0x42]) }
    static func ct2LowPower() -> Data { Data([0x57, 0x55, 0xAA, 0x56]) }
    /// Reconnect handshake: the sensor answers with its own clock. Poctech sends this instead
    /// of C/T/S on every session after the first.
    static func ct2Restore() -> Data { Data([0x52, 0x55, 0xAA, 0x51]) }
    static func ct2Unbind() -> Data { Data([0x58, 0x55, 0xAA, 0x57]) }

    /// {0x55, idHi, idLo, sum}
    static func ct2PullGlucose(id: Int) -> Data {
        let v = id & 0xFFFF
        return Data(withSum([Int(txCt2PullGlucose), (v >> 8) & 0xFF, v & 0xFF]))
    }

    /// {0x08, mgdlHi, mgdlLo, sum} — fingerstick reference BG, mg/dL big-endian.
    static func ct2InputBgMg(mgdl: Int) -> Data {
        let v = mgdl & 0xFFFF
        return Data(withSum([Int(txCt2InputBgMg), (v >> 8) & 0xFF, v & 0xFF]))
    }

    // ---- CT2.5 / CT3A / CT4 summed builders ----

    static func checkSummed() -> Data { Data(withSum([0x05, 0x55, 0xAA])) }
    static func initSummed() -> Data { Data(withSum([0x06, 0x55, 0xAA])) }
    static func lowPowerSummed() -> Data { Data(withSum([0x0F, 0x55, 0xAA])) }
    static func resetSummed() -> Data { Data(withSum([0x11, 0x55, 0xAA])) }
    static func transmitterFormalSummed() -> Data { Data(withSum([0x20, 0x55, 0xAA])) }

    /// {0x03, year−1900, month+1, day, hour, minute, second, sum} — CT2.5/CT3/CT4 clock update.
    ///
    /// Ported from JugglucoNG `AnytimeFrames.Builders.setDateSummed`, which is this layout plus
    /// the trailing checksum. It is the first frame after a healthy check and it is sent without
    /// waiting for an answer: some CT4 transmitters never ACK it, and waiting is what used to
    /// make the official app disconnect just before the next push.
    static func setDateSummed(now: Date = Date(), calendar: Calendar = .current) -> Data {
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: now)
        return Data(withSum([
            0x03,
            (c.year ?? 2026) - 1900,
            c.month ?? 1,
            c.day ?? 1,
            c.hour ?? 0,
            c.minute ?? 0,
            c.second ?? 0
        ]))
    }

    /// Plain, unsummed variants. Some CT4 transmitters only answer these — see
    /// `tryCt4HandshakeFallback` in JugglucoNG AnytimeBleManager.kt:2388.
    static func checkPlain() -> Data { Data([0x05]) }
    static func transmitterFormalPlain() -> Data { Data([0x20]) }

    /// {0x08, idLo, idHi, sum}
    static func pullGlucoseSummed(nextId: Int) -> Data {
        Data(withSum([0x08, nextId & 0xFF, (nextId >> 8) & 0xFF]))
    }

    /// {0x22, idLo, idHi, count, sum}
    static func pullGlucoseSeriesSummed(nextId: Int, count: Int = 15) -> Data {
        Data(withSum([0x22, nextId & 0xFF, (nextId >> 8) & 0xFF, count & 0xFF]))
    }

    /// {0x15, voltage, 0×9, sum} — CT4 voltage switch (0 = 1V mode, 1 = 2V mode).
    static func modifyVoltage(_ voltage: Int) -> Data {
        var frame = [UInt8](repeating: 0, count: 12)
        frame[0] = 0x15
        frame[1] = UInt8(voltage & 0xFF)
        frame[11] = sum(frame, from: 0, to: 10)
        return Data(frame)
    }

    // ---- CT2 parsers ----

    static func parseCt2GlucoseRecord(_ bytes: [UInt8]) -> AnytimeCt2GlucoseFrame? {
        if bytes.count != 15 { return nil }
        if !verifySum(bytes) { return nil }
        let opcode = bytes[0]
        let isHistorical: Bool
        switch opcode {
        case rxCt2PushGlucose: isHistorical = false
        case rxCt2PullResponse: isHistorical = true
        default: return nil
        }
        let id = u16(bytes[1], bytes[2])
        let iw = Float(u16(bytes[8], bytes[9])) / 10
        let ib = Float(u16(bytes[10], bytes[11])) / 10
        let temperature = decodeCt2Temperature(bytes[12])
        let batteryByte = Int(bytes[13])
        let record = AnytimeRawRecord(glucoseId: id, ibNa: ib, iwNa: iw, temperatureC: temperature)
        return AnytimeCt2GlucoseFrame(
            record: record,
            isHistorical: isHistorical,
            batteryPercent: isHistorical ? nil : batteryByte,
            isEndOfHistory: isHistorical && id == 0xFFFF
        )
    }

    /// CT2 temperature byte: bit 7 set → (b − 128) + 0.5, else b.
    static func decodeCt2Temperature(_ b: UInt8) -> Float {
        let v = Int(b)
        return (v & 0x80) != 0 ? Float((v - 128) & 0xFF) + 0.5 : Float(v)
    }

    /// {0x43,...}: Iw(b1-2 /10), Ib(b3-4 /10), T(b5), power(b6), sum(b7).
    static func parseCt2CheckResponse(_ bytes: [UInt8]) -> AnytimeCt2CheckResult? {
        if bytes.count < 8 { return nil }
        if !verifySum(bytes) { return nil }
        let iw = Float(u16(bytes[1], bytes[2])) / 10
        let ib = Float(u16(bytes[3], bytes[4])) / 10
        let temperature = decodeCt2Temperature(bytes[5])
        let power = Int(bytes[6])
        let tempFail = temperature >= 50
        let powerFail = power < 50
        return AnytimeCt2CheckResult(
            iwNa: iw,
            ibNa: ib,
            temperatureC: temperature,
            powerByte: power,
            passed: !tempFail && !powerFail
        )
    }

    /// {0x52, yy, mm, dd, hh, mi, sum} — the sensor's clock, in reply to `ct2Restore()`.
    static func parseCt2RestoreReply(_ bytes: [UInt8]) -> DateComponents? {
        if bytes.count != 7 || bytes[0] != rxCt2RestoreReply || !verifySum(bytes) { return nil }
        return DateComponents(
            year: 2000 + Int(bytes[1]),
            month: Int(bytes[2]),
            day: Int(bytes[3]),
            hour: Int(bytes[4]),
            minute: Int(bytes[5])
        )
    }

    // ---- CT3 / CT2.5 / CT4 raw records ----

    /// How a record's fields are packed. The two layouts disagree about the current by a factor
    /// of ~2 for the same bytes, so guessing wrong does not degrade the reading, it invents one.
    enum RecordLayout {
        /// 9 bytes: id, then Ib and Iw as int+frac over one byte each.
        case legacy
        /// 11 bytes: id, then Ib and Iw as unsigned big-endian shorts / 100 nA.
        case wide
    }

    /// Which layout a single-record frame uses, decided by the frame rather than by the family
    /// name.
    ///
    /// Both layouts end in a single checksum byte covering everything before it, so the checksum
    /// proves the frame is intact but cannot tell the layouts apart — it has to. The length can:
    /// a wide record is 11 bytes plus that checksum, a legacy one 9 plus it. The same holds for
    /// concatenated records (11k+1 against 9k+1), which only collide at 100 bytes — nine wide
    /// records against eleven legacy ones.
    ///
    /// Returns `nil` for anything that is not an intact single-record frame, so a truncated
    /// notification is never read as a different layout.
    static func detectRecordLayout(_ bytes: [UInt8]) -> RecordLayout? {
        guard let opcode = bytes.first, opcode == 0x07 || opcode == 0x08 else { return nil }
        guard verifySum(bytes) else { return nil }
        let payload = bytes.count - 1
        if payload % wideRawRecordSize == 0 { return .wide }
        if payload % rawRecordSize == 0 { return .legacy }
        return nil
    }

    /// Legacy 9-byte records (opcode + 8 bytes each), CT3 push/pull.
    static func parseRawRecords(_ bytes: [UInt8]) -> [AnytimeRawRecord] {
        if bytes.count < rawRecordSize { return [] }
        if bytes[0] != 0x07, bytes[0] != 0x08 { return [] }
        var out: [AnytimeRawRecord] = []
        var offset = 1
        var index = 0
        while offset + 8 <= bytes.count {
            let base = offset
            let idLo = Int(bytes[base])
            let idHi = Int(bytes[base + 1])
            let ibInt = Int(bytes[base + 2])
            let ibFrac = Int(bytes[base + 3])
            let iwInt = Int(bytes[base + 4])
            let iwFrac = Int(bytes[base + 5])
            let tPlus40 = Int(bytes[base + 6])
            let tFrac = Int(bytes[base + 7])
            out.append(AnytimeRawRecord(
                glucoseId: idLo | (idHi << 8),
                ibNa: Float(ibInt) + Float(ibFrac) / 100,
                iwNa: Float(iwInt) + Float(iwFrac) / 100,
                temperatureC: Float(tPlus40 - tempIntOffset) + Float(tFrac) / 100
            ))
            offset += 8
            index += 1
        }
        return out
    }

    /// CT2.5/CT3A/CT4 11-byte records: Ib/Iw are unsigned big-endian shorts /100.
    static func parseWideRawRecords(_ bytes: [UInt8]) -> [AnytimeRawRecord] {
        if bytes.count < wideRawRecordSize { return [] }
        if bytes[0] != 0x07, bytes[0] != 0x08 { return [] }
        var out: [AnytimeRawRecord] = []
        var offset = 0
        var index = 0
        while offset + wideRawRecordSize <= bytes.count {
            let opcode = bytes[offset]
            if opcode != 0x07 && opcode != 0x08 { break }
            let idLo = Int(bytes[offset + 1])
            let idHi = Int(bytes[offset + 2])
            let isPlaceholder = (offset + 10 < bytes.count)
                && (3 ... 10).allSatisfy { Int(bytes[offset + $0]) == 0xFF }
            if isPlaceholder { break }
            let ibRaw = (Int(bytes[offset + 3]) << 8) | Int(bytes[offset + 4])
            let iwRaw = (Int(bytes[offset + 5]) << 8) | Int(bytes[offset + 6])
            let tPlus40 = Int(bytes[offset + 7])
            let tFrac = Int(bytes[offset + 8])
            let temperature = Float(tPlus40 - tempIntOffset) + Float(tFrac) / 100
            if temperature < -10 || temperature > 60 || ibRaw >= 0xFFF0 || iwRaw >= 0xFFF0 { break }
            out.append(AnytimeRawRecord(
                glucoseId: idLo | (idHi << 8),
                ibNa: Float(ibRaw) / 100,
                iwNa: Float(iwRaw) / 100,
                temperatureC: temperature
            ))
            offset += wideRawRecordSize
            index += 1
        }
        return out
    }

    /// `{0x22, startIdLo, startIdHi, N×[ibHi,ibLo,iwHi,iwLo,t+40,tFrac], sum}` and the
    /// legacy 0x0D dump with the same payload layout.
    static func parseWideRawSeriesRecords(_ bytes: [UInt8]) -> [AnytimeRawRecord] {
        guard let opcode = bytes.first else { return [] }
        if bytes.count < 4 || (opcode != 0x22 && opcode != 0x0D) || !verifySum(bytes) { return [] }
        let startId = Int(bytes[1]) | (Int(bytes[2]) << 8)
        let payloadEnd = bytes.count - 1
        if payloadEnd <= 3 { return [] }
        let chunkCount = (payloadEnd - 3) / wideRawSeriesChunkSize
        var out: [AnytimeRawRecord] = []
        for i in 0 ..< chunkCount {
            let o = 3 + i * wideRawSeriesChunkSize
            let ibRaw = u16(bytes[o], bytes[o + 1])
            let iwRaw = u16(bytes[o + 2], bytes[o + 3])
            let tPlus40 = Int(bytes[o + 4])
            let tFrac = Int(bytes[o + 5])
            let temperature = Float(tPlus40 - tempIntOffset) + Float(tFrac) / 100
            if ibRaw >= 0xFFF0 || iwRaw >= 0xFFF0 || temperature < -20 || temperature > 80 { break }
            out.append(AnytimeRawRecord(
                glucoseId: startId + i,
                ibNa: Float(ibRaw) / 100,
                iwNa: Float(iwRaw) / 100,
                temperatureC: temperature
            ))
        }
        return out
    }

    /// CT2.5/CT3A/CT4 check response (opcode 0x05), ≥12 bytes.
    static func parseCheckResponse(_ bytes: [UInt8], lowBatteryThresholdVolts: Float) -> AnytimeWideCheckStatus {
        if bytes.count < 12 || bytes[0] != 0x05 {
            return AnytimeWideCheckStatus(
                sensorAgeReadings: 0,
                workingElectrodeCurrentNa: 0,
                batteryVolts: 0,
                isHealthy: false,
                failure: .malformed
            )
        }
        let field23 = (Int(bytes[2]) << 8) | Int(bytes[3])
        let checkCurrent = Float(field23) / 100
        let diagCurrent = Float(Int(bytes[6])) + Float(Int(bytes[7])) / 100
        let iw: Float = (0.5 ... 80).contains(diagCurrent) ? diagCurrent
            : ((0.5 ... 80).contains(checkCurrent) ? checkCurrent : 0)
        let volts = Float(Int(bytes[9])) + Float(Int(bytes[10])) / 100
        let failure: AnytimeWideCheckStatus.Failure? = (volts > 0 && volts < lowBatteryThresholdVolts) ? .lowBattery : nil
        return AnytimeWideCheckStatus(
            sensorAgeReadings: field23,
            workingElectrodeCurrentNa: iw,
            batteryVolts: volts,
            isHealthy: failure == nil || failure == .lowBattery,
            failure: failure
        )
    }

    static func batteryPercent(volts: Float, lowThresholdVolts: Float) -> Int {
        if volts <= 0 { return -1 }
        let span = 4.2 - lowThresholdVolts
        if span <= 0 { return -1 }
        let pct = ((volts - lowThresholdVolts) / span) * 100
        return Int(pct.rounded(.towardZero)).clamped(to: 0 ... 100)
    }

    private static func u16(_ hi: UInt8, _ lo: UInt8) -> Int { (Int(hi) << 8) | Int(lo) }
}

private extension Int {
    func clamped(to range: ClosedRange<Int>) -> Int { Swift.max(range.lowerBound, Swift.min(range.upperBound, self)) }
}
