// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
@testable import TrioPlusCGMCore
import XCTest

private let t0 = Date(timeIntervalSince1970: 1_798_000_000) // 2026-12-23

private func activeSession(_ model: TrioPlusSensorModel = .ottaiGlobal, start: Date = t0.addingTimeInterval(-2 * 86400)) -> SensorSession {
    var s = SensorSession(model: model, sensorIdentifier: "TEST-SENSOR")
    s.sensorStart = start
    s.sensorStartConfirmed = true
    s.observedState = .active
    return s
}

final class CapabilityMatrixTests: XCTestCase {
    func testEveryModelHasCapabilities() {
        for model in TrioPlusSensorModel.allCases { XCTAssertNotNil(CGMCapabilities.matrix[model], model.rawValue) }
    }

    /// Ottai offers the xDrip+ 30-day request; GS1 continued reading and AiDex reset are not
    /// offered; none is marked as verified on hardware from Trio++.
    func testLifetimeRequestIsOfferedOnlyForOttaiAndNeverMarkedVerified() {
        XCTAssertEqual(TrioPlusSensorModel.allCases.filter { $0.capabilities.lifetimeExtension.isOffered }, [.ottaiCN, .ottaiGlobal])
        for model in TrioPlusSensorModel.allCases {
            XCTAssertFalse(model.capabilities.lifetimeExtension.isHardwareVerified, model.rawValue)
            // The accepted lifetime is always the manufacturer value.
            XCTAssertLessThanOrEqual(model.capabilities.ratedLifetime, 15 * 86400, model.rawValue)
        }
    }

    func testOnlyOwnerConfirmedReadingsAreMarkedHardwareVerified() {
        XCTAssertTrue(TrioPlusSensorModel.ottaiGlobal.capabilities.reading.isHardwareVerified)
        XCTAssertTrue(TrioPlusSensorModel.sibionicsGS1CN.capabilities.reading.isHardwareVerified)
        XCTAssertFalse(TrioPlusSensorModel.ottaiCN.capabilities.reading.isHardwareVerified)
        XCTAssertFalse(TrioPlusSensorModel.aidex.capabilities.reading.isHardwareVerified)
        for model in TrioPlusSensorModel.allCases {
            XCTAssertFalse(model.capabilities.activation.isHardwareVerified, "activation of \(model) is not verified in Trio++")
            XCTAssertFalse(model.capabilities.history.isHardwareVerified)
        }
    }

    func testWarmupIsNeverShorterThanOneHour() {
        for model in TrioPlusSensorModel.allCases { XCTAssertGreaterThanOrEqual(model.capabilities.warmup, 3600) }
    }
}

final class SensorSessionTests: XCTestCase {
    func testCommandAcknowledgementIsNotConfirmation() {
        var command = SensorCommandRecord(kind: .activate, requestedAt: t0)
        command.acknowledge(at: t0.addingTimeInterval(1))
        XCTAssertEqual(command.phase, .acknowledged)
        XCTAssertTrue(command.isOpen)
        command.confirm(at: t0.addingTimeInterval(5))
        XCTAssertEqual(command.phase, .confirmed)
        command.acknowledge(at: t0.addingTimeInterval(6))
        command.fail(at: t0.addingTimeInterval(7), detail: "late")
        XCTAssertEqual(command.phase, .confirmed, "a resolved command never changes")
    }

    func testOpenCommandBecomesUncertainAfterRestart() {
        var s = SensorSession(model: .ottaiGlobal, sensorIdentifier: "X")
        s.observedState = .notActivated
        var command = SensorCommandRecord(kind: .activate, requestedAt: t0)
        command.acknowledge(at: t0)
        s.lastCommand = command
        s.restoreAfterRelaunch()
        XCTAssertEqual(s.lastCommand?.phase, .uncertain)
        XCTAssertEqual(s.lifecycle(at: t0), .activationPending(.uncertain))
    }

    func testWarmupThenActiveThenExpired() {
        var s = SensorSession(model: .sibionicsGS1CN, sensorIdentifier: "X")
        s.sensorStart = t0
        s.observedState = .warmingUp
        guard case let .warmup(progress, endsAt) = s.lifecycle(at: t0.addingTimeInterval(1800)) else { return XCTFail() }
        XCTAssertEqual(progress, 0.5, accuracy: 0.001)
        XCTAssertEqual(endsAt, t0.addingTimeInterval(3600))
        guard case let .active(_, expiresAt) = s.lifecycle(at: t0.addingTimeInterval(7200)) else { return XCTFail() }
        XCTAssertEqual(expiresAt, t0.addingTimeInterval(14 * 86400))
        XCTAssertEqual(s.lifecycle(at: t0.addingTimeInterval(14 * 86400)), .expired)
    }

