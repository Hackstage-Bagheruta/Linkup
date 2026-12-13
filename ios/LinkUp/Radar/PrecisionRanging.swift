import Foundation

struct PrecisionObservation: Equatable {
    let meters: Float
    // Nearby Interaction's device coordinate frame, not compass or map coordinates.
    let direction: SIMD3<Float>?
    /// UWB-FIND-TOKEN: azimuth sigma in degrees for `direction`, derived from the vector itself
    /// (`UWBBearingSigma`). `nil` when the adapter reported no direction or no sigma — Find then draws no arrow
    /// rather than claiming an arbitrarily thin one.
    let bearingSigmaDeg: Double?

    init(meters: Float, direction: SIMD3<Float>?, bearingSigmaDeg: Double? = nil) {
        self.meters = meters
        self.direction = direction
        self.bearingSigmaDeg = bearingSigmaDeg
    }
}

enum PrecisionRangingEvent {
    case observation(PrecisionObservation?)
    case denied
    case lost
    /// FIND-DISTANCE-TRUTH (task 727cf0a4): the Nearby Interaction configuration the adapter actually ran.
    ///
    /// The spike sets `config.isCameraAssistanceEnabled` through `UWBSessionGate.cameraAssistanceEnabled(…)` and
    /// logs the choice; the Find adapter used to take the platform default silently. Both paths now go through that
    /// one helper, and this event is how the Find path can log the same value instead of leaving it invisible.
    case configured(cameraAssistance: Bool)
}

/// One observation plus how old it is.
///
/// The spike keeps the last sample on screen; the Find path used to delete the measurement after
/// `staleAfter` seconds, so a momentary NI gap blanked the distance *and* the arrow. Age is the honest carrier:
/// the number stays visible, and whoever draws it decides what an old sample may still be used for.
struct PrecisionSample: Equatable {
    let observation: PrecisionObservation
    /// Seconds between the OS delivering the sample and this read, never negative.
    let ageSeconds: Double

    /// `age >= window`, the same boundary `UWBFindDistance.isStale` uses (and the one `estimate(for:)` has always
    /// applied: `age < window` = fresh).
    func isStale(staleAfter: TimeInterval) -> Bool {
        ageSeconds.isFinite && ageSeconds >= staleAfter
    }
}

/// UWB-FIND-GATE-DIAG (task e97f4f81): the individual answers behind `NativePeerRanging.isAvailable`, so a refusal
/// can say WHICH condition said no.
///
/// `isAvailable` is a composite — iOS 17+, `UIApplication.state == .active`, and
/// `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement` — and the bare `guard` in `start(friendID:)`
/// collapsed all of them, plus the two flag/consent checks and the exchange, into one silent `return`. Field run #2
/// (build `feat/find-velocity-direction` `3b685f4`) showed `find_sessions > 0`, motion samples flowing,
/// `find_uwb_used = 0` and zero `RANGE 0x08` frames: every one of those causes looked the same on the phone.
struct RangingCapabilities: Equatable, Sendable {
    var osSupported: Bool
    var appActive: Bool
    var supportsPreciseDistance: Bool
    var supportsDirection: Bool
    /// False when the adapter cannot answer the parts individually (see the default in `NativePeerRanging`'s
    /// extension). The debug line then prints `caps=unknown` instead of four invented booleans.
    var measured: Bool

    init(
        osSupported: Bool,
        appActive: Bool,
        supportsPreciseDistance: Bool,
        supportsDirection: Bool,
        measured: Bool = true
    ) {
        self.osSupported = osSupported
        self.appActive = appActive
        self.supportsPreciseDistance = supportsPreciseDistance
        self.supportsDirection = supportsDirection
        self.measured = measured
    }
}

@MainActor
protocol NativePeerRanging: AnyObject {
    var isAvailable: Bool { get }
    /// UWB-FIND-GATE-DIAG: why `isAvailable` is what it is. `NearbyInteractionPeerRanging` answers all four parts
    /// for real; an adapter that cannot keeps the default below, which reports `measured: false` rather than
    /// guessing — a refusal then degrades to `ni_unavailable_hardware` (the composite's own word) instead of
    /// inventing `os` or `active`.
    var capabilities: RangingCapabilities { get }
    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data
    func run(peerToken: Data) throws
    func stop()
}

