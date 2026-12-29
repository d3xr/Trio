import AnytimeKit
import SwiftUI

/// Optional factory K/R entry for Anytime — scan the calibration QR on the sensor's box,
/// or type its code. Reached from `SensorSettingsView`, not from pairing: unlike a sensor
/// paired by its required code, this never blocks pairing and can be added or changed at any time.
struct FactoryCalibrationView: View {
    @ObservedObject var viewModel: SensorSettingsViewModel

    @State private var manualCode: String = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var showScanner = true

    var body: some View {
        List {
            Section {
                Text(
                    "Scan the calibration QR on the sensor's box, or enter its code manually. " +
                        "This is optional — the sensor works on default values without it."
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            }

            if let summary = viewModel.factoryQRProvider?.factoryCalibrationSummary {
                Section("Current") {
                    Text(summary)
                }
            }

            if showScanner {
                Section("Scanner") {
                    QRScannerView(onScan: submit)
                        .frame(height: 260)
                        .listRowInsets(EdgeInsets())
                }
            }

            Section("Manual entry") {
                TextField("Code from the box", text: $manualCode)
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                Button("Submit") { _ = submit(manualCode) }
                    .disabled(manualCode.isEmpty)
            }

            if let statusMessage {
                Section {
                    Text(statusMessage).foregroundStyle(statusIsError ? .red : .secondary)
                }
            }
        }
        .navigationTitle("Factory calibration")
    }

    @discardableResult private func submit(_ raw: String) -> Bool {
        guard let provider = viewModel.factoryQRProvider else { return false }
        switch provider.submitFactoryQR(raw) {
        case let .success(summary):
            statusMessage = "Calibration QR OK · \(summary)"
            statusIsError = false
            showScanner = false
            return true
        case let .failure(error):
            statusMessage = error.errorDescription
            statusIsError = true
            return false
        }
    }
}
