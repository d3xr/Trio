// SPDX-License-Identifier: AGPL-3.0-or-later
// Linux-only stand-in for the CoreBluetooth surface used by the imported drivers.
// It is also the simulation harness: a test installs `CBSimulation.environment`
// with simulated peripherals, and the real driver code talks to them through the
// same calls it uses on iOS. Never compiled for Apple platforms.
import Foundation

public enum CBManagerState: Int, Sendable { case unknown, resetting, unsupported, unauthorized, poweredOff, poweredOn }
public enum CBPeripheralState: Int, Sendable { case disconnected, connecting, connected, disconnecting }
public enum CBCharacteristicWriteType: Int, Sendable { case withResponse, withoutResponse }

public struct CBCharacteristicProperties: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let broadcast = CBCharacteristicProperties(rawValue: 0x01)
    public static let read = CBCharacteristicProperties(rawValue: 0x02)
    public static let writeWithoutResponse = CBCharacteristicProperties(rawValue: 0x04)
    public static let write = CBCharacteristicProperties(rawValue: 0x08)
    public static let notify = CBCharacteristicProperties(rawValue: 0x10)
    public static let indicate = CBCharacteristicProperties(rawValue: 0x20)
}

public let CBATTErrorDomain = "CBATTErrorDomain"
public let CBErrorDomain = "CBErrorDomain"
public struct CBATTError: Error, Sendable {
    public enum Code: Int, Sendable {
        case success = 0, invalidHandle, readNotPermitted, writeNotPermitted, invalidPdu, insufficientAuthentication,
             requestNotSupported, invalidOffset, insufficientAuthorization, prepareQueueFull, attributeNotFound,
             attributeNotLong, insufficientEncryptionKeySize, invalidAttributeValueLength, unlikelyError,
             insufficientEncryption, unsupportedGroupType, insufficientResources
    }
    public let code: Code
    public init(_ code: Code) { self.code = code }
    public static let invalidHandle = Code.invalidHandle
    public static let insufficientAuthentication = Code.insufficientAuthentication
    public static let insufficientEncryption = Code.insufficientEncryption
    public static let writeNotPermitted = Code.writeNotPermitted
    public static let readNotPermitted = Code.readNotPermitted
    public static let requestNotSupported = Code.requestNotSupported
    public static let unlikelyError = Code.unlikelyError
}
public struct CBError: Error, Sendable {
    public enum Code: Int, Sendable {
        case unknown = 0, invalidParameters, invalidHandle, notConnected, outOfSpace, operationCancelled,
             connectionTimeout, peripheralDisconnected, uuidNotAllowed, alreadyAdvertising, connectionFailed,
             connectionLimitReached, unkownDevice, operationNotSupported, peerRemovedPairingInformation, encryptionTimedOut
    }
    public let code: Code
    public init(_ code: Code) { self.code = code }
    public static let connectionTimeout = Code.connectionTimeout
    public static let peripheralDisconnected = Code.peripheralDisconnected
    public static let peerRemovedPairingInformation = Code.peerRemovedPairingInformation
    public static let encryptionTimedOut = Code.encryptionTimedOut
    public static let connectionFailed = Code.connectionFailed
}

public let CBAdvertisementDataLocalNameKey = "kCBAdvDataLocalName"
public let CBAdvertisementDataServiceUUIDsKey = "kCBAdvDataServiceUUIDs"
public let CBAdvertisementDataManufacturerDataKey = "kCBAdvDataManufacturerData"
public let CBCentralManagerOptionShowPowerAlertKey = "kCBInitOptionShowPowerAlert"
public let CBCentralManagerOptionRestoreIdentifierKey = "kCBInitOptionRestoreIdentifier"
public let CBCentralManagerRestoredStatePeripheralsKey = "kCBRestoredPeripherals"
public let CBCentralManagerRestoredStateScanServicesKey = "kCBRestoredScanServices"
public let CBCentralManagerScanOptionAllowDuplicatesKey = "kCBScanOptionAllowDuplicates"
public let CBConnectPeripheralOptionNotifyOnDisconnectionKey = "kCBConnectOptionNotifyOnDisconnection"
public let CBConnectPeripheralOptionNotifyOnConnectionKey = "kCBConnectOptionNotifyOnConnection"
public let CBConnectPeripheralOptionNotifyOnNotificationKey = "kCBConnectOptionNotifyOnNotification"
public let CBConnectPeripheralOptionEnableAutoReconnect = "kCBConnectOptionEnableAutoReconnect"

