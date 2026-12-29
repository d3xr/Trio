@testable import AnytimeKit
import XCTest

/// The scheduling that the CT-4 handshake depends on.
///
/// The handshake asks for three things at three different times — the init at +250 ms, the ACK
/// grace at +900 ms, the first history batch at low power +750 ms — and it used to ask for all of
/// them through one shared work-item slot. Each call cancelled the previous, so the ACK grace
/// cancelled the init: the frame the whole fix exists to send never went out, and the sensor was
/// left un-initialised with the original symptom intact. The driver is CoreBluetooth-bound and
/// cannot be exercised directly, so the mechanism it depends on is what gets tested.
final class AnytimeDeferredStepsTests: XCTestCase {
    private typealias Steps = AnytimeSensorManager.DeferredSteps

    private let queue = DispatchQueue(label: "deferred-steps-tests")

    /// Waits for `expected` blocks, then returns what they recorded in the order they ran.
    private func run(_ expected: Int, _ body: (Steps, @escaping (String) -> Void) -> Void) -> [String] {
        let steps = Steps(queue: queue)
        let done = expectation(description: "steps ran")
        done.expectedFulfillmentCount = expected
        let lock = NSLock()
        var order: [String] = []
        let record: (String) -> Void = { name in
            lock.lock()
            order.append(name)
            lock.unlock()
            done.fulfill()
        }
        body(steps, record)
        wait(for: [done], timeout: 5)
        return order
    }

    // MARK: - the regression

    /// Scheduling a later step must not cancel an earlier one. This is the exact shape the driver
    /// uses: init first, ACK grace second.
    func testSchedulingTheAckGraceDoesNotCancelTheInit() {
        let order = run(2) { steps, record in
            steps.schedule(.ct4Init, after: 0.02) { record("init") }
            steps.schedule(.ct4InitAckGrace, after: 0.05) { record("grace") }
        }
        XCTAssertEqual(order, ["init", "grace"])
    }

    /// And the init step is what produces the 0x06 frame — the one that was being lost.
    func testTheInitStepProducesTheInitFrame() {
        var session = AnytimeCt4Session(nextId: 0)
        _ = session.checkAccepted(now: Date(), calendar: .current)
        var frames: [String] = []
        let lock = NSLock()
        _ = run(2) { steps, record in
            steps.schedule(.ct4Init, after: 0.02) {
                frames += session.initDue().compactMap { action -> String? in
                    if case let .send(d) = action { return d.map { String(format: "%02X", $0) }.joined(separator: " ") }
                    return nil
                }
                record("init")
            }
            steps.schedule(.ct4InitAckGrace, after: 0.05) {
                // The ACK never came, so this is the branch that used to run alone.
                frames += session.initAckTimedOut(hasTimeline: true).compactMap { action -> String? in
                    if case let .send(d) = action { return d.map { String(format: "%02X", $0) }.joined(separator: " ") }
                    return nil
                }
                record("grace")
            }
        }
        XCTAssertEqual(frames, ["06 55 AA 05", "0F 55 AA 0E"])
        XCTAssertFalse(session.awaitingInitAck)
    }

    /// The driver's two delays have to leave room for the init, or the grace would always win.
    func testTheInitIsScheduledBeforeTheGraceExpires() {
        XCTAssertLessThan(
            AnytimeCt4Session.initDelay,
            AnytimeCt4Session.initDelay + AnytimeCt4Session.initAckGrace
        )
        XCTAssertGreaterThan(AnytimeCt4Session.initAckGrace, 0)
    }

    // MARK: - slots are independent

    func testEachStepKeepsItsOwnSlot() {
        let steps = Steps(queue: queue)
        steps.schedule(.ct4Init, after: 60) {}
        steps.schedule(.ct4InitAckGrace, after: 60) {}
        XCTAssertTrue(steps.isPending(.ct4Init))
        XCTAssertTrue(steps.isPending(.ct4InitAckGrace))
        XCTAssertFalse(steps.isPending(.ct4Backfill))
        steps.cancelAll()
    }

    func testCancellingOneStepLeavesTheOthersAlone() {
        let steps = Steps(queue: queue)
        steps.schedule(.ct4Init, after: 60) {}
        steps.schedule(.ct4InitAckGrace, after: 60) {}
        steps.cancel(.ct4InitAckGrace)
        XCTAssertTrue(steps.isPending(.ct4Init), "cancelling the grace must not touch the init")
        XCTAssertFalse(steps.isPending(.ct4InitAckGrace))
        steps.cancelAll()
    }

    func testReschedulingAStepReplacesOnlyThatStep() {
        let order = run(2) { steps, record in
            steps.schedule(.ct4Init, after: 0.01) { record("first") }
            steps.schedule(.ct4Init, after: 0.03) { record("second") }
            steps.schedule(.ct4InitAckGrace, after: 0.05) { record("grace") }
        }
        // The first init is replaced by the second, and the grace is untouched.
        XCTAssertEqual(order, ["second", "grace"])
    }

    func testCancelAllClearsEverySlot() {
        let steps = Steps(queue: queue)
        steps.schedule(.ct4Init, after: 60) {}
        steps.schedule(.ct4InitAckGrace, after: 60) {}
        steps.schedule(.ct4Backfill, after: 60) {}
        steps.cancelAll()
        XCTAssertFalse(steps.isPending(.ct4Init))
        XCTAssertFalse(steps.isPending(.ct4InitAckGrace))
        XCTAssertFalse(steps.isPending(.ct4Backfill))
    }

    /// A cancelled step must not run even after its delay elapses.
    func testACancelledStepNeverRuns() {
        let steps = Steps(queue: queue)
        let didRun = expectation(description: "must not run")
        didRun.isInverted = true
        steps.schedule(.ct4Init, after: 0.02) { didRun.fulfill() }
        steps.cancel(.ct4Init)
        wait(for: [didRun], timeout: 0.2)
    }
}
