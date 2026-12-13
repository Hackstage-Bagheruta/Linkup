import Foundation
import XCTest
@testable import LinkUp

/// FIND-DIRECTION-ANALYSIS (docs/ops/FIND-DIRECTION-ANALYSIS.md): the mechanism tests behind the field
/// report *"the Find arrow is sometimes plainly wrong while the metres are right"*.
///
/// These are **not** spec tests. They are the numeric evidence for the analysis: each one drives the REAL
/// `RangeRateBearing.solve` (the port `core/ranging/velocity_bearing.mjs` replays 1:1) or the REAL
/// `BearingLatch` through one deterministic, noise-free geometry and pins the behaviour the analysis
/// measured. Every case is the iOS live configuration: 10 Hz samples (`dt = 0.1`), `window = 3`
/// (`RangeRateBearingTracker` hardcodes it), 25 samples (`maxRanges`), declared self σ 0.08 and
/// peer-stationary σ 0.3 (the tracker's own constants), ranging σ 0.05, clock bound 10 ms.
///
/// The pattern across all of them is the finding: **a systematic error in the *input* to the solver is
/// transferred into the bearing at full strength while the reported σ stays small**, so the ≤25° wedge
/// gate (`FindCompass`) and every refusal in `solveNearField` pass, and the arrow is drawn confidently
/// wrong. σ is fitted to the *residual scatter*, so it can price noise and only noise — never a wrong model.
///
/// | test | mechanism | signature in the field |
/// |---|---|---|
/// | `…MirrorSymmetric…` | a straight walk is unidentifiable (Q1) | `mirror_ambiguous`, no arrow — the honest case |
/// | `…PhoneHeldOffTheWalkingDirection…` | the PDR velocity direction is the device heading, not the walk | error = −β exactly, σ unchanged |
/// | `…WalkingPeerIsSolvedConfidentlyWrong…` | `peerVel == nil` declares a moving friend still | ~99° error, σ 4.9°, accepted |
/// | `…StoppedWalkWindow…` | the 0.5 s publish + 1.5 s stationary detection outlive the stop | ~56° error, σ 10°, accepted |
/// | `…LatchHoldsWhileTheUserIsStill…` | no rule can fire while both are still | the arrow is a frozen memory |
/// | `…DeclaredSelfSigmaDecides…` | the tracker discards `OwnVelocity.sigmaMps` (0.08 hardcoded) | the motion gate is ~35 % too permissive |
///
/// A fix for any of these flips exactly one assertion, and §8 of the analysis doc names the one-line change
/// per mechanism. Until then these tests document the defect signature, so a reviewer can reproduce the
/// field report on a laptop in seconds.
final class FindDirectionAnalysisTests: XCTestCase {
    // MARK: - The iOS live configuration (RangeRateBearingTracker)

    private static let dt = 0.1
    private static let samples = 25
    private static let declaredSelfSigmaMps = 0.08
    private static let peerStationarySigmaMps = 0.3

    // MARK: - Deterministic geometry

    /// One point of the true walk: position plus the velocity the solver is fed (already carrying whatever
    /// error is under test).
    struct TrackPoint {
        let t: Double
        let x: Double
        let y: Double
        let vx: Double
        let vy: Double
        let sigmaMps: Double

        /// The true range to the peer at this instant. Noise-free on purpose: the mechanisms under test do
        /// not need noise, and a noise-free geometry makes the assertions exact.
        func rho(to peer: (Double) -> (x: Double, y: Double)) -> Double {
            let p = peer(t)
            return hypot(p.x - x, p.y - y)
        }
    }

