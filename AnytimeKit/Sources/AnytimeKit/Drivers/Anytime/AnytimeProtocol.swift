import CoreBluetooth
import Foundation

enum AnytimeProtocol {
    static let serviceUUID = CBUUID(string: "00001000-1212-efde-1523-785feabcd123")
    static let notifyCharUUID = CBUUID(string: "00001001-1212-efde-1523-785feabcd123")
    static let writeCharUUID = CBUUID(string: "00001002-1212-efde-1523-785feabcd123")

    static let legacyServiceUUID = CBUUID(string: "FFF0")
    static let legacyNotifyUUID = CBUUID(string: "FFF2")
    static let legacyWriteUUID = CBUUID(string: "FFF1")

    static let cccdUUID = CBUUID(string: "2902")

    static let tempIntOffset = 40

    static let txVersion: UInt8 = 0x01
    static let txSetDate: UInt8 = 0x03
    static let txCheck: UInt8 = 0x05
    static let txInit: UInt8 = 0x06
    static let txPullGlucose: UInt8 = 0x08
    static let txInputBgMg: UInt8 = 0x09
    static let txUnbind: UInt8 = 0x0A
    static let txInputKR: UInt8 = 0x0B
    static let txFetchComputed: UInt8 = 0x0C
    static let txLowPower: UInt8 = 0x0F
    static let txReset: UInt8 = 0x11
    static let txTransmitterFormal: UInt8 = 0x20

    static let rxVersion: UInt8 = 0x01
    static let rxSetDateAckA: UInt8 = 0x03
    static let rxSetDateAckB: UInt8 = 0x04
    static let rxCheck: UInt8 = 0x05
    static let rxInit: UInt8 = 0x06
    static let rxPushGlucose: UInt8 = 0x07
    static let rxPullGlucose: UInt8 = 0x08
    static let rxInputBgAck: UInt8 = 0x09
    static let rxUnbindAck: UInt8 = 0x0A
    static let rxInputKRAck: UInt8 = 0x0B
    static let rxComputedGlucose: UInt8 = 0x0C

    static let rawRecordSize = 9
    static let rawRecordContinuationSize = 8
    static let computedRecordSize = 19

    static let knownPrefixes = [
        "SN04", "SN06", "SN08", "SN12", "SN16", "SN17", "SN18", "SN20",
        "SN22", "SN26", "SN27", "SN28", "SN29", "SN30", "SN32", "SN36",
        "SN38", "SN40", "SN42", "SN43", "SN46", "SN47", "SN48", "SN50",
        "SN52", "SN56", "SN58", "SN60", "SN62", "SN66", "SN68", "SN70",
        "SN72", "SN76", "SN78", "SN80", "SN82", "SN86", "SN87", "SN88",
        "SN90", "SN96", "SN98", "Anytime"
    ]

    static func isAnytimeDevice(name: String?) -> Bool {
        guard let name = name, name.count >= 4 else { return false }
        let upper = name.uppercased()
        return knownPrefixes.contains(where: { upper.hasPrefix($0.uppercased()) })
    }
}

struct AnytimeRawRecord: Equatable {
    let glucoseId: Int
    let ibNa: Float
    let iwNa: Float
    let temperatureC: Float
}

struct AnytimeCheckStatus {
    let sensorAgeReadings: Int
    let workingElectrodeCurrentNa: Float
    let batteryVolts: Float
    let isHealthy: Bool
}

struct AnytimeComputedRecord {
    let glucoseId: Int
    let ibNa: Float
    let iwNa: Float
    let temperatureC: Float
    let gluMgdl: Int
    let errorCode: Int
    let trend: Int
}

extension AnytimeProtocol {
    static func buildSetDate() -> Data {
        let now = Date()
        let cal = Calendar.current
        let year = cal.component(.year, from: now) - 1900
        let month = cal.component(.month, from: now)
        let day = cal.component(.day, from: now)
        let hour = cal.component(.hour, from: now)
        let minute = cal.component(.minute, from: now)
        let second = cal.component(.second, from: now)
        return Data([
            txSetDate,
            UInt8(year & 0xFF),
            UInt8(month & 0xFF),
            UInt8(day & 0xFF),
            UInt8(hour & 0xFF),
            UInt8(minute & 0xFF),
            UInt8(second & 0xFF)
        ])
    }

