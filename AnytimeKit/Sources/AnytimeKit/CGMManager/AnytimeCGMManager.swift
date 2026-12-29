import Foundation
import LoopKit

/// Anytime / Yuwell (CT2/CT2.5/CT3/CT3-Plus/CT3-Yuwell/CT3-Ultrasonic/CT4/CT5).
///
/// Calibrates in hardware: a finger-stick is written to the sensor (`INPUT_BG_MG` or its
/// CT2 equivalent) and the sensor recalibrates itself, so no software correction is
/// layered on top.
public final class AnytimeCGMManager: SensorCGMManager {
    override public class var sensorType: SensorType { .anytime }

    override public class var pluginIdentifier: String { "AnytimeCGMManager" }

    /// The driver resolves the family from what the sensor actually is, not from the advertised
    /// name — a CT-4 that calls itself "Anytime  4pro" would otherwise be given CT5's 40-minute
    /// warm-up. Its answer is the only one that is right after a frame-based family adoption.
    override public var warmupMinutes: Int {
        (driver as? AnytimeSensorManager)?.currentWarmupMinutes
            ?? AnytimeFamilyTable.resolve(state.sensorSerial).warmupMinutes
    }

    override public func makeDriver(store: SensorStateStore) -> SensorDriver {
        let driver = AnytimeSensorManager()
        driver.stateStore = store
        return driver
    }
}

// MARK: - FactoryQRCalibratable

extension AnytimeCGMManager: FactoryQRCalibratable {
    public var factoryCalibrationSummary: String? {
        (driver as? AnytimeSensorManager)?.factoryCalibrationSummary
    }

    @discardableResult public func submitFactoryQR(_ raw: String) -> Result<String, FactoryQRError> {
        guard let anytimeDriver = driver as? AnytimeSensorManager else { return .failure(.notRecognized) }
        return anytimeDriver.submitFactoryQR(raw)
    }
}
