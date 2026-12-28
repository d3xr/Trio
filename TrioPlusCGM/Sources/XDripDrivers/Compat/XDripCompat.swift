// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++: the small part of the xDrip4iOS application that the imported drivers
// reference. Replaces xDrip's Trace.swift, ConstantsLog, CGMTransmitter.swift,
// TransmitterBatteryInfo.swift and a few UserDefaults/String extensions with
// equivalents scoped to the three imported sensor families. Protocol signatures
// are kept identical to xDrip4iOS 7.2.1 so the drivers compile unchanged.
import CoreBluetooth
import Foundation
import os
#if canImport(FoundationNetworking)
@_exported import FoundationNetworking
#endif

// MARK: - Logging

enum ConstantsLog {
    static let subSystem = "org.nightscout.trio.trioplus-cgm"
    static let categoryBlueToothTransmitter = "BluetoothTransmitter"
    static let categoryCGMOttai = "CGMOttai"
    static let categoryAidex = "CGMAidex"
}

/// Category of a troubleshooting entry. Trio++ records only the category, never message arguments.
enum TroubleshootingLogEntry {
    enum Bluetooth: String { case connecting, connected, connectionFailed, connectionTimedOut, disconnected, poweredOff, scanning, unauthorized }
    enum Activity { case connected }
    enum Topic {
        case bluetooth(Bluetooth)
        case cgm(source: TroubleshootingLogSource, activity: Activity)
        case bluetoothDevice(name: TroubleshootingBluetoothDeviceName, activity: Activity)
    }
    case standard(Topic)
    case detailed(Topic)
}

struct TroubleshootingLogSource {
    let directTransmitterType: CGMTransmitterType
    let detailedDescription: String
}

struct TroubleshootingBluetoothDeviceName {
    let value: String
    init?(_ name: String?) {
        guard let name, !name.isEmpty else { return nil }
        value = name
    }
}

enum ConstantsHomeView {
    /// Used as CoreBluetooth state-restoration prefix; distinct from xDrip's so the apps never share restoration.
    static let applicationName = "TrioPlusCGM"
}

/// Receives driver trace lines. Installed by the Trio adapter; the default discards them.
/// Formatted messages may contain identifiers, so the sink must keep them on device.
public enum XDripTraceSink {
    public struct Line: Sendable {
        public let category: String
        public let level: Level
        public let message: String
        public let date: Date
    }
    public enum Level: String, Sendable { case debug, info, error, fault }
    nonisolated(unsafe) public static var handler: (@Sendable (Line) -> Void)?
}

func trace(
    _ message: StaticString,
    log: OSLog,
    category: String,
    type: OSLogType,
    troubleshooting: TroubleshootingLogEntry? = nil,
    _ args: CVarArg...
) {
    guard let handler = XDripTraceSink.handler else { return }
    let format = message.description
        .replacingOccurrences(of: "%{public}", with: "%")
        .replacingOccurrences(of: "%{private}", with: "%")
    let level: XDripTraceSink.Level
    switch type {
    case .error: level = .error
    case .fault: level = .fault
    case .debug: level = .debug
    default: level = .info
    }
    handler(.init(category: category, level: level, message: String(format: format, arguments: args), date: Date()))
}

// MARK: - Errors and session callbacks referenced by CGMTransmitterDelegate

/// xDrip's XdripError is a protocol with a localized description.
protocol XdripError: Error {
    var errorDescription: String? { get }
}

/// Decoded sensor health; the imported drivers report through `errorOccurred` instead.
struct CGMSensorHealthEvent: Equatable {
    let description: String
}

enum CGMSensorSessionStartResult: Equatable { case accepted, rejected(String) }
/// Dexcom-only types kept for the delegate signature; never produced by the imported drivers.
enum DexcomAlgorithmState: Equatable { case unknown }
final class CGMG5Transmitter {}
/// xDrip Core Data calibration; Trio++ does not offer calibration for these sensors.
final class Calibration {
    var bg: Double
    var timeStamp: Date
    init(bg: Double, timeStamp: Date) { self.bg = bg; self.timeStamp = timeStamp }
}

// MARK: - CGMTransmitter (xDrip4iOS 7.2.1 protocol, trimmed type list)

