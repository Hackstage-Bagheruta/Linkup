#if DEBUG
import Foundation

/// FIND-DIRECTION-TELEMETRY (task b38e79f6) — one LOG-v1 record **per obtained Find arrow**, carrying the numbers
/// that decide whether that arrow is a measurement or a coin flip.
///
/// # Why this exists, and why it is not a `uwb_sample` twin
///
/// The field report is "distance is good, the arrow sometimes points plainly the wrong way". On an iPhone 15 Pro
/// there is no native direction to blame: `NINearbyObject.direction` is `nil` on every sample (`has_direction 0%`,
/// `uwb_caps direction=false, precise_distance=true`). The arrow that IS drawn comes from the own-velocity solver —
/// `RangeRateBearing`, fed by the walker's pedometer/heading velocity and the peer's UWB range RATE, gated by
/// `BearingLatch` and prompted by `TurnGuidance` ("turn left or right until the arrow appears").
///
/// That solver has a structural property the log could not previously show: a range derivative
/// (`rho_dot = r_hat . delta_v`) is **mirror-symmetric about the walk direction**. Two bearings, one on each side of
/// the path, fit the same `rho_dot` sequence — and `RangeRateBearing.solveNearField` already computes both on every
/// solve in order to refuse the ambiguous case. The runner-up used to be discarded, so a pulled log could say "an
/// arrow was drawn at 137 deg" and never "and the other candidate was 43 deg, 94 deg away, for 2 % more cost".
///
/// One record per OBTAINED ARROW (not per NI sample, not per tick) is the right rate: it is exactly the population
/// the complaint is about, it is a handful of records per walk instead of thousands, and every one of them can be
/// compared against a true bearing the tester writes down.
///
/// # What this is not
///
/// * Not a `uwb_sample` replacement — that event still owns the raw distance stream and stays untouched.
/// * Not an `arrow_obtained` change — that event's three keys are pinned by `GuidedTurnLogTests`, and LOG-v1's
///   addendum rule is that an existing name keeps its meaning, so a richer record is a NEW name.
/// * Not a release artifact: the type, the `LogEventName` case and every call site are inside `#if DEBUG`, and
///   `tools/release_leak_sweep.py` (I1/I2) proves no debug-only declaration escaped.
/// * No peer id and no token. The record says `peer_open` (the arrow's peer is the friend Find is open for) and
///   `walk` (an ordinal that restarts at 1 for each Find session) — the identity the tester already knows, and
///   nothing that identifies a person to anyone else.
public enum FindBearingEvent {
    /// The `ev` value. A new name, so no existing meaning moves.
    public static let name = "find_bearing"

    // MARK: - Detail keys (pinned by `FindBearingEventTests`)