extension NativePeerRanging {
    var capabilities: RangingCapabilities {
        RangingCapabilities(
            osSupported: isAvailable,
            appActive: isAvailable,
            supportsPreciseDistance: isAvailable,
            supportsDirection: false,
            measured: false
        )
    }
}

struct RangingExchangeRequest {
    let friendID: Data
    let mode: String
    let nonce: UUID
    let localToken: Data
}

struct AuthenticatedRangingReply {
    let friendID: Data
    let mode: String
    let nonce: UUID
    let peerToken: Data
    let peerConsented: Bool
}

/// Return only after verifying the remote paired identity and authenticated
/// transcript covering the full request, response token and session consent.
@MainActor
protocol AuthenticatedRangingExchange {
    var isAvailable: Bool { get }
    /// UWB-FIND-GATE-DIAG: the exchange's **own** last refusal, as a plain string.
    ///
    /// The concrete exchange's refusal enum only exists in a DEBUG build (`UWB-FIND-TOKEN` is a DEBUG carrier), so the
    /// protocol carries its `rawValue` instead of the type: that keeps this protocol Release-safe while letting one
    /// diagnostic read both vocabularies — "the session never started" (`StartRefusal`) and "the peer's token never
    /// arrived" — from the same place.
    var lastRefusalName: String? { get }
    /// UWB-RANGE-STALE-TOKEN: how many peer requests this side could not answer *yet*, and how many refusals were
    /// `staleToken` (a request that lost its window, or an answer that came too late). Both are Read-only counts so
    /// the DEBUG Find path line can name "asked, never answered in time" without a log pull.
    var deferredRequestCount: Int { get }
    var staleRequestCount: Int { get }
    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply
}

extension AuthenticatedRangingExchange {
    /// Default for an adapter that does not track one: an unnamed token refusal reports as `nil`, never as a guess.
    var lastRefusalName: String? { nil }
    /// Same rule for the counters: an adapter that keeps none reports 0, never a guess.
    var deferredRequestCount: Int { 0 }
    var staleRequestCount: Int { 0 }
}

@MainActor
final class PrecisionRanging {
    static let mode = "apple-ni-peer"

    enum State: Equatable {
        case bluetooth, negotiating, waiting, precision, denied
    }

    /// UWB-FIND-GATE-DIAG (task e97f4f81): every reason `start(friendID:)` can return without a running NI session.
    ///
    /// The first seven replace the bare guard's five conditions (same order, so the first one that said no is the
    /// one reported). The last two are the same silent shape one step later: `native.prepare`/`native.run` throwing
    /// (`SetupError`) and the peer's token never arriving. Raw values are what the `find_gate` record and the Find-path
    /// line print — diagnostics, not wire values.
    enum StartRefusal: String, Equatable, Sendable, CaseIterable {
        /// `linkup.radar2Uwb.v1` is off and the caller did not come from Find (`ignoringFlag: true`).
        case flagOff = "flag_off"
        /// No in-memory consent for this friend.
        case noConsent = "no_consent"
        /// Nearby Interaction needs iOS 17 or newer.
        case niUnavailableOS = "ni_unavailable_os"
        /// NI is unavailable because the app was not `.active` (backgrounded, or still launching).
        case niUnavailableState = "ni_unavailable_state"
        /// NI is unavailable because this hardware reports no precise-distance support (no U1/U2: SE 2/3, 16e), or
        /// the adapter cannot itemise the composite.
        case niUnavailableHardware = "ni_unavailable_hardware"
        /// No authenticated exchange, or the exchange says it cannot run (`linkup.uwbRangeTokenExchange.v1` + DEBUG).
        case noExchange = "no_exchange"
        /// The task was already cancelled when the session was about to start.
        case cancelled = "cancelled"
        /// Past the gate but `NISession` itself refused: `native.prepare` or `native.run` threw.
        case sessionSetupFailed = "session_setup_failed"
        /// Past the gate but the peer's **token** was not obtained: the exchange threw, or its reply failed the
        /// identity/nonce/consent/freshness check. The exchange's own word for it rides along as the `detail`.
        case peerTokenRefused = "peer_token_refused"
    }