protocol CGMTransmitter: AnyObject {
    func setNonFixedSlopeEnabled(enabled: Bool)
    func isNonFixedSlopeEnabled() -> Bool
    func setWebOOPEnabled(enabled: Bool)
    func isWebOOPEnabled() -> Bool
    func overruleIsWebOOPEnabled() -> Bool
    func nonWebOOPAllowed() -> Bool
    func isAnubisG6() -> Bool
    func cgmTransmitterType() -> CGMTransmitterType
    func requestNewReading()
    func maxSensorAgeInDays() -> Double?
    func sensorWarmupDurationInMinutes() -> Double?
    func startSensor(sensorCode: String?, startDate: Date)
    func stopSensor(stopDate: Date)
    func calibrate(calibration: Calibration)
    func transmitterCalibrationStatus() -> CGMTransmitterCalibrationStatus?
    func needsSensorStartTime() -> Bool
    func needsSensorStartCode() -> Bool
    func shouldWarnOnLargeCalibrationStep() -> Bool
    func getCBUUID_Service() -> String
    func getCBUUID_Receive() -> String
}

enum CGMTransmitterCalibrationStatus: Equatable { case notPermitted }

extension CGMTransmitter {
    func setNonFixedSlopeEnabled(enabled: Bool) {}
    func isNonFixedSlopeEnabled() -> Bool { false }
    func setWebOOPEnabled(enabled: Bool) {}
    func isWebOOPEnabled() -> Bool { false }
    func overruleIsWebOOPEnabled() -> Bool { false }
    func isAnubisG6() -> Bool { false }
    func requestNewReading() {}
    func maxSensorAgeInDays() -> Double? { nil }
    func sensorWarmupDurationInMinutes() -> Double? { nil }
    func startSensor(sensorCode: String?, startDate: Date) {}
    func stopSensor(stopDate: Date) {}
    func calibrate(calibration: Calibration) {}
    func transmitterCalibrationStatus() -> CGMTransmitterCalibrationStatus? { nil }
    func needsSensorStartTime() -> Bool { true }
    func needsSensorStartCode() -> Bool { false }
    func shouldWarnOnLargeCalibrationStep() -> Bool { false }
    func nonWebOOPAllowed() -> Bool { true }
}

enum CGMTransmitterType: String, CaseIterable {
    case ottai = "Ottai/Syai"
    case Aidex = "AiDex/Linx/Lumiflex"
    case sibionicsCN = "Sibionics GS1 CN (14-day)"

    func detailedDescription() -> String { rawValue }

    /// xDrip4iOS 7.2.1: none of these sensors use the generic manual start/stop actions.
    func allowManualSensorStart() -> Bool { false }
}

/// Battery information as passed through `cgmTransmitterInfoReceived`.
enum TransmitterBatteryInfo: Equatable {
    case percentage(percentage: Int)
    case DexcomG5(voltageA: Int, voltageB: Int, resist: Int, runtime: Int, temperature: Int)
    case DexcomG4(level: Int)
}

// MARK: - xDrip UserDefaults/String extensions used by the drivers

extension UserDefaults {
    private enum TrioPlusKey {
        static let activeSensorStartDate = "TrioPlusCGM.xdrip.activeSensorStartDate"
        static let activeSensorMaxSensorAgeInDays = "TrioPlusCGM.xdrip.activeSensorMaxSensorAgeInDays"
        static let activeSensorTransmitterId = "TrioPlusCGM.xdrip.activeSensorTransmitterId"
    }
    var activeSensorStartDate: Date? {
        get { object(forKey: TrioPlusKey.activeSensorStartDate) as? Date }
        set { set(newValue, forKey: TrioPlusKey.activeSensorStartDate) }
    }
    var activeSensorMaxSensorAgeInDays: Double {
        get { double(forKey: TrioPlusKey.activeSensorMaxSensorAgeInDays) }
        set { set(newValue, forKey: TrioPlusKey.activeSensorMaxSensorAgeInDays) }
    }
    var activeSensorTransmitterId: String? {
        get { string(forKey: TrioPlusKey.activeSensorTransmitterId) }
        set { set(newValue, forKey: TrioPlusKey.activeSensorTransmitterId) }
    }
    #if os(Linux)
    func setValue(_ value: Any?, forKey key: String) { set(value, forKey: key) }
    #endif
}

extension String {
    func startsWith(_ prefix: String) -> Bool { hasPrefix(prefix) }
}

extension Data {
    private static let trioPlusHexAlphabet = Array("0123456789abcdef".unicodeScalars)
    /// xDrip4iOS Data.hexEncodedString(): lowercase hex.
    func hexEncodedString() -> String {
        String(reduce(into: "".unicodeScalars) { result, value in
            result.append(Data.trioPlusHexAlphabet[Int(value / 16)])
            result.append(Data.trioPlusHexAlphabet[Int(value % 16)])
        })
    }
}

#if os(Linux)
extension NSNumber: @retroactive CVarArg {
    public var _cVarArgEncoding: [Int] { int64Value._cVarArgEncoding }
}
#endif
