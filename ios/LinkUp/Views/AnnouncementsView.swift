import SwiftUI

/// Dedicated full-page destination for verified signed organizer announcements (LOW-5).
/// Pushed from `BroadcastsView` (`Stages` tab) to preserve the 3-tab layout.
struct AnnouncementsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingComposeSheet = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: LUSpacing.l) {
                if let banner = appState.statusBanner {
                    Label(banner, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(LUColor.accent)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassCard(padding: 12)
                }

                if let error = appState.errorMessage {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(LUColor.alert)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassCard(padding: 12)
                }

                notificationStatusBar

                // ORG-IOS: a priority-2 announcement (BLE or HTTPS, verified either way) is impossible to miss: it
                // sits above the feed until dismissed, and stays in the feed afterwards.
                if let priority = appState.priorityAnnouncementBanner {
                    PriorityAnnouncementBanner(alert: priority) {
                        appState.dismissPriorityAnnouncementBanner()
                    } onOpen: {
                        appState.dismissPriorityAnnouncementBanner()
                    }
                    .accessibilityIdentifier("announcements.priorityBanner")
                }

                if let unlocked = appState.unlockedOrganizerKey {
                    organizerUnlockedBanner(unlocked)
                }

                feedSection
            }
            .padding(.horizontal)
            .padding(.vertical, LUSpacing.s)
        }
        .background(LUColor.background.ignoresSafeArea())
        .navigationTitle("ANNOUNCEMENTS")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingComposeSheet = true
                } label: {
                    Label(
                        appState.hasOrganizerSigningKey ? "Compose" : "Organizer",
                        systemImage: appState.hasOrganizerSigningKey ? "square.and.pencil" : "lock.fill"
                    )
                }
                .pillButton(primary: appState.hasOrganizerSigningKey, compact: true)
                .accessibilityLabel(appState.hasOrganizerSigningKey ? "Compose organizer announcement" : "Unlock organizer compose")
            }
        }
        .onAppear {
            appState.setViewingAnnouncements(true)
        }
        .onDisappear {
            appState.setViewingAnnouncements(false)
        }
        .sheet(isPresented: $showingComposeSheet) {
            OrganizerComposeSheet()
                .environmentObject(appState)
                .luSheetChrome()
        }
    }

    // MARK: - Notification Permission Bar

    private var notificationStatusBar: some View {
        HStack(spacing: 10) {
            switch appState.announcementNotificationStatus {
            case .authorized:
                Label("Announcement alerts on", systemImage: "bell.badge.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
            case .denied:
                // P1 (11a6cd45): a denial is not a dead end — the shared row opens the notifications pane and
                // `AppState.setAppActive` re-reads the answer on return, so banners turn on without a restart.
                PermissionSettingsRow(kind: .notifications)
                    .accessibilityIdentifier("announcements.alertsOff")
            case .notDetermined:
                Button {
                    appState.requestAnnouncementNotificationPermissionIfNeeded()
                } label: {
                    Label("Turn on announcement alerts", systemImage: "bell.fill")
                }
                .pillButton(primary: false, compact: true)
            }

            Spacer()

            Text("\(appState.organizerAlerts.count) official")
                .font(LUFont.chip)
                .textCase(.uppercase)
                .foregroundStyle(LUColor.textSecondary)
        }
    }

    // MARK: - Active Organizer Key Banner

    private func organizerUnlockedBanner(_ key: UnlockedOrganizerSigningKey) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Label("Organizer mode on", systemImage: "key.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
                Text(key.label)
                    .font(LUFont.secondary)
                    .foregroundStyle(LUColor.textPrimary)
            }

            Spacer()

            Button("Compose") {
                showingComposeSheet = true
            }
            .pillButton(primary: true, compact: true)

            Button {
                appState.lockOrganizerSigningKey()
            } label: {
                Image(systemName: "lock.fill")
            }
            .pillButton(primary: false, compact: true)
            .accessibilityLabel("Lock organizer key")
        }
        .glassCard(padding: 14)
    }

    // MARK: - Verified Feed

    private var feedSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            LUHeading(lead: "Official", highlight: "Festival", trail: "Announcements")

            if appState.organizerAlerts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("No announcements yet.")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LUColor.textPrimary)
                    Text("Official festival announcements will appear here, even without signal.")
                        .font(.caption)
                        .foregroundStyle(LUColor.textSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassCard()
                .luFeatured()
            } else {
                // REDESIGN-3: the newest announcement is this screen's one featured (pink-tinted) card.
                ForEach(Array(appState.organizerAlerts.enumerated()), id: \.element.id) { index, alert in
                    if index == 0 {
                        announcementCard(alert).luFeatured()
                    } else {
                        announcementCard(alert)
                    }
                }
            }
        }
    }

    private func announcementCard(_ alert: OrganizerBroadcast) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Label(ReleaseWording.officialBadge, systemImage: "checkmark.seal.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)

                Text(ReleaseWording.fromOrganizers)
                    .font(.caption2)
                    .foregroundStyle(LUColor.textSecondary)
                    .lineLimit(1)

                Spacer()

                Text(alert.createdAt, style: .time)
                    .font(.caption2)
                    .foregroundStyle(LUColor.textSecondary)
            }

            Text(alert.text)
                .font(LUFont.bodyEmphasis)
                .foregroundStyle(LUColor.textPrimary)

            #if DEBUG
            // Key id + hop trace: Developer detail, absent from release builds (30f6662a).
            Label(
                appState.formatOrganizerHopTrace(keyId: alert.keyId, hopTrace: alert.hopTrace),
                systemImage: "point.topleft.down.curvedto.point.bottomright.up"
            )
            .font(LUFont.mono)
            .foregroundStyle(LUColor.textSecondary)
            #endif
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassCard()
    }
}

