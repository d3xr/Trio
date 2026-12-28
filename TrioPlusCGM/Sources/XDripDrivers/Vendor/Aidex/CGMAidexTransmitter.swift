import CoreBluetooth
import Foundation
import os

class CGMAidexTransmitter: BluetoothTransmitter, CGMTransmitter {

    // MARK: - properties

    /// will be used to pass back bluetooth and cgm related events
    private(set) weak var cgmTransmitterDelegate: CGMTransmitterDelegate?

    /// cached calibration value (mg/dL) to send after next glucose reading arrives.
    /// AidexSensor.sendCalibration requires a valid lastOffsetMinutes, which is only
    /// available after the first F003 glucose notification.
    private var pendingCalibrationMgDl: Int?

    /// CGMAidexTransmitterDelegate
    public weak var cGMAidexTransmitterDelegate: CGMAidexTransmitterDelegate?

    /// underlying AidexSensor driver
    private var aidexSensor: AidexSensor?

    /// devices discovered during scan-only mode (keyed by peripheral identifier)
    private(set) var discoveredDevices: [UUID: DiscoveredAidexSensor] = [:]

    private var scanner: AidexDeviceScanner?
    private var released = false
    private let expectedIdentifier: UUID?
    private let restoredReset: AidexResetBoundary?

    /// is nonFixed enabled (Aidex always sends calibrated data, so nonFixed is irrelevant but required by protocol)
    private var nonFixedSlopeEnabled: Bool

    /// for trace
    let log = OSLog(subsystem: ConstantsLog.subSystem, category: ConstantsLog.categoryAidex)
    /// Nil only for the setup scanner. UUID selection belongs to SourceState, not a shared name cache.
    private let sensorSerialNumber: String?
    private var persistentKey: String? { sensorSerialNumber }

    private func clearActivationTimestamp() {
        guard let key = persistentKey else { return }
        UserDefaults.standard.removeObject(forKey: "aidex.lastActivationMs.\(key)")
    }

    /// current sensor start time in ms
    private var sensorStartTimeMs: Int64 = 0

    /// wear days reported by sensor
    private var wearDays: Int = 0

    /// battery millivolts
    private var batteryMillivoltsStorage: Int = 0

    /// The time a command was sent cannot substitute for a sensor-reported start.
    private var sensorAge: TimeInterval {
        guard sensorStartTimeMs > 0 else { return 0 }
        return max(0, Date().timeIntervalSince1970 - Double(sensorStartTimeMs) / 1000)
    }

    /// Public battery millivolts for UI display.
    var batteryMillivolts: Int { batteryMillivoltsStorage }

    /// Sensor age in hours (for UI display).
    var sensorAgeHours: Int { Int(sensorAge / 3600) }

    /// Remaining sensor life in hours (for UI display).
    var sensorRemainingHours: Int {
        guard wearDays > 0, sensorStartTimeMs > 0 else { return 0 }
        let expiryMs = sensorStartTimeMs + Int64(wearDays) * 86_400_000
        let remainingMs = expiryMs - Int64(Date().timeIntervalSince1970 * 1000)
        return max(0, Int(remainingMs / 3_600_000))
    }

    // MARK: - Initialization

    init(address: String?, name: String?, bluetoothTransmitterDelegate: BluetoothTransmitterDelegate, cGMAidexTransmitterDelegate: CGMAidexTransmitterDelegate, sensorSerialNumber: String?, cGMTransmitterDelegate: CGMTransmitterDelegate, nonFixedSlopeEnabled: Bool?, webOOPEnabled: Bool?, pendingReset: AidexResetBoundary? = nil) {
        restoredReset = pendingReset
        var newAddressAndName = BluetoothTransmitter.DeviceAddressAndName.notYetConnected(expectedName: name ?? "AiDex")

        if let address = address {
            newAddressAndName = BluetoothTransmitter.DeviceAddressAndName.alreadyConnectedBefore(address: address, name: name ?? "AiDex")
        }

        self.sensorSerialNumber = sensorSerialNumber.flatMap(AidexDiscovery.normalizedSerial)
        self.expectedIdentifier = address.flatMap(UUID.init(uuidString:))
        self.cgmTransmitterDelegate = cGMTransmitterDelegate
        self.cGMAidexTransmitterDelegate = cGMAidexTransmitterDelegate
        self.nonFixedSlopeEnabled = nonFixedSlopeEnabled ?? false

        // Aidex has no write characteristic used by the base class.
        // Pass a valid placeholder UUID to avoid CBUUID(string:"") crash on restore.
        super.init(addressAndName: newAddressAndName, CBUUID_Advertisement: nil, servicesCBUUIDs: nil, CBUUID_ReceiveCharacteristic: "F003", CBUUID_WriteCharacteristic: AidexUUID.charF002, bluetoothTransmitterDelegate: bluetoothTransmitterDelegate)
    }

