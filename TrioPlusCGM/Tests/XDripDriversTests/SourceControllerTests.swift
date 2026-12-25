// SPDX-License-Identifier: AGPL-3.0-or-later
// Host contract of a Trio++ CGM source, driven with synthetic driver events.
import Foundation
import TrioPlusCGMCore
import XCTest
@testable import XDripDrivers

final class SourceControllerTests: XCTestCase {
    private var clock = Date(timeIntervalSince1970: 1_798_000_000)
    private var delivered: [[AcceptedReading]] = []

    private func controller(_ model: TrioPlusSensorModel = .ottaiGlobal, state: SourceState? = nil) -> SourceController {
        let c = SourceController(state: state ?? SourceState(model: model, identity: SensorIdentity(primary: "AABBCCDDEEFF")),
                                 now: { [unowned self] in self.clock })
        c.onGlucose = { [unowned self] in self.delivered.append($0) }
        return c
    }

    private func reading(_ minutesAgo: Double, _ mgdl: Double, historical: Bool = false) -> DriverReading {
        DriverReading(date: clock.addingTimeInterval(-minutesAgo * 60), mgdl: mgdl, isHistorical: historical)
    }

    func testNoGlucoseBeforeSensorStartIsKnownOrDuringWarmup() {
        let c = controller()
        c.handle(.readings([reading(0, 120)]))
        XCTAssertTrue(delivered.isEmpty, "unknown session start: withhold")
        c.handle(.sensorStart(clock.addingTimeInterval(-30 * 60), confirmed: true))
        XCTAssertEqual(c.state.session.observedState, .warmingUp)
        c.handle(.readings([reading(0, 120)]))
        XCTAssertTrue(delivered.isEmpty, "warm-up: withhold")
        XCTAssertEqual(c.state.counters.rejected["sessionNotActive"], 2)
        clock.addTimeInterval(31 * 60)
        c.handle(.readings([reading(0, 125)]))
        XCTAssertEqual(delivered.flatMap { $0 }.map(\.mgdl), [125])
        XCTAssertEqual(c.state.latest?.mgdl, 125)
    }

    func testBackfillAfterReconnectHasNoDuplicatesAndReportsGap() {
        let c = controller()
        c.handle(.sensorStart(clock.addingTimeInterval(-3 * 86400), confirmed: true))
        c.handle(.readings([reading(40, 100), reading(35, 102)]))
        // link lost for 30 minutes, then the driver backfills overlapping history newest first
        c.handle(.connection(.disconnected))
        clock.addTimeInterval(30 * 60)
        c.handle(.connection(.connected))
        c.handle(.readings([reading(0, 130), reading(5, 128, historical: true), reading(65, 102, historical: true), reading(70, 100, historical: true)]))
        let all = delivered.flatMap { $0 }
        XCTAssertEqual(all.map(\.mgdl), [100, 102, 128, 130])
        XCTAssertEqual(c.state.counters.gaps, 1)
        XCTAssertEqual(c.state.counters.reconnects, 1)
        XCTAssertEqual(c.state.counters.rejected["notAfterLastDelivered", default: 0] + c.state.counters.rejected["duplicate", default: 0], 2)
    }

    func testActivationStaysRequestedUntilSensorReportsStart() {
        var state = SourceState(model: .ottaiGlobal, identity: SensorIdentity(primary: "AABBCCDDEEFF"))
        state.session.observedState = .notActivated
        var command = SensorCommandRecord(kind: .activate, requestedAt: clock)
        command.acknowledge(at: clock)
        state.session.lastCommand = command
        // App relaunch: an acknowledged write is not proof of activation.
        let c = controller(state: state)
        XCTAssertEqual(c.state.session.lastCommand?.phase, .uncertain)
        XCTAssertEqual(c.lifecycle(), .activationPending(.uncertain))
        clock.addTimeInterval(60)
        c.handle(.sensorStart(clock.addingTimeInterval(-10), confirmed: true))
        XCTAssertEqual(c.state.session.lastCommand?.phase, .confirmed)
        guard case .warmup = c.lifecycle() else { return XCTFail("expected warm-up after confirmed start") }
    }

