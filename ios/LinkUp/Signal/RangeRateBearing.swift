import Foundation

/// UWB-DIRECTION-ALGO (task 563ada23): bearing from UWB peer range plus both phones' velocity vectors.
///
/// Swift port of `core/ranging/velocity_bearing.mjs`, replayed 1:1 against
/// `core/ranging/traces/velocity_bearing_vectors.json` by `RangeRateBearingTests`. The vector file is the
/// contract: the JS module and this file must return the same verdict, reason, bearing and sigma for every
/// case in it, so neither port can drift without a red test.
///
/// WHY THIS EXISTS. On our phones `NISession.deviceCapabilities.supportsDirectionMeasurement == false` without
/// camera assistance (measured: `uwb_caps` on an iPhone 15 Pro logs `direction=false, camera_assistance=true`),
/// so a UWB session with no camera gives a peer RANGE in centimetres and no arrow. Range plus both velocity
/// vectors is still a bearing, because the range RATE is the line-of-sight unit vector projected on the known
/// relative velocity:
///
///     rho_dot_k = r_hat_k . (v_peer_k - v_self_k)
///
/// With `rho_dot` differenced from the range stream and `delta-v` known, that is one equation per sample in the
/// single unknown bearing. The NAIVE form (one constant `r_hat` for the whole window) is the "far field"
/// approximation and is 0% within 20 deg at 1-5 m — the constant-r_hat bias is exactly the error that dominates
/// there. This file implements the NEAR FIELD form: the peer track is rebuilt from the measured ranges outward
/// from the middle sample, so `r_hat` rotates across the window the way it really does.
///
/// REFUSALS ARE THE FEATURE. A bearing that cannot be trusted must never be drawn as an arrow, so every
/// function here returns a `verdict` plus a `reason` and never a number on a refusal. The set, in gate order:
///
///   velocity_uncertainty_unknown  a pair carries no positive `sigmaDv`. Without it the estimator cannot tell
///                                 signal from noise, and the honest answer is "unknown", not a guess.
///   peer_stationary               neither party moved: `rms|v_self|` and `rms|v_peer|` are both under
///                                 `minPeerSpeedMps`.
///   co_walking                    both parties moved, but `rms|delta-v|` is under `cowalkSpeedRatio` x their own
///                                 speed — side by side at the same pace. A "am I moving?" check passes here and
///                                 the window is still flat, which is why it is its own reason.
///   motion_too_small              `rms|delta-v|` is inside `minMotionRatio` x the declared velocity uncertainty.
///   too_few_pairs                 fewer than `minPairs` usable pairs.
///   degenerate_geometry           (far field only) the delta-v directions are nearly collinear.
///   weak_concentration            (far field only) the fitted unit vector is far short of unit length.
///   uncertain                     the reported 1-sigma exceeds `maxSigmaDeg`.
///   mirror_ambiguous              a second bearing at least `mirrorSeparationDeg` away fits the data equally
///                                 well. A stationary peer and a straight walk is the canonical case.
///   ranging_too_coarse            the declared ranging 1-sigma is above `maxRangingSigmaM`.
///   clock_offset_unbounded        no bound was declared on the inter-phone clock offset, or it is too wide.
///   clock_offset_exceeded         the declared offset itself is outside `maxClockOffsetMs`.
///   bad_window                    the slope window is even or shorter than three samples.
///
/// The clock offset is the one error this estimator cannot see. A constant offset makes every peer-velocity
/// lookup early by the same amount, so `delta-v` gains a spurious `a * tau` that does not look like noise in the
/// residuals and does not look stale to any freshness gate — which is why an UNDECLARED bound is a refusal
/// rather than a default of zero.
///
/// Conventions, identical to the JS module and therefore to `core/uwb`: metres, seconds, m/s; x is EAST and y is
/// NORTH; bearings are compass degrees (0 = north, 90 = east); `rhoDot` is d(rho)/dt, negative on approach. Only
/// `+ - * / sqrt atan2 sin cos` are used, so the two ports agree to well inside 1e-6.
///
/// Deterministic and pure: no clock, no randomness, no I/O, no platform types.
public enum RangeRateBearing {
    // MARK: - Contract constants (VB_CONSTANTS in core/ranging/velocity_bearing.mjs)

