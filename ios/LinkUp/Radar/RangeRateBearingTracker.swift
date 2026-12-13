import CoreMotion
import Foundation

/// UWB-DIRECTION-ALGO (task 563ada23): the window that turns a UWB range stream into a bearing.
///
/// This is the call site's half of `RangeRateBearing`. It accumulates what the Find screen already has — the
/// peer's range from `PrecisionRanging` at the Nearby Interaction update rate, and the walker's own velocity —
/// and hands the window to the solver, which returns a bearing with a sigma or an explicit refusal.
///
/// WHY THIS IS THE WHOLE POINT. `uwb_caps` on our iPhone 15 Pro logs `precise_distance=true, direction=false,
/// camera_assistance=true`: without camera assistance a Nearby Interaction session gives a peer DISTANCE in
/// centimetres and NO arrow. The range RATE of that distance, paired with the walker's own velocity, is still a
/// bearing (see `RangeRateBearing`), so a phone with a session and no native direction can still point.
///
/// WHAT THIS DELIBERATELY DOES NOT DO: put the peer's velocity on the wire. There is no new frame in this task,
/// so `peerVel` is nil and the peer is declared stationary with `peerStationarySigmaMps`. That declaration is
/// charged to the motion gate, which means the recovered arrow is only drawn while the friend is roughly still.
/// If the friend is walking, this estimator cannot tell — the honest failure is that it stops resolving, and the
/// vectors (`core/ranging/traces/velocity_bearing_vectors.json`, `neutral-but-peer-walks`) pin exactly that. A
/// peer velocity, when a frame carries one, drops into `note(...peerVelocity:)` with no change to the maths.
///
/// Gate: `linkup.uwbRangeRateBearing.v1`, default OFF, set with a launch argument
/// `-linkup.uwbRangeRateBearing.v1 YES` — the same pattern as `RadarUWBPolicy` (`linkup.radar2Uwb.v1`) and
/// `linkup.uwbCameraAssist.v1`.
public enum RangeRateBearingPolicy {
    public static let enabledDefaultsKey = "linkup.uwbRangeRateBearing.v1"

    /// Release ships OFF when the key is unset.
    public static let releaseUnsetDefault = false
    #if DEBUG
    /// Field-test default, not a product decision: DEBUG builds run the range-rate arrow unless the key says NO.
    public static let unsetDefault = true
    #else
    public static let unsetDefault = releaseUnsetDefault
    #endif

    public static func isEnabled(in defaults: UserDefaults = .standard) -> Bool {
        (defaults.object(forKey: enabledDefaultsKey) as? Bool) ?? unsetDefault
    }
}

@MainActor
final class RangeRateBearingTracker {
    /// One recovery attempt, carrying the refusal reason so a diagnostics screen can say "range-rate: look
    /// around, the peer looks stationary" without re-running the solver.
    struct Outcome: Equatable {
        let bearingDeg: Double?
        let sigmaDeg: Double?
        let reason: String
        let nPairs: Int
        let takenAt: TimeInterval
        /// FIND-DIRECTION-TELEMETRY (task b38e79f6): the two basins this window's solve found, and the margin between
        /// them. `nil` when the solve refused before it had two candidates. Diagnostic only.
        var candidates: RangeRateBearing.Candidates? = nil
        /// Signed peer range rate at the middle of the window, m/s — negative is closing. `nil` when the window is too
        /// short to difference (`RangeRateBearing.windowedRangeRate` returned NaN).
        var rangeRateMps: Double? = nil
        /// The heading change across the SAME window, signed degrees. This is the quantity that breaks the solver's
        /// mirror: `0` means the walk was straight and the two candidates are genuinely undecidable, which is exactly
        /// the case a wrong-direction report is usually describing.
        var windowTurnDeg: Double? = nil
        /// Distance the walker covered across the window, metres — the denominator of the path curvature.
        var windowTravelM: Double? = nil

        var isUsable: Bool { bearingDeg != nil && sigmaDeg != nil }
    }

