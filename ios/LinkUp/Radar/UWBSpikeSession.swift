#if DEBUG
import Combine
import Foundation
import NearbyInteraction
import UIKit

/// IOS-UWB-SPIKE (task 89220f17): **one live `NISession` between two iPhones**, driven from a debug
/// screen, with the token exchanged by hand.
///
/// # Why this file is `#if DEBUG` and always will be
///
/// `docs/spec/UWB-FINDING.md` §3.3: `RANGE 0x08` is **parked** and an unauthenticated token exchange to
/// a paired friend is "a tracking and spoofing vector". Nothing here is on the wire — the token travels
/// by QR or a typed code between two humans in the same room — and that human presence is the only
/// authentication this rig has. It is a measurement instrument for §5.1 field check A, not a feature:
/// placing the token exchange behind `#if DEBUG` is what makes "the token is never exchanged in a
/// shipped build" a compile-time fact rather than a policy (`tools/release_leak_sweep.py` I2 enforces
/// the same shape for the rest of the debug surface).
///
/// # What it deliberately copies from the mined sources (`docs/research/uwb-repos-ios.md`)
///
/// | Item | Rule applied here |
/// |---|---|
/// | V1/V2 | `NSKeyedArchiver.archivedData(withRootObject:requiringSecureCoding: true)` /
/// |  | `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from:)` — the only sanctioned pair. |
/// | V3 | A decoded failure is **never fatal**: a peer can send us garbage, so every path returns a message. |
/// | V4 | The peer's capabilities are read off the **received token** before `run` (§4.2 asks for exactly this). |
/// | V5 | `sessionSuspensionEnded` re-runs the stored configuration; NI does not resume by itself. |
/// | V6 | `pause()` is not used here: a Find-style close is `invalidate()`, and this rig has one session. |
/// | V7 | `didRemove`: `peerEnded` ⇒ stop; `timeout` ⇒ re-run the same configuration. |
/// | V8 | `didInvalidate`: permanent causes (`incompatiblePeerDevice`, `activeSessionsLimitExceeded`, …) are
/// |  | reported once and never retried — retrying a permanent cause is a guaranteed loop (`fitomad`'s bug). |
/// | V10 | The reader consumes `direction` **or** `horizontalAngle`; reading only one of them is the
/// |  | documented `dustedrob` issue #63. With camera assistance off (v1) only `direction` ever arrives. |
/// | V12 | One `NISession` per attempt; a second `run` on a live session is never issued. |
/// | Appendix R Q2 / V14 | `isCameraAssistanceEnabled` is a decision, not a constant: off unless the operator
/// |  | deliberately turns on the control run, and never when the radio already measures direction. |
@MainActor
final class UWBSpikeSession: NSObject, ObservableObject {
    /// One session for the whole app, on purpose. The screen is a `NavigationLink` push: if the object were
    /// rebuilt on every `onAppear`, walking to Settings and back would mint a **new discovery token**, and the
    /// code the other phone already scanned would be stale — a silent two-phone failure of exactly the kind a
    /// field trip cannot afford. `prepareIfNeeded()` therefore reuses a live session; only the explicit
    /// "New code" button replaces it.
    static let shared = UWBSpikeSession()

    /// One NI sample, already reduced to what the screen may show.
    struct Sample: Equatable {
        var distanceMeters: Float
        var direction: SIMD3<Float>?
        var horizontalAngleDegrees: Double?
        /// Peer bearing relative to straight ahead, degrees `[0, 360)`. `nil` = the OS gave no angle.
        var relativeAzimuthDegrees: Double?
        var sampledAt: TimeInterval
    }

    enum Phase: Equatable {
        case idle
        case tokenReady
        case running(directionExpected: Bool)
        case suspended
        case denied
        case stopped(String)
    }