    public static let minPairs = 6
    public static let minDiversity = 0.12
    public static let minConcentration = 0.6
    public static let minMotionRatio = 3.0
    public static let maxSigmaDeg = 25.0
    public static let nearFieldGridDeg = 0.5
    public static let nearFieldRefineIters = 40
    public static let mirrorSeparationDeg = 45.0
    /// DIRFRAME (task b38e79f6): the smallest separation between the winner and its REFLECTION about the
    /// delta-v axis for the two to count as different hypotheses, degrees.
    ///
    /// Why this exists next to `mirrorSeparationDeg`. A walk at constant velocity makes the cost exactly
    /// symmetric about the walk axis, so the twin of `theta` is `2 * axis - theta`, and the two wells are
    /// `2 * |theta - axis|` apart — i.e. the twin moves INTO the `mirrorSeparationDeg` window exactly when the
    /// peer is near the walk axis, which is the most common Find geometry there is. The runner-up scan skips
    /// everything inside that window and so never compared the twin there: it returned one side as a confident
    /// bearing. Measured on the synthetic table in `FindBearingFrameTests` (stationary peer, 4 m, straight
    /// walk): 27 deg wrong at 10 deg off the walk axis and 51 deg wrong at 210 deg, both with a sigma of ~1 deg.
    /// So the reflection is compared explicitly, and this is the band inside which the twin is the SAME answer:
    /// `2 * 5 = 10` deg of separation means at most 5 deg of side ambiguity, well inside the ±25 deg wedge
    /// `FindCompass` already draws, so refusing there would cost an arrow and buy nothing.
    public static let mirrorTwinFloorDeg = 10.0
    public static let ambiguousCostRatio = 1.1
    /// Below this RMS speed (m/s) a party is treated as not moving. A quarter of a slow walk.
    public static let minPeerSpeedMps = 0.15
    /// Co-walking: both moving, yet |delta-v| under this fraction of their own speed.
    public static let cowalkSpeedRatio = 0.25
    /// Largest inter-phone clock offset this estimator can survive, milliseconds.
    public static let maxClockOffsetMs = 50.0
    /// Coarsest declared ranging 1-sigma worth solving with, metres.
    public static let maxRangingSigmaM = 1.0
    /// A native direction whose own sigma exceeds this is replaced by the recovered bearing.
    public static let nativeMaxSigmaDeg = 25.0

    private static let degPerRad = 180.0 / Double.pi
    private static let radPerDeg = Double.pi / 180.0

    // MARK: - Inputs and outputs

    /// One peer-range sample: seconds and metres, ascending in `t`.
    public struct RangeSample: Equatable, Sendable {
        public let t: Double
        public let rho: Double
        public init(t: Double, rho: Double) {
            self.t = t
            self.rho = rho
        }
    }

    /// One velocity sample: x east, y north, m/s. `sigmaMps` is the sender's own per-component 1-sigma.
    public struct VelocitySample: Equatable, Sendable {
        public let t: Double
        public let x: Double
        public let y: Double
        public let sigmaMps: Double
        public init(t: Double, x: Double, y: Double, sigmaMps: Double) {
            self.t = t
            self.x = x
            self.y = y
            self.sigmaMps = sigmaMps
        }
    }

    /// The platform's own direction measurement, with the sigma it claims. Sigma decides, not presence.
    public struct NativeDirection: Equatable, Sendable {
        public let bearingDeg: Double
        public let sigmaDeg: Double
        public init(bearingDeg: Double, sigmaDeg: Double) {
            self.bearingDeg = bearingDeg
            self.sigmaDeg = sigmaDeg
        }
    }

    /// The ranging source's declared 1-sigma, as the receiver would declare it.
    public struct Ranging: Equatable, Sendable {
        public let source: String
        public let sigmaRangeM: Double
        public init(source: String = "uwb", sigmaRangeM: Double) {
            self.source = source
            self.sigmaRangeM = sigmaRangeM
        }
    }

    /// The inter-phone clock offset and the round-trip-derived bound on it, milliseconds.
    public struct Clock: Equatable, Sendable {
        public let offsetMs: Double
        public let boundMs: Double
        public init(offsetMs: Double = 0, boundMs: Double) {
            self.offsetMs = offsetMs
            self.boundMs = boundMs
        }
    }

    /// Everything one window carries. `peerVel == nil` means the peer did not send a velocity and is treated as
    /// stationary — which is charged to the declared uncertainty as `peerStationarySigmaMps`, never assumed free.
    public struct Input: Equatable, Sendable {
        public var ranges: [RangeSample]
        public var selfVel: [VelocitySample]
        public var peerVel: [VelocitySample]?
        public var window: Int
        public var selfSigmaMps: Double
        public var peerStationarySigmaMps: Double
        public var native: NativeDirection?
        public var ranging: Ranging?
        public var clock: Clock?

        public init(
            ranges: [RangeSample],
            selfVel: [VelocitySample],
            peerVel: [VelocitySample]? = nil,
            window: Int = 3,
            selfSigmaMps: Double = 0.08,
            peerStationarySigmaMps: Double = 0.3,
            native: NativeDirection? = nil,
            ranging: Ranging? = nil,
            clock: Clock? = nil
        ) {
            self.ranges = ranges
            self.selfVel = selfVel
            self.peerVel = peerVel
            self.window = window
            self.selfSigmaMps = selfSigmaMps
            self.peerStationarySigmaMps = peerStationarySigmaMps
            self.native = native
            self.ranging = ranging
            self.clock = clock
        }
    }

    public enum Verdict: String, Equatable, Sendable {
        case ok
        case refuse
    }

    /// Which measurement was drawn. `none` on every refusal.
    public enum Source: String, Equatable, Sendable {
        case native
        case velocity
        case none
    }

    public struct Refusals: Equatable, Sendable {
        public let native: String
        public let velocity: String
        public init(native: String, velocity: String) {
            self.native = native
            self.velocity = velocity
        }
    }

