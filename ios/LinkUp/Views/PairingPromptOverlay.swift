import Combine
import SwiftUI
import UIKit

// MARK: - LOW-2 SAS prompt presentation policy (BUG d8aae86b)

/// Pure presentation rules for the LOW-2 SAS prompts, kept separate from UIKit so they can be unit tested.
///
/// - The responder (Phone B) card shows while an inbound prompt exists and B hasn't tapped "Codes Match" yet.
/// - The initiator (Phone A) card shows while an outbound session exists.
/// - Only one card is shown at a time; the responder prompt wins because it expires on its own 60 s timer.
/// - Hiding a card (app switch, another sheet, view teardown) is never a decline: only the explicit
///   Decline button or the engine's 60 s timeout ends the inbound prompt.
enum PairingPromptPolicy {
    enum Card: Equatable {
        case responder(InboundPairingPrompt)
        case initiator(OutboundPairingSession)
    }

    /// What a dismissal without an explicit button press does to the inbound prompt.
    enum DismissOutcome: Equatable {
        case keepPending
    }

    static func card(
        responder: InboundPairingPrompt?,
        initiator: OutboundPairingSession?
    ) -> Card? {
        if let responder, !responder.userConfirmed {
            return .responder(responder)
        }
        if let initiator {
            return .initiator(initiator)
        }
        return nil
    }

    static let dismissOutcome: DismissOutcome = .keepPending

    /// True when a newly visible responder prompt should trigger the haptic / notification (once per request).
    static func isNewResponderPrompt(_ prompt: InboundPairingPrompt?, previousReqMsgId: Data?) -> Bool {
        guard let prompt, !prompt.userConfirmed else { return false }
        return prompt.reqMsgId != previousReqMsgId
    }
}

// MARK: - App-wide presenter

/// Presents the LOW-2 SAS cards in a dedicated window above every sheet, tab and alert,
/// so B sees the prompt even while its QR sheet (or any other screen) is open.
@MainActor
final class PairingOverlayController {
    static let shared = PairingOverlayController()

    private var window: UIWindow?
    private var cancellable: AnyCancellable?
    private var foregroundObserver: AnyCancellable?
    private weak var appState: AppState?

    private init() {}

    func attach(_ appState: AppState) {
        guard self.appState !== appState else { return }
        self.appState = appState
        cancellable = appState.$activeResponderPrompt
            .combineLatest(appState.$activeInitiatorPairing)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] responder, initiator in
                self?.update(responder: responder, initiator: initiator)
            }
        // If a prompt arrived while no window scene was available (e.g. app in background),
        // present it once the app is active again.
        foregroundObserver = NotificationCenter.default
            .publisher(for: UIApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, let appState = self.appState else { return }
                self.update(responder: appState.activeResponderPrompt, initiator: appState.activeInitiatorPairing)
            }
    }

    private func update(responder: InboundPairingPrompt?, initiator: OutboundPairingSession?) {
        // No haptic here: AppState.responderPromptDidAppear plays the single haptic per request
        // (cleo review: it used to fire from both places).
        guard PairingPromptPolicy.card(responder: responder, initiator: initiator) != nil else {
            window?.isHidden = true
            window = nil
            return
        }
        if let existing = window, existing.windowScene == nil || existing.windowScene?.activationState == .unattached {
            existing.isHidden = true
            window = nil
        }
        guard window == nil, let appState else { return }
        guard let scene = Self.activeWindowScene() else { return }

        let host = UIHostingController(
            rootView: PairingOverlayView()
                .environmentObject(appState)
                .tint(LUColor.accent)
                .preferredColorScheme(.dark)
        )
        host.view.backgroundColor = .clear

        let overlay = UIWindow(windowScene: scene)
        // A window created with `init(windowScene:)` starts with a zero frame; without this assignment the
        // responder card can be laid out into nothing and B sees no prompt at all (the BUG d8aae86b symptom).
        overlay.frame = scene.coordinateSpace.bounds
        overlay.windowLevel = .alert + 1
        overlay.overrideUserInterfaceStyle = .dark
        overlay.backgroundColor = .clear
        overlay.rootViewController = host
        overlay.isHidden = false
        window = overlay
    }

    private static func activeWindowScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }
}

