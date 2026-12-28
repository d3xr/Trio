// SPDX-License-Identifier: AGPL-3.0-or-later
// Simulated GS1 CN sensor driven through the real imported scanner code.
// Linux only: it relies on the CoreBluetooth simulation shim.
#if os(Linux)
import CoreBluetooth
import Foundation
import XCTest
@testable import XDripDrivers

private final class SimulatedGS1: CBSimulatedDevice, @unchecked Sendable {
    // Device Information: little-endian MAC, as on factory GS1/SISENSING sensors.
    static let macLE: [UInt8] = [0x66, 0x55, 0x44, 0x33, 0x22, 0xC1]
    init(name: String) {
        super.init(name: name, advertisedServices: [CBUUID(string: GS1ChineseProtocol.serviceUUID)], gatt: [
            (CBUUID(string: GS1ChineseProtocol.serviceUUID), [
                (CBUUID(string: GS1ChineseProtocol.notifyUUID), [.notify]),
                (CBUUID(string: GS1ChineseProtocol.writeUUID), [.write])
            ]),
            (CBUUID(string: "180A"), [
                (CBUUID(string: "2A25"), [.read]), (CBUUID(string: "2A24"), [.read]), (CBUUID(string: "2A29"), [.read])
            ])
        ])
    }
    override func read(_ characteristic: CBUUID, peripheral: CBPeripheral) -> Data? {
        switch characteristic.uuidString {
        case "2A25": return Data(Self.macLE)
        case "2A24": return Data("GS1".utf8)
        case "2A29": return Data("SISENSING".utf8)
        default: return nil
        }
    }
}

final class GS1SimulationTests: XCTestCase {
    override func setUp() { CBSimulation.shared.reset() }

    func testFinderMatchesCodeReadsMACAndNeverTouchesGlucoseService() {
        CBSimulation.shared.add(SimulatedGS1(name: "GEPD802J"))
        CBSimulation.shared.add(SimulatedGS1(name: "OTHER123"))
        let finder = GS1SensorFinder()
        let scanned = expectation(description: "scan")
        var candidates: [GS1SensorFinder.Candidate] = []
        finder.scan(code: "gepd802j") { found, error in
            XCTAssertNil(error)
            candidates = found
            scanned.fulfill()
        }
        wait(for: [scanned], timeout: 20)
        XCTAssertEqual(candidates.map(\.name), ["GEPD802J"], "only the sensor matching the printed code")
        let probed = expectation(description: "mac")
        var mac: String?
        finder.readMAC(of: candidates[0].id) { mac = $0; probed.fulfill() }
        wait(for: [probed], timeout: 15)
        XCTAssertEqual(mac, "C1:22:33:44:55:66")
        finder.stop()
        let ops = CBSimulation.shared.operations
        XCTAssertFalse(ops.contains { $0.hasPrefix("write") }, "setup never writes to the sensor: \(ops)")
        XCTAssertFalse(ops.contains { $0.contains(GS1ChineseProtocol.notifyUUID) }, "setup never subscribes to glucose data")
    }

    func testUnsupportedCodeIsRejectedWithoutScanning() {
        let finder = GS1SensorFinder()
        var message: String?
        finder.scan(code: "P1234567") { _, error in message = error }
        XCTAssertNotNil(message)
        XCTAssertTrue(CBSimulation.shared.operations.isEmpty)
    }

    func testGS1DriverDoesNotStartWithoutCalculationEngine() {
        #if DEBUG
        GS1EngineAvailability.testEngineInstalled = false
        #endif
        let bridge = XDripDriverBridge(model: .sibionicsGS1CN, identity: SensorIdentity(primary: "GEPD802J", secondary: "C1:22:33:44:55:66"),
                                       gs1StartAuthorized: true)
        XCTAssertThrowsError(try bridge.start(bluetoothIdentifier: UUID())) { error in
            XCTAssertEqual(error as? DriverStartError, .unavailable("GS1Native calculation library is not part of this build"))
        }
        XCTAssertTrue(CBSimulation.shared.operations.isEmpty)
    }
}
#endif
