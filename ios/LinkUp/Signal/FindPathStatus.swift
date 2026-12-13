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
            lastRefusal: String? = nil,
            activePeerIsOpenFriend: Bool = false,
            turnPhase: String = "walking",
            turnDeg: Int = 0,
            travelM: Double = 0,
            arrowHeld: Bool = false,
            pitch: String = FindPathStatus.assumedPitch,
            refusal: String? = nil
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
            self.lastRefusal = lastRefusal
            self.activePeerIsOpenFriend = activePeerIsOpenFriend
            self.turnPhase = turnPhase
            self.turnDeg = turnDeg
            self.travelM = travelM
            self.arrowHeld = arrowHeld
            self.pitch = pitch
            self.refusal = refusal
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
            "arrow \(i.arrowHeld ? "held" : "none")",
        ].joined(separator: " · ") + refusalSuffix(i)
    }

    /// What to do about it, in one sentence.
    public static func headline(_ i: Inputs) -> String {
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
    static func exchangeText(_ i: Inputs) -> String {
        guard i.rangeExchangeWired else { return "off" }
        let counters = "req \(i.rangeRequestsSent)/ans \(i.rangeRequestsAnswered)/ok \(i.rangeResponsesAccepted)"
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
