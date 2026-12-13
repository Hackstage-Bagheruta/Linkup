import AVFoundation
import SwiftUI
import UIKit

/// 100% offline QR scanner for `linkup://pair` and `linkup://org` URIs (`SPEC.md §8`, `DEMO.md 0:20`).
/// Supports live AVFoundation camera scanning on device, graceful permission prompts,
/// and an automatic Paste URI fallback on Simulator or when camera access is unavailable.
struct QRScannerView: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    /// P1 (11a6cd45, audit be1b09e0 §5.4): returning from iOS Settings re-reads the camera answer.
    @Environment(\.scenePhase) private var scenePhase

    @State private var authorizationStatus: AVAuthorizationStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var manualURI: String = ""
    @State private var showingManualEntry: Bool = false
    @State private var isScanningActive: Bool = true
    @State private var lastScannedPayload: String?
    @State private var lastScanTimestamp: Date?
    /// QR-PAIR-FIX: a code that was already refused stays refused (decoding is deterministic), so holding the
    /// camera on it must not replay the error haptic + toast every 2.5 s.
    @State private var lastFailedPayload: String?
    @State private var toast: ScannerToast?
    @State private var dismissTask: Task<Void, Never>?

    private let duplicateDebounceInterval: TimeInterval = 2.5

    /// IOS-UWB-SPIKE (89220f17): a DEBUG-only sink that sees a payload *before* `AppState` routing, so the
    /// shipped scanner — camera, permission prompt, paste fallback, debounce — can carry a peer's UWB
    /// discovery token without teaching `QRPayload` or `AppState` about a code that must never exist in a
    /// release build. Returning a message means "handled"; returning `nil` falls through to the normal
    /// pairing / organizer path, so every existing scan behaves exactly as before.
    #if DEBUG
    var spikePayloadHandler: ((String) -> String?)? = nil

    /// An explicit initializer, because every other stored property here is `private` and a memberwise
    /// initializer would therefore be private to this file. `QRScannerView()` stays valid: the argument
    /// defaults to `nil`.
    init(spikePayloadHandler: ((String) -> String?)? = nil) {
        self.spikePayloadHandler = spikePayloadHandler
    }
    #endif

    private struct ScannerToast: Equatable {
        let message: String
        let isError: Bool
    }

    private var isCameraHardwareAvailable: Bool {
        #if targetEnvironment(simulator)
        return false
        #else
        return AVCaptureDevice.default(for: .video) != nil
        #endif
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LUColor.background.ignoresSafeArea()

                if isCameraHardwareAvailable && authorizationStatus == .authorized && !showingManualEntry {
                    cameraScannerContent
                } else {
                    fallbackContent
                }
            }
            .overlay(alignment: .top) {
                if let toast {
                    toastBanner(toast)
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.easeInOut(duration: 0.2), value: toast)
            .navigationTitle("SCAN LINKUP CODE")
            .navigationBarTitleDisplayMode(.inline)
            .tint(LUColor.accent)
            .preferredColorScheme(.dark)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if isCameraHardwareAvailable && authorizationStatus == .authorized {
                        Button(showingManualEntry ? "Camera" : "Paste link") {
                            showingManualEntry.toggle()
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismissTask?.cancel()
                        dismiss()
                    }
                }
            }
            .onAppear {
                refreshCameraPermission()
            }
            .onChange(of: scenePhase) { phase in
                // Only a re-read: `refreshCameraPermission()` asks the OS solely when `.notDetermined`, so this
                // can never loop the camera prompt (that is the Android defect this mirrors).
                if phase == .active { refreshCameraPermission() }
            }
            .onDisappear {
                dismissTask?.cancel()
                isScanningActive = false
            }
            // AUDIT-2 (e9d18722): a scanned organizer key is only stored after this confirmation.
            .organizerKeyImportConfirmation(
                appState: appState,
                onConfirmed: { message in
                    toast = ScannerToast(message: message, isError: false)
                    isScanningActive = true
                },
                onCancelled: {
                    isScanningActive = true
                }
            )
        }
    }

    // MARK: - Live Camera Scanner

    private var cameraScannerContent: some View {
        ZStack {
            CameraQRPreviewRepresentable(
                isScanningActive: isScanningActive,
                onCodeDetected: { payload in
                    handleCameraDetection(payload)
                },
                onSetupFailure: { message in
                    toast = ScannerToast(message: message, isError: true)
                    showingManualEntry = true
                }
            )
            .ignoresSafeArea(edges: .bottom)

            // Viewfinder reticle overlay
            VStack(spacing: 20) {
                Spacer()

                // REDESIGN-3: pink QR corner brackets (small pink dose), no glow over the camera.
                LUCornerBrackets(length: 36, radius: 20)
                    .stroke(LUColor.violet, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .frame(width: 240, height: 240)
                    .background(Color.black.opacity(0.08), in: RoundedRectangle(cornerRadius: 20))
                    .shadow(color: .black.opacity(0.35), radius: 8)

                Text("Point at a friend's LinkUp code or an organizer code")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(LUColor.background.opacity(0.7), in: Capsule())

                Spacer()

                HStack(spacing: 12) {
                    Label("100% Offline", systemImage: "airplane")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.55), in: Capsule())

                    Button {
                        showingManualEntry = true
                    } label: {
                        Label("Paste link", systemImage: "doc.on.clipboard")
                            .font(.caption.weight(.semibold))
                    }
                    .pillButton(primary: true)
                }
                .padding(.bottom, 24)
            }
            .padding(.horizontal)
        }
    }

    // MARK: - Permission / Simulator / Manual URI Fallback

    private var fallbackContent: some View {
        ScrollView {
            VStack(spacing: 20) {
                cameraStatusCard
                manualURIEntryCard
            }
            .padding()
            .padding(.top, toast == nil ? 0 : 56)
        }
    }

    @ViewBuilder
    private var cameraStatusCard: some View {
        if !isCameraHardwareAvailable {
            VStack(spacing: 10) {
                Image(systemName: "camera.metering.unknown")
                    .font(.system(size: 36))
                    .foregroundStyle(LUColor.accent)
                Text("Camera Unavailable")
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                Text("This device has no camera. Paste an invite link below instead.")
                    .font(.subheadline)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .glassCard(padding: 18)
        } else if authorizationStatus == .denied || authorizationStatus == .restricted {
            // P1 (11a6cd45, audit be1b09e0 §4.2): one shared permission card for every screen, so the QR
            // scanner's Settings route, wording and restricted handling match the map, radar and announcements.
            VStack(spacing: 10) {
                PermissionSettingsCard(
                    kind: .camera,
                    outcome: PermissionOutcome.from(camera: authorizationStatus)
                )
                if let fallback = PermissionCopy.fallbackHint(for: .camera) {
                    Text(fallback)
                        .font(.subheadline)
                        .foregroundStyle(LUColor.textSecondary)
                        .multilineTextAlignment(.center)
                }
            }
            .frame(maxWidth: .infinity)
            .glassCard(padding: 18)
        } else if authorizationStatus == .notDetermined {
            VStack(spacing: 10) {
                ProgressView()
                Text("Requesting Camera Permission…")
                    .font(.subheadline)
                    .foregroundStyle(LUColor.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .glassCard(padding: 18)
        } else {
            VStack(spacing: 8) {
                Label("Paste an invite link", systemImage: "keyboard")
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                Text("Can't scan in the stage lights? Paste an invite link instead.")
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .glassCard()
        }
    }

    private var manualURIEntryCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            LUHeading(lead: "Paste", highlight: "invite", trail: "link", font: LUFont.cardTitle)

            Text("Ask your friend to copy their LinkUp invite link and send it to you.")
                .font(.caption)
                .foregroundStyle(LUColor.textSecondary)

            TextField(
                "Paste an invite link",
                text: $manualURI,
                axis: .vertical
            )
            .lineLimit(2...4)
            .textFieldStyle(.plain)
            .padding(12)
            .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                    .strokeBorder(LUColor.glassStroke, lineWidth: 1)
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.caption)

            HStack(spacing: 12) {
                Button {
                    if let clip = UIPasteboard.general.string {
                        manualURI = clip
                    }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                }
                .pillButton(primary: false)

                Spacer()

                Button {
                    applyURI(manualURI, clearInputOnSuccess: true)
                } label: {
                    Label("Add friend", systemImage: "checkmark.circle.fill")
                }
                .pillButton(primary: true)
                .disabled(manualURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .glassCard()
    }

    // MARK: - Toast Banner

    private func toastBanner(_ toast: ScannerToast) -> some View {
        HStack(spacing: 10) {
            Image(systemName: toast.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.title3)
                .foregroundStyle(LUColor.onAccent)

            Text(toast.message)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(LUColor.onAccent)
                .multilineTextAlignment(.leading)

            Spacer(minLength: 4)

            if toast.isError {
                Button {
                    self.toast = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.bold())
                        .foregroundStyle(LUColor.onAccent)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            toast.isError ? LUColor.alert : LUColor.accent,
            in: RoundedRectangle(cornerRadius: LURadius.card, style: .continuous)
        )
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }

    // MARK: - Permission & Detection Handling

    private func refreshCameraPermission() {
        guard isCameraHardwareAvailable else {
            showingManualEntry = true
            return
        }
        let current = AVCaptureDevice.authorizationStatus(for: .video)
        authorizationStatus = current
        if current == .notDetermined {
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    authorizationStatus = granted ? .authorized : .denied
                }
            }
        }
    }

    private func handleCameraDetection(_ payload: String) {
        guard isScanningActive else { return }
        guard !QRScanDebounce.isRepeatOfRefusedCode(payload, lastFailedPayload: lastFailedPayload) else { return }
        let now = Date()
        if let lastPayload = lastScannedPayload,
           let lastTime = lastScanTimestamp,
           lastPayload == payload,
           now.timeIntervalSince(lastTime) < duplicateDebounceInterval {
            return
        }
        lastScannedPayload = payload
        lastScanTimestamp = now
        let accepted = applyURI(payload, clearInputOnSuccess: false)
        lastFailedPayload = accepted ? nil : payload
    }

    /// Returns `false` when the code was refused (error toast shown).
    @discardableResult
    private func applyURI(_ raw: String, clearInputOnSuccess: Bool) -> Bool {
        #if DEBUG
        if let spikePayloadHandler, let message = spikePayloadHandler(raw) {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            isScanningActive = false
            if clearInputOnSuccess { manualURI = "" }
            toast = ScannerToast(message: message, isError: false)
            dismissTask?.cancel()
            dismissTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 850_000_000)
                guard !Task.isCancelled else { return }
                dismiss()
            }
            return true
        }
        #endif
        let result = appState.handleScannedQRURI(raw)
        let generator = UINotificationFeedbackGenerator()
        switch result {
        case .success(let scanSuccess):
            // AUDIT-2 (e9d18722): ask before trusting a new organizer key instead of dismissing.
            if appState.pendingOrganizerKeyImport != nil {
                isScanningActive = false
                return true
            }
            generator.notificationOccurred(.success)
            isScanningActive = false
            if clearInputOnSuccess {
                manualURI = ""
            }
            toast = ScannerToast(message: scanSuccess.message, isError: false)
            dismissTask?.cancel()
            dismissTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 850_000_000)
                guard !Task.isCancelled else { return }
                dismiss()
            }
            return true

        case .failure(let scanError):
            generator.notificationOccurred(.error)
            toast = ScannerToast(message: scanError.message, isError: true)
            return false
        }
    }
}