    /// A walk that heads `h0`, turns linearly to `h1` over `[t0, t1]`, at `speed` m/s. `rotateVelocityDeg`
    /// rotates the velocity the solver is fed (a phone held off the walking direction); the true track is
    /// never touched, so the truth the answer is compared with is exact.
    private static func walk(
        speed: Double = 1.3,
        h0: Double = 0,
        h1: Double? = nil,
        t0: Double = 0.6,
        t1: Double = 1.6,
        trueSpeed: ((Double) -> Double)? = nil,
        reportedHeadingOffsetS: Double = 0,
        rotateVelocityDeg: Double = 0,
        sigmaMps: Double = declaredSelfSigmaMps
    ) -> [TrackPoint] {
        func heading(_ t: Double) -> Double {
            guard let h1 else { return h0 }
            if t <= t0 { return h0 }
            if t >= t1 { return h1 }
            return h0 + (h1 - h0) * (t - t0) / (t1 - t0)
        }
        var x = 0.0
        var y = 0.0
        var out: [TrackPoint] = []
        for k in 0..<samples {
            let t = Double(k) * dt
            if k > 0 {
                let s = ((trueSpeed?(t - dt) ?? speed) + (trueSpeed?(t) ?? speed)) / 2
                let h = ((heading(t - dt) + heading(t)) / 2) * .pi / 180
                x += s * sin(h) * dt
                y += s * cos(h) * dt
            }
            // What the solver is told: the walk state `reportedHeadingOffsetS` ago, rotated by the
            // phone-vs-walk angle. Both are errors of the INPUT, which is the point of the exercise.
            let reportedT = max(0, t - reportedHeadingOffsetS)
            let reportedSpeed = trueSpeed?(reportedT) ?? speed
            let reportedHeading = heading(reportedT) * .pi / 180
            let rawX = reportedSpeed * sin(reportedHeading)
            let rawY = reportedSpeed * cos(reportedHeading)
            let r = rotateVelocityDeg * .pi / 180
            out.append(TrackPoint(
                t: t, x: x, y: y,
                vx: rawX * cos(r) - rawY * sin(r),
                vy: rawX * sin(r) + rawY * cos(r),
                sigmaMps: sigmaMps
            ))
        }
        return out
    }

    /// The solver input for one track against one peer, plus the truth the answer must be compared with
    /// (the bearing from the MIDDLE sample's own position, which is the instant the window fits).
    private static func solve(
        track: [TrackPoint],
        peer: @escaping (Double) -> (x: Double, y: Double),
        selfSigmaMps: Double = declaredSelfSigmaMps
    ) -> (result: RangeRateBearing.Result, truthDeg: Double, errorDeg: Double?) {
        let ranges = track.map { RangeRateBearing.RangeSample(t: $0.t, rho: $0.rho(to: peer)) }
        let selfVel = track.map { RangeRateBearing.VelocitySample(t: $0.t, x: $0.vx, y: $0.vy, sigmaMps: $0.sigmaMps) }
        let result = RangeRateBearing.solve(RangeRateBearing.Input(
            ranges: ranges,
            selfVel: selfVel,
            peerVel: nil,
            window: 3,
            selfSigmaMps: selfSigmaMps,
            peerStationarySigmaMps: peerStationarySigmaMps,
            native: nil,
            ranging: RangeRateBearing.Ranging(source: "uwb", sigmaRangeM: 0.05),
            clock: RangeRateBearing.Clock(offsetMs: 0, boundMs: 10)
        ))
        let mid = track[(track.count - 1) >> 1]
        let p = peer(mid.t)
        let truth = RangeRateBearing.bearingOfVector(p.x - mid.x, p.y - mid.y)
        guard let bearing = result.bearingDeg else { return (result, truth, nil) }
        return (result, truth, abs(RangeRateBearing.wrap180(bearing - truth)))
    }

    private static func stillPeer(_ x: Double, _ y: Double) -> (Double) -> (x: Double, y: Double) {
        { _ in (x: x, y: y) }
    }

    // MARK: - Q1: a straight walk is not identifiable, and the code refuses it

