import SwiftUI

struct RadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingScannerSheet = false
    @State private var showingSettings = false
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

    private var radarScope: some View {
        GeometryReader { proxy in
            let size = min(proxy.size.width, 300)
            let radius = size / 2

            ZStack {
                // Concentric distance rings (5m, 12m, 25m)
                ForEach([0.33, 0.66, 1.0], id: \.self) { fraction in
                    Circle()
                        .stroke(LUColor.accent.opacity(fraction == 1.0 ? 0.55 : 0.32), lineWidth: 1)
                        .frame(width: size * fraction, height: size * fraction)
                }

                // Crosshair axes rotated by device compass heading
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
                .rotationEffect(.degrees(-appState.headingDegrees))
                .animation(.easeOut(duration: 0.2), value: appState.headingDegrees)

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

                // Center dot (me)
                Circle()
                    .fill(LUColor.accent)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(LUColor.background, lineWidth: 2))
                    .shadow(color: LUColor.accent.opacity(0.8), radius: 6)

                // Discovered peer blips
                ForEach(appState.discoveredPeers) { peer in
                    let point = radarOffset(for: peer, maxRadius: radius - 18)
                    let isPaired = appState.isPaired(peer.userId)
                    let label = peer.displayName.isEmpty ? "LinkUp phone" : peer.displayName
                    VStack(spacing: 2) {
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
                    }
                    .offset(x: point.x, y: point.y)
                }
            }
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 300)
        .padding(.vertical, 6)
        .background(LUColor.background, in: RoundedRectangle(cornerRadius: LURadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: LURadius.card, style: .continuous)
                .strokeBorder(LUColor.glassStroke, lineWidth: 1)
        )
    }

    // MARK: - Friends nearby / Phones nearby (30f6662a: never "peer")

    private var friendsNearby: [RadarPeer] {
        appState.discoveredPeers.filter { appState.isPaired($0.userId) }
    }

    private var phonesNearby: [RadarPeer] {
        appState.discoveredPeers.filter { !appState.isPaired($0.userId) }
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

                if !phonesNearby.isEmpty {
                    LUHeading(lead: "", highlight: "Phones", trail: "nearby (\(phonesNearby.count))")
                        .padding(.top, LUSpacing.xs)
                    ForEach(phonesNearby) { peer in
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

    // MARK: - Helpers

    private func radarOffset(for peer: RadarPeer, maxRadius: CGFloat) -> CGPoint {
        let clamped = min(max(peer.estimatedMeters, 0.5), maxRadarDistance)
        let normalized = CGFloat(clamped / maxRadarDistance)
        let r = max(22, normalized * maxRadius)

        // Deterministic base bearing from userId, adjusted by live compass heading
        let hashByte = peer.userId.first ?? 0
        let baseDegrees = Double(hashByte) / 255.0 * 360.0
        let relativeRadians = (baseDegrees - appState.headingDegrees) * .pi / 180.0
        return CGPoint(
            x: r * CGFloat(sin(relativeRadians)),
            y: -r * CGFloat(cos(relativeRadians))
        )
    }

    private func cardinalDirection(for degrees: Double) -> String {
        let directions = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        let normalized = (degrees.truncatingRemainder(dividingBy: 360) + 360).truncatingRemainder(dividingBy: 360)
        let idx = Int((normalized + 22.5) / 45.0) % 8
        return directions[idx]
    }
}
