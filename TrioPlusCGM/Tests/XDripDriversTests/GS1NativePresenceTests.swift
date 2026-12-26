// SPDX-License-Identifier: AGPL-3.0-or-later
// Proves which GS1 calculation a test run used. scripts/mac-verify.sh sets
// TRIOPLUS_REQUIRE_GS1NATIVE=1 when it installed the pinned GS1Native binary, so a run
// that silently fell back to the stand-in fails instead of passing with skipped GS1 tests.
import Foundation
#if canImport(GS1Native)
import GS1Native
#endif
import XCTest
@testable import XDripDrivers

final class GS1NativePresenceTests: XCTestCase {
    func testBuildUsesTheExpectedGS1Engine() {
        let required = ProcessInfo.processInfo.environment["TRIOPLUS_REQUIRE_GS1NATIVE"] == "1"
        #if canImport(GS1Native)
        XCTAssertTrue(GS1EngineFallbackFactory.isNativeAvailable)
        // The native V115G engine accepts a plausible first record (the stand-in reports invalid configuration).
        let engine = GS1V115GEngine(sensorIdentity: "GS1-CN|PRESENCE|11:22:33:44:55:66|test", factorySensitivity: 1.27)
        let result = engine.accept(rawMmol: 10, temperatureC: 32, index: 1)
        XCTAssertFalse(result.status == GS1CoreStatus.invalidConfiguration, "GS1Native linked but not working: \(result.status)")
        print("GS1 engine: GS1Native")
        #else
        XCTAssertFalse(GS1EngineFallbackFactory.isNativeAvailable)
        if required { XCTFail("TRIOPLUS_REQUIRE_GS1NATIVE=1 but this build uses the GS1 stand-in") }
        print("GS1 engine: stand-in (no glucose is calculated)")
        #endif
    }
}