    /// The five-condition guard as data — no UIKit, no NearbyInteraction — so every refusal is reachable in a
    /// Linux XCTest (`UWBFindGateTests`) instead of only on a phone in a field.
    struct StartConditions: Equatable, Sendable {
        var flagEnabled = false
        var ignoringFlag = false
        var consented = false
        var nativeAvailable = false
        var osSupported = false
        var appActive = false
        var supportsPreciseDistance = false
        var exchangePresent = false
        var exchangeAvailable = false
        var cancelled = false
    }

    /// One read for the Find-path debug line: this subsystem's last gate verdict, its age, the capability answers
    /// and the exchange's separate refusal vocabulary.
    struct Diagnostics: Equatable, Sendable {
        /// Why the last attempt did not produce a running session, or nil when it got past the gate (or no attempt
        /// has been made). Not cleared by `stop()`: a refusal the tester walked away from must still be readable.
        var lastRefusal: StartRefusal?
        /// Seconds since it was recorded, on the same clock as the observations.
        var lastRefusalAgeSec: Double?
        /// What `start` would decide about OS / app state / hardware right now.
        var capabilities: RangingCapabilities
        /// Is an authenticated exchange wired at all (nil exchange = the field run's "no token request left the phone").
        var exchangePresent: Bool
        /// The **other** vocabulary: the exchange's peer-token refusal, as its own enum's raw value. A session can
        /// start and still never get the peer's token, and the two must not be confused on the screen.
        var tokenRefusal: String?
        /// UWB-RANGE-STALE-TOKEN: peer requests deferred waiting for our token, and refusals whose reason was
        /// `staleToken`. Together they separate "asked, nobody answered in time" from "the wrong phone answered".
        var tokenDeferred: Int
        var tokenStale: Int
    }

    private let native: NativePeerRanging
    private let exchange: AuthenticatedRangingExchange?
    let isEnabled: Bool
    private let clock: () -> TimeInterval
    /// How old the last sample may be before it stops counting as *fresh*. FIND-DISTANCE-TRUTH: this is a label,
    /// not an expiry — `estimate(for:)` applies it (the radar must not draw a stale ring), `lastSample(for:)` does
    /// not (Find keeps the number on screen and says how old it is).
    let staleAfter: TimeInterval
    /// The camera-assistance value the running `NISession` was configured with, from the adapter
    /// (`PrecisionRangingEvent.configured`). `nil` until a session has run.
    private(set) var cameraAssistance: Bool?
    /// Called once per configured session, so the app can log the Find path's accuracy-affecting choice.
    var onConfiguration: ((_ cameraAssistance: Bool) -> Void)?
    private var generation = UUID()
    private var expiry: Task<Void, Never>?
    private var silenceWatch: Task<Void, Never>?
    private var fix: (PrecisionObservation, TimeInterval)?
    private(set) var selectedFriend: Data?
    private var consentedFriends: Set<Data> = []
    private(set) var state: State = .bluetooth
    /// UWB-FIND-GATE-DIAG: the last recorded refusal and when it happened (same clock as `estimate(for:)`).
    /// Written on every `start` attempt: set by the gate, by a failed `NISession` setup, or by a refused peer token;
    /// cleared by an attempt that gets past the gate. `stop()` leaves it alone on purpose.
    private(set) var lastStartRefusal: StartRefusal?
    private(set) var lastStartRefusalAt: TimeInterval?
    var onChange: (() -> Void)?
    #if DEBUG
    /// UWB-FIND-GATE-DIAG: one value per `start` attempt, handed to the app so it can write the `find_gate` record.
    /// The pure tests read this directly, so the logging is covered without a logger. Strings only: no token, no peer.
    struct GateDiagnostic: Equatable, Sendable {
        var refusal: StartRefusal?
        var conditions: StartConditions
        var capabilities: RangingCapabilities
        /// Token-free qualifier for the two post-gate refusals: an exchange refusal name, a `SetupError` case name,
        /// or the first failed reply check (`replyRejection`).
        var detail: String?
        var line: String
    }
    /// Called exactly once per `start` attempt (refusal or not).
    var onGateDiagnostic: ((GateDiagnostic) -> Void)?
    #endif
    #if DEBUG
    /// UWB-FIND-TOKEN: reports `(friendID, localToken)` right after the local `NISession` minted it, so the in-band
    /// `RANGE` exchange can answer a peer's request with a token that belongs to the session that is actually
    /// running. Declared and called only in a DEBUG build — nothing here exists in a Release build.
    var onLocalToken: ((_ friendID: Data, _ token: Data) -> Void)?
    /// UWB-TOKEN-RACE: the session that minted the last reported token has ended (`finish`). The exchange must stop
    /// answering with it.
    var onLocalTokenRetracted: (() -> Void)?
    #endif

