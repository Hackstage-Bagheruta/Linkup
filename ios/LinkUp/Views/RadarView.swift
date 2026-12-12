import SwiftUI

struct RadarView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showingScannerSheet = false
    @State private var showingLogSheet = false
    private let maxRadarDistance: Double = 25.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusHeader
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
                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: true, compact: true)
                    .accessibilityLabel("Scan QR")

                    Button {
                        appState.refreshLogStats()
                        showingLogSheet = true
                    } label: {
                        Label("Logs", systemImage: "doc.text")
                            .labelStyle(.iconOnly)
                    }
                    .pillButton(primary: false, compact: true)
                    .accessibilityLabel("Logs")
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
            .sheet(isPresented: $showingLogSheet) {
                EventLogSheet()
                    .environmentObject(appState)
                    .luSheetChrome()
            }
        }
    }

    // MARK: - Status Strip

    private var statusHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Label {
                    Text(appState.blePoweredOn ? "Airplane-Mode BLE Active" : appState.bleStatusText)
                } icon: {
                    Image(systemName: appState.blePoweredOn ? "airplane" : "antenna.radiowaves.left.and.right.slash")
                }
                .luChip(
                    tint: appState.blePoweredOn ? LUColor.accent : LUColor.alert,
                    fill: appState.blePoweredOn ? LUColor.accentSoft : LUColor.alertSoft
                )

                Spacer()

                Label("~\(appState.hllCrowdCount) nearby", systemImage: "person.3.fill")
                    .luChip()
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
                Text("ID \(Data(appState.ownUserId.prefix(4)).hexString)")
                    .font(.caption.monospaced())
                    .foregroundStyle(LUColor.textSecondary)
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
                    let label = peer.displayName.isEmpty ? Data(peer.userId.prefix(4)).hexString : peer.displayName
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

    // MARK: - Discovered Peer List

    private var peerListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                LUHeading(lead: "", highlight: "Nearby", trail: "Peers (\(appState.discoveredPeers.count))")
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
                    Text("Scanning for LinkUp devices over Bluetooth…")
                        .font(.subheadline)
                        .foregroundStyle(LUColor.textSecondary)
                        .multilineTextAlignment(.center)
                    Text("Keep the app in the foreground. Works with Airplane Mode ON and Bluetooth ON.")
                        .font(.caption)
                        .foregroundStyle(LUColor.textTertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, LUSpacing.s)
                .glassCard()
            } else {
                ForEach(appState.discoveredPeers) { peer in
                    peerRow(peer)
                }
            }
        }
    }

    private func peerRow(_ peer: RadarPeer) -> some View {
        let isPaired = appState.isPaired(peer.userId)
        let shortId = Data(peer.userId.prefix(4)).hexString
        let label = peer.displayName.isEmpty ? shortId : peer.displayName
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
                        Text("Paired")
                            .luChip(tint: LUColor.violet, fill: LUColor.violetSoft)
                    }
                }

                if trace.isEmpty {
                    Label("Direct BLE · \(shortId)", systemImage: "arrow.left.arrow.right")
                        .font(.caption2.monospaced())
                        .foregroundStyle(LUColor.textSecondary)
                } else {
                    Label(
                        appState.formatHopTrace(srcId: peer.userId, hopTrace: trace),
                        systemImage: "point.topleft.down.curvedto.point.bottomright.up"
                    )
                    .font(.caption2.monospaced())
                    .foregroundStyle(LUColor.accent)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(peer.proximityText)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(LUColor.textPrimary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                #if DEBUG
                // Raw dBm is developer-only (terminology.md).
                Text("\(peer.rawRSSI) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(LUColor.textSecondary)
                #endif
            }
        }
        .glassCard(padding: 14)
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

// MARK: - Offline LOG-v1 Export & Clear Sheet

private struct EventLogSheet: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    @State private var clearedNotice = false
    @State private var confirmingDeleteAllConversations = false
    @State private var deletedConversationsNotice: String?

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(appState.logByteCount), countStyle: .file)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Gate 2 Event Log (LOG-v1)") {
                    LabeledContent("Device ID", value: appState.eventLogger.deviceIdHex)
                        .font(.caption.monospaced())
                    LabeledContent("Events", value: "\(appState.logEventCount)")
                    LabeledContent("File Size", value: "\(formattedSize) / 5 MB ring")
                }

                Section {
                    ShareLink(item: appState.logFileURL) {
                        Label("Export log (.jsonl)", systemImage: "square.and.arrow.up")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }
                    .pillButton(primary: true)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                    Button(role: .destructive) {
                        appState.clearEventLog()
                        clearedNotice = true
                    } label: {
                        Label("Clear log", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }
                    .tint(LUColor.alert)

                    if clearedNotice {
                        Label("Event log cleared.", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(LUColor.accent)
                    }
                } footer: {
                    Text("100% offline export via Files, AirDrop, or USB. No network upload.")
                }

                Section {
                    Button(role: .destructive) {
                        confirmingDeleteAllConversations = true
                    } label: {
                        Label("Delete all conversations", systemImage: "trash")
                            .frame(maxWidth: .infinity)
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
                    Text("Deletes local message history only. Paired friends stay saved.")
                }
            }
            .alert("Delete all conversations?", isPresented: $confirmingDeleteAllConversations) {
                Button("Delete all", role: .destructive) {
                    let removed = appState.deleteAllConversations()
                    deletedConversationsNotice = "Deleted all local conversations (\(removed) msgs)."
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This deletes all message histories on this phone only. Paired friends stay saved.")
            }
            .navigationTitle("Event Log")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                appState.refreshLogStats()
            }
        }
    }
}