    public struct Stats: Equatable, Sendable {
        public let n: Int
        public let complete: Bool
        public let rmsDelta: Double
        public let rmsSelf: Double
        public let rmsPeer: Double
        public let sigmaMax: Double
        public let unknown: Bool
    }

    /// The two basins the near-field search actually found, whether or not it drew an arrow.
    ///
    /// FIND-DIRECTION-TELEMETRY (b38e79f6). A range-rate bearing is a line-of-sight direction recovered from a
    /// range DERIVATIVE, and that construction is **mirror-symmetric about the walk direction**: two bearings, one
    /// on each side of the path, fit the same `rho_dot` sequence up to noise. `solveNearField` already computes both
    /// of them on every solve — it refines the runner-up in order to refuse (`mirror_ambiguous`) when the two costs
    /// are within `ambiguousCostRatio` — but until now it threw the runner-up away, so a field log could say "an
    /// arrow was drawn" and never "and here is the other arrow it could have been". That is the single fact a
    /// wrong-direction-with-good-distance report needs, so it is carried out here.
    ///
    /// This is a DIAGNOSTIC, not a decision: `verdict`, `reason`, `bearingDeg` and `sigmaDeg` are computed exactly
    /// as before, and every gate above still runs first. `nil` when no solve reached the point of having two
    /// candidates (a refusal before the search, e.g. `too_few_pairs` or `velocity_uncertainty_unknown`).
    ///
    /// `margin` is `(mirrorCost - chosenCost) / chosenCost`. The refusal band is **`margin <= ambiguousCostRatio`**
    /// (1.1), which — because the shipped comparison is
    /// `rivalCost - cost1 <= ambiguousCostRatio * cost1` (`:576`, and `core/ranging/velocity_bearing.mjs:576` word for
    /// word) — means `rivalCost <= 2.1 x chosenCost`. The constant's name reads like a cost RATIO but the code uses it
    /// as a DIFFERENCE ratio, so the band really spans up to a twin that costs 2.1x as much. That is pre-existing
    /// behaviour, unchanged here and deliberately not "fixed" by a telemetry task; what this field adds is the number
    /// that lets the next field run decide whether it should be. `margin == 0` is an exact tie (a straight walk: the
    /// pick genuinely is a coin flip), and a margin just above `1.1` is an arrow drawn over a rival costing more than
    /// twice as much.
    public struct Candidates: Equatable, Sendable {
        /// The bearing the search chose, degrees clockwise from north.
        public let chosenDeg: Double
        /// The refined runner-up measure, at least `mirrorSeparationDeg` away from `chosenDeg`.
        public let mirrorDeg: Double
        /// Shortest absolute separation between the two, degrees, in `(mirrorSeparationDeg, 180]`.
        public let separationDeg: Double
        /// `(mirrorCost - chosenCost) / chosenCost`; `<= ambiguousCostRatio` (1.1) is the refusal band. `nil` when the
        /// chosen cost is not a positive finite number (a noiseless fit costs ~1e-9, and dividing by that would print
        /// noise as a margin).
        public let margin: Double?
        /// Whether the solver refused this window as `mirror_ambiguous` — set by the SAME comparison the solver uses
        /// (`mirrorCost - chosenCost <= ambiguousCostRatio * chosenCost`), so the diagnostic and the decision can never
        /// disagree about what "ambiguous" meant on a given window.
        public let ambiguous: Bool

        public init(chosenDeg: Double, mirrorDeg: Double, margin: Double?, ambiguous: Bool) {
            self.chosenDeg = wrap360(chosenDeg)
            self.mirrorDeg = wrap360(mirrorDeg)
            self.separationDeg = abs(wrap180(mirrorDeg - chosenDeg))
            self.margin = margin
            self.ambiguous = ambiguous
        }
    }

    /// `bearingDeg` and `sigmaDeg` are non-nil exactly when `verdict == .ok`. There is no third state.
    public struct Result: Equatable, Sendable {
        public let verdict: Verdict
        public let reason: String
        public let bearingDeg: Double?
        public let sigmaDeg: Double?
        public let source: Source
        public let nPairs: Int
        public let refusals: Refusals
        public let stats: Stats
        /// FIND-DIRECTION-TELEMETRY: see `Candidates`. Diagnostic only; never read by a gate.
        public let candidates: Candidates?

        public init(
            verdict: Verdict,
            reason: String,
            bearingDeg: Double?,
            sigmaDeg: Double?,
            source: Source,
            nPairs: Int,
            refusals: Refusals,
            stats: Stats,
            candidates: Candidates? = nil
        ) {
            self.verdict = verdict
            self.reason = reason
            self.bearingDeg = bearingDeg
            self.sigmaDeg = sigmaDeg
            self.source = source
            self.nPairs = nPairs
            self.refusals = refusals
            self.stats = stats
            self.candidates = candidates
        }
    }

    // MARK: - Small maths (identical to the JS module)

    public static func wrap360(_ deg: Double) -> Double {
        let d = deg.truncatingRemainder(dividingBy: 360)
        return d < 0 ? d + 360 : d
    }

    public static func wrap180(_ deg: Double) -> Double {
        let d = wrap360(deg)
        return d > 180 ? d - 360 : d
    }

