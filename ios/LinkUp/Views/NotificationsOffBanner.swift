import SwiftUI
import UIKit

/// "Notifications are off · Turn on" row, used in Settings and Conversations when notifications are denied
/// or muted. Tap (Android parity, ea27f538): unmutes "Mute Alerts", and opens the iOS notifications pane only if
/// the system permission is off.
struct NotificationsOffBanner: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if appState.muteAlerts { appState.muteAlerts = false }
            guard appState.notificationsDeniedBySystem else { return }
            // P1 (11a6cd45): the notifications pane, not the app root — one shared route for every screen
            // (`PermissionSettingsLink`, audit be1b09e0 §3 Settings Route column).
            if let url = URL(string: PermissionSettingsLink.urlString(for: .notifications)) {
                openURL(url)
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bell.slash.fill")
                    .foregroundStyle(LUColor.alert)
                Text("Notifications are off")
                    .foregroundStyle(LUColor.textPrimary)
                Text("· Turn on")
                    .foregroundStyle(LUColor.accent)
                Spacer(minLength: 0)
            }
            .font(.subheadline)
        }
        .accessibilityLabel(appState.notificationsDeniedBySystem
            ? "Notifications are off. Turn on in Settings."
            : "Alerts are muted. Turn on.")
        .accessibilityIdentifier("notifications.offBanner")
    }
}
