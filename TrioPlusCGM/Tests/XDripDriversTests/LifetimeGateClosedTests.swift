// SPDX-License-Identifier: AGPL-3.0-or-later
// Control for Tests/LifetimeExperimentTests: the same lifetime paths with the experiment
// closed (as in every Release build and every run on a device). Each must refuse before
// anything above the manufacturer lifetime is written or published.
import CoreBluetooth
import Foundation
import XCTest
import TrioPlusCGMCore
@testable import XDripDrivers

private final class SilentDelegate: CGMTransmitterDelegate, BluetoothTransmitterDelegate {
    func cgmTransmitterInfoReceived(glucoseData: inout [GlucoseData], transmitterBatteryInfo: TransmitterBatteryInfo?, sensorAge: TimeInterval?) {}
    func newSensorDetected(sensorStartDate: Date?) {}
    func sensorStopDetected() {}
    func sensorNotDetected() {}
    func errorOccurred(xDripError: XdripError) {}
    func didConnectTo(bluetoothTransmitter: BluetoothTransmitter) {}
    func didDisconnectFrom(bluetoothTransmitter: BluetoothTransmitter) {}
    func deviceDidUpdateBluetoothState(state: CBManagerState, bluetoothTransmitter: BluetoothTransmitter) {}
    func transmitterNeedsPairing(bluetoothTransmitter: BluetoothTransmitter) {}
    func successfullyPaired() {}
    func pairingFailed() {}
    func error(message: String) {}
    func heartBeat() {}
}

final class LifetimeGateClosedTests: XCTestCase {
    private let day: TimeInterval = 86400

    func testGateIsClosedByDefault() {
        XCTAssertFalse(LifetimeExperiment.isOpen)
        XCTAssertFalse(TrioPlusDriverPolicy.allowsLifetimeOverride)
    }

    func testOttaiActivationOffersOnlyTheManufacturerLifetime() {
        let fourteen: Int64 = 14 * 86_400_000
        XCTAssertEqual(OttaiConstants.activationMaxActiveCandidatesMs(cloudActiveExpireMs: fourteen), [fourteen])
        XCTAssertEqual(OttaiConstants.activationMaxActiveCandidatesMs(cloudActiveExpireMs: 0), [OttaiConstants.defaultActiveExpireMs])
    }

    private func transmitter(_ id: String, _ bluetoothID: String, _ delegate: SilentDelegate,
                             transcript: @escaping (String) -> Void) -> CGMOttaiTransmitter {
        let t = CGMOttaiTransmitter(address: bluetoothID, name: "Ottai protocol test", sensorId: id,
                                    bluetoothTransmitterDelegate: delegate, cGMTransmitterDelegate: delegate)
        t.lifetimeTestRead = { transcript("R:" + $0) }
        t.lifetimeTestWrite = { uuid, _ in transcript("W:" + uuid); return true }
        let account = OttaiAccountContext(apiBase: OttaiConstants.apiBase, userId: "fixture-user", login: "fixture@example.invalid", generation: "g")
        _ = OttaiRegistry.saveActivationCheckpoint(OttaiActivationAttempt(sensorID: id, bluetoothID: bluetoothID,
            apiBase: account.apiBase, userID: account.userId, authorizedAtMs: Int64(Date().timeIntervalSince1970 * 1000)))
        t.configureLifetimeTest(sessionKeyHex: "00112233445566778899aabbccddeeff", account: account)
        return t
    }

    private func clean(_ id: String) {
        for prefix in ["ottai_active_time_", "ottai_accepted_max_active_", "ottai_lifetime_evidence_", "ottai_lifetime_intent_",
                       "ottai_lifetime_status_", "ottai_activation_checkpoint_", "ottai_activation_status_", "ottai_last_datano_",
                       "ottai_act_tried_"] {
            UserDefaults.standard.removeObject(forKey: prefix + id)
        }
    }

