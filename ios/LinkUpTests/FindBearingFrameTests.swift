import Foundation
import XCTest
@testable import LinkUp

/// DIRFRAME (task b38e79f6): where the Find arrow's DIRECTION actually comes from on our phones, and which
/// geometries it can and cannot resolve.
///
/// The field evidence that decides the subject: on iPhone 15 Pro / 15 Pro Max `NINearbyObject.direction` is `nil`
/// (`has_direction = 0%`, `uwb_caps direction=false, precise_distance=true`). So the arrow is not a nearby-
/// interaction frame bug at all — distance comes from the UOS radio, and the direction comes from
/// `RangeRateBearing`, the own-velocity solver: it differences the peer's RANGE and fits
/// `rho_dot_k = r_hat_k . (v_peer_k - v_self_k)` with `v_peer = 0` declared (no peer velocity on the wire).
///
/// That model has one free parameter, and this file pins the two things about it that can produce a plainly
/// wrong arrow while the metres stay right:
///
/// 1. **The frame and the handedness.** `x` is EAST, `y` is NORTH, bearings are clockwise from north, `rho_dot`
///    is negative on approach. A mirrored axis or an inverted range rate answers `-theta` instead of `theta`,
///    which is invisible in the distance and 2x the bearing wrong on screen.
/// 2. **The reflection twin.** A walk at constant velocity makes the cost surface exactly symmetric about the
///    walk axis, so a stationary peer at `theta` and one at `-theta` fit the data equally well. The solver's
///    runner-up scan skips everything within `mirrorSeparationDeg` (45 deg) of the winner, and that window is
///    exactly where a straight walk puts the twin: the two wells are `2*|theta - axis|` apart, so for
///    `|theta - axis| < 22.5 deg` the twin was never compared and the solver returned ONE SIDE as a confident
///    bearing. The table below is that geometry, and the errors it produced are in the doc
///    (`docs/ops/FIND-DIRECTION-FRAME.md`): 27 deg at 10 deg off the walk axis, 51 deg in the 190-210 deg band.
///
/// Synthetic throughout: a peer that stands still at a known bearing and range, a walker at a known velocity,
/// exact ranges. No noise, no clock, no device — which is what lets this run in
/// `tools/ios/uwb_spike_pure_tests.sh` on Linux.
final class FindBearingFrameTests: XCTestCase {
    // MARK: - Scenario builders

    /// The peer's range at walk-sampling instant `k`, for a peer standing at `bearingDeg` / `R0` and a walker
    /// moving at `(vx, vy)` from the origin.
    private func ranges(bearingDeg: Double, R0: Double, vx: Double, vy: Double,
                        samples: Int, hz: Double) -> [RangeRateBearing.RangeSample] {
        let theta = bearingDeg * Double.pi / 180
        let px = R0 * sin(theta)
        let py = R0 * cos(theta)
        return (0..<samples).map { k in
            let t = Double(k) / hz
            return RangeRateBearing.RangeSample(t: t, rho: hypot(px - vx * t, py - vy * t))
        }
    }

    /// A STRAIGHT walk north at `speed` past a peer standing still at `bearingDeg` / `R0`.
    ///
    /// `peerVel` is nil on purpose: that is what the app sends (`RangeRateBearingTracker.solve`) — the peer's
    /// velocity never goes on the wire — so the solver is declared "the friend is not walking".
    private func straightWalk(_ bearingDeg: Double, R0: Double = 4, speed: Double = 1.4,
                              samples: Int = 25, hz: Double = 10) -> RangeRateBearing.Input {
        let vel = (vx: 0.0, vy: speed)
        let samplesRange = ranges(bearingDeg: bearingDeg, R0: R0, vx: vel.vx, vy: vel.vy,
                                  samples: samples, hz: hz)
        let selfVel = samplesRange.map {
            RangeRateBearing.VelocitySample(t: $0.t, x: vel.vx, y: vel.vy, sigmaMps: 0.08)
        }
        return input(ranges: samplesRange, selfVel: selfVel)
    }

