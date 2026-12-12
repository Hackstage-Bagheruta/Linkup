import SwiftUI
import UIKit

/// Release settings (task 30f6662a): user settings and permission shortcuts that stay in App Store builds.
/// The Developer area is linked from here only in debug builds (`#if DEBUG`), so release has no route to it.
struct SettingsView: View {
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
                    Text("Get friends' messages and official announcements while LinkUp is in the background. Don't swipe LinkUp away from the app switcher, or messages wait until you open it again.")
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