    func testReportedLifetimeWinsButWarmupIsNeverShortened() {
        var s = activeSession(.aidex, start: t0)
        s.reportedLifetime = 10 * 86400
        s.reportedWarmup = 600
        XCTAssertEqual(s.expiresAt, t0.addingTimeInterval(10 * 86400))
        XCTAssertEqual(s.warmupEndsAt, t0.addingTimeInterval(2 * 3600))
    }

    func testEndedSensorNeverAllowsGlucose() {
        var s = activeSession()
        s.observedState = .ended
        XCTAssertFalse(s.lifecycle(at: t0).allowsGlucose)
    }

    func testCodableRoundTrip() throws {
        var s = activeSession()
        s.lastCommand = SensorCommandRecord(kind: .disconnect, requestedAt: t0)
        let decoded = try JSONDecoder().decode(SensorSession.self, from: JSONEncoder().encode(s))
        XCTAssertEqual(decoded, s)
    }
}

final class ReadingGateTests: XCTestCase {
    private func gate(last: Date? = nil) -> ReadingGate { ReadingGate(lastDeliveredDate: last) }
    private let active: (Date) -> SensorLifecycle = { _ in .active(progress: 0.2, expiresAt: t0.addingTimeInterval(86400)) }

    func testRejectsImplausibleValuesAndTimes() {
        var g = gate()
        let result = g.evaluate([
            DriverReading(date: t0, mgdl: .nan, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(-60), mgdl: 5, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(-120), mgdl: 700, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(600), mgdl: 100, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(-25 * 3600), mgdl: 100, isHistorical: true)
        ], now: t0, lifecycle: active)
        XCTAssertTrue(result.accepted.isEmpty)
        XCTAssertEqual(Set(result.rejected.map(\.1)), [.notFinite, .outOfRange, .futureTimestamp, .tooOld])
        XCTAssertNil(g.lastDeliveredDate)
    }

    func testDeduplicatesWithinBatchAndAgainstLastDelivered() {
        var g = gate(last: t0.addingTimeInterval(-600))
        let result = g.evaluate([
            DriverReading(date: t0.addingTimeInterval(-600 + 10), mgdl: 101, isHistorical: true),
            DriverReading(date: t0.addingTimeInterval(-900), mgdl: 99, isHistorical: true),
            DriverReading(date: t0.addingTimeInterval(-300), mgdl: 110, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(-290), mgdl: 111, isHistorical: false)
        ], now: t0, lifecycle: active)
        XCTAssertEqual(result.accepted.map(\.mgdl), [110])
        XCTAssertEqual(result.rejected.map(\.1), [.notAfterLastDelivered, .duplicate, .duplicate])
        XCTAssertEqual(g.lastDeliveredDate, t0.addingTimeInterval(-300))
    }

    func testReportsGapsAndRates() {
        var g = gate(last: t0.addingTimeInterval(-3600))
        let result = g.evaluate([
            DriverReading(date: t0.addingTimeInterval(-600), mgdl: 100, isHistorical: false),
            DriverReading(date: t0.addingTimeInterval(-300), mgdl: 115, isHistorical: false)
        ], now: t0, lifecycle: active)
        XCTAssertEqual(result.gaps, [ReadingGap(from: t0.addingTimeInterval(-3600), to: t0.addingTimeInterval(-600))])
        XCTAssertNil(result.accepted[0].ratePerMinute)
        XCTAssertEqual(result.accepted[1].ratePerMinute ?? 0, 3, accuracy: 1e-9)
        XCTAssertEqual(GlucoseTrendDirection(ratePerMinute: result.accepted[1].ratePerMinute), .doubleUp)
    }

