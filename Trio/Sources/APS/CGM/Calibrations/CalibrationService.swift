import Foundation
import LibreTransmitter
import Swinject

struct Calibration: JSON, Hashable, Identifiable {
    let x: Double
    let y: Double
    var date = Date()

    static let zero = Calibration(x: 0, y: 0)

    var id = UUID()
}

protocol CalibrationService {
    var slope: Double { get }
    var intercept: Double { get }
    var calibrations: [Calibration] { get }

    func addCalibration(_ calibration: Calibration)
    func removeCalibration(_ calibration: Calibration)
    func removeAllCalibrations()
    func removeLast()

    func calibrate(value: Int) -> Double
    func calibrationSnapshot() -> (Int) -> Double
}

final class BaseCalibrationService: CalibrationService, Injectable {
    private enum Config {
        static let minSlope = 0.8
        static let maxSlope = 1.25
        static let minIntercept = -100.0
        static let maxIntercept = 100.0
        static let maxValue = 500.0
        static let minValue = 0.0
    }

    @Injected() var storage: FileStorage!
    @Injected() var notificationCenter: NotificationCenter!
    private var lifetime = Lifetime()

    private let calibrationLock = NSLock()
    private var storedCalibrations: [Calibration] = []
    var calibrations: [Calibration] { calibrationLock.withLock { storedCalibrations } }

    init(resolver: Resolver) {
        injectServices(resolver)
        storedCalibrations = storage.retrieve(OpenAPS.Trio.calibrations, as: [Calibration].self) ?? []
        subscribe()
    }

    private func subscribe() {
//        notificationCenter.publisher(for: .newSensorDetected)
//            .sink { [weak self] _ in
//                self?.removeAllCalibrations()
//            }
//            .store(in: &lifetime)
    }

    var slope: Double {
        slope(for: calibrations)
    }

    private func slope(for calibrations: [Calibration]) -> Double {
        guard calibrations.count >= 2 else {
            return 1
        }

        let xs = calibrations.map(\.x)
        let ys = calibrations.map(\.y)
        let sum1 = average(multiply(xs, ys)) - average(xs) * average(ys)
        let sum2 = average(multiply(xs, xs)) - pow(average(xs), 2)
        // Repeated sensor values determine only an offset. Use the same unit
        // slope as for a single point and apply the mean offset below.
        guard sum2 > 0, sum2.isFinite, sum1.isFinite else { return 1 }
        let slope = sum1 / sum2
        guard slope.isFinite else { return 1 }

        return min(max(slope, Config.minSlope), Config.maxSlope)
    }

    var intercept: Double {
        let points = calibrations
        return intercept(for: points, slope: slope(for: points))
    }

    private func intercept(for calibrations: [Calibration], slope: Double) -> Double {
        guard calibrations.count >= 1 else {
            return 0
        }
        let xs = calibrations.map(\.x)
        let ys = calibrations.map(\.y)

        let intercept = average(ys) - slope * average(xs)
        guard intercept.isFinite else { return 0 }

        return min(max(intercept, Config.minIntercept), Config.maxIntercept)
    }

    func calibrate(value: Int) -> Double {
        calibrationSnapshot()(value)
    }

    // Both coefficients and both glucose fields must use the same set of points.
    func calibrationSnapshot() -> (Int) -> Double {
        let points = calibrations
        let slope = self.slope(for: points)
        let intercept = self.intercept(for: points, slope: slope)
        return { (intercept + slope * Double($0)).clamped(Config.minValue ... Config.maxValue) }
    }

    private func updateCalibrations(_ change: (inout [Calibration]) -> Void) {
        // Order mutations and disk writes together, without holding our lock during I/O.
        storage.transaction { storage in
            let points = calibrationLock.withLock {
                change(&storedCalibrations)
                return storedCalibrations
            }
            storage.save(points, as: OpenAPS.Trio.calibrations)
        }
    }

    func addCalibration(_ calibration: Calibration) {
        guard calibration.x.isFinite, calibration.y.isFinite else { return }
        updateCalibrations { $0.append(calibration) }
    }

    func removeCalibration(_ calibration: Calibration) {
        updateCalibrations { $0.removeAll { $0 == calibration } }
    }

    func removeAllCalibrations() {
        updateCalibrations { $0.removeAll() }
    }

    func removeLast() {
        updateCalibrations { _ = $0.popLast() }
    }

    private func average(_ input: [Double]) -> Double {
        input.reduce(0, +) / Double(input.count)
    }

    private func multiply(_ a: [Double], _ b: [Double]) -> [Double] {
        zip(a, b).map(*)
    }
}
