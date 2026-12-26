// SPDX-License-Identifier: AGPL-3.0-or-later
// Sensor lifetime functions as the Trio++ app runs them: no LifetimeExperiment is open, as in
// every Release build. The Ottai transport is the owner's Debug seam (no CoreBluetooth
// peripheral, no radio); glucose is synthetic and the only consumer is `delivered`.
//
// Checks, per model: what the app offers, that request / Bluetooth answer / parameter read-back /
// observed effect stay separate and which samples are admitted in each session.
import CoreBluetooth
import Foundation
import XCTest
import TrioPlusCGMCore
@testable import XDripDrivers

private let day: TimeInterval = 86400

private func spin(until condition: () -> Bool, timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertTrue(condition(), "condition not reached in \(timeout) s", file: file, line: line)
}

private func flushMain() {
    var done = false
    DispatchQueue.main.async { done = true }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}

private final class AppClock {
    var now: Date
    init(_ now: Date) { self.now = now }
    var milliseconds: Int64 { Int64(now.timeIntervalSince1970 * 1000) }
}

/// One active Ottai sensor wired through SourceController → bridge → xDrip+ driver.
private final class AppOttai {
    let clock: AppClock
    let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).uppercased()
    let bluetoothID = UUID()
    let account = OttaiAccountContext(apiBase: OttaiConstants.apiBase, userId: "fixture-user",
                                      login: "fixture@example.invalid", generation: "fixture-generation")
    let originalStart: Date
    var transcript: [String] = []
    var payloads: [(String, [UInt8])] = []
    var delivered: [AcceptedReading] = []
    var saved: SourceState?
    private(set) var controller: SourceController!
    private(set) var bridge: XDripDriverBridge?
    var transmitter: CGMOttaiTransmitter { bridge!.ottaiTransmitterForTesting! }

    init(clock: AppClock, connected: Bool = true) {
        self.clock = clock
        originalStart = clock.now.addingTimeInterval(-2 * day)
        OttaiRegistry.saveActiveTimeMs(id, Int64(originalStart.timeIntervalSince1970 * 1000))
        OttaiRegistry.saveLastDataNo(id, 2_880)
        OttaiRegistry.saveAcceptedMaxActive(id, 15 * 86_400_000, evidence: .sensorReadback)
        _ = OttaiRegistry.saveActivationCheckpoint(OttaiActivationAttempt(sensorID: id, bluetoothID: bluetoothID.uuidString,
            apiBase: account.apiBase, userID: account.userId, authorizedAtMs: clock.milliseconds))
        var state = SourceState(model: .ottaiCN, identity: SensorIdentity(primary: id))
        state.session.bluetoothIdentifier = bluetoothID
        state.session.sensorStart = originalStart
        state.session.sensorStartConfirmed = true
        state.session.observedState = .active
        launch(state, connected: connected)
    }

    func launch(_ state: SourceState, connected: Bool = true) {
        controller = SourceController(state: state, now: { [clock] in clock.now }, makeBridge: { [weak self] model, identity, authorized in
            let bridge = XDripDriverBridge(model: model, identity: identity, gs1StartAuthorized: authorized)
            self?.bridge = bridge
            return bridge
        })
        controller.onGlucose = { [weak self] in self?.delivered += $0 }
        controller.onStateChange = { [weak self] in self?.saved = $0 }
        XCTAssertNil(controller.connect())
        let t = transmitter
        t.streamingTestNow = { [clock] in clock.milliseconds }
        t.lifetimeTestRead = { [weak self] uuid in self?.transcript.append("R:" + uuid) }
        t.lifetimeTestWrite = { [weak self] uuid, bytes in
            self?.transcript.append("W:" + uuid); self?.payloads.append((uuid, bytes)); return true
        }
        t.configureLifetimeTest(sessionKeyHex: "00112233445566778899aabbccddeeff", account: account, initialStatus: connected ? 3 : -1)
        if connected { controller.handle(.connection(.connected)) }
    }

    var record: LifetimeExtensionRecord? { controller.state.lifetime?.extensionRecord }
    var writes: Int { payloads.filter { $0.0 == OttaiConstants.charMaxActiveTime }.count }

    func status(_ value: UInt8) { transmitter.receiveLifetimeTest(uuid: OttaiConstants.charCommand, value: [value]); flushMain() }
    func duration(_ days: Int64) {
        let seconds = UInt64(days * 86_400)
        transmitter.receiveLifetimeTest(uuid: OttaiConstants.charMaxActiveTime,
                                        value: (0..<8).map { UInt8(truncatingIfNeeded: seconds >> ($0 * 8)) })
        flushMain()
    }
    func ack() { transmitter.acknowledgeLifetimeTest(uuid: OttaiConstants.charMaxActiveTime); flushMain() }

    func sensorDelivers(at date: Date, mgdl: Double = 110) {
        var glucose = [GlucoseData(timeStamp: date, glucoseLevelRaw: mgdl)]
        bridge!.cgmTransmitterInfoReceived(glucoseData: &glucose, transmitterBatteryInfo: nil, sensorAge: date.timeIntervalSince(originalStart))
        flushMain()
    }

    func clean() {
        controller.shutdown()
        flushMain()
        for prefix in ["ottai_active_time_", "ottai_provisional_active_time_", "ottai_last_datano_", "ottai_accepted_max_active_",
                       "ottai_lifetime_evidence_", "ottai_lifetime_intent_", "ottai_lifetime_status_", "ottai_activation_checkpoint_",
                       "ottai_activation_status_", "ottai_activation_started_", "ottai_sensor_status_", "ottai_record_size_",
                       "ottai_delivered_datano_", "ottai_act_tried_"] {
            UserDefaults.standard.removeObject(forKey: prefix + id)
        }
    }
}