    /// A straight walk past a stationary peer is mirror-symmetric: reflecting the peer across the walking
    /// axis leaves the own track, Δv, every range AND every range rate identical, so the two bearings cost
    /// the same at any noise level. The proof is in the numbers: `nearFieldCost` is equal at the twin. The
    /// solver's answer is `mirror_ambiguous` — the honest refusal, not a side picked by convention (the
    /// 0.5° grid scan would otherwise take the lower angle first).
    func testStraightWalkPastAStillPeerIsExactlyMirrorSymmetricAndRefused() {
        let track = Self.walk(h1: nil)
        let peer = Self.stillPeer(5 * sin(30 * .pi / 180), 5 * cos(30 * .pi / 180))

        // (a) The cost function itself: the twin of θ about the walk axis (north, heading 0) is −θ.
        let pairs = Self.mirrorSymmetricPairs(track: track, peer: peer)
        for theta in [10.0, 30.0, 90.0, 170.0] {
            let twin = RangeRateBearing.wrap360(-theta)
            let a = RangeRateBearing.nearFieldCost(pairs, theta)
            let b = RangeRateBearing.nearFieldCost(pairs, twin)
            XCTAssertEqual(a, b, accuracy: 1e-9,
                           "cost(\(theta)°) must equal cost(\(twin)°): the reflection is a symmetry of the measurement")
        }

        // (b) Therefore the solver refuses rather than guessing a side.
        let solved = Self.solve(track: track, peer: peer)
        XCTAssertEqual(solved.result.verdict, RangeRateBearing.Verdict.refuse)
        XCTAssertEqual(solved.result.reason, "mirror_ambiguous")
        XCTAssertNil(solved.result.bearingDeg)
    }

    /// The exact `(position, Δv, ρ̇)` pairs of a straight walk, for `nearFieldCost` (internal, so this is
    /// the only place the analysis can touch the cost function directly).
    private static func mirrorSymmetricPairs(track: [TrackPoint], peer: @escaping (Double) -> (x: Double, y: Double)) -> [RangeRateBearing.Pair] {
        var pairs: [RangeRateBearing.Pair] = []
        for k in 1..<(track.count - 1) {
            let a = track[k - 1], b = track[k], c = track[k + 1]
            let mt = (a.t + b.t + c.t) / 3
            let mr = (a.rho(to: peer) + b.rho(to: peer) + c.rho(to: peer)) / 3
            var num = 0.0, den = 0.0
            for s in [a, b, c] {
                num += (s.t - mt) * (s.rho(to: peer) - mr)
                den += (s.t - mt) * (s.t - mt)
            }
            pairs.append(RangeRateBearing.Pair(
                t: b.t, px: b.x, py: b.y, rho: b.rho(to: peer),
                dx: -b.vx, dy: -b.vy, rhoDot: num / den,
                sigmaDv: (b.sigmaMps * b.sigmaMps + peerStationarySigmaMps * peerStationarySigmaMps).squareRoot(),
                vSelfX: b.vx, vSelfY: b.vy, vPeerX: 0, vPeerY: 0
            ))
        }
        // The solver integrates the own track from the middle sample; do the same so the geometry matches.
        let mid = (pairs.count - 1) >> 1
        pairs[mid].px = 0
        pairs[mid].py = 0
        for k in (mid + 1)..<pairs.count {
            let dt = pairs[k].t - pairs[k - 1].t
            pairs[k].px = pairs[k - 1].px + pairs[k - 1].vSelfX * dt
            pairs[k].py = pairs[k - 1].py + pairs[k - 1].vSelfY * dt
        }
        for k in stride(from: mid - 1, through: 0, by: -1) {
            let dt = pairs[k + 1].t - pairs[k].t
            pairs[k].px = pairs[k + 1].px - pairs[k + 1].vSelfX * dt
            pairs[k].py = pairs[k + 1].py - pairs[k + 1].vSelfY * dt
        }
        return pairs
    }

    // MARK: - Mechanism 1: the phone is not pointing along the walk (error = −β)

