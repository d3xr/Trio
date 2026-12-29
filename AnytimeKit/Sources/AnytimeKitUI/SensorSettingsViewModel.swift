import AnytimeKit
import Combine
import CoreBluetooth
import Foundation
import HealthKit
import LoopKit
import LoopKitUI

/// Drives both the pairing and the settings screens for one sensor.
@MainActor public final class SensorSettingsViewModel: ObservableObject {
    @Published public private(set) var snapshot: SensorSnapshot?
    @Published public private(set) var discovered: [BLEDevice] = []
    @Published public private(set) var calibrationPoints: [CalibrationPoint] = []
    @Published public private(set) var currentFit: LinearFit?
    @Published public var calibrationAlgorithm: CalibrationAlgorithm {
        didSet { manager.setCalibrationAlgorithm(calibrationAlgorithm) }
    }

    @Published public var errorMessage: String?
    @Published public var successMessage: String?

    public let manager: SensorCGMManager
    private let displayGlucosePreference: DisplayGlucosePreference?
    private var peripherals: [UUID: CBPeripheral] = [:]

    public var sensorType: SensorType { type(of: manager).sensorType }
    public var supportsManualCalibration: Bool { manager.supportsManualCalibration }

    /// Anytime takes an optional factory-calibration QR; the sensor announces itself
    /// by name over BLE, so no code is needed to pair.
    public var requiresQR: Bool { sensorType.requiresQR }

    /// Anytime's factory code is optional, and JugglucoNG lets setup continue without it
    /// (the driver then reports the linear estimate).
    public var codeIsRequired: Bool { false }

    /// Whether the screen should offer the optional factory-calibration code.
    public var acceptsScannedCode: Bool { requiresQR || factoryQRProvider != nil }

    /// Whether a scanned code is one this sensor can use. The scanner needs the yes/no on its
    /// own — a code in frame that we cannot use must not end the scan.
    public func isUsableCode(_ raw: String) -> Bool {
        codeHint(raw) == nil
    }