    /// Longer than one walk cycle, short enough that the peer cannot have moved far: 25 samples at the Nearby
    /// Interaction rate (~10 Hz) is 2.5 s of walking — the "take three steps" the Find copy can honestly ask for.
    static let maxRanges = 25
    /// A bearing older than this is not offered: at 1.4 m/s two people converging change bearing by ~26 deg/s
    /// at 4 m, so an untimestamped arrow is wrong by more than its own wedge within a second.
    static let freshness: TimeInterval = 2

    private let clock: () -> TimeInterval
    private let peerStationarySigmaMps: Double
    private let selfSigmaMps: Double
    private var ranges: [RangeRateBearing.RangeSample] = []
    private var selfVel: [RangeRateBearing.VelocitySample] = []
    private var lastOutcome: Outcome?

    /// `peerStationarySigmaMps` is the price of assuming the friend is not moving when nobody told us: a walking
    /// peer contributes up to ~1.4 m/s that this estimator will attribute to the wrong thing. 0.3 m/s is
    /// conservative enough that ordinary walking keeps failing the `minMotionRatio` gate.
    init(
        clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        peerStationarySigmaMps: Double = 0.3,
        selfSigmaMps: Double = 0.08
    ) {
        self.clock = clock
        self.peerStationarySigmaMps = peerStationarySigmaMps
        self.selfSigmaMps = selfSigmaMps
    }

    /// Whatever the last window decided, usable or not. Nil before the first solve.
    var outcome: Outcome? { lastOutcome }

    /// The bearing to draw right now, or nil. Freshness is checked here rather than at the caller so a stale
    /// arrow cannot be drawn by accident.
    func bearing(now: TimeInterval? = nil) -> (bearingDeg: Double, sigmaDeg: Double)? {
        guard let last = lastOutcome, last.isUsable,
              let bearing = last.bearingDeg, let sigma = last.sigmaDeg else { return nil }
        let t = now ?? clock()
        guard t - last.takenAt >= 0, t - last.takenAt < Self.freshness else { return nil }
        return (bearing, sigma)
    }

    func reset() {
        ranges.removeAll()
        selfVel.removeAll()
        lastOutcome = nil
    }

    /// Add one peer-range observation and the walker's velocity at that instant.
    ///
    /// `velocity` is nil when the phone has no motion source right now (pedometer unavailable, permissions
    /// denied, or the walker really is still — those are indistinguishable and all correctly refuse). A nil
    /// velocity adds the range but no pair, so the window grows toward `minPairs` and then stops resolving
    /// rather than inventing motion.
    func note(
        rangeMeters: Double,
        velocity: (x: Double, y: Double)?,
        peerVelocity: [RangeRateBearing.VelocitySample]? = nil,
        ageSeconds: Double = 0,
        at now: TimeInterval? = nil
    ) {
        // DIRFRAME (task b38e79f6): the instant is the OBSERVATION's, not this call's. The coordinator calls the
        // solver from every heading callback and every gravity tick as well as from every Nearby Interaction
        // observation, and all three re-read the same `PrecisionRanging` sample. Stamping a re-read with `clock()`
        // appended a second copy of the same `rho` at a later time — a zero-slope sample in a 3-sample window,
        // i.e. "the range is not changing", i.e. a different bearing. Measured on the synthetic walk in
        // `FindDirectionFrame` (`docs/ops/FIND-DIRECTION-FRAME.md`): 21.6 deg of error at a peer dead behind and a
        // spurious refusal at the abeam bearings, with the ranges themselves perfect.
        let t = RangeRateBearing.sampleTime(now: now ?? clock(), ageSeconds: ageSeconds)
        guard t.isFinite, rangeMeters.isFinite, rangeMeters >= 0 else { return }

        // Out-of-order or duplicated instants would put a non-positive dt inside a slope fit. Drop them: the
        // simulator's `velocityAt` refuses a non-positive gap for the same reason.
        if let last = ranges.last, !(t > last.t) { return }

        ranges.append(RangeRateBearing.RangeSample(t: t, rho: rangeMeters))
        if let velocity {
            guard velocity.x.isFinite, velocity.y.isFinite else { return }
            selfVel.append(RangeRateBearing.VelocitySample(
                t: t, x: velocity.x, y: velocity.y, sigmaMps: selfSigmaMps
            ))
        }
        if ranges.count > Self.maxRanges { ranges.removeFirst(ranges.count - Self.maxRanges) }
        if selfVel.count > Self.maxRanges { selfVel.removeFirst(selfVel.count - Self.maxRanges) }

        // The freshness of an OUTCOME is measured on the wall clock the caller reads (`bearing(now:)` is called
        // with `clock()`), so the solve is stamped with the call instant even though the samples it consumed are
        // stamped with their own. A window built from a 0.4 s old observation is 0.4 s less fresh than the same
        // window used to be: that is the honest reading of an old measurement, not a regression.
        solve(peerVelocity: peerVelocity, at: now ?? clock())
    }

