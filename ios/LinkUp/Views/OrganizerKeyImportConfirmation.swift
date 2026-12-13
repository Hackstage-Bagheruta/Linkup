import SwiftUI

// MARK: - AUDIT-2 (e9d18722): confirm organizer keys scanned from a QR code

/// Confirmation prompt for a scanned organizer key.
///
/// Organizer codes used to be applied the moment the camera saw them, so a code printed on a poster
/// could add — or silently replace — the organizer this phone trusts. Every entry point that imports a
/// LinkUp link (scanner sheet and the "Import link" field) now shows this alert first, with the
/// organizer label, the key fingerprint and, for a replacement, the name of the organizer being replaced.
struct OrganizerKeyImportConfirmation: ViewModifier {
    @ObservedObject var appState: AppState
    /// Called with the message to show after the import was confirmed.
    let onConfirmed: (String) -> Void
    /// Called when the attendee backed out; nothing is stored.
    let onCancelled: () -> Void

    func body(content: Content) -> some View {
        content.alert(
            appState.pendingOrganizerKeyImport?.title ?? "Add this organizer?",
            isPresented: Binding(
                get: { appState.pendingOrganizerKeyImport != nil },
                set: { presented in
                    if !presented { cancel() }
                }
            ),
            presenting: appState.pendingOrganizerKeyImport
        ) { pending in
            Button(pending.confirmLabel) {
                let message = appState.confirmPendingOrganizerKeyImport()
                onConfirmed(message)
            }
            Button("Cancel", role: .cancel) {
                cancel()
            }
        } message: { pending in
            Text(pending.message)
        }
    }

    private func cancel() {
        guard appState.pendingOrganizerKeyImport != nil else { return }
        appState.cancelPendingOrganizerKeyImport()
        onCancelled()
    }
}

extension View {
    /// Shows the AUDIT-2 organizer-key confirmation alert while `appState` has a pending import.
    func organizerKeyImportConfirmation(
        appState: AppState,
        onConfirmed: @escaping (String) -> Void,
        onCancelled: @escaping () -> Void = {}
    ) -> some View {
        modifier(
            OrganizerKeyImportConfirmation(
                appState: appState,
                onConfirmed: onConfirmed,
                onCancelled: onCancelled
            )
        )
    }
}