    /// The absolute bearing the arrow is drawn from, degrees clockwise from north, whole degrees.
    public static let bearingKey = "bearing_deg"
    /// The angle actually drawn on screen: `bearing - heading`, in (-180, 180]. This is what the user calls wrong.
    public static let arrowKey = "arrow_deg"
    /// The solver's own 1-sigma for that bearing, whole degrees.
    public static let sigmaKey = "sigma_deg"
    /// The bearing the search chose (`RangeRateBearing.Candidates.chosenDeg`).
    public static let candidateAKey = "cand_a_deg"
    /// The OTHER basin, at least `mirrorSeparationDeg` away. The arrow the solver could have drawn instead.
    public static let candidateBKey = "cand_b_deg"
    /// Shortest absolute separation between the two candidates, degrees.
    public static let separationKey = "sep_deg"
    /// `(mirrorCost - chosenCost) / chosenCost`, in whole percent. `0..110` is the `mirror_ambiguous` refusal band
    /// (the solver compares the DIFFERENCE against `ambiguousCostRatio` = 1.1, so the band reaches a twin costing
    /// 2.1x as much — see `RangeRateBearing.Candidates`); `-1` means the two were not both available on this solve.
    public static let marginKey = "margin_pct"
    /// Whether the solver refused this window as `mirror_ambiguous` (the arrow came from somewhere else, or not at all).
    public static let ambiguousKey = "ambiguous"
    /// Range rate of the peer's distance at the middle of the solve window, signed, in whole centimetres/second.
    /// Negative = closing. Kept integral and signed: the sign is what tells "walking at" from "walking past".
    public static let rangeRateKey = "range_rate_cms"
    /// The walker's own travel since Find opened, whole centimetres.
    public static let travelKey = "travel_cm"
    /// The walker's own travel since the guidance prompt last changed, whole centimetres.
    public static let travelPromptKey = "travel_prompt_cm"
    /// The observed turn (`TurnGuidance.turnDeg`), signed whole degrees: a left turn is negative.
    public static let turnKey = "turn_deg"
    /// The heading change across the solver's own window, signed whole degrees. This is the quantity that breaks the
    /// mirror: 0 deg across the window means the two candidates are genuinely undecidable.
    public static let windowTurnKey = "win_turn_deg"
    /// Path curvature over that window, whole degrees per metre of own travel. `0` = a straight walk.
    public static let curveKey = "curve_deg_m"
    /// Magnetic heading, whole degrees, or -1 when the platform did not report one.
    public static let headingMagKey = "hdg_mag"
    /// True heading, whole degrees, or -1 when the platform could not resolve it (no location / no declination).
    public static let headingTrueKey = "hdg_true"
    /// `true - magnetic`, whole degrees, or -1 when either is unavailable. A constant non-zero value here is the
    /// magnetic-vs-true skew every bearing built from a magnetic heading inherits.
    public static let declinationKey = "decl_deg"
    /// `CLHeading.headingAccuracy`, whole degrees, or -1 when unknown.
    public static let headingAccuracyKey = "hdg_acc_deg"
    /// Age of the solve the arrow came from, milliseconds.
    public static let arrowAgeKey = "arrow_age_ms"
    /// Whether that solve is inside `RangeRateBearingTracker.freshness`.
    public static let freshKey = "fresh"
    /// The peer's measured distance when the arrow was obtained, whole centimetres; `-1` = no finite distance.
    public static let distanceKey = "distance_cm"
    /// `velocity` | `native` | `none` — which branch of `RangeRateBearing` produced the bearing, i.e. whether the
    /// arrow came from the walk solve or from an OS direction this project has never seen on an iPhone 15 Pro.
    public static let sourceKey = "source"
    /// Ordinal of the Find session this arrow belongs to (1 for the first Find of the launch). Groups a walk.
    public static let walkKey = "walk"
    /// Whether the arrow's peer is the friend Find is open for.
    public static let peerOpenKey = "peer_open"
    /// Number of `delta-v` pairs in the solve window.
    public static let pairsKey = "pairs"
    /// `pitch measured 37 deg` / `pitch assumed 45 deg` — the projection's own free parameter, which the
    /// `UWB-MEASURED-PITCH` finding (31bc4253) named as the dominant term for a NATIVE direction.
    public static let pitchKey = "pitch"

    /// Every key this event writes, in the order a report reads them. Tests assert the set, not the order.
    public static let keys: [String] = [
        bearingKey, arrowKey, sigmaKey, candidateAKey, candidateBKey, separationKey, marginKey, ambiguousKey,
        rangeRateKey, travelKey, travelPromptKey, turnKey, windowTurnKey, curveKey, headingMagKey, headingTrueKey,
        declinationKey, headingAccuracyKey, arrowAgeKey, freshKey, distanceKey, sourceKey, walkKey, peerOpenKey,
        pairsKey, pitchKey,
    ]

    /// The sentinel for "this number does not exist", used by `margin_pct`, `range_rate_cms`, `distance_cm`, the
    /// three heading keys and `hdg_acc_deg`. `-1` and never `0`, for the same reason `uwb_sample` uses `-1` for a
    /// missing distance: a zero is a measurement, an absence is not.
    public static let noValue = -1

    // MARK: - Inputs