    static func buildVersion() -> Data {
        Data([txVersion])
    }

    static func buildCheck() -> Data {
        Data([txCheck])
    }

    static func buildInit() -> Data {
        Data([txInit])
    }

    static func buildPullGlucose(nextId: Int) -> Data {
        let id = UInt16(nextId & 0xFFFF)
        return Data([txPullGlucose, UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF)])
    }

    static func buildInputBgMg(mgdl: Int) -> Data {
        let tenths = Int(roundf((Float(mgdl) / 18.0) * 10.0))
        let intPart = tenths / 10
        let fracPart = tenths - intPart * 10
        return Data([txInputBgMg, UInt8(intPart & 0xFF), UInt8(fracPart & 0xFF)])
    }

    static func buildInputKR(k: Float, r: Float) -> Data {
        let kInt = Int(k)
        let kFrac = Int(roundf((k - Float(kInt)) * 10.0))
        let rInt = Int(r)
        let rFrac = Int(roundf((r - Float(rInt)) * 10.0))
        return Data([
            txInputKR,
            UInt8(kInt & 0xFF),
            UInt8(kFrac & 0xFF),
            UInt8(rInt & 0xFF),
            UInt8(rFrac & 0xFF)
        ])
    }

    static func buildReset() -> Data {
        Data([txReset])
    }

    static func buildUnbind() -> Data {
        Data([txUnbind])
    }

    static func buildFetchComputed(nextId: Int) -> Data {
        let id = UInt16(nextId & 0xFFFF)
        return Data([txFetchComputed, UInt8(id & 0xFF), UInt8((id >> 8) & 0xFF)])
    }

    static func parseRawRecords(_ data: Data) -> [AnytimeRawRecord] {
        let bytes = [UInt8](data)
        guard bytes.count >= rawRecordSize else { return [] }
        let opcode = bytes[0]
        guard opcode == rxPushGlucose || opcode == rxPullGlucose else { return [] }

        var records: [AnytimeRawRecord] = []
        var offset = 1
        var index = 0

        while offset + rawRecordContinuationSize <= bytes.count {
            let base = offset
            let idLo = Int(bytes[base] & 0xFF)
            let idHi = Int(bytes[base + 1] & 0xFF)
            let ibInt = Int(bytes[base + 2] & 0xFF)
            let ibFrac = Int(bytes[base + 3] & 0xFF)
            let iwInt = Int(bytes[base + 4] & 0xFF)
            let iwFrac = Int(bytes[base + 5] & 0xFF)
            let tPlus40 = Int(bytes[base + 6] & 0xFF)
            let tFrac = Int(bytes[base + 7] & 0xFF)

            let glucoseId = idLo | (idHi << 8)
            let ib = Float(ibInt) + Float(ibFrac) / 100.0
            let iw = Float(iwInt) + Float(iwFrac) / 100.0
            let temperature = Float(tPlus40 - tempIntOffset) + Float(tFrac) / 100.0

            records.append(AnytimeRawRecord(glucoseId: glucoseId, ibNa: ib, iwNa: iw, temperatureC: temperature))
            offset += rawRecordContinuationSize
            index += 1
        }
        return records
    }

    static func parseComputedRecord(_ data: Data) -> AnytimeComputedRecord? {
        let bytes = [UInt8](data)
        guard bytes.count >= computedRecordSize else { return nil }
        guard bytes[0] == rxComputedGlucose else { return nil }

        let idLo = Int(bytes[1] & 0xFF)
        let idHi = Int(bytes[2] & 0xFF)
        let ibInt = Int(bytes[5] & 0xFF)
        let ibFrac = Int(bytes[6] & 0xFF)
        let iwInt = Int(bytes[7] & 0xFF)
        let iwFrac = Int(bytes[8] & 0xFF)
        let tPlus40 = Int(bytes[9] & 0xFF)
        let tFrac = Int(bytes[10] & 0xFF)
        let gluInt = Int(bytes[11] & 0xFF)
        let gluFrac = Int(bytes[12] & 0xFF)
        let error = Int(bytes[15] & 0xFF)
        let trend = Int(bytes[16] & 0xFF)

        return AnytimeComputedRecord(
            glucoseId: idLo | (idHi << 8),
            ibNa: Float(ibInt) + Float(ibFrac) / 100.0,
            iwNa: Float(iwInt) + Float(iwFrac) / 100.0,
            temperatureC: Float(tPlus40 - tempIntOffset) + Float(tFrac) / 100.0,
            gluMgdl: Int((Float(gluInt) + Float(gluFrac) / 100.0) * 18.0 + 0.5),
            errorCode: error,
            trend: trend
        )
    }

    static func parseCheckResponse(_ data: Data) -> AnytimeCheckStatus? {
        let bytes = [UInt8](data)
        guard bytes.count >= 11, bytes[0] == rxCheck else { return nil }

        let ageReadings = Int(bytes[1] & 0xFF) | (Int(bytes[2] & 0xFF) << 8)
        let iwInt = Int(bytes[5] & 0xFF)
        let iwFrac = Int(bytes[6] & 0xFF)
        let batInt = Int(bytes[7] & 0xFF)
        let batFrac = Int(bytes[8] & 0xFF)

        let iwNa = Float(iwInt) + Float(iwFrac) / 100.0
        let batteryVolts = Float(batInt) + Float(batFrac) / 100.0
        let isHealthy = iwNa > 5.0 && batteryVolts > 3.0

        return AnytimeCheckStatus(
            sensorAgeReadings: ageReadings,
            workingElectrodeCurrentNa: iwNa,
            batteryVolts: batteryVolts,
            isHealthy: isHealthy
        )
    }
}