// MARK: - Overlay views

private struct PairingOverlayView: View {
    @EnvironmentObject private var appState: AppState

    var body: some View {
        ZStack {
            Color.black.opacity(0.6)
                .ignoresSafeArea()

            switch PairingPromptPolicy.card(
                responder: appState.activeResponderPrompt,
                initiator: appState.activeInitiatorPairing
            ) {
            case .responder(let prompt):
                ResponderPairingCard(prompt: prompt)
            case .initiator(let session):
                InitiatorPairingSheet(session: session)
                    .frame(maxHeight: 420)
                    .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: 22))
                    .clipShape(RoundedRectangle(cornerRadius: 22))
                    .padding(20)
            case nil:
                EmptyView()
            }
        }
    }
}

private struct ResponderPairingCard: View {
    @EnvironmentObject private var appState: AppState
    let prompt: InboundPairingPrompt

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.2.badge.key.fill")
                .font(.system(size: 36))
                .foregroundStyle(LUColor.accent)
            Text("Add Friend?")
                .font(.title3.weight(.semibold))
            Text("\(prompt.peerDisplayName) wants to add you.\nCompare the code with the phone of the person in front of you:")
                .font(.subheadline)
                .foregroundStyle(LUColor.textSecondary)
                .multilineTextAlignment(.center)
            Text(prompt.sasCode)
                .font(.system(size: 40, weight: .bold, design: .monospaced))
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(LUColor.surface2, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityLabel("Code \(prompt.sasCode.map(String.init).joined(separator: " "))")
            Text("\(prompt.peerDisplayName) · fp \(prompt.peerFingerprint8)")
                .font(.caption.monospaced())
                .foregroundStyle(LUColor.textTertiary)

            HStack(spacing: 12) {
                Button("Decline", role: .cancel) {
                    appState.declineResponderSAS()
                }
                .buttonStyle(.bordered)

                Button {
                    appState.confirmResponderSAS()
                } label: {
                    Label("Codes Match", systemImage: "checkmark.circle.fill")
                        .fontWeight(.semibold)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(24)
        .frame(maxWidth: 380)
        .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: 22))
        .overlay(RoundedRectangle(cornerRadius: 22).strokeBorder(LUColor.glassStroke, lineWidth: 1))
        .padding(20)
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

struct InitiatorPairingSheet: View {
    @EnvironmentObject private var appState: AppState
    let session: OutboundPairingSession

    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                if let sasCode = session.sasCode {
                    if session.userConfirmed {
                        ProgressView()
                            .scaleEffect(1.2)
                        Text("Pending — waiting for \(session.peerDisplayName) to confirm…")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(sasCode)
                            .font(.system(size: 32, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                    } else {
                        Image(systemName: "person.2.badge.key.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.tint)
                        Text("Compare the code with the phone of the person in front of you:")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        Text(sasCode)
                            .font(.system(size: 40, weight: .bold, design: .monospaced))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 10)
                            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
                        Text("\(session.peerDisplayName) · fp \(session.peerFingerprint8)")
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)

                        HStack(spacing: 12) {
                            Button("Cancel", role: .cancel) {
                                appState.cancelInitiatorPairing()
                            }
                            .buttonStyle(.bordered)

                            Button {
                                appState.confirmInitiatorSAS()
                            } label: {
                                Label("Codes Match", systemImage: "checkmark.circle.fill")
                                    .fontWeight(.semibold)
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                } else {
                    ProgressView()
                        .scaleEffect(1.2)
                    Text("Connecting to \(session.peerDisplayName)…")
                        .font(.headline)
                    Text("Waiting for \(session.peerDisplayName)'s phone to respond over Bluetooth.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                if session.sasCode == nil || session.userConfirmed {
                    Button("Cancel", role: .cancel) {
                        appState.cancelInitiatorPairing()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .padding(24)
            .navigationTitle("Add \(session.peerDisplayName)")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}