    func testActivationWithoutRunningDriverIsRecordedAsFailedNotRequested() {
        let c = controller(.aidex)
        XCTAssertFalse(c.requestActivation())
        XCTAssertEqual(c.state.session.lastCommand?.phase, .failed)
    }

    func testLongerLifetimeFromDriverIsCappedForOttaiAndGS1ButNotAiDex() {
        let ottai = controller(.ottaiGlobal)
        ottai.handle(.lifetime(30 * 86400))
        XCTAssertEqual(ottai.state.session.lifetime, 15 * 86400)
        let gs1 = controller(.sibionicsGS1CN)
        gs1.handle(.lifetime(86400 * 23.8))
        XCTAssertEqual(gs1.state.session.lifetime, 14 * 86400)
        let aidex = controller(.aidex)
        aidex.handle(.lifetime(10 * 86400))
        XCTAssertEqual(aidex.state.session.lifetime, 10 * 86400)
    }

    func testExpiredSensorStopsDelivery() {
        let c = controller(.sibionicsGS1CN)
        c.handle(.sensorStart(clock.addingTimeInterval(-14 * 86400 - 60), confirmed: true))
        c.handle(.readings([reading(0, 140)]))
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertEqual(c.lifecycle(), .expired)
    }

    func testDisconnectIsLocalAndSuppressesRecovery() {
        let c = controller()
        c.disconnect()
        XCTAssertEqual(c.state.session.lastCommand?.kind, .disconnect)
        XCTAssertEqual(c.state.session.lastCommand?.phase, .confirmed)
        XCTAssertTrue(c.state.userDisconnected)
        clock.addTimeInterval(3 * 3600)
        c.tick()
        XCTAssertFalse(c.isRunning)
        XCTAssertEqual(c.state.counters.driverRecreations, 0)
    }

    func testStateSurvivesRelaunchWithoutRedelivery() throws {
        let c = controller()
        c.handle(.sensorStart(clock.addingTimeInterval(-86400), confirmed: true))
        c.handle(.readings([reading(5, 110), reading(0, 112)]))
        let data = try JSONEncoder().encode(c.state)
        let restored = controller(state: try JSONDecoder().decode(SourceState.self, from: data))
        delivered = []
        restored.handle(.readings([reading(5, 110, historical: true), reading(0, 112, historical: true)]))
        XCTAssertTrue(delivered.isEmpty)
        XCTAssertTrue(restored.state.session.sensorStartConfirmed)
    }

    func testSwitchingBackDoesNotDeliverOlderThanHostGlucose() {
        let c = controller()
        c.handle(.sensorStart(clock.addingTimeInterval(-86400), confirmed: true))
        c.adoptHostLastGlucose(clock.addingTimeInterval(-60))
        c.handle(.readings([reading(10, 100, historical: true), reading(5, 104, historical: true), reading(0, 106)]))
        XCTAssertEqual(delivered.flatMap { $0 }.map(\.mgdl), [106])
    }

    func testFutureSensorStartIsIgnored() {
        let c = controller()
        c.handle(.sensorStart(clock.addingTimeInterval(3600), confirmed: true))
        XCTAssertNil(c.state.session.sensorStart)
    }

    func testDiagnosticsAreBounded() {
        let c = controller()
        c.maximumDiagnostics = 10
        for i in 0 ..< 50 { c.handle(.driverMessage("line \(i)")) }
        XCTAssertEqual(c.diagnostics.count, 10)
        XCTAssertEqual(c.diagnostics.last?.text, "line 49")
    }

    func testInvalidIdentityIsRejectedBeforeAnyBluetooth() {
        CBSimulationSupport.reset()
        let c = SourceController(state: SourceState(model: .ottaiGlobal, identity: SensorIdentity(primary: "nope")))
        XCTAssertEqual(c.connect(), .invalidIdentity("Enter the 12-character Ottai sensor ID"))
        XCTAssertFalse(c.isRunning)
        let gs1 = SourceController(state: SourceState(model: .sibionicsGS1CN, identity: SensorIdentity(primary: "GEPD802J", secondary: nil)))
        XCTAssertNotNil(gs1.connect())
        XCTAssertTrue(CBSimulationSupport.operations().isEmpty, "nothing reached Bluetooth")
    }
}