    func testWithholdsReadingsDuringWarmup() {
        var s = SensorSession(model: .ottaiGlobal, sensorIdentifier: "X")
        s.sensorStart = t0.addingTimeInterval(-1800)
        s.observedState = .warmingUp
        var g = gate()
        let result = g.evaluate([DriverReading(date: t0, mgdl: 120, isHistorical: false)], now: t0, lifecycle: { s.lifecycle(at: $0) })
        XCTAssertEqual(result.rejected.map(\.1), [.sessionNotActive])
    }

    func testRoundsToIntegerMgdlLikeTrio() {
        var g = gate()
        let r = g.evaluate([DriverReading(date: t0, mgdl: 5.5 * 18.0 + 0.5, isHistorical: false)], now: t0, lifecycle: active)
        XCTAssertEqual(r.accepted.first?.mgdl, 100)
    }

    func testAdoptingNewerHostGlucoseBlocksOlderBackfillAfterSwitch() {
        var g = gate(last: t0.addingTimeInterval(-3600))
        g.adoptHostLastGlucose(t0.addingTimeInterval(-120))
        let r = g.evaluate([DriverReading(date: t0.addingTimeInterval(-600), mgdl: 100, isHistorical: true)], now: t0, lifecycle: active)
        XCTAssertTrue(r.accepted.isEmpty)
        g.adoptHostLastGlucose(t0.addingTimeInterval(-7200))
        XCTAssertEqual(g.lastDeliveredDate, t0.addingTimeInterval(-120))
    }

    func testStaleness() {
        XCTAssertTrue(ReadingGate.isStale(lastReadingAt: nil, now: t0))
        XCTAssertFalse(ReadingGate.isStale(lastReadingAt: t0.addingTimeInterval(-600), now: t0))
        XCTAssertTrue(ReadingGate.isStale(lastReadingAt: t0.addingTimeInterval(-901), now: t0))
    }
}

final class DosingInterlockTests: XCTestCase {
    func testActiveUnverifiedSourceBlocksAutomation() {
        for id in TrioPlusDosingInterlock.unverifiedSourceIdentifiers {
            guard case .blocked = TrioPlusDosingInterlock.decision(activeCGMIdentifier: id, lastUnverifiedReading: nil, now: t0) else {
                return XCTFail(id)
            }
        }
    }

    func testOtherSourcesAreUnaffected() {
        XCTAssertEqual(TrioPlusDosingInterlock.decision(activeCGMIdentifier: "G7CGMManager", lastUnverifiedReading: nil, now: t0), .allowed)
        XCTAssertEqual(TrioPlusDosingInterlock.decision(activeCGMIdentifier: nil, lastUnverifiedReading: nil, now: t0), .allowed)
    }

    func testRecentUnverifiedGlucoseKeepsBlockingAfterSwitch() {
        let recent = t0.addingTimeInterval(-30 * 60)
        guard case .blocked = TrioPlusDosingInterlock.decision(activeCGMIdentifier: "G7CGMManager", lastUnverifiedReading: recent, now: t0) else { return XCTFail() }
        XCTAssertEqual(TrioPlusDosingInterlock.decision(activeCGMIdentifier: "G7CGMManager", lastUnverifiedReading: t0.addingTimeInterval(-3601), now: t0), .allowed)
    }

    func testRecordKeepsNewestDateAndIgnoresOtherSources() {
        let defaults = UserDefaults(suiteName: "trioplus.interlock.\(UUID().uuidString)")!
        TrioPlusDosingInterlock.recordDelivered(t0, sourceIdentifier: "TrioPlusGS1CGM", defaults: defaults)
        TrioPlusDosingInterlock.recordDelivered(t0.addingTimeInterval(-600), sourceIdentifier: "TrioPlusGS1CGM", defaults: defaults)
        TrioPlusDosingInterlock.recordDelivered(t0.addingTimeInterval(600), sourceIdentifier: "G7CGMManager", defaults: defaults)
        XCTAssertEqual(TrioPlusDosingInterlock.lastUnverifiedReading(defaults: defaults), t0)
    }

    func testFeatureIsOffByDefault() {
        let defaults = UserDefaults(suiteName: "trioplus.feature.\(UUID().uuidString)")!
        XCTAssertFalse(TrioPlusCGMFeature.isEnabled(defaults: defaults))
    }
}