    /// Compass bearing of a vector: 0 = north (+y), 90 = east (+x).
    public static func bearingOfVector(_ ux: Double, _ uy: Double) -> Double {
        wrap360(atan2(ux, uy) * degPerRad)
    }

    /// The instant a peer-range sample belongs to, on the caller's clock.
    ///
    /// DIRFRAME (task b38e79f6): a range sample is ONE MEASUREMENT, not one read of the measurement. The tracker is
    /// fed from `syncFromRanging()`, which runs on every Nearby Interaction observation, on every compass heading
    /// callback and on every gravity tick — and all three re-read the same `PrecisionRanging` observation. Stamping
    /// a re-read with `clock()` therefore writes a second copy of the same `rho` at a later instant: a
    /// zero-slope sample in the window, and a zero slope means "the range is not changing", which is a different
    /// bearing. Taking the observation's own arrival time (`now - ageSeconds`) makes every re-read of one
    /// observation the SAME instant, so the tracker's existing `t > last.t` dedupe drops it.
    ///
    /// Pure arithmetic on purpose: the call site cannot be compiled on a Linux host, so the rule that it depends
    /// on is pinned here instead (`FindBearingFrameTests.testOneObservationIsOneRangeSample`).
    public static func sampleTime(now: Double, ageSeconds: Double) -> Double {
        guard now.isFinite else { return 0 }
        guard ageSeconds.isFinite, ageSeconds > 0 else { return now }
        let t = now - ageSeconds
        return t.isFinite ? t : now
    }

    /// Least-squares slope through `window` ranges centred on `centre`, m/s. NaN when the window does not fit.
    public static func windowedRangeRate(_ samples: [RangeSample], centre: Int, window: Int) -> Double {
        let half = (window - 1) / 2
        guard centre - half >= 0, centre + half < samples.count else { return Double.nan }
        var st = 0.0
        var sr = 0.0
        for k in (centre - half)...(centre + half) {
            st += samples[k].t
            sr += samples[k].rho
        }
        let mt = st / Double(window)
        let mr = sr / Double(window)
        var num = 0.0
        var den = 0.0
        for k in (centre - half)...(centre + half) {
            let dt = samples[k].t - mt
            num += dt * (samples[k].rho - mr)
            den += dt * dt
        }
        return den > 0 ? num / den : Double.nan
    }

    /// One (delta-v, rho_dot) observation.
    struct Pair {
        var t: Double
        var px: Double
        var py: Double
        var rho: Double
        var dx: Double
        var dy: Double
        var rhoDot: Double
        var sigmaDv: Double
        var vSelfX: Double
        var vSelfY: Double
        var vPeerX: Double
        var vPeerY: Double
    }

    // MARK: - Gates

    static func motionStats(_ pairs: [Pair]) -> Stats {
        var sDelta = 0.0
        var sSelf = 0.0
        var sPeer = 0.0
        var sigmaMax = 0.0
        var unknown = false
        var complete = !pairs.isEmpty
        for p in pairs {
            if !p.sigmaDv.isFinite || p.sigmaDv <= 0 {
                unknown = true
            } else if p.sigmaDv > sigmaMax {
                sigmaMax = p.sigmaDv
            }
            sDelta += p.dx * p.dx + p.dy * p.dy
            guard p.vSelfX.isFinite, p.vSelfY.isFinite, p.vPeerX.isFinite, p.vPeerY.isFinite else {
                complete = false
                continue
            }
            sSelf += p.vSelfX * p.vSelfX + p.vSelfY * p.vSelfY
            sPeer += p.vPeerX * p.vPeerX + p.vPeerY * p.vPeerY
        }
        let n = max(pairs.count, 1)
        return Stats(
            n: pairs.count,
            complete: complete,
            rmsDelta: (sDelta / Double(n)).squareRoot(),
            rmsSelf: complete ? (sSelf / Double(n)).squareRoot() : Double.nan,
            rmsPeer: complete ? (sPeer / Double(n)).squareRoot() : Double.nan,
            sigmaMax: sigmaMax,
            unknown: unknown
        )
    }

    /// The motion gates, in order: unknown sigma first, then the three degeneracies. `""` = real motion.
    static func motionGate(_ pairs: [Pair]) -> String {
        let st = motionStats(pairs)
        if st.unknown { return "velocity_uncertainty_unknown" }
        if !(st.rmsDelta >= minMotionRatio * st.sigmaMax) {
            if st.complete, st.rmsSelf < minPeerSpeedMps, st.rmsPeer < minPeerSpeedMps {
                return "peer_stationary"
            }
            if st.complete, st.rmsSelf >= minPeerSpeedMps, st.rmsPeer >= minPeerSpeedMps,
               st.rmsDelta < cowalkSpeedRatio * min(st.rmsSelf, st.rmsPeer) {
                return "co_walking"
            }
            return "motion_too_small"
        }
        return ""
    }

