// Ported from JugglucoNG Common/.../drivers/anytime/AnytimeAlgorithm.kt + AnytimeCalibrator.kt
// + AnytimeTrendEstimator.kt. The vendor libalgorithm-jni.so and the pure-Kotlin CT3 native
// port are intentionally NOT ported: CT-14/CT4 use their validated reference models here.
import Foundation

enum AnytimeAlgorithmSource: String {
    case linear = "LINEAR"
    case model = "MODEL"
    case native = "NATIVE"
}

struct AnytimeAlgorithmResult {
    let glucoseId: Int
    let mmol: Float
    let mgdlTimes10: Int
    let ibNa: Float
    let iwNa: Float
    let temperatureC: Float
    let trend: Int
    let errorCode: Int
    let warnCode: Int
    let source: AnytimeAlgorithmSource
    let rawMgdl: Float

    var mgdl: Float { Float(mgdlTimes10) / 10 }
}

/// Stateful, per-session glucose reconstructor (MK4/CT4 chain). Feed records in ascending
/// `glucoseId` order; hold one instance per sensor session.
final class AnytimeCalibrator {
    struct State {
        var tempSmoothPrev: Float
        var filteredPrev: Float
        var lastGlucoseId: Int
    }

    static let kBaseFactor: Float = 1.2
    static let autoFloor: Float = 0.9
    static let autoRampDenom: Float = 4800
    static let warmupRecords = 480
    static let tempMulSlope: Float = -0.04593
    static let tempReferenceC: Float = 32
    static let tempSmoothKneeC: Float = 30
    static let tempSmoothAlpha: Float = 0.25
    static let filterSaturationUpper: Float = 60
    static let filterFloorLower: Float = 1
    static let filterHighHoldThreshold: Float = 50

    let k0: Float
    private let kBase: Float
    private var tempSmoothPrev: Float = .nan
    private var filteredPrev: Float = .nan
    private var lastGlucoseId = -1
    private var pendingReset = true

    init(k0: Float) {
        self.k0 = k0
        kBase = k0 * Self.kBaseFactor
    }

    func autoSensitivity(_ glucoseId: Int) -> Float {
        if glucoseId <= 0 { return kBase * Self.autoFloor }
        let ramp = min(Self.autoFloor + Float(glucoseId) / Self.autoRampDenom, 1)
        return kBase * ramp
    }

    func effectiveTemperature(_ rawT: Float) -> Float {
        if rawT <= Self.tempSmoothKneeC {
            tempSmoothPrev = rawT
            return rawT
        }
        let prev = tempSmoothPrev
        let eff = prev.isNaN ? rawT : Self.tempSmoothAlpha * rawT + (1 - Self.tempSmoothAlpha) * prev
        tempSmoothPrev = eff
        return eff
    }

    func tempMultiplier(_ rawT: Float) -> Float {
        let eff = effectiveTemperature(rawT)
        return 1 + (eff - Self.tempReferenceC) * Self.tempMulSlope
    }

    func computeNext(_ record: AnytimeRawRecord) -> Float {
        let id = record.glucoseId
        if id < lastGlucoseId || pendingReset {
            pendingReset = false
            filteredPrev = .nan
        }
        lastGlucoseId = id
        let base = record.iwNa / kBase
        let mul = tempMultiplier(record.temperatureC)
        let gluRaw = base * mul
        let kAuto = autoSensitivity(id)
        let filtered = applyStepLimiter(gluRaw, kAuto)
        filteredPrev = filtered
        return filtered
    }

    private func applyStepLimiter(_ x: Float, _ r: Float) -> Float {
        let prev = filteredPrev
        if prev.isNaN { return min(x, Self.filterSaturationUpper) }
        if x > Self.filterSaturationUpper { return x }
        let delta = x - prev
        let cand: Float
        if delta > r {
            cand = min((x + prev * delta) / (delta + 1), prev + r)
        } else if delta < -r {
            cand = prev - r
        } else {
            cand = x
        }
        if cand < Self.filterFloorLower, x <= 0 { return x }
        if cand >= Self.filterHighHoldThreshold, x >= Self.filterHighHoldThreshold { return prev }
        return cand
    }

    func reset() {
        tempSmoothPrev = .nan
        filteredPrev = .nan
        lastGlucoseId = -1
        pendingReset = true
    }

    func snapshot() -> State { State(tempSmoothPrev: tempSmoothPrev, filteredPrev: filteredPrev, lastGlucoseId: lastGlucoseId) }