    /// - Parameter staleAfter: how old a sample may be and still count as fresh. Defaults to the one constant the
    ///   Find copy also uses (`UWBFindDistance.staleAfterSeconds`), so "old" means the same thing on both sides.
    init(native: NativePeerRanging, exchange: AuthenticatedRangingExchange? = nil,
         enabled: Bool = false, staleAfter: TimeInterval = UWBFindDistance.staleAfterSeconds,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.native = native
        self.exchange = exchange
        self.isEnabled = enabled
        self.staleAfter = max(0.01, staleAfter)
        self.clock = clock
    }

    var isHardwareAvailable: Bool { native.isAvailable }
    var isExchangeAvailable: Bool { exchange?.isAvailable ?? false }

    /// UWB-FIND-GATE-DIAG: everything the debug line reads, in one place — including the other vocabulary.
    var diagnostics: Diagnostics {
        Diagnostics(
            lastRefusal: lastStartRefusal,
            lastRefusalAgeSec: lastStartRefusalAt.map { max(0, clock() - $0) },
            capabilities: native.capabilities,
            exchangePresent: exchange != nil,
            tokenRefusal: exchange?.lastRefusalName,
            tokenDeferred: exchange?.deferredRequestCount ?? 0,
            tokenStale: exchange?.staleRequestCount ?? 0
        )
    }

    /// The old `guard a, b, c, d, e else { return }`, in its original order, as a value the phone can print.
    ///
    /// `nativeAvailable` is the adapter's own composite (OS + app active + precise distance), so it is tested first
    /// and only then explained: the composite stays the single gate it always was, and the sub-answers only ever
    /// supply the *word* for the failure. Pure — no UIKit, no NearbyInteraction — so `UWBFindGateTests` reaches every
    /// case on Linux.
    nonisolated static func refusal(_ c: StartConditions) -> StartRefusal? {
        if !(c.flagEnabled || c.ignoringFlag) { return .flagOff }
        if !c.consented { return .noConsent }
        if !c.nativeAvailable {
            if !c.osSupported { return .niUnavailableOS }
            if !c.appActive { return .niUnavailableState }
            return .niUnavailableHardware
        }
        if !c.exchangePresent || !c.exchangeAvailable { return .noExchange }
        if c.cancelled { return .cancelled }
        return nil
    }

    /// The one line a field log needs: the verdict and the answers the gate read. `refused=none` means the gate
    /// passed. Strings only — never a token, never a peer id.
    nonisolated static func gateLine(
        refusal: StartRefusal?,
        _ c: StartConditions,
        caps: RangingCapabilities,
        detail: String? = nil
    ) -> String {
        var line = "find_gate refused=\(refusal?.rawValue ?? "none")"
        line += " flag=\(bit(c.flagEnabled || c.ignoringFlag)) consent=\(bit(c.consented))"
        line += " ni=\(bit(c.nativeAvailable))"
        if caps.measured {
            line += " os=\(bit(caps.osSupported)) active=\(bit(caps.appActive))"
            line += " precise=\(bit(caps.supportsPreciseDistance)) dir=\(bit(caps.supportsDirection))"
        } else {
            line += " caps=unknown"
        }
        line += " exchange=\(bit(c.exchangePresent))/\(bit(c.exchangeAvailable))"
        line += " cancelled=\(bit(c.cancelled))"
        if let detail, !detail.isEmpty { line += " detail=\(detail)" }
        return line
    }

