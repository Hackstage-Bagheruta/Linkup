import Foundation
import XCTest
@testable import LinkUp

/// FIND-DIRECTION-UI-TRUTH (task b38e79f6): "the distance is right and the arrow points the wrong way".
///
/// # What this suite is for
///
/// The field report is about an iPhone 15 Pro / 15 Pro Max, where `NINearbyObject.direction` is `nil` on every
/// session (`uwb_caps direction=false, precise_distance=true`). Those phones therefore never draw a *measured*
/// angle: every arrow they show is either **solved** (our own range-rate solver, `RangeRateBearing` →
/// `BearingLatch`) or **pinned** (GPS geometry to the friend's shared pin). Both are derived angles, both can be
/// right about the metres and wrong about the bearing, and neither says so on screen.
///
/// This suite pins the two halves of that claim that a Linux host can actually prove:
///
/// * **the UI geometry does not create a wrong direction on its own** — the screen angle is exactly
///   `normalize(bearing − heading)`, the wrap takes the short arc, the reciprocity of the geometry is exact, and an
///   invalid direction is *never* drawn as an arrow (tests 1–4);
/// * **the UI does not overstate a solved angle** — a held arrow is withdrawn once its solve is older than the
///   compass's own exit window, and a distance-only UWB row no longer shadows a plot that can point (tests 5–7).
///
/// Cheap to run with no Xcode: `tools/ios/find_direction_ui_geometry_tests.sh`.
final class FindDirectionUITruthTests: XCTestCase {
    // MARK: - Helpers

    /// A solved/measured UWB plot with a 3° wedge (`halo = d·tan σ`, so `FindCompass.wedgeDeg` reads σ back).
    private func uwbPlot(bearingDeg: Double, distanceM: Double = 2.3, sigmaDeg: Double = 3,
                         ageSeconds: Double = 0.1, bearingAgeSeconds: Double? = nil) -> FindCompass.PlotInput {
        guard let plot = UWBFindFeed.plot(bearingDeg: bearingDeg, distanceM: distanceM,
                                          bearingSigmaDeg: sigmaDeg, ageSeconds: ageSeconds,
                                          bearingAgeSeconds: bearingAgeSeconds) else {
            XCTFail("UWBFindFeed.plot returned nil for a valid fix")
            return FindCompass.PlotInput(kind: .list)
        }
        return plot
    }

    /// Two ticks: `FindCompass` needs `arrowEnterTicks` consecutive usable bearings before it draws (F2 hysteresis).
    private func twoTicks(_ plot: FindCompass.PlotInput?, headingDeg: Double?,
                          headingAccuracyDeg: Double? = 10) -> FindCompass.Output {
        let first = FindCompass.step(plot: plot, headingDeg: headingDeg, headingAccuracyDeg: headingAccuracyDeg,
                                     prev: FindCompass.State(), now: 0)
        return FindCompass.step(plot: plot, headingDeg: headingDeg, headingAccuracyDeg: headingAccuracyDeg,
                                prev: first.state, now: 1)
    }

    private func arrowDeg(_ plot: FindCompass.PlotInput?, headingDeg: Double?) -> Double? {
        let out = twoTicks(plot, headingDeg: headingDeg)
        guard case let .arrow(deg) = FindCompass.screen(out, hasFriend: true, headingDeg: headingDeg,
                                                        headingAccuracyDeg: 10) else { return nil }
        return deg
    }