    // MARK: - Published state

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var localCapabilities = UWBPeerCapabilities()
    @Published private(set) var peerCapabilities: UWBPeerCapabilities?
    @Published private(set) var localTokenURI: String?
    @Published private(set) var localManualCode: String?
    @Published private(set) var archivedTokenBytes: Int?
    /// `UWBSpikeTokenCodec.checksumHex` of this phone's archived token — the 8 hex digits that also appear
    /// as `&k=` in the QR. Both screens show it, so "did you scan *my current* code?" is a 2-second check
    /// instead of a guess when a session refuses to produce samples.
    @Published private(set) var localCodeFingerprint: String?
    /// Whether this phone's archived token would fit the **parked** `RANGE` frame cap (420 B). Reported, never
    /// enforced: the debug carrier carries a larger token so the field check can measure whether the cap binds
    /// (`UWB-FINDING` §3.1 / §5.1).
    @Published private(set) var tokenFitsRangeFrame: Bool?
    @Published private(set) var latest: Sample?
    @Published private(set) var refusal: UWBSessionGate.Refusal?
    @Published private(set) var lastMessage: String?
    @Published private(set) var sampleCount = 0
    @Published private(set) var directionSampleCount = 0
    @Published private(set) var timeouts = 0
    @Published private(set) var peerEndedCount = 0
    @Published private(set) var firstSampleSeconds: Double?
    @Published private(set) var logLines: [String] = []
    /// Operator switch for the §5.1 A/B: pass one with `isCameraAssistanceEnabled = false` (the v1
    /// ruling), pass two with `true` as the control that separates "the radio measured an angle" from
    /// "the camera bought one". The default is the ruling.
    @Published var cameraAssistanceControlRun = false

    // MARK: - Private state

    private var session: NISession?
    private var configuration: NINearbyPeerConfiguration?
    private var ownToken: NIDiscoveryToken?
    private var peerToken: NIDiscoveryToken?
    private var runStartedAt: TimeInterval?

    // MARK: - LOG-v1 instrumentation (SPIKE-COPY-RESULTS, task b3f7d823)

    /// The app's own `EventLogger`, attached by the debug screen (`attach(eventLogger:)`), so a two-phone run
    /// leaves a machine-readable `uwb_sample` trace in `linkup-events.jsonl` instead of only on the screen.
    ///
    /// `nil` until the screen is opened, and then it is **the app's** logger and not a second one: two
    /// `EventLogger` instances appending to one file would interleave their independent queues.
    private var eventLogger: EventLogger?
    /// At most one record per second per session, plus the first sample and every `hasDirection` flip
    /// (`UWBSpikeSampleRateLimit` documents the rule and the test drives a 5 s stream through it).
    private var sampleLog = UWBSpikeSampleRateLimit()
    private let logLimit = 240

