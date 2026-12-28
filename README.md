[🇺🇸 English](README.md) | [🇷🇺 Русский](README.ru.md)

# Trio+ 1.1.0 Frosty

Trio+ is an independent fork of [Trio 1.1.0 Frosty](https://github.com/nightscout/Trio/tree/v1.1.0), an open-source automated insulin delivery app for iPhone. It adds the **[Walnut](https://github.com/d3xr/walnut)** pump driver and four built-in CGM options. Trio+ reads the sensors directly over Bluetooth. No separate app needs to relay readings. Ottai still requires a manufacturer account to obtain Bluetooth keys.

[Build in a browser](#browser-build) · [Build with Xcode](#xcode) · [Update from upstream](DOCS/UPSTREAM_SYNC.md)

## Before you connect a pump

> [!WARNING]
> All four new CGM options are experimental and intended for isolated bench tests. This version has not been validated with physical sensors.
>
> **Start in Open Loop.** Trio+ shows recommendations while the pump continues to follow its own program. This is experimental DIY software distributed as source code, without warranty or any claim of medical device approval. You are responsible for building, testing and using it. A bad reading, a connection failure or an incorrect setting can lead to dangerous overdelivery or underdelivery of insulin.
>
> Start with a simulator or an isolated pump that is not connected to anyone. Check readings against a [blood glucose meter](https://www.niddk.nih.gov/health-information/diabetes/overview/managing-diabetes/continuous-glucose-monitoring), especially if symptoms disagree with the sensor. Verify the pump profile and history, keep a backup plan for manual therapy and discuss changes with your diabetes care team. Only consider Closed Loop after checking your own setup. [Open Loop and Closed Loop](https://triodocs.org/configuration/settings/closed-loop/) · [Pump safety and backup supplies](https://www.fda.gov/medical-devices/infusion-pumps/insulin-pumps-tips-using-your-insulin-pump-home)

**Extended wear is for bench testing only.** This project has no clinical evidence of accuracy beyond the rated 14 days for GS1 or 15 days for Ottai. A sensor can keep reporting values even if those values are unreliable. Readings accepted by Trio+ can affect automatic insulin delivery.

**Turning off extended GS1 readings leaves the loop mode unchanged.** Build 51 rejects new extended readings and rechecks queued readings before saving. It keeps existing history. In a separate test, three recent readings already in storage were enough for Closed Loop to send a temporary basal and a microbolus to a virtual pump after the switch was turned off.

## Devices added in Trio+

Look for the **Trio++ CGM (experimental)** section in **Add CGM**.

To add the pump, choose **Add Pump → Walnut**. Under **Add CGM**, choose **Ottai** for either region, **Sibionics GS1** for the CN model or **AiDex** for all three models in that family.

| Device | What the driver does | What to check |
| --- | --- | --- |
| **Walnut** | Communicates over Bluetooth Low Energy (BLE). The pump’s five-minute `0xA5` heartbeat triggers background reads. Tracks basal delivery and daily counters across midnight. Supports temporary basal rates (TBR), boluses and super microboluses (SMB). | After a disconnect, Walnut reconciles uncertain commands with pump history to reduce the risk of duplicate delivery. Always check the pump if the result is unclear. |
| **Ottai Global M8 / Syai** | Sign in to retrieve Bluetooth keys. Enter the sensor ID or paste the text from its QR code. Start or replace a sensor, or restore an existing one. | Start a new M8 with Ottai Global. Upload to Syai is off by default and requires a linked sensor and a Syai account. Confirming a new start requests **up to 30 days total**. An active sensor has a separate request button. The sensor may stop earlier. |
| **Ottai CN** | Sign in by SMS with a +86 number. Enter the ID or paste QR text to change sensors. Supports the same experimental lifetime request as Global. | A sleeping sensor needs NFC wake. The NFC code is excluded from this build and would require a separate NFC-enabled signing profile. |
| **Sibionics GS1 CN** (AA55/V115G) | Enter the sensor code, select a nearby device and verify its MAC address. GS1Native calculates glucose on the phone. Continued reading after day 14 is a per-sensor setting. | The first history request can start an unused sensor. The extended reading switch only changes what Trio+ accepts locally. |
| **AiDex X / LinX / LumiFlex** | Scan over BLE or enter the serial number. View voltage and sensor age, restore a session, reset the sensor or unpair it. | **Reset** clears sensor storage and requires a confirmed new start and a two-hour warm-up. **Unpair** requires manual reconnection. |

## Screenshots

Captured in the Build 51 development workspace on iOS Simulator. The graph uses the built-in Glucose Simulator. Select any image to enlarge it.

| Home and loop status | Walnut pump driver | CGM choices |
| :---: | :---: | :---: |
| [<img src="DOCS/images/home.png" alt="Trio+ home screen with a glucose graph and loop status" width="220">](DOCS/images/home.png) | [<img src="DOCS/images/walnut.png" alt="Walnut entry in Add Pump" width="220">](DOCS/images/walnut.png) | [<img src="DOCS/images/sources.png" alt="CGM picker with built-in drivers" width="220">](DOCS/images/sources.png) |

| Ottai Global M8 | Ottai CN | Sibionics GS1 CN | AiDex family |
| :---: | :---: | :---: | :---: |
| [<img src="DOCS/images/ottai.png" alt="Ottai Global M8 setup" width="165">](DOCS/images/ottai.png) | [<img src="DOCS/images/ottai-cn.png" alt="Ottai CN setup" width="165">](DOCS/images/ottai-cn.png) | [<img src="DOCS/images/gs1.png" alt="Sibionics GS1 CN setup" width="165">](DOCS/images/gs1.png) | [<img src="DOCS/images/aidex.png" alt="AiDex X, LinX and LumiFlex setup" width="165">](DOCS/images/aidex.png) |

### Session controls

These screens show disconnected demo sessions with synthetic identifiers and no live readings. The GS1 confirmation was cancelled. Extended reading stayed off.

| Ottai Global lifetime | Ottai CN lifetime | GS1 extension | AiDex reset and unpair |
| :---: | :---: | :---: | :---: |
| [<img src="DOCS/images/ottai-settings.png" alt="Ottai Global lifetime" width="165">](DOCS/images/ottai-settings.png) | [<img src="DOCS/images/ottai-cn-settings.png" alt="Ottai CN lifetime" width="165">](DOCS/images/ottai-cn-settings.png) | [<img src="DOCS/images/gs1-settings.png" alt="GS1 extension" width="165">](DOCS/images/gs1-settings.png) | [<img src="DOCS/images/aidex-settings.png" alt="AiDex reset and unpair" width="165">](DOCS/images/aidex-settings.png) |

| Walnut connection | Ottai CN session, Syai unavailable | GS1 warning |
| :---: | :---: | :---: |
| [<img src="DOCS/images/walnut-setup.png" alt="Walnut connection" width="220">](DOCS/images/walnut-setup.png) | [<img src="DOCS/images/ottai-cn-session.png" alt="Ottai CN session, Syai unavailable" width="220">](DOCS/images/ottai-cn-session.png) | [<img src="DOCS/images/gs1-warning.png" alt="GS1 warning" width="220">](DOCS/images/gs1-warning.png) |

## Browser Build

GitHub Actions builds Trio+ and uploads it to TestFlight. You need a GitHub account, a paid Apple Developer membership and TestFlight on your iPhone. No Mac is required. The [full setup guide](fastlane/testflight.md) walks through the Apple and GitHub forms.

1. Fork [d3xr/Trio](https://github.com/d3xr/Trio) and keep the repository name **Trio**. Check that the `main` branch contains `TrioPlusCGM` and `Vendor/Walnut`. Enable workflows in **Actions**.
2. Create an **empty, private** repository named `Match-Secrets` under the same owner or reuse the existing private one. In your fork, open **Settings → Secrets and variables → Actions → New repository secret**. Add the six secrets below. Keep their values out of the repository, workflow files and screenshots.

   | Source | Secret names |
   | --- | --- |
   | Apple Developer team | `TEAMID` |
   | App Store Connect API key | `FASTLANE_ISSUER_ID`, `FASTLANE_KEY_ID`, `FASTLANE_KEY` |
   | GitHub access token and signing repository password | `GH_PAT`, `MATCH_PASSWORD` |

3. Under **Actions**, select **1. Validate Secrets → Run workflow** on `main`. Once it succeeds, run **2. Add Identifiers** the same way.
4. In [Apple Developer](https://developer.apple.com/account/resources/identifiers/list), replace `TEAMID` with your Team ID and register or reuse `group.org.nightscout.TEAMID.trio.trio-app-group`. Assign it to **Trio**, **Trio Watch App** and **Trio Watch Complication**. Enable **Time Sensitive Notifications** for **Trio**.
5. In [App Store Connect](https://appstoreconnect.apple.com/apps), create or reuse the iOS app for `org.nightscout.TEAMID.trio`. Run **3. Create Certificates** before your first build. This can create or update certificates and provisioning profiles.
6. Run **4. Build Trio → Run workflow** on `main`. Confirm that the recursive checkout includes Walnut, the GS1Native checksum check passes and the TestFlight upload succeeds. The workflow builds the branch you select. It does not merge upstream changes.
7. **Back up your data and use a separate test phone.** An existing Trio app from the same team may have the same identifier and be replaced. Once Apple finishes processing the build, add it and your account to an [internal test group](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers). Accept the invitation in TestFlight, install the app and check the loop mode and device lists. Run a fresh build before the [90-day TestFlight limit](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/).

## Xcode

Tested with Xcode 27.0. The iPhone target requires iOS 17.6 or later. If an existing upstream override lacks the signing binding, the script preserves the file and prints the line to add.

1. On a Mac, install Xcode, open it once and sign in to your Apple Developer account under **Xcode → Settings → Accounts**. In Terminal, go to the folder where you want to keep the project.
2. Run these commands in order. When prompted, enter your Apple **Team ID**. The signing script sets `DEVELOPER_TEAM` in a local `ConfigOverride.xcconfig`. Keep this file out of Git.

   ```sh
   export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
   git clone --recursive --branch main https://github.com/d3xr/Trio.git
   cd Trio
   ./TrioPlusCGM/scripts/fetch-gs1native.sh
   ./scripts/configure-signing.sh
   ./scripts/verify-trio-plus.sh
   open Trio.xcworkspace
   ```

3. Check that verification passes. In Xcode, select the **Trio** scheme and check **Signing & Capabilities** for your team and the Trio App Group. If you already use Trio with the same team, the default bundle ID can match the installed app. Back up your data and use a separate test phone to avoid replacing it.
4. Connect and unlock your iPhone. Trust the Mac and enable [Developer Mode](https://developer.apple.com/documentation/xcode/enabling-developer-mode-on-a-device/) if prompted. Select the phone as the destination and choose **Product → Run**. On first launch, confirm **Open Loop**, then check **Add Pump** and **Add CGM**.

**How GS1Native gets into the app.** Xcode can compile without this module, but GS1 will not produce readings. Browser Build runs the same [fetch script](TrioPlusCGM/scripts/fetch-gs1native.sh) as the Mac instructions. It downloads the pinned version from [xdrip-plus](https://github.com/d3xr/xdrip-plus) and verifies file hashes against [the SHA-256 lock file](TrioPlusCGM/scripts/gs1native.lock.json). The binary is outside this Git repository. Stop if verification fails.

## What changed and what was tested

The [oref1](trio-oref/) and [OpenAPSSwift](Trio/Sources/APS/OpenAPSSwift/) calculation files match upstream v1.1.0. The integration code that supplies inputs and handles pump commands differs from upstream. [APSManager.swift](Trio/Sources/APS/APSManager.swift) and [OpenAPS.swift](Trio/Sources/APS/OpenAPS/OpenAPS.swift) match local Build 51. See [Updating from upstream](DOCS/UPSTREAM_SYNC.md) for the comparison and verification procedure.

- **Local Build 51** passed 1,149 standard checks. The separate GS1 test described above showed that saved readings could still trigger commands.
- **Build 50** ran overnight on an isolated iPhone XR and a physical Walnut pump bench with simulated glucose. All 94 heartbeat-triggered reads completed during 7 h 46 min 58 s in the background. Two temporary basal commands were not executed. The run did not verify manual bolus authentication, a nonzero delivery exactly at midnight, Build 51 or a physical CGM.

## Credits and licenses

Thanks to the [nightscout/Trio](https://github.com/nightscout/Trio) contributors, the Nightscout Foundation, Ivan Valkou and the FreeAPS X and iAPS communities, [OpenAPS](https://github.com/openaps/oref0), [LoopKit](https://github.com/LoopKit), xDrip+, xDrip4iOS and JugglucoNG. These are community integrations. Device names identify compatible models and imply no manufacturer endorsement.

- Trio is licensed under [AGPL-3.0-or-later](LICENSE.txt). See [copyright and third-party notices](NOTICE.md) and [acknowledgements](ACKNOWLEDGEMENTS.md).
- [Walnut](https://github.com/d3xr/walnut) uses AGPL-3.0-only. The imported xDrip driver code uses GPL-3.0, with component-specific terms in [TrioPlusCGM notices](TrioPlusCGM/NOTICE.md).
- [Trio documentation](https://triodocs.org/) · [OpenAPS documentation](https://openaps.readthedocs.io/en/latest/) · [Contributing](CONTRIBUTING.md)
