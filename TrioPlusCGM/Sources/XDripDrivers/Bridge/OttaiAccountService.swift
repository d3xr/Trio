// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: public facade over the imported Ottai account client. The Ottai
// Bluetooth login needs per-sensor keys that only the manufacturer account can
// provide; Trio++ fetches them with the user's own credentials. Calls block on the
// network and must run off the main thread. Credentials are not stored by Trio++;
// the imported client keeps the account session token in UserDefaults as in xDrip+.
import Foundation

public enum OttaiRegion: String, CaseIterable, Sendable {
    /// Ottai global app: user name/e-mail + password.
    case global
    /// Ottai China app: phone + SMS code.
    case china
}

public enum OttaiAccountService {
    public static var isSignedIn: Bool { OttaiCloudClient.isSignedIn }
    public static var lastError: String { OttaiCloudClient.lastError }

    /// Global: password login.
    public static func signInGlobal(account: String, password: String) -> Bool {
        OttaiCloudClient.passwordLogin(account: account, password: password) != nil
    }

    /// China: request an SMS code; returns the request identifier needed for `signInChina`.
    public static func requestChinaSMS(phone: String) -> String? {
        OttaiCloudClient.requestSmsCode(phone: phone)
    }

    public static func signInChina(phone: String, code: String, requestId: String) -> Bool {
        OttaiCloudClient.smsLogin(phone: phone, code: code, requestId: requestId) != nil
    }

    public static func signOut() { OttaiCloudClient.logout() }

    /// Downloads and stores the Bluetooth materials of one sensor bound to the account.
    /// Returns a description of the outcome for display.
    public static func fetchSensorMaterials(sensorId: String) -> String {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        guard OttaiConstants.looksLikeMac(id) else { return "Invalid sensor ID" }
        let outcome = OttaiCloudClient.fetchAndSaveMaterials(cloudId: id)
        return String(describing: outcome)
    }

    /// True when the sensor's Bluetooth keys are stored on this phone.
    public static func hasSensorMaterials(sensorId: String) -> Bool {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        return OttaiRegistry.loadMaterials(sensorId: id).authKeys != nil
    }
}