    /// `nonisolated` because it is the default argument of `reading(now:)`, and a default argument is
    /// evaluated in the caller's context.
    private nonisolated static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }

    // MARK: - Token

    /// Prepare only if this phone has no live token yet. Called from the screen's `onAppear`, so navigating
    /// away and back does **not** invalidate the code the other phone is holding.
    func prepareIfNeeded() {
        if session != nil, ownToken != nil { return }
        prepare()
    }

    /// Hand this session the app's `EventLogger` so samples reach `linkup-events.jsonl` as `uwb_sample`.
    ///
    /// Called from the debug screen's `onAppear` with `AppState.eventLogger` — never constructed here, because a
    /// second logger on the same file would interleave two write queues. Idempotent: attaching twice is harmless.
    /// Instrumentation only; nothing in this method touches the radio, the token or the phase.
    func attach(eventLogger: EventLogger) {
        guard self.eventLogger !== eventLogger else { return }
        self.eventLogger = eventLogger
        sampleLog.reset()
        appendLog("log: uwb_sample writer attached (at most 1/s, first sample + every hasDirection flip)")
    }

    /// Mint a **new** discovery token. The other phone must rescan afterwards; the screen says so.
    func prepareFresh() {
        appendLog("prepare: new code requested — the other phone must rescan")
        prepare()
    }

    /// Creates the local `NISession` and its discovery token. Safe to call again; it invalidates the old
    /// session first, so a second attempt never re-runs a configuration on a live session (V12).
    func prepare() {
        // V12: one session per attempt. Dropping a live `NISession` without invalidating it would leave
        // the system's session slot occupied, and the next `start` would fail with
        // `activeSessionsLimitExceeded`.
        session?.delegate = nil
        session?.invalidate()
        teardown()
        let newSession = NISession()
        newSession.delegateQueue = .main
        newSession.delegate = self
        session = newSession
        localCapabilities = Self.localCapabilities()
        observeBackgrounding()
        phase = .idle
        sampleCount = 0
        directionSampleCount = 0
        timeouts = 0
        peerEndedCount = 0
        firstSampleSeconds = nil
        latest = nil
        refusal = nil
        peerCapabilities = nil
        logLines = []

        guard let token = newSession.discoveryToken else {
            lastMessage = "No discovery token: this device reports no Nearby Interaction support."
            appendLog("prepare: no discovery token")
            return
        }
        ownToken = token
        peerCapabilities = Self.capabilities(of: token)
        do {
            let archived = try Self.archive(token)
            archivedTokenBytes = archived.count
            localCodeFingerprint = UWBSpikeTokenCodec.checksumHex(archived)
            tokenFitsRangeFrame = UWBSpikeTokenCodec.fitsRangeFrame(archived)
            switch UWBSpikeTokenCodec.encodeURI(token: archived) {
            case let .success(uri): localTokenURI = uri
            case let .failure(error): lastMessage = Self.describe(error)
            }
            switch UWBSpikeTokenCodec.encodeManualCode(token: archived) {
            case let .success(code): localManualCode = code
            case let .failure(error): lastMessage = Self.describe(error)
            }
            appendLog("token: \(archived.count) B archived"
                      + " (RANGE cap \(UWBSpikeTokenCodec.maxTokenBytes) B)")
            phase = .tokenReady
        } catch {
            lastMessage = "Could not archive the discovery token: \(error.localizedDescription)"
            appendLog("prepare: archive failed \(error)")
        }
    }

    /// Start ranging against a code produced by the other phone (QR, paste or typed).
    func start(code: String) {
        if session == nil || ownToken == nil { prepare() }
        guard let session, let ownToken else {
            lastMessage = "No session on this phone yet — tap Prepare first."
            return
        }
        refusal = nil
        latest = nil
        lastMessage = nil

        let tokenData: Data
        switch UWBSpikeTokenCodec.decode(code) {
        case let .success(data): tokenData = data
        case let .failure(error):
            lastMessage = Self.describe(error)
            appendLog("start refused: \(error)")
            return
        }

        let token: NIDiscoveryToken
        do {
            guard let decoded = try NSKeyedUnarchiver.unarchivedObject(
                ofClass: NIDiscoveryToken.self, from: tokenData
            ) else {
                lastMessage = "That code is not a Nearby Interaction discovery token."
                appendLog("start refused: not-a-token")
                return
            }
            token = decoded
        } catch {
            // V3: a remote blob must never crash the app.
            lastMessage = "Could not read that code as a discovery token: \(error.localizedDescription)"
            appendLog("start refused: unarchive \(error)")
            return
        }

        guard token != ownToken else {
            refusal = .peerIsSelf
            lastMessage = "That is this phone's own code."
            appendLog("start refused: peer_is_self")
            return
        }

        let peer = Self.capabilities(of: token)
        peerCapabilities = peer
        switch UWBSessionGate.decide(local: localCapabilities, peer: peer) {
        case let .refuse(reason):
            refusal = reason
            phase = .stopped("refused: \(reason.rawValue)")
            lastMessage = "Ranging is not possible with this peer (\(reason.rawValue))."
            appendLog("start refused: \(reason.rawValue)")
            return

        case let .run(directionExpected):
            let config = NINearbyPeerConfiguration(peerToken: token)
            // V14 + Appendix R Q2: off by default; the control run is an explicit operator choice.
            config.isCameraAssistanceEnabled = UWBSessionGate.cameraAssistanceEnabled(
                directionMeasured: localCapabilities.supportsDirection && peer.supportsDirection,
                hardwareSupportsCamera: Self.supportsCameraAssistance,
                v1RulingAllowsCamera: cameraAssistanceControlRun
            )
            configuration = config
            peerToken = token
            session.run(config)
            runStartedAt = Self.uptime
            // Per-session rate limit: "the first sample of this run is written at once" is only true if the
            // limiter forgets the previous run. Instrumentation; the run itself is unchanged.
            sampleLog.reset()
            phase = .running(directionExpected: directionExpected)
            appendLog("run: directionExpected=\(directionExpected)"
                      + " cameraAssistance=\(config.isCameraAssistanceEnabled)"
                      + " peer(token) precise=\(peer.supportsPreciseDistance)"
                      + " direction=\(peer.supportsDirection)")
        }
    }

    /// Stop the session entirely (end of the attempt). `invalidate()` and not `pause()`: this rig has one
    /// session per attempt (V6), and a paused session would keep the NI indicator alive.
    func stop() {
        if session != nil, let last = latest {
            appendLog("stop: last \(String(format: "%.2f", last.distanceMeters)) m"
                      + " samples=\(sampleCount) direction=\(directionSampleCount)")
        }
        session?.delegate = nil
        session?.invalidate()
        teardown()
        phase = .idle
    }

    /// `docs/ops/UWB-FIELD-TEST.md` §1.3 step 10: a backgrounded app must stop ranging and must not resume
    /// by itself. The product adapter already does this (`NearbyInteractionPeerRanging.enteredBackground`),
    /// so the rig mirrors it and says why in the log.
    private func observeBackgrounding() {
        NotificationCenter.default.removeObserver(
            self, name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(enteredBackground),
            name: UIApplication.didEnterBackgroundNotification, object: nil
        )
    }

    @objc private func enteredBackground() {
        guard session != nil else { return }
        appendLog("app backgrounded: stopping the session (V5/field-kit rule)")
        lastMessage = "App went to the background: the session stopped. Tap Start ranging again on both phones."
        session?.delegate = nil
        session?.invalidate()
        teardown()
        phase = .idle
    }

    private func teardown() {
        configuration = nil
        peerToken = nil
        ownToken = nil
        session = nil
        localTokenURI = nil
        localManualCode = nil
        archivedTokenBytes = nil
        localCodeFingerprint = nil
        tokenFitsRangeFrame = nil
        NotificationCenter.default.removeObserver(
            self, name: UIApplication.didEnterBackgroundNotification, object: nil
        )
        latest = nil
        runStartedAt = nil
    }

    // MARK: - What the screen may show

    /// The single source of "may this screen point anywhere". Recomputed on every redraw so the 5 s hold
    /// expires even when no sample arrives.
    func reading(now: TimeInterval = UWBSpikeSession.uptime) -> UWBSpikeReading {
        if let refusal { return UWBSpikeFinding.refused(refusal) }
        guard let latest else {
            return UWBSpikeReading(mode: .noData, reason: .uwbDistanceUnavailable,
                                   label: "Nearby, no direction", arrowDeg: nil, distanceMeters: nil)
        }
        return UWBSpikeFinding.declare(distanceMeters: latest.distanceMeters,
                                       relativeAzimuthDeg: latest.relativeAzimuthDegrees,
                                       azimuthSampledAt: latest.sampledAt,
                                       now: now)
    }

    func copyableLog() -> String {
        logLines.joined(separator: "\n")
    }

    // MARK: - Capabilities

    static func localCapabilities() -> UWBPeerCapabilities {
        var capabilities = UWBPeerCapabilities()
        if #available(iOS 16.0, *) {
            let device = NISession.deviceCapabilities
            capabilities.supportsPreciseDistance = device.supportsPreciseDistanceMeasurement
            capabilities.supportsDirection = device.supportsDirectionMeasurement
            if #available(iOS 17.0, *) {
                capabilities.supportsExtendedDistance = device.supportsExtendedDistanceMeasurement
            }
        }
        return capabilities
    }

    /// The peer's report, read off the token it sent (V4). Pre-iOS 17 tokens carry no capability block, so
    /// the answer is "unknown" and the gate treats unknown as "no direction" — never as permission.
    static func capabilities(of token: NIDiscoveryToken) -> UWBPeerCapabilities {
        guard #available(iOS 17.0, *) else { return UWBPeerCapabilities(supportsPreciseDistance: true) }
        let device = token.deviceCapabilities
        return UWBPeerCapabilities(
            supportsPreciseDistance: device.supportsPreciseDistanceMeasurement,
            supportsDirection: device.supportsDirectionMeasurement,
            supportsExtendedDistance: device.supportsExtendedDistanceMeasurement
        )
    }

    static var supportsCameraAssistance: Bool {
        guard #available(iOS 16.0, *) else { return false }
        return NISession.deviceCapabilities.supportsCameraAssistance
    }

    // MARK: - Token (de)serialisation

    /// V1. The byte count of this output is the measurement `UWB-FINDING` §3.1 asks for: it is what decides
    /// whether the parked `≤ 420` RANGE cap would bind in practice.
    static func archive(_ token: NIDiscoveryToken) throws -> Data {
        try NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    static func describe(_ error: UWBSpikeTokenCodec.CodecError) -> String {
        switch error {
        case .empty:
            return "That code was empty."
        case let .unsupportedScheme(scheme):
            return "That is a \(scheme) code, not a LinkUp UWB spike code."
        case let .unsupportedHost(host):
            return "That is a linkup://\(host) code — pairing and organizer codes are not spike codes."
        case let .unsupportedVersion(version):
            return "Unsupported spike code version \(version)."
        case let .missingParameter(name):
            return "That spike code is missing \(name)."
        case let .unexpectedParameter(name):
            return "That spike code has an unknown field \(name)."
        case .malformedCode:
            return "That does not look like a spike code."
        case .invalidPayload:
            return "That spike code's payload is damaged."
        case .nonCanonicalPayload:
            return "That spike code's payload is not canonical — retype or rescan it."
        case let .checksumMismatch(expected, found):
            return "Checksum mismatch: expected \(expected), read \(found)."
        case let .tokenTooLarge(bytes):
            return "That token is \(bytes) B, over the \(UWBSpikeTokenCodec.maxTokenBytes) B cap — refusing rather than truncating."
        }
    }

    // MARK: - Log

    private func appendLog(_ line: String) {
        let stamp = String(format: "%.2f", Self.uptime)
        logLines.append("\(stamp) \(line)")
        if logLines.count > logLimit { logLines.removeFirst(logLines.count - logLimit) }
    }

    private func record(sample: Sample) {
        sampleCount += 1
        if sample.relativeAzimuthDegrees != nil { directionSampleCount += 1 }
        if firstSampleSeconds == nil, let started = runStartedAt {
            firstSampleSeconds = sample.sampledAt - started
        }
        latest = sample
        if phase == .suspended { phase = .running(directionExpected: phase.directionExpected ?? false) }
        // SPIKE-COPY-RESULTS: the same sample, as a LOG-v1 record, at most once a second (`hasDirection` is
        // "the OS measured a bearing for this sample", which is not the same question as "we would draw an
        // arrow"). Written after the counters move so a record can never describe a sample the screen has not
        // seen yet, and it changes neither `latest` nor the phase — the ranging path is untouched.
        logSampleIfDue(sample)
        let azimuth = sample.relativeAzimuthDegrees.map { String(format: "%.1f", $0) } ?? "nil"
        let source = sample.horizontalAngleDegrees == nil ? "direction" : "horizontalAngle"
        appendLog("d=\(String(format: "%.2f", sample.distanceMeters)) m az=\(azimuth)° via=\(source)")
    }

    /// Emit one `uwb_sample` record when the rate limit allows it. Split out of `record(sample:)` so the
    /// instrumentation is one call at the sample site and the log line above it reads exactly as before.
    private func logSampleIfDue(_ sample: Sample) {
        guard let eventLogger else { return }
        let hasDirection = sample.relativeAzimuthDegrees != nil
        guard sampleLog.admit(sampledAt: sample.sampledAt, hasDirection: hasDirection) else { return }
        let ageMs = max(0, Int(((Self.uptime - sample.sampledAt) * 1000).rounded()))
        eventLogger.logUWBSample(
            distanceB: UWBSpikeSampleEvent.distanceCentimetres(sample.distanceMeters),
            hasDirection: hasDirection,
            ageMs: ageMs
        )
    }
}

