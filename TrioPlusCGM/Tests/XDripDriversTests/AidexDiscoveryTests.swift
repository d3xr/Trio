// SPDX-License-Identifier: AGPL-3.0-or-later
import Foundation
import XCTest
@testable import XDripDrivers

final class AidexDiscoveryTests: XCTestCase {
    func testManualEntryAndAdvertisedNamesUseTheSameFullSerial() {
        let serial = "ABCD123456"
        for input in ["  abcd123456 ", "X-abcd123456", "AiDEX X-ABCD123456", "LinX X-abcd123456", "LumiFlex X-ABCD123456"] {
            XCTAssertEqual(AidexDiscovery.normalizedSerial(input), serial)
        }
        XCTAssertEqual(AidexDiscovery.advertisedSerial("AiDex X-abcd123456"), serial)
        for input in [serial, "Other AiDex X-ABCD123456", "AiDex", "AiDex X-", "CGM", "AiDex X-ABCD123456!", "Unknown-ABCD123456"] {
            XCTAssertNil(AidexDiscovery.advertisedSerial(input))
        }
        XCTAssertNil(AidexDiscovery.normalizedSerial("  "))
        XCTAssertNil(AidexDiscovery.normalizedSerial("ＡBCD123456"))
    }

    func testWeakSignalNeverOverridesAnExplicitSelectionOrDisambiguatesTwins() {
        let first = AidexDiscovery.Candidate(id: UUID(), name: "AiDex X-ABCD123456", serial: "ABCD123456", rssi: -30)
        let second = AidexDiscovery.Candidate(id: UUID(), name: "LinX X-ABCD123456", serial: "ABCD123456", rssi: -80)
        XCTAssertEqual(AidexDiscovery.select([first], serial: "abcd123456", identifier: nil), first)
        XCTAssertNil(AidexDiscovery.select([first], serial: "ABCD1234", identifier: nil))
        XCTAssertNil(AidexDiscovery.select([first], serial: "ABCD123456", identifier: second.id))
        XCTAssertNil(AidexDiscovery.select([first, second], serial: "ABCD123456", identifier: nil))
        XCTAssertEqual(AidexDiscovery.select([first, second], serial: "ABCD123456", identifier: second.id), second)
        XCTAssertNil(AidexDiscovery.select([first, second], serial: "XXCD123456", identifier: second.id))
    }

    func testResetNeedsANewPlausibleStartEvenWhenThePreviousSessionWasRecent() {
        let now: Int64 = 1_800_000_000_000
        let recent = AidexResetBoundary(previousStartMs: now - 60_000, requestedAtMs: now)
        XCTAssertFalse(recent.accepts(now - 60_000, nowMs: now))
        XCTAssertFalse(recent.accepts(now + 300_001, nowMs: now))
        XCTAssertTrue(recent.accepts(now + 5_000, nowMs: now + 5_000))
        let old = AidexResetBoundary(previousStartMs: now - 86_400_000, requestedAtMs: now)
        XCTAssertFalse(old.accepts(now - 120_001, nowMs: now))
        XCTAssertTrue(old.accepts(now - 120_000, nowMs: now))
    }
}