    /// `OwnVelocityEstimator`'s PDR branch builds the velocity as `speed × (sin heading, cos heading)`
    /// where the heading is the DEVICE heading, and prices the "phone ≈ walking direction" assumption at
    /// `bodyOffsetAllowanceDeg = 10°`. That price never reaches the bearing: the wedge is fitted to the
    /// residual scatter, and a rotation of the input velocity is a change of frame, which the fit absorbs
    /// perfectly. Measured here on the real solver: the bearing error is −β to 0.05° and σ does not move.
    ///
    /// This is the exact algebra of the field report's "arrow points the wrong way, metres right":
    /// β = 30° (a phone aimed 30° off the walk) draws a 30°-wrong arrow inside a ±0.14° wedge.
    func testAPhoneHeldOffTheWalkingDirectionRotatesTheBearingOneForOneAndTheSigmaDoesNotSeeIt() {
        let peer = Self.stillPeer(4, 1)
        let baseline = Self.solve(track: Self.walk(h1: 90), peer: peer)
        XCTAssertEqual(baseline.result.verdict, RangeRateBearing.Verdict.ok)
        XCTAssertLessThan(baseline.errorDeg!, 0.5)
        let baselineSigma = baseline.result.sigmaDeg!

        for beta in [30.0, 60.0, 90.0] {
            let rotated = Self.solve(track: Self.walk(h1: 90, rotateVelocityDeg: beta), peer: peer)
            XCTAssertEqual(rotated.result.verdict, RangeRateBearing.Verdict.ok, "β = \(beta)°: nothing refuses")
            XCTAssertEqual(rotated.errorDeg!, beta, accuracy: 0.5,
                           "β = \(beta)°: the bearing must rotate by exactly −β")
            XCTAssertEqual(rotated.result.sigmaDeg!, baselineSigma, accuracy: 0.5,
                           "β = \(beta)°: the reported σ must NOT grow — the wedge is blind to a rotated frame")
            XCTAssertLessThan(rotated.result.sigmaDeg!, 1.0,
                              "β = \(beta)°: the wedge stays narrow enough to draw (the ≤25° gate passes)")
        }
    }

    // MARK: - Mechanism 2: the friend is walking while the model declares them still

    /// `RangeRateBearingTracker.note` has no `peerVelocity` parameter, so every solve declares the friend
    /// stationary at σ = 0.3 m/s. The motion gate only checks that |Δv| clears 3×σ — and the *user's* motion
    /// alone clears it, so a walking friend is never refused. The wrong Δv is absorbed by fitting a wrong
    /// bearing, and because the fit is self-consistent the residuals stay small.
    ///
    /// Measured: a friend walking toward the user at 1.3 m/s (the ordinary mutual find) produces a ~99°
    /// error with σ = 4.9°, accepted. Distance is untouched — the ranges are the input, not the model.
    func testAWalkingPeerIsSolvedConfidentlyWrongWhileTheModelDeclaresItStill() {
        let track = Self.walk(h1: 90)
        // The friend walks toward the user's start at 1.3 m/s: "we are both looking for each other".
        let peer: (Double) -> (x: Double, y: Double) = { t in (x: 4 - 1.3 * t, y: 1 - 0.6 * t) }
        let solved = Self.solve(track: track, peer: peer)

        XCTAssertEqual(solved.result.verdict, RangeRateBearing.Verdict.ok,
                       "a walking friend is not refused: the user's own motion clears the gate")
        XCTAssertGreaterThan(solved.errorDeg!, 90.0, "the accepted bearing is roughly opposite the friend")
        XCTAssertLessThan(solved.result.sigmaDeg!, 7.0, "…and the wedge is narrow, so it is drawn, confidently")
        XCTAssertEqual(solved.result.refusals.velocity, "", "no refusal reason is even recorded")
    }

    // MARK: - Mechanism 3: the stop transient

