// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: public facade over the imported Ottai account client. The Ottai
// Bluetooth login needs per-sensor keys that only the manufacturer account can
// provide; Trio++ fetches them with the user's own credentials. Calls block on the
// network and must run off the main thread. Global passwords are never saved.
// The separate Syai provider uses the iOS Keychain for session renewal until logout.
import Foundation
import TrioPlusCGMCore

public enum OttaiRegion: String, CaseIterable, Sendable {
    /// Ottai Global app: e-mail + password (official Global phone session, as in xDrip+).
    case global
    /// Ottai China app: phone + SMS code.
    case china

    /// Separate Syai account, used for Syai uploads and existing sensors.
    case syai

    var apiBase: String {
        switch self {
        case .global: return OttaiConstants.apiBaseGlobal
        case .china: return OttaiConstants.apiBase
        case .syai: return OttaiConstants.apiBaseSyai
        }
    }

    public static func `for`(_ model: TrioPlusSensorModel) -> OttaiRegion {
        if model == .ottaiCN { return .china }
        return OttaiAccountService.region == .syai ? .syai : .global
    }
}

public enum OttaiAccountService {
    public static var isSignedIn: Bool { OttaiCloudClient.isSignedIn }
    public static var lastError: String { OttaiCloudClient.lastError }

    public static var region: OttaiRegion {
        let base = OttaiRegistry.loadApiBase()
        return OttaiRegion.allCases.first { $0.apiBase == base } ?? .china
    }

    /// As xDrip+ "Region": a change ends the current account session; Bluetooth keys are kept.
    public static func selectRegion(_ region: OttaiRegion) {
        guard OttaiRegistry.loadApiBase() != region.apiBase else { return }
        cloudUploadEnabled = false
        if self.region == .syai { OttaiSyaiClient.logout() }
        OttaiRegistry.clearAccountSession()
        OttaiRegistry.saveAccountLogin(nil)
        OttaiRegistry.saveApiBase(region.apiBase)
    }

    /// Global: e-mail + password through the official Global phone contract (xDrip+ `mailLogin`).
    /// Preparing and activating a new Global sensor require this session.
    public static func signInGlobal(account: String, password: String) -> Bool {
        selectRegion(.global)
        let result = OttaiCloudClient.perform {
            OttaiCloudClient.mailLogin(email: account, password: password, webBase: OttaiConstants.webBaseOttai)?.ok == true
        }
        lastOperationError = result.errorText
        return result.value && isSignedIn
    }

    /// Syai uses a separate login. Never forward a Global session to this endpoint.
    public static func signInSyai(account: String, password: String) -> Bool {
        let email = account.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !email.isEmpty, !password.isEmpty else { return false }
        cloudUploadEnabled = false
        selectRegion(.syai)
        let result = OttaiCloudClient.perform {
            OttaiCloudClient.mailLogin(email: email, password: password, webBase: OttaiConstants.webBaseSyai)?.ok == true
        }
        lastOperationError = result.errorText
        guard result.value, region == .syai, isSignedIn else { return false }
        OttaiRegistry.saveAccountLogin(email)
        return true
    }

    /// Error text of the last facade operation (cloud errors are kept per operation).
    nonisolated(unsafe) public private(set) static var lastOperationError = ""

    /// China: request an SMS code; returns the request identifier needed for `signInChina`.
    public static func requestChinaSMS(phone: String) -> String? {
        OttaiCloudClient.requestSmsCode(phone: phone)
    }

    public static func signInChina(phone: String, code: String, requestId: String) -> Bool {
        selectRegion(.china)
        let result = OttaiCloudClient.perform { OttaiCloudClient.smsLogin(phone: phone, code: code, requestId: requestId)?.ok == true }
        lastOperationError = result.errorText
        if result.value { OttaiRegistry.saveAccountLogin(phone) }
        return result.value && isSignedIn
    }

    public static var accountLogin: String { OttaiRegistry.loadAccountLogin() }

    /// The 12-hex cloud sensor ID in the form the account and driver use.
    public static func canonicalSensorId(_ value: String) -> String {
        OttaiConstants.extractMacFromQr(value) ?? OttaiConstants.canonicalSensorId(value)
    }

    public static var cloudUploadEnabled: Bool {
        get { OttaiRegistry.loadCloudUploadEnabled() }
        set { OttaiCloudUploader.setUploadEnabled(newValue) }
    }

    public static var cloudUploadStatus: String {
        if let reason = OttaiCloudUploader.unavailableReason() { return reason }
        let status = OttaiRegistry.loadCloudUploadStatus()
        return status.isEmpty ? "No uploads yet" : status
    }