// MARK: - Key-Gated Organizer Compose Sheet (LOW-5)

struct OrganizerComposeSheet: View {
    private enum TTLOption: UInt16, CaseIterable, Identifiable {
        case fifteenMinutes = 900
        case oneHour = 3600
        case sixHours = 21600

        var id: UInt16 { rawValue }
        var label: String {
            switch self {
            case .fifteenMinutes: return "15m"
            case .oneHour: return "1h"
            case .sixHours: return "6h"
            }
        }
    }

    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var seedHex: String = ""
    @State private var alertText: String = ""
    @State private var selectedTTL: TTLOption = .oneHour
    @State private var localError: String?

    private var trimmedUTF8ByteCount: Int {
        alertText.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count
    }

    private var developerByteCounter: String {
        #if DEBUG
        return "\(trimmedUTF8ByteCount)/\(BLEConstants.maxBcastAlertBodySize) bytes"
        #else
        return ""
        #endif
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: LUSpacing.l) {
                    if let localError {
                        Label(localError, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.alert)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .glassCard(padding: 12)
                    }

                    if let unlocked = appState.unlockedOrganizerKey {
                        composeSection(unlocked)
                    } else {
#if DEBUG
                        unlockSection
#else
                        unavailableSection
#endif
                    }
                }
                .padding()
            }
            .background(LUColor.background.ignoresSafeArea())
            .navigationTitle(appState.hasOrganizerSigningKey ? "NEW ANNOUNCEMENT" : "ORGANIZER")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Close") {
                        dismiss()
                    }
                    .foregroundStyle(LUColor.textSecondary)
                }
            }
        }
    }

    private var unlockSection: some View {
        VStack(alignment: .leading, spacing: LUSpacing.m) {
            LUHeading(lead: "Unlock", highlight: "Organizer", trail: "mode")

            Text("Only festival organizers can send official announcements. Enter your organizer key to continue.")
                .font(LUFont.secondary)
                .foregroundStyle(LUColor.textSecondary)

            VStack(alignment: .leading, spacing: 8) {
                Text("ORGANIZER KEY")
                    .font(LUFont.chip)
                    .foregroundStyle(LUColor.textSecondary)

                SecureField("Paste your organizer key…", text: $seedHex)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(LUFont.mono)
                    .foregroundStyle(LUColor.textPrimary)
                    .padding(12)
                    .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                            .stroke(LUColor.glassStroke, lineWidth: 1)
                    )
            }

            Button {
                let result = appState.unlockOrganizerSigningKey(seedHex: seedHex)
                switch result {
                case .success:
                    localError = nil
                    seedHex = ""
                case let .failure(error):
                    localError = error.userMessage
                }
            } label: {
                Label("Unlock organizer mode", systemImage: "lock.open.fill")
                    .frame(maxWidth: .infinity)
            }
            .pillButton(primary: true)
            .disabled(seedHex.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

            #if DEBUG
            // Demo test key helper: debug builds only (terminology.md §2).
            if appState.canUseDemoOrganizerTestKey1 {
                Button {
                    let result = appState.unlockOrganizerSigningKey(
                        seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex
                    )
                    switch result {
                    case .success:
                        localError = nil
                    case let .failure(error):
                        localError = error.userMessage
                    }
                } label: {
                    Label("Use Demo Test Key #1", systemImage: "key.fill")
                        .frame(maxWidth: .infinity)
                }
                .pillButton(primary: false)
            }
            #endif
        }
        .glassCard()
    }

    private var unavailableSection: some View {
        VStack(alignment: .leading, spacing: LUSpacing.m) {
            LUHeading(lead: "Organizer", highlight: "unavailable", trail: "release")
            Text("Official organizer announcements are not enabled in this build.")
                .font(LUFont.secondary)
                .foregroundStyle(LUColor.textSecondary)
        }
        .glassCard()
    }

    private func composeSection(_ key: UnlockedOrganizerSigningKey) -> some View {
        VStack(alignment: .leading, spacing: LUSpacing.m) {
            HStack {
                Label(key.label, systemImage: "checkmark.seal.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
                Spacer()
                Button("Lock") {
                    appState.lockOrganizerSigningKey()
                    localError = nil
                }
                .pillButton(primary: false, compact: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("ANNOUNCEMENT")
                        .font(LUFont.chip)
                        .foregroundStyle(LUColor.textSecondary)
                    Spacer()
                    // 30f6662a: the limit is in bytes, so release never promises a character count.
                    Text(
                        trimmedUTF8ByteCount > BLEConstants.maxBcastAlertBodySize
                            ? "Too long"
                            : developerByteCounter
                    )
                        .font(LUFont.mono)
                        .foregroundStyle(
                            trimmedUTF8ByteCount > BLEConstants.maxBcastAlertBodySize
                                ? LUColor.alert
                                : LUColor.textSecondary
                        )
                }

                TextField("e.g. Main Stage set delayed 15 min — water station open at Gate B", text: $alertText, axis: .vertical)
                    .lineLimit(3...6)
                    .foregroundStyle(LUColor.textPrimary)
                    .padding(12)
                    .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                            .stroke(LUColor.glassStroke, lineWidth: 1)
                    )
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("EXPIRES")
                    .font(LUFont.chip)
                    .foregroundStyle(LUColor.textSecondary)

                Picker("Expires", selection: $selectedTTL) {
                    ForEach(TTLOption.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
            }

            Button {
                let result = appState.sendOrganizerAnnouncement(
                    text: alertText,
                    ttlSec: selectedTTL.rawValue
                )
                switch result {
                case .success:
                    localError = nil
                    alertText = ""
                    dismiss()
                case let .failure(error):
                    localError = error.userMessage
                }
            } label: {
                Label("Send announcement", systemImage: "megaphone.fill")
                    .frame(maxWidth: .infinity)
            }
            .pillButton(primary: true)
            .disabled(trimmedUTF8ByteCount == 0 || trimmedUTF8ByteCount > BLEConstants.maxBcastAlertBodySize)
        }
        .glassCard()
    }
}
