// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: public wrapper over the imported GS1 setup scanner. Scanning never
// connects; reading the MAC connects only to Device Information (180A) of the
// candidate the user picked and never touches the GS1 data service (FF31/FF32).
import Foundation

public final class GS1SensorFinder {
    public struct Candidate: Equatable, Sendable {
        public let id: UUID
        public let name: String
        public let rssi: Int
    }

    private var scanner: GS1PeripheralScanner?
    private var found: [UUID: GS1PeripheralScanner.Candidate] = [:]

    public init() {}

    /// Sensor code printed on the package. Nil when the code is not a supported CN code.
    public static func normalizedCode(_ code: String) -> String? { GS1Setup.normalizedCode(code) }

    /// Scans for about 12 seconds and returns candidates whose advertised name matches the code.
    public func scan(code: String, completion: @escaping ([Candidate], String?) -> Void) {
        stop()
        guard let normalized = GS1Setup.normalizedCode(code) else {
            completion([], "The GS1 sensor code is not a supported CN code"); return
        }
        scanner = GS1PeripheralScanner(code: normalized) { [weak self] candidates, error in
            self?.found = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
            completion(candidates.map { Candidate(id: $0.id, name: $0.name, rssi: $0.rssi) }, error)
        }
    }

    /// Reads the MAC from Device Information of the selected candidate, if the sensor exposes it.
    public func readMAC(of id: UUID, completion: @escaping (String?) -> Void) {
        guard let scanner, let candidate = found[id] else { completion(nil); return }
        scanner.readMAC(from: candidate) { mac in completion(mac?.string) }
    }

    public func stop() {
        scanner?.stop()
        scanner = nil
    }
}
