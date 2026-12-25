// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: one entry point over the imported xDrip+ transmitters. The bridge
// creates the right transmitter for a model, receives its xDrip delegate callbacks
// and turns them into `DriverEvent`s in Trio++ terms. It never decides about
// glucose quality itself; that is the job of TrioPlusCGMCore.ReadingGate.
import CoreBluetooth
import Foundation
import TrioPlusCGMCore

public enum DriverEvent: Equatable, Sendable {
    /// Readings newest first as delivered by the driver (already in mg/dL).
    case readings([DriverReading])
    /// Session start reported by the sensor. `confirmed` is true when the driver corroborated it
    /// (Ottai: two agreeing anchors; GS1: contiguous history; AiDex: sensor start time).
    case sensorStart(Date, confirmed: Bool)
    case lifetime(TimeInterval)
    /// The lifetime parameter as reported by the sensor or cloud, unclamped, with its source. Display only.
    case lifetimeParameter(TimeInterval, LifetimeParameterSource)
    /// Progress of an Ottai lifetime transaction (activation request or active 30-day request).
    case lifetimeProgress(LifetimeTransportProgress)
    case warmup(TimeInterval)
    case batteryPercent(Int)
    case sensorState(ObservedSensorState)
    case connection(SensorConnectionState)
    case bluetoothIdentifier(UUID)
    case firmware(String)
    case driverMessage(String)
}

/// Identity a user entered for a sensor.
public struct SensorIdentity: Codable, Equatable, Sendable {
    /// Ottai: 12-hex MAC (cloud sensor ID). GS1: sensor code. AiDex: serial number.
    public var primary: String
    /// GS1 only: the sensor MAC printed with the code.
    public var secondary: String?
    public init(primary: String, secondary: String? = nil) {
        self.primary = primary
        self.secondary = secondary
    }
}

public enum DriverStartError: Error, Equatable {
    case invalidIdentity(String)
    case unavailable(String)
}

/// Owns one transmitter. All callbacks are forwarded to `onEvent` on the main queue,
/// mirroring xDrip+, where readings are delivered on main.
public final class XDripDriverBridge: NSObject {
    public let model: TrioPlusSensorModel
    public let identity: SensorIdentity
    public var onEvent: ((DriverEvent) -> Void)?

    private var transmitter: BluetoothTransmitter?
    private var cgm: CGMTransmitter? { transmitter as? CGMTransmitter }
    private var lastReportedLifetime: TimeInterval?
    private let gs1StartAuthorized: Bool

    /// - Parameter gs1StartAuthorized: GS1 has no explicit start command; the first history
    ///   request after Connect may start an unused sensor. The user must authorize that.
    public init(model: TrioPlusSensorModel, identity: SensorIdentity, gs1StartAuthorized: Bool = false) {
        self.model = model
        self.identity = identity
        self.gs1StartAuthorized = gs1StartAuthorized
        super.init()
    }

    public static func validate(_ identity: SensorIdentity, for model: TrioPlusSensorModel) -> DriverStartError? {
        switch model {
        case .ottaiCN, .ottaiGlobal:
            return OttaiConstants.looksLikeMac(OttaiConstants.canonicalSensorId(identity.primary))
                ? nil : .invalidIdentity("Enter the 12-character Ottai sensor ID")
        case .sibionicsGS1CN:
            guard let mac = identity.secondary else { return .invalidIdentity("Enter the GS1 sensor MAC") }
            do { _ = try GS1CNIdentity(sensorCode: identity.primary, mac: GS1MAC(mac)) } catch {
                return .invalidIdentity("GS1 sensor code or MAC is not valid")
            }
            return nil
        case .aidex:
            return identity.primary.trimmingCharacters(in: .whitespaces).isEmpty ? .invalidIdentity("Enter the AiDex serial number") : nil
        }
    }