    /// Shortest signed difference, degrees in (-180, 180]. Local to the test on purpose: a wrong product helper
    /// must not be able to make a geometry assertion pass.
    private func wrap180(_ degrees: Double) -> Double {
        var v = degrees.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 }
        if v <= -180 { v += 360 }
        return v
    }

    // MARK: (1) The exact screen angle, for every heading the brief names

    /// A solved bearing of 100° (east-south-east), rendered against each heading. The screen angle is
    /// `normalize(bearing − heading)` and nothing else: no fixed offset, no double subtraction, no radian leak.
    ///
    /// A constant 90° error would show up here as every row being 90° off; a 180° one as every row being 280 apart;
    /// a degrees/radians mix as a wildly varying, non-linear column. The expected values are written out by hand so
    /// the table is a contract, not a restatement of the implementation.
    func testSolvedBearingRendersAtTheExactScreenAngleForEachHeading() {
        let bearing = 100.0
        let cases: [(heading: Double, expected: Double)] = [
            (0, 100),    // ahead and to the right of north
            (45, 55),    // friend 55° clockwise from where the phone points
            (90, 10),    // facing east: almost straight ahead
            (180, 280),  // facing south: the friend is behind-left
            (270, 190),  // facing west: behind-right
            (359, 101),  // one degree short of north
            (1, 99),     // one degree past north
        ]
        let plot = uwbPlot(bearingDeg: bearing)
        for c in cases {
            let deg = arrowDeg(plot, headingDeg: c.heading)
            XCTAssertNotNil(deg, "no arrow for heading \(c.heading)")
            guard let deg else { continue }
            XCTAssertEqual(deg, c.expected, accuracy: 1e-9,
                           "heading \(c.heading): screen angle \(deg), expected \(c.expected)")
            // The drawn angle is a screen angle, so it must be in [0, 360).
            XCTAssertGreaterThanOrEqual(deg, 0)
            XCTAssertLessThan(deg, 360)
        }
    }

    /// The same table through `liveArrowDeg`, which is what the 0.5 s redraw actually calls: between radar ticks the
    /// needle is the HELD ABSOLUTE bearing re-projected onto the LIVE heading (REQ-4). A view that subtracted the
    /// heading twice, or forgot to, disagrees with the tick here.
    func testTheLiveReprojectionIsTheSameAngleAsTheTick() {
        let plot = uwbPlot(bearingDeg: 100)
        for heading in [0.0, 45, 90, 180, 270, 359, 1] {
            let out = twoTicks(plot, headingDeg: heading)
            XCTAssertEqual(out.mode, .arrow)
            let live = FindCompass.liveArrowDeg(out, headingDeg: heading, headingAccuracyDeg: 10)
            XCTAssertEqual(live ?? .nan, RadarDirectionMath.normalizeDegrees(100 - heading), accuracy: 1e-9)
        }
    }

    /// A heading the compass cannot vouch for never produces an angle, however good the bearing is: the arrow is
    /// the pair (bearing, heading), and half a pair is not a direction.
    func testAnUnusableHeadingProducesNoAngleAtAll() {
        let plot = uwbPlot(bearingDeg: 100)
        let out = twoTicks(plot, headingDeg: 0, headingAccuracyDeg: 90)  // > Radar6.compassMaxAccuracyDeg = 45
        XCTAssertNotEqual(out.mode, .arrow)
        XCTAssertNil(out.arrowDeg)
        XCTAssertNil(FindCompass.liveArrowDeg(out, headingDeg: 0, headingAccuracyDeg: 90))
    }

    // MARK: (2) 359 → 1 takes the short arc, and never passes through 358

    /// The renderer is handed a CONTINUOUS angle, and the only number that decides the route is
    /// `ShortestArc.advance`. `359 → 1` must be `+2`, and every interpolated frame of that 0.25 s animation must lie
    /// in the forward 2° between the two samples — a `-358` delta would sweep the needle through 358, 270, 180 …
    /// (the "quick 360° spin instead of remaining briefly in place" of FIND-COMPASS-WRAP-UI).
    func testNorthCrossingInterpolatesInsideTheShortArc() {
        let from = 359.0
        let to = 1.0
        XCTAssertEqual(ShortestArc.delta(from: from, to: to), 2, accuracy: 1e-12,
                       "359 -> 1 must be +2 degrees of travel, not -358")

        let continuous = ShortestArc.advance(from, toward: to)
        XCTAssertEqual(continuous, 361, accuracy: 1e-12, "the continuous value leaves [0,360) on purpose")

        // Simulate the animation: 40 frames linearly interpolated over the continuous value.
        let frames = 40
        var sawIntermediate = false
        for step in 0...frames {
            let t = Double(step) / Double(frames)
            let value = from + (continuous - from) * t
            guard value.isFinite else { return XCTFail("non-finite frame") }
            // Positive = clockwise = forward across north. A long-way sweep goes NEGATIVE here immediately.
            let forward = wrap180(value - from)
            XCTAssertGreaterThanOrEqual(forward, -1e-9,
                                        "frame \(step) at \(value)° travels backwards (through \(wrap180(value)))")
            XCTAssertLessThanOrEqual(forward, 2 + 1e-9, "frame \(step) at \(value)° overshoots the 2° arc")
            let normalized = RadarDirectionMath.normalizeDegrees(value)
            XCTAssertFalse((2.0...357.0).contains(normalized),
                           "frame \(step) passed through \(normalized)°, which is the long way round")
            if normalized > 0, normalized < 1 { sawIntermediate = true }
        }
        XCTAssertTrue(sawIntermediate, "the sweep never crossed 0/360, so the crossing was not exercised")

        // Backwards across north is symmetric: -2, and it must stay negative.
        XCTAssertEqual(ShortestArc.delta(from: 1, to: 359), -2, accuracy: 1e-12)
    }

    /// Repeated crossings do not accumulate: after 100 wraps of the same ±2° the needle is still exactly on target.
    /// A drifting accumulator shows up as an arrow that is a degree or two off after a minute of turning.
    func testRepeatedNorthCrossingsDoNotAccumulateError() {
        var continuous = 359.0
        for i in 0..<100 {
            continuous = ShortestArc.advance(continuous, toward: i.isMultiple(of: 2) ? 1 : 359)
        }
        XCTAssertEqual(ShortestArc.residual(continuous, target: 359), 0, accuracy: 1e-9)
        // ...and the continuous value itself is still a whole number of turns away from the real angle.
        let turns = (continuous - 359) / 360
        XCTAssertEqual(turns, turns.rounded(), accuracy: 1e-9)
    }

    // MARK: (3) Bidirectional invariance — the geometry, the solver, and the screen

    /// Positions in, bearings out: the bearing from A to B and from B to A differ by exactly 180° modulo 360, over
    /// random positions and random headings. This is the property that a 180° mirror bug breaks and a sign flip
    /// hides, and it is computed with the solver's OWN vector convention (`x` east, `y` north).
    func testReciprocalBearingsDifferByExactlyHalfATurn() {
        var seed: UInt64 = 0xF1D1_5EED
        func next() -> Double {
            seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(seed >> 11) / Double(1 << 53)
        }
        for i in 0..<200 {
            let ax = next() * 200 - 100, ay = next() * 200 - 100
            let bx = next() * 200 - 100, by = next() * 200 - 100
            guard hypot(bx - ax, by - ay) > 0.01 else { continue }

            let aToB = RangeRateBearing.bearingOfVector(bx - ax, by - ay)
            let bToA = RangeRateBearing.bearingOfVector(ax - bx, ay - by)
            XCTAssertEqual(wrap180(bToA - aToB - 180), 0, accuracy: 1e-9,
                           "case \(i): A->B \(aToB)°, B->A \(bToA)° are not reciprocal")

            // ...and the SCREEN keeps that property: both arrows, seen from the same heading, are 180° apart.
            let heading = next() * 360
            let forward = arrowDeg(uwbPlot(bearingDeg: aToB), headingDeg: heading)
            let backward = arrowDeg(uwbPlot(bearingDeg: bToA), headingDeg: heading)
            XCTAssertNotNil(forward)
            XCTAssertNotNil(backward)
            guard let forward, let backward else { continue }
            XCTAssertEqual(wrap180(backward - forward - 180), 0, accuracy: 1e-9,
                           "case \(i): screen angles \(forward)° / \(backward)° at heading \(heading)°")
        }
    }

    /// The SOLVER's own reciprocity, which the ToA/ToB screen test above cannot see: solved from the walker's side
    /// (peer stationary, walker moving) and from the peer's side (walker stationary, peer moving), the same range
    /// stream must yield bearings 180° apart.
    ///
    /// This is the invariance that makes a solved arrow falsifiable in the field: two phones reporting an arrow
    /// 180° apart for the same walk is a frame bug, not a range bug.
    func testTheSolverIsReciprocalWhenTheRolesAreSwapped() {
        // A straight-ish L walk past a peer 3 m north-east, sampled at the Nearby Interaction rate.
        let dt = 0.25
        let speed = 1.2
        var selfPos = (x: 0.0, y: 0.0)
        let peerPos = (x: 2.0, y: 3.0)
        var ranges: [RangeRateBearing.RangeSample] = []
        var walkerVel: [RangeRateBearing.VelocitySample] = []
        var zeroVel: [RangeRateBearing.VelocitySample] = []
        var track: [(x: Double, y: Double)] = []
        var now = 0.0
        for step in 0..<24 {
            let heading = step < 12 ? 0.0 : 90.0        // north, then east
            let rad = heading * Double.pi / 180
            let vx = speed * sin(rad), vy = speed * cos(rad)
            let range = hypot(peerPos.x - selfPos.x, peerPos.y - selfPos.y)
            ranges.append(RangeRateBearing.RangeSample(t: now, rho: range))
            track.append(selfPos)
            walkerVel.append(RangeRateBearing.VelocitySample(t: now, x: vx, y: vy, sigmaMps: 0.08))
            zeroVel.append(RangeRateBearing.VelocitySample(t: now, x: 0, y: 0, sigmaMps: 0.08))
            now += dt
            selfPos = (x: selfPos.x + vx * dt, y: selfPos.y + vy * dt)
        }

        func solve(selfVel: [RangeRateBearing.VelocitySample],
                   peerVel: [RangeRateBearing.VelocitySample]?) -> RangeRateBearing.Result {
            RangeRateBearing.solve(RangeRateBearing.Input(
                ranges: ranges, selfVel: selfVel, peerVel: peerVel, window: 3,
                selfSigmaMps: 0.08, peerStationarySigmaMps: 0.3, native: nil,
                ranging: RangeRateBearing.Ranging(source: "uwb", sigmaRangeM: 0.05),
                clock: RangeRateBearing.Clock(offsetMs: 0, boundMs: 10)
            ))
        }

        let fromWalker = solve(selfVel: walkerVel, peerVel: nil)
        guard fromWalker.verdict == .ok, let theta = fromWalker.bearingDeg else {
            return XCTFail("the walker's own solve refused: \(fromWalker.reason)")
        }
        // Sanity: the solved angle points at the peer as seen from the walker somewhere in the middle of the window
        // (the solver centres its near-field fit there). A reciprocity test alone cannot catch a solve that is
        // consistently wrong, so this anchor is asserted first.
        let anchors = (10...13).map { index -> Double in
            RangeRateBearing.bearingOfVector(peerPos.x - track[index].x, peerPos.y - track[index].y)
        }
        let best = anchors.map { abs(wrap180(theta - $0)) }.min() ?? 360
        XCTAssertLessThan(best, 25,
                          "solved bearing \(theta)° is not toward the peer (anchors \(anchors))")

        let fromPeer = solve(selfVel: zeroVel, peerVel: walkerVel)
        guard fromPeer.verdict == .ok, let reciprocal = fromPeer.bearingDeg else {
            return XCTFail("the reciprocal solve refused: \(fromPeer.reason)")
        }
        XCTAssertEqual(wrap180(reciprocal - theta - 180), 0, accuracy: 1.0,
                       "reciprocal solves disagree: \(theta)° vs \(reciprocal)° (expected 180° apart)")
    }

    // MARK: (4) No direction ⇒ look around, never a zero-bearing arrow

    /// The failure mode this rules out is the cheapest one to ship: a placeholder bearing of `0` (or a `NaN` that
    /// normalizes to `0`) rendered as an arrow pointing north with full confidence. Every way the direction can be
    /// invalid is checked, and each one must land on `.lookAround` — with the DISTANCE still on screen, because the
    /// metres are real.
    func testInvalidDirectionShowsLookAroundAndNeverAZeroBearing() {
        // (a) the OS measured no direction at all (the 15 Pro case): NaN bearing, bearingKnown false
        let distanceOnly = uwbPlot(bearingDeg: .nan, distanceM: 2.3, sigmaDeg: 90)
        XCTAssertFalse(distanceOnly.bearingKnown)

        // (b) a bearing the source does not vouch for, with a perfectly finite 0° in it
        var zeroBearing = uwbPlot(bearingDeg: 0)
        zeroBearing.bearingKnown = false

        // (c) a peer overhead: σ = 90° > maxWedgeDeg (25°), so the angle is refused by the wedge rule
        let overhead = uwbPlot(bearingDeg: 100, distanceM: 2.3, sigmaDeg: 90)

        // (d) no heading at all, and (e) a heading the compass disowns
        let good = uwbPlot(bearingDeg: 100)

        let cases: [(name: String, plot: FindCompass.PlotInput, heading: Double?, accuracy: Double?)] = [
            ("no measured direction", distanceOnly, 0, 10),
            ("unvouched bearing 0", zeroBearing, 0, 10),
            ("overhead (wedge 90)", overhead, 0, 10),
            ("no heading", good, nil, 10),
            ("unusable heading", good, 0, 90),
        ]
        for c in cases {
            let out = twoTicks(c.plot, headingDeg: c.heading, headingAccuracyDeg: c.accuracy)
            let screen = FindCompass.screen(out, hasFriend: true, headingDeg: c.heading,
                                            headingAccuracyDeg: c.accuracy)
            XCTAssertEqual(screen, .lookAround, "\(c.name) must be look_around")
            XCTAssertNil(out.arrowDeg, "\(c.name) must not carry an angle")
            // The distance survives: an invalid direction is not an invalid range.
            XCTAssertNotNil(out.measuredText ?? out.distanceText, "\(c.name) lost the distance too")
            if case .arrow = screen { XCTFail("\(c.name) drew an arrow") }
        }
    }

    /// No friend at all is `no_data`, which the view renders as "No location pin yet"/"Not nearby right now" — the
    /// other honest empty screen. Neither state may fall back to a north arrow.
    func testNoPlotIsNoDataAndNotAnArrow() {
        let out = FindCompass.step(plot: nil, headingDeg: 0, headingAccuracyDeg: 10, prev: FindCompass.State(), now: 0)
        XCTAssertEqual(out.mode, .noData)
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .noData)
        XCTAssertEqual(FindCompass.screen(nil, hasFriend: false, headingDeg: 0, headingAccuracyDeg: 10), .noData)
        XCTAssertEqual(FindCompass.screen(nil, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .lookAround)
    }

    // MARK: (5) A held (solved) arrow is withdrawn once its solve is old

    /// The field scenario, end to end and with no device: the solver obtains a bearing, the walker STOPS, and the
    /// peer keeps sending ranges at the same distance.
    ///
    /// Every `BearingLatch` rule stays satisfied — ranges arrive (rule 3), the range does not change (rule 2), there
    /// is no travel (rule 4) and no newer solve to disagree with (rule 5) — so the latch keeps holding. That is by
    /// design. What must NOT happen is the screen keeping a certain-looking arrow for as long as the hold lasts: the
    /// angle's age is what decides, and past `FindArrowTruth.solvedHoldMaxAgeSec` the arrow is gone while the metres
    /// stay.
    func testAHeldSolvedArrowIsWithdrawnWhenItsSolveAgesOut() {
        let peer = "friend"
        var latch = BearingLatch()
        let solved = BearingLatch.Candidate(bearingDeg: 100, sigmaDeg: 6)
        latch.update(nowMs: 0, peerKey: peer, rangeM: 2.0, travelM: 0, solve: solved)
        guard let held = latch.held else { return XCTFail("the latch did not take the first solve") }
        XCTAssertEqual(held.bearingDeg, 100)

        // 6 s of unchanged range, no travel, and the solver refusing (`peer_stationary`) the whole time.
        var nowMs: Int64 = 500
        while nowMs <= 6_000 {
            latch.update(nowMs: nowMs, peerKey: peer, rangeM: 2.0, travelM: 0, solve: nil)
            nowMs += 500
        }
        XCTAssertNotNil(latch.held, "the latch is documented to hold here; the SCREEN is what must stop drawing")

        guard let age = latch.heldAgeSec(nowMs: 6_000) else { return XCTFail("no hold age") }
        XCTAssertEqual(age, 6.0, accuracy: 1e-9)

        // The screen: the same fix, with the two ages. The distance is as fresh as the sample; the angle is 6 s old.
        let plot = uwbPlot(bearingDeg: held.bearingDeg, distanceM: 2.0, sigmaDeg: 6,
                           ageSeconds: 0.1, bearingAgeSeconds: age)
        XCTAssertFalse(plot.bearingKnown, "a 6 s old solve must not be drawn as an arrow")
        XCTAssertEqual(plot.measuredText, "~2.0 m", "the measured distance must survive the withheld angle")

        let out = twoTicks(plot, headingDeg: 0)
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: 0, headingAccuracyDeg: 10), .lookAround)
    }

    /// ...and the boundary of that window, measured from both sides, plus the fact that an UNKNOWN age (a measured
    /// angle, where the sample age stands in) is not a stale one.
    func testTheSolvedHoldWindowIsTheCompassExitWindowAndIsExclusive() {
        XCTAssertEqual(FindArrowTruth.solvedHoldMaxAgeSec, FindCompass.arrowExitSec,
                       "the solved-arrow window and the compass's own exit window are the same 5 s")
        XCTAssertTrue(FindArrowTruth.bearingUsable(ageSeconds: 4.999))
        XCTAssertFalse(FindArrowTruth.bearingUsable(ageSeconds: 5.0))
        XCTAssertFalse(FindArrowTruth.bearingUsable(ageSeconds: 6.0))
        XCTAssertTrue(FindArrowTruth.bearingUsable(ageSeconds: nil), "an unknown age is not evidence of an old solve")
        XCTAssertTrue(FindArrowTruth.bearingUsable(ageSeconds: .nan))

        // A measured angle (age == sample age) keeps working exactly as before: nothing about a phone whose
        // `direction` is real changed.
        let measured = uwbPlot(bearingDeg: 100, ageSeconds: 0.1, bearingAgeSeconds: 0.1)
        XCTAssertTrue(measured.bearingKnown)
        XCTAssertNotNil(arrowDeg(measured, headingDeg: 0))

        // At 4.9 s the solve is still drawn — the hold is useful, not decoration.
        let young = uwbPlot(bearingDeg: 100, ageSeconds: 0.1, bearingAgeSeconds: 4.9)
        XCTAssertTrue(young.bearingKnown)
        XCTAssertNotNil(arrowDeg(young, headingDeg: 0))
    }

    /// The regression fence for the age rule: the OLD call shape (no bearing age) still draws, because for a
    /// measured angle the sample age IS the angle's age. If this ever stops being true, every native-direction phone
    /// loses its arrow.
    func testTheSampleAgeCallShapeStillDrawsAMeasuredArrow() {
        let plot = uwbPlot(bearingDeg: 100, ageSeconds: 0.1)
        XCTAssertTrue(plot.bearingKnown)
        XCTAssertEqual(arrowDeg(plot, headingDeg: 0) ?? .nan, 100, accuracy: 1e-9)
    }

    // MARK: (6) A distance-only UWB row must not shadow a plot that can point

    /// The exact inversion the 15 Pro report describes: NI delivers distance and no direction, so
    /// `UWBFindFeed.plot` returns a distance-only plot — and `UWBFindSource.preferred` (`UWB > GPS > RSSI`, the
    /// FIND-DISTANCE-TRUTH rule for the NUMBER) picked it anyway. Find then said *Direction unknown here* while the
    /// friend's radar plot carried a solved bearing from the same radio.
    func testADistanceOnlyUwbRowDoesNotHideAPlotThatCanPoint() {
        let distanceOnlyUWB = uwbPlot(bearingDeg: .nan, distanceM: 2.3, sigmaDeg: 90)
        let solvedRadarPlot = FindCompass.PlotInput(kind: .point, bearingDeg: 210, bearingKnown: true,
                                                   distanceM: 2.3, haloM: UWBFindFeed.haloMeters(distanceM: 2.3,
                                                                                               bearingSigmaDeg: 6),
                                                   label: "2 m", rssiOverride: false, trueDistanceM: 2.3,
                                                   measuredText: nil)

        // The frozen distance order still says UWB, and it is still right about the number.
        XCTAssertEqual(UWBFindSource.preferred(uwb: true, gps: true, rssi: false), .uwb)

        guard let chosen = UWBFindFeed.choose(uwb: distanceOnlyUWB, gps: solvedRadarPlot, rssi: nil) else {
            return XCTFail("nothing chosen")
        }
        XCTAssertTrue(chosen.bearingKnown, "the solved bearing was dropped in favour of a distance-only row")
        XCTAssertEqual(chosen.bearingDeg, 210, accuracy: 1e-9)
        XCTAssertEqual(chosen.measuredText, "~2.3 m",
                       "the measured copy belongs to the same radio measurement and must survive the switch")

        // And it renders: 210° bearing at heading 45°
        XCTAssertEqual(arrowDeg(chosen, headingDeg: 45) ?? .nan, 165, accuracy: 1e-9)
    }

    /// When nothing can point, the frozen order still decides, so the screen shows the best NUMBER.
    func testWhenNothingPointsTheDistanceOrderStillDecides() {
        let distanceOnlyUWB = uwbPlot(bearingDeg: .nan, distanceM: 2.3, sigmaDeg: 90)
        let noBearingGPS = FindCompass.PlotInput(kind: .point, bearingDeg: 12, bearingKnown: false, distanceM: 40,
                                                 haloM: 8, label: "40 m")
        let list = FindCompass.PlotInput.list(rssiDistanceM: 8)
        let chosen = UWBFindFeed.choose(uwb: distanceOnlyUWB, gps: noBearingGPS, rssi: list)
        XCTAssertEqual(chosen?.distanceM, 2.3, "the UWB distance wins when no plot can point")
        XCTAssertEqual(chosen?.bearingKnown, false)
        XCTAssertEqual(UWBFindFeed.choose(uwb: nil, gps: noBearingGPS, rssi: list)?.distanceM, 40)
        XCTAssertEqual(UWBFindFeed.choose(uwb: nil, gps: nil, rssi: list)?.kind, .list)
        XCTAssertNil(UWBFindFeed.choose(uwb: nil, gps: nil, rssi: nil))
    }

    // MARK: (7) The DEBUG line says WHICH arrow it was, and how old

    /// `measured` and `solved` arrows look identical on screen. The DEBUG Find-path line is the only place that can
    /// say which one the field tester was looking at — the question the 15 Pro report could not answer.
    func testTheDebugArrowTextNamesTheOriginAndTheAge() {
        XCTAssertEqual(FindArrowTruth.arrowText(held: false, origin: .solved, ageSeconds: 2), "none")
        XCTAssertEqual(FindArrowTruth.arrowText(held: true, origin: nil), "held")
        XCTAssertEqual(FindArrowTruth.arrowText(held: true, origin: .solved), "held solved")
        XCTAssertEqual(FindArrowTruth.arrowText(held: true, origin: .solved, ageSeconds: 4.24), "held solved 4.2 s")
        XCTAssertEqual(FindArrowTruth.arrowText(held: true, origin: .measured, ageSeconds: 0), "held measured 0.0 s")
        XCTAssertNil(FindArrowTruth.ageText(nil))
        XCTAssertNil(FindArrowTruth.ageText(.nan))

        let line = FindPathStatus.line(FindPathStatus.Inputs(findOpen: true, arrowHeld: true,
                                                             arrowOrigin: .solved, arrowAgeSec: 4.24))
        XCTAssertTrue(line.contains("arrow held solved 4.2 s"), line)
        // Nothing about the sigma or a coordinate may appear on a line meant for a bug report.
        XCTAssertFalse(line.contains("sigma"))
    }
}
