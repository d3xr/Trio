# AnytimeKit

Anytime / Yuwell CGM driver (CT2/CT2.5/CT3/CT3-Plus/CT3-Yuwell/CT3-Ultrasonic/CT4/CT5) for Trio,
ported from the `SensorKit` package of iGlucco and wrapped in a LoopKit `CGMManagerUI` conformance.

## Layout

| Target | Contents |
|---|---|
| `AnytimeKit` | BLE driver, protocol parsing, calibration engine, `CGMManager` conformance |
| `AnytimeKitUI` | `CGMManagerUI` conformance, onboarding and settings screens |
| `AnytimeKitTests` | Unit tests |

`LoopKit.framework` and `LoopKitUI.framework` resolve through `BUILT_PRODUCTS_DIR`, so this
project only builds as part of `Trio.xcworkspace` — the same arrangement G7SensorKit,
MedtrumKit and G6SensorKit use.

There is deliberately no plugin target: Trio links CGM frameworks directly and has no
runtime plugin-bundle scanning.

## The project file is generated

`AnytimeKit.xcodeproj` is produced by [XcodeGen](https://github.com/yonaskolb/XcodeGen)
from `project.yml`, and both are committed — you do not need XcodeGen to build.

Sources are picked up by directory, but the generated project lists each file as a target
member, so **adding or moving a file requires regeneration**:

```bash
cd AnytimeKit && xcodegen generate
```

Edit `project.yml`, never the `.xcodeproj`; regeneration discards manual project edits.

## Build and test

```bash
xcodebuild build -workspace Trio.xcworkspace -scheme AnytimeKitUI \
  -destination 'generic/platform=iOS Simulator'

xcodebuild test -workspace Trio.xcworkspace -scheme AnytimeKit \
  -destination 'platform=iOS Simulator,name=iPhone 17'
```

On hosts where the iOS test runner cannot bootstrap, use `xcodebuild build-for-testing` with the
same scheme and destination; assertion execution belongs to CI.

## Hardware validation

No live validation has been performed yet. The driver has protocol-level unit tests (CT2/CT4
handshake, frames, record layout, algorithm, warm-up, QR) and is intended for bench testing only
until verified against a sensor.