    /// A CURVED walk: heading `h0` turning by `turnDeg` over the sample set — the "curve your path" geometry the
    /// Find copy asks for. Same peer as `straightWalk`.
    private func arcWalk(_ bearingDeg: Double, R0: Double = 4, speed: Double = 1.4, h0: Double = 0,
                         turnDeg: Double = 60, samples: Int = 40, hz: Double = 10) -> RangeRateBearing.Input {
        let theta = bearingDeg * Double.pi / 180
        let px = R0 * sin(theta)
        let py = R0 * cos(theta)
        var x = 0.0
        var y = 0.0
        let dt = 1 / hz
        var samplesRange: [RangeRateBearing.RangeSample] = []
        var selfVel: [RangeRateBearing.VelocitySample] = []
        for k in 0..<samples {
            let h = (h0 + turnDeg * min(1, Double(k) / Double(samples - 1))) * Double.pi / 180
            samplesRange.append(RangeRateBearing.RangeSample(t: Double(k) * dt, rho: hypot(px - x, py - y)))
            selfVel.append(RangeRateBearing.VelocitySample(t: Double(k) * dt, x: speed * sin(h),
                                                          y: speed * cos(h), sigmaMps: 0.08))
            x += speed * sin(h) * dt
            y += speed * cos(h) * dt
        }
        return input(ranges: samplesRange, selfVel: selfVel)
    }

    /// The declarations `RangeRateBearingTracker.solve` makes, so the tests exercise the shipped gate set:
    /// UWB ranging at 5 cm, a 10 ms clock bound, and no native direction (which is what the phone has).
    private func input(ranges: [RangeRateBearing.RangeSample],
                       selfVel: [RangeRateBearing.VelocitySample]) -> RangeRateBearing.Input {
        RangeRateBearing.Input(
            ranges: ranges,
            selfVel: selfVel,
            peerVel: nil,
            window: 3,
            selfSigmaMps: 0.08,
            peerStationarySigmaMps: 0.3,
            native: nil,
            ranging: RangeRateBearing.Ranging(source: "uwb", sigmaRangeM: 0.05),
            clock: RangeRateBearing.Clock(offsetMs: 0, boundMs: 10)
        )
    }

    private func solve(_ input: RangeRateBearing.Input) -> RangeRateBearing.Result {
        RangeRateBearing.solve(input)
    }

    private func error(_ result: RangeRateBearing.Result, truth: Double) -> Double {
        guard let bearing = result.bearingDeg else { return .nan }
        return RangeRateBearing.wrap180(bearing - truth)
    }

    // MARK: - 1. The frame: axes, handedness, sign of d(rho)/dt

    /// A compass bearing of a vector: `+x` east = 90, `+y` north = 0. If this is ever "fixed" to `atan2(y, x)`
    /// every arrow in the app turns 90 deg, so it is pinned here rather than assumed.
    func testBearingOfVectorIsClockwiseFromNorth() {
        XCTAssertEqual(RangeRateBearing.bearingOfVector(0, 1), 0, accuracy: 1e-9)
        XCTAssertEqual(RangeRateBearing.bearingOfVector(1, 0), 90, accuracy: 1e-9)
        XCTAssertEqual(RangeRateBearing.bearingOfVector(0, -1), 180, accuracy: 1e-9)
        XCTAssertEqual(RangeRateBearing.bearingOfVector(-1, 0), 270, accuracy: 1e-9)
        // ...and the wrap the solver relies on for its grid search.
        XCTAssertEqual(RangeRateBearing.wrap360(-90), 270, accuracy: 1e-9)
        XCTAssertEqual(RangeRateBearing.wrap180(270), -90, accuracy: 1e-9)
    }

    /// `rho_dot` is d(rho)/dt: NEGATIVE while the peer closes, POSITIVE while it recedes. A solver fed the
    /// opposite sign answers the bearing's mirror image, which is the classic "arrow points the wrong way,
    /// distance is perfect" defect.
    func testApproachIsNegativeRangeRateAndRecedeIsPositive() {
        // Peer dead ahead: I walk at them, the range shrinks.
        let ahead = straightWalk(0)
        let aheadSlope = RangeRateBearing.windowedRangeRate(ahead.ranges, centre: 5, window: 3)
        XCTAssertLessThan(aheadSlope, -1.0, "walking at a peer 4 m ahead must close the range")

        // Peer dead behind: I walk away, the range grows.
        let behind = straightWalk(180)
        let behindSlope = RangeRateBearing.windowedRangeRate(behind.ranges, centre: 5, window: 3)
        XCTAssertGreaterThan(behindSlope, 1.0, "walking away from a peer must open the range")
    }

    /// Rotating the whole scenario by 40 deg must rotate the recovered bearing by 40 deg, not by -40: that is
    /// what distinguishes a correct east/north frame from a mirrored one. The estimator carries its own bias
    /// (the slope window averages over a curved range function), which is why the tolerance is 15 deg and not 1 —
    /// a mirror error is ~80 deg away from passing, so the test still discriminates.
    func testRotatingTheScenarioRotatesTheBearing() {
        let a = solve(arcWalk(100))
        let b = solve(arcWalk(140))
        XCTAssertEqual(a.verdict, .ok)
        XCTAssertEqual(b.verdict, .ok)
        let rotated = (b.bearingDeg ?? .nan) - (a.bearingDeg ?? .nan)
        XCTAssertEqual(rotated, 40, accuracy: 15, "rotating the geometry by 40 deg did not rotate the bearing")
    }