    public static func signOut() {
        cloudUploadEnabled = false
        OttaiCloudClient.logout()
    }

    /// Downloads and stores the Bluetooth materials of one sensor bound to the account.
    /// Returns a description of the outcome for display.
    /// xDrip+ "Restore existing sensor" / "Restore already activated sensor": read-only.
    public static func fetchSensorMaterials(sensorId: String) -> String {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        guard OttaiConstants.looksLikeMac(id) else { return "Invalid sensor ID" }
        let result = OttaiCloudClient.perform { OttaiCloudClient.fetchAndSaveMaterials(cloudId: id) }
        switch result.value {
        case .saved: return "Bluetooth keys saved on this phone"
        case .readyForServerActivation: return "This sensor is new: its keys come only with activation. Use Check new Global sensor."
        case .failed: return result.errorText.isEmpty ? "The account returned no keys for this sensor" : result.errorText
        }
    }

    /// True when the sensor can be set up: keys stored, or a new Global sensor prepared (V3 bootstrap).
    public static func isReadyForBluetooth(sensorId: String) -> Bool {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        return hasSensorMaterials(sensorId: id) || OttaiRegistry.isV3CredentialBootstrapPending(id)
    }

    // MARK: - setup step (xDrip+ OttaiSetupStep)

    public struct SetupStep: Equatable, Sendable {
        public enum Kind: String, Sendable {
            case enterID, signIn, fetch, prepareNew, connect, activate, starting, finishingSetup, warmup, active, ended
        }
        public let kind: Kind
        public let title: String
        public let detail: String
    }

    /// The owner's setup state machine, fed with the same stored facts as in xDrip+.
    /// - Parameter commandStatus: the sensor command byte read by the driver (-1 = not read).
    public static func setupStep(sensorId: String, commandStatus: Int) -> SetupStep {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        let materials = OttaiRegistry.loadMaterials(sensorId: id)
        let provisionalStart = OttaiRegistry.loadProvisionalActiveTime(id)
        let step: OttaiSetupStep
        if let checkpoint = OttaiRegistry.loadActivationCheckpoint(id), checkpoint.commandSentAtMs > 0, !checkpoint.confirmed, commandStatus < 3 {
            step = .starting
        } else {
            step = OttaiSetupStep.resolve(
                sensorID: id, signedIn: isSignedIn, hasKeys: materials.authKeys != nil,
                bootstrapPending: OttaiRegistry.isV3CredentialBootstrapPending(id),
                pendingBind: OttaiRegistry.loadPendingBind(id) > 0,
                activationRequested: OttaiRegistry.loadActivationAttempted(id),
                activationStarted: OttaiRegistry.activationStarted(id) || provisionalStart > 0,
                commandStatus: commandStatus, savedCommandStatus: OttaiRegistry.sensorStatus(id),
                startMs: materials.activeTimeMs > 0 ? materials.activeTimeMs : provisionalStart,
                nowMs: Int64(Date().timeIntervalSince1970 * 1000), preheatPeriodMs: materials.preheatPeriodMs,
                newGlobalSensor: OttaiRegistry.loadApiBase() == OttaiConstants.apiBaseGlobal)
        }
        let kind: SetupStep.Kind
        switch step {
        case .enterID: kind = .enterID
        case .signIn: kind = .signIn
        case .fetch: kind = .fetch
        case .prepareNew: kind = .prepareNew
        case .connect: kind = .connect
        case .activate: kind = .activate
        case .starting: kind = .starting
        case .finishingSetup: kind = .finishingSetup
        case .warmup: kind = .warmup
        case .active: kind = .active
        case .ended: kind = .ended
        }
        return SetupStep(kind: kind, title: step.title, detail: step.detail)
    }

    /// xDrip+: "Restore already activated sensor" is offered next to "Check new Global sensor".
    public static func offersNewGlobalPreparation(sensorId: String, commandStatus: Int) -> Bool {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        guard setupStep(sensorId: id, commandStatus: commandStatus).kind == .prepareNew else { return false }
        return OttaiNewSensorPreparationPolicy.shouldOffer(
            apiBase: OttaiRegistry.loadApiBase(), signedIn: isSignedIn,
            hasKeys: OttaiRegistry.loadMaterials(sensorId: id).authKeys != nil,
            bootstrapPending: OttaiRegistry.isV3CredentialBootstrapPending(id), step: .prepareNew)
    }

    // MARK: - new Global sensor and account binding (xDrip+ flows, no Bluetooth command)

    public enum PreparationResult: Equatable, Sendable {
        case prepared
        /// Another sensor is still linked to the account (AppUser_AlreadyBinding).
        case anotherSensorLinked
        case failed(String)
    }