enum AnytimeQrDecoder {
    private static func isValidQRResult(_ k: Float, _ r: Float) -> Bool {
        k > 0 && k < 20 && r > 0 && r < 1000
    }

    static func parseQR(_ qrString: String) -> (k: Float, r: Float)? {
        let cleaned = qrString.trimmingCharacters(in: .whitespacesAndNewlines)

        let parts = cleaned.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        if parts.count >= 2, let k = Float(parts[0]), let r = Float(parts[1]), isValidQRResult(k, r) {
            return (k, r)
        }

        guard let data = cleaned.data(using: .utf8) else { return nil }
        let bytes = [UInt8](data)

        if let result = parseBinaryQR(bytes), isValidQRResult(result.0, result.1) {
            return result
        }

        if let result = parseCompactQR(cleaned), isValidQRResult(result.0, result.1) {
            return result
        }

        return nil
    }

    private static func parseBinaryQR(_ bytes: [UInt8]) -> (Float, Float)? {
        if bytes[0] == 0x55, bytes.count >= 10 {
            var kRaw: UInt16 = 0
            var rRaw: UInt16 = 0
            withUnsafeMutableBytes(of: &kRaw) { ptr in
                ptr[0] = bytes[6]
                ptr[1] = bytes[7]
            }
            withUnsafeMutableBytes(of: &rRaw) { ptr in
                ptr[0] = bytes[8]
                ptr[1] = bytes[9]
            }
            let k = kRaw.bigEndian
            let r = rRaw.bigEndian
            if k > 0, r > 0 {
                return (Float(k) / 100.0, Float(r) / 100.0)
            }
        }
        if bytes.count >= 4 {
            let raw = bytes.withUnsafeBytes { $0.load(as: UInt32.self).bigEndian }
            let k = Float((raw >> 16) & 0xFFFF) / 100.0
            let r = Float(raw & 0xFFFF) / 100.0
            if k > 0, r > 0 { return (k, r) }
            return nil
        }
        return nil
    }

    private static func parseCompactQR(_ text: String) -> (Float, Float)? {
        let hex = text.replacingOccurrences(of: "[^0-9A-Fa-f]", with: "", options: .regularExpression)
        guard hex.count >= 8, let raw = UInt32(hex.prefix(8), radix: 16) else { return nil }
        let k = Float((raw >> 16) & 0xFFFF) / 100.0
        let r = Float(raw & 0xFFFF) / 100.0
        if k > 0, r > 0 { return (k, r) }
        return nil
    }
}

extension AnytimeProtocol {
    static func glucoseMgDl(rawIw: Float, k: Float, r: Float) -> Int {
        let kEff = k > 0 ? k : 0.30
        let rEff = r > 0 ? r : 50.0
        let rawMmol = kEff * rawIw + rEff / 100.0
        let mmol = max(rawMmol, 2.2)
        let mgdl = mmol * 18.0
        let clamped = max(17, min(400, mgdl))
        return Int(clamped)
    }
}
