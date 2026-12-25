// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ lifetime experiment, end to end through SourceController → XDripDriverBridge →
// imported xDrip+ driver, with a virtual clock, the owner's simulated Ottai lifetime
// transport (no CoreBluetooth peripheral) and synthetic glucose. Nothing here reaches a
// real sensor, a cloud, a pump or Trio's dosing: the only consumer is `delivered`.
//
// Every test checks four things separately: what was requested, what was sent and
// acknowledged, whether the parameter read back matches, and whether the (simulated)
// firmware actually kept producing data after the original end.
import Foundation
import XCTest
import TrioPlusCGMCore
#if os(Linux)
import CoreBluetooth
#endif
@testable import XDripDrivers

private let day: TimeInterval = 86400

final class VirtualClock {
    var now: Date
    init(_ now: Date) { self.now = now }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    var milliseconds: Int64 { Int64(now.timeIntervalSince1970 * 1000) }
}

/// Spins the main run loop until `condition` holds (driver callbacks hop to main).
func waitUntil(_ timeout: TimeInterval = 3, file: StaticString = #filePath, line: UInt = #line, _ condition: () -> Bool) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition(), Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    XCTAssertTrue(condition(), "condition not reached in \(timeout) s", file: file, line: line)
}

func drainMain() {
    var done = false
    DispatchQueue.main.async { done = true }
    while !done { RunLoop.main.run(until: Date().addingTimeInterval(0.005)) }
}

/// One Ottai sensor in the simulated lifetime transport, wired through the full Trio++ stack.
private final class OttaiScenario {
    let clock: VirtualClock
    let id = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).uppercased()
    let bluetoothID = UUID()
    let account = OttaiAccountContext(apiBase: OttaiConstants.apiBase, userId: "fixture-user",
                                      login: "fixture@example.invalid", generation: "fixture-generation")
    let key = "00112233445566778899aabbccddeeff"
    let originalStart: Date
    var transcript: [String] = []
    var payloads: [(String, [UInt8])] = []
    var delivered: [AcceptedReading] = []
    var saved: SourceState?
    private(set) var controller: SourceController!
    private(set) var bridge: XDripDriverBridge?
    var transmitter: CGMOttaiTransmitter { bridge!.ottaiTransmitterForTesting! }

    init(clock: VirtualClock, startedDaysAgo: Double = 2, configureTransport: Bool = true) {
        self.clock = clock
        originalStart = clock.now.addingTimeInterval(-startedDaysAgo * day)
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
        launch(state, configureTransport: configureTransport)
    }

    /// Creates a SourceController from saved state, as the app does after a relaunch.
    func launch(_ state: SourceState, configureTransport: Bool = true) {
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
        if configureTransport { t.configureLifetimeTest(sessionKeyHex: key, account: account) }
    }

    func relaunch() {
        let state = saved ?? controller.state
        controller.shutdown()
        drainMain()
        launch(state)
    }

    var record: LifetimeExtensionRecord? { controller.state.lifetime?.extensionRecord }
    var writes: Int { payloads.filter { $0.0 == OttaiConstants.charMaxActiveTime }.count }

    func status(_ value: UInt8) { transmitter.receiveLifetimeTest(uuid: OttaiConstants.charCommand, value: [value]); drainMain() }
    func duration(_ days: Int64) {
        let seconds = UInt64(days * 86_400)
        transmitter.receiveLifetimeTest(uuid: OttaiConstants.charMaxActiveTime,
                                        value: (0..<8).map { UInt8(truncatingIfNeeded: seconds >> ($0 * 8)) })
        drainMain()
    }
    func ack() { transmitter.acknowledgeLifetimeTest(uuid: OttaiConstants.charMaxActiveTime); drainMain() }

    /// Synthetic firmware output through the xDrip delegate entry the driver itself uses.
    func sensorDelivers(at date: Date, mgdl: Double = 110) {
        var glucose = [GlucoseData(timeStamp: date, glucoseLevelRaw: mgdl)]
        bridge!.cgmTransmitterInfoReceived(glucoseData: &glucose, transmitterBatteryInfo: nil, sensorAge: date.timeIntervalSince(originalStart))
        drainMain()
    }
    func sensorReportsEnded() { bridge!.sensorStopDetected(); drainMain() }

    /// Drives a request up to the read-back of `readBack` days.
    func runActiveRequest(readBack: Int64 = 30) {
        XCTAssertTrue(controller.requestLifetimeExtension())
        waitUntil { transcript == ["R:" + OttaiConstants.charCommand] }
        status(3)
        duration(15)
        ack()
        duration(readBack)
        if readBack == 30 { status(3) }
    }

    func clean() {
        controller.shutdown()
        drainMain()
        for prefix in ["ottai_active_time_", "ottai_provisional_active_time_", "ottai_last_datano_", "ottai_accepted_max_active_",
                       "ottai_lifetime_evidence_", "ottai_lifetime_intent_", "ottai_lifetime_status_", "ottai_activation_checkpoint_",
                       "ottai_activation_status_", "ottai_activation_started_", "ottai_sensor_status_", "ottai_record_size_",
                       "ottai_delivered_datano_", "ottai_act_tried_"] {
            UserDefaults.standard.removeObject(forKey: prefix + id)
        }
    }
}

