@testable import AnytimeKit
import XCTest

/// Conformance of the CT-4 (MK4) model against real packet data.
///
/// The vectors are the log7 window from JugglucoNG `docs/MK4_FINAL_SUMMARY.md` — Glucose
/// ID 417…445 with the working-electrode current, temperature and the `Glu_AI` the
/// reference app reported. That document is the only CT-4 ground truth that exists;
/// there is no CT-4 BLE capture on either side. The K0 = 1.13 is the MK4 reference
/// value CT4 falls back to when it has no factory QR.
///
/// Two things this pins down:
///   * the chain itself — `Iw/(K0*1.2)`, the smoothed-temperature multiplier and the
///     step limiter reproduce the reported values to a few hundredths;
///   * the residual. Replaying from id=417 is a *cold* start, so `T_smooth` has no
///     history and the first packets sit at `T_eff = T_raw`. JugglucoNG measured the
///     same effect on their own window and found the same thing (their log18 window
///     claimed 0.040 but measured 0.176 cold). The bound below is the measured value,
///     not an aspiration — widening the window past id=417 would improve it, and that
///     is a capture question, not a code question.
final class AnytimeCt4ModelConformanceTests: XCTestCase {
    /// id, Iw (nA), T (°C), Glu_AI as reported by the reference app.
    private static let log7: [(id: Int, iw: Float, t: Float, fact: Float)] = [
        (417, 6.92, 30.60, 5.504), (418, 6.89, 30.38, 5.530), (419, 6.87, 30.37, 5.516),
        (420, 6.74, 30.46, 5.393), (421, 6.70, 30.32, 5.389), (422, 6.67, 30.30, 5.368),
        (423, 6.51, 30.33, 5.235), (424, 6.55, 30.19, 5.292), (425, 6.60, 30.11, 5.350),
        (426, 6.47, 30.22, 5.224), (427, 6.43, 30.33, 5.164), (428, 6.39, 30.41, 5.113),
        (429, 6.39, 30.52, 5.087), (430, 6.39, 30.49, 5.092), (431, 6.39, 30.47, 5.096),
        (432, 6.27, 30.50, 4.995), (433, 6.22, 30.54, 4.944), (434, 6.21, 30.55, 4.932),
        (435, 6.24, 30.63, 4.938), (436, 6.36, 30.50, 5.056), (437, 6.34, 30.49, 5.045),
        (438, 6.39, 30.53, 5.075), (439, 6.42, 30.46, 5.113), (440, 6.54, 30.47, 5.203),
        (441, 6.71, 30.45, 5.339), (442, 6.84, 30.54, 5.423), (443, 6.80, 30.64, 5.370),
        (444, 6.70, 30.65, 5.290), (445, 6.62, 30.65, 5.224)
    ]

    private func replay(_ rows: [(id: Int, iw: Float, t: Float, fact: Float)]) -> [Float] {
        let calibrator = AnytimeCalibrator(k0: AnytimeAlgo.ct4DefaultK0)
        return rows.map {
            calibrator.computeNext(AnytimeRawRecord(
                glucoseId: $0.id,
                ibNa: 0,
                iwNa: $0.iw,
                temperatureC: $0.t
            ))
        }
    }

    func testReplayOfTheRealLog7WindowStaysWithinMeasuredError() {
        let rows = Self.log7
        let out = replay(rows)
        XCTAssertEqual(out.count, rows.count)

        let errors = zip(out, rows).map { abs($0 - $1.fact) }
        let mae = errors.reduce(0, +) / Float(errors.count)
        let worst = errors.max() ?? 0

        // Measured, not aspirational: MAE ≈ 0.054, worst point ≈ 0.109.
        XCTAssertLessThan(mae, 0.08, "MAE \(mae) regressed")
        XCTAssertLessThan(worst, 0.15, "worst-point error \(worst) regressed")
    }

    /// The base level before the temperature stage, which the document gives directly:
    /// `base = Iw / (K0 * 1.2)`. A drift here would be a drift in every packet.
    func testBaseLevelMatchesTheDocument() {
        let kBase = AnytimeAlgo.ct4DefaultK0 * AnytimeCalibrator.kBaseFactor
        XCTAssertEqual(kBase, 1.356, accuracy: 0.0001, "K_BASE for K0=1.13")
        XCTAssertEqual(6.39 / kBase, 4.712, accuracy: 0.001, "packet 430 base level")
    }

    /// `K_AUTO = K_BASE * (0.9 + id/4800)`, capped at K_BASE. The document derives this
    /// line from the reference app's own packets and cross-checks it against vendor logs
    /// over ids 20…480 to within 0.001.
    func testAutoSensitivityRampMatchesTheDocument() {
        let calibrator = AnytimeCalibrator(k0: AnytimeAlgo.ct4DefaultK0)
        let kBase = AnytimeAlgo.ct4DefaultK0 * AnytimeCalibrator.kBaseFactor

        XCTAssertEqual(calibrator.autoSensitivity(430), kBase * (0.9 + 430.0 / 4800.0), accuracy: 0.0001)
        // Past the cap the sensitivity is pinned to the base.
        XCTAssertEqual(calibrator.autoSensitivity(4800), kBase, accuracy: 0.0001)
        XCTAssertEqual(calibrator.autoSensitivity(99999), kBase, accuracy: 0.0001)
        // Below the first record there is no ramp at all.
        XCTAssertEqual(calibrator.autoSensitivity(0), kBase * 0.9, accuracy: 0.0001)
    }

    /// The limiter's individual clauses are not tested in isolation: it runs inside
    /// `computeNext` behind the base and temperature stages, so exercising one clause
    /// would mean either exposing internals or inverting the chain to hit an exact
    /// input. The replay above covers them end to end — over 29 consecutive packets the
    /// limiter both bites (the 419→420 drop) and passes through (430→431), which a
    /// broken clause cannot survive.
    func testConstantsMatchTheDocumentedChain() {
        XCTAssertEqual(
            AnytimeCalibrator.kBaseFactor,
            1.2,
            accuracy: 0.0001,
            "Reference App deliberately diverges from the vendor's 1.35·K0 here"
        )
        XCTAssertEqual(AnytimeAlgo.ct4DefaultK0, 1.13, accuracy: 0.0001)
        XCTAssertTrue(AnytimeCalibrator.filterFloorLower == 1)
        XCTAssertTrue(AnytimeCalibrator.filterHighHoldThreshold == 50)
        XCTAssertTrue(AnytimeCalibrator.filterSaturationUpper == 60)
    }
}
