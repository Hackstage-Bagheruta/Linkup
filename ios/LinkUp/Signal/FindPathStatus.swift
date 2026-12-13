#if DEBUG
import Foundation

/// UWB-GUIDED-TURN — "which screen was the phone actually on?" for a field run.
///
/// # The failure this answers
///
/// A two-phone field test of this feature was run in the UWB **spike sheet** (Settings › Developer) instead of Find.
/// The pulled `linkup-events.jsonl` showed `uwb_sample` 667 on one phone and 691 on the other, distances 2–373 cm and
/// symmetric timestamps — the radio ranged perfectly — while `find_sessions = 0`, `find_uwb_used = 0` and
/// `velocity_sample = 0` on BOTH phones. Nothing on either screen said "you are not in Find", so an hour of ranging
/// tested the one path nobody was improving.
///
/// This type turns those counters into one monospaced line plus a verdict, so a tester who sees `find_uwb_used 0`
/// while walking knows instantly that the session is not in Find — instead of reporting "the arrow does not appear".
///
/// Pure: counts in, text out. `FindPathStatusTests` pins the line and every verdict. No coordinates, no peer id: the
/// peer appears only as "open friend" / "not the open friend", exactly the identity the tester already knows.
public enum FindPathStatus {
    /// UWB-FIND-GATE-DIAG (task e97f4f81): the capability answers the Find start gate reads, as the phone reports
    /// them. `measured == false` means the adapter could not itemise them, and the line says `unknown` rather than
    /// printing four guesses.
    public struct Capabilities: Equatable, Sendable {
        public var osSupported: Bool
        public var appActive: Bool
        public var preciseDistance: Bool
        public var direction: Bool
        public var measured: Bool

        public init(
            osSupported: Bool = false,
            appActive: Bool = false,
            preciseDistance: Bool = false,
            direction: Bool = false,
            measured: Bool = false
        ) {
            self.osSupported = osSupported
            self.appActive = appActive
            self.preciseDistance = preciseDistance
            self.direction = direction
            self.measured = measured
        }
    }

    /// The vocabulary split, in one place.
    ///
    /// A Find attempt can refuse at two different stages and the two used to be indistinguishable on the phone:
    /// * `sessionStart` — the Nearby Interaction session never existed (`PrecisionRanging.StartRefusal`).
    /// * `tokenRequest` — the session existed locally, but the peer's discovery token never arrived
    ///   (`UWBRangeTokenExchange`'s `UWBRangeTokenRefusal`, with its own `requestsSent`/`requestsAnswered` counters).
    ///
    /// Field run #2 could not tell these apart, so `find_uwb_used = 0` with zero `RANGE 0x08` frames was read as
    /// "UWB does nothing" instead of "the gate refused before any token was asked for".
    public enum RefusalStage: String, Equatable, Sendable, CaseIterable {
        case sessionStart = "session_start"
        case tokenRequest = "token_request"
    }

    /// One refusal, named with the stage that produced it.
    public struct Refusal: Equatable, Sendable {
        public var stage: RefusalStage
        public var name: String

        public init(stage: RefusalStage, name: String) {
            self.stage = stage
            self.name = name
        }
    }