final class LifetimeScenarioTests: XCTestCase {
    private var experiment: LifetimeExperiment.Session?
    private let clock = VirtualClock(Date(timeIntervalSince1970: 1_790_000_000))

    override func setUp() {
        super.setUp()
        #if os(Linux)
        CBSimulation.shared.reset()
        #endif
        experiment = LifetimeExperiment.open(transport: .simulated)
    }

    override func tearDown() {
        experiment?.close()
        experiment = nil
        super.tearDown()
    }

    // MARK: - Ottai: active sensor rewrite

    func testActiveRewriteSeparatesRequestWriteAckReadbackAndActualEffect() throws {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        XCTAssertEqual(s.record?.stage, .requested)
        XCTAssertEqual(s.record?.isSimulation, true)
        waitUntil { s.transcript == ["R:" + OttaiConstants.charCommand] }
        s.status(3)
        XCTAssertEqual(s.writes, 0, "baseline is read before anything is written")
        s.duration(15)
        XCTAssertEqual(s.record?.stage, .sent)
        XCTAssertEqual(s.writes, 1)
        clock.advance(1)
        s.ack()
        XCTAssertEqual(s.record?.stage, .acknowledged, "a write response is not a confirmed parameter")
        XCTAssertNil(s.record?.confirmedValue)
        s.duration(30)
        XCTAssertEqual(s.record?.stage, .acknowledged, "read-back alone waits for the final status check")
        s.status(3)
        let record = try XCTUnwrap(s.record)
        XCTAssertEqual(record.stage, .parameterConfirmed)
        XCTAssertEqual(record.confirmedValue, 30 * day)
        XCTAssertEqual(record.writes, 1)
        XCTAssertEqual(s.transcript, ["R:" + OttaiConstants.charCommand, "R:" + OttaiConstants.charMaxActiveTime,
                                      "W:" + OttaiConstants.charMaxActiveTime, "R:" + OttaiConstants.charMaxActiveTime,
                                      "R:" + OttaiConstants.charCommand])
        // The parameter is shown with its source, but Trio++ keeps the rated limit.
        waitUntil { s.controller.state.lifetime?.parameter?.value == 30 * day }
        XCTAssertEqual(s.controller.state.lifetime?.parameter?.source, .sensorReadback)
        XCTAssertEqual(s.controller.state.session.lifetime, 15 * day)
        // A confirmed parameter does not prove a longer life.
        XCTAssertEqual(record.effect(at: clock.now), .notYetDue)
        clock.now = s.originalStart.addingTimeInterval(15 * day + 60)
        XCTAssertEqual(s.record?.effect(at: clock.now), .unknown)

        // Before the original end readings reach Trio; after it they do not, even though the
        // simulated firmware keeps producing data.
        clock.now = s.originalStart.addingTimeInterval(15 * day - 60)
        s.sensorDelivers(at: clock.now)
        XCTAssertEqual(s.delivered.count, 1, "within the manufacturer lifetime glucose reaches Trio")
        clock.now = s.originalStart.addingTimeInterval(15 * day + 300)
        s.sensorDelivers(at: clock.now)
        XCTAssertEqual(s.delivered.count, 1, "no glucose after the manufacturer lifetime reaches Trio")
        XCTAssertFalse(s.controller.state.counters.rejected.isEmpty)
        XCTAssertEqual(s.record?.effect(at: clock.now), .continuedPastOriginalEnd)
    }

