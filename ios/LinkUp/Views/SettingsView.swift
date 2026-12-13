import SwiftUI
import UIKit

/// Release settings (task 30f6662a): user settings and permission shortcuts that stay in App Store builds.
/// The Developer area is linked from here only in debug builds (`#if DEBUG`), so release has no route to it.
struct SettingsView: View {
    /// HEAT-2: plain-language explanation (docs/spec/HEAT.md §8.2). UPLINK-IOS: the crowd server is live, so the
    /// switch is shown unconditionally; nothing is sent until the user turns it on (OFF by default).
    static let shareCrowdDataFooter = "When you're online, shares only an anonymous crowd level for your festival zone. Never your name or exact location."
    /// NET-LOC opt-in (Android parity: MainActivity "Friend location over internet", same copy).
    static let netLocationTitle = "Friend location over internet"
    static let netLocationFooter = "Off by default. Lets friends outside Bluetooth range appear on Compass as encrypted blobs the server cannot read. Only while the app is open, and only when you share your position."
    /// ANNOUNCE-IOS (§5.3): the desk's announcements are signed BCAST frames the organizer server holds; this
    /// switch is what asks for them. No name, no location, no message — only the anonymous install key.
    static let announcementsOnlineTitle = "Get announcements online"
    // ANNOUNCE-TRUST-FETCH: one added sentence, because the phone now also downloads the organizer's *public*
    // signing key over HTTPS (GET /org/v1/keys) so it can check an announcement really came from the organizer.
    // Nothing private is added to the request: the key is public by design and the response says nothing about
    // this phone.
    static let announcementsOnlineFooter = "Asks the organizer server for the official announcements while the app is open. Also downloads the organizer's public signing key over HTTPS so an announcement can be checked before it is shown — a key is only ever accepted over a secure connection. Sends only this phone's anonymous key, never your name or location. Verified announcements also reach you over Bluetooth."
    /// DEVICE-ENROLL-IOS (§5.0): reading the announcement feed requires the phone to be registered with the
    /// organizer server first (that is what `POST /device/v1/enroll` does). Its own switch, because registering is
    /// a request of its own; plain language, and honest that the desk's record cannot be deleted from the phone.
    static let registerDeviceTitle = "Register this phone with organizers"
    static let registerDeviceFooter = "Needed once so the organizer server will answer this phone's announcement requests. It records only this phone's anonymous key, never your name or location, and there is no way to delete that record from the app. Off sends no registration request."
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
                    Text("Friends on Compass")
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

                // ANNOUNCE-IOS (4a890f62): the desk publishes signed BCAST frames and `GET /device/v1/announcements`
                // serves them (§5.3). ON by default — that is the whole point of the task: before it, nothing under
                // `ios/` called `/device/v1`, so a phone on the network still received no announcement. This switch
                // is the opt-out, and a build without an organizer host never shows traffic.
                Section {
                    Toggle(Self.announcementsOnlineTitle, isOn: $appState.fetchAnnouncementsOnline)
                        .accessibilityIdentifier("settings.fetchAnnouncementsOnline")
                } header: {
                    Text("Organizer announcements")
                } footer: {
                    Text(Self.announcementsOnlineFooter)
                }

                // DEVICE-ENROLL-IOS (§5.0): the enrollment affordance, right next to the fetch it enables, same
                // style, no new screen. ON by default (a fresh install that never enrolled is exactly the phone
                // that received no announcement); a build without an organizer host sends nothing either way.
                Section {
                    Toggle(Self.registerDeviceTitle, isOn: $appState.registerAnnouncementsDevice)
                        .accessibilityIdentifier("settings.registerAnnouncementsDevice")
                } header: {
                    Text("Organizer registration")
                } footer: {
                    Text(Self.registerDeviceFooter)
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
                    // FIELD-AUDIT (feat/field-permission-audit): the tester's panel, next to Developer and
                    // DEBUG-only for the same reason.
                    NavigationLink {
                        FieldReadinessView(monitor: appState.fieldReadiness)
                            .environmentObject(appState)
                    } label: {
                        Label(FieldReadinessCopy.panelTitle, systemImage: "checklist")
                    }
                    .accessibilityIdentifier("settings.fieldReadiness")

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