    /// Everything the line and the verdict read. Assembled by `AppState.debugFindPathStatus`.
    public struct Inputs: Equatable, Sendable {
        /// `relay_stats.find_sessions`: incremented by `startFind`, i.e. by opening Find on a friend.
        public var findSessions: Int
        /// `relay_stats.find_uwb_used`: Find sessions that actually received a UWB fix.
        public var findUWBUsed: Int
        /// How many `velocity_sample` records were written (0 = the motion path never produced an estimate).
        public var velocitySamples: Int
        /// `OwnVelocitySource.isRunning`: the source was STARTED — which is `startFind`'s doing, not the estimator's.
        public var motionSourceStarted: Bool
        /// Is Find open right now.
        public var findOpen: Bool
        /// Is the `RANGE` token exchange wired at all (`linkup.uwbRangeTokenExchange.v1` + DEBUG).
        public var rangeExchangeWired: Bool
        public var rangeRequestsSent: Int
        public var rangeRequestsAnswered: Int
        public var rangeResponsesAccepted: Int
        /// UWB-RANGE-STALE-TOKEN: peer requests this side had to defer (no local token yet) and refusals whose
        /// reason was `staleToken`. Printed next to the request counters so one walk separates "nobody answered in
        /// time" (`defer 1 · stale 1`) from "the wrong phone answered" (`last wrong_peer`).
        public var rangeRequestsDeferred: Int
        public var rangeStaleRefusals: Int
        /// The exchange's last refusal name, if any (never a token).
        public var lastRefusal: String?
        /// Is the live Nearby Interaction peer the friend Find is open for.
        public var activePeerIsOpenFriend: Bool
        /// The observed turn (`TurnGuidance`): phase name, accumulated degrees, PDR travel, latched arrow.
        public var turnPhase: String
        public var turnDeg: Int
        public var travelM: Double
        public var arrowHeld: Bool
        /// UWB-MEASURED-PITCH (31bc4253): where the Find azimuth's pitch came from on this tick —
        /// `measured 37 deg` when a CoreMotion gravity sample drove the projection, `assumed 45 deg` when it fell back
        /// to the historical constant (Motion & Fitness denied, no sample yet, or a non-finite vector). This is the one
        /// field a tester needs to confirm the fix on a phone: tilt the phone flat and the number must follow.
        public var pitch: String
        /// Why the range-rate solver has no bearing right now (`RangeRateBearingTracker.Outcome.reason`), or nil when
        /// it has one / has not tried. This is the sentence the next field run needs instead of "the arrow did not
        /// appear": `peer_stationary`, `motion_too_small`, `mirror_ambiguous`, …
        public var refusal: String?
        /// FIND-DIRECTION-UI-TRUTH (task b38e79f6): WHICH arrow was on screen — `measured` (Nearby Interaction's own
        /// `NINearbyObject.direction`) or `solved` (our own range-rate solver, held by `BearingLatch`). `nil` with
        /// `arrowHeld == true` means the caller did not say.
        ///
        /// This is the field question the 15 Pro report left open: `direction=false` on every session means every
        /// arrow those phones ever drew was `solved`, and nothing on the screen or in the log said so.
        public var arrowOrigin: FindArrowTruth.Origin?
        /// Age of the drawn angle, seconds. For `measured` this is the sample age; for `solved` it is the age of the
        /// HOLD, which is the number that can reach `FindArrowTruth.solvedHoldMaxAgeSec` while ranges keep arriving.
        public var arrowAgeSec: Double?

        // MARK: UWB-FIND-GATE-DIAG (task e97f4f81)
        /// `PrecisionRanging.StartRefusal.rawValue` for the last Find start attempt: why no Nearby Interaction session
        /// ran. `nil` when the last attempt got past the gate (or Find was never started).
        public var sessionRefusal: String?
        /// Age of `sessionRefusal` in seconds, so a stale verdict from an earlier Find is not read as this one.
        public var sessionRefusalAgeSec: Double?
        /// The capability answers the gate reads (`supportsPreciseDistanceMeasurement`, `supportsDirectionMeasurement`,
        /// app active, OS).
        public var capabilities: Capabilities

        public init(
            findSessions: Int = 0,
            findUWBUsed: Int = 0,
            velocitySamples: Int = 0,
            motionSourceStarted: Bool = false,
            findOpen: Bool = false,
            rangeExchangeWired: Bool = false,
            rangeRequestsSent: Int = 0,
            rangeRequestsAnswered: Int = 0,
            rangeResponsesAccepted: Int = 0,
            rangeRequestsDeferred: Int = 0,
            rangeStaleRefusals: Int = 0,
            lastRefusal: String? = nil,
            activePeerIsOpenFriend: Bool = false,
            turnPhase: String = "walking",
            turnDeg: Int = 0,
            travelM: Double = 0,
            arrowHeld: Bool = false,
            pitch: String = FindPathStatus.assumedPitch,
            refusal: String? = nil,
            arrowOrigin: FindArrowTruth.Origin? = nil,
            arrowAgeSec: Double? = nil,
            sessionRefusal: String? = nil,
            sessionRefusalAgeSec: Double? = nil,
            capabilities: Capabilities = Capabilities()
        ) {
            self.findSessions = findSessions
            self.findUWBUsed = findUWBUsed
            self.velocitySamples = velocitySamples
            self.motionSourceStarted = motionSourceStarted
            self.findOpen = findOpen
            self.rangeExchangeWired = rangeExchangeWired
            self.rangeRequestsSent = rangeRequestsSent
            self.rangeRequestsAnswered = rangeRequestsAnswered
            self.rangeResponsesAccepted = rangeResponsesAccepted
            self.rangeRequestsDeferred = rangeRequestsDeferred
            self.rangeStaleRefusals = rangeStaleRefusals
            self.lastRefusal = lastRefusal
            self.activePeerIsOpenFriend = activePeerIsOpenFriend
            self.turnPhase = turnPhase
            self.turnDeg = turnDeg
            self.travelM = travelM
            self.arrowHeld = arrowHeld
            self.pitch = pitch
            self.refusal = refusal
            self.arrowOrigin = arrowOrigin
            self.arrowAgeSec = arrowAgeSec
            self.sessionRefusal = sessionRefusal
            self.sessionRefusalAgeSec = sessionRefusalAgeSec
            self.capabilities = capabilities
        }
    }