    /// Creates the transmitter; it scans or reconnects by itself.
    /// - Parameter bluetoothIdentifier: CoreBluetooth identifier remembered from an earlier connection.
    public func start(bluetoothIdentifier: UUID?) throws {
        if let error = Self.validate(identity, for: model) { throw error }
        guard transmitter == nil else { return }
        let address = bluetoothIdentifier?.uuidString
        switch model {
        case .ottaiCN, .ottaiGlobal:
            let ottai = CGMOttaiTransmitter(address: address, name: nil, sensorId: identity.primary,
                                            bluetoothTransmitterDelegate: self, cGMTransmitterDelegate: self)
            ottai.trioPlusLifetimeProgress = { [weak self] progress in
                guard let self else { return }
                self.report(.lifetimeProgress(progress.transport))
                if case .verified = progress { DispatchQueue.main.async { [weak self] in self?.refreshLifetime() } }
            }
            transmitter = ottai
        case .sibionicsGS1CN:
            guard GS1EngineFallbackFactory.isNativeAvailable || GS1EngineAvailability.testEngineInstalled else {
                throw DriverStartError.unavailable("GS1Native calculation library is not part of this build")
            }
            // GS1 connects only to a CoreBluetooth identifier chosen by the user.
            guard let address else { throw DriverStartError.unavailable("Select the GS1 sensor first") }
            transmitter = CGMSibionicsTransmitter(address: address, name: nil, code: identity.primary, mac: identity.secondary,
                                                  authorized: gs1StartAuthorized,
                                                  bluetoothTransmitterDelegate: self, cGMTransmitterDelegate: self)
        case .aidex:
            transmitter = CGMAidexTransmitter(address: address, name: nil, bluetoothTransmitterDelegate: self,
                                              cGMAidexTransmitterDelegate: self, sensorSerialNumber: identity.primary,
                                              cGMTransmitterDelegate: self, nonFixedSlopeEnabled: false, webOOPEnabled: true)
        }
        if let days = cgm?.maxSensorAgeInDays(), days > 0 { report(.lifetime(days * 86400)) }
        if let minutes = cgm?.sensorWarmupDurationInMinutes(), minutes > 0 { report(.warmup(minutes * 60)) }
        report(.connection(bluetoothIdentifier == nil ? .scanning : .connecting))
    }

    /// Disconnects and releases the transmitter. Sends nothing to the sensor.
    public func stop() {
        guard let transmitter else { return }
        transmitter.disconnect()
        transmitter.prepareForRelease()
        self.transmitter = nil
        report(.connection(.idle))
    }

    public var isRunning: Bool { transmitter != nil }
    public var bluetoothIdentifier: UUID? { transmitter?.deviceAddress.flatMap(UUID.init(uuidString:)) }

    /// Asks the driver to start a never-activated sensor. The driver refuses unless the
    /// sensor's own status says it is inactive; the result arrives as later events.
    public func requestActivation() -> Bool {
        switch model {
        case .ottaiCN, .ottaiGlobal:
            guard let ottai = transmitter as? CGMOttaiTransmitter else { return false }
            ottai.startSensor(sensorCode: nil, startDate: Date())
            return true
        case .sibionicsGS1CN, .aidex:
            // GS1: starting happens through the authorized first Connect. AiDex: the driver
            // runs its own start sequence when a new sensor reports itself; no separate command.
            return false
        }
    }

    /// Ottai: xDrip+ "Request 30 days total" on the active sensor, or, while a durable intent
    /// is left from an earlier request, "Read lifetime request result" (reads only). The driver
    /// checks fresh status and parameter itself; the sensor accepts or refuses the write.
    /// GS1 (Debug LifetimeExperiment only): local consent for reading after 14 days.
    public func requestLifetimeExtension(_ enabled: Bool = true) -> Bool {
        switch model {
        case .ottaiCN, .ottaiGlobal:
            guard TrioPlusDriverPolicy.allowsOttaiLifetimeRequest, enabled,
                  let ottai = transmitter as? CGMOttaiTransmitter else { return false }
            ottai.extendActiveSensorLifetime()
            return true
        case .sibionicsGS1CN:
            guard TrioPlusDriverPolicy.allowsGS1ExtendedReading || !enabled,
                  let gs1 = transmitter as? CGMSibionicsTransmitter else { return false }
            gs1.setExtendedReadingEnabled(enabled)
            refreshLifetime()
            return true
        case .aidex:
            return false
        }
    }

    /// Ottai: the sensor's command byte as last read (3 active, ≥4 ended, -1 not read yet).
    public var ottaiCommandStatus: Int? { (transmitter as? CGMOttaiTransmitter)?.sensorCommandStatus }

