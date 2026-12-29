import CoreBluetooth
import Foundation

/// How a sensor type is found over BLE.
public struct SensorDiscoveryConfig: Equatable, Sendable {
    /// Service UUIDs to scan for. `nil` scans everything, for name-based discovery.
    public let scanServices: [CBUUID]?

    /// True when the sensor puts glucose in its advertisement and needs no GATT
    /// connection; false when it requires a connection and vendor handshake (Anytime).
    public let usesBroadcast: Bool

    /// Service and notify characteristic to subscribe to purely to keep the app
    /// awake, or `nil` when the sensor cannot serve as a heartbeat source.
    public let heartbeat: (service: CBUUID, notify: CBUUID)?

    public init(scanServices: [CBUUID]?, usesBroadcast: Bool, heartbeat: (service: CBUUID, notify: CBUUID)?) {
        self.scanServices = scanServices
        self.usesBroadcast = usesBroadcast
        self.heartbeat = heartbeat
    }

    public static func == (lhs: SensorDiscoveryConfig, rhs: SensorDiscoveryConfig) -> Bool {
        lhs.scanServices == rhs.scanServices
            && lhs.usesBroadcast == rhs.usesBroadcast
            && lhs.heartbeat?.service == rhs.heartbeat?.service
            && lhs.heartbeat?.notify == rhs.heartbeat?.notify
    }
}

public enum SensorUUID {
    public static let anytimePrimary = CBUUID(string: "00001000-1212-efde-1523-785feabcd123")
    public static let anytimeNotify = CBUUID(string: "00001001-1212-efde-1523-785feabcd123")
    public static let anytimeLegacyService = CBUUID(string: "FFF0")
    public static let anytimeLegacyNotify = CBUUID(string: "FFF2")
}

public extension SensorType {
    var discoveryConfig: SensorDiscoveryConfig {
        switch self {
        case .anytime:
            // Name-based discovery (AnytimeProtocol.isAnytimeDevice): scan without a
            // service filter so a sensor that advertises only its name is still found.
            // The GATT service UUIDs are used after connect, in AnytimeSensorManager.
            return SensorDiscoveryConfig(
                scanServices: nil,
                usesBroadcast: false,
                heartbeat: (service: SensorUUID.anytimePrimary, notify: SensorUUID.anytimeNotify)
            )
        }
    }
}