    /// Which of the five reply checks refused a token, in the same order the guard applies them. Pure.
    ///
    /// This is the second vocabulary's *detail*: `peer_token_refused` alone would not tell a field run whether the
    /// peer withdrew consent, the nonce went stale or the response arrived after the 15 s window.
    nonisolated static func replyRejection(
        _ reply: AuthenticatedRangingReply,
        request: RangingExchangeRequest,
        consented: Bool,
        age: TimeInterval,
        maxAge: TimeInterval = 15
    ) -> String {
        if !consented { return "consent_withdrawn" }
        if reply.friendID != request.friendID { return "wrong_friend" }
        if reply.mode != request.mode { return "wrong_mode" }
        if reply.nonce != request.nonce { return "stale_nonce" }
        if !reply.peerConsented { return "peer_not_consented" }
        if reply.peerToken.isEmpty { return "empty_token" }
        if age >= maxAge { return "timed_out" }
        return "ok"
    }

    /// An error's own name only (`SetupError.unavailable`, `staleToken`, `CancellationError()`) — never interpolated
    /// data, so a token cannot ride a diagnostic by accident.
    nonisolated static func errorName(_ error: Error) -> String {
        String(describing: error)
    }

    nonisolated private static func bit(_ value: Bool) -> String { value ? "1" : "0" }

    /// Record a verdict and hand it to the app's log sink exactly once. The state write happens in every build; the
    /// sink is DEBUG-only (the `find_gate` record is a DEBUG event, like `uwb_exchange`).
    private func record(_ refusal: StartRefusal?, conditions: StartConditions, detail: String? = nil) {
        lastStartRefusal = refusal
        lastStartRefusalAt = refusal == nil ? nil : clock()
        #if DEBUG
        onGateDiagnostic?(GateDiagnostic(
            refusal: refusal,
            conditions: conditions,
            capabilities: native.capabilities,
            detail: detail,
            line: Self.gateLine(refusal: refusal, conditions, caps: native.capabilities, detail: detail)
        ))
        #endif
    }

    /// The conditions as they are right now, captured so the line and the decision describe the same instant.
    private func currentConditions(for friendID: Data, ignoringFlag: Bool) -> StartConditions {
        let caps = native.capabilities
        return StartConditions(
            flagEnabled: isEnabled,
            ignoringFlag: ignoringFlag,
            consented: consentedFriends.contains(friendID),
            nativeAvailable: native.isAvailable,
            osSupported: caps.osSupported,
            appActive: caps.appActive,
            supportsPreciseDistance: caps.supportsPreciseDistance,
            exchangePresent: exchange != nil,
            exchangeAvailable: exchange?.isAvailable ?? false,
            cancelled: Task.isCancelled
        )
    }

    func hasConsent(for friendID: Data) -> Bool {
        consentedFriends.contains(friendID)
    }

    /// The last observation for `friendID` **with its age**, whatever that age is. `nil` only when there is no
    /// observation at all (never started, stopped, or nothing has ever arrived).
    ///
    /// FIND-DISTANCE-TRUTH: this is what a gap should look like. The spike keeps the last sample on screen; the Find
    /// path may now do the same and print how old the number is, instead of going blank after two seconds.
    func lastSample(for friendID: Data) -> PrecisionSample? {
        guard friendID == selectedFriend, let (observation, timestamp) = fix else { return nil }
        return PrecisionSample(observation: observation, ageSeconds: max(0, clock() - timestamp))
    }