    // MARK: - overridden BluetoothTransmitter functions

    // The inherited manager must never start its own restoration connection.
    // Only the dedicated AidexSensor instance owns a connection.
    override func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {}

    override func centralManagerDidUpdateState(_ central: CBCentralManager) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.released else { return }
            self.bluetoothTransmitterDelegate?.deviceDidUpdateBluetoothState(state: central.state, bluetoothTransmitter: self)
            if central.state == .poweredOn, self.sensorSerialNumber != nil { self.connect() }
        }
    }

    override func connect() {
        guard !released, aidexSensor == nil, let serial = sensorSerialNumber else { return }
        if let identifier = expectedIdentifier {
            let config = AidexSensorConfig(deviceName: serial, peripheralIdentifier: identifier)
            let sensor = AidexSensor(config: config, pendingReset: restoredReset)
            sensor.delegate = self
            aidexSensor = sensor
            sensor.connect()
        } else {
            scanForDevices()
        }
    }

    /// Returns the AidexSensor peripheral connection state so the UI can show
    /// "Connected" instead of "Reconnecting". The base class peripheral is always
    /// nil for Aidex (connection is managed by AidexSensor's own CBCentralManager).
    override func getConnectionStatus() -> CBPeripheralState? {
        return aidexSensor?.peripheral?.state
    }

    override func startScanning() -> BluetoothTransmitter.startScanningResult {
        scanForDevices()
        return .success
    }

    /// The setup scanner has no serial and cannot enter a connection path.
    func scanForDevices() {
        guard !released, scanner == nil, aidexSensor == nil else { return }
        let scan = AidexDeviceScanner { [weak self] devices in
            guard let self, !self.released else { return }
            self.scanner = nil
            self.discoveredDevices = Dictionary(uniqueKeysWithValues: devices.map { ($0.peripheral.identifier, $0) })
            self.cGMAidexTransmitterDelegate?.aidexDidFinishScanning(devices: devices, from: self)
            guard !self.released, let serial = self.sensorSerialNumber else { return }
            guard let match = AidexDiscovery.select(AidexDiscovery.candidates(devices), serial: serial, identifier: self.expectedIdentifier),
                  let device = self.discoveredDevices[match.id] else {
                self.bluetoothTransmitterDelegate?.error(message: "No unique AiDex sensor matched the serial number.")
                return
            }
            self.connectToDiscoveredDevice(device)
        }
        scanner = scan
        scan.start()
    }

    func connectToDiscoveredDevice(_ discovered: DiscoveredAidexSensor) {
        let identifier = discovered.peripheral.identifier
        guard !released, aidexSensor == nil, let serial = sensorSerialNumber,
              AidexDiscovery.advertisedSerial(discovered.name) == serial,
              expectedIdentifier == nil || expectedIdentifier == identifier else { return }
        let config = AidexSensorConfig(deviceName: serial, peripheralIdentifier: identifier)
        let sensor = AidexSensor(config: config, pendingReset: restoredReset)
        sensor.delegate = self
        aidexSensor = sensor
        sensor.connectToDiscovered(discovered)
    }

    override func stopScanning() {
        scanner?.cancel()
        scanner = nil
        aidexSensor?.pause()
    }

    override func disconnect() {
        scanner?.cancel()
        scanner = nil
        aidexSensor?.disconnect()
    }

    override func prepareForRelease() {
        released = true
        aidexSensor?.delegate = nil
        disconnect()
        aidexSensor = nil
        super.prepareForRelease()
    }

    deinit { aidexSensor?.disconnect() }

    // MARK: - Hardware Reset

    private var resetTarget: AidexSensor? {
        guard Thread.isMainThread, !released, let sensor = aidexSensor, let expectedIdentifier,
              sensor.config.peripheralIdentifier == expectedIdentifier,
              sensor.serial == sensorSerialNumber else { return nil }
        return sensor
    }

    var canResumeReset: Bool { resetTarget?.canResumeReset == true }

    @discardableResult
    func resumeReset() -> Bool { resetTarget?.resumeReset() == true }

    @discardableResult
    func resetSensor() -> Bool {
        guard TrioPlusDriverPolicy.allowsAidexReset, !released,
              let sensor = aidexSensor, sensor.resetSensor() else { return false }
        sensorStartTimeMs = 0
        wearDays = 0
        pendingCalibrationMgDl = nil
        clearActivationTimestamp()
        return true
    }

    @discardableResult
    func unpairSensor() -> Bool {
        guard !released, let sensor = aidexSensor, sensor.unpairSensor() else { return false }
        clearActivationTimestamp()
        return true
    }

    // MARK: - CGMTransmitter protocol

    func setNonFixedSlopeEnabled(enabled: Bool) {
        // Aidex sends calibrated data — non-fixed slope is not applicable
    }

    func isNonFixedSlopeEnabled() -> Bool {
        return false
    }

    func setWebOOPEnabled(enabled: Bool) {
        // Aidex sends calibrated data — webOOP is irrelevant
    }

    func isWebOOPEnabled() -> Bool {
        return true // Aidex always sends calibrated data
    }

    func overruleIsWebOOPEnabled() -> Bool {
        return false
    }

    func nonWebOOPAllowed() -> Bool {
        return false
    }

    func isAnubisG6() -> Bool {
        return false
    }

    func sensorWarmupDurationInMinutes() -> Double? { ConstantsAidex.warmupMinutes }

    func cgmTransmitterType() -> CGMTransmitterType {
        return .Aidex
    }

    func requestNewReading() {
        // Aidex streams automatically, no manual trigger
    }

    func maxSensorAgeInDays() -> Double? {
        return wearDays > 0 ? Double(wearDays) : nil
    }

    func startSensor(sensorCode: String?, startDate: Date) {
        // Aidex handles sensor activation through its own protocol
    }

    func stopSensor(stopDate: Date) {
        // Aidex handles sensor stop through its own protocol
    }

    func calibrate(calibration: Calibration) {
        guard let aidexSensor = aidexSensor else {
            trace("CGMAidex: calibrate failed — no AidexSensor", log: log, category: ConstantsLog.categoryAidex, type: .error)
            return
        }

        let mgDl = Int(calibration.bg)
        trace("CGMAidex: calibrate mgDl=%{public}d isVendorPaired=%{public}@ offsetMinutes=%{public}d", log: log, category: ConstantsLog.categoryAidex, type: .info, mgDl, aidexSensor.isVendorPaired.description, aidexSensor.currentOffsetMinutes)

        if aidexSensor.isVendorPaired, aidexSensor.currentOffsetMinutes > 0 {
            aidexSensor.calibrateSensor(glucoseMgDl: mgDl)
        } else {
            // Queue calibration for after key exchange and first glucose reading
            pendingCalibrationMgDl = mgDl
            trace("CGMAidex: queued calibration for after key exchange", log: log, category: ConstantsLog.categoryAidex, type: .info)
        }
    }

    func needsSensorStartTime() -> Bool {
        return false
    }

    func needsSensorStartCode() -> Bool {
        return false
    }

    func shouldWarnOnLargeCalibrationStep() -> Bool {
        return false
    }

    /// Only a CoreBluetooth identifier is usable by Trio's heartbeat; the sensor name is not.
    var heartbeatPeripheralIdentifier: String? {
        AidexReadingPolicy.heartbeatIdentifier(aidexSensor?.peripheral?.identifier.uuidString)
    }

    func getCBUUID_Service() -> String {
        return AidexUUID.service
    }

    func getCBUUID_Receive() -> String {
        return AidexUUID.charF003
    }
}

