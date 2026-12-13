#if DEBUG
import SwiftUI

/// Developer area (task 30f6662a, terminology.md §2). The whole file is compiled only into debug builds,
/// so release has neither the screen nor a route to it: event log (LOG-v1), raw radio values, hex ids
/// and hop traces live here instead of on attendee screens.
struct DeveloperView: View {
    @EnvironmentObject private var appState: AppState
    @State private var clearedNotice = false
    @State private var obstaclePeerHex = ""
    @State private var diagnosticFeedback: String?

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

            findPathSection

            Section {
                NavigationLink {
                    UWBDebugSpikeView()
                } label: {
                    Label("iPhone to iPhone UWB spike", systemImage: "dot.radiowaves.left.and.right")
                }
                .accessibilityIdentifier("developer.uwbSpike")
            } header: {
                Text("UWB spike (two phones)")
            } footer: {
                Text("Debug-only out-of-band discovery-token exchange, one live NISession, distance in metres and an arrow only when the OS reported a direction. Uses no RANGE frame. See docs/ops/IOS-UWB-SPIKE.md.")
            }

            // QR-MUTUAL-SCAN-FALLBACK (DEBUG, default OFF): the human lead's demo fallback. Sits next to the other
            // debug switches, in its own section because it changes pairing behaviour rather than resetting a counter.
            Section {
                Toggle(isOn: $appState.qrMutualScanFallbackEnabled) {
                    Label("Add from QR without the handshake", systemImage: "qrcode.viewfinder")
                        .accessibilityIdentifier("developer.qrMutualScanFallback.label")
                }
                .accessibilityIdentifier("developer.qrMutualScanFallback")
                LabeledContent("Pairing key", value: QRMutualScanFallback.defaultsKey)
                    .font(.caption.monospaced())
                    .foregroundStyle(LUColor.textSecondary)
            } header: {
                Text("Pairing (debug)")
            } footer: {
                Text(
                    "ON: scanning a v=2 LinkUp code adds the friend immediately from the keys the code already carries "
                    + "(id, name, pk, ik), skipping FRIEND_REQ → FRIEND_ACK → SAS → FRIEND_CONFIRM. Both phones still "
                    + "scan each other. No wire change and no new opcode; the friend is written by the same code the "
                    + "handshake uses, so encryption, location and radar treat it identically. OFF by default: this "
                    + "skips the proof that the other phone holds the keys, so it is a demo fallback, not a pairing "
                    + "mode. Your own code, a v1 (keyless) code and a malformed code are still refused."
                )
            }

            Section("Demo & Diagnostic Tools") {
                Button {
                    appState.resetPassiveCrowdCounter()
                    diagnosticFeedback = "Passive HLL counter reset."
                } label: {
                    Label("Reset Passive HLL Counter", systemImage: "arrow.counterclockwise")
                }
                .accessibilityIdentifier("developer.resetPassiveHLL")

                TextField("Obstacle filter: peer user_id (16 hex)", text: $obstaclePeerHex)
                    .font(.caption.monospaced())
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .accessibilityIdentifier("developer.obstaclePeerField")

                HStack(spacing: 12) {
                    Button("Block Direct") {
                        applyObstacleFilter(blocked: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(LUColor.alert)
                    .accessibilityIdentifier("developer.blockDirect")

                    Button("Unblock") {
                        applyObstacleFilter(blocked: false)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("developer.unblockDirect")
                }

                if !appState.demoBlockedPeers.isEmpty {
                    let sorted = appState.demoBlockedPeers.map(\.hexString).sorted()
                    LabeledContent("Blocked direct RX", value: sorted.map { String($0.prefix(8)) }.joined(separator: ", "))
                        .font(.caption.monospaced())
                }

                if let diagnosticFeedback {
                    Label(diagnosticFeedback, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(LUColor.accent)
                }
            }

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

    /// UWB-GUIDED-TURN: the live Find path, refreshed once a second.
    ///
    /// This section exists because a two-phone field test was run in the UWB SPIKE SHEET instead of Find: the log
    /// showed `uwb_sample` 667/691 with distances 2–373 cm (the radio ranged fine) while `find_sessions`,
    /// `find_uwb_used` and `velocity_sample` were 0 on both phones. A tester who sees `find_uwb_used 0` here, while
    /// walking, knows instantly that the session is not in Find — no log pull needed.
    ///
    /// The `Section` stays a direct child of the `Form` and the timer lives inside it: a `Section` wrapped in a
    /// `TimelineView` is not a form section any more.
    private var findPathSection: some View {
        Section {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let status = appState.debugFindPathStatus
                VStack(alignment: .leading, spacing: 4) {
                    Text(FindPathStatus.headline(status))
                        .font(.caption)
                        .foregroundStyle(LUColor.textPrimary)
                        .accessibilityIdentifier("developer.findPath.headline")
                    Text(FindPathStatus.line(status))
                        .font(.caption2.monospaced())
                        .foregroundStyle(LUColor.textSecondary)
                        .accessibilityIdentifier("developer.findPath.line")
                    // UWB-FIND-GATE-DIAG (task e97f4f81): the gate's verdict and the capability answers it read, on
                    // their own line so a tester can read it out loud to whoever holds the other phone instead of
                    // reporting "UWB does nothing" (field run #2: Find open, pedometer running, find_uwb_used 0, not
                    // one RANGE frame — because one bare guard with five conditions returned silently).
                    Text("gate " + FindPathStatus.gateText(status)
                        + " · caps " + FindPathStatus.capsText(status.capabilities))
                        .font(.caption2.monospaced())
                        .foregroundStyle(status.sessionRefusal == nil ? LUColor.textSecondary : LUColor.textPrimary)
                        .accessibilityIdentifier("developer.findPath.gate")
                }
            }
        } header: {
            Text("Find path (debug)")
        } footer: {
            Text(findPathFooter)
        }
    }

    private var findPathFooter: String {
        "Read this while walking in Find: find_sessions counts Find openings, find_uwb_used a UWB fix reaching the "
            + "Find screen, velocity_sample the own-velocity estimator's output, motion whether startFind started the "
            + "motion source, and exchange whether the UWB token exchange is wired. All zero here means the session "
            + "you are testing is not the Find path. The gate line says WHY the Nearby Interaction session did not "
            + "start (ni_unavailable_state = the app was not active when Find asked; no_exchange = no RANGE token "
            + "exchange in this build) and prints the capability answers it read, so the next field run is decisive."
    }

    private func applyObstacleFilter(blocked: Bool) {
        let trimmed = obstaclePeerHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == BLEConstants.userIdLength * 2,
              let peerId = Data(hexString: trimmed),
              peerId.count == BLEConstants.userIdLength else {
            diagnosticFeedback = "Enter a valid 16-hex peer user_id."
            return
        }
        appState.setDemoBlockedPeer(peerId, blocked)
        let shortHex = String(trimmed.prefix(8))
        diagnosticFeedback = blocked ? "Blocked direct RX from \(shortHex)" : "Unblocked \(shortHex)"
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
