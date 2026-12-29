import AnytimeKit
import SwiftUI

/// First screen of onboarding: find the sensor and pair with it.
struct SensorPairingView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel
    let didPair: () -> Void
    let didCancel: () -> Void

    @State private var qrText: String = ""
    @State private var isScanning = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Pair \(viewModel.sensorType.displayName)")
                        .font(.headline)
                    Text(instructions)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
            }

            if viewModel.acceptsScannedCode {
                Section(codeSectionTitle) {
                    TextField(fieldPlaceholder, text: $qrText)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                        .submitLabel(.done)
                        .onSubmit {
                            guard let device = soleDevice, viewModel.codeHint(qrText) == nil else { return }
                            pair(with: device)
                        }
                    if let hint = viewModel.codeHint(qrText) {
                        Text(hint)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Button {
                        isScanning = true
                    } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                    }
                    // A code cannot pair on its own — it needs a discovered peripheral to attach
                    // to. With exactly one sensor in range the choice is unambiguous, so act on
                    // the code instead of leaving it inert.
                    if let device = soleDevice, viewModel.codeHint(qrText) == nil {
                        Button {
                            pair(with: device)
                        } label: {
                            Label("Pair with \(device.name)", systemImage: "link")
                        }
                    }
                }
            }

            Section("Nearby sensors") {
                if viewModel.discovered.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Searching…").foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(viewModel.discovered) { device in
                        Button {
                            pair(with: device)
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    Text(subtitle(for: device))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                            }
                        }
                    }
                }
            }

            if let error = viewModel.errorMessage {
                Section { Text(error).foregroundStyle(.red) }
            }
        }
        .navigationTitle("Add CGM")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", action: didCancel)
            }
        }
        .sheet(isPresented: $isScanning) {
            NavigationStack {
                QRScannerView { scanned in
                    guard viewModel.isUsableCode(scanned) else {
                        // A code in frame that this sensor cannot use (a box's app QR, a
                        // neighbouring sensor): keep scanning rather than end the session.
                        return false
                    }
                    qrText = scanned
                    isScanning = false
                    return true
                } onFailure: { message in
                    viewModel.errorMessage = message
                    isScanning = false
                }
                .ignoresSafeArea(edges: .bottom)
                .navigationTitle("Scan code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { isScanning = false }
                    }
                }
            }
        }
        .onAppear { viewModel.startScanning() }
        .onDisappear { viewModel.stopScanning() }
    }

    private var codeSectionTitle: String {
        viewModel.codeIsRequired ? "Sensor code" : "Factory calibration (optional)"
    }

    /// The only sensor in range, when pairing is unambiguous. With several in range the row the
    /// user taps still decides — auto-picking the nearest is what paired the wrong sensor before.
    private var soleDevice: BLEDevice? {
        viewModel.discovered.count == 1 ? viewModel.discovered[0] : nil
    }

    private var fieldPlaceholder: String {
        "Scan or type the calibration code"
    }

    private func subtitle(for device: BLEDevice) -> String {
        if viewModel.codeIsRequired, qrText.isEmpty {
            return "Enter the sensor code above to pair"
        }
        return "Signal \(device.rssi) dBm"
    }

    private var instructions: String {
        if viewModel.codeIsRequired {
            return """
            Scan or enter the code from the sensor's applicator, then pick the sensor from the \
            list below. Warm-up takes about \(viewModel.sensorType.warmupMinutes / 60) hours.
            """
        }
        if viewModel.acceptsScannedCode {
            return """
            Keep your phone near the sensor and pick it from the list below. Scanning the factory \
            calibration code is optional; without it the sensor reports a linear estimate.
            """
        }
        return """
        Keep your phone near the sensor and pick it from the list below. \
        Warm-up takes about \(viewModel.sensorType.warmupMinutes) minutes.
        """
    }

    private func pair(with device: BLEDevice) {
        guard viewModel.acceptsScannedCode else {
            viewModel.pair(with: device)
            didPair()
            return
        }
        if viewModel.codeIsRequired, qrText.trimmingCharacters(in: .whitespaces).isEmpty {
            viewModel.errorMessage = "Enter the code from the sensor's applicator first."
            return
        }
        guard viewModel.pairWithQR(qrText, device: device) else { return }
        didPair()
    }
}
