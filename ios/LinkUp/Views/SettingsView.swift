import SwiftUI
import UIKit

/// Release settings (task 30f6662a): user settings and permission shortcuts that stay in App Store builds.
/// The Developer area is linked from here only in debug builds (`#if DEBUG`), so release has no route to it.
struct SettingsView: View {
    /// HEAT-2: plain-language explanation (docs/spec/HEAT.md §8.2). Until the festival server exists the
    /// switch only records the choice, which the second sentence says.
    static let shareCrowdDataFooter = HeatmapSyncSettings.isEnabled
        ? "When you're online, shares only an anonymous crowd level for your festival zone. Never your name or exact location."
        : "When you're online, shares only an anonymous crowd level for your festival zone. Never your name or exact location. Nothing is sent until the festival's crowd server is live."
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

                // AUDIT-7: the crowd switch did nothing while `HeatmapSyncSettings.isEnabled == false`
                // (no POST /crowd until the festival server exists), so it is not shown at all.
                if HeatmapSyncSettings.isEnabled {
                    Section {
                        Toggle("Share crowd data", isOn: $appState.shareCrowdData)
                            .accessibilityIdentifier("settings.shareCrowdData")
                    } header: {
                        Text("Crowd heatmap")
                    } footer: {
                        Text(Self.shareCrowdDataFooter)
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