    /// Everything one obtained arrow is described by. Every field is a plain number or name that a caller already
    /// has at the obtain site; nothing here is derived from wall-clock time or from the radio.
    public struct Inputs: Equatable, Sendable {
        /// Absolute bearing the arrow is drawn from, degrees from north.
        public var bearingDeg: Double
        /// The live heading used to draw it, degrees from north, or `nil` when the compass is not usable.
        public var headingDeg: Double?
        public var sigmaDeg: Double
        /// The solver's two basins, or `nil` when the solve had none.
        public var candidates: RangeRateBearing.Candidates?
        /// Signed range rate at the middle of the window, m/s. `nil` when the solve produced none.
        public var rangeRateMps: Double?
        /// PDR travel since Find opened, metres.
        public var travelM: Double
        /// PDR travel since the guidance prompt last changed, metres.
        public var travelSincePromptM: Double
        /// `TurnGuidance.turnDeg`, signed degrees.
        public var turnDeg: Double
        /// Heading change across the solver window, signed degrees.
        public var windowTurnDeg: Double?
        /// Own travel across the solver window, metres (the denominator of the curvature).
        public var windowTravelM: Double?
        public var headingMagneticDeg: Double?
        public var headingTrueDeg: Double?
        public var headingAccuracyDeg: Double?
        /// Age of the solve this arrow came from, seconds.
        public var arrowAgeSeconds: Double
        /// Whether that age is inside `RangeRateBearingTracker.freshness`.
        public var fresh: Bool
        public var distanceM: Double?
        /// `native` | `velocity` | `none`.
        public var source: String
        public var walk: Int
        public var peerOpen: Bool
        public var pairs: Int
        /// `pitch measured 37 deg` / `pitch assumed 45 deg`.
        public var pitch: String

        public init(
            bearingDeg: Double,
            headingDeg: Double? = nil,
            sigmaDeg: Double,
            candidates: RangeRateBearing.Candidates? = nil,
            rangeRateMps: Double? = nil,
            travelM: Double = 0,
            travelSincePromptM: Double = 0,
            turnDeg: Double = 0,
            windowTurnDeg: Double? = nil,
            windowTravelM: Double? = nil,
            headingMagneticDeg: Double? = nil,
            headingTrueDeg: Double? = nil,
            headingAccuracyDeg: Double? = nil,
            arrowAgeSeconds: Double = 0,
            fresh: Bool = true,
            distanceM: Double? = nil,
            source: String = RangeRateBearing.Source.velocity.rawValue,
            walk: Int = 1,
            peerOpen: Bool = true,
            pairs: Int = 0,
            pitch: String = ""
        ) {
            self.bearingDeg = bearingDeg
            self.headingDeg = headingDeg
            self.sigmaDeg = sigmaDeg
            self.candidates = candidates
            self.rangeRateMps = rangeRateMps
            self.travelM = travelM
            self.travelSincePromptM = travelSincePromptM
            self.turnDeg = turnDeg
            self.windowTurnDeg = windowTurnDeg
            self.windowTravelM = windowTravelM
            self.headingMagneticDeg = headingMagneticDeg
            self.headingTrueDeg = headingTrueDeg
            self.headingAccuracyDeg = headingAccuracyDeg
            self.arrowAgeSeconds = arrowAgeSeconds
            self.fresh = fresh
            self.distanceM = distanceM
            self.source = source
            self.walk = walk
            self.peerOpen = peerOpen
            self.pairs = pairs
            self.pitch = pitch
        }
    }

    // MARK: - Formatting

