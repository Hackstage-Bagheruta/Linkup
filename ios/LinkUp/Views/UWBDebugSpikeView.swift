#if DEBUG
import Combine
import SwiftUI
import UIKit

/// IOS-UWB-SPIKE (task 89220f17): the two-phone rig, one screen, debug builds only.
///
/// The screen exists to answer three questions on hardware, in this order:
///
/// 1. **Do two iPhones range at all?** — capability rows, then a live distance.
/// 2. **Does the OS hand us a direction?** — `Samples with a direction` is the decisive number for
///    `docs/spec/UWB-FINDING.md` §5.1 and §2.1 row 1, because Apple's own sample only ever gets an angle
///    with camera assistance on (`docs/research/uwb-repos-ios.md` §1.2).
/// 3. **Does the screen stay honest when it does not?** — the arrow is drawn only from
///    `UWBSpikeFinding.declare`, so a missing or stale direction renders `look_around` +
///    "· direction unknown" and never an angle (`UWB-FINDING` REQ-C).
///
/// The token exchange is out of band and **by hand**: this phone's code is drawn by the existing
/// `QRCodeImage` renderer and read by the existing `QRScannerView`, or typed as a short code from
/// `UWBSpikeTokenCodec`. `RANGE 0x08` is parked (`UWB-FINDING` §3.3) and nothing here emits a frame.
struct UWBDebugSpikeView: View {
    /// The shared session, not a per-push object: pushing this screen again must not mint a new discovery
    /// token behind the other phone's back (`UWBSpikeSession.shared` documents why).
    @StateObject private var spike = UWBSpikeSession.shared

    @State private var peerCode = ""
    @State private var showingScanner = false
    @State private var showingManualCode = false
    @State private var now = ProcessInfo.processInfo.systemUptime
    @State private var copiedField: String?

    /// 4 Hz: fast enough that a dropped direction shows up inside the 5 s hold, slow enough not to redraw
    /// a form constantly.
    private let ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private var reading: UWBSpikeReading { spike.reading(now: now) }

    var body: some View {
        Form {
            scopeSection
            thisPhoneSection
            yourCodeSection
            peerCodeSection
            liveSection
            logSection
        }
        .scrollContentBackground(.hidden)
        .background(LUColor.background.ignoresSafeArea())
        .navigationTitle("UWB spike")
        .navigationBarTitleDisplayMode(.inline)
        .tint(LUColor.accent)
        .onAppear { spike.prepareIfNeeded() }
        .onReceive(ticker) { _ in
            // The tick exists for staleness: the 5 s hold in `UWBSpikeFinding` must expire even when NI
            // stops delivering samples, and nothing else would redraw this screen to notice.
            now = ProcessInfo.processInfo.systemUptime
        }
        .sheet(isPresented: $showingScanner) {
            QRScannerView(spikePayloadHandler: { payload in
                if case .success = UWBSpikeTokenCodec.decode(payload) {
                    peerCode = payload
                    showingScanner = false
                    return "Peer UWB code captured."
                }
                return nil
            })
        }
    }

    // MARK: - Scope

    private var scopeSection: some View {
        Section {
            Text("Debug rig for one nickname-sized experiment: two iPhones, one build, live distance, and an arrow only when the OS measured one.")
                .font(.caption)
            Label("No RANGE 0x08, no relay, no wire. The token travels by QR or by hand.",
                  systemImage: "hand.raised.fill")
                .font(.caption)
                .foregroundStyle(LUColor.textSecondary)
            Label("Camera assistance is off unless the control run is switched on (Appendix R Q2).",
                  systemImage: "camera.fill")
                .font(.caption)
                .foregroundStyle(LUColor.textSecondary)
        } header: {
            Text("What this is")
        } footer: {
            Text("docs/ops/IOS-UWB-SPIKE.md §3 has the exact two-phone steps and §4 the sheet to fill in.")
        }
    }

    // MARK: - Capabilities

    private var thisPhoneSection: some View {
        Section {
            capabilityRow("Precise distance", spike.localCapabilities.supportsPreciseDistance)
            capabilityRow("Direction", spike.localCapabilities.supportsDirection)
            capabilityRow("Extended distance", spike.localCapabilities.supportsExtendedDistance)
            capabilityRow("Camera assistance (hardware)", UWBSpikeSession.supportsCameraAssistance)
            if let peer = spike.peerCapabilities {
                Divider()
                Text("Peer, read off its token")
                    .font(.caption.weight(.semibold))
                capabilityRow("Peer precise distance", peer.supportsPreciseDistance)
                capabilityRow("Peer direction", peer.supportsDirection)
                capabilityRow("Peer extended distance", peer.supportsExtendedDistance)
            }
            LabeledContent("Phase", value: phaseText)
                .font(.caption.monospaced())
        } header: {
            Text("Capabilities")
        } footer: {
            Text("Direction needs both ends to report it. If either says no, the session still runs and the distance is still real — the arrow is what is refused.")
        }
    }

