// SPDX-License-Identifier: AGPL-3.0-or-later
// Trio++ CGM: LoopKitUI conformance — setup, sensor/session control, status and diagnostics.
import LoopKit
import LoopKitUI
import SwiftUI
import TrioPlusCGMCore
import UIKit
import XDripDrivers

extension TrioPlusCGMManager: CGMManagerUI {
    public static var onboardingImage: UIImage? { UIImage(systemName: "sensor.tag.radiowaves.forward") }
    public var smallImage: UIImage? { Self.onboardingImage }

    public static func setupViewController(bluetoothProvider _: BluetoothProvider, displayGlucosePreference _: DisplayGlucosePreference,
                                           colorPalette _: LoopUIColorPalette, allowDebugFeatures _: Bool,
                                           prefersToSkipUserInteraction _: Bool) -> SetupUIResult<CGMManagerViewController, CGMManagerUI>
    {
        // LoopKit calls this from the main thread; its onboarding/completion delegates are @MainActor.
        MainActor.assumeIsolated {
            let nav = TrioPlusCGMNavigationController()
            let setup = TrioPlusSetupModel(managerType: self)
            setup.onFinish = { [weak nav] manager in
                guard let nav else { return }
                nav.cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didCreateCGMManager: manager)
                nav.cgmManagerOnboardingDelegate?.cgmManagerOnboarding(didOnboardCGMManager: manager)
                nav.completionDelegate?.completionNotifyingDidComplete(nav)
            }
            setup.onCancel = { [weak nav] in guard let nav else { return }; nav.completionDelegate?.completionNotifyingDidComplete(nav) }
            nav.setViewControllers([UIHostingController(rootView: TrioPlusSetupView(model: setup))], animated: false)
            return .userInteractionRequired(nav)
        }
    }

    public func settingsViewController(bluetoothProvider _: BluetoothProvider, displayGlucosePreference: DisplayGlucosePreference,
                                       colorPalette _: LoopUIColorPalette, allowDebugFeatures _: Bool) -> CGMManagerViewController
    {
        MainActor.assumeIsolated {
            let nav = TrioPlusCGMNavigationController()
            let model = TrioPlusSettingsModel(manager: self)
            model.onDone = { [weak nav, weak model] in
                model?.stopUpdates()
                guard let nav else { return }
                nav.completionDelegate?.completionNotifyingDidComplete(nav)
            }
            nav.setViewControllers([UIHostingController(rootView: TrioPlusSettingsView(model: model).environmentObject(displayGlucosePreference))], animated: false)
            return nav
        }
    }

    public var cgmStatusHighlight: DeviceStatusHighlight? {
        if stateSnapshot.userDisconnected { return TrioPlusHighlight("Disconnected", "antenna.radiowaves.left.and.right.slash", .warning) }
        switch lifecycle() {
        case .warmup: return TrioPlusHighlight("Sensor warmup", "clock", .normalCGM)
        case .expired: return TrioPlusHighlight("Sensor expired", "exclamationmark.circle.fill", .critical)
        case .ended: return TrioPlusHighlight("Sensor ended", "exclamationmark.circle.fill", .critical)
        case .needsActivation: return TrioPlusHighlight("Start sensor", "exclamationmark.circle.fill", .warning)
        case .activationPending: return TrioPlusHighlight("Starting sensor", "clock", .warning)
        case .unknown, .active: break
        }
        if inSignalLoss { return TrioPlusHighlight("Signal loss", "exclamationmark.circle.fill", .warning) }
        return nil
    }

    public var cgmLifecycleProgress: DeviceLifecycleProgress? {
        switch lifecycle() {
        case let .warmup(progress, _): return TrioPlusProgress(percentComplete: progress, progressState: .dimmed)
        case let .active(progress, _):
            return TrioPlusProgress(percentComplete: progress, progressState: progress > 0.9 ? .warning : .normalCGM)
        default: return nil
        }
    }

    public var cgmStatusBadge: DeviceStatusBadge? { nil }
}

struct TrioPlusHighlight: DeviceStatusHighlight {
    let localizedMessage: String
    let imageName: String
    let state: DeviceStatusHighlightState
    init(_ message: String, _ image: String, _ state: DeviceStatusHighlightState) {
        localizedMessage = message; imageName = image; self.state = state
    }
}