    /// The clock gate. A missing bound is a refusal, never a default of zero.
    public static func clockGate(_ clock: Clock?) -> String {
        guard let clock, clock.boundMs.isFinite, clock.boundMs <= maxClockOffsetMs else {
            return "clock_offset_unbounded"
        }
        let offset = clock.offsetMs.isFinite ? clock.offsetMs : 0
        return abs(offset) > maxClockOffsetMs ? "clock_offset_exceeded" : ""
    }

    /// The ranging gate. Absent means the caller vouches for its own ranges.
    public static func rangingGate(_ ranging: Ranging?) -> String {
        guard let ranging else { return "" }
        guard ranging.sigmaRangeM.isFinite, ranging.sigmaRangeM >= 0 else { return "ranging_too_coarse" }
        return ranging.sigmaRangeM <= maxRangingSigmaM ? "" : "ranging_too_coarse"
    }

    // MARK: - Near-field cost

    /// Sum of (rho_dot - r_hat . delta-v)^2 for the hypothesis that the bearing AT THE MIDDLE SAMPLE is
    /// `bearingDeg`. The peer track is rebuilt outward from that sample using `w = delta-v + v_self` and snapped
    /// onto each measured range, so range error stays radial and the range rate is the only thing setting the
    /// angle. `bound` is branch and bound: it can only return Infinity sooner, never change a surviving value.
    static func nearFieldCost(_ pairs: [Pair], _ bearingDeg: Double, bound: Double = .infinity) -> Double {
        let n = pairs.count
        if n == 0 { return Double.infinity }
        let mid = (n - 1) >> 1
        let theta = bearingDeg * radPerDeg
        let p0 = pairs[mid]
        let sx = sin(theta)
        let sy = cos(theta)
        var qx = p0.px + p0.rho * sx
        var qy = p0.py + p0.rho * sy
        var res = p0.rhoDot - (sx * p0.dx + sy * p0.dy)
        var cost = res * res
        if cost > bound { return Double.infinity }

        if mid + 1 < n {
            for k in (mid + 1)..<n {
                let prev = pairs[k - 1]
                let p = pairs[k]
                let dt = p.t - prev.t
                if !(dt > 0) { return Double.infinity }
                let vx = (p.px - prev.px) / dt
                let vy = (p.py - prev.py) / dt
                qx += (prev.dx + vx) * dt
                qy += (prev.dy + vy) * dt
                var ex = qx - p.px
                var ey = qy - p.py
                let r = (ex * ex + ey * ey).squareRoot()
                if !(r > 0) { return Double.infinity }
                ex /= r
                ey /= r
                qx = p.px + p.rho * ex
                qy = p.py + p.rho * ey
                res = p.rhoDot - (ex * p.dx + ey * p.dy)
                cost += res * res
                if cost > bound { return Double.infinity }
            }
        }

        qx = p0.px + p0.rho * sx
        qy = p0.py + p0.rho * sy
        if mid >= 1 {
            for k in stride(from: mid - 1, through: 0, by: -1) {
                let cur = pairs[k]
                let nxt = pairs[k + 1]
                let dt = nxt.t - cur.t
                if !(dt > 0) { return Double.infinity }
                let vx = (nxt.px - cur.px) / dt
                let vy = (nxt.py - cur.py) / dt
                qx -= (cur.dx + vx) * dt
                qy -= (cur.dy + vy) * dt
                var ex = qx - cur.px
                var ey = qy - cur.py
                let r = (ex * ex + ey * ey).squareRoot()
                if !(r > 0) { return Double.infinity }
                ex /= r
                ey /= r
                qx = cur.px + cur.rho * ex
                qy = cur.py + cur.rho * ey
                res = cur.rhoDot - (ex * cur.dx + ey * cur.dy)
                cost += res * res
                if cost > bound { return Double.infinity }
            }
        }
        return cost
    }

    /// Ternary refinement inside one grid cell. Same deterministic arithmetic as the JS module.
    private static func refineCell(_ pairs: [Pair], seedDeg: Double, step: Double, iterations: Int) -> Double {
        var lo = seedDeg - step
        var hi = seedDeg + step
        for _ in 0..<iterations {
            let m1 = lo + (hi - lo) / 3
            let m2 = hi - (hi - lo) / 3
            if nearFieldCost(pairs, m1) < nearFieldCost(pairs, m2) { hi = m2 } else { lo = m1 }
        }
        return (lo + hi) / 2
    }

    struct BearingEstimate {
        let verdict: Verdict
        let reason: String
        let bearingDeg: Double?
        let sigmaDeg: Double?
        let n: Int
        /// FIND-DIRECTION-TELEMETRY: the two basins, when the search got far enough to have two.
        var candidates: Candidates? = nil
    }

