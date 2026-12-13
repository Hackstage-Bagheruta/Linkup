import SwiftUI

struct RadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingScannerSheet = false
    @State private var showingSettings = false
    /// r6: friend whose card is open (tap on a list row).
    @State private var cardFriend: Radar6CardID?
    /// COMPASS tab: the Find screen is hidden ("Back to Compass") while its Find keeps running; the dial reopens it.
    @State private var findMinimized = false
    /// Recent one-tap location requests sent from the Compass friend list (friendId -> timestamp).
    @State private var requestedPins: [Data: Date] = [:]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // COMPASS tab (human lead 2026-12-13): the dial sits where the radar circle used to be.
                    CompassDialView {
                        // FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6): opening the Compass tab's Find
                        // surface re-enters the SAME consent + gate path the friend card's Find button uses. Revealing
                        // the Find screen used to be the only thing this did, so a session whose NI start was refused
                        // at open time (or died since) was never re-attempted from here — the Compass tab could sit
                        // on an open Find with no ranging behind it, and the peer's token requests went unanswered.
                        findMinimized = false
                        appState.ensureFindRanging()
                    }
                    limitedModeCard
                    // FIELD-AUDIT (feat/field-permission-audit): one compact, non-blocking row naming the
                    // capability that is silently missing (Motion & Fitness first). Inline, not an overlay: the
                    // dial, the list and the radar keep working underneath it.
                    FieldReadinessBannerView()
                    if appState.bluetoothAvailability.showsPersistentWarning {
                        BluetoothStatusBanner(availability: appState.bluetoothAvailability)
                    }
                    friendsSection
                }
                .padding()
            }
            .luScreenBackground()
            .navigationTitle("COMPASS")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan code", systemImage: "qrcode.viewfinder")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: true, compact: true)
                    .accessibilityLabel("Scan code")

                    // 30f6662a: Settings (release). The event log moved to the debug-only Developer area.
                    Button {
                        showingSettings = true
                    } label: {
                        Label("Settings", systemImage: "gearshape.fill")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: false, compact: true)
                    .accessibilityLabel("Settings")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 4) {
                        Image(systemName: "location.north.fill")
                            // FIND-COMPASS-WRAP-UI (cf58ecdf): a heading arrow turns against `-heading`, and
                            // `heading` is wrapped into [0,360), so the sign flip makes 359 -> 1 a 358-degree
                            // animation. Shortest arc: `-heading` moves by 2 degrees across the crossing.
                            .shortestArcRotation(-ShortestArc.normalize180(appState.headingDegrees))
                            .foregroundStyle(LUColor.accent)
                        Text(cardinalDirection(for: appState.headingDegrees))
                            .font(.caption.monospacedDigit().bold())
                            .foregroundStyle(LUColor.textPrimary)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(LUColor.glassFill, in: Capsule())
                    .overlay(Capsule().strokeBorder(LUColor.glassStroke, lineWidth: 1))
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingSettings) {
                SettingsView()
                    .environmentObject(appState)
                    .luSheetChrome()
            }
            .sheet(item: $cardFriend) { card in
                Radar6FriendCard(friendId: card.id) {
                    cardFriend = nil
                    openFind(card.id)
                }
                .environmentObject(appState)
                .presentationDetents([.height(260)])
                .luSheetChrome()
            }
            .fullScreenCover(isPresented: Binding(
                get: { appState.findFriendId != nil && !findMinimized },
                set: { if !$0 && !findMinimized { appState.stopFind() } }
            )) {
                FindFriendView(onMinimize: { findMinimized = true })
                    .environmentObject(appState)
            }
            .onChange(of: appState.findFriendId) { _ in
                // A new Find (or its end) always starts with the Find screen visible.
                findMinimized = false
            }
            // RADAR-3: the radar is on screen (proximity sends faster and asks friends for theirs).
            .onAppear {
                appState.setRadarVisible(true)
                appState.setUWBVisibleOnRadar(true)
            }
            .onDisappear {
                appState.setRadarVisible(false)
                // r6: the Find cover may hide the radar; its NI session is owned by Find, not the radar.
                if appState.findFriendId == nil { appState.setUWBVisibleOnRadar(false) }
            }
            .alert(
                Radar3Wording.promptTitle,
                isPresented: Binding(
                    get: { appState.radar3SharePromptPending },
                    set: { if !$0 && appState.radar3SharePromptPending { appState.answerRadar3SharePrompt(share: false) } }
                )
            ) {
                Button("Share") { appState.answerRadar3SharePrompt(share: true) }
                Button("Not now", role: .cancel) { appState.answerRadar3SharePrompt(share: false) }
            } message: {
                Text(Radar3Wording.promptMessage)
            }
        }
    }

    // MARK: - Concentric Proximity Radar

    // MARK: - FIND-COMPASS (a72003be): friend list + Find (the multi-friend radar canvas is gone)

    /// One row of the list: every paired friend, nearby ones (r6 point or Bluetooth row) first.
    private struct FriendRow: Identifiable {
        let id: Data
        let name: String
        /// nil → the friend is not nearby right now (no fix, no Bluetooth).
        let friend: Radar6Friend?
    }

    private func friendRows(now: Date) -> [FriendRow] {
        let nearby = appState.radar6Friends(now: now)
        let nearbyIds = Set(nearby.map(\.id))
        let away = appState.pairedFriends
            .filter { !nearbyIds.contains($0.id) }
            .map { FriendRow(id: $0.id, name: $0.displayName.isEmpty ? "Friend" : $0.displayName, friend: nil) }
            .sorted { ($0.name.lowercased(), $0.id.hexString) < ($1.name.lowercased(), $1.id.hexString) }
        return nearby.map { FriendRow(id: $0.id, name: $0.name, friend: $0) } + away
    }

    /// Honest distance label (F3): the r6 plot label, the `r6ListLabel` row text, or "Not nearby right now".
    private func distanceText(_ row: FriendRow) -> String {
        guard let friend = row.friend else { return Radar6Wording.notNearby }
        let suffix = friend.viaInternet ? " · " + Radar3Wording.viaInternet : ""
        return Radar6Wording.cardDistance(friend) + suffix
    }

    private var friendsSection: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let rows = friendRows(now: context.date)
            VStack(alignment: .leading, spacing: 10) {
                LUHeading(lead: "", highlight: "Friends", trail: "(\(rows.count))")

                if rows.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "person.2.fill")
                            .font(.title2)
                            .foregroundStyle(LUColor.accent)
                        Text("No friends yet")
                            .font(.subheadline)
                            .foregroundStyle(LUColor.textSecondary)
                        Text("Scan a friend's code to pair, then tap Find to see where they are.")
                            .font(.caption)
                            .foregroundStyle(LUColor.textTertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, LUSpacing.s)
                    .glassCard()
                    .accessibilityIdentifier("radar.friends.empty")
                } else {
                    ForEach(rows) { row in
                        friendRow(row, now: context.date)
                    }
                }

                if appState.radar3NeedsAlwaysHint {
                    HStack(spacing: 6) {
                        Image(systemName: "location")
                            .font(.caption2)
                            .foregroundStyle(LUColor.textSecondary)
                        Text(Radar3Wording.alwaysHint)
                            .font(.caption2)
                            .foregroundStyle(LUColor.textSecondary)
                            .accessibilityIdentifier("radar.alwaysHint")
                    }
                }
            }
        }
    }

    private func pinLine(_ friendId: Data, now: Date) -> String? {
        guard let pin = appState.latestFreshPin(from: friendId, now: now) else { return nil }
        let nav = appState.directPinNav(to: pin, now: now)
        var parts = ["Pin"]
        if let d = nav.distanceM {
            parts.append("~\(PinLink.formatDistance(d)) away")
        }
        parts.append(PinLink.ageText(t: pin.t, now: now.timeIntervalSince1970))
        return parts.joined(separator: " · ")
    }

    private func friendRow(_ row: FriendRow, now: Date) -> some View {
        let hex = row.id.hexString
        let peer = appState.discoveredPeers.first { $0.userId == row.id }
        let text = distanceText(row)
        return HStack(spacing: 12) {
            Button {
                cardFriend = Radar6CardID(id: row.id)
            } label: {
                HStack(spacing: 12) {
                    Circle()
                        .fill(row.friend != nil ? LUColor.violet : LUColor.textTertiary)
                        .frame(width: 10, height: 10)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(row.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(LUColor.textPrimary)
                            if appState.showsPreciseBadge(for: row.id) {
                                Text("Precise")
                                    .luChip(tint: LUColor.accent, fill: LUColor.accent.opacity(0.16))
                                    .accessibilityIdentifier("radar.preciseBadge")
                            }
                        }
                        Text(text)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(LUColor.textSecondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .accessibilityIdentifier("radar.friend.label.\(hex)")
                        // PIN-1: the friend's latest fresh pin, if any ("Pin · 240 m away · 2 min ago").
                        if let pinLine = pinLine(row.id, now: now) {
                            Text(pinLine)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(LUColor.violet)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .accessibilityIdentifier("radar.friend.pin.\(hex)")
                        }
                        if let peer, let hint = appState.radar3Hint(for: peer) {
                            Text(Radar3Wording.hintText(hint))
                                .font(.caption2)
                                .foregroundStyle(LUColor.textSecondary)
                                .accessibilityIdentifier("radar.friendHint")
                        }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            .accessibilityLabel([row.name, text, pinLine(row.id, now: now)].compactMap { $0 }.joined(separator: ", "))
            .accessibilityHint("Show card")
            .accessibilityIdentifier("radar.friend.\(hex)")

            VStack(alignment: .trailing, spacing: 6) {
                if appState.latestFreshPin(from: row.id, now: now) == nil,
                   let paired = appState.pairedFriends.first(where: { $0.id == row.id }) {
                    let recentlyRequested = requestedPins[row.id].map { now.timeIntervalSince($0) < 10 } ?? false
                    Button {
                        if appState.sendPinRequest(to: paired) {
                            requestedPins[row.id] = now
                        }
                    } label: {
                        Label(
                            recentlyRequested ? "Requested" : "Request",
                            systemImage: recentlyRequested ? "checkmark" : "location.magnifyingglass"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(recentlyRequested ? LUColor.accent : LUColor.violet)
                    .disabled(recentlyRequested)
                    .accessibilityIdentifier("radar.request.\(hex)")
                }
                if appState.canOfferPrecisionUWB(for: row.id) {
                    let active = appState.isPrecisionUWBActive(for: row.id)
                    Button {
                        appState.togglePrecisionUWB(for: row.id)
                    } label: {
                        Label(
                            active ? "Stop Precise" : "Precise UWB",
                            systemImage: active ? "dot.radiowaves.left.and.right" : "location.north.circle"
                        )
                        .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(active ? LUColor.accent : LUColor.violet)
                    .accessibilityIdentifier("radar.uwbToggle")
                }
                // One friend at a time: startFind closes any other Find first.
                Button {
                    openFind(row.id)
                } label: {
                    Label("Find", systemImage: "location.north.line.fill")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.borderedProminent)
                .tint(LUColor.violet)
                .accessibilityLabel("Find \(row.name)")
                .accessibilityIdentifier("radar.find.\(hex)")
            }
        }
        .glassCard(padding: 14)
    }

    /// P1 permission onboarding (11a6cd45, audit be1b09e0 §5.3): "Not now" on step 2 — or a denial — leaves the
    /// app fully navigable (stages, offline map, saved chats, My QR) with the transport off. This is the way back
    /// in: "Enable Bluetooth" starts the managers (and the one OS prompt) without leaving the radar.
    @ViewBuilder
    private var limitedModeCard: some View {
        if appState.limitedMode, !appState.bluetoothAvailability.showsPersistentWarning {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: "antenna.radiowaves.left.and.right.slash")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LUColor.violet)
                    Text(PermissionCopy.limitedModeTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LUColor.textPrimary)
                    Spacer(minLength: 0)
                    Text(PermissionCopy.limitedModeBadge)
                        .font(LUFont.chip)
                        .textCase(.uppercase)
                        .foregroundStyle(LUColor.textSecondary)
                }
                Text(PermissionCopy.limitedModeBody)
                    .font(.caption2)
                    .foregroundStyle(LUColor.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    appState.enableBluetoothFromLimitedMode()
                } label: {
                    Text(PermissionCopy.limitedModeEnable)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(LUColor.accent)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("radar.limitedMode.enable")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(LUColor.surface1, in: RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: LURadius.inner, style: .continuous)
                    .strokeBorder(LUColor.glassStroke, lineWidth: 1)
            )
            .accessibilityIdentifier("radar.limitedMode")
        }
    }

    // MARK: - Helpers

    /// One friend at a time: startFind closes any other Find first; the Find screen is always shown.
    private func openFind(_ id: Data) {
        findMinimized = false
        appState.startFind(id)
    }

    private func cardinalDirection(for degrees: Double) -> String {
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let normalized = RadarDirectionMath.normalizeDegrees(degrees)
        let idx = Int((normalized + 22.5) / 45.0) % 8
        return directions[idx]
    }
}

/// RADAR-4 (123f37f3, human lead 2026-12-12: "I only want to see my friends' location"): what the radar
/// plots. Unpaired LinkUp phones never reach the dots, the dashed rings, the RADAR-1b slots or the "?" hint.
struct RadarPlotEntries {
    let evaluated: [(peer: RadarPeer, plot: RadarFriendPlot)]
    /// Ring-only friends in slot order (name, then user_id), so slots are spread over friends only.
    let ringOnly: [(peer: RadarPeer, distanceMeters: Double)]

    var hasRingOnly: Bool { !ringOnly.isEmpty }

    static func friends(_ peers: [RadarPeer], isPaired: (Data) -> Bool) -> [RadarPeer] {
        peers.filter { isPaired($0.userId) }
    }

    static func make(
        peers: [RadarPeer],
        isPaired: (Data) -> Bool,
        plot: (RadarPeer) -> RadarFriendPlot
    ) -> RadarPlotEntries {
        let evaluated = friends(peers, isPaired: isPaired).map { (peer: $0, plot: plot($0)) }
        let ringOnly = evaluated
            .compactMap { entry -> (peer: RadarPeer, distanceMeters: Double)? in
                guard case let .distanceRingOnly(distanceMeters) = entry.plot else { return nil }
                return (peer: entry.peer, distanceMeters: distanceMeters)
            }
            .sorted { lhs, rhs in
                let lhsName = lhs.peer.displayName.lowercased()
                let rhsName = rhs.peer.displayName.lowercased()
                if lhsName != rhsName { return lhsName < rhsName }
                return lhs.peer.userId.hexString < rhs.peer.userId.hexString
            }
        return RadarPlotEntries(evaluated: evaluated, ringOnly: ringOnly)
    }
}

/// RADAR-3 user-facing text (docs/spec/RADAR-3.md §3).
enum Radar3Wording {
    static let toggleTitle = "Share my position with friends nearby"
    static let promptTitle = "Show your direction to friends nearby?"
    static let promptMessage = "While a paired friend is close (Bluetooth range), your phones exchange encrypted positions so each of you sees the other's direction on Compass. Never on the map, never stored, never sent to anyone else."
    static let rePairHint = "Re-pair (scan the code again) to see the direction"
    static let gpsImpreciseHint = "GPS imprecise here"
    /// r5: shown before the name of a friend whose direction is approximate (uncertainty wedge).
    static let approximatePrefix = "~ "
    /// r5: sharing ON without "Always" (never requested automatically).
    /// NET-LOC (§6): a friend drawn from the internet mailbox.
    static let viaInternet = "via internet"
    static func viaInternetAge(_ seconds: UInt32) -> String { "via internet · \(seconds) s" }
    static let alwaysHint = "To stay visible with the screen off: Settings > Location > Always"
    static func hintText(_ hint: Radar3.RadarHint) -> String {
        switch hint {
        case .rePair: return rePairHint
        case .gpsImprecise: return gpsImpreciseHint
        }
    }
    static let settingsFooter = "Only paired friends nearby, end-to-end encrypted, shown on their Compass only (never on the map, never stored). In the background this works only if you already allowed location \"Always\" in iOS Settings; otherwise only while LinkUp is open."
}