    func testFirmwareThatStopsAtTheOriginalEndShowsNoEffectDespiteConfirmedParameter() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        s.runActiveRequest()
        XCTAssertEqual(s.record?.stage, .parameterConfirmed)
        clock.now = s.originalStart.addingTimeInterval(15 * day)
        s.sensorReportsEnded()
        clock.advance(3600)
        XCTAssertEqual(s.record?.effect(at: clock.now), .stoppedAtOriginalEnd)
        XCTAssertEqual(s.record?.stage, .parameterConfirmed, "the effect does not rewrite the request history")
    }

    func testDifferentReadbackIsADefinitiveFailure() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        s.runActiveRequest(readBack: 20)
        XCTAssertEqual(s.record?.stage, .failed)
        XCTAssertEqual(s.writes, 1)
        XCTAssertEqual(s.controller.state.session.lifetime, 15 * day)
    }

    func testAlreadyAtTargetIsReadOnly() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(30)
        s.status(3)
        XCTAssertEqual(s.record?.stage, .alreadySatisfied)
        XCTAssertEqual(s.writes, 0)
    }

    func testTimeoutAfterWriteIsUncertainAndExplicitRetryOnlyReads() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        s.ack()
        s.transmitter.failLifetimeTest() // the driver's 10 s timeout path
        drainMain()
        XCTAssertEqual(s.record?.stage, .uncertain, "the write may have landed")
        XCTAssertTrue(OttaiRegistry.hasLifetimeIntent(s.id))
        // Reconnect; nothing is replayed automatically.
        s.transmitter.disconnectLifetimeTest()
        s.transmitter.configureLifetimeTest(sessionKeyHex: s.key, account: s.account)
        let before = s.transcript.count
        clock.advance(600)
        s.controller.tick()
        drainMain()
        XCTAssertEqual(s.transcript.count, before)
        // An explicit retry reconciles with reads only.
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == before + 1 }
        s.status(3)
        s.duration(30)
        s.status(3)
        XCTAssertEqual(s.record?.stage, .parameterConfirmed)
        XCTAssertEqual(s.writes, 1, "the retry never wrote again")
        XCTAssertFalse(OttaiRegistry.hasLifetimeIntent(s.id))
        XCTAssertTrue(s.controller.state.lifetime?.history.isEmpty ?? false, "the same request was resolved, not replaced")
    }

    func testDisconnectDuringTransactionIsUncertainAndReconcileCanShowTheWriteDidNotLand() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        s.transmitter.disconnectLifetimeTest()
        drainMain()
        XCTAssertEqual(s.record?.stage, .uncertain)
        s.transmitter.configureLifetimeTest(sessionKeyHex: s.key, account: s.account)
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 4 }
        s.status(3)
        s.duration(15)
        s.status(3)
        XCTAssertEqual(s.record?.stage, .failed, "read-back shows the old value: the write did not land")
        XCTAssertEqual(s.writes, 1)
    }

    func testRelaunchWithWriteInFlightNeverReplaysAndKeepsHistory() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        XCTAssertEqual(s.record?.stage, .sent)
        clock.advance(5)
        s.relaunch()
        XCTAssertEqual(s.record?.stage, .uncertain)
        let before = s.transcript.count
        for _ in 0..<3 { clock.advance(60); s.controller.tick() }
        drainMain()
        XCTAssertEqual(s.transcript.count, before, "relaunch and ticks never touch the lifetime characteristic")
        XCTAssertEqual(s.writes, 1)
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == before + 1 }
        s.status(3)
        s.duration(30)
        s.status(3)
        XCTAssertEqual(s.record?.stage, .parameterConfirmed)
        XCTAssertEqual(s.writes, 1)
    }

    func testRepeatedCommandWhileOpenIsRefusedAndAfterFailureStartsANewRecordWithHistory() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        XCTAssertFalse(s.controller.requestLifetimeExtension(), "a second tap while the first is open is ignored")
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        s.ack()
        s.duration(20)
        XCTAssertEqual(s.record?.stage, .failed)
        s.transmitter.disconnectLifetimeTest()
        s.transmitter.configureLifetimeTest(sessionKeyHex: s.key, account: s.account)
        clock.advance(60)
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        XCTAssertEqual(s.controller.state.lifetime?.history.map(\.stage), [.failed])
        XCTAssertEqual(s.record?.stage, .requested)
    }

    func testDriverThatNeverStartsTheRequestFailsByTheVirtualClock() {
        let s = OttaiScenario(clock: clock, configureTransport: false) // not streaming: the driver refuses
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        drainMain()
        clock.advance(29); s.controller.tick()
        XCTAssertEqual(s.record?.stage, .requested)
        clock.advance(2); s.controller.tick()
        XCTAssertEqual(s.record?.stage, .failed)
        XCTAssertEqual(s.writes, 0)
    }

    func testWriteWithoutAnyResultBecomesUncertainByTheVirtualClock() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        clock.advance(121); s.controller.tick()
        XCTAssertEqual(s.record?.stage, .uncertain)
    }

    func testSensorAlreadyThirtyDaysFromOriginalStartIsNotWritten() {
        let s = OttaiScenario(clock: clock, startedDaysAgo: 31)
        defer { s.clean() }
        XCTAssertTrue(s.controller.requestLifetimeExtension())
        waitUntil { s.transcript.count == 1 }
        s.status(3)
        s.duration(15)
        XCTAssertEqual(s.writes, 0)
        XCTAssertEqual(s.record?.stage, .failed)
    }

    // MARK: - Ottai: activation request

    func testActivationRequestRecordsThirtyDayWriteAndReadbackSeparately() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        s.controller.beginActivationLifetimeRecord()
        s.transmitter.beginLifetimeTest(activation: true)
        drainMain()
        XCTAssertEqual(s.record?.kind, .activationRequest)
        XCTAssertEqual(s.record?.stage, .sent)
        XCTAssertEqual(s.record?.target, 30 * day)
        s.ack()
        XCTAssertEqual(s.record?.stage, .acknowledged)
        s.duration(30)
        XCTAssertEqual(s.record?.stage, .parameterConfirmed)
    }

    // MARK: - closed experiment

    func testClosedExperimentDropsSimulationRecordsAndRefusesEverything() throws {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        s.runActiveRequest()
        let saved = try XCTUnwrap(s.saved)
        XCTAssertNotNil(saved.lifetime?.extensionRecord)
        s.controller.shutdown()
        drainMain()
        experiment?.close()
        XCTAssertFalse(LifetimeExperiment.isOpen)
        // Restore (e.g. backup/cache/source switch back) outside the experiment.
        let encoded = try JSONEncoder().encode(saved)
        let restored = SourceController(state: try JSONDecoder().decode(SourceState.self, from: encoded), now: { [clock] in clock.now })
        XCTAssertNil(restored.state.lifetime?.extensionRecord)
        XCTAssertEqual(restored.state.lifetime?.history ?? [], [])
        XCTAssertEqual(restored.state.lifetime?.parameter?.value, 30 * day, "the read-only parameter stays visible")
        XCTAssertFalse(restored.requestLifetimeExtension())
        restored.handle(.lifetimeProgress(.sent(target: 30 * day)))
        XCTAssertNil(restored.state.lifetime?.extensionRecord)
        restored.beginActivationLifetimeRecord()
        XCTAssertNil(restored.state.lifetime?.extensionRecord)
        let presentation = LifetimePresentation.make(session: restored.state.session, lifetime: restored.state.lifetime, now: clock.now)
        XCTAssertFalse(presentation.rows.contains { $0.id == "simulation" })
        XCTAssertFalse(presentation.extensionActionAvailable)
    }

    func testPresentationMarksSimulationAndNeverOffersAnAction() {
        let s = OttaiScenario(clock: clock)
        defer { s.clean() }
        s.runActiveRequest()
        let p = LifetimePresentation.make(session: s.controller.state.session, lifetime: s.controller.state.lifetime, now: clock.now)
        XCTAssertFalse(p.extensionActionAvailable)
        let rows = Dictionary(uniqueKeysWithValues: p.rows.map { ($0.id, $0) })
        XCTAssertEqual(rows["rated"]?.value, "15 д")
        XCTAssertTrue(rows["parameter"]?.value.contains("30 д, прочитан с сенсора") ?? false)
        XCTAssertTrue(rows["parameter"]?.value.contains("только в пределах срока производителя") ?? false)
        XCTAssertTrue(rows["simulation"]?.title.contains("СИМУЛЯЦИЯ") ?? false)
        XCTAssertTrue(rows["simulation"]?.value.contains("параметр прочитан назад и совпал") ?? false)
        XCTAssertTrue(rows["simulation"]?.value.contains("исходный срок ещё не наступил") ?? false)
    }

    // MARK: - GS1: continued reading after 14 days

    func testGS1PublicationBoundariesAtFourteenDaysAndTheDonorBound() throws {
        let start = Date(timeIntervalSince1970: 1_790_000_000)
        func may(_ index: Int, extended: Bool, nowIndex: Int? = nil) -> Bool {
            let date = start.addingTimeInterval(Double(index) * 60)
            return GS1Policy.mayPublish(index: index, timestamp: date, start: start,
                                        now: nowIndex.map { start.addingTimeInterval(Double($0) * 60) } ?? date,
                                        live: true, confirmed: true, extended: extended)
        }
        XCTAssertTrue(may(20159, extended: false))
        XCTAssertFalse(may(20160, extended: false))
        XCTAssertTrue(may(20160, extended: true))
        XCTAssertTrue(may(34300, extended: true))
        XCTAssertFalse(may(34301, extended: true))
        XCTAssertFalse(may(34300, extended: true, nowIndex: 34301), "the clock cannot pass the donor bound")
        experiment?.close()
        XCTAssertFalse(GS1ExtendedReadingConsent.isEnabled("any"), "consent is unreadable outside the experiment")
    }

    func testGS1ConsentGenerationInvalidatesQueuedAuthorizations() throws {
        let identity = UUID().uuidString
        defer { GS1ExtendedReadingConsent.setEnabled(false, identity: identity) }
        GS1ExtendedReadingConsent.setEnabled(true, identity: identity)
        let token = try XCTUnwrap(GS1ExtendedReadingConsent.token(identity))
        XCTAssertTrue(GS1ExtendedReadingConsent.allows(token))
        GS1ExtendedReadingConsent.setEnabled(false, identity: identity)
        GS1ExtendedReadingConsent.setEnabled(true, identity: identity)
        XCTAssertFalse(GS1ExtendedReadingConsent.allows(token))
        experiment?.close()
        XCTAssertNil(GS1ExtendedReadingConsent.token(identity), "a stored consent is ignored outside the experiment")
        XCTAssertFalse(GS1ExtendedReadingConsent.isEnabled(identity))
        let fresh = UUID().uuidString
        GS1ExtendedReadingConsent.setEnabled(true, identity: fresh)
        XCTAssertFalse(UserDefaults.standard.bool(forKey: "gs1_extended_glucose_v1_" + GS1Journal.hash(Data(fresh.utf8))),
                       "enabling is refused while the experiment is closed")
        GS1ExtendedReadingConsent.setEnabled(false, identity: identity)
    }

    func testGS1ContinuedReadingPassesThroughTheDriverButNeverReachesTrio() throws {
        GS1EngineAvailability.testEngineInstalled = true
        defer { GS1EngineAvailability.testEngineInstalled = false }
        let wall = VirtualClock(Date()) // the GS1 driver checks freshness against the wall clock
        let uuid = UUID()
        let gs1Identity = try GS1CNIdentity(sensorCode: "GEPD802J", mac: GS1MAC("11:22:33:44:55:66"))
        let key = gs1Identity.checkpointIdentity(peripheralID: uuid)
        defer { GS1ExtendedReadingConsent.setEnabled(false, identity: key) }
        let start = wall.now.addingTimeInterval(-20165 * 60)
        var state = SourceState(model: .sibionicsGS1CN, identity: SensorIdentity(primary: "GEPD802J", secondary: "11:22:33:44:55:66"))
        state.session.bluetoothIdentifier = uuid
        state.session.sensorStart = start
        state.session.sensorStartConfirmed = true
        state.session.observedState = .active
        var bridge: XDripDriverBridge?
        var delivered: [AcceptedReading] = []
        let controller = SourceController(state: state, now: { wall.now }, makeBridge: { m, i, a in
            let b = XDripDriverBridge(model: m, identity: i, gs1StartAuthorized: a); bridge = b; return b
        })
        controller.onGlucose = { delivered += $0 }
        defer { controller.shutdown() }
        XCTAssertNil(controller.connect())
        let gs1 = try XCTUnwrap(bridge?.gs1TransmitterForTesting)
        func publish(index: Int) {
            wall.now = Date()
            gs1.publish([.init(index: index, date: wall.now, mgdl: 110)],
                        observation: .init(start: wall.now.addingTimeInterval(-Double(index) * 60), latestSampleDate: wall.now,
                                           identity: key, authorization: GS1ExtendedReadingConsent.token(key)))
            drainMain()
        }
        // Without consent the driver itself drops post-14-day glucose.
        publish(index: 20165)
        XCTAssertEqual(controller.state.counters.accepted + controller.state.counters.rejected.values.reduce(0, +), 0)

        XCTAssertTrue(controller.requestLifetimeExtension())
        XCTAssertFalse(controller.requestLifetimeExtension(), "repeat while active is ignored")
        let record = try XCTUnwrap(controller.state.lifetime?.extensionRecord)
        XCTAssertEqual(record.kind, .continuedReading)
        XCTAssertNotNil(record.localConsentAt)
        XCTAssertEqual(record.writes, 0, "GS1 continued reading sends nothing to the sensor")
        drainMain()
        XCTAssertEqual(controller.state.session.lifetime, 14 * day, "Trio++ keeps the 14-day limit")
        publish(index: 20166)
        XCTAssertEqual(delivered.count, 0, "the driver published, Trio++ withheld it")
        XCTAssertGreaterThan(controller.state.counters.rejected.values.reduce(0, +), 0)
        XCTAssertEqual(controller.state.lifetime?.extensionRecord?.effect(at: wall.now), .continuedPastOriginalEnd)

        controller.cancelLifetimeExtension()
        XCTAssertEqual(controller.state.lifetime?.extensionRecord?.stage, .failed)
        let rejected = controller.state.counters.rejected.values.reduce(0, +)
        publish(index: 20167)
        XCTAssertEqual(controller.state.counters.rejected.values.reduce(0, +), rejected, "withdrawn consent stops the driver again")
    }
}