    /// Near-field bearing for one window, with the sigma gates and the mirror check.
    static func solveNearField(_ pairs: [Pair]) -> BearingEstimate {
        let n = pairs.count
        if n < minPairs {
            return BearingEstimate(verdict: .refuse, reason: "too_few_pairs", bearingDeg: nil, sigmaDeg: nil, n: n)
        }
        let gate = motionGate(pairs)
        if !gate.isEmpty {
            return BearingEstimate(verdict: .refuse, reason: gate, bearingDeg: nil, sigmaDeg: nil, n: n)
        }

        let step = nearFieldGridDeg
        var bestDeg = 0.0
        var bestCost = Double.infinity
        var a = 0.0
        while a < 360.0 {
            let cost = nearFieldCost(pairs, a, bound: bestCost)
            if cost < bestCost {
                bestCost = cost
                bestDeg = a
            }
            a += step
        }
        let theta = wrap360(refineCell(pairs, seedDeg: bestDeg, step: step, iterations: nearFieldRefineIters))
        let cost1 = nearFieldCost(pairs, theta)

        // The mirror check refines the OTHER basin before comparing: comparing a refined minimum against a raw
        // grid sample never sees the twin, because with noiseless data the winner's cost is ~1e-9 and the grid
        // point nearest the mirror minimum is ~1e-3.
        var runnerSeed: Double?
        var runnerCost = Double.infinity
        a = 0.0
        while a < 360.0 {
            if abs(wrap180(a - theta)) > mirrorSeparationDeg {
                let cost = nearFieldCost(pairs, a, bound: runnerCost)
                if cost < runnerCost {
                    runnerCost = cost
                    runnerSeed = a
                }
            }
            a += step
        }
        // FIND-DIRECTION-TELEMETRY: what the search found in the OTHER basin, kept for the log instead of dropped.
        // `margin` is the cost excess of the runner-up as a fraction of the winner's cost; the refusal below fires
        // exactly when `margin <= ambiguousCostRatio - 1`, so the two can never disagree about what "ambiguous" means.
        var candidates: Candidates?
        if let runnerSeed {
            let rival = wrap360(refineCell(pairs, seedDeg: runnerSeed, step: step, iterations: nearFieldRefineIters))
            let rivalCost = nearFieldCost(pairs, rival)
            if abs(wrap180(rival - theta)) > mirrorSeparationDeg {
                let margin = (cost1.isFinite && cost1 > 0) ? (rivalCost - cost1) / cost1 : nil
                let ambiguous = rivalCost - cost1 <= ambiguousCostRatio * cost1 + 1e-12
                candidates = Candidates(chosenDeg: theta, mirrorDeg: rival, margin: margin, ambiguous: ambiguous)
                if ambiguous {
                    return BearingEstimate(verdict: .refuse, reason: "mirror_ambiguous", bearingDeg: nil,
                                           sigmaDeg: nil, n: n, candidates: candidates)
                }
            }
        }


        // Curvature from a least-squares quadratic over cost at +-1, +-2, +-3 degrees, NOT from a three-point
        // second difference: that divides a difference of three noisy numbers by h^2 = 3e-4, amplifying the noise
        // by 3000 and under-reporting sigma by ~3x — in the direction that draws a confident wrong arrow.
        var sumC = cost1
        var sumCd2 = 0.0
        for d in 1...3 {
            for sgn in [-1.0, 1.0] {
                let c = nearFieldCost(pairs, theta + sgn * Double(d))
                sumC += c
                sumCd2 += c * Double(d) * Double(d)
            }
        }
        let q = (sumCd2 - 4 * sumC) / 84
        let curvature = 2 * q * degPerRad * degPerRad
        let sigma2 = cost1 / Double(max(n - 1, 1))
        if !(curvature > 1e-12) {
            return BearingEstimate(verdict: .refuse, reason: "uncertain", bearingDeg: nil, sigmaDeg: nil, n: n,
                                   candidates: candidates)
        }
        let sigmaDeg = (2 * sigma2 / curvature).squareRoot() * degPerRad
        if !(sigmaDeg <= maxSigmaDeg) {
            return BearingEstimate(verdict: .refuse, reason: "uncertain", bearingDeg: nil, sigmaDeg: nil, n: n,
                                   candidates: candidates)
        }
        // Noise first, then geometry: the sigma gate above answers "this window is too noisy", which is a
        // different and more specific complaint than "these data fit two bearings equally well". The twin is
        // therefore compared last, so a merely noisy window still reports `uncertain`.
        // DIRFRAME (task b38e79f6): the REFLECTION twin, compared explicitly.
        //
        // The runner-up scan above is blind exactly where a straight walk puts the twin: it skips everything
        // within `mirrorSeparationDeg` (45 deg) of the winner, and a constant-velocity walk places the twin at
        // `2 * |theta - axis|` from it — so for a peer within 22.5 deg of the walk axis, or within 22.5 deg of the
        // reversed axis, the second basin was never compared and one SIDE was returned as a confident bearing
        // (measured: 27 deg wrong at 10 deg off the walk axis, 51 deg wrong at 210 deg, both sigma ~1 deg).
        //
        // The reflection about the delta-v axis is the exact twin of the model, not a heuristic: every residual
        // is `rho_dot - r_hat(theta) . delta_v`, so if the delta-v directions were parallel the cost would be
        // invariant under reflecting `theta` about that axis. Comparing the reflection therefore answers the
        // question the runner-up scan was trying to answer, in the one place it cannot look.
        var axisX = 0.0
        var axisY = 0.0
        for pair in pairs {
            if pair.dx.isFinite { axisX += pair.dx }
            if pair.dy.isFinite { axisY += pair.dy }
        }
        if hypot(axisX, axisY) > 0 {
            let axisDeg = wrap360(atan2(axisX, axisY) * degPerRad)
            let twin = wrap360(2 * axisDeg - theta)
            if abs(wrap180(twin - theta)) > mirrorTwinFloorDeg {
                let twinCost = nearFieldCost(pairs, twin)
                if twinCost - cost1 <= ambiguousCostRatio * cost1 + 1e-12 {
                    return BearingEstimate(verdict: .refuse, reason: "mirror_ambiguous", bearingDeg: nil, sigmaDeg: nil, n: n,
                                           candidates: candidates)
                }
            }
        }
        return BearingEstimate(verdict: .ok, reason: "", bearingDeg: theta, sigmaDeg: sigmaDeg, n: n,
                               candidates: candidates)
    }