    private func solve(peerVelocity: [RangeRateBearing.VelocitySample]?, at now: TimeInterval) {
        guard ranges.count >= RangeRateBearing.minPairs + 2, !selfVel.isEmpty else { return }
        let input = RangeRateBearing.Input(
            ranges: ranges,
            selfVel: selfVel,
            peerVel: peerVelocity,
            window: 3,
            selfSigmaMps: selfSigmaMps,
            peerStationarySigmaMps: peerStationarySigmaMps,
            native: nil,
            ranging: RangeRateBearing.Ranging(source: "uwb", sigmaRangeM: 0.05),
            // Nearby Interaction is a two-way ranging protocol and sends its own timestamps, so the residual
            // offset is tens of milliseconds at most; 10 ms is the bound this app declares for it. It is NOT
            // optional: the solver refuses an undeclared offset because a constant one is invisible to every
            // residual and to every freshness gate.
            clock: RangeRateBearing.Clock(offsetMs: 0, boundMs: 10)
        )
        let result = RangeRateBearing.solve(input)
        let shape = windowShape()
        lastOutcome = Outcome(
            bearingDeg: result.bearingDeg,
            sigmaDeg: result.sigmaDeg,
            reason: result.verdict == .ok ? "" : result.reason,
            nPairs: result.nPairs,
            takenAt: now,
            candidates: result.candidates,
            rangeRateMps: middleRangeRate(),
            windowTurnDeg: shape.turnDeg,
            windowTravelM: shape.travelM
        )
    }

    /// The peer's range rate at the middle of the retained window, m/s, signed. Uses the same `window = 3` centred
    /// slope the solver itself differentiates with, so the logged number is the one the solve consumed rather than a
    /// second estimate that could disagree with it.
    private func middleRangeRate() -> Double? {
        guard ranges.count >= 3 else { return nil }
        let value = RangeRateBearing.windowedRangeRate(ranges, centre: (ranges.count - 1) >> 1, window: 3)
        return value.isFinite ? value : nil
    }

    /// How far, and how much round, the walker went across the retained self-velocity window. `nil` when there are
    /// fewer than two velocity samples. Travel is the path length (`|v| dt` summed), not the displacement, because
    /// curvature is about the shape of the walk and a there-and-back has zero displacement and plenty of it.
    private func windowShape() -> (turnDeg: Double?, travelM: Double?) {
        guard let first = selfVel.first, let last = selfVel.last, selfVel.count >= 2,
              last.t > first.t else { return (nil, nil) }
        let firstBearing = RangeRateBearing.bearingOfVector(first.x, first.y)
        let lastBearing = RangeRateBearing.bearingOfVector(last.x, last.y)
        var travel = 0.0
        for k in 1..<selfVel.count {
            let a = selfVel[k - 1]
            let b = selfVel[k]
            let dt = b.t - a.t
            guard dt > 0 else { continue }
            let speed = {
                let vx = (a.x + b.x) / 2
                let vy = (a.y + b.y) / 2
                return (vx * vx + vy * vy).squareRoot()
            }()
            if speed.isFinite { travel += speed * dt }
        }
        let turn = RangeRateBearing.wrap180(lastBearing - firstBearing)
        return (turn.isFinite ? turn : nil, travel.isFinite ? travel : nil)
    }