    /// The one thing the line is there to tell a tester. Raw values are for the log/screen, not the wire.
    public enum Verdict: String, Equatable, Sendable, CaseIterable {
        /// Find was never opened (or is closed now): whatever is being tested is not the Find path.
        case notInFind = "not_in_find"
        /// Find is open but the own-velocity source was never started, so the solver has no velocity at all.
        case motionOff = "motion_off"
        /// Find is open and the motion source runs, but no UWB fix has reached the screen.
        case noUWB = "no_uwb"
        /// Find is open and UWB fixes are arriving: the path under test is live.
        case ranging = "ranging"
    }

    /// The counters, on one monospaced line.
    public static func line(_ i: Inputs) -> String {
        [
            "find_sessions \(i.findSessions)",
            "find_uwb_used \(i.findUWBUsed)",
            "velocity_sample \(i.velocitySamples)",
            "motion \(i.motionSourceStarted ? "started" : "not started")",
            "exchange \(exchangeText(i))",
            "peer \(i.activePeerIsOpenFriend ? "open friend" : "not the open friend")",
            "turn \(i.turnPhase) \(i.turnDeg) deg",
            "travel \(travelText(i.travelM))",
            "pitch \(i.pitch)",
            "arrow \(FindArrowTruth.arrowText(held: i.arrowHeld, origin: i.arrowOrigin, ageSeconds: i.arrowAgeSec))",
            "gate \(gateText(i))",
            "caps \(capsText(i.capabilities))",
        ].joined(separator: " · ") + refusalSuffix(i)
    }

    /// What to do about it, in one sentence.
    ///
    /// UWB-FIND-GATE-DIAG: a refused session start comes first, because it explains every other number on the line —
    /// `find_uwb_used 0` with `gate ni_unavailable_state` is a foregrounding bug, while the same counter with
    /// `gate ok` is a token/radio problem.
    public static func headline(_ i: Inputs) -> String {
        if i.findOpen, let gate = sessionRefusalHeadline(i) { return gate }
        switch verdict(i) {
        case .notInFind:
            if i.findSessions == 0 {
                return "find_sessions = 0: Find has never been opened on this phone. Open it from the radar card — "
                    + "the UWB spike screen does not run this path."
            }
            return "Find is closed right now (find_sessions = \(i.findSessions)). Reopen it from the radar card."
        case .motionOff:
            return "Find is open but the own-velocity source is NOT started: the range-rate solver has no velocity, "
                + "so no arrow can be recovered. Check the motion permission for LinkUp."
        case .noUWB:
            return "Find is open but find_uwb_used = 0: no UWB fix has reached this screen yet. Check the exchange "
                + "line and that both phones have Find open on the same friend."
        case .ranging:
            return "Find path live: UWB fixes are reaching the screen."
        }
    }

    /// The verdict, in the order a tester should read it: in Find at all → motion running → UWB arriving.
    public static func verdict(_ i: Inputs) -> Verdict {
        if i.findSessions == 0 || !i.findOpen { return .notInFind }
        if !i.motionSourceStarted { return .motionOff }
        if i.findUWBUsed == 0 { return .noUWB }
        return .ranging
    }

    /// Both stages in one list, in the order they happen: session start first, then the token request. Empty when
    /// neither refused. This is the "one place" the two vocabularies meet — the line, the headline and the tests all
    /// read it from here.
    public static func refusals(_ i: Inputs) -> [Refusal] {
        var out: [Refusal] = []
        if let session = i.sessionRefusal, !session.isEmpty {
            out.append(Refusal(stage: .sessionStart, name: session))
        }
        if i.rangeExchangeWired, let token = i.lastRefusal, !token.isEmpty {
            out.append(Refusal(stage: .tokenRequest, name: token))
        }
        return out
    }

    /// `ok`, or the session-start refusal with its age: `ni_unavailable_state (4s)`. An age the phone cannot report
    /// is omitted rather than printed as `0s`.
    static func gateText(_ i: Inputs) -> String {
        guard let name = i.sessionRefusal, !name.isEmpty else { return "ok" }
        guard let age = i.sessionRefusalAgeSec, age.isFinite else { return name }
        return "\(name) (\(ageText(age)))"
    }

    /// `ok`/`unknown` or the four answers in the order the gate reads them.
    static func capsText(_ c: Capabilities) -> String {
        guard c.measured else { return "unknown" }
        return "os \(c.osSupported ? "ok" : "old") · active \(c.appActive ? "yes" : "no")"
            + " · precise \(c.preciseDistance ? "yes" : "no") · dir \(c.direction ? "yes" : "no")"
    }