    private func capabilityRow(_ title: String, _ value: Bool) -> some View {
        // Label first, `Text(title)` second: `LabeledContent` takes a `LocalizedStringKey` title, which a
        // `String` variable is not.
        LabeledContent {
            Label(value ? "yes" : "no", systemImage: value ? "checkmark.circle.fill" : "xmark.circle")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(value ? LUColor.accent : LUColor.textSecondary)
                .font(.caption.monospaced())
        } label: {
            Text(title)
        }
    }

    private var phaseText: String {
        switch spike.phase {
        case .idle: return "idle"
        case .tokenReady: return "token ready"
        case let .running(expected): return "running · direction expected: \(expected)"
        case .suspended: return "suspended"
        case .denied: return "permission denied"
        case let .stopped(reason): return "stopped · \(reason)"
        }
    }

    // MARK: - Own code

    private var yourCodeSection: some View {
        Section {
            if let uri = spike.localTokenURI, let image = QRCodeImage.make(from: uri) {
                HStack {
                    Spacer()
                    Image(uiImage: image)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 240, height: 240)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                    Spacer()
                }
                Button {
                    UIPasteboard.general.string = uri
                    flash("uri")
                } label: {
                    Label(copiedField == "uri" ? "Copied" : "Copy QR payload", systemImage: "doc.on.doc")
                }
                .accessibilityIdentifier("uwbSpike.copyURI")
            } else {
                Text(spike.lastMessage ?? "Preparing the discovery token…")
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
            }

            if let code = spike.localManualCode {
                DisclosureGroup(isExpanded: $showingManualCode) {
                    Text(code)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("uwbSpike.manualCode")
                    Button {
                        UIPasteboard.general.string = code
                        flash("manual")
                    } label: {
                        Label(copiedField == "manual" ? "Copied" : "Copy typed code", systemImage: "doc.on.doc")
                    }
                } label: {
                    Text("Typed code (\(code.count) characters)")
                        .font(.caption)
                }
            }

            if let bytes = spike.archivedTokenBytes {
                LabeledContent("Archived token", value: "\(bytes) B")
                    .font(.caption.monospaced())
                // §5.1 asks for this number precisely because nobody has published it.
                LabeledContent("Fits the parked RANGE cap (\(UWBSpikeTokenCodec.rangeFrameCapBytes) B)",
                               value: spike.tokenFitsRangeFrame == true ? "yes" : "no — report this")
                    .font(.caption.monospaced())
                    .foregroundStyle(spike.tokenFitsRangeFrame == true ? LUColor.textSecondary : LUColor.alert)
                    .accessibilityIdentifier("uwbSpike.rangeCap")
            }
            if let fingerprint = spike.localCodeFingerprint {
                LabeledContent("Code fingerprint", value: fingerprint)
                    .font(.caption.monospaced())
                    .accessibilityIdentifier("uwbSpike.fingerprint")
            }
            Button {
                spike.prepareFresh()
            } label: {
                Label("New code (other phone must rescan)", systemImage: "arrow.triangle.2.circlepath")
            }
            .font(.caption)
        } header: {
            Text("Show this to the other phone")
        } footer: {
            Text("iPhone to iPhone only: an Android phone cannot mint or read a Nearby Interaction token, so this screen must never be used for that pair (docs/ops/UWB-FIELD-TEST.md §2 is a MUST-NOT). Scan the QR with the LinkUp scanner on the other phone, or read the typed code out loud. Leaving this screen keeps the code alive; `New code` replaces it and the other phone must rescan. The archived size is the measurement the spec asks for: it decides whether a 420 B RANGE frame could carry a real token.")
        }
    }

    // MARK: - Peer code

    private var peerCodeSection: some View {
        Section {
            TextField("Paste or type the other phone's code", text: $peerCode, axis: .vertical)
                .lineLimit(2...4)
                .font(.caption.monospaced())
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled(true)
                .accessibilityIdentifier("uwbSpike.peerCode")

            HStack(spacing: 12) {
                Button {
                    if let clip = UIPasteboard.general.string { peerCode = clip }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)

                Button {
                    showingScanner = true
                } label: {
                    Label("Scan", systemImage: "qrcode.viewfinder")
                }
                .buttonStyle(.bordered)

                Spacer()

                Button {
                    spike.start(code: peerCode)
                } label: {
                    Label("Start ranging", systemImage: "dot.radiowaves.left.and.right")
                }
                .buttonStyle(.borderedProminent)
                .disabled(peerCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("uwbSpike.start")
            }

            Button(role: .destructive) {
                spike.stop()
            } label: {
                Label("Stop and invalidate the session", systemImage: "stop.circle")
            }

            Toggle("Camera assist control run", isOn: $spike.cameraAssistanceControlRun)
                .font(.caption)
                .accessibilityIdentifier("uwbSpike.cameraControl")
        } header: {
            Text("Other phone's code")
        } footer: {
            Text(spike.lastMessage ?? "Start creates one NISession and runs one configuration. Stop invalidates it: the next attempt needs a fresh code from both phones.")
        }
    }

    // MARK: - Live reading

    private var liveSection: some View {
        Section {
            HStack {
                Spacer()
                VStack(spacing: 8) {
                    if let arrowDeg = reading.arrowDeg {
                        Image(systemName: "location.north.fill")
                            .font(.system(size: 64))
                            .foregroundStyle(LUColor.accent)
                            .rotationEffect(.degrees(arrowDeg))
                            .accessibilityIdentifier("uwbSpike.arrow")
                    } else {
                        Image(systemName: "questionmark.circle")
                            .font(.system(size: 64))
                            .foregroundStyle(LUColor.textSecondary)
                            .accessibilityIdentifier("uwbSpike.noArrow")
                    }
                    Text(reading.label)
                        .font(LUFont.cardTitle)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("uwbSpike.label")
                }
                Spacer()
            }
            .padding(.vertical, 6)

            LabeledContent("Mode", value: reading.mode.rawValue)
                .font(.caption.monospaced())
                .accessibilityIdentifier("uwbSpike.mode")
            LabeledContent("Reason", value: reading.reason.rawValue)
                .font(.caption.monospaced())
                .accessibilityIdentifier("uwbSpike.reason")

            if let latest = spike.latest {
                LabeledContent("Distance (raw)",
                               value: String(format: "%.2f m", latest.distanceMeters))
                    .font(.caption.monospaced())
                LabeledContent("Direction vector", value: latest.direction.map(describe) ?? "nil")
                    .font(.caption2.monospaced())
                LabeledContent("Relative azimuth",
                               value: latest.relativeAzimuthDegrees.map { String(format: "%.1f°", $0) } ?? "nil")
                    .font(.caption.monospaced())
                if latest.horizontalAngleDegrees != nil {
                    Text("Angle came from horizontalAngle — this is a camera-assisted control run, not the v1 session.")
                        .font(.caption2)
                        .foregroundStyle(LUColor.alert)
                }
                LabeledContent("Age", value: String(format: "%.2f s", now - latest.sampledAt))
                    .font(.caption.monospaced())
            }

            LabeledContent("Samples", value: "\(spike.sampleCount)")
                .font(.caption.monospaced())
            LabeledContent("Samples with a direction", value: "\(spike.directionSampleCount)")
                .font(.caption.monospaced())
                .accessibilityIdentifier("uwbSpike.directionSamples")
            if let first = spike.firstSampleSeconds {
                LabeledContent("First sample after run", value: String(format: "%.2f s", first))
                    .font(.caption.monospaced())
            }
            LabeledContent("Timeouts / peer ended",
                           value: "\(spike.timeouts) / \(spike.peerEndedCount)")
                .font(.caption.monospaced())
        } header: {
            Text("Live")
        } footer: {
            Text("Both numbers above the label are measurement, not product copy: a tape check needs the raw metres. The label is what an attendee would see — one decimal, never two, and `· direction unknown` whenever there is no measured bearing.")
        }
    }

    private func describe(_ direction: SIMD3<Float>) -> String {
        String(format: "%.2f, %.2f, %.2f", direction.x, direction.y, direction.z)
    }

    // MARK: - Log

    private var logSection: some View {
        Section {
            if spike.logLines.isEmpty {
                Text("No samples yet.")
                    .font(.caption)
                    .foregroundStyle(LUColor.textSecondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(spike.logLines.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 200)
                Button {
                    UIPasteboard.general.string = spike.copyableLog()
                    flash("log")
                } label: {
                    Label(copiedField == "log" ? "Copied" : "Copy log", systemImage: "doc.on.doc")
                }
            }
        } header: {
            Text("Field log")
        } footer: {
            Text("Paste this next to the tape measurements in IOS-UWB-SPIKE.md §4. It records distance, angle and which source produced the angle; it never records the token.")
        }
    }

    private func flash(_ field: String) {
        copiedField = field
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            if copiedField == field { copiedField = nil }
        }
    }
}
#endif