    #if DEBUG
    /// DEBUG seam (the `setDemoBlockedPeer` pattern): inject an outcome so a UI test can drive the Find screen's
    /// range-rate arrow without UWB hardware. Never compiled into a Release build.
    func debugInject(bearingDeg: Double?, sigmaDeg: Double?, reason: String = "", at now: TimeInterval? = nil) {
        lastOutcome = Outcome(
            bearingDeg: bearingDeg,
            sigmaDeg: sigmaDeg,
            reason: reason,
            nPairs: 0,
            takenAt: now ?? clock()
        )
    }
    #endif
}

/// The walker's own velocity, which the solver cannot work without.
///
/// A phone's own velocity is speed along a heading. The heading is already tracked for the compass, and
/// `CMPedometer` supplies the speed from cumulative walking distance, which is the smallest real source that
/// does not require re-deriving a step length: `speed = delta(distance) / delta(t)` between pedometer updates,
/// smoothed over a short window because a single update is dominated by step quantisation.
///
/// When the pedometer is unavailable, denied or never fires, `speedMps` stays 0 and the solver refuses with
/// `peer_stationary`. That is the honest outcome and the reason no arrow appears on a device without motion
/// permission — the alternative (assuming a walking speed because the user opened a Find screen) would be an
/// invented arrow.
final class PedometerVelocitySource {
    /// Cumulative walking distance is the input; a single 0.1 s delta is mostly step quantisation, so the speed
    /// is measured across at least this much time.
    static let minSpanS: TimeInterval = 0.4
    /// ...and across at most this much, so a walker who stopped reports a stop within a step or two.
    static let maxSpanS: TimeInterval = 2.0

    static var isAvailable: Bool { CMPedometer.isDistanceAvailable() }

    private let pedometer = CMPedometer()
    private let lock = NSLock()
    private var samples: [(t: TimeInterval, distance: Double)] = []
    private var started = false

    /// Metres per second along the current heading; 0 when standing still or when nothing is known.
    var speedMps: Double {
        lock.lock()
        defer { lock.unlock() }
        guard let first = samples.first, let last = samples.last else { return 0 }
        // The NEWEST sample whose age still clears minSpanS: that is the narrowest trustworthy span, so a
        // walker who stops reports the stop within a step instead of averaging it away over four seconds.
        var a = first
        for s in samples.reversed() where last.t - s.t >= PedometerVelocitySource.minSpanS {
            a = s
            break
        }
        let span = last.t - a.t
        guard span >= PedometerVelocitySource.minSpanS else { return 0 }
        let d = last.distance - a.distance
        guard d.isFinite, d >= 0 else { return 0 }
        return d / span
    }

    func start() {
        guard !started, PedometerVelocitySource.isAvailable else { return }
        started = true
        pedometer.startUpdates(from: Date()) { [weak self] data, _ in
            guard let self, let data, let distance = data.distance?.doubleValue, distance.isFinite else { return }
            let t = ProcessInfo.processInfo.systemUptime
            self.lock.lock()
            self.samples.append((t: t, distance: distance))
            // Two seconds of history is all the speed window needs; keeping more only makes a stop look slower.
            while let f = self.samples.first, self.samples.count > 2,
                  t - f.t > PedometerVelocitySource.maxSpanS * 2 {
                self.samples.removeFirst()
            }
            self.lock.unlock()
        }
    }

    func stop() {
        guard started else { return }
        started = false
        pedometer.stopUpdates()
        lock.lock()
        samples.removeAll()
        lock.unlock()
    }
}