final class AppLifetimeTests: XCTestCase {
    private let clock = AppClock(Date(timeIntervalSince1970: 1_790_000_000))

    override func setUp() {
        super.setUp()
        #if os(Linux)
        CBSimulation.shared.reset()
        #endif
        XCTAssertFalse(LifetimeExperiment.isOpen, "these tests describe the app, where no experiment is open")
    }

    func testBluetoothStartsFirstScanAndFallsBackOnlyAfterRetrievalMiss() {
        for powered in [false, true] {
            for known in [false, true] {
                for found in [false, true] {
                    var actions: [String] = []
                    BluetoothTransmitter.startTransport(powered: powered, hasIdentifier: known,
                        retrieve: { actions.append("retrieve"); return found },
                        scan: { actions.append("scan") })
                    let expected = known ? (found ? ["retrieve"] : ["retrieve", "scan"]) : ["scan"]
                    XCTAssertEqual(actions, powered ? expected : [])
                }
            }
        }
    }

    func testGS1RadioLossCompletesProbeAndAllowsRetry() {
        for state: CBManagerState in [.poweredOff, .unauthorized, .resetting, .unsupported, .unknown] {
            XCTAssertEqual(GS1PeripheralScanner.radioAction(state, probing: true), .cancelProbe)
        }
        XCTAssertEqual(GS1PeripheralScanner.radioAction(.poweredOn, probing: true), .wait)
        XCTAssertEqual(GS1PeripheralScanner.radioAction(.poweredOn, probing: false), .scan)
        XCTAssertEqual(GS1PeripheralScanner.radioAction(.poweredOff, probing: false), .cancelScan)
    }