    /// Ottai: a lifetime request whose result has not been read yet is stored on this phone.
    public var ottaiLifetimeResultPending: Bool { Self.ottaiLifetimeResultPending(model: model, identity: identity) }

    /// The driver decides "read result" vs "write" by this stored intent alone (as xDrip+ does),
    /// so the button label must follow it too.
    public static func ottaiLifetimeResultPending(model: TrioPlusSensorModel, identity: SensorIdentity) -> Bool {
        guard model == .ottaiCN || model == .ottaiGlobal else { return false }
        return OttaiRegistry.hasLifetimeIntent(OttaiConstants.canonicalSensorId(identity.primary))
    }

    /// AiDex: xDrip+ "Unpair Sensor" — DELETE_BOND (0xF2) and the driver clears its stored
    /// activation time. The sensor needs pairing again to reconnect.
    public func unpairAidex() -> Bool {
        guard let aidex = transmitter as? CGMAidexTransmitter else { return false }
        aidex.unpairSensor()
        return true
    }

    var ottaiTransmitterForTesting: CGMOttaiTransmitter? { transmitter as? CGMOttaiTransmitter }
    var gs1TransmitterForTesting: CGMSibionicsTransmitter? { transmitter as? CGMSibionicsTransmitter }

    /// Ottai: last status line saved by the activation/lifetime flows. GS1: the driver's status
    /// line, as in xDrip+'s GS1 "Status" row. Display only.
    public var driverStatus: String? {
        switch model {
        case .ottaiCN, .ottaiGlobal:
            let id = OttaiConstants.canonicalSensorId(identity.primary)
            return OttaiRegistry.lifetimeStatus(id) ?? OttaiRegistry.activationStatus(id)
        case .sibionicsGS1CN:
            let text = (transmitter as? CGMSibionicsTransmitter)?.statusText ?? ""
            return text.isEmpty ? nil : text
        case .aidex: return nil
        }
    }

    private func report(_ event: DriverEvent) {
        if Thread.isMainThread { onEvent?(event) } else { DispatchQueue.main.async { [weak self] in self?.onEvent?(event) } }
    }

    private func refreshLifetime() {
        guard let days = cgm?.maxSensorAgeInDays(), days > 0 else { return }
        let lifetime = days * 86400
        if lastReportedLifetime != lifetime {
            lastReportedLifetime = lifetime
            report(.lifetime(lifetime))
        }
        if let parameter = ottaiLifetimeParameter(), lastReportedParameter.map({ $0 != parameter }) ?? true {
            lastReportedParameter = parameter
            report(.lifetimeParameter(parameter.0, parameter.1))
        }
    }

    private var lastReportedParameter: (TimeInterval, LifetimeParameterSource)?

    /// Ottai keeps the sensor read-back (with evidence) apart from the cloud material.
    private func ottaiLifetimeParameter() -> (TimeInterval, LifetimeParameterSource)? {
        guard model == .ottaiCN || model == .ottaiGlobal else { return nil }
        let id = OttaiConstants.canonicalSensorId(identity.primary)
        let accepted = OttaiConstants.sanitizeActiveExpireMs(OttaiRegistry.loadAcceptedMaxActive(id))
        if accepted > 0, OttaiRegistry.lifetimeEvidence(id) == .sensorReadback {
            return (TimeInterval(accepted) / 1000, .sensorReadback)
        }
        let cloud = OttaiConstants.sanitizeActiveExpireMs(OttaiRegistry.loadMaterials(sensorId: id).activeExpireTimeMs)
        return cloud > 0 ? (TimeInterval(cloud) / 1000, .cloud) : nil
    }
}

/// Test hook for Linux/Simulator runs that install a synthetic GS1 engine.
public enum GS1EngineAvailability {
    nonisolated(unsafe) public static var testEngineInstalled = false
}

// MARK: - xDrip delegates

extension XDripDriverBridge: CGMTransmitterDelegate {
    func newSensorDetected(sensorStartDate: Date?) {
        if let start = sensorStartDate { report(.sensorStart(start, confirmed: false)) }
    }

    func sensorStopDetected() { report(.sensorState(.ended)) }

    func sensorNotDetected() { report(.sensorState(.unknown)) }

