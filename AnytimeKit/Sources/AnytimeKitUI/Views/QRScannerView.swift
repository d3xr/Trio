import AVFoundation
import SwiftUI

/// Live camera QR scanner. Calls `onScan` with the decoded string on the main thread; the
/// caller decides whether to accept it (return `true` stops the session) or reject it
/// (return `false` keeps scanning — a stray code in frame, like a box's "download our app"
/// QR, must not be able to end the scan on its own).
struct QRScannerView: UIViewControllerRepresentable {
    let onScan: (String) -> Bool
    var onFailure: ((String) -> Void)?

    func makeUIViewController(context _: Context) -> QRScannerViewController {
        let controller = QRScannerViewController()
        controller.onScan = onScan
        controller.onFailure = onFailure
        return controller
    }

    func updateUIViewController(_ controller: QRScannerViewController, context _: Context) {
        controller.onScan = onScan
        controller.onFailure = onFailure
    }
}

final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScan: ((String) -> Bool)?

    private let session = AVCaptureSession()
    private var previewLayer: AVCaptureVideoPreviewLayer?

    /// The last code the caller rejected, so a code still sitting in frame is not re-offered
    /// every single video frame — mirrors `RejectedScan` in JugglucoNG's
    /// `InlineQrScannerCard.kt`.
    private var rejectedValue: String?
    private var rejectedAt: Date = .distantPast
    private let rejectedCooldown: TimeInterval = 4

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configureSessionIfAuthorized()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Must be `didAppear`, not `willAppear`: `startIfPossible` is only safe once the view is
        // in a window, and `willAppear` is where `view.window` is still nil — the session then
        // never started and the sheet stayed black.
        startIfPossible()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        guard session.isRunning else { return }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
    }

    /// Reported to the caller so a denied or unavailable camera says so instead of showing black.
    var onFailure: ((String) -> Void)?
    private func fail(_ message: String) {
        DispatchQueue.main.async { [weak self] in self?.onFailure?(message) }
    }

    private func configureSessionIfAuthorized() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            setUpSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                DispatchQueue.main.async {
                    guard granted else {
                        self?.fail("Camera access was declined.")
                        return
                    }
                    self?.setUpSession()
                    self?.startIfPossible()
                }
            }
        case .denied:
            fail("Camera access is off for Trio. Turn it on in Settings › Privacy › Camera.")
        case .restricted:
            fail("This device does not allow camera access.")
        @unknown default:
            fail("Camera is unavailable.")
        }
    }

    private func startIfPossible() {
        guard !session.isRunning, !session.inputs.isEmpty else { return }
        let session = self.session
        DispatchQueue.global(qos: .userInitiated).async { session.startRunning() }
    }

    private func setUpSession() {
        guard let device = AVCaptureDevice.default(for: .video) else {
            fail("No camera is available on this device.")
            return
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            fail("The camera could not be started.")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            fail("The camera could not be started.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
    }

    func metadataOutput(
        _: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from _: AVCaptureConnection
    ) {
        guard let code = metadataObjects
            .compactMap({ $0 as? AVMetadataMachineReadableCodeObject })
            .first(where: { $0.type == .qr })?.stringValue
        else { return }

        if code == rejectedValue, Date().timeIntervalSince(rejectedAt) < rejectedCooldown { return }

        if onScan?(code) == true {
            let session = self.session
            DispatchQueue.global(qos: .userInitiated).async { session.stopRunning() }
        } else {
            rejectedValue = code
            rejectedAt = Date()
        }
    }
}