/// A short-lived, non-restoring scanner. All state and delivery stay on main.
private final class AidexDeviceScanner: NSObject, CBCentralManagerDelegate {
    private let completion: ([DiscoveredAidexSensor]) -> Void
    private var centralManager: CBCentralManager?
    private var discovered: [UUID: DiscoveredAidexSensor] = [:]
    private var timeoutWork: DispatchWorkItem?

    init(completion: @escaping ([DiscoveredAidexSensor]) -> Void) {
        self.completion = completion
        super.init()
    }

    func start() {
        centralManager = CBCentralManager(delegate: self, queue: .main,
            options: [CBCentralManagerOptionShowPowerAlertKey: false])
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.centralManager != nil else { return }
            self.cancel()
            self.completion(self.discovered.values.sorted { $0.rssi > $1.rssi })
        }
        timeoutWork = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(10), execute: timeout)
    }

    func cancel() {
        timeoutWork?.cancel()
        timeoutWork = nil
        if centralManager?.state == .poweredOn { centralManager?.stopScan() }
        centralManager?.delegate = nil
        centralManager = nil
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        guard central === centralManager, central.state == .poweredOn else { return }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = advertisementData[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? ""
        guard central === centralManager, AidexDiscovery.advertisedSerial(name) != nil else { return }
        discovered[peripheral.identifier] = DiscoveredAidexSensor(
            peripheral: peripheral, name: name, rssi: RSSI.intValue, advertisementData: advertisementData)
    }
}

// MARK: - AidexDriverDelegate

extension CGMAidexTransmitter: AidexDriverDelegate {

    func aidexDidConnect(_ sensor: AidexSensor) {
        guard !released, sensor === aidexSensor, let id = sensor.peripheral?.identifier,
              sensor.config.peripheralIdentifier == id, sensor.serial == sensorSerialNumber else { return }
        deviceAddress = id.uuidString
        bluetoothTransmitterDelegate?.didConnectTo(bluetoothTransmitter: self)
        cGMAidexTransmitterDelegate?.aidexDidConnect(sensor, from: self)
    }