    /// xDrip+ "Check new Global sensor": verifies a new unused M8 with the Global account.
    /// Does not activate it and does not release another sensor.
    public static func prepareNewGlobalSensor(sensorId: String) -> PreparationResult {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        guard OttaiConstants.looksLikeMac(id) else { return .failed("Enter the sensor ID first") }
        guard OttaiRegistry.loadApiBase() == OttaiConstants.apiBaseGlobal, OttaiRegistry.loadSessionProfile() == .globalPhone else {
            return .failed("Sign in to Ottai Global again before preparing a new Global sensor. Saved Bluetooth keys are kept.")
        }
        let context = currentContext
        let result = OttaiCloudClient.perform { OttaiCloudClient.checkActivationBootstrap(mac: id, requestedContext: context) }
        if result.value { return .prepared }
        if result.failure?.code.caseInsensitiveCompare(OttaiCloudClient.bizAlreadyBinding) == .orderedSame { return .anotherSensorLinked }
        return .failed(result.errorText.isEmpty ? "The server did not provide verified preparation data. No sensor command was sent." : result.errorText)
    }

    /// Opaque account session captured before a confirmation, re-checked before the action.
    public struct AccountToken: Equatable, Sendable {
        fileprivate let apiBase: String, userId: String, login: String, generation: String
        fileprivate var context: OttaiAccountContext { OttaiAccountContext(apiBase: apiBase, userId: userId, login: login, generation: generation) }
    }

    static var currentContext: OttaiAccountContext { OttaiRegistry.accountContext() }

    public enum BindingLookup: Equatable, Sendable {
        case bound(sensorId: String, token: AccountToken)
        case unbound
        case failed(String)
    }

    /// Read only: which sensor Ottai Global currently links to the account.
    public static func currentGlobalBinding() -> BindingLookup {
        let context = currentContext
        guard context.apiBase == OttaiConstants.apiBaseGlobal, isSignedIn else { return .failed("Sign in to Ottai Global first") }
        let result = OttaiCloudClient.perform { OttaiCloudClient.currentGlobalBinding(requestedContext: context) }
        switch result.value {
        case let .bound(id):
            return .bound(sensorId: id, token: AccountToken(apiBase: context.apiBase, userId: context.userId, login: context.login, generation: context.generation))
        case .unbound: return .unbound
        case .failed: return .failed(result.errorText.isEmpty ? "The current account binding could not be verified. Nothing was unlinked." : result.errorText)
        }
    }

    /// xDrip+ "Unlink previous cloud sensor": one confirmed request, verified by a fresh read.
    /// Sends no Bluetooth command and keeps local keys. Returns the text to show.
    public static func releasePreviousGlobalBinding(previousId: String, newId: String, token: AccountToken) -> String {
        let context = token.context
        guard currentContext == context else { return "The account changed. Check the linked sensor again." }
        let result = OttaiCloudClient.perform {
            OttaiCloudClient.releasePreviousGlobalBinding(oldMac: previousId, newMac: newId, requestedContext: context)
        }
        switch result.value {
        case .released, .alreadyUnbound:
            return "The cloud no longer links \(previousId). New sensor \(newId) has NOT been activated. Use Check new Global sensor to continue."
        case .currentSensor: return "The old and new sensor IDs match. Nothing was unlinked."
        case let .bindingChanged(current): return "The account now links \(current). No further unlink was attempted."
        case .stillBound:
            return result.errorText.isEmpty ? "Ottai Global still reports \(previousId) as linked. No other request was sent." : result.errorText
        case .unverified: return "The result is uncertain: the server could not confirm the binding. Do not repeat before checking the account."
        case .failed: return result.errorText.isEmpty ? "The binding could not be verified. No unlink request was sent." : result.errorText
        }
    }

    public struct AccountSensor: Equatable, Sendable {
        public let sensorId: String
        public let linkedToAccount: Bool
        public let summary: String
    }

    /// xDrip+ "Choose sensor from account": read-only list.
    public static func accountSensors() -> Result<[AccountSensor], AccountError> {
        switch OttaiCloudClient.accountSensors() {
        case let .success(snapshot):
            return .success(snapshot.sensors.map { AccountSensor(sensorId: $0.mac, linkedToAccount: $0.boundToAccount, summary: $0.title) })
        case let .failure(error):
            return .failure(AccountError(message: (error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
    }

    public struct AccountError: Error, Equatable, Sendable { public let message: String }

    /// True when the sensor's Bluetooth keys are stored on this phone.
    public static func hasSensorMaterials(sensorId: String) -> Bool {
        let id = OttaiConstants.canonicalSensorId(sensorId)
        return OttaiRegistry.loadMaterials(sensorId: id).authKeys != nil
    }
}