    func cgmTransmitterInfoReceived(glucoseData: inout [GlucoseData], transmitterBatteryInfo: TransmitterBatteryInfo?, sensorAge: TimeInterval?) {
        if case let .percentage(percentage)? = transmitterBatteryInfo { report(.batteryPercent(percentage)) }
        refreshLifetime()
        guard !glucoseData.isEmpty else { return }
        let readings = glucoseData.map {
            DriverReading(date: $0.timeStamp, mgdl: $0.glucoseLevelRaw, isHistorical: $0.isHistoricalCollection)
        }
        report(.readings(readings))
    }

    func errorOccurred(xDripError: XdripError) {
        report(.driverMessage(xDripError.errorDescription ?? "Sensor error"))
    }

    func sensorSessionConfirmed(startDate: Date) { report(.sensorStart(startDate, confirmed: true)) }

    func sensorSessionObserved(startDate: Date, from transmitter: CGMTransmitter) {
        report(.sensorStart(startDate, confirmed: true))
    }

    func sensorSessionConfigurationChanged(startDate: Date, from transmitter: CGMTransmitter) {
        refreshLifetime()
    }
}

extension XDripDriverBridge: BluetoothTransmitterDelegate {
    func didConnectTo(bluetoothTransmitter: BluetoothTransmitter) {
        if let id = bluetoothTransmitter.deviceAddress.flatMap(UUID.init(uuidString:)) { report(.bluetoothIdentifier(id)) }
        report(.connection(.connected))
    }

    func didDisconnectFrom(bluetoothTransmitter: BluetoothTransmitter) { report(.connection(.disconnected)) }

    func deviceDidUpdateBluetoothState(state: CBManagerState, bluetoothTransmitter: BluetoothTransmitter) {
        switch state {
        case .poweredOn: break
        default: report(.connection(.bluetoothUnavailable))
        }
    }

    func transmitterNeedsPairing(bluetoothTransmitter: BluetoothTransmitter) {
        report(.driverMessage("The sensor asks for Bluetooth pairing; accept the system prompt"))
    }

    func successfullyPaired() {}
    func pairingFailed() { report(.driverMessage("Bluetooth pairing failed")) }
    func error(message: String) { report(.driverMessage(message)) }
    func heartBeat() {}
}

extension XDripDriverBridge: CGMAidexTransmitterDelegate {
    func received(serialNumber: String, from cGMAidexTransmitter: CGMAidexTransmitter) {}
    func received(sensorStartTimeMs: Int64, from cGMAidexTransmitter: CGMAidexTransmitter) {
        guard sensorStartTimeMs > 0 else { return }
        report(.sensorStart(Date(timeIntervalSince1970: Double(sensorStartTimeMs) / 1000), confirmed: true))
    }
    func received(wearDays: Int, from cGMAidexTransmitter: CGMAidexTransmitter) {
        guard wearDays > 0 else { return }
        report(.lifetime(Double(wearDays) * 86400))
        report(.lifetimeParameter(Double(wearDays) * 86400, .sensorReport))
    }
    func received(batteryMillivolts: Int, from cGMAidexTransmitter: CGMAidexTransmitter) {}
    func aidexNeedsPairing(from cGMAidexTransmitter: CGMAidexTransmitter) {
        report(.driverMessage("AiDex asks for pairing"))
    }
    func received(firmwareVersion: String, from cGMAidexTransmitter: CGMAidexTransmitter) { report(.firmware(firmwareVersion)) }
    func received(modelName: String, from cGMAidexTransmitter: CGMAidexTransmitter) {}
    func aidexDidFinishScanning(devices: [DiscoveredAidexSensor], from cGMAidexTransmitter: CGMAidexTransmitter) {}
    func aidexDidConnect(_ sensor: AidexSensor, from cGMAidexTransmitter: CGMAidexTransmitter) { report(.connection(.connected)) }
    func aidexDidDisconnect(_ sensor: AidexSensor, from cGMAidexTransmitter: CGMAidexTransmitter) { report(.connection(.disconnected)) }
    func received(snapShot: SensorSnapshot?, from cGMAidexTransmitter: CGMAidexTransmitter) {
        guard let snapShot else { return }
        if snapShot.isSensorExpired { report(.sensorState(.expired)) }
    }
}
