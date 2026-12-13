import Foundation

/// Task 35e4c10d: exactly one "Added <name>" confirmation after pairing.
///
/// `AppState` sets both `statusBanner` and `pairingStatusBanner` to the same notice when a pair
/// completes. The Conversations list shows the green `statusBanner`; the blue `pairingStatusBanner`
/// is only for a *different* message (timeout, security warning, waiting). Keeping the rule here,
/// rather than duplicating it in view code, prevents a second identical banner after repeated
/// callbacks, navigation or a SwiftUI re-render.
enum ConversationBannerPolicy {
    static func showsPairingBanner(status: String?, pairing: String?) -> Bool {
        guard let pairing, !pairing.isEmpty else { return false }
        return pairing != status
    }
}
