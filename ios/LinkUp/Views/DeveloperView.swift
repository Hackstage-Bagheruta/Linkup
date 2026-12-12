#if DEBUG
import SwiftUI

/// Developer area (task 30f6662a, terminology.md §2). The whole file is compiled only into debug builds,
/// so release has neither the screen nor a route to it: event log (LOG-v1), raw radio values, hex ids
/// and hop traces live here instead of on attendee screens.
struct DeveloperView: View {
    @EnvironmentObject private var appState: AppState
    @State private var clearedNotice = false

    private var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: Int64(appState.logByteCount), countStyle: .file)
    }

    var body: some View {
        Form {
            Section("This phone") {
                LabeledContent("User ID", value: appState.ownUserId.hexString)
                    .font(.caption.monospaced())
                LabeledContent("Bluetooth", value: appState.bleStatusDetail)
                    .font(.caption.monospaced())
                LabeledContent("Passive HLL count", value: "~\(appState.hllCrowdCount)")
            }

            Section("Gate 2 Event Log (LOG-v1)") {
                LabeledContent("Device ID", value: appState.eventLogger.deviceIdHex)
                    .font(.caption.monospaced())
                LabeledContent("Events", value: "\(appState.logEventCount)")
                LabeledContent("File Size", value: "\(formattedSize) / 5 MB ring")

                ShareLink(item: appState.logFileURL) {
                    Label("Export log (.jsonl)", systemImage: "square.and.arrow.up")
                }

                Button(role: .destructive) {
                    appState.clearEventLog()
                    clearedNotice = true
                } label: {
                    Label("Clear log", systemImage: "trash")
                }
                .tint(LUColor.alert)

                if clearedNotice {
                    Label("Event log cleared.", systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(LUColor.accent)
                }
            }

            CalibrationLogSection(logFile: appState.calibrationLog)

            Section("Radio (raw)") {
                if appState.discoveredPeers.isEmpty {
                    Text("No peers discovered.")
                        .foregroundStyle(LUColor.textSecondary)
                } else {
                    ForEach(appState.discoveredPeers) { peer in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(peer.displayName.isEmpty ? "(no name)" : peer.displayName)
                                .font(.subheadline.weight(.semibold))
                            Text("\(peer.userId.hexString) · \(peer.rawRSSI) dBm · \(String(format: "%.1f m", peer.estimatedMeters))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(LUColor.textSecondary)
                            if let trace = appState.peerHopTraces[peer.userId], !trace.isEmpty {
                                Text(appState.formatHopTrace(srcId: peer.userId, hopTrace: trace))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(LUColor.accent)
                            }
                        }
                    }
                }
            }

            Section("Organizer keys") {
                if appState.organizerAlerts.isEmpty {
                    Text("No verified broadcasts.")
                        .foregroundStyle(LUColor.textSecondary)
                } else {
                    ForEach(appState.organizerAlerts) { alert in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(appState.organizerLabel(for: alert.keyId)) (#\(alert.keyId)) · Ed25519")
                                .font(.caption.monospaced())
                            Text(appState.formatOrganizerHopTrace(keyId: alert.keyId, hopTrace: alert.hopTrace))
                                .font(.caption2.monospaced())
                                .foregroundStyle(LUColor.textSecondary)
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(LUColor.background.ignoresSafeArea())
        .navigationTitle("Developer")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            appState.refreshLogStats()
        }
    }
}

/// CAL-4: export of the per-15 s calibration log (DEBUG builds only). See docs/CALIBRATION_PLAN.md.
private struct CalibrationLogSection: View {
    let logFile: CalibrationLogFile
    @State private var lineCount = 0

    var body: some View {
        Section {
            LabeledContent("15 s records", value: "\(lineCount)")
            ShareLink(item: logFile.exportURL()) {
                Label("Export calibration log (.jsonl)", systemImage: "square.and.arrow.up")
                    .frame(maxWidth: .infinity)
            }
            Button(role: .destructive) {
                logFile.clear()
                lineCount = 0
            } label: {
                Label("Clear calibration log", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            .tint(LUColor.alert)
        } header: {
            Text("Calibration (debug)")
        } footer: {
            Text("One line per 15 s: devices in the 2-minute window, close-ring count, RSSI per LinkUp peer, foreground seconds. Analyse with tools/calibrate.py.")
        }
        .onAppear { lineCount = logFile.lineCount() }
    }
}
#endif
