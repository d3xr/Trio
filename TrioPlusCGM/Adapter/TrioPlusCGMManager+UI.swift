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
final class TrioPlusCGMNavigationController: UINavigationController, CGMManagerOnboarding, @preconcurrency CompletionNotifying {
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

    @Published var region: OttaiRegion {
        didSet {
            if oldValue != region { clearTransientState(); login = "" }
            refresh()
        }
    }
    private var accountEpoch = UUID()
    private func clearTransientState() {
        accountEpoch = UUID()
        sensors = []
        unlinkCandidate = nil
        confirmUnlink = false
        smsRequestId = nil
        smsCode = ""
        password = ""
        message = nil
    }
    @Published var login = ""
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
        if OttaiAccountService.region == region { login = OttaiAccountService.accountLogin }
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

    @Published var confirmUnlink = false
    @Published var unlinkCandidate: (previous: String, newId: String, token: OttaiAccountService.AccountToken)?

    /// Always re-reads the current Global binding before offering the unlink.
    func reviewLinkedSensor(for sensorId: String) {
        guard busy == nil, region == .global else { return }
        let newId = OttaiAccountService.canonicalSensorId(sensorId)
        guard XDripDriverBridge.validate(SensorIdentity(primary: newId), for: .ottaiGlobal) == nil else {
            message = "Enter the new sensor ID first."
            return
        }
        run("Checking currently linked sensor…", { [weak self] () -> String? in
            switch OttaiAccountService.currentGlobalBinding() {
            case let .failed(text): return text
            case .unbound: return "Ottai Global reports no sensor linked to this account. Try Check new Global sensor again."
            case let .bound(previous, token):
                if previous == newId {
                    return "The account currently links this sensor (\(previous)). It will not be unlinked. Do not restart an active sensor."
                }
                Task { @MainActor [weak self] in
                    self?.unlinkCandidate = (previous, newId, token)
                    self?.confirmUnlink = true
                }
                return nil
            }
        })
    }

    func unlinkPrevious(for sensorId: String) {
        guard let candidate = unlinkCandidate else { return }
        let newId = OttaiAccountService.canonicalSensorId(sensorId)
        unlinkCandidate = nil
        guard candidate.newId == newId, region == .global else {
            message = "The selected sensor changed. Check the linked sensor again."
            return
        }
        run("Unlinking previous cloud sensor…", {
            OttaiAccountService.releasePreviousGlobalBinding(previousId: candidate.previous, newId: newId, token: candidate.token)
        })
    }