    // MARK: - Velocity interpolation

    public struct VelocityLookup {
        public let verdict: Verdict
        public let reason: String
        public let x: Double
        public let y: Double
        public let sigmaMps: Double
    }

    /// Piecewise-linear lookup with the two refusals a receiver must make: a gap wider than `maxGapMs` is not
    /// bridged, and a sample older than `maxAgeMs` is not used. The ends are CLAMPED, never extrapolated.
    public static func velocityAt(
        _ samples: [VelocitySample],
        _ t: Double,
        maxAgeMs: Double = 500,
        maxGapMs: Double = 1000,
        assumeSigmaMps: Double = 0
    ) -> VelocityLookup {
        let maxAge = maxAgeMs / 1000
        let maxGap = maxGapMs / 1000
        let refuse: (String) -> VelocityLookup = {
            VelocityLookup(verdict: .refuse, reason: $0, x: Double.nan, y: Double.nan, sigmaMps: Double.nan)
        }
        if samples.isEmpty { return refuse("no_velocity_samples") }
        let first = samples[0]
        let last = samples[samples.count - 1]
        let clamp: (VelocitySample, String) -> VelocityLookup = { s, reason in
            VelocityLookup(verdict: .ok, reason: reason, x: s.x, y: s.y, sigmaMps: s.sigmaMps)
        }
        if t <= first.t { return first.t - t > maxAge ? refuse("stale") : clamp(first, "clamped_first") }
        if t >= last.t { return t - last.t > maxAge ? refuse("stale") : clamp(last, "clamped_last") }
        for i in 1..<samples.count {
            let a = samples[i - 1]
            let b = samples[i]
            if t > b.t { continue }
            let gap = b.t - a.t
            if gap > maxGap { return refuse("gap_too_wide") }
            if !(gap > 0) { return clamp(a, "duplicate_instant") }
            let f = (t - a.t) / gap
            return VelocityLookup(
                verdict: .ok,
                reason: "interpolated",
                x: a.x + (b.x - a.x) * f,
                y: a.y + (b.y - a.y) * f,
                sigmaMps: max(a.sigmaMps, b.sigmaMps)
            )
        }
        return refuse("stale")
    }

    // MARK: - The entry point a call site uses

    /// Peer range samples plus my velocity (and optionally the peer's) in, a bearing with a sigma or an explicit
    /// refusal out. This is the function named by the task, and the one `RangeRateBearingTracker` calls.
    public static func solve(_ input: Input) -> Result {
        let empty = Result(
            verdict: .refuse,
            reason: "",
            bearingDeg: nil,
            sigmaDeg: nil,
            source: .none,
            nPairs: 0,
            refusals: Refusals(native: "", velocity: ""),
            stats: motionStats([])
        )
        let window = input.window
        if window < 3 || window % 2 == 0 { return withReason(empty, "bad_window") }
        if let peerVel = input.peerVel, peerVel.isEmpty { return withReason(empty, "no_velocity_samples") }

        let half = (window - 1) / 2
        var pairs: [Pair] = []
        var refusalReason = ""
        if input.ranges.count - half > half {
            var k = half
            while k < input.ranges.count - half {
                defer { k += 1 }
                let rhoDot = windowedRangeRate(input.ranges, centre: k, window: window)
                if !rhoDot.isFinite { continue }
                let t = input.ranges[k].t
                let selfVel = velocityAt(input.selfVel, t, assumeSigmaMps: input.selfSigmaMps)
                if selfVel.verdict != .ok {
                    refusalReason = selfVel.reason
                    continue
                }
                let peer: VelocityLookup
                if let peerVel = input.peerVel {
                    let found = velocityAt(peerVel, t, assumeSigmaMps: input.peerStationarySigmaMps)
                    if found.verdict != .ok {
                        refusalReason = found.reason
                        continue
                    }
                    peer = found
                } else {
                    peer = VelocityLookup(verdict: .ok, reason: "neutral", x: 0, y: 0, sigmaMps: input.peerStationarySigmaMps)
                }
                pairs.append(Pair(
                    t: t,
                    px: Double.nan,
                    py: Double.nan,
                    rho: input.ranges[k].rho,
                    dx: peer.x - selfVel.x,
                    dy: peer.y - selfVel.y,
                    rhoDot: rhoDot,
                    sigmaDv: (selfVel.sigmaMps * selfVel.sigmaMps + peer.sigmaMps * peer.sigmaMps).squareRoot(),
                    vSelfX: selfVel.x,
                    vSelfY: selfVel.y,
                    vPeerX: peer.x,
                    vPeerY: peer.y
                ))
            }
        }

        if pairs.count < minPairs {
            var out = arbitrate(pairs: [], input: input)
            if out.reason.isEmpty { out = withReason(out, refusalReason.isEmpty ? "too_few_pairs" : refusalReason) }
            return withPairs(out, pairs.count)
        }

        // The finder's own position track is integrated from `v_self`, which is what a phone has (PDR). Without
        // it the near-field model degrades to the far field, whose constant-r_hat bias is the 0%-within-20deg
        // result this whole task replaces.
        let origin = (pairs.count - 1) >> 1
        pairs[origin].px = 0
        pairs[origin].py = 0
        if origin + 1 < pairs.count {
            for k in (origin + 1)..<pairs.count {
                let dt = pairs[k].t - pairs[k - 1].t
                pairs[k].px = pairs[k - 1].px + pairs[k - 1].vSelfX * dt
                pairs[k].py = pairs[k - 1].py + pairs[k - 1].vSelfY * dt
            }
        }
        if origin >= 1 {
            for k in stride(from: origin - 1, through: 0, by: -1) {
                let dt = pairs[k + 1].t - pairs[k].t
                pairs[k].px = pairs[k + 1].px - pairs[k + 1].vSelfX * dt
                pairs[k].py = pairs[k + 1].py - pairs[k + 1].vSelfY * dt
            }
        }

        return withPairs(arbitrate(pairs: pairs, input: input), pairs.count)
    }