private extension UWBSpikeSession.Phase {
    var directionExpected: Bool? {
        if case let .running(expected) = self { return expected }
        return nil
    }
}

// MARK: - NISessionDelegate

extension UWBSpikeSession: NISessionDelegate {
    nonisolated func session(_ session: NISession, didUpdate nearbyObjects: [NINearbyObject]) {
        // `delegateQueue` is explicitly `.main` in `prepare()`.
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            guard let object = nearbyObjects.first(where: {
                $0.discoveryToken != nil && $0.discoveryToken == self.peerToken
            }) else { return }
            guard let distance = object.distance, distance.isFinite, distance >= 0 else { return }

            // V10: accept either source. `direction` is what a peer session delivers; `horizontalAngle`
            // only exists on a camera-assisted session (the §5.1 control run), and reading only one of
            // the two is the documented `dustedrob` bug.
            var azimuth: Double?
            var horizontalAngleDegrees: Double?
            if let direction = object.direction,
               direction.x.isFinite, direction.y.isFinite, direction.z.isFinite,
               let relative = UWBDirectionMath.relativeAzimuthDegrees(from: direction) {
                azimuth = relative
            } else if let angle = object.horizontalAngle, angle.isFinite {
                let degrees = Double(angle) * 180.0 / .pi
                horizontalAngleDegrees = degrees
                azimuth = UWBSpikeFinding.normalizeDegrees(degrees)
            }

            let sample = Sample(distanceMeters: distance,
                                direction: object.direction,
                                horizontalAngleDegrees: horizontalAngleDegrees,
                                relativeAzimuthDegrees: azimuth,
                                sampledAt: ProcessInfo.processInfo.systemUptime)
            self.record(sample: sample)
        }
    }

    nonisolated func session(_ session: NISession, didRemove nearbyObjects: [NINearbyObject],
                             reason: NINearbyObject.RemovalReason) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            guard nearbyObjects.contains(where: { $0.discoveryToken != nil && $0.discoveryToken == self.peerToken }) else {
                return
            }
            // V7: a peer that left is gone; a timeout is worth one more run of the same configuration.
            switch reason {
            case .peerEnded:
                self.peerEndedCount += 1
                self.appendLog("removed: peer_end_of_session")
                self.phase = .stopped("peer ended the session")
                self.session?.invalidate()
            case .timeout:
                self.timeouts += 1
                self.appendLog("removed: timeout")
                if let configuration = self.configuration, self.session === session {
                    session.run(configuration)
                }
            // No `.unknown` arm on purpose: NINearbyObject.RemovalReason has only `.timeout` and
            // `.userAction` in the shipped SDK, so `case .unknown` does not compile (found by
            // alex-claude's first real Xcode build on 2bc321b: "type 'NINearbyObject.RemovalReason'
            // has no member 'unknown'"). Anything Apple adds later lands in `@unknown default`.
            @unknown default:
                self.appendLog("removed: unrecognised reason -> stop")
                self.phase = .stopped("peer removed (unrecognised reason)")
            }
        }
    }

    nonisolated func sessionWasSuspended(_ session: NISession) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            self.appendLog("suspended (interruption)")
            self.phase = .suspended
        }
    }

    nonisolated func sessionSuspensionEnded(_ session: NISession) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            // V5: NI does not resume by itself; re-run the stored configuration — but only while the app is
            // foreground. Backgrounding is handled by `enteredBackground`, which stops the session.
            guard UIApplication.shared.applicationState == .active else {
                self.appendLog("suspension ended while backgrounded: not resuming")
                return
            }
            self.appendLog("suspension ended: re-running the stored configuration")
            if let configuration = self.configuration {
                session.run(configuration)
            } else {
                self.phase = .stopped("suspension ended with no configuration")
            }
        }
    }

    nonisolated func session(_ session: NISession, didInvalidateWith error: Error) {
        MainActor.assumeIsolated {
            guard self.session === session else { return }
            let code = (error as? NIError)?.code
            // V8: classify. A permanent cause is reported once and never retried.
            let permanent: Bool
            switch code {
            case .userDidNotAllow?, .incompatiblePeerDevice?, .activeSessionsLimitExceeded?,
                 .invalidConfiguration?, .unsupportedPlatform?:
                permanent = true
            default:
                permanent = false
            }
            if code == .userDidNotAllow {
                self.phase = .denied
                self.lastMessage = "Nearby Interaction permission was refused. Allow it in Settings ▸ Privacy."
            } else {
                self.phase = .stopped("invalidated: \(error.localizedDescription)")
                self.lastMessage = permanent
                    ? "Session invalidated permanently (\(Self.describe(code))). Not retried — retrying a permanent cause loops."
                    : "Session invalidated: \(error.localizedDescription)."
            }
            self.appendLog("invalidated: code=\(Self.describe(code)) permanent=\(permanent)")
            self.latest = nil
        }
    }

    static func describe(_ code: NIError.Code?) -> String {
        guard let code else { return "nil" }
        switch code {
        case .userDidNotAllow: return "userDidNotAllow"
        case .incompatiblePeerDevice: return "incompatiblePeerDevice"
        case .activeSessionsLimitExceeded: return "activeSessionsLimitExceeded"
        case .invalidConfiguration: return "invalidConfiguration"
        case .unsupportedPlatform: return "unsupportedPlatform"
        case .invalidARConfiguration: return "invalidARConfiguration"
        default: return String(describing: code)
        }
    }
}
#endif
