import AVFoundation
import SwiftUI
import UIKit

/// Point the camera at the code on the PC, once.
struct PairView: View {
    @EnvironmentObject private var deck: DeckClient
    @State private var message: String?
    @State private var working = false
    @State private var typing = false
    @State private var typed = ""

    var body: some View {
        VStack(spacing: 18) {
            Text("Connect to your PC").font(.largeTitle.bold())
            if deck.removed, !deck.scanning {
                Text("This device was removed on your PC. Scan a new code to add it again.").foregroundStyle(.orange)
            }
            Text("On your PC, double-click **iPad Deck** on the desktop and click **Show the code**. Then point this camera at it.")
                .foregroundStyle(Color.deckMuted)
                .frame(maxWidth: 520)

            ScannerView(onCode: use, onProblem: { message = $0 })
                .frame(maxWidth: 520, maxHeight: 520)
                .overlay { if working { connecting } }
                .clipShape(RoundedRectangle(cornerRadius: 24))
                .overlay(RoundedRectangle(cornerRadius: 24).stroke(Color.deckPanelLight, lineWidth: 2))

            if let message {
                Text(message).foregroundStyle(.orange).frame(maxWidth: 520)
            }
            if typing {
                HStack {
                    TextField("ipaddeck://…", text: $typed)
                        .textFieldStyle(.roundedBorder)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit { use(typed) }
                    Button("Connect") { use(typed) }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: 520)
            }
            HStack(spacing: 24) {
                if !typing { Button("Paste the link instead") { typing = true } }
                if deck.scanning, deck.pairing != nil { Button("Cancel") { deck.scanning = false } }
            }
            .font(.callout)
        }
        .multilineTextAlignment(.center)
        .padding(24)
    }

    private var connecting: some View {
        ZStack {
            Color.black.opacity(0.7)
            VStack(spacing: 12) {
                ProgressView().controlSize(.large)
                Text("Connecting…")
                Text("If asked, allow Deck to find devices on your local network.")
                    .font(.callout)
                    .foregroundStyle(Color.deckMuted)
            }
            .padding()
        }
    }

    private func use(_ text: String) {
        guard !working else { return }
        guard let code = PairingCode(link: text) else {
            message = "That isn’t the code to connect. Use the one under “2. Connect” on your PC."
            return
        }
        working = true
        message = nil
        Task {
            let problem = await deck.pair(code)
            UINotificationFeedbackGenerator().notificationOccurred(problem == nil ? .success : .error)
            message = problem
            working = false
        }
    }
}

private struct ScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onProblem: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let controller = ScannerController()
        controller.onCode = onCode
        controller.onProblem = onProblem
        return controller
    }

    func updateUIViewController(_ controller: ScannerController, context: Context) {
        controller.onCode = onCode
        controller.onProblem = onProblem
    }
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onProblem: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "deck.scanner")
    private var preview: AVCaptureVideoPreviewLayer?
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationWatch: NSKeyValueObservation?
    private var lastCode: String?
    private var lastTime = Date.distantPast

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        AVCaptureDevice.requestAccess(for: .video) { [weak self] allowed in
            DispatchQueue.main.async {
                if allowed {
                    self?.start()
                } else {
                    self?.onProblem?("Deck can’t use the camera. Turn it on in Settings › Apps › Deck, or paste the link instead.")
                }
            }
        }
    }

    private func start() {
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else {
            onProblem?("The camera isn’t available. Paste the link instead.")
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else { return }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer

        // Keeps the picture upright whichever way the iPad is held.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: layer)
        rotation = coordinator
        rotationWatch = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak layer] c, _ in
            let angle = c.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                if let connection = layer?.connection, connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }
        }
        let session = self.session
        queue.async { session.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let session = self.session
        queue.async { if session.isRunning { session.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
        // The same code is seen many times a second: report it once, then again only after a pause.
        if code == lastCode, Date().timeIntervalSince(lastTime) < 2 { return }
        lastCode = code
        lastTime = Date()
        onCode?(code)
    }
}