public final class CBUUID: NSObject, @unchecked Sendable {
    public let uuidString: String
    private let canonical: String
    public init(string: String) {
        uuidString = string.uppercased()
        let hex = string.uppercased()
        switch hex.count {
        case 4: canonical = "0000\(hex)-0000-1000-8000-00805F9B34FB"
        case 8: canonical = "\(hex)-0000-1000-8000-00805F9B34FB"
        default: canonical = hex
        }
        super.init()
    }
    public convenience init(nsuuid: UUID) { self.init(string: nsuuid.uuidString) }
    public var data: Data {
        let digits = uuidString.replacingOccurrences(of: "-", with: "")
        var bytes: [UInt8] = []
        var index = digits.startIndex
        while index < digits.endIndex, let next = digits.index(index, offsetBy: 2, limitedBy: digits.endIndex) {
            bytes.append(UInt8(digits[index ..< next], radix: 16) ?? 0); index = next
        }
        return Data(bytes)
    }
    public override func isEqual(_ object: Any?) -> Bool { (object as? CBUUID)?.canonical == canonical }
    public override var hash: Int { canonical.hashValue }
    public override var description: String { uuidString }
}

open class CBAttribute: NSObject, @unchecked Sendable {
    public let uuid: CBUUID
    init(uuid: CBUUID) { self.uuid = uuid }
}

public final class CBService: CBAttribute, @unchecked Sendable {
    public unowned(unsafe) let peripheral: CBPeripheral
    public internal(set) var characteristics: [CBCharacteristic]?
    public let isPrimary = true
    init(uuid: CBUUID, peripheral: CBPeripheral) { self.peripheral = peripheral; super.init(uuid: uuid) }
}

public final class CBCharacteristic: CBAttribute, @unchecked Sendable {
    public unowned(unsafe) let service: CBService?
    public let properties: CBCharacteristicProperties
    public internal(set) var value: Data?
    public internal(set) var isNotifying = false
    init(uuid: CBUUID, properties: CBCharacteristicProperties, service: CBService) {
        self.properties = properties; self.service = service; super.init(uuid: uuid)
    }
}

open class CBPeer: NSObject, @unchecked Sendable {
    public let identifier: UUID
    init(identifier: UUID) { self.identifier = identifier }
}

public protocol CBPeripheralDelegate: AnyObject {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?)
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService])
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral)
}
public extension CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {}
    func peripheral(_ peripheral: CBPeripheral, didModifyServices invalidatedServices: [CBService]) {}
    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {}
}

public protocol CBCentralManagerDelegate: AnyObject {
    func centralManagerDidUpdateState(_ central: CBCentralManager)
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber)
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral)
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?)
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?)
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any])
}
public extension CBCentralManagerDelegate {
    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral, advertisementData: [String: Any], rssi RSSI: NSNumber) {}
    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {}
    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {}
    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {}
    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {}
}

// MARK: - Simulation

