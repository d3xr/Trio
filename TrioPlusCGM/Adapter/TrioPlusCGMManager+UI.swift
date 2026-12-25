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
        if controller.state.userDisconnected { return TrioPlusHighlight("Disconnected", "antenna.radiowaves.left.and.right.slash", .warning) }
        switch controller.lifecycle() {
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
        switch controller.lifecycle() {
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

// MARK: - setup

@MainActor
final class TrioPlusSetupModel: ObservableObject {
    let managerType: TrioPlusCGMManager.Type
    var models: [TrioPlusSensorModel] { TrioPlusSensorModel.allCases.filter { $0.family == managerType.family } }
    @Published var model: TrioPlusSensorModel
    @Published var primary = ""
    @Published var secondary = ""
    @Published var gs1StartAuthorized = false
    @Published var gs1Candidates: [GS1SensorFinder.Candidate] = []
    @Published var gs1Selected: UUID?
    @Published var busy = false
    @Published var message: String?
    // Ottai account (never persisted by Trio++).
    @Published var region: OttaiRegion = .global
    @Published var login = ""
    @Published var password = ""
    @Published var smsCode = ""
    @Published var smsRequestId: String?
    @Published var signedIn = OttaiAccountService.isSignedIn
    @Published var hasKeys = false
    private let finder = GS1SensorFinder()
    var onFinish: ((TrioPlusCGMManager) -> Void)?
    var onCancel: (() -> Void)?

    init(managerType: TrioPlusCGMManager.Type) {
        self.managerType = managerType
        model = managerType.defaultModel
    }

    var identity: SensorIdentity {
        SensorIdentity(primary: primary.trimmingCharacters(in: .whitespacesAndNewlines),
                       secondary: secondary.isEmpty ? nil : secondary.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var validationError: String? {
        if case let .invalidIdentity(text)? = XDripDriverBridge.validate(identity, for: model) { return text }
        if model == .sibionicsGS1CN, gs1Selected == nil { return "Select the GS1 sensor found nearby" }
        if model == .sibionicsGS1CN, !gs1StartAuthorized { return "Confirm the GS1 start notice" }
        if model.family == .ottai, !hasKeys { return "Sign in and download this sensor's Bluetooth keys" }
        return nil
    }

    private func background(_ work: @escaping () -> String?) {
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let text = work()
            Task { @MainActor in
                self.busy = false
                self.message = text
                self.signedIn = OttaiAccountService.isSignedIn
                self.hasKeys = OttaiAccountService.hasSensorMaterials(sensorId: self.primary)
            }
        }
    }

    func signIn() {
        let (login, password, code, region, request) = (self.login, self.password, smsCode, self.region, smsRequestId)
        self.password = ""
        background {
            switch region {
            case .global: return OttaiAccountService.signInGlobal(account: login, password: password) ? "Signed in" : OttaiAccountService.lastError
            case .china:
                guard let request else { return "Request the SMS code first" }
                return OttaiAccountService.signInChina(phone: login, code: code, requestId: request) ? "Signed in" : OttaiAccountService.lastError
            }
        }
    }

    func requestSMS() {
        let phone = login
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let id = OttaiAccountService.requestChinaSMS(phone: phone)
            Task { @MainActor in self.busy = false; self.smsRequestId = id; self.message = id == nil ? OttaiAccountService.lastError : "SMS sent" }
        }
    }

    func fetchKeys() {
        let id = primary
        background { OttaiAccountService.fetchSensorMaterials(sensorId: id) }
    }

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

    var body: some View {
        Form {
            Section(footer: Text(TrioPlusText.experimentalFooter)) {
                Picker("Sensor", selection: $model.model) {
                    ForEach(model.models, id: \.self) { Text($0.displayName).tag($0) }
                }
            }
            switch model.model.family {
            case .ottai: ottaiSection
            case .sibionics: gs1Section
            case .aidex:
                Section(header: Text("AiDex"), footer: Text("Serial number printed on the transmitter.")) {
                    TextField("Serial number", text: $model.primary).autocorrectionDisabled()
                }
            }
            Section(footer: Text(model.validationError ?? "")) {
                Button("Add sensor") { model.finish() }.disabled(model.validationError != nil || model.busy)
                Button("Cancel", role: .cancel) { model.onCancel?() }
            }
            if let message = model.message { Section { Text(message).font(.footnote) } }
        }
        .navigationTitle(model.managerType.title)
        .overlay { if model.busy { ProgressView() } }
    }

    private var ottaiSection: some View {
        Group {
            Section(header: Text("Manufacturer account"), footer: Text(TrioPlusText.ottaiAccountFooter)) {
                Picker("Region", selection: $model.region) {
                    Text("Global").tag(OttaiRegion.global)
                    Text("China").tag(OttaiRegion.china)
                }
                TextField(model.region == .global ? "E-mail or user name" : "Phone", text: $model.login)
                    .textContentType(.username).autocorrectionDisabled().textInputAutocapitalization(.never)
                if model.region == .global {
                    SecureField("Password", text: $model.password).textContentType(.password)
                } else {
                    Button("Request SMS code") { model.requestSMS() }
                    TextField("SMS code", text: $model.smsCode).keyboardType(.numberPad)
                }
                Button(model.signedIn ? "Signed in — sign in again" : "Sign in") { model.signIn() }
            }
            Section(header: Text("Sensor"), footer: Text("12-character sensor ID from the package or the Ottai app.")) {
                TextField("Sensor ID", text: $model.primary).autocorrectionDisabled().textInputAutocapitalization(.characters)
                Button(model.hasKeys ? "Bluetooth keys present — refresh" : "Download Bluetooth keys") { model.fetchKeys() }
                    .disabled(!model.signedIn)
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
    var onDone: (() -> Void)?
    private var timer: Timer?

    init(manager: TrioPlusCGMManager) {
        self.manager = manager
        manager.onChange = { [weak self] in self?.refresh += 1 }
        // Scheduled on the main run loop; refreshes ages and countdowns.
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh += 1 }
        }
    }

    func stopUpdates() { timer?.invalidate(); timer = nil }

    var controller: SourceController { manager.controller }
    var state: SourceState { controller.state }
    var capabilities: CGMCapabilities { controller.model.capabilities }
}

struct TrioPlusSettingsView: View {
    @ObservedObject var model: TrioPlusSettingsModel

    var body: some View {
        let state = model.state
        let lifecycle = model.controller.lifecycle()
        return List {
            Section(header: Text("Sensor"), footer: Text(TrioPlusText.experimentalFooter)) {
                row("Model", state.session.model.displayName)
                row("Status", TrioPlusText.describe(lifecycle))
                if let start = state.session.sensorStart {
                    row("Started", start.formatted(date: .abbreviated, time: .shortened) + (state.session.sensorStartConfirmed ? "" : " (not confirmed)"))
                }
                if let end = state.session.warmupEndsAt, case .warmup = lifecycle { row("Warm-up ends", end.formatted(date: .omitted, time: .shortened)) }
                if let battery = state.batteryPercent { row("Battery", "\(battery)%") }
                if let firmware = state.session.firmware { row("Firmware", firmware) }
            }
            Section(header: Text("Sensor lifetime"), footer: Text(TrioPlusText.lifetimeFooter)) {
                ForEach(LifetimePresentation.make(session: state.session, lifetime: state.lifetime, now: Date()).rows, id: \.id) { line in
                    if line.id == "extension" || line.id == "simulation" || line.id == "parameter" {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(line.title)
                            Text(line.value).font(.caption).foregroundColor(line.id == "simulation" ? .orange : .secondary)
                        }
                    } else {
                        row(line.title, line.value)
                    }
                }
            }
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
                if model.capabilities.activation.isOffered, state.session.model.family == .ottai {
                    Button("Start new sensor…") { model.confirmActivation = true }
                        .disabled(lifecycle != .needsActivation && lifecycle != .unknown)
                }
                if state.session.model == .sibionicsGS1CN {
                    Toggle("Allow first connection to start an unused sensor", isOn: Binding(
                        get: { state.gs1StartAuthorized }, set: { model.controller.authorizeGS1Start($0) }
                    ))
                }
                Button("Forget Bluetooth device") { model.controller.forgetBluetoothIdentifier() }
            }
            Section(header: Text("Supported functions")) {
                capability("Readings", model.capabilities.reading)
                capability("History backfill", model.capabilities.history)
                capability("Start new sensor", model.capabilities.activation)
                capability("NFC wake", model.capabilities.nfcWake)
                capability("Lifetime extension", model.capabilities.lifetimeExtension)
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
        .alert("Start this sensor?", isPresented: $model.confirmActivation) {
            Button("Start", role: .destructive) { _ = model.controller.requestActivation() }
            Button("Cancel", role: .cancel) {}
        } message: { Text(TrioPlusText.activationWarning) }
        .alert("Delete this CGM?", isPresented: $model.confirmDelete) {
            Button("Delete", role: .destructive) {
                Task { await model.manager.delete(); await MainActor.run { model.onDone?() } }
            }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Bluetooth is released. The sensor itself is not changed.") }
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
    static let gs1StartFooter = "GS1 CN has no separate start command: the first history request after connecting may start an unused sensor. Glucose is calculated on the phone by the GS1Native library; without it this source shows no glucose."
    static let lifetimeFooter = "Trio++ accepts glucose only within the manufacturer lifetime. It sends no lifetime command to a sensor. xDrip+ lifetime experiments exist only in the simulation test target."
    static let activationWarning = "Activation cannot be undone. Trio++ requests only the manufacturer-rated lifetime. Starting a new sensor from Trio++ has not been tested on hardware; the result is shown only after the sensor reports its new session."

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