struct TrioPlusProgress: DeviceLifecycleProgress {
    let percentComplete: Double
    let progressState: DeviceLifecycleProgressState
}

@MainActor
final class TrioPlusCGMNavigationController: UINavigationController, CGMManagerOnboarding, CompletionNotifying {
    weak var cgmManagerOnboardingDelegate: CGMManagerOnboardingDelegate?
    weak var completionDelegate: CompletionDelegate?
}

// MARK: - Ottai account (shared by setup and settings)

/// The owner's xDrip+ account flows for Ottai: sign-in per region (Global: e-mail + password
/// on the official Global phone session; China: SMS), sign-out, and the read-only sensor list.
/// Cloud calls run one at a time on a serial queue, as in xDrip+. Trio++ does not store the password.
@MainActor
final class TrioPlusOttaiAccount: ObservableObject {
    static let queue = DispatchQueue(label: "org.trioplus.cgm.ottai-cloud", qos: .userInitiated)

    @Published var region: OttaiRegion { didSet { refresh() } }
    @Published var login = OttaiAccountService.accountLogin
    @Published var password = ""
    @Published var smsCode = ""
    @Published var smsRequestId: String?
    @Published private(set) var busy: String?
    @Published var message: String?
    @Published private(set) var signedIn = false
    @Published private(set) var sensors: [OttaiAccountService.AccountSensor] = []
    var onChange: (() -> Void)?

    init(region: OttaiRegion) {
        self.region = region
        refresh()
    }

    func refresh() {
        signedIn = OttaiAccountService.isSignedIn && OttaiAccountService.region == region
    }

    /// Runs `work` on the cloud queue; its text is shown when done.
    func run(_ label: String, _ work: @escaping () -> String?, then: (@MainActor () -> Void)? = nil) {
        guard busy == nil else { return }
        busy = label
        Self.queue.async {
            let text = work()
            Task { @MainActor in
                self.busy = nil
                if let text { self.message = text }
                self.refresh()
                then?()
                self.onChange?()
            }
        }
    }

    func signIn() {
        let (login, password, code, region, request) = (self.login, self.password, smsCode, self.region, smsRequestId)
        self.password = ""
        run("Signing in…", {
            switch region {
            case .global:
                return OttaiAccountService.signInGlobal(account: login, password: password)
                    ? "Signed in" : Self.failure(OttaiAccountService.lastOperationError, "Check your e-mail, password and region.")
            case .china:
                guard let request else { return "Request the SMS code first" }
                return OttaiAccountService.signInChina(phone: login, code: code, requestId: request)
                    ? "Signed in" : Self.failure(OttaiAccountService.lastOperationError, "Check the code and try again.")
            }
        })
    }

    func requestSMS() {
        let phone = login
        guard busy == nil else { return }
        busy = "Sending code…"
        Self.queue.async {
            let id = OttaiAccountService.requestChinaSMS(phone: phone)
            let error = OttaiAccountService.lastError
            Task { @MainActor in
                self.busy = nil
                self.smsRequestId = id
                self.message = id == nil ? Self.failure(error, "The server did not accept the number.") : "SMS code sent"
            }
        }
    }

    func signOut() {
        run("Signing out…", { OttaiAccountService.signOut(); return "Signed out. Saved Bluetooth keys are kept." })
    }

    /// xDrip+ "Choose sensor from account" (read-only).
    func loadSensors() {
        run("Loading sensors…", {
            switch OttaiAccountService.accountSensors() {
            case let .success(list):
                Task { @MainActor in self.sensors = list }
                return list.isEmpty ? "No sensors in this account" : nil
            case let .failure(error):
                return error.message
            }
        })
    }

    nonisolated static func failure(_ text: String, _ fallback: String) -> String { text.isEmpty ? fallback : text }
}

struct TrioPlusOttaiAccountSection: View {
    @ObservedObject var account: TrioPlusOttaiAccount
    var footer: String = TrioPlusText.ottaiAccountFooter