/// Behaviour of one simulated GATT peripheral. Callbacks run on the owning central's queue.
open class CBSimulatedDevice: @unchecked Sendable {
    public let identifier: UUID
    public var name: String?
    public var advertisedServices: [CBUUID]
    /// service UUID -> [(characteristic UUID, properties)]
    public var gatt: [(service: CBUUID, characteristics: [(CBUUID, CBCharacteristicProperties)])]
    public var rssi: Int = -60
    public var maximumWriteLength = 182
    public init(identifier: UUID = UUID(), name: String?, advertisedServices: [CBUUID],
                gatt: [(service: CBUUID, characteristics: [(CBUUID, CBCharacteristicProperties)])]) {
        self.identifier = identifier; self.name = name; self.advertisedServices = advertisedServices; self.gatt = gatt
    }
    /// Return the value for a read, or nil to answer with an ATT error.
    open func read(_ characteristic: CBUUID, peripheral: CBPeripheral) -> Data? { nil }
    /// Called for every write; return an error to fail a with-response write.
    open func write(_ data: Data, to characteristic: CBUUID, type: CBCharacteristicWriteType, peripheral: CBPeripheral) -> Error? { nil }
    open func didConnect(_ peripheral: CBPeripheral) {}
    open func notificationsChanged(_ characteristic: CBUUID, enabled: Bool, peripheral: CBPeripheral) {}
}

public final class CBSimulation: @unchecked Sendable {
    public static let shared = CBSimulation()
    private let lock = NSLock()
    private var devices: [UUID: CBSimulatedDevice] = [:]
    private var inRange: Set<UUID> = []
    public var managerState: CBManagerState = .poweredOn
    private(set) var centrals: [WeakCentral] = []
    struct WeakCentral { weak var value: CBCentralManager? }
    /// Every operation a driver performed, for assertions in tests.
    public private(set) var operations: [String] = []

    public func reset() {
        lock.lock(); devices = [:]; inRange = []; operations = []; centrals = []; managerState = .poweredOn; lock.unlock()
    }
    public func add(_ device: CBSimulatedDevice, inRange: Bool = true) {
        lock.lock(); devices[device.identifier] = device; if inRange { self.inRange.insert(device.identifier) }; lock.unlock()
    }
    public func setInRange(_ id: UUID, _ value: Bool) {
        lock.lock(); if value { inRange.insert(id) } else { inRange.remove(id) }; lock.unlock()
        if !value { for central in allCentrals() { central.simulateLinkLoss(id) } }
        else { for central in allCentrals() { central.simulateComeBack(id) } }
    }
    func device(_ id: UUID) -> CBSimulatedDevice? { lock.lock(); defer { lock.unlock() }; return devices[id] }
    func isInRange(_ id: UUID) -> Bool { lock.lock(); defer { lock.unlock() }; return inRange.contains(id) }
    func visibleDevices() -> [CBSimulatedDevice] { lock.lock(); defer { lock.unlock() }; return devices.values.filter { inRange.contains($0.identifier) } }
    func record(_ op: String) { lock.lock(); operations.append(op); lock.unlock() }
    func register(_ central: CBCentralManager) { lock.lock(); centrals.append(WeakCentral(value: central)); lock.unlock() }
    func allCentrals() -> [CBCentralManager] { lock.lock(); defer { lock.unlock() }; return centrals.compactMap(\.value) }
    public func clearOperations() { lock.lock(); operations = []; lock.unlock() }
}

open class CBManager: NSObject, @unchecked Sendable {
    public internal(set) var state: CBManagerState = .unknown
}

public final class CBCentralManager: CBManager, @unchecked Sendable {
    public weak var delegate: CBCentralManagerDelegate?
    let queue: DispatchQueue
    public private(set) var isScanning = false
    private var scanServices: [CBUUID]?
    private var known: [UUID: CBPeripheral] = [:]
    private var pendingConnects: Set<UUID> = []

    public init(delegate: CBCentralManagerDelegate?, queue: DispatchQueue?, options: [String: Any]? = nil) {
        self.delegate = delegate
        self.queue = queue ?? .main
        super.init()
        CBSimulation.shared.register(self)
        self.queue.async { [weak self] in
            guard let self else { return }
            self.state = CBSimulation.shared.managerState
            self.delegate?.centralManagerDidUpdateState(self)
        }
    }
    public convenience override init() { self.init(delegate: nil, queue: nil) }

    func peripheral(for device: CBSimulatedDevice) -> CBPeripheral {
        if let p = known[device.identifier] { return p }
        let p = CBPeripheral(identifier: device.identifier, name: device.name, central: self)
        known[device.identifier] = p
        return p
    }