/// Regression pin for stage 3: the interlock behaves exactly as at Trio+ 18ec71d.
final class DosingInterlockRegressionTests: XCTestCase {
    func testIdentifiersAndVerifiedSetAreUnchanged() {
        XCTAssertEqual(TrioPlusDosingInterlock.unverifiedSourceIdentifiers, ["TrioPlusOttaiCGM", "TrioPlusGS1CGM", "TrioPlusAidexCGM"])
        XCTAssertTrue(TrioPlusDosingInterlock.independentlyVerifiedSources.isEmpty)
        XCTAssertEqual(TrioPlusDosingInterlock.carryOver, 3600)
        XCTAssertEqual(TrioPlusDosingInterlock.lastUnverifiedReadingKey, "TrioPlusCGM.lastUnverifiedReadingDate")
    }

    func testCarryOverBoundaries() {
        func decide(_ offset: TimeInterval) -> TrioPlusDosingInterlock.Decision {
            TrioPlusDosingInterlock.decision(activeCGMIdentifier: "G7CGMManager", lastUnverifiedReading: t0.addingTimeInterval(offset), now: t0)
        }
        if case .allowed = decide(-3599) { XCTFail("59:59 old must block") }
        XCTAssertEqual(decide(-3600), .allowed)
        if case .allowed = decide(0) { XCTFail("a reading now must block") }
        if case .allowed = decide(299) { XCTFail("a reading less than 5 min in the future must block") }
        XCTAssertEqual(decide(300), .allowed, "a reading 5 min or more in the future is ignored, as before")
    }

    func testActiveTrioPlusSourceBlocksRegardlessOfReadingAge() {
        for id in TrioPlusDosingInterlock.unverifiedSourceIdentifiers {
            for last in [nil, t0.addingTimeInterval(-86400)] as [Date?] {
                guard case .blocked = TrioPlusDosingInterlock.decision(activeCGMIdentifier: id, lastUnverifiedReading: last, now: t0) else {
                    return XCTFail(id)
                }
            }
        }
    }
}

final class ConnectionSupervisorTests: XCTestCase {
    func testSignalLossThenBoundedRecreation() {
        var s = ConnectionSupervisor(now: t0)
        s.noteReading(at: t0)
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(300)), .none)
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(601)), .reportSignalLoss(since: t0))
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(700)), .none, "signal loss is reported once")
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(1200)), .recreateDriver(attempt: 1))
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(1230)), .none, "backoff")
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(1261)), .recreateDriver(attempt: 2))
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(1300)), .none)
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(1382)), .recreateDriver(attempt: 3))
        s.noteReading(at: t0.addingTimeInterval(1400))
        XCTAssertEqual(s.recreateAttempts, 0)
        XCTAssertFalse(s.inSignalLoss(now: t0.addingTimeInterval(1500)))
    }

    func testUserDisconnectSuppressesRecovery() {
        var s = ConnectionSupervisor(now: t0)
        s.noteUserDisconnect(true, at: t0)
        XCTAssertEqual(s.tick(now: t0.addingTimeInterval(7200)), .none)
        XCTAssertFalse(s.inSignalLoss(now: t0.addingTimeInterval(7200)))
    }

    func testBackoffIsCapped() {
        var s = ConnectionSupervisor(now: t0)
        var now = t0.addingTimeInterval(1200)
        var last = 0
        for _ in 0 ..< 12 {
            if case let .recreateDriver(attempt) = s.tick(now: now) { last = attempt }
            now = s.nextRecreateAllowedAt ?? now
        }
        XCTAssertEqual(last, 12)
        XCTAssertLessThanOrEqual(s.nextRecreateAllowedAt!.timeIntervalSince(now), 15 * 60)
    }
}

final class PrivacyRedactionTests: XCTestCase {
    func testIdentifiersAreRemovedAndOrdinaryTextKept() {
        let text = "Sensor AABBCCDDEEFF on E9F7A234-6366-4FB4-ACB8-DF3B092D6E72 mac 11:22:33:44:55:66 code GEPD802J serial LT2309GEPD key 00112233445566778899aabbccddeeff"
        let redacted = PrivacyRedaction.redact(text)
        for secret in ["AABBCCDDEEFF", "E9F7A234", "11:22:33", "GEPD802J", "LT2309GEPD", "0011223344"] {
            XCTAssertFalse(redacted.contains(secret), "\(secret) in \(redacted)")
        }
        XCTAssertEqual(PrivacyRedaction.redact("Write failed after 10 s, status 3, 15 days"), "Write failed after 10 s, status 3, 15 days")
    }
}
