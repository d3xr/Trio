// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import CoreBluetooth

/// A setup scan collects advertisements only. The setup bridge never starts a CGM driver.
public final class AidexDiscovery {
    public struct Candidate: Equatable, Sendable {
        public let id: UUID
        public let name: String
        public let serial: String
        public let rssi: Int
    }

    private var bridge: XDripDriverBridge?
    private var scanner: CGMAidexTransmitter?

    public init() {}

    public func scan(completion: @escaping ([Candidate], String?) -> Void) {
        stop()
        let bridge = XDripDriverBridge(model: .aidex, identity: SensorIdentity(primary: ""))
        self.bridge = bridge
        bridge.onAidexScan = { [weak self, weak bridge] results in
            guard let self, let bridge, self.bridge === bridge else { return }
            self.stop()
            completion(results, nil)
        }
        let scanner = CGMAidexTransmitter(address: nil, name: nil, bluetoothTransmitterDelegate: bridge,
            cGMAidexTransmitterDelegate: bridge, sensorSerialNumber: nil, cGMTransmitterDelegate: bridge,
            nonFixedSlopeEnabled: false, webOOPEnabled: true)
        self.scanner = scanner
        scanner.scanForDevices()
    }

    public func stop() {
        bridge?.onAidexScan = nil
        scanner?.prepareForRelease()
        scanner = nil
        bridge = nil
    }

    /// The imported driver's serial parser accepts the 8–14 alphanumeric characters after X-.
    /// For discovery a manufacturer prefix is required, while manual entry also accepts the bare serial.
    public static func normalizedSerial(_ value: String) -> String? {
        parse(value, requireBrand: false)
    }

    static func advertisedSerial(_ value: String) -> String? {
        parse(value, requireBrand: true)
    }

    private static func parse(_ value: String, requireBrand: Bool) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.allSatisfy({ $0 < 128 }) else { return nil }
        var serial = trimmed.uppercased()
        if let brand = ["AIDEX", "LINX", "LUMIFLEX", "CGM"].first(where: {
            serial.hasPrefix($0 + " ") || serial.hasPrefix($0 + "-")
        }) {
            serial = String(serial.dropFirst(brand.count + 1)).trimmingCharacters(in: .whitespaces)
        } else if requireBrand { return nil }
        if serial.hasPrefix("X-") { serial.removeFirst(2) }
        guard (8...14).contains(serial.count), serial.allSatisfy({ $0.isLetter || $0.isNumber }) else { return nil }
        return serial
    }

    static func candidates(_ devices: [DiscoveredAidexSensor]) -> [Candidate] {
        devices.compactMap { device in
            guard let serial = advertisedSerial(device.name) else { return nil }
            return Candidate(id: device.peripheral.identifier, name: device.name, serial: serial, rssi: device.rssi)
        }
    }

    static func select(_ candidates: [Candidate], serial: String, identifier: UUID?) -> Candidate? {
        guard let expected = normalizedSerial(serial) else { return nil }
        let matches = candidates.filter { $0.serial == expected && (identifier == nil || $0.id == identifier) }
        return matches.count == 1 ? matches.first : nil
    }
}

/// A queued notification or a stale factory timestamp after CLEAR_STORAGE cannot establish a new session.
struct AidexResetBoundary {
    let previousStartMs: Int64
    let requestedAtMs: Int64

    func accepts(_ startMs: Int64, nowMs: Int64) -> Bool {
        startMs > previousStartMs && startMs >= requestedAtMs - 120_000 && startMs <= nowMs + 300_000
    }
}
