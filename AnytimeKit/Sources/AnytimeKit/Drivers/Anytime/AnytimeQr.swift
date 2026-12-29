// AnytimeQr.swift — Pure-Swift QR-code calibration parser.
//
// Ported from Trio (the original Trio port), itself ported from
// JugglucoNG AnytimeQr.kt, which restores these regex formats from the vendor's
// libalgorithm-jni.so .rodata section — they match the official Yuwell 1.3.2 scanner app,
// not a guess. Three code shapes are parsed: a factory calibration QR (formats A/B/C/D +
// a 21-char "trailing K/R" variant + a 7-char manual code), and a GS1/UDI product label,
// which carries no K/R and must never be fed to the algorithm as if it were a calibration.
import Foundation

struct AnytimeQrCalibration: Equatable {
    enum Format: Equatable { case a, b, c, d, manual, udi }

    let rawQr: String
    let format: Format
    let k: Float
    let r: Float
    let lifeTime: Int
    let productMonth: Int
    let productYear: Int
    let electrodeType: String
    let electrodeTecNo: String
    let enzymeTecNo: String
    let membraneTecNo: String
    let marketNo: String
    let serialNo: String
    let sensorNo: String
    let unitOrder: Int
    let voltageFlag: Int
    let calibrationCount: Int

    var isFactoryCalibration: Bool { format != .udi && k > 0 && r > 0 }
}

/// How a scanned Anytime code reads, for onboarding UI that must validate without applying it:
/// `submitFactoryQR` would set K/R as a side effect of every keystroke.
public enum AnytimeQrCheck: Equatable, Sendable {
    /// Decoded a factory calibration (K/R usable).
    case calibration(k: Float, r: Float)
    /// Parsed, but it is a GS1/UDI product label rather than a calibration code.
    case productLabel
    /// Not an Anytime code at all.
    case unrecognized
}

public enum AnytimeQr {
    /// Classify a scanned string without changing any state.
    public static func check(_ raw: String) -> AnytimeQrCheck {
        guard let parsed = parse(raw) else { return .unrecognized }
        return parsed.isFactoryCalibration ? .calibration(k: parsed.k, r: parsed.r) : .productLabel
    }

    static let defaultRatedLifetimeDays = 16

    private static let monthPattern = "(0[1-9]|[1-9][0-9]|[A-Z][1-9A-Z])"
    private static let threeDigitPattern = "(00[1-9]|0[1-9][0-9]|[1-9][0-9][0-9])"

    private static let patternA = try! NSRegularExpression(
        pattern: "^([A-Z0-9])([0-9])\(monthPattern)\(threeDigitPattern)\(threeDigitPattern)([0-9]{5})([0-9A-Z]{3})$"
    )
    private static let patternB = try! NSRegularExpression(
        pattern: "^([1-3])([1-9])([A-Z0-9])([0-9])\(monthPattern)\(threeDigitPattern)\(threeDigitPattern)([0-9]{6})([0-9A-Z]{3})$"
    )
    private static let patternC = try! NSRegularExpression(
        pattern: "^([A-C])([1-9])([A-Z0-9])([0-9])\(monthPattern)\(threeDigitPattern)\(threeDigitPattern)([0-9]{5})([0-9A-HJ-NP-Z])([0-9A-Z]{3})$"
    )
    private static let patternD = try! NSRegularExpression(
        pattern: "^([1-9A-ZABDEFYTSRQ])([1-9])([A-Z0-9])([0-9])\(monthPattern)\(threeDigitPattern)\(threeDigitPattern)([0-9]{6})([0-9A-Z]{3})$"
    )
    private static let patternManual = try! NSRegularExpression(pattern: "^[A-Z0-9]{7}$")
    private static let patternGs1Udi = try! NSRegularExpression(pattern: "^01(\\d{14})11(\\d{6})17(\\d{6})10(.+)$")

    /// Official `PocDevice.getVoltage()` treats a numeric first QR character as voltage
    /// mode 0. A non-numeric first character selects mode 1. The character's value itself
    /// is ignored.
    static func inferVoltageFlag(_ qr: String?) -> Int {
        guard let first = qr?.trimmingCharacters(in: .whitespacesAndNewlines).first else { return 0 }
        return first.isNumber ? 0 : 1
    }