    /// The last observation only while it is **fresh** (`age < staleAfter`).
    ///
    /// This is the window the radar path needs — a ring drawn for a peer that stopped answering would be a lie —
    /// and it is deliberately *not* the Find path's rule any more: Find reads `lastSample` and prints the age
    /// (`UWBFindDistance.copy(_:ageSeconds:)`).
    func estimate(for friendID: Data) -> PrecisionObservation? {
        guard let sample = lastSample(for: friendID), !sample.isStale(staleAfter: staleAfter) else { return nil }
        return sample.observation
    }

    /// Record explicit local consent for this friend. Consent is held only in memory.
    func setConsent(_ granted: Bool, for friendID: Data) {
        if granted {
            consentedFriends.insert(friendID)
        } else {
            consentedFriends.remove(friendID)
            if selectedFriend == friendID { stop() }
        }
    }

    /// Call from a deliberate foreground Radar action for a paired friend.
    /// `ignoringFlag`: r6 Find mode starts NI for the found friend regardless of `linkup.radar2Uwb.v1`
    /// (still needs consent, hardware and an authenticated exchange).
    func start(friendID: Data, ignoringFlag: Bool = false) async {
        stop()
        // UWB-FIND-GATE-DIAG: the five conditions, as one value, so the refusal can be named instead of swallowed.
        let conditions = currentConditions(for: friendID, ignoringFlag: ignoringFlag)
        if let refusal = Self.refusal(conditions) {
            record(refusal, conditions: conditions)
            return
        }
        // The gate passed. Clear the previous verdict and say so once, so `refused=none` is also a record: an
        // attempt that got past the gate and then lost its token must not leave an old gate refusal on the screen.
        record(nil, conditions: conditions)

        let current = generation
        selectedFriend = friendID
        setState(.negotiating)
        guard generation == current else { return }
        let localToken: Data
        do {
            localToken = try native.prepare { [weak self] event in
                guard let self, self.generation == current else { return }
                self.handle(event)
            }
        } catch {
            // Was a silent swallow: `NISession` refusing to start is the same "UWB does nothing" shape as the gate.
            record(.sessionSetupFailed, conditions: conditions, detail: Self.errorName(error))
            if generation == current { stop() }
            return
        }
        guard generation == current else { return }
        #if DEBUG
        onLocalToken?(friendID, localToken)
        #endif
        let request = RangingExchangeRequest(
            friendID: friendID, mode: Self.mode, nonce: UUID(), localToken: localToken
        )
        let requestedAt = clock()
        // The gate above proved an exchange exists; this unwrap is for the compiler only.
        guard let exchange else { return }
        let reply: AuthenticatedRangingReply
        do {
            reply = try await exchange.exchangeToken(request)
        } catch {
            // Second vocabulary: the peer's TOKEN never arrived. The exchange's own word is the detail.
            record(.peerTokenRefused, conditions: conditions,
                   detail: exchange.lastRefusalName ?? Self.errorName(error))
            if generation == current { stop() }
            return
        }
        guard generation == current else { return }
        if Task.isCancelled {
            record(.cancelled, conditions: conditions, detail: "during_exchange")
            if generation == current { stop() }
            return
        }
        let consented = consentedFriends.contains(friendID)
        let rejection = Self.replyRejection(
            reply, request: request, consented: consented, age: clock() - requestedAt
        )
        guard rejection == "ok" else {
            record(.peerTokenRefused, conditions: conditions, detail: rejection)
            stop()
            return
        }
        setState(.waiting)
        guard generation == current else { return }
        do {
            try native.run(peerToken: reply.peerToken)
        } catch {
            record(.sessionSetupFailed, conditions: conditions, detail: "run:\(Self.errorName(error))")
            if generation == current { stop() }
            return
        }
        watchForSilence(generation: current, conditions: conditions, since: clock())
    }