    func signIn() {
        let (login, password, code, region, request) = (self.login, self.password, smsCode, self.region, smsRequestId)
        clearTransientState()
        run("Signing in…", {
            switch region {
            case .global:
                return OttaiAccountService.signInGlobal(account: login, password: password)
                    ? "Signed in" : Self.failure(OttaiAccountService.lastOperationError, "Check your e-mail, password and region.")
            case .syai:
                return OttaiAccountService.signInSyai(account: login, password: password)
                    ? "Signed in to Syai" : Self.failure(OttaiAccountService.lastOperationError, "Check your Syai account.")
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
        clearTransientState()
        run("Signing out…", { OttaiAccountService.signOut(); return "Signed out. Saved Bluetooth keys are kept." })
    }

    /// xDrip+ "Choose sensor from account" (read-only).
    func loadSensors() {
        let epoch = accountEpoch
        sensors = []
        run("Loading sensors…", {
            switch OttaiAccountService.accountSensors() {
            case let .success(list):
                Task { @MainActor in if self.accountEpoch == epoch && self.signedIn { self.sensors = list } }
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
        Section(header: Text("Manufacturer account"), footer: Text(account.region == .syai ? TrioPlusText.syaiFooter : footer)) {
            if account.region == .china {
                Text("Ottai China")
            } else {
                Picker("Service", selection: $account.region) {
                    Text("Ottai Global").tag(OttaiRegion.global)
                    Text("Syai").tag(OttaiRegion.syai)
                }
                .disabled(account.busy != nil || account.signedIn)
            }
            if account.signedIn {
                HStack { Text("Account"); Spacer(); Text(account.login.isEmpty ? "Signed in" : account.login).foregroundColor(.secondary) }
                Button("Sign out") { account.signOut() }.disabled(account.busy != nil)
            } else {
                TextField(account.region != .china ? "E-mail" : "Phone (China +86)", text: $account.login)
                    .textContentType(.username).autocorrectionDisabled().textInputAutocapitalization(.never)
                    .keyboardType(account.region != .china ? .emailAddress : .phonePad)
                if account.region != .china {
                    SecureField("Password", text: $account.password).textContentType(.password)
                } else {
                    Button("Request SMS code") { account.requestSMS() }.disabled(account.busy != nil || account.login.isEmpty)
                    TextField("SMS code", text: $account.smsCode).keyboardType(.numberPad)
                }
                Button("Sign in") { account.signIn() }
                    .disabled(account.busy != nil || account.login.isEmpty || (account.region != .china && account.password.isEmpty))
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
    @Published var primary = "" {
        didSet {
            guard primary != oldValue else { return }
            if model == .sibionicsGS1CN {
                finder.stop()
                gs1Candidates = []
                gs1Selected = nil
                gs1Detected = nil
                secondary = ""
                gs1StartAuthorized = false
                busy = false
            }
            aidexSelected = nil
            refreshKeys()
        }
    }
    @Published var secondary = "" { didSet { if oldValue != secondary { gs1StartAuthorized = false } } }
    @Published var gs1Detected: String?
    @Published var aidexCandidates: [AidexDiscovery.Candidate] = []
    @Published var aidexSelected: UUID?
    private let aidexFinder = AidexDiscovery()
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
        let entered = primary.trimmingCharacters(in: .whitespacesAndNewlines)
        let id: String
        switch model.family {
        case .ottai: id = OttaiAccountService.canonicalSensorId(entered)
        case .aidex: id = AidexDiscovery.normalizedSerial(entered) ?? entered
        case .sibionics: id = entered.uppercased()
        }
        return SensorIdentity(primary: id,
                       secondary: secondary.isEmpty ? nil : secondary.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    func refreshKeys() { readyForBluetooth = model.family == .ottai && OttaiAccountService.isReadyForBluetooth(sensorId: identity.primary) }

    var validationError: String? {
        if case let .invalidIdentity(text)? = XDripDriverBridge.validate(identity, for: model) { return text }
        if model == .sibionicsGS1CN, gs1Selected == nil { return "Select the GS1 sensor found nearby" }
        if model == .sibionicsGS1CN, let gs1Detected, (try? GS1MAC(secondary))?.string != gs1Detected {
            return "The MAC read from this sensor differs from the entered MAC. Verify the selected sensor."
        }
        if model == .sibionicsGS1CN, !gs1StartAuthorized { return "Confirm the GS1 start notice" }
        if model.family == .ottai, !readyForBluetooth {
            return model == .ottaiGlobal && account.region == .global
                ? "Sign in, then restore this sensor's Bluetooth keys or check it as a new Global sensor"
                : "Sign in and download this sensor's Bluetooth keys"
        }
        return nil
    }

    /// xDrip+ "Restore existing sensor": read-only key download for a sensor already in the account.
    func fetchKeys() {
        let id = identity.primary
        account.run("Reading sensor keys…", { OttaiAccountService.fetchSensorMaterials(sensorId: id) })
    }

    /// xDrip+ "Check new Global sensor": no activation, no unlink.
    func prepareNew() {
        let id = identity.primary
        account.run("Checking the new sensor…", {
            switch OttaiAccountService.prepareNewGlobalSensor(sensorId: id) {
            case .prepared: return "New sensor checked. After adding it, connect and use Start sensor. Activation has not been sent."
            case .anotherSensorLinked:
                return "Ottai Global reports another sensor still linked to this account (AppUser_AlreadyBinding). Use Unlink previous cloud sensor here to review the currently linked ID. Nothing was activated or unlinked."
            case let .failed(text): return text
            }
        })
    }

    func choose(_ sensor: OttaiAccountService.AccountSensor) { primary = sensor.sensorId }

    func scanAidex() {
        guard !busy else { return }
        busy = true
        aidexCandidates = []
        aidexFinder.scan { [weak self] found, error in
            guard let self else { return }
            self.busy = false
            self.aidexCandidates = found
            self.message = error ?? (found.isEmpty ? "No AiDex transmitter found nearby" : nil)
        }
    }

    func stopScanning() {
        finder.stop()
        aidexFinder.stop()
    }

    func scanGS1() {
        guard !busy else { return }
        gs1Selected = nil
        gs1Detected = nil
        gs1StartAuthorized = false
        busy = true
        gs1Candidates = []
        finder.scan(code: primary) { [weak self, primary] found, error in
            guard let self, self.primary == primary else { return }
            self.busy = false
            self.gs1Candidates = found
            self.message = error ?? (found.isEmpty ? "No matching GS1 sensor nearby" : nil)
        }
    }

    func selectGS1(_ id: UUID) {
        guard !busy else { return }
        if gs1Selected != id { secondary = "" }
        busy = true
        gs1Selected = id
        gs1Detected = nil
        gs1StartAuthorized = false
        finder.readMAC(of: id) { [weak self, primary] mac in
            Task { @MainActor in
                guard let self, self.primary == primary, self.gs1Selected == id else { return }
                self.busy = false
                self.gs1Detected = mac
                if let mac, self.secondary.isEmpty { self.secondary = mac }
            }
        }
    }

    func finish() {
        guard !busy, validationError == nil else { return }
        stopScanning()
        let manager = managerType.init(model: model, identity: identity, gs1StartAuthorized: gs1StartAuthorized)
        if let id = gs1Selected ?? aidexSelected { manager.controller.selectBluetoothIdentifier(id) }
        if let error = manager.controller.connect() {
            message = String(describing: error)
            return
        }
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
                }.disabled(account.busy != nil)
            }
            switch model.model.family {
            case .ottai: ottaiSections
            case .sibionics: gs1Section
            case .aidex:
                Section(header: Text("AiDex"), footer: Text("Serial number printed on the transmitter.")) {
                    TextField("Serial number", text: $model.primary).autocorrectionDisabled().textInputAutocapitalization(.characters)
                    Button("Find sensor nearby") { model.scanAidex() }.disabled(model.busy)
                    ForEach(model.aidexCandidates, id: \.id) { candidate in
                        Button {
                            model.primary = candidate.serial
                            model.aidexSelected = candidate.id
                        } label: {
                            HStack {
                                Text(candidate.name)
                                Spacer()
                                Text("\(candidate.rssi) dBm").foregroundColor(.secondary)
                                if model.aidexSelected == candidate.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                }
            }
            Section(footer: Text(model.validationError ?? "")) {
                Button("Add sensor") { model.finish() }.disabled(model.validationError != nil || model.busy || account.busy != nil)
                Button("Cancel", role: .cancel) { model.onCancel?() }
            }
            if let message = model.message ?? account.message { Section { Text(message).font(.footnote) } }
        }
        .onDisappear { model.stopScanning() }
        .navigationTitle(model.managerType.title)
        .overlay { if model.busy { ProgressView() } }
        .alert("Unlink previous sensor?", isPresented: $account.confirmUnlink) {
            Button("Unlink \(account.unlinkCandidate?.previous ?? "")", role: .destructive) {
                account.unlinkPrevious(for: model.identity.primary)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Linked sensor \(account.unlinkCandidate?.previous ?? ""). New sensor \(model.identity.primary). Only unlink a sensor no longer in use. This can permanently end it and stop sharing. The new sensor will not be activated.")
        }
        .alert("Check new sensor?", isPresented: $model.confirmPrepare) {
            Button("Check sensor") { model.prepareNew() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check new sensor \(model.identity.primary) with your Global account? Use this for a new unused sensor. This check does not activate it or release another sensor. You will connect to the sensor and confirm activation separately.")
        }
    }

    @ViewBuilder private var ottaiSections: some View {
        TrioPlusOttaiAccountSection(account: account)
        Section(header: Text("Sensor"), footer: Text("Enter the 12-character ID or paste the QR code text from the box.")) {
            TextField("Sensor ID", text: $model.primary).autocorrectionDisabled().textInputAutocapitalization(.characters)
            if model.model == .ottaiCN { Text(TrioPlusText.nfcNotice).font(.footnote) }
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
            if model.model == .ottaiGlobal && account.region == .global {
                Button("Unlink previous cloud sensor…") { account.reviewLinkedSensor(for: model.identity.primary) }
                    .disabled(!account.signedIn || account.busy != nil || model.readyForBluetooth)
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
    @Published var confirmReset = false
    @Published var confirmResumeReset = false
    @Published var confirmGS1Extension = false
    @Published var confirmChange = false
    @Published var replacement = ""
    @Published var commandError: String?
    @Published var confirmUnpair = false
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

    func changeSensor() {
        guard account.busy == nil, controller.changeOttaiSensor(replacement) else {
            commandError = "Enter a different 12-character Ottai sensor ID or paste its QR code."
            return
        }
        account.unlinkCandidate = nil
        commandError = nil
        replacement = ""
        account.message = nil
    }

    func setExtended(_ enabled: Bool) {
        commandError = controller.setGS1ExtendedReading(enabled) ? nil : "Check the selected GS1 sensor and its session."
        refresh += 1
    }

    func setUpload(_ enabled: Bool) {
        OttaiAccountService.cloudUploadEnabled = enabled
        refresh += 1
    }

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

    var activationMessage: String {
        let id = sensorId
        let warmup = Int(capabilities.warmup / 60)
        return "Start sensor \(id)?\n\nCheck this is the new sensor and put it on before continuing. Activation starts its lifetime and cannot be undone. As in xDrip+, Trio++ requests up to 30 days total and requires a matching lifetime read-back; a rejected request may use a shorter supported duration. Warm-up is at least \(warmup) minutes. A longer parameter does not guarantee operation beyond the rated lifetime. Starting from Trio++ has not been run on hardware; the result is shown only after the sensor reports its new session."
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
        return List {
            sensorSection(state)
            if let error = model.commandError { Text(error).foregroundColor(.red) }
            if let step = model.ottaiStep { ottaiSetupSection(step) }
            if state.session.model == .sibionicsGS1CN { gs1Session(state) }
            if state.session.model == .aidex { aidexSession(state) }
            lifetimeSection(state)
            readingsSection(state)
            commandsSection(state)
            accountSections(state)
            detailsSections(state)
        }
        .onDisappear { model.stopUpdates() }
        .navigationTitle(type(of: model.manager).title)
        .toolbar { Button("Done") { model.onDone?() } }
        .modifier(OttaiAlerts(model: model, account: account))
        .alert("Extend sensor session (testing)", isPresented: $model.confirmGS1Extension) {
            Button("Extend", role: .destructive) { model.setExtended(true) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Accuracy after 14 days is unverified. Fresh calculated readings will reach the graph, alerts and automatic delivery if enabled. Use only on an isolated test bench. Turning this off stops new extended readings and keeps saved history.")
        }
        .alert("Reset Sensor", isPresented: $model.confirmReset) {
            Button("Reset", role: .destructive) {
                model.commandError = model.controller.resetAidex() ? nil : "Reset could not be sent. Check the sensor connection."
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Clear the sensor storage and request a new session? This cannot be undone. Trio will wait for a new start and a two-hour warm-up. Saved Trio readings are kept.")
        }
        .alert("Unpair Sensor", isPresented: $model.confirmUnpair) {
            Button("Unpair", role: .destructive) {
                model.commandError = model.controller.unpairAidex() ? nil : "Unpair could not be sent. Check the sensor connection."
            }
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

    @ViewBuilder private func sensorSection(_ state: SourceState) -> some View {
        let lifecycle = model.controller.lifecycle()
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
    }

    @ViewBuilder private func readingsSection(_ state: SourceState) -> some View {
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
        }
    }

    @ViewBuilder private func commandsSection(_ state: SourceState) -> some View {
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
            if state.session.model != .sibionicsGS1CN {
                Button("Forget Bluetooth device") { model.controller.forgetBluetoothIdentifier() }
            }
        }
    }

    @ViewBuilder private func accountSections(_ state: SourceState) -> some View {
        if model.isOttai {
            ottaiCloud
            TrioPlusOttaiAccountSection(account: account, footer: TrioPlusText.ottaiSettingsAccountFooter)
            if account.region == .global {
                Section(footer: Text("Review the sensor currently linked to Ottai Global. Unlink only after it is no longer in use.")) {
                    Button("Unlink previous cloud sensor…") { account.reviewLinkedSensor(for: model.sensorId) }
                        .disabled(!account.signedIn || account.busy != nil)
                }
            }
        }
        if let message = account.message { Section { Text(message).font(.footnote) } }
    }

    @ViewBuilder private func detailsSections(_ state: SourceState) -> some View {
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

    private var ottaiCloud: some View {
        Section(header: Text("Syai cloud"), footer: Text("Requires a separate Syai account linked to this sensor. When enabled, readings and sensor information are sent to Syai. Sign out before switching services.")) {
            Toggle("Upload readings to Syai cloud", isOn: Binding(
                get: { OttaiAccountService.cloudUploadEnabled }, set: model.setUpload
            ))
            .disabled(!OttaiAccountService.cloudUploadEnabled && (account.region != .syai || !account.signedIn || account.busy != nil))
            row("Last upload", OttaiAccountService.cloudUploadStatus)
        }
    }

    private func gs1Session(_ state: SourceState) -> some View {
        Section(header: Text("GS1 CN")) {
            if let detected = model.controller.readOnlyDetectedMAC {
                let matches = (try? GS1MAC(state.identity.secondary ?? "")) == detected
                row("MAC read from sensor", detected.string + (matches ? " ✓" : ""))
                if !matches { Text("MAC mismatch. Check the selected sensor.").foregroundColor(.red) }
            } else {
                row("MAC read from sensor", "Waiting for Device Information")
            }
            Toggle("Extend sensor session (testing)", isOn: Binding(
                get: { model.controller.gs1ExtendedReadingEnabled },
                set: { enabled in
                    if enabled { model.confirmGS1Extension = true } else { model.setExtended(false) }
                }
            )).disabled(state.gs1Checkpoint == nil)
        }
    }

    private func aidexSession(_ state: SourceState) -> some View {
        Section(header: Text("AiDex transmitter")) {
            if let name = state.modelName { row("Transmitter model", name) }
            if let mv = state.batteryMillivolts { row("Voltage", String(format: "%.2f V", Double(mv) / 1000)) }
            if let age = state.sensorAgeHours { row("Sensor age", "\(age) h") }
            if let remaining = state.sensorRemainingHours { row("Remaining", "\(remaining) h") }
            if state.aidexResetRequestedAt != nil {
                Text("Waiting for a new sensor start").font(.footnote)
                if model.controller.canResumeAidexReset {
                    Button("Resume interrupted reset…") { model.confirmResumeReset = true }
                        .alert("Request a new session?", isPresented: $model.confirmResumeReset) {
                            Button("Request start", role: .destructive) {
                                model.commandError = model.controller.resumeAidexReset() ? nil : "The sensor state changed. Check its current start and connection."
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("The sensor has not reported a new start. This sends only the start command. Sensor storage will not be cleared again.")
                        }
                }
            }
            Button("Reset Sensor…", role: .destructive) { model.confirmReset = true }
                .disabled(state.connection != .connected || state.aidexResetRequestedAt != nil)
            Button("Unpair Sensor…", role: .destructive) { model.confirmUnpair = true }
                .disabled(state.connection != .connected)
        }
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
                Button(step.title) { model.performOttaiStep() }
                    .disabled(account.busy != nil || (step.kind == .activate && model.state.connection != .connected))
            } else {
                row("Next step", step.title)
            }
            if model.state.session.model == .ottaiCN { Text(TrioPlusText.nfcNotice).font(.footnote) }
            Button("Change sensor") { model.confirmChange = true }.disabled(account.busy != nil)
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
    static let experimentalFooter = "Experimental source for isolated bench testing. Accepted readings can affect automated insulin delivery. Accuracy has not been validated in Trio++."
    static let nfcNotice = "NFC wake requires a separate NFC-enabled signing profile. This build cannot wake a sleeping Ottai CN sensor."
    static let syaiFooter = "Syai saves your password in the iOS Keychain for session renewal until you sign out. Upload is a separate choice and is off by default."
    static let ottaiAccountFooter = "Ottai requires per-sensor Bluetooth keys. Your password is not stored. Syai upload is optional and off by default."
    static let ottaiSettingsAccountFooter = "Signing out keeps this sensor's Bluetooth keys. Another sign-in in the official app may end this session."
    static let gs1StartFooter = "GS1 CN has no separate start command: the first history request after connecting may start an unused sensor. Glucose is calculated on the phone by the GS1Native library; without it this source shows no glucose."
    static let lifetimeFooter = "A Bluetooth acknowledgement only confirms the write. A verified parameter sets the session limit. Continued operation requires valid readings after the original end."
    static let lifetimeRequestMessage = "Request 30 days total from the original start. Trio++ reads back the parameter and checks the sensor status. Accuracy beyond the rated lifetime is unverified. Extended readings can affect automatic insulin delivery."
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

private struct OttaiAlerts: ViewModifier {
    @ObservedObject var model: TrioPlusSettingsModel
    @ObservedObject var account: TrioPlusOttaiAccount
    func body(content: Content) -> some View {
        content
        .alert("Activate sensor", isPresented: $model.confirmActivation) {
            Button("Activate", role: .destructive) {
                model.commandError = model.controller.requestActivation() ? nil : "Activation was not requested. Verify the connection, account and sensor status."
            }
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
        .alert("Unlink previous sensor?", isPresented: $account.confirmUnlink) {
            Button("Unlink \(account.unlinkCandidate?.previous ?? "")", role: .destructive) { account.unlinkPrevious(for: model.sensorId) }
            Button("Cancel", role: .cancel) {}
        } message: {
            let previous = account.unlinkCandidate?.previous ?? ""
            Text("Ottai Global currently links \(previous). New sensor: \(model.sensorId).\n\nUnlink ONLY if \(previous) is no longer in use. The server may permanently mark it ended, prevent future pairing, and stop its cloud sharing. This action is not reversible here. Trio++ will not send a Bluetooth stop command, delete saved keys, or activate \(model.sensorId).")
        }
        .alert("Change sensor", isPresented: $model.confirmChange) {
            TextField("Sensor ID or QR text", text: $model.replacement)
                .autocorrectionDisabled().textInputAutocapitalization(.characters)
            Button("Change sensor") { model.changeSensor() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Disconnect this sensor and connect to the new ID. Your cloud account and glucose history will be kept. Activation is separate.")
        }
    }
    private var lifetimeAlertTitle: String {
        model.controller.lifetimeAction()?.action == .readResult ? "Read lifetime request result" : "Request 30 days total"
    }
}
