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
            .navigationTitle("Radar")
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        appState.refreshLogStats()
                        showingLogSheet = true
                    } label: {
                        Label("Logs", systemImage: "doc.text")
                    }
                }

                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 4) {
                        Image(systemName: "location.north.fill")
                            .rotationEffect(.degrees(-appState.headingDegrees))
                            .foregroundStyle(.tint)
                        Text(cardinalDirection(for: appState.headingDegrees))
                            .font(.caption.monospacedDigit().bold())
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingLogSheet) {
                EventLogSheet()
                    .environmentObject(appState)
            }
        }
    }

    // MARK: - Status Strip

    private var statusHeader: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Label {
                    Text(appState.blePoweredOn ? "Airplane-Mode BLE Active" : appState.bleStatusText)
                        .font(.caption.weight(.semibold))
                } icon: {
                    Image(systemName: appState.blePoweredOn ? "airplane" : "antenna.radiowaves.left.and.right.slash")
                        .foregroundStyle(appState.blePoweredOn ? .green : .orange)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background((appState.blePoweredOn ? Color.green : Color.orange).opacity(0.14), in: Capsule())

                Spacer()

                Label("~\(appState.hllCrowdCount) nearby", systemImage: "person.3.fill")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.blue.opacity(0.14), in: Capsule())
                    .foregroundStyle(.blue)
            }

            HStack {
                Text("Me: \(appState.displayName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("ID \(Data(appState.ownUserId.prefix(4)).hexString)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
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
                        .stroke(Color.accentColor.opacity(0.28), lineWidth: 1)
                        .frame(width: size * fraction, height: size * fraction)
                }

                // Crosshair axes rotated by device compass heading
                ZStack {
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.15))
                        .frame(width: 1, height: size)
                    Rectangle()
                        .fill(Color.accentColor.opacity(0.15))
                        .frame(width: size, height: 1)

                    Text("N")
                        .font(.caption2.bold())
                        .foregroundStyle(.red)
                        .offset(y: -radius + 10)
                    Text("S")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                        .offset(y: radius - 10)
                    Text("E")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                        .offset(x: radius - 10)
                    Text("W")
                        .font(.caption2.bold())
                        .foregroundStyle(.secondary)
                        .offset(x: -radius + 10)
                }
                .rotationEffect(.degrees(-appState.headingDegrees))
                .animation(.easeOut(duration: 0.2), value: appState.headingDegrees)

                // Ring distance labels
                Text("5m")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .offset(x: 16, y: -radius * 0.33)
                Text("12m")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .offset(x: 18, y: -radius * 0.66)
                Text("25m")
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .offset(x: 18, y: -radius + 22)

                // Center dot (me)
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().stroke(Color.white, lineWidth: 2))

                // Discovered peer blips
                ForEach(appState.discoveredPeers) { peer in
                    let point = radarOffset(for: peer, maxRadius: radius - 18)
                    let isPaired = appState.isPaired(peer.userId)
                    let label = peer.displayName.isEmpty ? Data(peer.userId.prefix(4)).hexString : peer.displayName
                    VStack(spacing: 2) {
                        Circle()
                            .fill(isPaired ? Color.green : Color.orange)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().stroke(Color.white, lineWidth: 1.5))
                        Text(label)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .offset(x: point.x, y: point.y)
                }
            }
            .frame(width: size, height: size)
            .frame(maxWidth: .infinity)
        }
        .frame(height: 300)
        .padding(.vertical, 6)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 20))
    }

    // MARK: - Discovered Peer List

    private var peerListSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Nearby Peers (\(appState.discoveredPeers.count))")
                    .font(.headline)
                Spacer()
                Text("\(Int(appState.headingDegrees.rounded()))° \(cardinalDirection(for: appState.headingDegrees))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if appState.discoveredPeers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("Scanning for LinkUp devices over Bluetooth…")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Keep the app in the foreground. Works with Airplane Mode ON and Bluetooth ON.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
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
                .fill(isPaired ? Color.green : Color.orange)
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(label)
                        .font(.subheadline.weight(.semibold))
                    if isPaired {
                        Text("Paired")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }

                if trace.isEmpty {
                    Label("Direct BLE · \(shortId)", systemImage: "arrow.left.arrow.right")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    Label(
                        appState.formatHopTrace(srcId: peer.userId, hopTrace: trace),
                        systemImage: "point.topleft.down.curvedto.point.bottomright.up"
                    )
                    .font(.caption2.monospaced())
                    .foregroundStyle(.blue)
                }
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(String(format: "%.1f m", peer.estimatedMeters))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                Text("\(peer.rawRSSI) dBm")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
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
                    .buttonStyle(.borderedProminent)
                    .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))

                    Button(role: .destructive) {
                        appState.clearEventLog()
                        clearedNotice = true
                    } label: {
                        Label("Clear log", systemImage: "trash")
                            .frame(maxWidth: .infinity)
                    }

                    if clearedNotice {
                        Label("Event log cleared.", systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(.green)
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
                            .foregroundStyle(.green)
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