    public func scanForPeripherals(withServices serviceUUIDs: [CBUUID]?, options: [String: Any]? = nil) {
        CBSimulation.shared.record("scan")
        isScanning = true; scanServices = serviceUUIDs
        queue.async { [weak self] in self?.deliverAdvertisements() }
    }
    func deliverAdvertisements() {
        guard isScanning else { return }
        for device in CBSimulation.shared.visibleDevices() {
            if let services = scanServices, !services.isEmpty, !services.contains(where: { device.advertisedServices.contains($0) }) { continue }
            let p = peripheral(for: device)
            var adv: [String: Any] = [CBAdvertisementDataServiceUUIDsKey: device.advertisedServices]
            if let name = device.name { adv[CBAdvertisementDataLocalNameKey] = name }
            delegate?.centralManager(self, didDiscover: p, advertisementData: adv, rssi: NSNumber(value: device.rssi))
            if !isScanning { break }
        }
    }
    public func stopScan() { CBSimulation.shared.record("stopScan"); isScanning = false }

    public func retrievePeripherals(withIdentifiers identifiers: [UUID]) -> [CBPeripheral] {
        identifiers.compactMap { id in CBSimulation.shared.device(id).map { peripheral(for: $0) } }
    }
    public func retrieveConnectedPeripherals(withServices serviceUUIDs: [CBUUID]) -> [CBPeripheral] {
        known.values.filter { $0.state == .connected }
    }

    public func connect(_ peripheral: CBPeripheral, options: [String: Any]? = nil) {
        CBSimulation.shared.record("connect \(peripheral.identifier.uuidString.prefix(8))")
        peripheral.state = .connecting
        pendingConnects.insert(peripheral.identifier)
        queue.async { [weak self] in self?.completeConnect(peripheral) }
    }
    func completeConnect(_ peripheral: CBPeripheral) {
        guard pendingConnects.contains(peripheral.identifier), CBSimulation.shared.isInRange(peripheral.identifier),
              let device = CBSimulation.shared.device(peripheral.identifier) else { return }
        pendingConnects.remove(peripheral.identifier)
        peripheral.state = .connected
        delegate?.centralManager(self, didConnect: peripheral)
        device.didConnect(peripheral)
    }
    public func cancelPeripheralConnection(_ peripheral: CBPeripheral) {
        CBSimulation.shared.record("cancel \(peripheral.identifier.uuidString.prefix(8))")
        pendingConnects.remove(peripheral.identifier)
        let wasConnected = peripheral.state == .connected || peripheral.state == .connecting
        peripheral.state = .disconnected
        peripheral.invalidateGatt()
        if wasConnected {
            queue.async { [weak self] in
                guard let self else { return }
                self.delegate?.centralManager(self, didDisconnectPeripheral: peripheral, error: nil)
            }
        }
    }
    func simulateLinkLoss(_ id: UUID) {
        queue.async { [weak self] in
            guard let self, let p = self.known[id], p.state == .connected else { return }
            p.state = .disconnected; p.invalidateGatt()
            self.delegate?.centralManager(self, didDisconnectPeripheral: p, error: CBError(.connectionTimeout))
        }
    }
    func simulateComeBack(_ id: UUID) {
        queue.async { [weak self] in
            guard let self else { return }
            if let p = self.known[id], self.pendingConnects.contains(id) { self.completeConnect(p) }
            self.deliverAdvertisements()
        }
    }
    /// Simulates a power state change (Bluetooth off/on).
    public func simulateState(_ state: CBManagerState) {
        queue.async { [weak self] in
            guard let self else { return }
            self.state = state; self.delegate?.centralManagerDidUpdateState(self)
        }
    }
}

public final class CBPeripheral: CBPeer, @unchecked Sendable {
    public weak var delegate: CBPeripheralDelegate?
    public internal(set) var name: String?
    public internal(set) var state: CBPeripheralState = .disconnected
    public internal(set) var services: [CBService]?
    public var canSendWriteWithoutResponse: Bool { state == .connected }
    unowned(unsafe) let central: CBCentralManager

