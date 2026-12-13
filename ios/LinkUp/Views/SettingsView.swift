import SwiftUI
import UIKit

/// Release settings (task 30f6662a): user settings and permission shortcuts that stay in App Store builds.
/// The Developer area is linked from here only in debug builds (`#if DEBUG`), so release has no route to it.
struct SettingsView: View {
    /// HEAT-2: plain-language explanation (docs/spec/HEAT.md §8.2). UPLINK-IOS: the crowd server is live, so the
    /// switch is shown unconditionally; nothing is sent until the user turns it on (OFF by default).
    static let shareCrowdDataFooter = "When you're online, shares only an anonymous crowd level for your festival zone. Never your name or exact location."
    /// ORG-IOS: what the report mirror actually sends (a category and the position of the report), in plain words.
    static let shareIssueReportsFooter = "When you're online, sends the map reports you post — and the ones your phone passes on for people nearby — to the organisers, so their map matches yours. Each one is only a category and where the problem is. Never your name, and never your phone's position when you are not reporting. Off: reports stay with nearby phones over Bluetooth only."
    /// NET-LOC opt-in (Android parity: MainActivity "Friend location over internet", same copy).
    static let netLocationTitle = "Friend location over internet"
    static let netLocationFooter = "Off by default. Lets friends outside Bluetooth range appear on the radar as encrypted blobs the server cannot read. Only while the app is open, and only when you share your position."
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var confirmingDeleteAllConversations = false
    @State private var deletedConversationsNotice: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Bluetooth", value: appState.blePoweredOn ? "On" : appState.bleStatusText)
                    if !appState.blePoweredOn {
                        Button("Open Settings") { openAppSettings() }
                    }
                } header: {
                    Text("Connection")
                } footer: {
                    Text("LinkUp uses Bluetooth to reach friends and phones nearby, no signal needed.")
                }

                Section {
                    if appState.showsNotificationsOffBanner {
                        NotificationsOffBanner()
                    }
                    switch appState.announcementNotificationStatus {
                    case .authorized:
                        LabeledContent("Messages and announcements", value: "On")
                    case .denied:
                        LabeledContent("Messages and announcements", value: "Off")
                    case .notDetermined:
                        Button("Turn on notifications") {
                            appState.requestAnnouncementNotificationPermissionIfNeeded()
                        }
                    }
                    Toggle("Hide message previews", isOn: $appState.hideMessagePreviews)
                    // ea27f538: Android parity ("Mute Alerts", same label): no message or announcement notifications.
                    Toggle("Mute Alerts", isOn: $appState.muteAlerts)
                        .accessibilityIdentifier("settings.muteAlerts")
                } header: {
                    Text("Notifications")
                } footer: {
                    Text(ReleaseWording.keepInBackgroundTip)
                }

                Section {
                    Toggle(Radar3Wording.toggleTitle, isOn: $appState.shareLocationNearby)
                        .accessibilityIdentifier("settings.shareLocationNearby")
                } header: {
                    Text("Friends on the radar")
                } footer: {
                    Text(Radar3Wording.settingsFooter)
                }

                // NET-LOC (alex-claude ruling #7503): a separate consent for the internet mailbox, OFF by default.
                Section {
                    Toggle(Self.netLocationTitle, isOn: $appState.netLocationOptIn)
                        .accessibilityIdentifier("settings.netLocationOptIn")
                } footer: {
                    Text(Self.netLocationFooter)
                }

                // UPLINK-IOS: the crowd server exists now, so the switch is always shown (AUDIT-7 hid it while
                // `HeatmapSyncSettings.isEnabled` was hard false). It stays OFF by default: the switch is the
                // opt-in that gates both POST /crowd and GET /heatmap (AppState.heatmapSyncAllowed).
                Section {
                    Toggle("Share crowd data", isOn: $appState.shareCrowdData)
                        .accessibilityIdentifier("settings.shareCrowdData")
                } header: {
                    Text("Crowd heatmap")
                } footer: {
                    Text(Self.shareCrowdDataFooter)
                }

                // ORG-IOS: the online mirror of the LOW-6 map reports. Offered only when this build has an organizer
                // host; OFF means the reports stay phone-to-phone over BLE exactly as before (LOW-6 unchanged).
                if appState.organizerDeviceSyncAvailable {
                    Section {
                        Toggle("Share map reports with organisers", isOn: $appState.shareIssueReportsOnline)
                            .accessibilityIdentifier("settings.shareIssueReportsOnline")
                        if appState.deviceOutboxCount > 0 {
                            LabeledContent("Waiting to send", value: "\(appState.deviceOutboxCount)")
                        }
                    } header: {
                        Text("Issue reports")
                    } footer: {
                        Text(Self.shareIssueReportsFooter)
                    }
                }

                Section {
                    Button(role: .destructive) {
                        confirmingDeleteAllConversations = true
                    } label: {
                        Label("Delete all conversations", systemImage: "trash")
                    }
                    .disabled(appState.messages.isEmpty)

                    if let deletedConversationsNotice {
                        Label(deletedConversationsNotice, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.accent)
                    }
                } header: {
                    Text("Conversations")
                } footer: {
                    Text("Deletes messages on this phone only. Your friends stay saved.")
                }

                #if DEBUG
                Section {
                    NavigationLink {
                        DeveloperView()
                            .environmentObject(appState)
                    } label: {
                        Label("Developer", systemImage: "hammer.fill")
                    }
                } footer: {
                    Text("Debug builds only.")
                }
                #endif
            }
            .scrollContentBackground(.hidden)
            .background(LUColor.background.ignoresSafeArea())
            .alert("Delete all conversations?", isPresented: $confirmingDeleteAllConversations) {
                Button("Delete all", role: .destructive) {
                    let removed = appState.deleteAllConversations()
                    deletedConversationsNotice = removed == 1
                        ? "Deleted 1 message."
                        : "Deleted \(removed) messages."
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes all messages on this phone only. Your friends stay saved.")
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }
}