    func restoreState(_ state: State) {
        tempSmoothPrev = state.tempSmoothPrev
        filteredPrev = state.filteredPrev
        lastGlucoseId = state.lastGlucoseId
        pendingReset = false
    }
}

enum AnytimeTrendEstimator {
    struct Point { let timestampMs: Int64
        let mmol: Float }

    struct Estimate { let slopeMmolPerMin: Float
        let noiseMmol: Float }

    static func estimate(_ points: [Point]) -> Estimate? {
        if points.count < 3 { return nil }
        let t0 = points[0].timestampMs
        let xs = points.map { Double($0.timestampMs - t0) / 60000.0 }
        let ys = points.map { Double($0.mmol) }
        let meanX = xs.reduce(0, +) / Double(xs.count)
        let meanY = ys.reduce(0, +) / Double(ys.count)
        var sxx = 0.0, sxy = 0.0
        for i in points.indices {
            let dx = xs[i] - meanX
            sxx += dx * dx
            sxy += dx * (ys[i] - meanY)
        }
        if sxx <= 1E-9 { return Estimate(slopeMmolPerMin: 0, noiseMmol: 0) }
        let slope = sxy / sxx
        let intercept = meanY - slope * meanX
        var sse = 0.0
        for i in points.indices {
            let residual = ys[i] - (intercept + slope * xs[i])
            sse += residual * residual
        }
        return Estimate(slopeMmolPerMin: Float(slope), noiseMmol: Float((sse / Double(points.count)).squareRoot()))
    }
}

enum AnytimeAlgorithm {
    private static let calibratorLock = NSLock()
    private static var calibrators: [String: AnytimeCalibrator] = [:]

    static func isCt3Family(_ family: AnytimeFamily) -> Bool {
        [.ct3, .ct3Plus, .ct3Yuwell, .ct3Ultrasonic].contains(family)
    }

    private static func calibratorFor(_ persistentSensorId: String, k0: Float) -> AnytimeCalibrator {
        calibratorLock.lock()
        defer { calibratorLock.unlock() }
        if let existing = calibrators[persistentSensorId], existing.k0 == k0 { return existing }
        let created = AnytimeCalibrator(k0: k0)
        calibrators[persistentSensorId] = created
        return created
    }

    static func restoreCalibratorState(_ id: String, k0: Float, state: AnytimeCalibrator.State) {
        guard !id.isEmpty, k0 > 0 else { return }
        let c = AnytimeCalibrator(k0: k0)
        c.restoreState(state)
        calibratorLock.lock()
        calibrators[id] = c
        calibratorLock.unlock()
    }

    static func snapshotCalibratorState(_ id: String) -> AnytimeCalibrator.State? {
        calibratorLock.lock()
        defer { calibratorLock.unlock() }
        return calibrators[id]?.snapshot()
    }

    static func clearCalibratorState(_ id: String) {
        calibratorLock.lock()
        calibrators.removeValue(forKey: id)
        calibratorLock.unlock()
    }

    // ---- public compute ----

    /// Dispatch per family. CT2/CT-14 and CT4 use their validated reference models.
    static func compute(
        record: AnytimeRawRecord,
        family: AnytimeFamilyEntry,
        qr: AnytimeQrCalibration?,
        sampleTimeMs: Int64,
        sensorStartTimeMs: Int64,
        persistentSensorId: String
    ) -> AnytimeAlgorithmResult {
        let k = qr?.k ?? 0
        let voltageFlag = qr?.voltageFlag ?? 0
        let linear = computeLinear(record: record, k: k, r: qr?.r ?? 0, family: family, voltageFlag: voltageFlag)
        if family.family == .ct2 {
            return computeCt14(record: record, sampleTimeMs: sampleTimeMs, sensorStartTimeMs: sensorStartTimeMs)
        }
        if family.family == .ct4 {
            return computeModel(record: record, k0: k, persistentSensorId: persistentSensorId, rawMgdl: linear.rawMgdl)
        }
        return linear
    }