    // MARK: - 2. The synthetic table: a straight walk and a peer that stands still

    /// The two bearings a straight walk genuinely resolves: on the walk axis and exactly behind it. Those are the
    /// cases where the reflection twin coincides with the answer, so no side has to be guessed.
    func testStraightWalkResolvesThePeerOnTheWalkAxis() {
        for truth in [0.0, 180.0] {
            let out = solve(straightWalk(truth))
            XCTAssertEqual(out.verdict, .ok, "truth \(truth): a broken walk axis is not resolvable at all")
            XCTAssertEqual(out.source, .velocity)
            XCTAssertEqual(error(out, truth: truth), 0, accuracy: 2,
                           "truth \(truth): the recovered bearing is not on the walk axis")
        }
    }

    /// **The defect this task fixes.** For a stationary peer and a straight walk the cost has two equal minima,
    /// `2 * |theta - axis|` apart. The shipped runner-up scan ignores everything within `mirrorSeparationDeg`
    /// (45 deg), so every twin inside that window went un-compared and one SIDE was returned as a confident
    /// bearing: the arrow pointed at `-theta` while the distance was exact.
    ///
    /// The rule asserted here is the product rule, not a number: **a straight walk may only answer with a
    /// bearing it can support.** Either the answer is within 10 deg of the truth, or the solver refuses and says
    /// `mirror_ambiguous`.
    func testStraightWalkNeverDrawsTheTwinItCannotSeparate() {
        var failures: [String] = []
        var refusedCount = 0
        for truth in stride(from: 0.0, to: 360.0, by: 5.0) {
            let out = solve(straightWalk(truth))
            if out.verdict == .ok {
                let e = error(out, truth: truth)
                if !(abs(e) <= 10) {
                    failures.append(String(format: "%.0f deg: drew %.1f deg (%.1f deg wrong)", truth,
                                           out.bearingDeg ?? .nan, e))
                }
            } else {
                refusedCount += 1
                XCTAssertEqual(out.reason, "mirror_ambiguous",
                               "a straight walk must refuse by naming the twin it cannot separate")
            }
        }
        XCTAssertEqual(failures, [], "a straight walk drew a bearing its own geometry cannot tell from the "
                       + "mirror: " + failures.joined(separator: "; "))
        // The other half of the rule: on a straight walk the honest answer is usually "keep walking". If this
        // ever collapses to a handful of refusals the twin test has stopped firing.
        XCTAssertGreaterThanOrEqual(refusedCount, 60,
                                    "only \(refusedCount)/72 straight-walk bearings refused: the twin is "
                                    + "still being drawn as an answer")
    }

    /// Which bearings a straight walk may answer at all: only those within 10 deg of the walk axis (0) or of its
    /// exact reverse (180), where the twin is the same hypothesis. Everything else is a coin flip between two
    /// equally good bearings and must refuse.
    func testOnlyTheWalkAxisIsResolvableOnAStraightWalk() {
        var answered: [Double] = []
        for truth in stride(from: 0.0, to: 360.0, by: 5.0) where solve(straightWalk(truth)).verdict == .ok {
            answered.append(truth)
        }
        let axisFractions = [0.0, 180.0]
        for truth in answered {
            let nearest = axisFractions.map { abs(RangeRateBearing.wrap180(truth - $0)) }.min() ?? 180
            XCTAssertLessThanOrEqual(nearest, 10,
                                     "a straight walk answered \(truth) deg, which is "
                                     + "\(nearest) deg off the walk axis: the twin there is a coin flip")
        }
    }

    /// The mirror is not a permanent limitation — it is a limitation of a STRAIGHT walk, which is why the Find
    /// screen asks the user to curve the path. The same bearings that must refuse above resolve on an arc.
    func testCurvedWalkResolvesWhatTheStraightWalkRefuses() {
        for truth in [150.0, 165.0, 210.0] {
            let straight = solve(straightWalk(truth))
            XCTAssertEqual(straight.verdict, .refuse,
                           "truth \(truth): the straight walk must not answer this geometry")
            let arc = solve(arcWalk(truth))
            XCTAssertEqual(arc.verdict, .ok, "truth \(truth): a 60 deg arc still cannot separate the twin")
            XCTAssertEqual(error(arc, truth: truth), 0, accuracy: 20,
                           "truth \(truth): the arc resolved, but not near the truth")
        }
    }