    /// Prefer the native direction when its own sigma is inside the wedge gate; otherwise prefer the recovered
    /// bearing; otherwise refuse and say why from both branches.
    static func arbitrate(pairs: [Pair], input: Input) -> Result {
        let nativeUsable: Bool
        if let native = input.native {
            nativeUsable = native.bearingDeg.isFinite
                && native.sigmaDeg.isFinite
                && native.sigmaDeg >= 0
                && native.sigmaDeg <= min(nativeMaxSigmaDeg, maxSigmaDeg)
        } else {
            nativeUsable = false
        }

        var velocityReason = ""
        var estimate: BearingEstimate?
        if pairs.count < minPairs {
            velocityReason = "too_few_pairs"
        } else {
            let gate = rangingGate(input.ranging)
            if !gate.isEmpty {
                velocityReason = gate
            } else {
                let clock = clockGate(input.clock)
                if !clock.isEmpty {
                    velocityReason = clock
                } else {
                    let motion = motionGate(pairs)
                    if !motion.isEmpty {
                        velocityReason = motion
                    } else {
                        let solved = solveNearField(pairs)
                        estimate = solved
                        velocityReason = solved.verdict == .ok ? "" : solved.reason
                    }
                }
            }
        }

        let nativeReason = nativeUsable ? "" : (input.native == nil ? "native_absent" : "native_uncertain")
        let refusals = Refusals(native: nativeReason, velocity: velocityReason)
        // FIND-DIRECTION-TELEMETRY: the velocity branch's two basins travel with the Result even when the NATIVE
        // direction won the arbitration, because "the native arrow was drawn, and the range-rate solve would have
        // put it N degrees away" is the cross-check that separates a modelling error from a sensor error.
        let candidates = estimate?.candidates
        let base = Result(
            verdict: .refuse,
            reason: "",
            bearingDeg: nil,
            sigmaDeg: nil,
            source: .none,
            nPairs: pairs.count,
            refusals: refusals,
            stats: motionStats(pairs),
            candidates: candidates
        )

        if nativeUsable, let native = input.native {
            return Result(
                verdict: .ok, reason: "", bearingDeg: wrap360(native.bearingDeg), sigmaDeg: native.sigmaDeg,
                source: .native, nPairs: pairs.count, refusals: refusals, stats: base.stats,
                candidates: candidates
            )
        }
        if let estimate, estimate.verdict == .ok {
            return Result(
                verdict: .ok, reason: "", bearingDeg: estimate.bearingDeg, sigmaDeg: estimate.sigmaDeg,
                source: .velocity, nPairs: pairs.count, refusals: refusals, stats: base.stats,
                candidates: candidates
            )
        }
        return withReason(base, velocityReason.isEmpty ? "too_few_pairs" : velocityReason)
    }

    private static func withReason(_ result: Result, _ reason: String) -> Result {
        Result(
            verdict: .refuse, reason: reason, bearingDeg: nil, sigmaDeg: nil, source: .none,
            nPairs: result.nPairs, refusals: result.refusals, stats: result.stats,
            candidates: result.candidates
        )
    }

    private static func withPairs(_ result: Result, _ nPairs: Int) -> Result {
        Result(
            verdict: result.verdict, reason: result.reason, bearingDeg: result.bearingDeg,
            sigmaDeg: result.sigmaDeg, source: result.source, nPairs: nPairs,
            refusals: result.refusals, stats: result.stats, candidates: result.candidates
        )
    }
}
