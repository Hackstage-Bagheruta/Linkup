import SwiftUI

struct RadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingScannerSheet = false
    @State private var showingSettings = false
    @State private var orientationMode: RadarOrientationMode = .headingUp
    /// r6: friend whose card is open (tap on a point, rim point or list row).
    @State private var cardFriend: Radar6CardID?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusHeader
                    limitedModeCard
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
            .sheet(item: $cardFriend) { card in
                Radar6FriendCard(friendId: card.id) {
                    cardFriend = nil
                    appState.startFind(card.id)
                }
                .environmentObject(appState)
                .presentationDetents([.height(260)])
                .luSheetChrome()
            }
            .fullScreenCover(isPresented: Binding(
                get: { appState.findFriendId != nil },
                set: { if !$0 { appState.stopFind() } }
            )) {
                FindFriendView()
                    .environmentObject(appState)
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

    // MARK: - r6 (SPEC_CHANGE #6814): friend as a POINT

    /// Paired friends only (RADAR-4); computed on every render, so the point follows my position and heading.
    private var r6Friends: [Radar6Friend] { appState.radar6Friends() }
    private var r6Points: [Radar6Friend] { r6Friends.filter { $0.plot != nil } }

    /// Auto-zoom: smallest of 25/50/100/250 m containing the closest plotted friend.
    private var r6RangeM: Double {
        Radar6.pickRangeM(closestM: r6Points.compactMap { $0.plot?.distanceM }.min())
    }

    private func r6Angle(_ plot: Radar6.Plot) -> Double {
        orientationMode == .headingUp
            ? RadarDirectionMath.relativeBearing(targetBearingDegrees: plot.bearingDeg, deviceHeadingDegrees: appState.headingDegrees)
            : plot.bearingDeg
    }

    /// RADAR-PRECISION F2: friends whose direction cannot be known are not drawn at a bearing. They sit on the
    /// "direction unknown" marker under me, one row each, with their label.
    @ViewBuilder
    private func r6UnknownBearingView(friend: Radar6Friend, plot: Radar6.Plot, index: Int) -> some View {
        let suffix = friend.viaInternet ? " · " + Radar3Wording.viaInternet : ""
        let text = "\(friend.name) · \(plot.label) · direction unknown\(suffix)"
        Button {
            cardFriend = Radar6CardID(id: friend.id)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(LUColor.violet)
                Text(text)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(LUColor.surface1.opacity(0.9), in: Capsule())
        }
        .buttonStyle(.plain)
        .offset(y: CGFloat(22 + index * 18))
        .accessibilityLabel(text)
        .accessibilityHint("Show card")
        .accessibilityIdentifier("radar.unknownBearing.\(friend.id.hexString)")
    }

    @ViewBuilder
    private func r6PointView(friend: Radar6Friend, plot: Radar6.Plot, rangeM: Double, maxPlotRadius: CGFloat) -> some View {
        let screen = Radar6.screenRadius(distanceM: plot.distanceM, rangeM: rangeM, maxRadius: Double(maxPlotRadius))
        let radians = r6Angle(plot) * .pi / 180
        let x = CGFloat(screen.radius * sin(radians))
        let y = CGFloat(-screen.radius * cos(radians))
        let haloPx = CGFloat(min(Double(maxPlotRadius), plot.haloM / rangeM * Double(maxPlotRadius)))
        let haloOpacity = plot.precision == .closeBy ? 0.15 : 0.18
        let distanceText = screen.clamped ? "\(Int(plot.distanceM.rounded())) m" : plot.label
        let suffix = friend.viaInternet ? " · " + Radar3Wording.viaInternet : ""
        ZStack {
            // Halo around the POINT (never around me); faded more when the friend is "close by".
            if haloPx > 6, !screen.clamped {
                Circle()
                    .fill(LUColor.violet.opacity(haloOpacity))
                    .overlay(Circle().stroke(LUColor.violet.opacity(haloOpacity + 0.1), lineWidth: 1))
                    .frame(width: haloPx * 2, height: haloPx * 2)
                    .offset(x: x, y: y)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            Button {
                cardFriend = Radar6CardID(id: friend.id)
            } label: {
                VStack(spacing: 2) {
                    if screen.clamped {
                        // Beyond the range: on the rim, with a small arrow pointing outwards.
                        Image(systemName: "arrowtriangle.up.fill")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(LUColor.violet)
                            .rotationEffect(.degrees(r6Angle(plot)))
                    }
                    Circle()
                        .fill(LUColor.violet)
                        .frame(width: 12, height: 12)
                        .overlay(Circle().stroke(LUColor.background, lineWidth: 1.5))
                    Text("\(friend.name) · \(distanceText)\(suffix)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(LUColor.textPrimary)
                        .lineLimit(1)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(LUColor.surface1.opacity(0.9), in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .offset(x: x, y: y)
            .accessibilityLabel("\(friend.name), \(distanceText)\(suffix)")
            .accessibilityHint("Show card")
            .accessibilityIdentifier("radar.point.\(friend.id.hexString)")
        }
    }

    /// r6 rule 4: friends seen only over Bluetooth (no GPS / UWB) are listed, never drawn as a ring.
    @ViewBuilder
    private var r6NoDirectionList: some View {
        let list = r6Friends.filter { $0.plot == nil }
        if !list.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(list, id: \.id) { friend in
                    Button {
                        cardFriend = Radar6CardID(id: friend.id)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "dot.radiowaves.left.and.right")
                                .font(.caption2)
                                .foregroundStyle(LUColor.violet)
                            Text(friend.name)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(LUColor.textPrimary)
                            Text(Radar6.listLabel(rssiDistanceM: friend.rssiDistanceM))
                                .font(.caption2)
                                .foregroundStyle(LUColor.textSecondary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(LUColor.textTertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("radar.nodir.\(friend.id.hexString)")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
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
                let rangeM = r6RangeM

                ZStack {
                    // Concentric distance rings, on the SAME scale as the points (RADAR-PRECISION F3: a friend at
                    // the range is drawn exactly on the outer ring, not 12 % inside it).
                    ForEach([0.33, 0.66, 1.0], id: \.self) { fraction in
                        Circle()
                            .stroke(LUColor.accent.opacity(fraction == 1.0 ? 0.55 : 0.32), lineWidth: 1)
                            .frame(width: 2 * maxPlotRadius * fraction, height: 2 * maxPlotRadius * fraction)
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

                    // Ring distance labels (r6 auto-zoom: 25 / 50 / 100 / 250 m)
                    ForEach([0.33, 0.66, 1.0], id: \.self) { fraction in
                        Text("\(Int((rangeM * fraction).rounded()))m")
                            .font(.system(size: 9, design: .monospaced))
                            .foregroundStyle(LUColor.textTertiary)
                            .offset(x: 18, y: -maxPlotRadius * fraction + 6)
                    }
                    .accessibilityIdentifier("radar.range")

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

                    // r6 (9ba33e47): every friend with a GPS / UWB fix is a POINT with a halo around the point.
                    ForEach(r6Points.filter { $0.plot?.bearingKnown == true }, id: \.id) { friend in
                        if let plot = friend.plot {
                            r6PointView(friend: friend, plot: plot, rangeM: rangeM, maxPlotRadius: maxPlotRadius)
                        }
                    }
                    // F2: no bearing → the centre "direction unknown" marker, never a guessed direction.
                    let unknown = r6Points.filter { $0.plot?.bearingKnown == false }
                    ForEach(Array(unknown.enumerated()), id: \.element.id) { index, friend in
                        if let plot = friend.plot {
                            r6UnknownBearingView(friend: friend, plot: plot, index: index)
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

            r6NoDirectionList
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
                // CAL-2 band words; never a sub-5 m RSSI number (RADAR-PRECISION N1): "Close by" / "Nearby" / "Far".
                Text(Radar6.peerRowText(proximityText: peer.proximityText, rssiDistanceM: peer.estimatedMeters))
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