    /// Linear K/R fallback (pure).
    static func computeLinear(
        record: AnytimeRawRecord,
        k: Float,
        r: Float,
        family: AnytimeFamilyEntry? = nil,
        voltageFlag: Int = 0
    ) -> AnytimeAlgorithmResult {
        let kEff = k > 0 ? k : 0.30
        let rEff = r > 0 ? r : 50
        let rawIw = normalizedRawIw(record.iwNa, family: family, voltageFlag: voltageFlag)
        let rawMmol = kEff * rawIw + rEff / 100
        let mmol = max(rawMmol, AnytimeAlgo.mmolFloor)
        let mgdlTimes10 = min(
            max(Int((mmol * 18 * 10 + 0.5).rounded(.towardZero)), AnytimeAlgo.mgdlMinTimes10),
            AnytimeAlgo.mgdlMaxTimes10
        )
        return AnytimeAlgorithmResult(
            glucoseId: record.glucoseId,
            mmol: mmol,
            mgdlTimes10: mgdlTimes10,
            ibNa: record.ibNa,
            iwNa: record.iwNa,
            temperatureC: record.temperatureC,
            trend: 6,
            errorCode: 0,
            warnCode: 0,
            source: .linear,
            rawMgdl: rawMmol * 18
        )
    }

    /// CT2 aging-compensated raw current, nA.
    static func ct14RawNa(iwNa: Float, sampleTimeMs: Int64, sensorStartTimeMs: Int64) -> Float {
        let elapsedDays: Float = (sensorStartTimeMs > 0 && sampleTimeMs > sensorStartTimeMs)
            ? Float(sampleTimeMs - sensorStartTimeMs) / 86_400_000 : 0
        return iwNa + AnytimeAlgo.ct14AgingNaPerDay * elapsedDays
    }

    /// CT-14 empirical model: raw = Iw + 0.4·days; stock_mmol = (raw − 3.33) / 1.667.
    static func computeCt14(record: AnytimeRawRecord, sampleTimeMs: Int64, sensorStartTimeMs: Int64) -> AnytimeAlgorithmResult {
        let rawNa = ct14RawNa(iwNa: record.iwNa, sampleTimeMs: sampleTimeMs, sensorStartTimeMs: sensorStartTimeMs)
        let stockMmol = (rawNa - AnytimeAlgo.ct14DefaultIntercept) / AnytimeAlgo.ct14DefaultSlope
        let mmol = max(stockMmol, AnytimeAlgo.mmolFloor)
        let mgdlTimes10 = min(
            max(Int((mmol * 18 * 10 + 0.5).rounded(.towardZero)), AnytimeAlgo.mgdlMinTimes10),
            AnytimeAlgo.mgdlMaxTimes10
        )
        return AnytimeAlgorithmResult(
            glucoseId: record.glucoseId,
            mmol: mmol,
            mgdlTimes10: mgdlTimes10,
            ibNa: record.ibNa,
            iwNa: record.iwNa,
            temperatureC: record.temperatureC,
            trend: 6,
            errorCode: 0,
            warnCode: 0,
            source: .linear,
            rawMgdl: stockMmol * 18
        )
    }

    /// Reference App MK4 chain, stateful per sensor. Only call with ascending glucoseId.
    static func computeModel(
        record: AnytimeRawRecord,
        k0: Float,
        persistentSensorId: String,
        rawMgdl: Float
    ) -> AnytimeAlgorithmResult {
        let effectiveK0 = k0 > 0 ? k0 : AnytimeAlgo.ct4DefaultK0
        let calibrator = calibratorFor(persistentSensorId, k0: effectiveK0)
        let filteredMmol = calibrator.computeNext(record)
        let mmol = max(filteredMmol, AnytimeAlgo.mmolFloor)
        let mgdlTimes10 = min(
            max(Int((mmol * 18 * 10 + 0.5).rounded(.towardZero)), AnytimeAlgo.mgdlMinTimes10),
            AnytimeAlgo.mgdlMaxTimes10
        )
        return AnytimeAlgorithmResult(
            glucoseId: record.glucoseId,
            mmol: mmol,
            mgdlTimes10: mgdlTimes10,
            ibNa: record.ibNa,
            iwNa: record.iwNa,
            temperatureC: record.temperatureC,
            trend: 6,
            errorCode: 0,
            warnCode: 0,
            source: .model,
            rawMgdl: rawMgdl
        )
    }

    private static func normalizedRawIw(_ iwNa: Float, family: AnytimeFamilyEntry?, voltageFlag: Int) -> Float {
        if iwNa <= 0 || !iwNa.isFinite { return iwNa }
        return (family?.family == .ct4 && voltageFlag == 1) ? iwNa / 2 : iwNa
    }
}