    func testOttaiActiveRewriteIsRefusedAtTheEntryAndAtTheWrite() {
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).uppercased()
        let bluetoothID = UUID().uuidString, delegate = SilentDelegate()
        defer { clean(id) }
        OttaiRegistry.saveActiveTimeMs(id, Int64(Date().timeIntervalSince1970 * 1000) - 2 * 86_400_000)
        OttaiRegistry.saveAcceptedMaxActive(id, 15 * 86_400_000, evidence: .sensorReadback)
        var transcript: [String] = []
        let t = transmitter(id, bluetoothID, delegate) { transcript.append($0) }
        defer { t.disconnectLifetimeTest(); t.prepareForRelease() }
        // Public entry point: refused without touching the transport.
        t.extendActiveSensorLifetime()
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertTrue(transcript.isEmpty)
        XCTAssertEqual(OttaiRegistry.lifetimeStatus(id), TrioPlusDriverPolicy.lifetimeOverrideRefusal)
        // Even when the internal transaction is entered directly, the write itself is refused.
        t.beginLifetimeTest(activation: false)
        t.receiveLifetimeTest(uuid: OttaiConstants.charCommand, value: [3])
        t.receiveLifetimeTest(uuid: OttaiConstants.charMaxActiveTime, value: (0..<8).map { UInt8(truncatingIfNeeded: UInt64(15 * 86_400) >> ($0 * 8)) })
        XCTAssertFalse(transcript.contains { $0.hasPrefix("W:") }, "\(transcript)")
        XCTAssertFalse(OttaiRegistry.hasLifetimeIntent(id))
        XCTAssertEqual(OttaiRegistry.loadAcceptedMaxActive(id), 15 * 86_400_000)
        XCTAssertEqual(OttaiRegistry.lifetimeStatus(id), TrioPlusDriverPolicy.lifetimeOverrideRefusal)
    }

    func testOttaiActivationWriteAboveTheManufacturerLifetimeIsRefused() {
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).uppercased()
        let bluetoothID = UUID().uuidString, delegate = SilentDelegate()
        defer { clean(id) }
        var transcript: [String] = []
        let t = transmitter(id, bluetoothID, delegate) { transcript.append($0) }
        defer { t.disconnectLifetimeTest(); t.prepareForRelease() }
        t.beginLifetimeTest(activation: true, targetMs: OttaiConstants.extendedLifetimeMs)
        XCTAssertFalse(transcript.contains { $0.hasPrefix("W:") }, "\(transcript)")
        XCTAssertEqual(OttaiRegistry.lifetimeStatus(id), TrioPlusDriverPolicy.lifetimeOverrideRefusal)
    }

    func testGS1ContinuedReadingIsUnavailable() {
        let identity = UUID().uuidString
        GS1ExtendedReadingConsent.setEnabled(true, identity: identity)
        XCTAssertFalse(GS1ExtendedReadingConsent.isEnabled(identity))
        XCTAssertNil(GS1ExtendedReadingConsent.token(identity))
        let start = Date(timeIntervalSince1970: 1_790_000_000), date = start.addingTimeInterval(20160 * 60)
        XCTAssertFalse(GS1Policy.mayPublish(index: 20160, timestamp: date, start: start, now: date, live: true, confirmed: true))
    }

    func testSourceControllerRefusesAndIgnoresLifetimeProgress() throws {
        var state = SourceState(model: .ottaiCN, identity: SensorIdentity(primary: "AABBCCDDEEFF"))
        state.session.sensorStart = Date().addingTimeInterval(-2 * day)
        let controller = SourceController(state: state, makeBridge: { m, i, a in XDripDriverBridge(model: m, identity: i, gs1StartAuthorized: a) })
        XCTAssertFalse(controller.requestLifetimeExtension())
        controller.beginActivationLifetimeRecord()
        controller.handle(.lifetimeProgress(.sent(target: 30 * day)))
        XCTAssertNil(controller.state.lifetime?.extensionRecord)
        // A reported longer parameter is displayed, but the accepted lifetime stays rated.
        controller.handle(.lifetime(30 * day))
        controller.handle(.lifetimeParameter(30 * day, .sensorReadback))
        XCTAssertEqual(controller.state.session.lifetime, 15 * day)
        XCTAssertEqual(controller.state.lifetime?.parameter?.value, 30 * day)
        let p = LifetimePresentation.make(session: controller.state.session, lifetime: controller.state.lifetime, now: Date())
        XCTAssertFalse(p.extensionActionAvailable)
        XCTAssertFalse(p.rows.contains { $0.id == "simulation" })
    }

    func testSavedSimulationRecordIsDroppedOnRestore() throws {
        var state = SourceState(model: .ottaiCN, identity: SensorIdentity(primary: "AABBCCDDEEFF"))
        let start = Date().addingTimeInterval(-2 * day)
        state.session.sensorStart = start
        var lifetime = LifetimeState(parameter: LifetimeParameter(value: 30 * day, source: .sensorReadback, observedAt: Date()))
        var old = LifetimeExtensionRecord(kind: .activeRewrite, target: 30 * day, originalLifetime: 15 * day, sessionStart: start, requestedAt: start, isSimulation: true)
        old.fail(at: start, detail: "x")
        lifetime.begin(old)
        lifetime.begin(LifetimeExtensionRecord(kind: .activeRewrite, target: 30 * day, originalLifetime: 15 * day, sessionStart: start, requestedAt: start, isSimulation: true))
        state.lifetime = lifetime
        let restored = SourceController(state: try JSONDecoder().decode(SourceState.self, from: JSONEncoder().encode(state)))
        XCTAssertNil(restored.state.lifetime?.extensionRecord)
        XCTAssertEqual(restored.state.lifetime?.history, [])
        XCTAssertEqual(restored.state.lifetime?.parameter?.source, .sensorReadback)
    }

    func testStateSavedBeforeLifetimeFieldsStillDecodes() throws {
        let state = SourceState(model: .aidex, identity: SensorIdentity(primary: "X"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        json.removeValue(forKey: "lifetime")
        let decoded = try JSONDecoder().decode(SourceState.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertNil(decoded.lifetime)
        let lifetimeJSON = Data(#"{"parameter":{"value":1296000,"source":"cloud","observedAt":0}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(LifetimeState.self, from: lifetimeJSON).history, [])
    }
}
