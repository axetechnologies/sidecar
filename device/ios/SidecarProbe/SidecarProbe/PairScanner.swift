import SwiftUI
import AVFoundation

/// "Scan to pair": a camera sheet in the app's own palette. Finds a sidecar1 QR,
/// hands the parsed (name, key) up, and dismisses. Owns the permission dance:
/// asks when undetermined, and on denial shows words and a Settings door — never
/// a dead black screen.
struct PairScanSheet: View {
    let onPaired: (String, Data) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var authorized: Bool?   // nil while asking
    @State private var wrongCode = false

    var body: some View {
        ZStack {
            Theme.ink.ignoresSafeArea()

            switch authorized {
            case .some(true):
                ScannerView { payload in
                    if let (name, key) = PairStore.parse(payload) {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        onPaired(name, key)
                        dismiss()
                    } else {
                        wrongCode = true
                    }
                }
                .ignoresSafeArea()
                viewfinder
            case .some(false):
                denied
            case nil:
                ProgressView().tint(Theme.paper)
            }

            VStack {
                HStack {
                    Theme.label("Scan to pair").foregroundStyle(Theme.paper.opacity(0.7))
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(Theme.paper)
                            .frame(width: 36, height: 36)
                            .background(Theme.ink.opacity(0.6), in: Circle())
                    }
                    .accessibilityLabel("Close")
                }
                Spacer()
                Text(wrongCode
                     ? "Not a Sidecar code. On the computer, run linkbench --pair."
                     : "Point at the code linkbench --pair shows on the computer.")
                    .font(.system(size: 13))
                    .foregroundStyle(wrongCode ? Theme.signal : Theme.paper.opacity(0.7))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
            }
            .padding(20)
        }
        .onAppear(perform: ask)
    }

    private var viewfinder: some View {
        RoundedRectangle(cornerRadius: 26)
            .strokeBorder(Theme.signal, lineWidth: 3)
            .frame(width: 240, height: 240)
            .accessibilityHidden(true)
    }

    private var denied: some View {
        VStack(spacing: 14) {
            Image(systemName: "camera.fill")
                .font(.system(size: 32))
                .foregroundStyle(Theme.paper.opacity(0.5))
            Text("The camera is how the phone reads the pairing code.")
                .font(.system(size: 15))
                .foregroundStyle(Theme.paper.opacity(0.8))
                .multilineTextAlignment(.center)
            Button {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            } label: {
                Text("Open Settings")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .background(Theme.paper, in: RoundedRectangle(cornerRadius: Theme.radius))
            }
        }
        .padding(32)
    }

    private func ask() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            authorized = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { authorized = ok }
            }
        default:
            authorized = false
        }
    }
}

/// Thin AVFoundation QR reader. Session work stays off the main thread;
/// detections are throttled so a lingering code does not spam the callback.
private struct ScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }
    func updateUIViewController(_ c: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "pairscan")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var lastEmit = Date.distantPast

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else { return }
        session.addInput(input)
        let out = AVCaptureMetadataOutput()
        guard session.canAddOutput(out) else { return }
        session.addOutput(out)
        out.setMetadataObjectsDelegate(self, queue: .main)
        out.metadataObjectTypes = [.qr]
        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionQueue.async { [session] in session.startRunning() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput,
                        didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard Date().timeIntervalSince(lastEmit) > 0.5,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr, let s = obj.stringValue else { return }
        lastEmit = Date()
        onCode?(s)
    }
}
