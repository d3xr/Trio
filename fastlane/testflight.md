[🇺🇸 English](../README.md#browser-build) | [🇷🇺 Русский](../README.ru.md#browser-build)

# Trio+ Browser Build

Use your own Apple Developer membership and a private signing store. The four workflows run on demand. **Build Trio** builds the commit selected at dispatch. It never merges another repository. Check the commit and the workflow changes before giving a fork access to signing secrets.

## 1. Prepare the fork and signing store

1. Fork [d3xr/Trio](https://github.com/d3xr/Trio) and enable Actions. If you already have a fork on the same network, confirm it actually contains the Trio+ branch before proceeding. Check the README, `Vendor/Walnut` and `TrioPlusCGM/scripts/gs1native.lock.json`. A fork of stock Trio may have the same repository name.
2. In [Apple Developer](https://developer.apple.com/account/) find the ten-character team identifier under Membership. In [App Store Connect](https://appstoreconnect.apple.com/access/integrations/api) open **Users and Access → Integrations → Team Keys**. Have the account holder enable access if necessary. Create a dedicated team API key with the permissions needed to manage identifiers, profiles and distribution. The upstream setup uses **Admin**. Save the issuer ID, key ID and the downloaded private key securely. Apple makes the file available once.
3. In the account or organization that owns the fork, create an **empty, private** repository without a README, license or ignore file. Name it `Match-Secrets` or reuse the existing private one. Fastlane Match stores encrypted signing assets there. Keep the existing Match password if you have one. Never delete the store to work around an error.
4. Provide a GitHub access token with read and write access to this private store, subject to your organization’s SSO policy. Use the narrowest suitable permissions. If the store is empty, the first validation only checks visibility and Apple access. The first successful signing run establishes the Match password. A classic token with `repo` is broad. The build does not need the `workflow` scope to modify its own source. A token limited to one repository requires creating the private store beforehand.
5. In your Trio fork go to **Settings → Secrets and variables → Actions → New repository secret**. Set `TEAMID`, `FASTLANE_ISSUER_ID`, `FASTLANE_KEY_ID`, `FASTLANE_KEY` (the complete multiline content of the downloaded file), `GH_PAT` (access to the store) and `MATCH_PASSWORD`. Do not put values in files, repository variables, issues or screenshots.
6. Run **1. Validate Secrets** on `main`. Confirm that the signing store is private. Then run **2. Add Identifiers**. The workflows never revoke distribution certificates. A failed signing check requires reviewing profiles and access.

## Add App Group to Bundle Identifiers

In [Certificates, Identifiers & Profiles](https://developer.apple.com/account/resources/identifiers/list) create or reuse the App Group `group.org.nightscout.TEAMID.trio.trio-app-group`, replacing `TEAMID` with your own team identifier. **Add Identifiers** creates identifiers and enables capabilities. You still need to assign the group and save the changes.

| Identifier suffix after `org.nightscout.TEAMID.trio` | Target | App Group |
|---|---|---|
| None | Trio | Assign the group and enable Time Sensitive Notifications |
| `.watchkitapp` | Trio Watch App | Assign the same group |
| `.watchkitapp.TrioWatchComplication` | Trio Watch Complication | Assign the same group |
| `.LiveActivity` | Live Activity | No group assignment |

These identifiers are shared with upstream Trio on the same team. Back up the existing app and use a separate test phone. Do not replace an installation you depend on.

## 3. Certificates and 4. Build Trio

1. In [App Store Connect → Apps](https://appstoreconnect.apple.com/apps) select the existing app or **+ → New App**. Choose iOS, a unique name, a primary language, the base Trio bundle ID, a unique SKU and the appropriate user access. Accept any pending agreements.
2. Run **3. Create Certificates** to prepare signing. Check existing certificates before any changes. Run **4. Build Trio** on the reviewed branch. The workflow verifies the recursive checkout, fetches GS1Native from a pinned commit, checks the SHA-256 lock before SwiftPM resolves the package, builds the archive and checks the actual app for the native classes before upload. A failed verification blocks upload.
3. After Apple processes the build, create or select an internal TestFlight group, add the build and invite your account. Install it through TestFlight. Check the build number, Open Loop, available devices and units before connecting any hardware. Review [the safety notes](../README.md) first.
4. Start another build before the current [TestFlight build expires](https://developer.apple.com/help/app-store-connect/test-a-beta-version/testflight-overview/). Review updates from **d3xr/Trio** separately. If GitHub suggests syncing directly from stock Trio, stop and check the parent. See [the upstream guide](../DOCS/UPSTREAM_SYNC.md).

## If a check fails

- **Submodule access** — verify that the exact Walnut commit is publicly reachable. Never paste a private token into a submodule URL.
- **GS1Native** — a hash failure or missing class blocks distribution. Restore the verified source and lock together. Never disable a check.
- **Signing** — verify all six secrets, the same private Match store, the three group assignments and valid profiles. Do not post build logs or provisioning profiles to public issues.
- **Release notes** — the upstream version and TestFlight build number can differ. Identify the source by the exact commit shown in the run.