    /// The one sentence for a refused session start, or nil when there is none to explain.
    public static func sessionRefusalHeadline(_ i: Inputs) -> String? {
        guard let name = i.sessionRefusal, !name.isEmpty else { return nil }
        let age = i.sessionRefusalAgeSec.flatMap { $0.isFinite ? ageText($0) : nil }
        let when = age.map { " (\($0) ago)" } ?? ""
        let p = i.capabilities
        switch name {
        case "flag_off":
            return "Find could not start UWB: flag_off — linkup.radar2Uwb.v1 is off and this call did not come from "
                + "Find's own start path\(when)."
        case "no_consent":
            return "Find could not start UWB: no_consent — this friend has no in-memory consent on this phone\(when). "
                + "Reopen Find on the same friend."
        case "ni_unavailable_os":
            return "Find could not start UWB: ni_unavailable_os — Nearby Interaction needs iOS 17 or newer\(when)."
        case "ni_unavailable_state":
            return "Find could not start UWB: ni_unavailable_state — the app was not ACTIVE when the session was "
                + "asked for\(when) (backgrounded, or still launching). Open Find with the app in the foreground; "
                + "this one is not a radio problem."
        case "ni_unavailable_hardware":
            return "Find could not start UWB: ni_unavailable_hardware — this iPhone reports no precise-distance "
                + "radio\(when) (SE 2/3 and 16e have none), or the adapter could not itemise it"
                + (p.measured ? " (precise \(p.preciseDistance ? "yes" : "no"), active \(p.appActive ? "yes" : "no"))" : "")
                + "."
        case "no_exchange":
            return "Find could not start UWB: no_exchange — the RANGE token exchange is not wired\(when) "
                + "(linkup.uwbRangeTokenExchange.v1 + a DEBUG build). No token request can leave this phone."
        case "cancelled":
            return "Find could not start UWB: cancelled — the start was already cancelled\(when). Reopen Find."
        case "session_setup_failed":
            return "Find could not start UWB: session_setup_failed — NISession itself refused\(when); the detail is "
                + "in the find_gate record."
        case "peer_token_refused":
            return "Find got a session locally but never the peer's token: peer_token_refused\(when) — see the "
                + "exchange line for the exchange's own word (requests/answers) and the find_gate detail."
        default:
            return "Find could not start UWB: \(name)\(when)."
        }
    }

    /// `4s`, `1.2s`, `45s` — whole seconds above ten, one decimal below, so the line stays short.
    static func ageText(_ seconds: Double) -> String {
        guard seconds.isFinite else { return "0s" }
        let clamped = min(max(seconds, 0), 86_400)
        if clamped >= 10 { return "\(Int(clamped.rounded()))s" }
        return String(format: "%.1fs", clamped)
    }

    /// ` · why <reason>` while there is no arrow and the solver has refused one, else nothing. The reason is the
    /// solver's own vocabulary, so the line answers "why is there no arrow?" without a log pull.
    static func refusalSuffix(_ i: Inputs) -> String {
        guard !i.arrowHeld, let reason = i.refusal, !reason.isEmpty else { return "" }
        return " · why \(reason)"
    }

    /// The constant the pitch falls back to, in the line's vocabulary. Kept here so the line has one spelling of
    /// "assumed" and a test can pin it.
    public static let assumedPitch = "assumed 45 deg"

    /// `off` when the exchange was never wired, else its counters and its last refusal name.
    ///
    /// UWB-RANGE-STALE-TOKEN: `defer` and `stale` are printed only when they are non-zero, so the line stays short in
    /// the normal case and a run that lost the mint-then-answer race says so on the phone.
    static func exchangeText(_ i: Inputs) -> String {
        guard i.rangeExchangeWired else { return "off" }
        var counters = "req \(i.rangeRequestsSent)/ans \(i.rangeRequestsAnswered)/ok \(i.rangeResponsesAccepted)"
        if i.rangeRequestsDeferred > 0 { counters += "/defer \(i.rangeRequestsDeferred)" }
        if i.rangeStaleRefusals > 0 { counters += "/stale \(i.rangeStaleRefusals)" }
        guard let refusal = i.lastRefusal, !refusal.isEmpty else { return counters }
        return "\(counters) · last \(refusal)"
    }

    /// `2.1 m`, clamped to 0…999, one decimal — a tenth of a metre is the resolution the 1.68 m floor is read at.
    /// A non-finite travel is not a distance and reads as 0.
    static func travelText(_ metres: Double) -> String {
        guard metres.isFinite else { return "0.0 m" }
        return String(format: "%.1f m", min(max(metres, 0), 999))
    }
}
#endif
