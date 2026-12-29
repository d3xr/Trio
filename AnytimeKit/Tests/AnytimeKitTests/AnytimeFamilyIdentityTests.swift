@testable import AnytimeKit
import XCTest

/// Which family a transmitter is filed under, and what may be remembered about it.
///
/// The CT-4 on the bench is named `Anytime  4pro` by iOS, with no advertisement to improve on
/// (`advName="nil"` throughout iglucco_ct4_<serial>_20260927.log). That name starts with the
/// CT5 prefix "Anytime", so it resolves to CT5 — the wrong family, which sent the sensor a CT-5
/// opener. The fix is not to re-guess the name but to only ever remember a name that identifies
/// a sensor: a serial.
final class AnytimeFamilyIdentityTests: XCTestCase {
    private let identifier = UUID()
    private let store = InMemorySensorStateStore()

    override func tearDown() {
        AnytimeResolvedFamilyCache.forget(identifier, store: store)
        super.tearDown()
    }

    // MARK: - what may be remembered

    func testASerialShapedNameIsAuthoritative() {
        XCTAssertTrue(AnytimeFamilyTable.isAuthoritativeName("SN87TEST0001"))
        XCTAssertTrue(AnytimeFamilyTable.isAuthoritativeName("sn87test0001"))
        XCTAssertTrue(AnytimeFamilyTable.isAuthoritativeName("  SN87  "))
    }

    /// The name that actually misfiled the CT-4. Remembering it would make the mistake sticky.
    func testTheGenericGapNameIsNotAuthoritative() {
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("Anytime  4pro"))
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("CGM Sensor"))
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("Sinocare CGM"))
    }

    /// "SN" alone, or letters where the two prefix digits belong, is not a serial.
    func testNearlySerialNamesAreRejected() {
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("SN"))
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("SNAB"))
        XCTAssertFalse(AnytimeFamilyTable.isAuthoritativeName("S4"))
    }

    // MARK: - the cache

    func testNothingIsRememberedUntilSomethingIsStored() {
        XCTAssertNil(AnytimeResolvedFamilyCache.entry(for: identifier, store: store))
    }

    func testARememberedSerialResolvesBackToItsOwnTableRow() {
        AnytimeResolvedFamilyCache.remember(prefix: "SN87", for: identifier, store: store)
        XCTAssertEqual(AnytimeResolvedFamilyCache.entry(for: identifier, store: store)?.family, .ct4)
    }

    /// The point of the cache: the CT-4 stays a CT-4 even when the connection only offers the
    /// generic name that would have resolved it to CT-5.
    func testTheRememberedFamilySurvivesAGenericName() {
        AnytimeResolvedFamilyCache.remember(prefix: "SN87", for: identifier, store: store)
        let cached = AnytimeResolvedFamilyCache.entry(for: identifier, store: store)
        let fromGenericName = AnytimeFamilyTable.resolveHandshakeName(nil, "Anytime  4pro", "Anytime  4pro")
        XCTAssertEqual(cached?.family, .ct4)
        XCTAssertEqual(AnytimeFamilyTable.resolve(fromGenericName).family, .ct5)
        XCTAssertNotEqual(
            cached?.family,
            AnytimeFamilyTable.resolve(fromGenericName).family,
            "this mismatch is the bug the cache exists to prevent"
        )
    }

    func testTheCacheIsPerPeripheral() {
        let other = UUID()
        AnytimeResolvedFamilyCache.remember(prefix: "SN87", for: identifier, store: store)
        XCTAssertNil(AnytimeResolvedFamilyCache.entry(for: other, store: store))
        AnytimeResolvedFamilyCache.forget(other, store: store)
    }

    func testForgettingClearsTheEntry() {
        AnytimeResolvedFamilyCache.remember(prefix: "SN87", for: identifier, store: store)
        AnytimeResolvedFamilyCache.forget(identifier, store: store)
        XCTAssertNil(AnytimeResolvedFamilyCache.entry(for: identifier, store: store))
    }

    // MARK: - the bench names

    /// SN87 is a CT-4 row in the ported table; the name iOS cached for that same sensor is not.
    func testTheBenchSerialAndTheCachedNameDisagreeOnTheFamily() {
        XCTAssertEqual(AnytimeFamilyTable.resolve("SN87TEST0001").family, .ct4)
        XCTAssertEqual(AnytimeFamilyTable.resolve("SN87TEST0001").algorithm, 10)
        XCTAssertEqual(AnytimeFamilyTable.resolve("Anytime  4pro").family, .ct5)
    }

    /// The iOS-cached name still has to win the handshake, because it is what the sensor
    /// answers to; only the family lookup is not allowed to trust it.
    func testTheGenericNameIsStillUsedForTheHandshake() {
        XCTAssertEqual(
            AnytimeFamilyTable.resolveHandshakeName(nil, "Anytime  4pro", "Anytime  4pro"),
            "Anytime  4pro"
        )
        XCTAssertEqual(
            AnytimeFamilyTable.resolveHandshakeName("SN87TEST0001", "Anytime  4pro", "Anytime  4pro"),
            "SN87TEST0001",
            "a name that resolves to a real family wins"
        )
    }
}
