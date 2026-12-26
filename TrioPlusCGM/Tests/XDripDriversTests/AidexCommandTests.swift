// SPDX-License-Identifier: AGPL-3.0-or-later
#if DEBUG && (targetEnvironment(simulator) || os(Linux))
import Foundation
import TrioPlusCGMCore
import XCTest
@testable import XDripDrivers

/// Exercise the controller and bridge with a synthetic submission result.
/// No GATT transmission, sensor response or physical reset is asserted here.
final class AidexCommandTests: XCTestCase {
    private enum Command: Equatable { case reset, unpair }
    private var now = Date(timeIntervalSince1970: 1_798_000_000)
    private var attempts: [Command] = []
    private var acceptsSubmission = true
    private var delivered: [AcceptedReading] = []
    private var bridge: XDripDriverBridge?

    private func start(_ saved: SourceState? = nil, connected: Bool = true) -> SourceController {
        let state = saved ?? SourceState(model: .aidex, identity: SensorIdentity(primary: "TEST1234"))
        let controller = SourceController(state: state, now: { [unowned self] in self.now },
            makeBridge: { [unowned self] model, identity, authorized in
                let bridge = XDripDriverBridge(model: model, identity: identity, gs1StartAuthorized: authorized)
                bridge.aidexTestSubmit = { [unowned self] reset in
                    self.attempts.append(reset ? .reset : .unpair)
                    return self.acceptsSubmission
                }
                self.bridge = bridge
                return bridge
            })
        controller.onGlucose = { [unowned self] in self.delivered += $0 }
        XCTAssertNil(controller.connect())
        controller.handle(.connection(connected ? .connected : .disconnected))
        return controller
    }

    private func sample(_ date: Date) -> DriverReading {
        DriverReading(date: date, mgdl: 115, isHistorical: date < now)
    }

    func testDisconnectedDriverNeverReceivesEitherCommand() {
        let c = start(connected: false)
        defer { c.shutdown() }
        XCTAssertTrue(c.isRunning)
        let before = c.state
        XCTAssertFalse(c.resetAidex())
        XCTAssertFalse(c.unpairAidex())
        XCTAssertTrue(attempts.isEmpty)
        XCTAssertEqual(c.state, before)
    }

    func testRefusedSubmissionPreservesTheCurrentSessionAndDelivery() throws {
        let c = start()
        defer { c.shutdown() }
        c.handle(.sensorStart(now.addingTimeInterval(-86400), confirmed: true))
        c.handle(.readings([sample(now)]))
        XCTAssertEqual(delivered.count, 1)
        let before = c.state
        let generation = try XCTUnwrap(c.deliveryGeneration)
        acceptsSubmission = false
        XCTAssertFalse(c.resetAidex())
        XCTAssertFalse(c.unpairAidex())
        XCTAssertEqual(attempts, [.reset, .unpair])
        XCTAssertEqual(c.state, before)
        XCTAssertTrue(c.canDeliver(generation))
    }

    func testConnectedResetWaitsForNewConfirmedStartAcrossRelaunch() throws {
        let original = start()
        defer { original.shutdown() }
        let oldStart = now.addingTimeInterval(-86400)
        original.handle(.sensorStart(oldStart, confirmed: true))
        original.handle(.readings([sample(now)]))
        XCTAssertEqual(delivered.count, 1)
        let generation = try XCTUnwrap(original.deliveryGeneration)
        let requested = now
        XCTAssertTrue(original.resetAidex())
        XCTAssertFalse(original.resetAidex())
        XCTAssertFalse(original.canDeliver(generation))
        XCTAssertNil(original.state.latest)
        XCTAssertEqual(original.state.aidexResetRequestedAt, requested)
        XCTAssertEqual(original.state.session.sensorStart, oldStart)
        XCTAssertEqual(original.lifecycle(), .ended)

        let data = try JSONEncoder().encode(original.state)
        original.shutdown()
        let c = start(try JSONDecoder().decode(SourceState.self, from: data))
        defer { c.shutdown() }
        now.addTimeInterval(60)
        XCTAssertFalse(c.resetAidex())
        c.handle(.sensorStart(oldStart, confirmed: true))
        c.handle(.sensorStart(requested.addingTimeInterval(-121), confirmed: true))
        c.handle(.sensorStart(now, confirmed: false))
        c.handle(.readings([sample(now)]))
        XCTAssertEqual(c.state.aidexResetRequestedAt, requested)
        XCTAssertEqual(c.state.session.sensorStart, oldStart)
        XCTAssertNil(c.state.latest)
        XCTAssertEqual(delivered.count, 1)

        let newStart = now
        c.handle(.sensorStart(newStart, confirmed: true))
        XCTAssertNil(c.state.aidexResetRequestedAt)
        XCTAssertEqual(c.state.session.sensorStart, newStart)
        XCTAssertEqual(c.state.session.observedState, .warmingUp)
        XCTAssertEqual(c.state.lastDeliveredDate, requested)
        now.addTimeInterval(c.state.session.warmup + 60)
        c.handle(.readings([sample(requested.addingTimeInterval(40)), sample(newStart), sample(now)]))
        XCTAssertEqual(delivered.map(\.date), [requested, now])
        XCTAssertEqual(attempts, [.reset])
    }

    func testConnectedUnpairRevokesQueuedDeliveryAndSuppressesReconnect() throws {
        let c = start()
        defer { c.shutdown() }
        let previousEvent = try XCTUnwrap(bridge?.onEvent)
        let generation = try XCTUnwrap(c.deliveryGeneration)
        XCTAssertTrue(c.unpairAidex())
        XCTAssertFalse(c.canDeliver(generation))
        XCTAssertTrue(c.state.userDisconnected)
        XCTAssertEqual(c.state.connection, .idle)
        XCTAssertNil(c.state.aidexResetRequestedAt)
        previousEvent(.connection(.connected))
        now.addTimeInterval(3600)
        c.tick()
        XCTAssertEqual(c.state.connection, .idle)
        XCTAssertEqual(c.state.counters.driverRecreations, 0)
        XCTAssertFalse(c.unpairAidex())
        XCTAssertFalse(c.resetAidex())
        XCTAssertEqual(attempts, [.unpair])
    }
}
#endif