    /// UWB-TOKEN-RACE review B (RB-1): a session that runs but never ranges — the peer's token came from a session
    /// that died in transit, or the peer left Find — used to sit in `.waiting` for the rest of the demo with no
    /// refusal, so nothing retried. After `silenceRestartSec` without a sample it is ended as `peerTokenRefused`
    /// (`detail=silent`), which is exactly what the Find retry loop heals.
    private func watchForSilence(generation current: UUID, conditions: StartConditions, since runAt: TimeInterval) {
        silenceWatch?.cancel()
        silenceWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled, let self, self.generation == current else { return }
                let lastHeard = self.fix?.1 ?? runAt
                if Self.isSilent(state: self.state, lastHeardAt: lastHeard, now: self.clock()) {
                    self.record(.peerTokenRefused, conditions: conditions, detail: "silent")
                    self.stop()
                    return
                }
            }
        }
    }

    /// Seconds a running session may go without any sample before it is restarted.
    nonisolated static let silenceRestartSec: TimeInterval = 10

    /// Pure rule for `watchForSilence`: only a `.waiting` session (running, no fresh sample) that has heard nothing
    /// for `silenceRestartSec`. A ranging session (`.precision`) is never silent.
    nonisolated static func isSilent(state: State, lastHeardAt: TimeInterval, now: TimeInterval) -> Bool {
        state == .waiting && now - lastHeardAt >= silenceRestartSec
    }

    /// UWB-TOKEN-RACE: pause between two Find attempts. Short, because the friend is usually opening Find right now.
    nonisolated static let findRetryDelaySec: TimeInterval = 1.0
    /// UWB-TOKEN-RACE: at most this many attempts per opening of Find (~9 s each: 8 s wait + 1 s pause, ~5 min).
    nonisolated static let findMaxAttempts = 32

    /// Pure retry rule: a stopped session whose last attempt lost the peer's token (or went silent), or that ended
    /// with no refusal at all (NI `.lost`), while Find still holds consent for the friend, under the attempt cap.
    /// A gate refusal (hardware, OS, flag, no exchange) does not heal by retrying.
    nonisolated static func shouldRetryFind(
        attempt: Int,
        consented: Bool,
        state: State,
        lastRefusal: StartRefusal?
    ) -> Bool {
        attempt < findMaxAttempts && consented && state == .bluetooth
            && (lastRefusal == .peerTokenRefused || lastRefusal == nil)
    }

    /// Call on Radar exit, app background, selected friend change, or consent withdrawal.
    func stop() {
        finish(in: .bluetooth)
    }

    private func finish(in next: State) {
        generation = UUID()
        expiry?.cancel()
        expiry = nil
        silenceWatch?.cancel()
        silenceWatch = nil
        fix = nil
        selectedFriend = nil
        native.stop()
        #if DEBUG
        onLocalTokenRetracted?()
        #endif
        setState(next)
    }

    private func handle(_ event: PrecisionRangingEvent) {
        switch event {
        case let .configured(cameraAssistance):
            // FIND-DISTANCE-TRUTH: report the choice; it changes accuracy, so it must never be silent.
            self.cameraAssistance = cameraAssistance
            onConfiguration?(cameraAssistance)
        case .denied:
            if let selectedFriend { consentedFriends.remove(selectedFriend) }
            finish(in: .denied)
        case .lost:
            stop()
        case .observation(let observation):
            guard state == .waiting || state == .precision else { return }
            expiry?.cancel()
            guard let observation, observation.meters.isFinite, observation.meters >= 0 else {
                fix = nil
                setState(.waiting)
                return
            }
            let current = generation
            fix = (observation, clock())
            expiry = Task { [weak self, staleAfter] in
                try? await Task.sleep(nanoseconds: UInt64(staleAfter * 1_000_000_000))
                guard !Task.isCancelled, let self, self.generation == current else { return }
                // FIND-DISTANCE-TRUTH: mark the session quiet, do NOT delete the measurement. `estimate(for:)`
                // already refuses a stale sample for the radar, and Find keeps the number with its age.
                // Erasing `fix` here is what used to blank the distance and the arrow on a momentary gap.
                self.setState(.waiting)
            }
            setState(.precision)
        }
    }

    private func setState(_ state: State) {
        self.state = state
        onChange?()
    }
}