    /// `OwnVelocitySource` republishes every 0.5 s and `OwnVelocityEstimator` only reports stationary
    /// after 1.5 s without a step, so for ~2 s after the user stops the solver is told "I am walking" while
    /// every range is constant. The Find copy asks the user to stop and read the arrow — this is the window
    /// that lands in. Measured: a solve in that window returns a ~56° error with σ = 10°, accepted; the latch
    /// then freezes it (see the next test).
    func testASolveThatLandsInAStoppedWalkWindowIsNotDrawn() {
        let solved = Self.solve(track: Self.stopTransientTrack(), peer: Self.stillPeer(4, 1))

        // FLIPPED BY THE MERGED FIXES (feat/field-build-all): the reflection-twin comparison
        // (RangeRateBearing.mirrorTwinFloorDeg, docs/ops/FIND-DIRECTION-FRAME.md) sees that a constant-range
        // window after the walk fits the mirror as well as the truth, so the solve is refused instead of
        // accepted-wrong. This pins the fixed behaviour: the window must not draw.
        XCTAssertEqual(solved.result.verdict, RangeRateBearing.Verdict.refuse,
                       "the post-stop window is refused: its geometry cannot be told from the mirror")
        XCTAssertNil(solved.result.bearingDeg,
                     "a refused solve must not carry a bearing for the latch to freeze")

        // The control: the identical walk with a LIVE velocity (no publish staleness) solves cleanly,
        // which is what makes the transient a timing defect rather than a geometry one.
        let honest = Self.solve(track: Self.walk(h0: 0, h1: 90, t0: 0.3, t1: 1.3,
                                                 trueSpeed: { t in t < 1.6 ? 1.3 : 0 }),
                                peer: Self.stillPeer(4, 1))
        if let honestError = honest.errorDeg {
            XCTAssertLessThan(honestError, 5.0, "with a live velocity the same stopped walk solves cleanly")
        }
    }

    /// The walk of `testASolveThatLandsInAStoppedWalkWindowIsAcceptedWrong`: walk north, turn 90° between
    /// 0.3 s and 1.3 s, stop dead at 1.6 s. The velocity the solver is fed is the one `OwnVelocitySource`
    /// would publish: sampled on the 0.5 s grid (`publishIntervalSec`), and only (0,0) once no step has been
    /// seen for 1.5 s (`OwnVelocityEstimator.stationaryAfterMs`) — so for the last ~0.9 s of the window the
    /// solver is told "I am walking at 1.3 m/s" while every range is constant.
    private static func stopTransientTrack() -> [TrackPoint] {
        func heading(_ t: Double) -> Double { min(90, max(0, 90 * (t - 0.3) / 1.0)) }
        func trueSpeed(_ t: Double) -> Double { t < 1.6 ? 1.3 : 0 }
        var x = 0.0, y = 0.0
        var out: [TrackPoint] = []
        for k in 0..<samples {
            let t = Double(k) * dt
            if k > 0 {
                let s = (trueSpeed(t - dt) + trueSpeed(t)) / 2
                let h = ((heading(t - dt) + heading(t)) / 2) * .pi / 180
                x += s * sin(h) * dt
                y += s * cos(h) * dt
            }
            let tick = (t / 0.5).rounded(.down) * 0.5
            let stationary = tick >= 1.6 + 1.5
            let speed = stationary ? 0 : trueSpeed(tick)
            let h = heading(tick) * .pi / 180
            out.append(TrackPoint(t: t, x: x, y: y, vx: speed * sin(h), vy: speed * cos(h),
                                  sigmaMps: declaredSelfSigmaMps))
        }
        return out
    }

    // MARK: - Mechanism 4: the latch holds a frozen arrow while both phones are still