    func testPreparedGlobalSensorCanRequestAuthenticationButNotWriteBeforeFreshStatus() throws {
        let defaults = UserDefaults.standard
        let keys = ["ottai_access_token", "ottai_glucose_secret_key", "ottai_user_id", "ottai_api_base",
                    "ottai_session_profile", "ottai_session_generation"]
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).uppercased()
        let uuid = UUID()
        let bridge = XDripDriverBridge(model: .ottaiGlobal, identity: SensorIdentity(primary: id))
        defer {
            bridge.stop()
            OttaiRegistry.removeSensor(id)
            for (key, value) in saved { defaults.set(value, forKey: key) }
        }
        OttaiRegistry.saveApiBase(OttaiConstants.apiBaseGlobal)
        OttaiRegistry.saveSessionProfile(.globalPhone)
        OttaiRegistry.saveUserId("fixture")
        OttaiRegistry.saveAccessToken("fixture-only")
        OttaiRegistry.saveGlucoseSecretKey("fixture-only")
        try bridge.start(bluetoothIdentifier: uuid)
        XCTAssertFalse(bridge.requestActivation())
        OttaiRegistry.setV3CredentialBootstrapPending(id, true)
        XCTAssertEqual(OttaiAccountService.setupStep(sensorId: id, commandStatus: -1).kind, .activate)
        XCTAssertFalse(XDripDriverBridge.acceptsActivationIntent(id: id, status: -1, model: .ottaiCN))
        for status in [3, 4, 5] {
            XCTAssertFalse(XDripDriverBridge.acceptsActivationIntent(id: id, status: status, model: .ottaiGlobal))
            XCTAssertNotEqual(OttaiActivationGate.decide(commandStatus: status, commandSentAtMs: 0), .writeFrames)
        }
        XCTAssertTrue(bridge.requestActivation())
        let driver = try XCTUnwrap(bridge.ottaiTransmitterForTesting)
        _ = driver.isPreparingOrActivating // drain the serialized activation request
        let intent = try XCTUnwrap(OttaiRegistry.loadActivationCheckpoint(id))
        XCTAssertEqual(intent.commandSentAtMs, 0)
        XCTAssertFalse(intent.confirmed)
        XCTAssertEqual(ottaiAuthEntryMode(hasAuthKeys: false, pendingBind: false, bootstrapPending: true,
                                         sessionAvailable: true, activationRequested: OttaiRegistry.loadActivationAttempted(id)),
                       .serverAssistedActivation)
        XCTAssertEqual(OttaiActivationGate.decide(commandStatus: -1, commandSentAtMs: 0), .readStatus)
        XCTAssertFalse(bridge.requestActivation())
    }

    func testPolicyPerModel() {
        XCTAssertTrue(TrioPlusDriverPolicy.allowsOttaiLifetimeRequest)
        XCTAssertTrue(TrioPlusDriverPolicy.allowsGS1ExtendedReading)
        XCTAssertTrue(TrioPlusDriverPolicy.allowsAidexReset)
        XCTAssertFalse(TrioPlusDriverPolicy.allowsManufacturerCloudUpload)
        XCTAssertTrue(TrioPlusSensorModel.ottaiGlobal.capabilities.lifetimeExtension.isOffered)
        XCTAssertTrue(TrioPlusSensorModel.ottaiCN.capabilities.lifetimeExtension.isOffered)
        XCTAssertTrue(TrioPlusSensorModel.sibionicsGS1CN.capabilities.lifetimeExtension.isOffered)
        XCTAssertFalse(TrioPlusSensorModel.aidex.capabilities.lifetimeExtension.isOffered)
        // Not hardware-verified from Trio++, and never shown as such.
        XCTAssertFalse(TrioPlusSensorModel.ottaiGlobal.capabilities.lifetimeExtension.isHardwareVerified)
    }

    /// xDrip+: activation asks for 30 days total first, then each lower day down to 15, then the cloud value.
    func testOttaiActivationCandidatesAreTheXDripOnes() {
        let fourteen: Int64 = 14 * 86_400_000
        let candidates = OttaiConstants.activationMaxActiveCandidatesMs(cloudActiveExpireMs: fourteen)
        XCTAssertEqual(candidates.first, 30 * 86_400_000)
        XCTAssertEqual(candidates.last, fourteen)
        XCTAssertEqual(candidates.count, 17)
        XCTAssertEqual(candidates, candidates.sorted(by: >))
    }

    func testActiveRequestAdmitsDay16And25UntilTerminalCommand() throws {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        s.controller.handle(.connection(.connected))
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        XCTAssertEqual(s.record?.isSimulation, false, "a request in the app is a real request record")
        XCTAssertEqual(s.record?.stage, .requested)
        spin { s.transcript == ["R:" + OttaiConstants.charCommand] }
        s.status(3)
        XCTAssertEqual(s.writes, 0, "the current parameter is read before anything is written")
        s.duration(15)
        XCTAssertEqual(s.record?.stage, .sent)
        s.ack()
        XCTAssertEqual(s.record?.stage, .acknowledged, "a Bluetooth answer is not a confirmed parameter")
        XCTAssertNil(s.record?.confirmedValue)
        s.duration(30)
        s.status(3)
        let record = try XCTUnwrap(s.record)
        XCTAssertEqual(record.stage, .parameterConfirmed)
        XCTAssertEqual(record.confirmedValue, 30 * day)
        XCTAssertEqual(record.writes, 1)
        // Display: request and effect are separate rows; no simulation marker.
        let rows = Dictionary(uniqueKeysWithValues: LifetimePresentation.make(session: s.controller.state.session,
                                                                              lifetime: s.controller.state.lifetime, now: clock.now).rows.map { ($0.id, $0) })
        XCTAssertNil(rows["simulation"])
        XCTAssertEqual(rows["request"]?.value, "parameter read back from the sensor: 30 d")
        XCTAssertEqual(rows["effect"]?.value, "original end not reached yet")
        XCTAssertFalse(s.controller.diagnostics.contains { $0.text.contains("SIMULATION") })

        spin { s.controller.state.lifetime?.parameter?.value == 30 * day }
        XCTAssertEqual(s.controller.state.session.lifetime, 30 * day)
        for d in [16.0, 25.0] {
            clock.now = s.originalStart.addingTimeInterval(d * day)
            s.sensorDelivers(at: clock.now)
            XCTAssertTrue(s.controller.lifecycle().allowsGlucose)
        }
        XCTAssertEqual(s.delivered.count, 2)
        XCTAssertEqual(s.record?.effect(at: clock.now), .continuedPastOriginalEnd)
        s.status(4)
        XCTAssertEqual(s.controller.lifecycle(), .ended)
        clock.now.addTimeInterval(300)
        s.sensorDelivers(at: clock.now)
        XCTAssertEqual(s.delivered.count, 2)
        XCTAssertFalse(s.controller.requestLifetimeExtension())
    }

    func testNoReadbackOrCloudAndUntrustedSavedDurationCannotExtendOttai() {
        for model in [TrioPlusSensorModel.ottaiCN, .ottaiGlobal] {
            var state = SourceState(model: model, identity: SensorIdentity(primary: "FFDDEEAABB00"))
            state.session.sensorStart = clock.now.addingTimeInterval(-15 * day)
            state.session.reportedLifetime = 30 * day
            let controller = SourceController(state: state, now: { self.clock.now })
            let sample = DriverReading(date: clock.now, mgdl: 100, isHistorical: false)
            controller.handle(.readings([sample]))
            XCTAssertNil(controller.state.latest)
            controller.handle(.lifetimeParameter(30 * day, .cloud))
            controller.handle(.readings([sample]))
            XCTAssertEqual(controller.state.latest?.mgdl, 100)
            controller.handle(.lifetimeParameter(15 * day, .sensorReadback))
            XCTAssertEqual(controller.lifecycle(), .expired)
        }
    }

    func testRestoredOttaiReadbackIsCappedAtThirtyDays() {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        OttaiRegistry.saveAcceptedMaxActive(s.id, 45 * 86_400_000, evidence: .sensorReadback)
        let restored = SourceController(state: s.controller.state, now: { self.clock.now })
        XCTAssertEqual(restored.state.session.reportedLifetime, 30 * day)
        restored.handle(.lifetime(45 * day))
        XCTAssertEqual(restored.state.session.reportedLifetime, 30 * day)
        XCTAssertEqual(restored.state.session.lifecycle(at: s.originalStart.addingTimeInterval(30 * day)), .expired)
    }

    func testSyaiRequiresSeparateAccountAndSwitchingOffRevokesConsent() {
        XCTAssertNotEqual(OttaiRegion.syai.apiBase, OttaiRegion.global.apiBase)
        XCTAssertNotEqual(OttaiRegion.syai.apiBase, OttaiRegion.china.apiBase)
        XCTAssertEqual(OttaiRegion.syai.apiBase, OttaiConstants.apiBaseSyai)
        XCTAssertFalse(OttaiAccountService.signInSyai(account: "", password: ""))
        OttaiAccountService.cloudUploadEnabled = false
        XCTAssertFalse(TrioPlusDriverPolicy.allowsManufacturerCloudUpload)
        XCTAssertFalse(OttaiAccountService.cloudUploadStatus.isEmpty)
    }

    func testChangeSensorDropsOldDriverAndRetainsWatermark() {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        s.sensorDelivers(at: clock.now)
        let late = s.bridge?.onEvent
        let generation = s.controller.deliveryGeneration!
        XCTAssertFalse(s.controller.changeOttaiSensor("wrong"))
        XCTAssertTrue(s.controller.changeOttaiSensor("QR AA:BB:CC:DD:EE:FF test"))
        late?(.sensorState(.ended))
        late?(.bluetoothIdentifier(UUID()))
        XCTAssertEqual(s.controller.state.identity.primary, "AABBCCDDEEFF")
        XCTAssertNil(s.controller.state.session.bluetoothIdentifier)
        XCTAssertEqual(s.controller.lifecycle(), .unknown)
        XCTAssertNil(s.controller.state.latest)
        XCTAssertEqual(s.controller.state.lastDeliveredDate, clock.now)
        XCTAssertFalse(s.controller.canDeliver(generation))
    }

    func testSensorRefusalIsAFailureAndNothingIsRetried() {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        spin { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        s.ack()
        s.duration(15) // the firmware kept its value
        XCTAssertEqual(s.record?.stage, .failed)
        XCTAssertEqual(s.writes, 1, "no automatic second write")
    }

    func testRequestInFlightAtRestartBecomesUncertainAndIsNeverReplayed() throws {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        spin { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        XCTAssertEqual(s.record?.stage, .sent)
        let saved = try XCTUnwrap(s.saved)
        s.controller.shutdown()
        flushMain()
        s.transcript = []; s.payloads = []
        s.launch(try JSONDecoder().decode(SourceState.self, from: JSONEncoder().encode(saved)))
        XCTAssertEqual(s.record?.stage, .uncertain, "a real record survives a restart")
        XCTAssertEqual(s.record?.isSimulation, false)
        s.controller.tick()
        flushMain()
        XCTAssertEqual(s.writes, 0)
        // The button now reads the result only.
        s.controller.handle(.connection(.connected))
        XCTAssertEqual(s.controller.lifetimeAction()?.action, .readResult)
    }

    func testLifetimeActionMirrorsXDripEnablement() {
        let s = AppOttai(clock: clock, connected: false)
        defer { s.clean() }
        // Not connected (the driver has not reported a connection yet).
        XCTAssertEqual(s.controller.lifetimeAction()?.action, .request)
        XCTAssertNotNil(s.controller.lifetimeAction()?.disabledReason)
        s.controller.handle(.connection(.connected))
        // Connected, but the sensor has not freshly reported command status 3.
        XCTAssertEqual(s.controller.lifetimeAction()?.disabledReason, "The sensor must freshly report an active state")
        // Other models offer no lifetime action.
        let gs1 = SourceController(state: SourceState(model: .sibionicsGS1CN, identity: SensorIdentity(primary: "AB12CD34", secondary: "AA:BB:CC:DD:EE:FF")))
        XCTAssertNil(gs1.lifetimeAction())
        let aidex = SourceController(state: SourceState(model: .aidex, identity: SensorIdentity(primary: "X")))
        XCTAssertNil(aidex.lifetimeAction())
    }

    func testActivationRecordIsARealRequestUpToThirtyDays() {
        let s = AppOttai(clock: clock)
        defer { s.clean() }
        s.controller.beginActivationLifetimeRecord()
        XCTAssertEqual(s.record?.kind, .activationRequest)
        XCTAssertEqual(s.record?.requestedTarget, 30 * day)
        XCTAssertEqual(s.record?.isSimulation, false)
        s.transmitter.beginLifetimeTest(activation: true)
        flushMain()
        XCTAssertEqual(s.record?.stage, .sent)
        s.ack()
        XCTAssertEqual(s.record?.stage, .acknowledged)
        s.duration(30)
        XCTAssertEqual(s.record?.stage, .parameterConfirmed)
        s.controller.handle(.lifetime(30 * day))
        XCTAssertEqual(s.controller.state.session.lifetime, 30 * day)
    }

    func testProgressWithoutAUserRequestIsIgnored() {
        var state = SourceState(model: .ottaiCN, identity: SensorIdentity(primary: "AABBCCDDEEFF"))
        state.session.sensorStart = Date().addingTimeInterval(-2 * day)
        let controller = SourceController(state: state)
        controller.handle(.lifetimeProgress(.sent(target: 30 * day)))
        XCTAssertNil(controller.state.lifetime?.extensionRecord)
        XCTAssertFalse(controller.requestLifetimeExtension(), "no driver running")
    }

    func testGS1ConsentFollowsOnlyTheSelectedCheckpointAndIsRevocableOffline() throws {
        var state = SourceState(model: .sibionicsGS1CN, identity: .init(primary: "GEPD802J", secondary: "AA:BB:CC:DD:EE:FF"))
        state.session.bluetoothIdentifier = UUID()
        state.gs1StartAuthorized = true
        state.session.sensorStart = clock.now.addingTimeInterval(-15 * day)
        let c = SourceController(state: state, now: { self.clock.now })
        let key = try XCTUnwrap(state.gs1Checkpoint)
        defer { GS1ExtendedReadingConsent.setEnabled(false, identity: key) }
        func push() {
            c.handle(.readings([.init(date: clock.now, mgdl: 110, isHistorical: false)]))
            clock.now.addTimeInterval(300)
        }
        push()
        XCTAssertNil(c.state.latest)
        XCTAssertTrue(c.setGS1ExtendedReading(true))
        let token = try XCTUnwrap(GS1ExtendedReadingConsent.token(key))
        push()
        XCTAssertEqual(c.state.counters.accepted, 1)
        XCTAssertTrue(SourceController(state: c.state).gs1ExtendedReadingEnabled)
        let generation = try XCTUnwrap(c.deliveryGeneration)
        XCTAssertTrue(c.setGS1ExtendedReading(false))
        XCTAssertFalse(c.canDeliver(generation))
        XCTAssertFalse(GS1ExtendedReadingConsent.allows(token))
        push()
        XCTAssertEqual(c.state.counters.accepted, 1)
        XCTAssertNotNil(c.state.latest)
        XCTAssertEqual(c.lifecycle(), .expired)
        XCTAssertTrue(c.setGS1ExtendedReading(true))
        c.selectBluetoothIdentifier(UUID())
        XCTAssertFalse(c.gs1ExtendedReadingEnabled)
        XCTAssertFalse(c.state.gs1StartAuthorized)
        XCTAssertNil(c.state.session.sensorStart)
    }

    func testAidexTelemetryAndConfirmedResetStart() {
        let c = SourceController(state: SourceState(model: .aidex, identity: .init(primary: "TEST1234")), now: { self.clock.now })
        XCTAssertFalse(c.resetAidex())
        let old = clock.now.addingTimeInterval(-18 * day)
        c.handle(.sensorStart(old, confirmed: true))
        c.handle(.lifetime(14 * day))
        c.handle(.sensorState(.expired))
        c.handle(.batteryMillivolts(2870))
        c.handle(.modelName("LinX"))
        c.handle(.wearHours(age: 432, remaining: 0))
        XCTAssertEqual(c.state.batteryMillivolts, 2870)
        XCTAssertEqual(c.state.modelName, "LinX")
        XCTAssertEqual(c.state.wearDays, 14)
        XCTAssertEqual(c.state.sensorAgeHours, 432)
        c.beginAidexReset()
        c.handle(.sensorStart(old, confirmed: true))
        XCTAssertEqual(c.lifecycle(), .ended)
        c.handle(.sensorStart(clock.now, confirmed: true))
        XCTAssertFalse(c.lifecycle().allowsGlucose)
        clock.now.addTimeInterval(7200)
        let sample = DriverReading(date: clock.now, mgdl: 110, isHistorical: false)
        c.handle(.readings([sample, sample]))
        XCTAssertEqual(c.state.counters.accepted, 1)
    }

    func testAidexUnpairNeedsAConnectedSensor() {
        let controller = SourceController(state: SourceState(model: .aidex, identity: SensorIdentity(primary: "X")))
        XCTAssertFalse(controller.unpairAidex())
        XCTAssertTrue(controller.diagnostics.last?.text.contains("connect to the AiDex sensor first") ?? false)
        let ottai = SourceController(state: SourceState(model: .ottaiCN, identity: SensorIdentity(primary: "AABBCCDDEEFF")))
        XCTAssertFalse(ottai.unpairAidex())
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