    init(identifier: UUID, name: String?, central: CBCentralManager) {
        self.name = name; self.central = central; super.init(identifier: identifier)
    }
    private var device: CBSimulatedDevice? { CBSimulation.shared.device(identifier) }
    func invalidateGatt() { services = nil }

    public func discoverServices(_ serviceUUIDs: [CBUUID]?) {
        CBSimulation.shared.record("discoverServices")
        central.queue.async { [weak self] in
            guard let self, self.state == .connected, let device = self.device else { return }
            self.services = device.gatt.filter { serviceUUIDs == nil || serviceUUIDs!.contains($0.service) }
                .map { CBService(uuid: $0.service, peripheral: self) }
            self.delegate?.peripheral(self, didDiscoverServices: nil)
        }
    }
    public func discoverCharacteristics(_ uuids: [CBUUID]?, for service: CBService) {
        central.queue.async { [weak self] in
            guard let self, self.state == .connected, let device = self.device,
                  let entry = device.gatt.first(where: { $0.service == service.uuid }) else { return }
            service.characteristics = entry.characteristics.filter { uuids == nil || uuids!.contains($0.0) }
                .map { CBCharacteristic(uuid: $0.0, properties: $0.1, service: service) }
            self.delegate?.peripheral(self, didDiscoverCharacteristicsFor: service, error: nil)
        }
    }
    public func setNotifyValue(_ enabled: Bool, for characteristic: CBCharacteristic) {
        CBSimulation.shared.record("notify \(characteristic.uuid.uuidString) \(enabled)")
        central.queue.async { [weak self] in
            guard let self, self.state == .connected else { return }
            characteristic.isNotifying = enabled
            self.delegate?.peripheral(self, didUpdateNotificationStateFor: characteristic, error: nil)
            self.device?.notificationsChanged(characteristic.uuid, enabled: enabled, peripheral: self)
        }
    }
    public func readValue(for characteristic: CBCharacteristic) {
        CBSimulation.shared.record("read \(characteristic.uuid.uuidString)")
        central.queue.async { [weak self] in
            guard let self, self.state == .connected, let device = self.device else { return }
            if let data = device.read(characteristic.uuid, peripheral: self) {
                characteristic.value = data
                self.delegate?.peripheral(self, didUpdateValueFor: characteristic, error: nil)
            } else {
                self.delegate?.peripheral(self, didUpdateValueFor: characteristic, error: CBATTError(.readNotPermitted))
            }
        }
    }
    public func writeValue(_ data: Data, for characteristic: CBCharacteristic, type: CBCharacteristicWriteType) {
        CBSimulation.shared.record("write \(characteristic.uuid.uuidString) \(data.count)")
        central.queue.async { [weak self] in
            guard let self, self.state == .connected, let device = self.device else { return }
            let error = device.write(data, to: characteristic.uuid, type: type, peripheral: self)
            if type == .withResponse { self.delegate?.peripheral(self, didWriteValueFor: characteristic, error: error) }
        }
    }
    public func readRSSI() {
        central.queue.async { [weak self] in
            guard let self, let device = self.device else { return }
            self.delegate?.peripheral(self, didReadRSSI: NSNumber(value: device.rssi), error: nil)
        }
    }
    public func maximumWriteValueLength(for type: CBCharacteristicWriteType) -> Int { device?.maximumWriteLength ?? 20 }

    /// Simulation: push a notification for a characteristic the driver subscribed to.
    public func simulateNotify(_ uuid: CBUUID, _ data: Data) {
        central.queue.async { [weak self] in
            guard let self, self.state == .connected,
                  let characteristic = self.services?.compactMap({ $0.characteristics }).joined().first(where: { $0.uuid == uuid }),
                  characteristic.isNotifying else { return }
            characteristic.value = data
            self.delegate?.peripheral(self, didUpdateValueFor: characteristic, error: nil)
        }
    }
}