    var body: some View {
        Section(header: Text("Manufacturer account — \(account.region == .global ? "Ottai Global" : "Ottai China")"), footer: Text(footer)) {
            if account.signedIn {
                HStack { Text("Account"); Spacer(); Text(account.login.isEmpty ? "Signed in" : account.login).foregroundColor(.secondary) }
                Button("Sign out") { account.signOut() }.disabled(account.busy != nil)
            } else {
                TextField(account.region == .global ? "E-mail" : "Phone (China +86)", text: $account.login)
                    .textContentType(.username).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .keyboardType(account.region == .global ? .emailAddress : .phonePad)
                if account.region == .global {
                    SecureField("Password", text: $account.password).textContentType(.password)
                } else {
                    Button("Request SMS code") { account.requestSMS() }.disabled(account.busy != nil || account.login.isEmpty)
                    TextField("SMS code", text: $account.smsCode).keyboardType(.numberPad)
                }
                Button("Sign in") { account.signIn() }.disabled(account.busy != nil || account.login.isEmpty)
            }
            if let busy = account.busy { HStack { ProgressView(); Text(busy).font(.footnote) } }
        }
    }
}

// MARK: - setup

@MainActor
final class TrioPlusSetupModel: ObservableObject {
    let managerType: TrioPlusCGMManager.Type
    var models: [TrioPlusSensorModel] { TrioPlusSensorModel.allCases.filter { $0.family == managerType.family } }
    @Published var model: TrioPlusSensorModel { didSet { account.region = OttaiRegion.for(model); refreshKeys() } }
    @Published var primary = "" { didSet { refreshKeys() } }
    @Published var secondary = ""
    @Published var gs1StartAuthorized = false
    @Published var gs1Candidates: [GS1SensorFinder.Candidate] = []
    @Published var gs1Selected: UUID?
    @Published var busy = false
    @Published var message: String?
    @Published var confirmPrepare = false
    @Published private(set) var readyForBluetooth = false
    let account: TrioPlusOttaiAccount
    private let finder = GS1SensorFinder()
    var onFinish: ((TrioPlusCGMManager) -> Void)?
    var onCancel: (() -> Void)?

    init(managerType: TrioPlusCGMManager.Type) {
        self.managerType = managerType
        model = managerType.defaultModel
        account = TrioPlusOttaiAccount(region: OttaiRegion.for(managerType.defaultModel))
        account.onChange = { [weak self] in self?.refreshKeys() }
    }

