import SwiftUI

struct BroadcastsView: View {
    private enum StagesViewMode: String, CaseIterable, Identifiable {
        case list = "List"
        case map = "Map"

        var id: String { rawValue }
    }

    @EnvironmentObject private var appState: AppState
    @State private var viewMode: StagesViewMode = .list
    @State private var showingKeySheet = false
    @State private var showingScannerSheet = false

    var body: some View {
        NavigationStack(path: $appState.stagesNavigationPath) {
            VStack(spacing: 0) {
                Picker("View", selection: $viewMode) {
                    ForEach(StagesViewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, LUSpacing.xs)
                .padding(.bottom, 8)

                switch viewMode {
                case .list:
                    listContent
                case .map:
                    FestivalMapView()
                        .environmentObject(appState)
                }
            }
            .background(LUColor.background.ignoresSafeArea())
            .navigationTitle("ALERTS")
            .navigationBarTitleDisplayMode(viewMode == .map ? .inline : .large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: true, compact: true)
                    .accessibilityLabel("Scan code")

                    Button {
                        showingKeySheet = true
                    } label: {
                        Label("Organizer", systemImage: "key.fill")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: false, compact: true)
                    .accessibilityLabel("Organizer")
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingKeySheet) {
                QRPairingSheet()
                    .environmentObject(appState)
                    .luSheetChrome()
            }
            // MEET-1 "Open on map": show the map; FestivalMapView focuses the camera and clears the request.
            .onAppear {
                if appState.mapFocusRequest != nil { viewMode = .map }
            }
            .onChange(of: appState.mapFocusRequest) { request in
                if request != nil { viewMode = .map }
            }
            .navigationDestination(for: StagesDestination.self) { destination in
                switch destination {
                case .announcements:
                    AnnouncementsView()
                        .environmentObject(appState)
                }
            }
        }
    }

    private var listContent: some View {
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

                announcementsEntryCard
            }
            .padding(.horizontal)
            .padding(.vertical, LUSpacing.s)
        }
    }

    // MARK: - Dedicated Announcements Entry Card (LOW-5)

    private var announcementsEntryCard: some View {
        NavigationLink(value: StagesDestination.announcements) {
            HStack(spacing: 12) {
                Image(systemName: "megaphone.fill")
                    .font(.title3.weight(.bold))
                    // REDESIGN-3: coral only while something is unread (urgency), green otherwise.
                    .foregroundStyle(appState.unreadAnnouncementsCount > 0 ? LUColor.alert : LUColor.accent)
                    .frame(width: 36, height: 36)
                    .background(
                        appState.unreadAnnouncementsCount > 0 ? LUColor.alertSoft : LUColor.accentSoft,
                        in: Circle()
                    )

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Announcements")
                            .font(LUFont.cardTitle)
                            .textCase(.uppercase)
                            .foregroundStyle(LUColor.textPrimary)

                        if appState.unreadAnnouncementsCount > 0 {
                            Text("\(appState.unreadAnnouncementsCount) NEW")
                                .font(LUFont.chip)
                                .textCase(.uppercase)
                                .foregroundStyle(LUColor.onAccent)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(LUColor.alert, in: Capsule())
                        } else if !appState.organizerAlerts.isEmpty {
                            Text("\(appState.organizerAlerts.count)")
                                .luChip()
                        }
                    }

                    if let latest = appState.organizerAlerts.first {
                        Text(latest.text)
                            .font(LUFont.secondary)
                            .foregroundStyle(LUColor.textSecondary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)

                        // 30f6662a: no key label / key id on release screens.
                        Text("\(ReleaseWording.fromOrganizers) · \(latest.createdAt.formatted(date: .omitted, time: .shortened))")
                            .font(LUFont.mono)
                            .foregroundStyle(LUColor.textTertiary)
                    } else {
                        Text("Official announcements")
                            .font(LUFont.secondary)
                            .foregroundStyle(LUColor.textSecondary)
                    }
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(LUColor.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(padding: 14)
            .overlay(alignment: .leading) {
                if appState.unreadAnnouncementsCount > 0 {
                    Capsule()
                        .fill(LUColor.alert)
                        .frame(width: 3)
                        .padding(.vertical, 16)
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            appState.unreadAnnouncementsCount > 0
                ? "Announcements, \(appState.unreadAnnouncementsCount) unread"
                : "Announcements"
        )
    }
}

// MARK: - Reusable Stage Card View (Offline 3D Map Sheet)

struct StageCardView: View {
    let stage: StageUpdateRecord
    /// CAL-1 range from the live app state, used when the stored stage record has none.
    let fallbackPeopleRange: String?
    var showVerifiedBadge: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stage.stage)
                    .font(LUFont.cardTitle)
                    .textCase(.uppercase)
                    .foregroundStyle(LUColor.textPrimary)
                Spacer()
            }

            if showVerifiedBadge {
                Label("Official stage update", systemImage: "checkmark.seal.fill")
                    .luChip(tint: LUColor.accent, fill: LUColor.accentSoft)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    (Text("Now ").foregroundColor(LUColor.textSecondary)
                        + Text(stage.act).foregroundColor(LUColor.textPrimary))
                        .font(.subheadline.weight(.semibold))
                    if let nextAct = stage.next, !nextAct.isEmpty {
                        (Text("▼ ").foregroundColor(LUColor.accent)
                            + Text("Next: \(nextAct)").foregroundColor(LUColor.textSecondary))
                            .font(.caption)
                    }
                }
                Spacer()
            }
        }
    }
}