    /// Parse a QR string into a calibration record. Factory calibration QRs return decoded
    /// K/R values. GS1/UDI product labels return metadata-only records with linear-fallback
    /// defaults (`k = 0.30, r = 50`) — never a decoded calibration.
    static func parse(_ qr: String?) -> AnytimeQrCalibration? {
        guard let trimmed = qr?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
              !trimmed.isEmpty
        else { return nil }

        if let result = parseTrailingKrFactoryCode(trimmed) { return result }
        if let m = firstMatch(patternA, in: trimmed) { return parseFormatA(trimmed, m) }
        if let m = firstMatch(patternB, in: trimmed) { return parseFormatB(trimmed, m) }
        if let m = firstMatch(patternC, in: trimmed) { return parseFormatC(trimmed, m) }
        if let m = firstMatch(patternD, in: trimmed) { return parseFormatD(trimmed, m) }
        if let result = parseManual(trimmed) { return result }
        if let result = parseGs1Udi(trimmed) { return result }
        return nil
    }

    // MARK: - Regex helper

    private static func firstMatch(_ regex: NSRegularExpression, in text: String) -> [String]? {
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range) else { return nil }
        var groups: [String] = []
        for i in 1 ..< match.numberOfRanges {
            guard let r = Range(match.range(at: i), in: text) else { groups.append("")
                continue }
            groups.append(String(text[r]))
        }
        return groups
    }

    // MARK: - Trailing K/R factory code (21 chars, observed format — Format.c)

    private static func parseTrailingKrFactoryCode(_ qr: String) -> AnytimeQrCalibration? {
        guard qr.count == 21, let first = qr.first, ("A" ... "C").contains(first) else { return nil }
        let chars = Array(qr)
        let kDigits = String(chars[13 ..< 16])
        let rDigits = String(chars[16 ..< 18])
        guard kDigits.allSatisfy(\.isNumber), rDigits.allSatisfy(\.isNumber) else { return nil }
        guard let k = Float("\(kDigits.first!).\(kDigits.dropFirst())"), k > 0 else { return nil }
        guard let r = Float("\(rDigits.first!).\(rDigits.dropFirst())"), r > 0 else { return nil }

        return AnytimeQrCalibration(
            rawQr: qr, format: .c, k: k, r: r,
            lifeTime: inferLifeTimeDays(String(chars.suffix(3))),
            productMonth: Int(String(chars[4 ..< 6])) ?? 0,
            productYear: 2000 + (chars[1].wholeNumberValue ?? 0) + 10,
            electrodeType: String(chars[2]),
            electrodeTecNo: String(chars[4 ..< 6]),
            enzymeTecNo: kDigits,
            membraneTecNo: rDigits,
            marketNo: String(chars.suffix(3)),
            serialNo: String(chars[7 ..< 13]),
            sensorNo: String(chars.prefix(2)),
            unitOrder: 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: chars[3].wholeNumberValue ?? 0
        )
    }

    // MARK: - Formats A/B/C/D

    private static func parseFormatA(_ qr: String, _ m: [String]) -> AnytimeQrCalibration {
        // Groups: 1=electrodeType, 2=year, 3=month, 4=K, 5=R, 6=serial, 7=marketNo
        let electrodeType = m[0]
        let yearChar = m[1]
        let month = m[2]
        let kRaw = Int(m[3]) ?? 0
        let rRaw = Int(m[4]) ?? 0
        let serial = m[5]
        let marketNo = m[6]
        return AnytimeQrCalibration(
            rawQr: qr, format: .a, k: Float(kRaw) / 100, r: Float(rRaw) / 10,
            lifeTime: inferLifeTimeDays(marketNo),
            productMonth: parseMonth(month),
            productYear: 2000 + (Int(yearChar) ?? 0) + 10,
            electrodeType: electrodeType,
            electrodeTecNo: month,
            enzymeTecNo: m[3],
            membraneTecNo: m[6],
            marketNo: marketNo,
            serialNo: serial,
            sensorNo: String(qr.prefix(2)),
            unitOrder: electrodeType.first?.wholeNumberValue ?? 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: 0
        )
    }

    private static func parseFormatB(_ qr: String, _ m: [String]) -> AnytimeQrCalibration {
        // Groups: 1=unitOrder, 2=year, 3=electrodeType, 4=productMonthDigit,
        //         5=month, 6=K, 7=R, 8=serial(6), 9=marketNo(3)
        let unit = m[0]
        let year = m[1]
        let electrodeType = m[2]
        let productMonthDigit = m[3]
        let month = m[4]
        let kRaw = Int(m[5]) ?? 0
        let rRaw = Int(m[6]) ?? 0
        let serial = m[7]
        let marketNo = m[8]
        return AnytimeQrCalibration(
            rawQr: qr, format: .b, k: Float(kRaw) / 100, r: Float(rRaw) / 10,
            lifeTime: inferLifeTimeDays(marketNo),
            productMonth: parseMonth(month),
            productYear: 2000 + (Int(year) ?? 0) + 10,
            electrodeType: electrodeType,
            electrodeTecNo: month,
            enzymeTecNo: m[5],
            membraneTecNo: m[6],
            marketNo: marketNo,
            serialNo: serial,
            sensorNo: String(qr.prefix(2)),
            unitOrder: unit.first?.wholeNumberValue ?? 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: Int(productMonthDigit) ?? 0
        )
    }

    private static func parseFormatC(_ qr: String, _ m: [String]) -> AnytimeQrCalibration {
        // Groups: 1=unit, 2=year, 3=electrodeType, 4=productMonthDigit,
        //         5=month, 6=K, 7=R, 8=serial(5), 9=lotChar, 10=marketNo(3)
        let unit = m[0]
        let year = m[1]
        let electrodeType = m[2]
        let productMonthDigit = m[3]
        let month = m[4]
        let kRaw = Int(m[5]) ?? 0
        let rRaw = Int(m[6]) ?? 0
        let serial = m[7] + m[8]
        let marketNo = m[9]
        return AnytimeQrCalibration(
            rawQr: qr, format: .c, k: Float(kRaw) / 100, r: Float(rRaw) / 10,
            lifeTime: inferLifeTimeDays(marketNo),
            productMonth: parseMonth(month),
            productYear: 2000 + (Int(year) ?? 0) + 10,
            electrodeType: electrodeType,
            electrodeTecNo: month,
            enzymeTecNo: m[3],
            membraneTecNo: m[4],
            marketNo: marketNo,
            serialNo: serial,
            sensorNo: String(qr.prefix(2)),
            unitOrder: unit.first?.wholeNumberValue ?? 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: Int(productMonthDigit) ?? 0
        )
    }

    private static func parseFormatD(_ qr: String, _ m: [String]) -> AnytimeQrCalibration {
        let unit = m[0]
        let year = m[1]
        let electrodeType = m[2]
        let productMonthDigit = m[3]
        let month = m[4]
        let kRaw = Int(m[5]) ?? 0
        let rRaw = Int(m[6]) ?? 0
        let serial = m[7]
        let marketNo = m[8]
        return AnytimeQrCalibration(
            rawQr: qr, format: .d, k: Float(kRaw) / 100, r: Float(rRaw) / 10,
            lifeTime: inferLifeTimeDays(marketNo),
            productMonth: parseMonth(month),
            productYear: 2000 + (Int(year) ?? 0) + 10,
            electrodeType: electrodeType,
            electrodeTecNo: month,
            enzymeTecNo: m[5],
            membraneTecNo: m[6],
            marketNo: marketNo,
            serialNo: serial,
            sensorNo: String(qr.prefix(2)),
            unitOrder: unit.first?.wholeNumberValue ?? 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: Int(productMonthDigit) ?? 0
        )
    }

    // MARK: - Manual 7-char code

    private static func parseManual(_ qr: String) -> AnytimeQrCalibration? {
        // patternManual (`^[A-Z0-9]{7}$`) is fully anchored, so a match implies the whole
        // string qualifies — no separate "matches entirely" check needed.
        guard firstMatch(patternManual, in: qr) != nil else { return nil }
        let chars = Array(qr)
        guard let k = Float("\(chars[2]).\(String(chars[3 ..< 5]))"), k > 0 else { return nil }
        guard let r = Float(String(chars[5])), r > 0 else { return nil }
        return AnytimeQrCalibration(
            rawQr: qr, format: .manual, k: k, r: r,
            lifeTime: defaultRatedLifetimeDays,
            productMonth: 0, productYear: 0,
            electrodeType: "", electrodeTecNo: "", enzymeTecNo: "", membraneTecNo: "",
            marketNo: "", serialNo: "",
            sensorNo: String(chars.prefix(2)),
            unitOrder: 0,
            voltageFlag: inferVoltageFlag(qr),
            calibrationCount: 0
        )
    }

    // MARK: - GS1 / UDI product label

    private static func parseGs1Udi(_ qr: String) -> AnytimeQrCalibration? {
        let normalized = normalizeGs1(qr)
        guard let m = firstMatch(patternGs1Udi, in: normalized) else { return nil }
        let gtin = m[0]
        let manufactureDate = m[1]
        let expiryDate = m[2]
        let lot = m[3].components(separatedBy: "\u{1d}").first?.trimmingCharacters(in: .whitespaces) ?? ""

        guard isGs1DateToken(manufactureDate), isGs1DateToken(expiryDate), !lot.isEmpty else { return nil }

        return AnytimeQrCalibration(
            rawQr: qr, format: .udi,
            // The package UDI has no calibration coefficients. These match the
            // computeLinear fallback defaults and must not be pushed as factory K/R.
            k: 0.30, r: 50,
            lifeTime: defaultRatedLifetimeDays,
            productMonth: Int(manufactureDate.dropFirst(2).prefix(2)) ?? 0,
            productYear: 2000 + (Int(manufactureDate.prefix(2)) ?? 0),
            electrodeType: "", electrodeTecNo: "", enzymeTecNo: "", membraneTecNo: "",
            marketNo: lot,
            serialNo: gtin,
            sensorNo: String(gtin.suffix(6)),
            unitOrder: 0,
            voltageFlag: inferVoltageFlag(normalized),
            calibrationCount: 0
        )
    }

    private static func normalizeGs1(_ qr: String) -> String {
        qr.uppercased()
            .replacingOccurrences(of: "(", with: "")
            .replacingOccurrences(of: ")", with: "")
            .filter { !$0.isWhitespace }
    }

    private static func isGs1DateToken(_ token: String) -> Bool {
        guard token.count == 6, token.allSatisfy(\.isNumber) else { return false }
        let month = Int(token.dropFirst(2).prefix(2)) ?? -1
        let day = Int(token.suffix(2)) ?? -1
        return (1 ... 12).contains(month) && (1 ... 31).contains(day)
    }

    // MARK: - Shared helpers

    private static func parseMonth(_ token: String) -> Int {
        guard !token.isEmpty else { return 0 }
        if let numeric = Int(token) { return numeric }
        guard let first = token.first, ("A" ... "Z").contains(first) else { return 0 }
        return 10 + Int(first.asciiValue! - Character("A").asciiValue!)
    }

    /// Heuristic lifetime inference from `marketNo` codes — matches `AnytimeConstants` in
    /// JugglucoNG. Anytime CT3 sensors are 14, 15 or 16 days.
    private static func inferLifeTimeDays(_ marketNo: String) -> Int {
        if marketNo.hasPrefix("44") { return 16 }
        if marketNo.hasPrefix("55") { return 15 }
        if marketNo.hasPrefix("33") { return 14 }
        return defaultRatedLifetimeDays
    }
}

extension AnytimeQrCalibration {
    /// Manual K/R entry (user or legacy calibration), voltage flag 0.
    static func manual(k: Float, r: Float) -> AnytimeQrCalibration {
        AnytimeQrCalibration(
            rawQr: "manual", format: .manual, k: k, r: r,
            lifeTime: AnytimeQr.defaultRatedLifetimeDays,
            productMonth: 0, productYear: 0,
            electrodeType: "", electrodeTecNo: "", enzymeTecNo: "", membraneTecNo: "",
            marketNo: "", serialNo: "", sensorNo: "",
            unitOrder: 0, voltageFlag: 0, calibrationCount: 0
        )
    }
}