    /// The latch's five rules are: peer change, range jump (radial), ranges stopped, own travel, and a
    /// disagreeing newer solve. A friend who walks AROUND a still user changes the bearing at `v/ρ` rad/s
    /// and barely changes the range — so no rule fires, and while the user is still the solver refuses
    /// (`motion_too_small`), so rule 5 never has anything to disagree with. The arrow is a memory with no
    /// expiry, drawn at the σ it was solved with.
    func testTheLatchExpiresWhenTheUserIsStillAndThePeerWalksAroundThem() {
        var latch = BearingLatch()
        // A bearing is obtained at t = 0 with the friend 3 m away.
        XCTAssertNil(latch.update(nowMs: 0, peerKey: "a", rangeM: 3.0, travelM: 0,
                                  solve: BearingLatch.Candidate(bearingDeg: 90, sigmaDeg: 4)))
        XCTAssertNotNil(latch.held)

        // 30 s of the friend walking a circle at constant range (tangential motion: the range does not
        // move, which is what rule 2 needs it to do), while the user stands still (travel does not move,
        // which is what rule 4 needs it to do) and the ranges keep arriving (so rule 3 never fires).
        var lastInvalidation: BearingLatch.Invalidation?
        for k in 1...300 {
            lastInvalidation = latch.update(nowMs: Int64(k) * 100, peerKey: "a", rangeM: 3.0,
                                            travelM: 0, solve: nil)
            if latch.held == nil { break }
        }
        // FLIPPED BY THE MERGED FIX (feat/field-build-all): BearingLatch rule 6 `walker_stopped`
        // (docs/ops/FIND-ARROW-HOLD.md) drops the hold 5 s after the walker's last motion, so a still
        // user with a friend circling at constant range no longer carries an immortal arrow.
        XCTAssertNotNil(lastInvalidation, "rule 6 fires: the hold does not survive a still walker")
        XCTAssertEqual(lastInvalidation, .walkerStopped,
                        "the invalidation names walker_stopped")
        XCTAssertNil(latch.held, "the arrow leaves the screen once the walker has been still long enough")

        // What that means in degrees: at 3 m a friend walking at 1.4 m/s tangentially changes the true
        // bearing by atan(1.4·t/3) — 25° in 1.0 s, 90° in 2.1 s. The arrow never notices, because the only
        // travel budget is the user's own:
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 3.0), 1.399, accuracy: 0.01,
                       "own travel stays bounded at tan(25°)·ρ; the peer side is now covered by rule 6")
    }

    // MARK: - Mechanism 5: the declared self σ is a hardcoded constant

    /// `RangeRateBearingTracker.note(rangeMeters:velocity:)` takes `(x, y)` and no σ, and writes
    /// `selfSigmaMps = 0.08` into every sample; `RadarUWBCoordinator.directionSource` builds that tuple from
    /// `OwnVelocity` and drops `OwnVelocity.sigmaMps` (≈0.31 m/s for a PDR walk: 15 % step-length error plus
    /// the ±10° body allowance and the compass accuracy). The motion gate is `rms|Δv| ≥ 3 × max σ`, so the
    /// hardcode is the difference between drawing an arrow and refusing: 3 × √(0.08² + 0.3²) = 0.93 m/s
    /// against 3 × √(0.31² + 0.3²) = 1.29 m/s.
    func testTheDeclaredSelfSigmaDecidesWhetherASlowWalkSolvesAtAll() {
        let peer = Self.stillPeer(4, 1)
        for speed in [0.95, 1.1] {
            // The tracker's declaration: 0.08 on every sample → a slow walk solves.
            let hardcoded = Self.solve(track: Self.walk(speed: speed, h1: 90,
                                                        sigmaMps: Self.declaredSelfSigmaMps), peer: peer)
            XCTAssertEqual(hardcoded.result.verdict, RangeRateBearing.Verdict.ok,
                            "at \(speed) m/s the hardcoded 0.08 clears the motion gate")

            // The estimator's own PDR σ for the same walk: 0.31 → the same window refuses.
            let honest = Self.solve(track: Self.walk(speed: speed, h1: 90, sigmaMps: 0.31), peer: peer)
            XCTAssertEqual(honest.result.verdict, RangeRateBearing.Verdict.refuse)
            XCTAssertEqual(honest.result.reason, "motion_too_small",
                           "at \(speed) m/s the honest PDR σ refuses: the hardcode is what admits the solve")
        }
    }
}