    /// Why the call site must feed the solver ONE SAMPLE PER OBSERVATION. The window below is the same peer (dead
    /// behind, truth 180) walked twice: once with one range per Nearby Interaction observation, once the way a
    /// re-reading call site builds it — every heading callback and every gravity tick appending the SAME `rho`
    /// at its own instant, which is a zero-slope sample in a 3-sample window. A zero slope says "the range is not
    /// changing", and the recovered bearing stops being the truth. `sampleTime` (the test above) is the rule that
    /// keeps the real call site on the honest side of this.
    func testAReReadRangeIsAZeroSlopeSample() {
        let truth = 180.0
        let honest = solve(straightWalk(truth))
        XCTAssertEqual(honest.verdict, .ok)
        XCTAssertEqual(error(honest, truth: truth), 0, accuracy: 2,
                       "one range per observation is the geometry the near-field model was written for")

        let reRead = reReadWindow(truth)
        let out = solve(reRead)
        if out.verdict == .ok {
            XCTAssertGreaterThan(abs(error(out, truth: truth)), 2,
                                 "a window of re-read ranges cannot still land on the truth")
        } else {
            XCTAssertEqual(out.reason, "mirror_ambiguous",
                           "a corrupted window should refuse, not refuse with an unrelated reason")
        }
    }

    /// The window `RadarUWBCoordinator` used to build: 25 samples, but one append per CALL — Nearby Interaction at
    /// 10 Hz, compass heading at 3 Hz, gravity at 2 Hz — each heading/gravity call re-reading the observation that
    /// arrived last and stamping it with its own clock reading.
    private func reReadWindow(_ bearingDeg: Double, R0: Double = 4, speed: Double = 1.4,
                              samples: Int = 25, hz: Double = 10,
                              headingHz: Double = 3, gravityHz: Double = 2) -> RangeRateBearing.Input {
        let theta = bearingDeg * Double.pi / 180
        let px = R0 * sin(theta)
        let py = R0 * cos(theta)
        let duration = Double(samples - 1) / hz
        var events: [(t: Double, kind: Int)] = []          // 0 = observation, 1 = heading, 2 = gravity
        for k in 0...samples - 1 { events.append((Double(k) / hz, 0)) }
        var h = 0.0
        while h <= duration + 1e-9 { events.append((h + 0.037, 1)); h += 1 / headingHz }
        var g = 0.0
        while g <= duration + 1e-9 { events.append((g + 0.011, 2)); g += 1 / gravityHz }
        events.sort { $0.t < $1.t }

        var lastRho: Double?
        var ranges: [RangeRateBearing.RangeSample] = []
        var selfVel: [RangeRateBearing.VelocitySample] = []
        for event in events {
            if event.kind == 0 { lastRho = hypot(px, py - speed * event.t) }
            guard let rho = lastRho else { continue }
            if let last = ranges.last, !(event.t > last.t) { continue }
            ranges.append(RangeRateBearing.RangeSample(t: event.t, rho: rho))
            selfVel.append(RangeRateBearing.VelocitySample(t: event.t, x: 0, y: speed, sigmaMps: 0.08))
            if ranges.count > 25 { ranges.removeFirst(ranges.count - 25) }
            if selfVel.count > 25 { selfVel.removeFirst(selfVel.count - 25) }
        }
        return input(ranges: ranges, selfVel: selfVel)
    }

    // MARK: - 3. One observation is one range sample (the call-site invariant)

    /// The tracker is fed from `RadarUWBCoordinator.syncFromRanging()`, which runs on every Nearby Interaction
    /// observation AND on every compass heading callback AND on every gravity tick — all three re-reading the
    /// SAME observation. A re-read must not become a second range sample: a repeated `rho` at a later instant is
    /// a zero-slope sample in the window, and a zero slope says "the range is not changing", which is a
    /// different bearing. `sampleTime` is the rule that makes a re-read the same instant.
    func testOneObservationIsOneRangeSample() {
        let arrived = 100.0
        // Three reads of one 0.4 s old observation, 10 ms apart: one instant, so one range sample.
        let reads = [0.0, 0.01, 0.03].map {
            RangeRateBearing.sampleTime(now: arrived + 0.4 + $0, ageSeconds: 0.4 + $0)
        }
        XCTAssertEqual(Set(reads.map { ($0 * 1e6).rounded() }).count, 1,
                       "re-reading one observation produced \(reads.count) distinct instants")
        XCTAssertEqual(reads[0], arrived, accuracy: 1e-9)

        // A genuinely new observation moves the instant, which the tracker accepts as a new sample.
        let newer = RangeRateBearing.sampleTime(now: arrived + 0.5, ageSeconds: 0.0)
        XCTAssertGreaterThan(newer, reads[0])
    }
}
