import SwiftUI
import UIKit

/// NOTIF-1 first-launch step 2 of 3 (username → notifications → Bluetooth): a short explainer before the
/// system notification prompt. Shown once; "Not now" leaves a switch in Settings and a banner.
struct NotificationPermissionView: View {
    @EnvironmentObject private var appState: AppState
    @State private var asking = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 20) {
                Image(systemName: "bell.badge.fill")
                    .font(.system(size: 56))
                    .foregroundStyle(LUColor.violet)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 24)

                LUHeading(lead: "Get notified when friends", highlight: "message you")
                    .multilineTextAlignment(.leading)

                Text("Even without signal. LinkUp shows the friend's name and the message, and opening it takes you to the chat.")
                    .font(.body)
                    .foregroundStyle(LUColor.textSecondary)

                Label(
                    ReleaseWording.keepInBackgroundTip,
                    systemImage: "info.circle"
                )
                .font(.footnote)
                .foregroundStyle(LUColor.textSecondary)

                Spacer()

                Button {
                    asking = true
                    appState.completeNotificationStep(allow: true)
                } label: {
                    Text("Allow notifications")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .pillButton(primary: true)
                .disabled(asking)

                Button {
                    appState.completeNotificationStep(allow: false)
                } label: {
                    Text("Not now")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .pillButton(primary: false)
                .disabled(asking)
            }
            .padding()
            .background(LUColor.background.ignoresSafeArea())
            .luGlow()
            .tint(LUColor.accent)
            .navigationTitle("Notifications")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// "Notifications are off · Turn on" row, used in Settings and Conversations when notifications are denied
/// or muted. Tap (Android parity): unmutes "Mute alerts", and opens iOS Settings if the system permission is off.
struct NotificationsOffBanner: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.openURL) private var openURL

    var body: some View {
        Button {
            if appState.muteAlerts { appState.muteAlerts = false }
            if appState.notificationsDeniedBySystem, let url = URL(string: UIApplication.openSettingsURLString) {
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