// MARK: - Scan debounce (pure, unit tested)

enum QRScanDebounce {
    /// True when `payload` is the code the scanner just refused; it would be refused again, identically.
    static func isRepeatOfRefusedCode(_ payload: String, lastFailedPayload: String?) -> Bool {
        guard let lastFailedPayload else { return false }
        return payload == lastFailedPayload
    }
}

// MARK: - AVFoundation Camera Preview Bridge

private final class CameraPreviewContainerView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // Safe because `layerClass` is `AVCaptureVideoPreviewLayer.self`.
        layer as! AVCaptureVideoPreviewLayer
    }
}

private struct CameraQRPreviewRepresentable: UIViewRepresentable {
    let isScanningActive: Bool
    let onCodeDetected: (String) -> Void
    let onSetupFailure: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCodeDetected: onCodeDetected, onSetupFailure: onSetupFailure)
    }

    func makeUIView(context: Context) -> CameraPreviewContainerView {
        let view = CameraPreviewContainerView()
        view.backgroundColor = .black
        view.previewLayer.videoGravity = .resizeAspectFill
        context.coordinator.configureAndStart(on: view.previewLayer)
        return view
    }

    func updateUIView(_ uiView: CameraPreviewContainerView, context: Context) {
        context.coordinator.setScanningActive(isScanningActive)
    }

    static func dismantleUIView(_ uiView: CameraPreviewContainerView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        private let session = AVCaptureSession()
        private let sessionQueue = DispatchQueue(label: "org.linkup.qrscanner.session")
        private let onCodeDetected: (String) -> Void
        private let onSetupFailure: (String) -> Void
        private var isConfigured = false
        private var sessionShouldRun = true
        private var isAcceptingMetadata = true

        init(
            onCodeDetected: @escaping (String) -> Void,
            onSetupFailure: @escaping (String) -> Void
        ) {
            self.onCodeDetected = onCodeDetected
            self.onSetupFailure = onSetupFailure
        }

        func configureAndStart(on previewLayer: AVCaptureVideoPreviewLayer) {
            previewLayer.session = session
            isAcceptingMetadata = true
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if !self.isConfigured {
                    guard self.configureSession() else { return }
                    self.isConfigured = true
                }
                if self.sessionShouldRun && !self.session.isRunning {
                    self.session.startRunning()
                }
            }
        }

        func setScanningActive(_ isActive: Bool) {
            isAcceptingMetadata = isActive
            // QR-PAIR-FIX: hold the coordinator for the hop. With `[weak self]` a stop queued during teardown
            // found `self == nil` and never ran, leaving the capture session (camera light) running.
            sessionQueue.async {
                self.sessionShouldRun = isActive
                guard self.isConfigured else { return }
                if isActive && !self.session.isRunning {
                    self.session.startRunning()
                } else if !isActive && self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        /// Called from `dismantleUIView`. The block captures the coordinator strongly on purpose: SwiftUI drops
        /// its reference right after dismantling, and a weak capture made this stop a no-op, so a scanner closed
        /// while (or just after) its session was starting kept the camera running.
        func stop() {
            isAcceptingMetadata = false
            sessionQueue.async {
                self.sessionShouldRun = false
                if self.session.isRunning {
                    self.session.stopRunning()
                }
            }
        }

        private func configureSession() -> Bool {
            session.beginConfiguration()
            defer { session.commitConfiguration() }

            guard let device = AVCaptureDevice.default(for: .video) else {
                notifyFailure("No camera available. Use Paste link instead.")
                return false
            }

            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    notifyFailure("The camera couldn't start. Use Paste link instead.")
                    return false
                }
                session.addInput(input)
            } catch {
                notifyFailure("The camera couldn't start. Use Paste link instead.")
                return false
            }

            let metadataOutput = AVCaptureMetadataOutput()
            guard session.canAddOutput(metadataOutput) else {
                notifyFailure("Scanning isn't available right now. Use Paste link instead.")
                return false
            }
            session.addOutput(metadataOutput)
            metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            guard metadataOutput.availableMetadataObjectTypes.contains(.qr) else {
                notifyFailure("This device can't scan codes. Use Paste link instead.")
                return false
            }
            metadataOutput.metadataObjectTypes = [.qr]
            return true
        }

        private func notifyFailure(_ message: String) {
            DispatchQueue.main.async { [weak self] in
                self?.onSetupFailure(message)
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard isAcceptingMetadata,
                  let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let value = readable.stringValue,
                  !value.isEmpty else {
                return
            }
            onCodeDetected(value)
        }
    }
}