    /// Shortest signed difference `b - a` in (-180, 180]. The drawn arrow angle.
    public static func shortestSignedDeg(_ b: Double, _ a: Double) -> Double {
        guard b.isFinite, a.isFinite else { return 0 }
        var v = (b - a).truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 }
        if v <= -180 { v += 360 }
        return v
    }

    /// Whole degrees, rounded half away from zero, `-0` folded to `0`. `nil`/non-finite → `noValue`.
    public static func degrees(_ value: Double?) -> Int {
        guard let value, value.isFinite else { return noValue }
        let r = value.rounded(.toNearestOrAwayFromZero)
        return Int(r == 0 ? 0 : r)
    }

    /// Whole centimetres from metres. `nil`/non-finite → `noValue`.
    public static func centimetres(_ metres: Double?) -> Int {
        guard let metres, metres.isFinite else { return noValue }
        let cm = (metres * 100).rounded(.toNearestOrAwayFromZero)
        return Int(cm == 0 ? 0 : cm)
    }

    /// Whole centimetres per second, sign preserved. `nil`/non-finite → `noValue`.
    public static func centimetresPerSecond(_ mps: Double?) -> Int {
        centimetres(mps)
    }

    /// Whole percent of the cost excess, clamped to `0...999`. `noValue` for a missing margin. A margin above 999 %
    /// means the other basin costs more than ten times the winner, i.e. it is not a candidate at all.
    public static func marginPercent(_ margin: Double?) -> Int {
        guard let margin, margin.isFinite else { return noValue }
        let pct = (margin * 100).rounded(.toNearestOrAwayFromZero)
        guard pct.isFinite else { return noValue }
        return Int(min(max(pct, 0), 999))
    }

    /// Curvature of the walked path over the solve window, degrees per metre. `0` when the window did not move —
    /// which is also exactly when the mirror cannot be broken, so `0` must mean "straight", never "unknown".
    public static func curvatureDegPerM(windowTurnDeg: Double?, windowTravelM: Double?) -> Int {
        guard let turn = windowTurnDeg, turn.isFinite,
              let travel = windowTravelM, travel.isFinite, travel > 0.05 else { return 0 }
        let value = abs(turn) / travel
        guard value.isFinite else { return 0 }
        return Int(min(max(value.rounded(.toNearestOrAwayFromZero), 0), 9_999))
    }

    // MARK: - The record

    /// The `detail` dictionary for one obtained arrow. Pure: same inputs, same dictionary.
    public static func detail(_ i: Inputs) -> [String: LogDetailValue] {
        let candidates = i.candidates
        var out: [String: LogDetailValue] = [
            bearingKey: .int(degrees(i.bearingDeg)),
            arrowKey: .int(degrees(i.headingDeg.map { shortestSignedDeg(i.bearingDeg, $0) })),
            sigmaKey: .int(degrees(i.sigmaDeg)),
            candidateAKey: .int(degrees(candidates?.chosenDeg)),
            candidateBKey: .int(degrees(candidates?.mirrorDeg)),
            separationKey: .int(degrees(candidates?.separationDeg)),
            marginKey: .int(marginPercent(candidates?.margin)),
            ambiguousKey: .bool(candidates?.ambiguous ?? false),
            rangeRateKey: .int(centimetresPerSecond(i.rangeRateMps)),
            travelKey: .int(centimetres(i.travelM)),
            travelPromptKey: .int(centimetres(i.travelSincePromptM)),
            turnKey: .int(degrees(i.turnDeg)),
            windowTurnKey: .int(degrees(i.windowTurnDeg)),
            curveKey: .int(curvatureDegPerM(windowTurnDeg: i.windowTurnDeg, windowTravelM: i.windowTravelM)),
            headingMagKey: .int(degrees(i.headingMagneticDeg)),
            headingTrueKey: .int(degrees(i.headingTrueDeg)),
            declinationKey: .int(degrees(declination(i.headingMagneticDeg, i.headingTrueDeg))),
            headingAccuracyKey: .int(degrees(i.headingAccuracyDeg)),
            arrowAgeKey: .int(i.arrowAgeSeconds.isFinite
                              ? max(0, Int((i.arrowAgeSeconds * 1000).rounded(.toNearestOrAwayFromZero)))
                              : noValue),
            freshKey: .bool(i.fresh),
            distanceKey: .int(centimetres(i.distanceM)),
            sourceKey: .string(i.source),
            walkKey: .int(max(1, i.walk)),
            peerOpenKey: .bool(i.peerOpen),
            pairsKey: .int(max(0, i.pairs)),
        ]
        // The pitch is the one detail that is already a formatted word pair ("measured 37 deg"). An empty string is
        // dropped rather than written as "", so a caller that does not know it cannot make the record claim it does.
        if !i.pitch.isEmpty { out[pitchKey] = .string(i.pitch) }
        return out
    }

    /// `true - magnetic`, wrapped into (-180, 180]. `nil` unless both were reported (`CLHeading` reports a negative
    /// `trueHeading` until it can resolve one).
    public static func declination(_ magnetic: Double?, _ trueHeading: Double?) -> Double? {
        guard let magnetic, let trueHeading,
              magnetic.isFinite, trueHeading.isFinite,
              magnetic >= 0, trueHeading >= 0 else { return nil }
        return shortestSignedDeg(trueHeading, magnetic)
    }
}
#endif
