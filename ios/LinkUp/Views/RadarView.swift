import SwiftUI

struct RadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingScannerSheet = false
    @State private var showingSettings = false
    @State private var orientationMode: RadarOrientationMode = .headingUp
    private let maxRadarDistance: Double = 25.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusHeader
                    if appState.bluetoothAvailability.showsPersistentWarning {
                        BluetoothStatusBanner(availability: appState.bluetoothAvailability)
                    }
                    radarScope
                    peerListSection
                }
                .padding()
            }
            .luScreenBackground()
            .navigationTitle("RADAR")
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
                            .rotationEffect(.degrees(-appState.headingDegrees))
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
            // RADAR-3: the radar is on screen (proximity sends faster and asks friends for theirs).
            .onAppear {
                appState.setRadarVisible(true)
                appState.setUWBVisibleOnRadar(true)
            }
            .onDisappear {
                appState.setRadarVisible(false)
                appState.setUWBVisibleOnRadar(false)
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

    // MARK: - Status Strip

    private func crowdLevelChip(_ fused: FusedCrowdLevel) -> some View {
        let color = CrowdScale.color(forLevel: fused.level)
        let label = CrowdScale.label(forLevel: fused.level)
        let place = appState.crowdStageName.map { "at \($0)" } ?? "near you"
        let source = fused.source == .organizer ? " · from organizers" : ""
        return (Text(label).foregroundColor(color) + Text(" \(place)\(source)").foregroundColor(LUColor.textSecondary))
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .luChip(tint: color, fill: color.opacity(0.16))
            .accessibilityLabel("Crowd \(place): \(label), \(fused.level) of 4\(source)")
    }

    private var statusHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Label {
                    Text(appState.blePoweredOn ? ReleaseWording.worksOffline : appState.bleStatusText)
                } icon: {
                    Image(systemName: appState.blePoweredOn ? "airplane" : "antenna.radiowaves.left.and.right.slash")
                }
                .luChip(
                    tint: appState.blePoweredOn ? LUColor.accent : LUColor.alert,
                    fill: appState.blePoweredOn ? LUColor.accentSoft : LUColor.alertSoft
                )

                Spacer()

                // CAL-1: people range over the last 2 minutes; "—" until there is enough data
                // (>= 30 s foreground scanning and >= 5 devices). Release-UX state when Bluetooth is off.
                Label(appState.crowdChipText, systemImage: "person.3.fill")
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .luChip()
                    .accessibilityLabel(
                        "\(ReleaseWording.crowdEstimateTitle): "
                            + (appState.blePoweredOn
                                ? (appState.crowdDisplay.text ?? "Not enough data yet")
                                : appState.crowdChipText)
                    )
            }

            // CAL-3: crowd level where you are (organizer level while fresh, else the close-ring estimate).
            if let fused = appState.fusedCrowdLevel {
                HStack {
                    crowdLevelChip(fused)
                    Spacer()
                }
            }

            HStack {
                // REDESIGN-3: small pink dose on the radar even with no friends nearby (you are a person).
                HStack(spacing: 4) {
                    Image(systemName: "person.crop.circle.fill")
                        .foregroundStyle(LUColor.violet)
                        .accessibilityHidden(true)
                    Text("Me: ").foregroundColor(LUColor.textSecondary)
                        + Text(appState.displayName).foregroundColor(LUColor.violet)
                }
                .font(.subheadline)
                Spacer()
                #if DEBUG
                Text("ID \(Data(appState.ownUserId.prefix(4)).hexString)")
                    .font(.caption.monospaced())
                    .foregroundStyle(LUColor.textSecondary)
                #endif
            }
        }
    }

    // MARK: - Concentric Proximity Radar

    /// RADAR-4: dots, dashed rings, RADAR-1b slots and the "?" hint all come from paired friends only.
    private var plotEntries: RadarPlotEntries {
        RadarPlotEntries.make(
            peers: appState.radarPeers,
            isPaired: { appState.isPaired($0) },
            plot: { peer in
                RadarDirectionMath.evaluate(
                    source: appState.directionSource(for: peer),
                    deviceHeadingDegrees: appState.headingDegrees
                )
            }
        )
    }

    private var orientationTogglePill: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                orientationMode = orientationMode == .headingUp ? .northUp : .headingUp
            }
        } label: {
            Label(
                orientationMode == .headingUp ? "Heading up" : "North up",
                systemImage: orientationMode == .headingUp ? "location.north.line.fill" : "safari.fill"
            )
            .font(.caption2.weight(.semibold))
            .foregroundStyle(LUColor.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(LUColor.glassFill, in: Capsule())
            .overlay(Capsule().strokeBorder(LUColor.glassStroke, lineWidth: 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            orientationMode == .headingUp
                ? "Radar orientation: Heading up"
                : "Radar orientation: North up"
        )
        .accessibilityHint("Switch between Heading up and North up")
    }

    private var radarScope: some View {
        let compassRotation = orientationMode == .headingUp ? -appState.headingDegrees : 0.0
        let coneRotation = orientationMode == .headingUp ? 0.0 : appState.headingDegrees

        return VStack(spacing: 6) {
            HStack {
                Spacer()
                orientationTogglePill
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            GeometryReader { proxy in
                let size = min(proxy.size.width, 300)
                let radius = size / 2
                let maxPlotRadius = radius - 18
                let coneDiameter = size * 0.62
                let entries = plotEntries
                let evaluatedPeers = entries.evaluated
                let ringOnlyEntries = entries.ringOnly

                ZStack {
                    // Concentric distance rings (5m, 12m, 25m)
                    ForEach([0.33, 0.66, 1.0], id: \.self) { fraction in
                        Circle()
                            .stroke(LUColor.accent.opacity(fraction == 1.0 ? 0.55 : 0.32), lineWidth: 1)
                            .frame(width: size * fraction, height: size * fraction)
                    }

                    // Crosshair axes rotated by device compass heading in Heading-up mode (fixed North in North-up mode)
                    ZStack {
                        Rectangle()
                            .fill(LUColor.accent.opacity(0.16))
                            .frame(width: 1, height: size)
                        Rectangle()
                            .fill(LUColor.accent.opacity(0.16))
                            .frame(width: size, height: 1)

                        Text("N")
                            .font(.caption2.bold())
                            .foregroundStyle(LUColor.accent)
                            .offset(y: -radius + 10)
                        Text("S")
                            .font(.caption2.bold())
                            .foregroundStyle(LUColor.textTertiary)
                            .offset(y: radius - 10)
                        Text("E")
                            .font(.caption2.bold())
                            .foregroundStyle(LUColor.textTertiary)
                            .offset(x: radius - 10)
                        Text("W")
                            .font(.caption2.bold())
                            .foregroundStyle(LUColor.textTertiary)
                            .offset(x: -radius + 10)
                    }
                    .rotationEffect(.degrees(compassRotation))

                    // Ring distance labels
                    Text("5m")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(LUColor.textTertiary)
                        .offset(x: 16, y: -radius * 0.33)
                    Text("12m")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(LUColor.textTertiary)
                        .offset(x: 18, y: -radius * 0.66)
                    Text("25m")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(LUColor.textTertiary)
                        .offset(x: 18, y: -radius + 22)

                    // Find-My-style heading cone on "Me" dot (width reflects compass accuracy)
                    HeadingConeShape(spreadDegrees: appState.headingConeSpreadDegrees)
                        .fill(
                            RadialGradient(
                                colors: [LUColor.accent.opacity(0.45), LUColor.accent.opacity(0.0)],
                                center: .center,
                                startRadius: 4,
                                endRadius: coneDiameter / 2
                            )
                        )
                        .frame(width: coneDiameter, height: coneDiameter)
                        .rotationEffect(.degrees(coneRotation))
                        .animation(.easeOut(duration: 0.2), value: appState.headingConeSpreadDegrees)
                        .allowsHitTesting(false)

                    // Center dot (me)
                    Circle()
                        .fill(LUColor.accent)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(LUColor.background, lineWidth: 2))
                        .shadow(color: LUColor.accent.opacity(0.8), radius: 6)

                    // 1. Dashed distance rings behind all dots (for .distanceRingOnly peers)
                    ForEach(ringOnlyEntries, id: \.peer.id) { entry in
                        let ringR = RadarDirectionMath.ringRadius(
                            distanceMeters: entry.distanceMeters,
                            maxDistance: maxRadarDistance,
                            maxRadius: maxPlotRadius
                        )
                        Circle()
                            .stroke(
                                LUColor.violet.opacity(0.55),
                                style: StrokeStyle(lineWidth: 1.5, dash: [5, 4])
                            )
                            .frame(width: ringR * 2, height: ringR * 2)
                            .allowsHitTesting(false)
                    }

                    // 2. Ring-only dots at deterministic, evenly spread slots (no invented bearing, not compass-rotated)
                    ForEach(Array(ringOnlyEntries.enumerated()), id: \.element.peer.id) { slotIndex, entry in
                        let peer = entry.peer
                        let label = peer.displayName.isEmpty ? "LinkUp phone" : peer.displayName
                        let point = RadarDirectionMath.unknownDirectionSlotPoint(
                            slotIndex: slotIndex,
                            totalCount: ringOnlyEntries.count,
                            distanceMeters: entry.distanceMeters,
                            maxDistance: maxRadarDistance,
                            maxRadius: maxPlotRadius
                        )
                        ringOnlyPeerBlip(peer: peer, label: label, isPaired: true)
                            .offset(x: point.x, y: point.y)
                    }

                    // 3a. r5: translucent uncertainty wedge behind approximate GPS dots
                    ForEach(evaluatedPeers, id: \.peer.id) { entry in
                        if case let .reliableBearing(absolute, relative, distance, _) = entry.plot,
                           let halfAngle = RadarDirectionMath.approximateUncertaintyDegrees(
                               for: appState.directionSource(for: entry.peer)
                           ) {
                            let r = RadarDirectionMath.ringRadius(
                                distanceMeters: distance,
                                maxDistance: maxRadarDistance,
                                maxRadius: maxPlotRadius
                            )
                            HeadingConeShape(spreadDegrees: halfAngle * 2)
                                .fill(LUColor.violet.opacity(0.18))
                                .frame(width: r * 2, height: r * 2)
                                .rotationEffect(.degrees(orientationMode == .headingUp ? relative : absolute))
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }

                    // 3. Reliable-bearing blips (UWB or GPS; "~" when approximate)
                    ForEach(evaluatedPeers, id: \.peer.id) { entry in
                        let peer = entry.peer
                        let plot = entry.plot
                        if case .reliableBearing = plot,
                           let point = RadarDirectionMath.radarPoint(
                               for: plot,
                               orientationMode: orientationMode,
                               deviceHeadingDegrees: appState.headingDegrees,
                               maxDistance: maxRadarDistance,
                               maxRadius: maxPlotRadius
                           ) {
                            let name = peer.displayName.isEmpty ? "LinkUp phone" : peer.displayName
                            let approximate = RadarDirectionMath.approximateUncertaintyDegrees(
                                for: appState.directionSource(for: peer)
                            ) != nil
                            let base = approximate ? Radar3Wording.approximatePrefix + name : name
                            let label = appState.radar3NetAgeSec[peer.userId].map { base + " · " + Radar3Wording.viaInternetAge($0) } ?? base
                            reliablePeerBlip(peer: peer, label: label, isPaired: true)
                                .offset(x: point.x, y: point.y)
                        }
                    }
                }
                .frame(width: size, height: size)
                .frame(maxWidth: .infinity)
            }
            .frame(height: 300)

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
                .padding(.horizontal, 12)
                .padding(.bottom, 4)
            }

            if plotEntries.hasRingOnly {
                HStack(spacing: 6) {
                    Image(systemName: "circle.dashed")
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                    Text(ReleaseWording.directionUnknownHint)
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 8)
            }
        }
        .padding(.bottom, 6)
        .background(LUColor.background, in: RoundedRectangle(cornerRadius: LURadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LURadius.card, style: .continuous)
                .strokeBorder(LUColor.glassStroke, lineWidth: 1)
        )
    }

    // MARK: - Friends nearby (30f6662a: never "peer"; RADAR-4: no unpaired "Phones nearby" list)

    private var friendsNearby: [RadarPeer] {
        RadarPlotEntries.friends(appState.discoveredPeers, isPaired: { appState.isPaired($0) })
    }

    private var peerListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                LUHeading(lead: "", highlight: "Friends", trail: "nearby (\(friendsNearby.count))")
                Spacer()
                Text("\(Int(appState.headingDegrees.rounded()))° \(cardinalDirection(for: appState.headingDegrees))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
            }

            if appState.discoveredPeers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(LUColor.accent)
                    Text("Looking for LinkUp phones nearby…")
                        .font(.subheadline)
                        .foregroundStyle(LUColor.textSecondary)
                        .multilineTextAlignment(.center)
                    Text("Keep LinkUp open. Works without signal, even in Airplane Mode with Bluetooth on.")
                        .font(.caption)
                        .foregroundStyle(LUColor.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, LUSpacing.s)
                .glassCard()
            } else {
                if friendsNearby.isEmpty {
                    Text("None of your friends are nearby right now.")
                        .font(.subheadline)
                        .foregroundStyle(LUColor.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .glassCard(padding: 14)
                } else {
                    ForEach(friendsNearby) { peer in
                        peerRow(peer)
                    }
                }

            }
        }
    }

    private func peerRow(_ peer: RadarPeer) -> some View {
        let isPaired = appState.isPaired(peer.userId)
        let label = peer.displayName.isEmpty ? "LinkUp phone" : peer.displayName
        let trace = appState.peerHopTraces[peer.userId] ?? []

        return HStack(spacing: 12) {
            Circle()
                .fill(isPaired ? LUColor.violet : LUColor.textSecondary)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(LUColor.textPrimary)
                    if isPaired {
                        Text("Friend")
                            .luChip(tint: LUColor.violet, fill: LUColor.violetSoft)
                    }
                    if appState.showsPreciseBadge(for: peer.userId) {
                        Text("Precise")
                            .luChip(tint: LUColor.accent, fill: LUColor.accent.opacity(0.16))
                            .accessibilityIdentifier("radar.preciseBadge")
                    }
                }

                if appState.canOfferPrecisionUWB(for: peer.userId) {
                    let active = appState.isPrecisionUWBActive(for: peer.userId)
                    Button {
                        appState.togglePrecisionUWB(for: peer.userId)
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

                if isPaired, let hint = appState.radar3Hint(for: peer) {
                    Text(Radar3Wording.hintText(hint))
                        .font(.caption2)
                        .foregroundStyle(LUColor.textSecondary)
                        .accessibilityIdentifier("radar.friendHint")
                }

                Label(
                    ReleaseWording.relayPath(relays: trace.count),
                    systemImage: trace.isEmpty ? "arrow.left.arrow.right" : "point.topleft.down.curvedto.point.bottomright.up"
                )
                .font(.caption2)
                .foregroundStyle(LUColor.textSecondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                // CAL-2 band: "Very close · About 1 m" / "Nearby" / "Far" / "Not nearby" (meters only inside Very close).
                Text(peer.proximityText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                #if DEBUG
                // Raw radio value: Developer detail, absent from release builds.
                Text("\(peer.rawRSSI) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(LUColor.textTertiary)
                #endif
            }
        }
        .glassCard(padding: 14)
        .accessibilityElement(children: .combine)
    }

    // MARK: - Radar Blips & Helpers

    private func openChatIfPaired(_ peer: RadarPeer) {
        guard appState.isPaired(peer.userId) else { return }
        appState.pendingOpenChatFriendId = peer.userId
        appState.selectedTab = .conversations
    }

    @ViewBuilder
    private func reliablePeerBlip(peer: RadarPeer, label: String, isPaired: Bool) -> some View {
        let content = VStack(spacing: 2) {
            // REDESIGN-2: paired friends (people) are violet on the green radar.
            Circle()
                .fill(isPaired ? LUColor.violet : LUColor.textSecondary)
                .frame(width: 11, height: 11)
                .overlay(Circle().stroke(LUColor.background, lineWidth: 1.5))
                // REDESIGN-3: one glow per screen (the green centre dot), so friend blips get none.
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(LUColor.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(LUColor.surface1.opacity(0.9), in: Capsule())
            if appState.showsPreciseBadge(for: peer.userId) {
                Text("Precise")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(LUColor.accent)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(LUColor.surface1.opacity(0.95), in: Capsule())
                    .accessibilityIdentifier("radar.blipPreciseBadge")
            }
        }

        if isPaired {
            Button {
                openChatIfPaired(peer)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityHint("Open chat")
        } else {
            content
        }
    }

    @ViewBuilder
    private func ringOnlyPeerBlip(peer: RadarPeer, label: String, isPaired: Bool) -> some View {
        let tint = isPaired ? LUColor.violet : LUColor.textSecondary
        let content = VStack(spacing: 2) {
            ZStack {
                Circle()
                    .fill(LUColor.background)
                    .frame(width: 16, height: 16)
                Circle()
                    .stroke(tint, style: StrokeStyle(lineWidth: 1.5, dash: [3, 2]))
                    .frame(width: 16, height: 16)
                Text("?")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(tint)
            }
            Text(label)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(LUColor.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(LUColor.surface1.opacity(0.9), in: Capsule())
            if appState.showsPreciseBadge(for: peer.userId) {
                Text("Precise")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(LUColor.accent)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(LUColor.surface1.opacity(0.95), in: Capsule())
                    .accessibilityIdentifier("radar.blipPreciseBadge")
            }
        }

        if isPaired {
            Button {
                openChatIfPaired(peer)
            } label: {
                content
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(label), direction unknown" + (appState.radar3Hint(for: peer).map { ". " + Radar3Wording.hintText($0) } ?? ""))
            .accessibilityHint("Open chat")
        } else {
            content
        }
    }

    private func cardinalDirection(for degrees: Double) -> String {
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let normalized = RadarDirectionMath.normalizeDegrees(degrees)
        let idx = Int((normalized + 22.5) / 45.0) % 8
        return directions[idx]
    }
}

/// Find-My-style wedge radiating straight up from the center; caller rotates for North-up mode.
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

private struct HeadingConeShape: Shape {
    var spreadDegrees: Double

    var animatableData: Double {
        get { spreadDegrees }
        set { spreadDegrees = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = min(rect.width, rect.height) / 2
        let halfSpread = max(10, min(170, spreadDegrees)) / 2
        var path = Path()
        path.move(to: center)
        path.addArc(
            center: center,
            radius: radius,
            startAngle: .degrees(-90 - halfSpread),
            endAngle: .degrees(-90 + halfSpread),
            clockwise: false
        )
        path.closeSubpath()
        return path
    }
}

/// RADAR-3 user-facing text (docs/spec/RADAR-3.md §3).
enum Radar3Wording {
    static let toggleTitle = "Share my position with friends nearby"
    static let promptTitle = "Show your direction to friends nearby?"
    static let promptMessage = "While a paired friend is close (Bluetooth range), your phones exchange encrypted positions so each of you sees the other's direction on the radar. Never on the map, never stored, never sent to anyone else."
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
    static let settingsFooter = "Only paired friends nearby, end-to-end encrypted, shown on their radar only (never on the map, never stored). In the background this works only if you already allowed location \"Always\" in iOS Settings; otherwise only while LinkUp is open."
}