    func aidexDidDisconnect(_ sensor: AidexSensor, reason: String) {
        guard !released, sensor === aidexSensor else { return }
        bluetoothTransmitterDelegate?.didDisconnectFrom(bluetoothTransmitter: self)
        cGMAidexTransmitterDelegate?.aidexDidDisconnect(sensor, from: self)
    }

    func aidexNeedsPairing(_ sensor: AidexSensor) {
        guard !released, sensor === aidexSensor else { return }
        cGMAidexTransmitterDelegate?.aidexNeedsPairing(from: self)
    }

    // AidexSensor already delivers on main, with the generation captured on its BLE queue.
    func aidex(_ sensor: AidexSensor, didReceive glucose: AidexGlucosePoint) {
        guard !released, sensor === aidexSensor, sensorStartTimeMs > 0,
              glucose.sensorSerial == sensorSerialNumber, let offset = glucose.timeOffsetMinutes,
              AidexReadingPolicy.timestamp(startTimeMs: sensorStartTimeMs, offsetMinutes: offset,
                                           now: Date()) == glucose.timestamp else { return }
        if let pendingMgDl = pendingCalibrationMgDl, sensor.isVendorPaired, sensor.currentOffsetMinutes > 0 {
            sensor.calibrateSensor(glucoseMgDl: pendingMgDl)
            pendingCalibrationMgDl = nil
        }
        var data = [GlucoseData(timeStamp: glucose.timestamp, glucoseLevelRaw: Double(glucose.glucoseMgDl))]
        cgmTransmitterDelegate?.cgmTransmitterInfoReceived(glucoseData: &data, transmitterBatteryInfo: nil, sensorAge: sensorAge)
    }

    func aidex(_ sensor: AidexSensor, didUpdateState state: SensorSnapshot) {
        guard !released, sensor === aidexSensor, state.serial == sensorSerialNumber,
              state.startTimeMs > 0 else { return }
        if state.startTimeMs != sensorStartTimeMs {
            sensorStartTimeMs = state.startTimeMs
            cGMAidexTransmitterDelegate?.received(sensorStartTimeMs: state.startTimeMs, from: self)
        }
        if state.officialEndMs > state.startTimeMs {
            let days = Int((state.officialEndMs - state.startTimeMs) / 86_400_000)
            if days > 0, days != wearDays {
                wearDays = days
                cGMAidexTransmitterDelegate?.received(wearDays: days, from: self)
            }
        }
        cGMAidexTransmitterDelegate?.received(snapShot: state, from: self)
    }

    func aidex(_ sensor: AidexSensor, keyExchangeComplete: Bool) {
        guard !released, sensor === aidexSensor, keyExchangeComplete, sensor.serial == sensorSerialNumber else { return }
        cGMAidexTransmitterDelegate?.received(serialNumber: sensor.serial, from: self)
    }

    func aidex(_ sensor: AidexSensor, batteryMillivolts: Int) {
        guard !released, sensor === aidexSensor, batteryMillivolts > 0 else { return }
        batteryMillivoltsStorage = batteryMillivolts
        cGMAidexTransmitterDelegate?.received(batteryMillivolts: batteryMillivolts, from: self)
    }

    func aidex(_ sensor: AidexSensor, didReceiveStartupInfo info: StartupDeviceInfo) {
        guard !released, sensor === aidexSensor else { return }
        if info.wearDays > 0 {
            wearDays = info.wearDays
            cGMAidexTransmitterDelegate?.received(wearDays: info.wearDays, from: self)
        }
        if !info.firmwareVersion.isEmpty {
            cGMAidexTransmitterDelegate?.received(firmwareVersion: info.firmwareVersion, from: self)
        }
        if !info.modelName.isEmpty { cGMAidexTransmitterDelegate?.received(modelName: info.modelName, from: self) }
    }

    // Default (no-op) implementations for optional protocol methods
    func aidex(_ sensor: AidexSensor, didReceiveCalibrationResult success: Bool, message: String) {}
    func aidex(_ sensor: AidexSensor, didReceiveHistory range: HistoryRange) {}
    func aidex(_ sensor: AidexSensor, didReceiveCalibratedHistory entries: [CalibratedHistoryEntry]) {}
    func aidex(_ sensor: AidexSensor, didReceiveAdcHistory entries: [AdcHistoryEntry]) {}
    func aidex(_ sensor: AidexSensor, didReceiveCalibrations records: [CalibrationRecord]) {}

    // SET_NEW_SENSOR submission is not confirmation. Wait for a session start read-back.
    func aidex(_ sensor: AidexSensor, didActivateSensorAtMs activationMs: Int64) {}
}
