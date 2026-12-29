# AnytimeKit port notes

Sources: `iglucco/Packages/SensorKit` and `iglucco/iGlucco/Services/Bluetooth/Anytime/`
(Anytime BLE driver and algorithm), plus the QR parser translated from JugglucoNG's
`AnytimeQr.kt`. Both references were read-only and not modified.

## What was ported

| File in AnytimeKit | Source |
|---|---|
| `Core/SensorType.swift` | `SensorModels.swift` — `SensorType`, `SensorStatus` |
| `Core/SensorInfo.swift` | `SensorModels.swift` — `SensorInfo`, `BLEDevice` |
| `Core/GlucoseSample.swift` | `GlucoseSample.swift` + `GlucoseTrend.swift` |
| `Core/SensorDiscovery.swift` | `SensorTypeMatching.swift` — UUID configuration only |
| `Core/SensorDriver.swift` | `SensorDriver.swift` + `SensorSnapshot.swift` |
| `Core/SensorKitConfig.swift` | `SensorKitConfig.swift` + `DiagnosticLog.swift` |
| `Calibration/CalibrationPoint.swift` | `CalibrationPoint.swift` + `CalibrationProvider.swift` |
| `Calibration/CalibrationEngine.swift` | `CalibrationEngine.swift` — maths unchanged |
| `Calibration/CalibrationConditions.swift` | `CalibrationConditions.swift` |
| `Calibration/CalibrationStore.swift` | new; replaces `CalibrationRepository.swift` |
| `Drivers/Anytime/*` | `Services/Bluetooth/Anytime/*` and JugglucoNG CT4/CT2 references |
| `Drivers/Anytime/AnytimeQr.swift` | translated from JugglucoNG `AnytimeQr.kt` |

## Deliberate deviations from the original

1. **`SensorType` is trimmed to `.anytime`.** Trio gets other CGMs through their own kits.
2. **`SensorDriverRegistry` is not ported.** Trio holds one active CGM at a time; each manager
   owns its driver directly.
3. **`matches(name:advertisedServices:)` is a required `SensorDriver` method.** Name matching
   lives in the driver itself; the core only holds the scan configuration.
4. **`BLEManager` is not ported.** `SensorTransport` is a compact transport over the
   `SensorDriver.attach(peripheral:serial:centralManager:advertisedLocalName:)` seam.
5. **No `UserDefaults.standard` access.** Persistence goes through `CalibrationPointPersistence`;
   the CGM manager stores points in its LoopKit `rawState`. SwiftData `CalibrationRepository`
   was not ported because it depends on iGlucco's `GlucoseDatabase`.
6. **No `print()`.** Diagnostics go through `os.Logger` with the subsystem from
   `SensorKitConfig`, plus an optional `SensorKitLog.handler` for the settings trace.
7. **`CalibrationConditions` no longer depends on the app's `GlucoseUnit`.** The "glucose moving
   quickly" threshold is an explicit 18 mg/dL over 15 minutes. Warm-up time is a parameter instead
   of a hardcoded 2 hours: Anytime resolves per family (CT2/CT3/CT4/CT5).
8. **`CalibrationRecord`** (display record) was not ported.

## Notes on the original code (behaviour unchanged)

1. **The slope clamp does not bound the overall correction.** Clamps (0.55…1.45 and tighter) apply
   to the slope, while the intercept is picked freely afterwards. On `reference = 3 × sensor` points
   `xdripMedianSlope` clamps the slope to 1.40, gets intercept = 160 and returns 300 for raw = 100 —
   the original threefold distortion passes through. Pinned by
   `testSlopeClampDoesNotBoundTheOverallCorrection`. `CalibrationGuard` bounds the result at the CGM
   manager layer (±40% and a 40…400 mg/dL ceiling).
2. **Dead variable in `timeWeightedRobustRegression`.** `finalMad` was assigned in each of four
   iterations and never read; omitted on port.
3. **`SensorSnapshot` access levels** were mixed in the original; everything is `public` here.