    var identity: SensorIdentity {
        SensorIdentity(primary: primary.trimmingCharacters(in: .whitespacesAndNewlines),
                       secondary: secondary.isEmpty ? nil : secondary.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func refreshKeys() { readyForBluetooth = model.family == .ottai && OttaiAccountService.isReadyForBluetooth(sensorId: primary) }

    var validationError: String? {
        if case let .invalidIdentity(text)? = XDripDriverBridge.validate(identity, for: model) { return text }
        if model == .sibionicsGS1CN, gs1Selected == nil { return "Select the GS1 sensor found nearby" }
        if model == .sibionicsGS1CN, !gs1StartAuthorized { return "Confirm the GS1 start notice" }
        if model.family == .ottai, !readyForBluetooth {
            return model == .ottaiGlobal
                ? "Sign in, then restore this sensor's Bluetooth keys or check it as a new Global sensor"
                : "Sign in and download this sensor's Bluetooth keys"
        }
        return nil
    }

    /// xDrip+ "Restore existing sensor": read-only key download for a sensor already in the account.
    func fetchKeys() {
        let id = primary
        account.run("Reading sensor keys…", { OttaiAccountService.fetchSensorMaterials(sensorId: id) })
    }

    /// xDrip+ "Check new Global sensor": no activation, no unlink.
    func prepareNew() {
        let id = primary
        account.run("Checking the new sensor…", {
            switch OttaiAccountService.prepareNewGlobalSensor(sensorId: id) {
            case .prepared: return "New sensor checked. After adding it, connect and use Start sensor. Activation has not been sent."
            case .anotherSensorLinked:
                return "Ottai Global reports another sensor still linked to this account (AppUser_AlreadyBinding). Add this sensor, then use Unlink previous cloud sensor in its settings after reviewing the linked ID. Nothing was activated or unlinked."
            case let .failed(text): return text
            }
        })
    }

    func choose(_ sensor: OttaiAccountService.AccountSensor) { primary = sensor.sensorId }

    func scanGS1() {
        busy = true
        gs1Candidates = []
        finder.scan(code: primary) { [weak self] found, error in
            guard let self else { return }
            self.busy = false
            self.gs1Candidates = found
            self.message = error ?? (found.isEmpty ? "No matching GS1 sensor nearby" : nil)
        }
    }

    func selectGS1(_ id: UUID) {
        gs1Selected = id
        finder.readMAC(of: id) { [weak self] mac in
            Task { @MainActor in
                if let mac, self?.secondary.isEmpty == true { self?.secondary = mac }
            }
        }
    }

    func finish() {
        guard validationError == nil else { return }
        finder.stop()
        let manager = managerType.init(model: model, identity: identity, gs1StartAuthorized: gs1StartAuthorized)
        if let id = gs1Selected { manager.controller.selectBluetoothIdentifier(id) }
        manager.controller.connect()
        onFinish?(manager)
    }
}

struct TrioPlusSetupView: View {
    @ObservedObject var model: TrioPlusSetupModel
    @ObservedObject var account: TrioPlusOttaiAccount

    init(model: TrioPlusSetupModel) {
        _model = ObservedObject(wrappedValue: model)
        _account = ObservedObject(wrappedValue: model.account)
    }

    var body: some View {
        Form {
            Section(footer: Text(TrioPlusText.experimentalFooter)) {
                Picker("Sensor", selection: $model.model) {
                    ForEach(model.models, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            switch model.model.family {
            case .ottai: ottaiSections
            case .sibionics: gs1Section
            case .aidex:
                Section(header: Text("AiDex"), footer: Text("Serial number printed on the transmitter.")) {
                    TextField("Serial number", text: $model.primary).autocorrectionDisabled()
                }
            }
            Section(footer: Text(model.validationError ?? "")) {
                Button("Add sensor") { model.finish() }.disabled(model.validationError != nil || model.busy || account.busy != nil)
                Button("Cancel", role: .cancel) { model.onCancel?() }
            }
            if let message = model.message ?? account.message { Section { Text(message).font(.footnote) } }
        }
        .navigationTitle(model.managerType.title)
        .overlay { if model.busy { ProgressView() } }
        .alert("Check new sensor?", isPresented: $model.confirmPrepare) {
            Button("Check sensor") { model.prepareNew() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check new sensor \(model.identity.primary) with your Global account? Use this for a new unused sensor. This check does not activate it or release another sensor. You will connect to the sensor and confirm activation separately.")
        }
    }

    @ViewBuilder private var ottaiSections: some View {
        TrioPlusOttaiAccountSection(account: account)
        Section(header: Text("Sensor"), footer: Text("12-character sensor ID from the box or the Ottai app. A new, unused sensor may not be listed in the account yet.")) {
            TextField("Sensor ID", text: $model.primary).autocorrectionDisabled().textInputAutocapitalization(.characters)
            if account.signedIn {
                Button("Choose sensor from account") { account.loadSensors() }.disabled(account.busy != nil)
                ForEach(account.sensors, id: \.sensorId) { sensor in
                    Button { model.choose(sensor) } label: {
                        VStack(alignment: .leading) {
                            HStack {
                                Text(sensor.sensorId)
                                Spacer()
                                if model.identity.primary.uppercased() == sensor.sensorId { Image(systemName: "checkmark") }
                            }
                            Text(sensor.summary).font(.caption2).foregroundColor(.secondary)
                        }
                    }
                }
            }
            Button(model.readyForBluetooth ? "Sensor ready for Bluetooth — read keys again" : "Restore existing sensor (download keys)") { model.fetchKeys() }
                .disabled(!account.signedIn || account.busy != nil)
            if model.model == .ottaiGlobal {
                Button("Check new Global sensor") { model.confirmPrepare = true }
                    .disabled(!account.signedIn || account.busy != nil || model.readyForBluetooth)
            }
        }
    }

    private var gs1Section: some View {
        Section(header: Text("GS1 CN"), footer: Text(TrioPlusText.gs1StartFooter)) {
            TextField("Sensor code (8 characters)", text: $model.primary).autocorrectionDisabled().textInputAutocapitalization(.characters)
            Button("Find sensor nearby") { model.scanGS1() }
            ForEach(model.gs1Candidates, id: \.id) { candidate in
                Button {
                    model.selectGS1(candidate.id)
                } label: {
                    HStack {
                        Text(candidate.name)
                        Spacer()
                        if model.gs1Selected == candidate.id { Image(systemName: "checkmark") }
                    }
                }
            }
            TextField("Sensor MAC", text: $model.secondary).autocorrectionDisabled().textInputAutocapitalization(.characters)
            Toggle("I understand that the first connection may start an unused sensor", isOn: $model.gs1StartAuthorized)
        }
    }
}

// MARK: - settings

@MainActor
final class TrioPlusSettingsModel: ObservableObject {
    let manager: TrioPlusCGMManager
    @Published private(set) var refresh = 0
    @Published var confirmActivation = false
    @Published var confirmDelete = false
    @Published var confirmLifetime = false
    @Published var confirmPrepare = false
    @Published var confirmUnpair = false
    @Published var confirmUnlink = false
    @Published private(set) var unlinkCandidate: (previous: String, token: OttaiAccountService.AccountToken)?
    let account: TrioPlusOttaiAccount
    var onDone: (() -> Void)?
    private var timer: Timer?

    init(manager: TrioPlusCGMManager) {
        self.manager = manager
        account = TrioPlusOttaiAccount(region: OttaiRegion.for(manager.controller.model))
        manager.onChange = { [weak self] in self?.refresh += 1 }
        account.onChange = { [weak self] in self?.refresh += 1 }
        // Scheduled on the main run loop; refreshes ages and countdowns.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh += 1 }
        }
    }

    func stopUpdates() { timer?.invalidate(); timer = nil }

    var controller: SourceController { manager.controller }
    var state: SourceState { controller.state }
    var capabilities: CGMCapabilities { controller.model.capabilities }
    var sensorId: String { state.identity.primary }
    var isOttai: Bool { controller.model.family == .ottai }

    /// xDrip+ setup step from the stored facts and the sensor's command byte.
    var ottaiStep: OttaiAccountService.SetupStep? {
        isOttai ? OttaiAccountService.setupStep(sensorId: sensorId, commandStatus: controller.ottaiCommandStatus ?? -1) : nil
    }

    var offersRestoreNextToPrepare: Bool {
        isOttai && OttaiAccountService.offersNewGlobalPreparation(sensorId: sensorId, commandStatus: controller.ottaiCommandStatus ?? -1)
    }

    func performOttaiStep() {
        guard let step = ottaiStep, account.busy == nil else { return }
        switch step.kind {
        case .signIn: account.message = "Sign in in the account section below."
        case .fetch, .finishingSetup: fetchKeys()
        case .prepareNew: confirmPrepare = true
        case .connect: controller.connect()
        case .activate: confirmActivation = true
        case .enterID, .starting, .warmup, .active, .ended: break
        }
    }

    func fetchKeys() {
        let id = sensorId
        account.run("Reading sensor keys…", { OttaiAccountService.fetchSensorMaterials(sensorId: id) }, then: { [weak self] in
            self?.controller.reloadDriver()
        })
    }

    func prepareNew() {
        let id = sensorId
        account.run("Checking the new sensor…", {
            switch OttaiAccountService.prepareNewGlobalSensor(sensorId: id) {
            case .prepared: return "New sensor checked. Connect to this physical sensor, then select Start sensor. Activation has not been sent."
            case .anotherSensorLinked:
                return "Ottai Global reports another sensor still linked to this account (AppUser_AlreadyBinding). Review it with Unlink previous cloud sensor. No activation or unlink has occurred."
            case let .failed(text): return text
            }
        }, then: { [weak self] in self?.controller.reloadDriver() })
    }

    /// Always re-reads the current Global binding before offering the unlink.
    func reviewLinkedSensor() {
        guard account.busy == nil else { return }
        let newId = OttaiAccountService.canonicalSensorId(sensorId)
        account.run("Checking currently linked sensor…", { () -> String? in
            switch OttaiAccountService.currentGlobalBinding() {
            case let .failed(text): return text
            case .unbound: return "Ottai Global reports no sensor linked to this account. Try Check new Global sensor again."
            case let .bound(previous, token):
                if previous == newId {
                    return "The account currently links this sensor (\(previous)). It will not be unlinked. Do not restart an active sensor."
                }
                Task { @MainActor [weak self] in
                    self?.unlinkCandidate = (previous, token)
                    self?.confirmUnlink = true
                }
                return nil
            }
        })
    }

    func unlinkPrevious() {
        guard let candidate = unlinkCandidate else { return }
        let newId = OttaiAccountService.canonicalSensorId(sensorId)
        unlinkCandidate = nil
        account.run("Unlinking previous cloud sensor…", {
            OttaiAccountService.releasePreviousGlobalBinding(previousId: candidate.previous, newId: newId, token: candidate.token)
        })
    }

    var activationMessage: String {
        let id = sensorId
        let warmup = Int(capabilities.warmup / 60)
        return "Start sensor \(id)?\n\nCheck this is the new sensor and put it on before continuing. Activation starts its lifetime and cannot be undone. As in xDrip+, Trio++ requests up to 30 days total and requires a matching lifetime read-back; a rejected request may use a shorter supported duration. Warm-up is at least \(warmup) minutes. Trio++ accepts readings only within the manufacturer lifetime. Starting from Trio++ has not been run on hardware; the result is shown only after the sensor reports its new session."
    }
}

struct TrioPlusSettingsView: View {
    @ObservedObject var model: TrioPlusSettingsModel
    @ObservedObject var account: TrioPlusOttaiAccount

    init(model: TrioPlusSettingsModel) {
        _model = ObservedObject(wrappedValue: model)
        _account = ObservedObject(wrappedValue: model.account)
    }

    var body: some View {
        let state = model.state
        let lifecycle = model.controller.lifecycle()
        return List {
            Section(header: Text("Sensor"), footer: Text(TrioPlusText.experimentalFooter)) {
                row("Model", state.session.model.displayName)
                row("Sensor ID", state.identity.primary)
                row("Status", TrioPlusText.describe(lifecycle))
                if let start = state.session.sensorStart {
                    row("Started", start.formatted(date: .abbreviated, time: .shortened) + (state.session.sensorStartConfirmed ? "" : " (not confirmed)"))
                }
                if let end = state.session.warmupEndsAt, case .warmup = lifecycle { row("Warm-up ends", end.formatted(date: .omitted, time: .shortened)) }
                if let battery = state.batteryPercent { row("Battery", "\(battery)%") }
                if let firmware = state.session.firmware { row("Firmware", firmware) }
                if model.isOttai, let status = model.controller.ottaiCommandStatus, status >= 0 {
                    row("Sensor state", "\(status == 3 ? "active" : status >= 4 ? "ended" : "not activated yet") (command \(status))")
                }
            }
            if let step = model.ottaiStep { ottaiSetupSection(step) }
            lifetimeSection(state)
            Section(header: Text("Readings")) {
                if let latest = state.latest {
                    row("Last reading", "\(latest.mgdl) mg/dL, \(latest.date.formatted(date: .omitted, time: .shortened))")
                } else {
                    row("Last reading", "None yet")
                }
                row("Connection", state.connection.rawValue + (model.manager.inSignalLoss ? ", signal loss" : ""))
                row("Accepted", "\(state.counters.accepted)")
                row("Withheld", state.counters.rejected.isEmpty ? "0" : state.counters.rejected.map { "\($0.key) \($0.value)" }.sorted().joined(separator: ", "))
                row("Gaps", "\(state.counters.gaps)")
                row("Automatic delivery", "Blocked for this source until verified")
            }
            Section(header: Text("Session")) {
                if let command = state.session.lastCommand {
                    row("Last command", "\(command.kind.rawValue): \(TrioPlusText.describe(command.phase))")
                    if let detail = command.detail { Text(detail).font(.footnote) }
                }
                if let status = model.controller.driverStatus { Text(status).font(.footnote) }
                if state.userDisconnected {
                    Button("Connect") { model.controller.connect() }
                } else {
                    Button("Disconnect (Bluetooth only)") { model.controller.disconnect() }
                }
                if state.session.model == .sibionicsGS1CN {
                    Toggle("Allow first connection to start an unused sensor", isOn: Binding(
                        get: { state.gs1StartAuthorized }, set: { model.controller.authorizeGS1Start($0) }
                    ))
                }
                if state.session.model == .aidex {
                    Button("Unpair Sensor…", role: .destructive) { model.confirmUnpair = true }
                        .disabled(state.connection != .connected)
                    Text("Remove the sensor's bond and stored keys (xDrip+ Unpair Sensor). xDrip+ Reset Sensor is not offered: it starts a new session with a new factory lifetime.")
                        .font(.caption2).foregroundColor(.secondary)
                }
                Button("Forget Bluetooth device") { model.controller.forgetBluetoothIdentifier() }
            }
            if model.isOttai {
                TrioPlusOttaiAccountSection(account: account, footer: TrioPlusText.ottaiSettingsAccountFooter)
                if account.region == .global {
                    Section(footer: Text("Review the sensor currently linked to Ottai Global. Unlink only after it is no longer in use.")) {
                        Button("Unlink previous cloud sensor…") { model.reviewLinkedSensor() }
                            .disabled(!account.signedIn || account.busy != nil)
                    }
                }
            }
            if let message = account.message { Section { Text(message).font(.footnote) } }
            Section(header: Text("Supported functions")) {
                capability("Readings", model.capabilities.reading)
                capability("History backfill", model.capabilities.history)
                capability("Start new sensor", model.capabilities.activation)
                capability("NFC wake", model.capabilities.nfcWake)
                capability("Lifetime request", model.capabilities.lifetimeExtension)
                capability("Calibration", model.capabilities.calibration)
            }
            Section(header: Text("Diagnostics (on this phone only)")) {
                ForEach(Array(model.controller.diagnostics.suffix(60).reversed().enumerated()), id: \.offset) { _, line in
                    VStack(alignment: .leading) {
                        Text(line.date.formatted(date: .omitted, time: .standard)).font(.caption2).foregroundColor(.secondary)
                        Text(line.text).font(.caption)
                    }
                }
            }
            Section {
                Button("Delete CGM", role: .destructive) { model.confirmDelete = true }
            }
        }
        .id(model.refresh)
        .navigationTitle(type(of: model.manager).title)
        .toolbar { Button("Done") { model.onDone?() } }
        .alert("Activate sensor", isPresented: $model.confirmActivation) {
            Button("Activate", role: .destructive) { _ = model.controller.requestActivation() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(model.activationMessage) }
        .alert(lifetimeAlertTitle, isPresented: $model.confirmLifetime) {
            Button(model.controller.lifetimeAction()?.action == .readResult ? "Read result" : "Request and verify") {
                _ = model.controller.requestLifetimeExtension()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(model.controller.lifetimeAction()?.action == .readResult ? TrioPlusText.lifetimeReadResultMessage : TrioPlusText.lifetimeRequestMessage)
        }
        .alert("Prepare new sensor?", isPresented: $model.confirmPrepare) {
            Button("Prepare sensor") { model.prepareNew() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check new sensor \(model.sensorId) with your Global account? Use this for a new unused sensor. This check does not activate it or release another sensor. You will connect to the sensor and confirm activation separately.")
        }
        .alert("Unlink previous sensor?", isPresented: $model.confirmUnlink) {
            Button("Unlink \(model.unlinkCandidate?.previous ?? "")", role: .destructive) { model.unlinkPrevious() }
            Button("Cancel", role: .cancel) {}
        } message: {
            let previous = model.unlinkCandidate?.previous ?? ""
            Text("Ottai Global currently links \(previous). New sensor: \(model.sensorId).\n\nUnlink ONLY if \(previous) is no longer in use. The server may permanently mark it ended, prevent future pairing, and stop its cloud sharing. This action is not reversible here. Trio++ will not send a Bluetooth stop command, delete saved keys, or activate \(model.sensorId).")
        }
        .alert("Unpair Sensor", isPresented: $model.confirmUnpair) {
            Button("Unpair", role: .destructive) { _ = model.controller.unpairAidex() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will remove the sensor's bond and clear stored keys. The sensor will need pairing again to reconnect. Continue?")
        }
        .alert("Delete this CGM?", isPresented: $model.confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { await model.manager.delete(); await MainActor.run { model.onDone?() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Bluetooth is released. The sensor itself is not changed.") }
    }

    private var lifetimeAlertTitle: String {
        model.controller.lifetimeAction()?.action == .readResult ? "Read lifetime request result" : "Request 30 days total"
    }

    private func ottaiSetupSection(_ step: OttaiAccountService.SetupStep) -> some View {
        Section(header: Text("Sensor setup"), footer: Text(step.detail)) {
            let actionable: Bool = {
                switch step.kind {
                case .starting, .warmup, .active, .ended, .enterID: return false
                default: return true
                }
            }()
            if actionable {
                Button(step.title) { model.performOttaiStep() }.disabled(account.busy != nil)
            } else {
                row("Next step", step.title)
            }
            if model.offersRestoreNextToPrepare {
                Button("Restore already activated sensor") { model.fetchKeys() }.disabled(account.busy != nil)
                Text("Read existing sensor keys from your account. Not for a new, unused M8.").font(.caption2).foregroundColor(.secondary)
            }
        }
    }

    private func lifetimeSection(_ state: SourceState) -> some View {
        Section(header: Text("Sensor lifetime"), footer: Text(TrioPlusText.lifetimeFooter)) {
            ForEach(LifetimePresentation.make(session: state.session, lifetime: state.lifetime, now: Date()).rows, id: \.id) { line in
                if ["extension", "simulation", "parameter", "request", "effect", "history"].contains(line.id) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(line.title)
                        Text(line.value).font(.caption).foregroundColor(line.id == "simulation" ? .orange : .secondary)
                    }
                } else {
                    row(line.title, line.value)
                }
            }
            if let action = model.controller.lifetimeAction() {
                Button(action.action == .readResult ? "Read lifetime request result" : "Request 30 days total") { model.confirmLifetime = true }
                    .disabled(action.disabledReason != nil)
                if let reason = action.disabledReason { Text(reason).font(.caption2).foregroundColor(.secondary) }
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundColor(.secondary).multilineTextAlignment(.trailing) }
    }

    private func capability(_ title: String, _ status: CapabilityStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack { Text(title); Spacer(); Text(TrioPlusText.describe(status)).foregroundColor(status.isOffered ? .primary : .secondary) }
            Text(status.note).font(.caption2).foregroundColor(.secondary)
        }
    }
}

enum TrioPlusText {
    static let experimentalFooter = "Experimental Trio++ source imported from xDrip+. Readings are shown and stored, but Trio does not enact automatic temp basals or SMBs while this source is active, or for 60 minutes after its last reading."
    static let ottaiAccountFooter = "Ottai sensors need per-sensor Bluetooth keys from your manufacturer account. Trio++ does not store your password and does not upload glucose to the manufacturer."
    static let ottaiSettingsAccountFooter = "Signing out keeps this sensor's Bluetooth keys. Keep the official Ottai app closed; another sign-in may end this session. Trio++ does not upload glucose to the manufacturer."
    static let gs1StartFooter = "GS1 CN has no separate start command: the first history request after connecting may start an unused sensor. Glucose is calculated on the phone by the GS1Native library; without it this source shows no glucose."
    static let lifetimeFooter = "Trio++ accepts glucose only within the manufacturer lifetime, also after the sensor confirms a longer lifetime parameter. A request, the Bluetooth answer, the parameter read back from the sensor and data after the original end are shown separately; only observed data shows an actual extension."
    static let lifetimeRequestMessage = "Request a total lifetime of 30 days from this sensor's original activation. This does not add 30 more days. Trio++ reads the parameter back and checks that the sensor remains active. Actual measurement beyond the original expiry is unverified, and Trio++ still passes readings to Trio only within the manufacturer lifetime. No activation or clock reset is sent."
    static let lifetimeReadResultMessage = "Read the previous lifetime request result without sending another write."

    static func describe(_ lifecycle: SensorLifecycle) -> String {
        switch lifecycle {
        case .unknown: return "Waiting for sensor"
        case .needsActivation: return "Not started"
        case let .activationPending(phase): return "Start \(describe(phase))"
        case let .warmup(progress, _): return "Warm-up \(Int(progress * 100))%"
        case let .active(progress, expires):
            let left = max(0, expires.timeIntervalSinceNow)
            return "Active, \(Int(left / 86400)) d \(Int(left.truncatingRemainder(dividingBy: 86400) / 3600)) h left (\(Int(progress * 100))%)"
        case .expired: return "Expired"
        case .ended: return "Ended"
        }
    }

    static func describe(_ phase: SensorCommandPhase) -> String {
        switch phase {
        case .requested: return "requested, not confirmed"
        case .acknowledged: return "sent, not confirmed"
        case .confirmed: return "confirmed by sensor"
        case .failed: return "failed"
        case .uncertain: return "unknown after restart"
        }
    }

    static func describe(_ status: CapabilityStatus) -> String {
        switch status {
        case .hardwareVerified: return "Verified on hardware"
        case .unverified: return "Not verified"
        case .notSupported: return "Not supported"
        case .withheld: return "Not offered"
        }
    }
}