    /// What the typed/scanned code means right now, for the inline hint under the field.
    /// `nil` when the code is good.
    public func codeHint(_ raw: String) -> String? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else {
            return codeIsRequired
                ? "Required — the serial from the applicator."
                : "Optional — the factory calibration code. Without it the sensor reports a linear estimate."
        }
        // `AnytimeQr.check` classifies without applying; `submitFactoryQR` would set K/R on
        // every keystroke.
        switch AnytimeQr.check(cleaned) {
        case .calibration: return nil
        case .productLabel: return "That is a product/UDI label, not the calibration code."
        case .unrecognized: return "Not an Anytime code."
        }
    }

    /// When the current sensor's warm-up ends, or `nil` if it has already or is unknown.
    public var warmupEndDate: Date? { manager.warmupEndDate }

    /// The unit finger-stick values are entered and shown in — the user's Trio
    /// preference (mg/dL or mmol/L). Falls back to mg/dL when none was handed in.
    public var displayGlucoseUnit: LoopUnit { displayGlucosePreference?.unit ?? Self.mgDl }

    private static let mgDl: LoopUnit = .milligramsPerDeciliter

    /// "mg/dL" / "mmol/L" for text fields and labels.
    public var displayGlucoseUnitLabel: String {
        displayGlucoseUnit == Self.mgDl ? "mg/dL" : "mmol/L"
    }

    /// Converts a value typed in the user's display unit into mg/dL, which is what
    /// every driver and `submitCalibration` speak.
    public func mgDl(fromDisplay value: Double) -> Int {
        let quantity = LoopQuantity(unit: displayGlucoseUnit, doubleValue: value)
        return Int(quantity.doubleValue(for: Self.mgDl).rounded())
    }

    /// Formats an mg/dL value in the user's display unit, without the unit suffix.
    public func displayString(fromMgDl mgDl: Double) -> String {
        if let preference = displayGlucosePreference {
            return preference.format(
                LoopQuantity(unit: Self.mgDl, doubleValue: mgDl),
                includeUnit: false
            )
        }
        return String(format: "%.0f", mgDl)
    }

    /// Hardware-calibrating sensors take the reference themselves; software ones have it
    /// applied by the app. The distinction is worth showing, because it changes what a
    /// calibration actually does.
    public var calibrationKind: CalibrationKind? { manager.calibrationKind }

    /// Non-nil only for drivers that accept a QR-derived factory constant (Anytime).
    public var factoryQRProvider: FactoryQRCalibratable? { manager as? FactoryQRCalibratable }

    public init(manager: SensorCGMManager, displayGlucosePreference: DisplayGlucosePreference? = nil) {
        self.manager = manager
        self.displayGlucosePreference = displayGlucosePreference
        calibrationAlgorithm = manager.state.calibrationAlgorithm
        refresh()

        manager.addStateChangeObserver(self) { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        manager.addDeviceDiscoveryObserver(self) { [weak self] device, peripheral in
            Task { @MainActor in self?.add(device, peripheral) }
        }
    }

    public func refresh() {
        snapshot = manager.snapshot()
        let serial = manager.state.sensorSerial ?? ""
        calibrationPoints = manager.calibrationStore.points(forSensor: serial).reversed()
        currentFit = manager.calibrationStore.currentFit(forSensor: serial)
    }

    // MARK: - Pairing

    public func startScanning() {
        discovered = []
        peripherals = [:]
        manager.startScanning()
    }

    public func stopScanning() { manager.stopScanning() }

    private func add(_ device: BLEDevice, _ peripheral: CBPeripheral) {
        peripherals[device.id] = peripheral
        guard !discovered.contains(where: { $0.id == device.id }) else { return }
        discovered.append(device)
        discovered.sort { $0.rssi > $1.rssi }
    }

    public func pair(with device: BLEDevice, serialOverride: String? = nil) {
        guard let peripheral = peripherals[device.id] else { return }
        manager.pair(with: peripheral, serial: serialOverride ?? device.name)
    }

    /// `device` is the row the user actually tapped — taking `discovered.first` instead
    /// paired whichever sensor happened to be nearest, and made every other row unusable.
    public func pairWithQR(_ raw: String, device: BLEDevice) -> Bool {
        // Anytime's code is the factory calibration, not an identity: the sensor announces
        // itself by name over BLE, so the QR is optional and only sets K/R. Leaving it out
        // is supported — the driver then reports the linear estimate, as JugglucoNG does.
        if !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let provider = factoryQRProvider else {
                errorMessage = "This sensor takes no code."
                return false
            }
            switch provider.submitFactoryQR(raw) {
            case let .success(summary):
                successMessage = summary
            case let .failure(error):
                errorMessage = error.errorDescription
                return false
            }
        }
        pair(with: device)
        return true
    }

    // MARK: - Calibration

    public var calibrationConditionMessage: String? {
        manager.calibrationConditions().message
    }

    public func submitCalibration(mgDl: Int) {
        errorMessage = nil
        successMessage = nil

        switch manager.submitCalibration(mgDl: mgDl) {
        case .success:
            successMessage = calibrationKind == .hardware
                ? "Sent to the sensor. It will recalibrate itself."
                : "Calibration applied."
            refresh()
        case let .failure(error):
            errorMessage = error.errorDescription
        }
    }

    public func removePoint(_ point: CalibrationPoint) {
        manager.removeCalibrationPoint(id: point.id)
        refresh()
    }

    public func togglePoint(_ point: CalibrationPoint) {
        manager.setCalibrationPoint(id: point.id, enabled: !point.isEnabled)
        refresh()
    }

    /// Last reading formatted in the user's display unit, to prefill the "sensor value"
    /// field. Text rather than a number: the formatter may use a decimal comma, which
    /// `parseDisplayValue` accepts.
    public var currentSensorDisplayText: String? {
        manager.state.latestGlucoseMgDl.map { displayString(fromMgDl: $0) }
    }

    /// Parses what the user typed in the display unit. Accepts a decimal comma, which
    /// the decimal pad produces in many locales.
    public func parseDisplayValue(_ text: String) -> Double? {
        GlucoseEntry.parse(text)
    }

    /// Returns true if the point was stored; otherwise `errorMessage` says why.
    @discardableResult public func addManualPoint(referenceDisplay: Double, sensorDisplay: Double, at date: Date) -> Bool {
        errorMessage = nil
        successMessage = nil

        switch manager.addManualCalibrationPoint(
            referenceMgDl: mgDl(fromDisplay: referenceDisplay),
            sensorValueMgDl: mgDl(fromDisplay: sensorDisplay),
            at: date
        ) {
        case .success:
            refresh()
            return true
        case let .failure(error):
            errorMessage = error.errorDescription
            return false
        }
    }

    public func deleteSensor() {
        manager.deleteManager()
    }
}
