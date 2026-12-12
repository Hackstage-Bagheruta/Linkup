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
        NavigationStack {
            VStack(spacing: 0) {
                Picker("View", selection: $viewMode) {
                    ForEach(StagesViewMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.vertical, 8)
                .background(Color(.systemBackground))

                switch viewMode {
                case .list:
                    listContent
                case .map:
                    FestivalMapView()
                        .environmentObject(appState)
                }
            }
            .navigationTitle("Stages & Alerts")
            .navigationBarTitleDisplayMode(viewMode == .map ? .inline : .large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        showingScannerSheet = true
                    } label: {
                        Label("Scan QR", systemImage: "qrcode.viewfinder")
                    }

                    Button {
                        showingKeySheet = true
                    } label: {
                        Label("Org Key", systemImage: "key.fill")
                    }
                }
            }
            .sheet(isPresented: $showingScannerSheet) {
                QRScannerView()
                    .environmentObject(appState)
            }
            .sheet(isPresented: $showingKeySheet) {
                QRPairingSheet()
                    .environmentObject(appState)
            }
        }
    }

    private var listContent: some View {
        List {
            if let banner = appState.statusBanner {
                Section {
                    Label(banner, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.green)
                }
            }
            if let error = appState.errorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }

            stagesSection
            alertsSection
        }
        .listStyle(.insetGrouped)
    }

    // MARK: - Stages Section (§5.4)

    private var stagesSection: some View {
        Section {
            if appState.stages.isEmpty {
                Text("Waiting for signed organizer stage updates…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(appState.stages) { stage in
                    StageCardView(
                        stage: stage,
                        fallbackHLLCount: appState.hllCrowdCount,
                        showVerifiedBadge: stage.updatedAt != nil
                    )
                }
            }
        } header: {
            HStack {
                Text("Live Stages")
                Spacer()
                Label("Passive HLL: ~\(appState.hllCrowdCount)", systemImage: "waveform.path.ecg")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.blue)
            }
        } footer: {
            Text("Organizer crowd level (0–4) is shown alongside the on-device HyperLogLog passive Bluetooth count.")
        }
    }

    // MARK: - Signed Organizer Alerts Feed

    private var alertsSection: some View {
        Section("Signed Organizer Broadcasts") {
            if appState.organizerAlerts.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("No verified broadcasts received yet.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text("Ed25519-signed organizer alerts will appear here and relay up to 2 hops.")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 4)
            } else {
                ForEach(appState.organizerAlerts) { alert in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Label("Ed25519 Verified", systemImage: "checkmark.seal.fill")
                                .font(.caption2.weight(.semibold))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(Color.green.opacity(0.16), in: Capsule())
                                .foregroundStyle(.green)

                            Text("\(appState.organizerLabel(for: alert.keyId)) (#\(alert.keyId))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Spacer()

                            Text(alert.createdAt, style: .time)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }

                        Text(alert.text)
                            .font(.body)

                        Label(
                            appState.formatOrganizerHopTrace(keyId: alert.keyId, hopTrace: alert.hopTrace),
                            systemImage: "point.topleft.down.curvedto.point.bottomright.up"
                        )
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
            }
        }
    }
}

// MARK: - Reusable Stage Card View (Shared by Stages List & Offline 3D Map Sheet)

struct StageCardView: View {
    let stage: StageUpdateRecord
    let fallbackHLLCount: Int
    var showVerifiedBadge: Bool = false

    private var displayedHLL: Int {
        stage.hllCount ?? fallbackHLLCount
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(stage.stage)
                    .font(.headline)
                Spacer()
                if let queueMin = stage.queueMin {
                    Label("\(queueMin)m queue", systemImage: "clock")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(queueMin >= 15 ? .orange : .secondary)
                }
            }

            if showVerifiedBadge {
                Label("Verified STAGE_UPDATE", systemImage: "checkmark.seal.fill")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.green.opacity(0.16), in: Capsule())
                    .foregroundStyle(.green)
            }

            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Now: \(stage.act)")
                        .font(.subheadline.weight(.semibold))
                    if let nextAct = stage.next, !nextAct.isEmpty {
                        Text("Next: \(nextAct)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            HStack(spacing: 12) {
                if let crowd = stage.crowd {
                    crowdMeter(level: crowd)
                }

                Spacer()

                Label("~\(displayedHLL) HLL", systemImage: "person.3")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.blue.opacity(0.12), in: Capsule())
                    .foregroundStyle(.blue)
            }
        }
        .padding(.vertical, 4)
    }

    private func crowdMeter(level: Int) -> some View {
        let clamped = min(max(level, 0), 4)
        return HStack(spacing: 4) {
            ForEach(0..<4, id: \.self) { idx in
                RoundedRectangle(cornerRadius: 2)
                    .fill(idx < clamped ? crowdColor(for: clamped) : Color.secondary.opacity(0.2))
                    .frame(width: 10, height: 8)
            }
            Text("Org: \(crowdLabel(for: clamped)) (\(clamped)/4)")
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func crowdLabel(for level: Int) -> String {
        switch level {
        case 0: return "Quiet"
        case 1: return "Light"
        case 2: return "Moderate"
        case 3: return "Busy"
        default: return "Packed"
        }
    }

    private func crowdColor(for level: Int) -> Color {
        switch level {
        case 0, 1: return .green
        case 2: return .yellow
        case 3: return .orange
        default: return .red
        }
    }
}
