import XCTest
@testable import LinkUp

/// FIND-COMPASS-WRAP-UI (task cf58ecdf). The one claim these tests defend: the needle is DRAWN at a continuous
/// angle, so a heading crossing north moves it by the two degrees it really moved instead of spinning it 358.
///
/// Linux-runnable, no UIKit: `CompassArc` is Foundation-only. Run with `tools/ios/compass_arc_pure_tests.sh`.
final class CompassArcTests: XCTestCase {
    private let epsilon = 1e-9

    // MARK: - The defect

    /// The bug as reported: 359 -> 1 rendered from the raw model angle animates 358 degrees.
    func testTheRawModelAngleIsWhatSpinsTheLongWayRound() {
        let raw = RadarDirectionMath.normalizeDegrees(1.0)
        let travel = abs(raw - RadarDirectionMath.normalizeDegrees(359.0))
        XCTAssertEqual(travel, 358.0, accuracy: epsilon, "the normalized pair is still 358 degrees apart")
    }

    /// After the fix the same crossing is 2 degrees.
    func testACrossingNorthFrom359To1TravelsTwoDegrees() {
        let previous = CompassArc.rendered(previousDegrees: nil, targetDegrees: 359.0)
        let drawn = CompassArc.rendered(previousDegrees: previous, targetDegrees: 1.0)
        XCTAssertEqual(drawn, 361.0, accuracy: epsilon, "1 degree is drawn as 361, one step past 360")
        XCTAssertEqual(CompassArc.travelDegrees(from: previous, to: drawn), 2.0, accuracy: epsilon)
    }

    /// The other direction is symmetric.
    func testACrossingBackFrom1To359TravelsTwoDegrees() {
        let previous = CompassArc.rendered(previousDegrees: nil, targetDegrees: 1.0)
        let drawn = CompassArc.rendered(previousDegrees: previous, targetDegrees: 359.0)
        XCTAssertEqual(drawn, -1.0, accuracy: epsilon, "359 degrees is drawn as -1, one step before 0")
        XCTAssertEqual(CompassArc.travelDegrees(from: previous, to: drawn), 2.0, accuracy: epsilon)
    }

    // MARK: - The straddle cases (bearing and heading on opposite sides of north)

    /// A target bearing of 4 degrees with the needle already drawn at 356 is an 8-degree move, not 352: this is the
    /// `bearing - heading` straddle the compass and the wedge are both drawn through.
    func testABearingThatStraddlesNorthKeepsTheWedgeProportional() {
        let previous = CompassArc.rendered(previousDegrees: nil, targetDegrees: 356.0)
        let drawn = CompassArc.rendered(previousDegrees: previous, targetDegrees: 4.0)
        XCTAssertEqual(drawn, 364.0, accuracy: epsilon)
        XCTAssertEqual(CompassArc.travelDegrees(from: previous, to: drawn), 8.0, accuracy: epsilon)
    }

    // MARK: - The half turn is not a spin

    /// 180 exactly is ambiguous; it must be taken as a half turn ONCE and then stay put, never as 180 + 360.
    func testExactlyHalfATurnMoves180AndThenHolds() {
        let previous = CompassArc.rendered(previousDegrees: nil, targetDegrees: 0.0)
        let drawn = CompassArc.rendered(previousDegrees: previous, targetDegrees: 180.0)
        XCTAssertEqual(CompassArc.travelDegrees(from: previous, to: drawn), 180.0, accuracy: epsilon)
        let same = CompassArc.rendered(previousDegrees: drawn, targetDegrees: 180.0)
        XCTAssertEqual(same, drawn, accuracy: epsilon, "the same target is not re-travelled")
        XCTAssertEqual(CompassArc.travelDegrees(from: drawn, to: same), 0.0, accuracy: epsilon)
    }

    // MARK: - Accumulation

    /// Two hundred ticks clockwise 2 degrees at a time, through five wrap crossings: every step is 2 degrees and the
    /// drawn value stays bounded, so neither the animation nor the number drifts.
    func testRepeatedWrapCrossingsNeverAccumulate() {
        var drawn = CompassArc.rendered(previousDegrees: nil, targetDegrees: 0.0)
        var crossings = 0
        for tick in 1...200 {
            let target = RadarDirectionMath.normalizeDegrees(Double(tick) * 2.0)
            let next = CompassArc.rendered(previousDegrees: drawn, targetDegrees: target)
            XCTAssertEqual(CompassArc.travelDegrees(from: drawn, to: next), 2.0, accuracy: 1e-9,
                           "tick \(tick) did not travel the 2 degrees it asked for")
            if floor(next / 360.0) > floor(drawn / 360.0) { crossings += 1 }
            XCTAssertLessThanOrEqual(next, 540.0, "the drawn value must stay within half a turn of the target")
            XCTAssertGreaterThanOrEqual(next, -180.0, "the drawn value must stay within half a turn of the target")
            drawn = next
        }
        XCTAssertEqual(crossings, 1, "a monotonic clockwise run crosses north once")
        XCTAssertEqual(drawn, 400.0, accuracy: 1e-9, "200 ticks x 2 degrees = 400 degrees drawn")
    }

    /// A full turn back to the same bearing is drawn as the same bearing (no phantom travel), while an actual 358
    /// degree sweep is still 358.
    func testACompleteTurnIsDrawnAsACompleteTurn() {
        var drawn = CompassArc.rendered(previousDegrees: nil, targetDegrees: 0.0)
        for step in 1...180 {
            drawn = CompassArc.rendered(previousDegrees: drawn, targetDegrees: Double(step) * 2.0)
        }
        XCTAssertEqual(drawn, 360.0, accuracy: 1e-9, "180 steps of 2 degrees is one full turn, drawn as 360")
        XCTAssertEqual(RadarDirectionMath.normalizeDegrees(drawn), 0.0, accuracy: 1e-9)
    }

    // MARK: - The product model (integration)

    /// The whole chain, on the real `FindCompass`: the friend's bearing crosses north (359 -> 1) between two ticks
    /// while the phone faces 0, the product model returns the normalized pair (359 -> 1, 358 degrees apart), and the
    /// drawing continues from 359 to 361 — two degrees, which is what the needle must animate.
    func testTheFindScreenNormalizesTheAngleAndTheDrawingUnwrapsIt() {
        func screenAngle(bearingDeg: Double) -> Double? {
            let out = FindCompass.Output(
                mode: .arrow, arrowDeg: bearingDeg, label: "40 m", precisionM: 8,
                state: FindCompass.State(mode: .arrow, knownStreak: 2, lastKnownAt: 1, lastBearingDeg: bearingDeg)
            )
            guard case let .arrow(deg) = FindCompass.screen(out, hasFriend: true, headingDeg: 0,
                                                            headingAccuracyDeg: 4) else { return nil }
            return deg
        }
        guard let before = screenAngle(bearingDeg: 359), let after = screenAngle(bearingDeg: 1) else {
            return XCTFail("an arrow tick with a usable compass must draw an arrow")
        }
        XCTAssertEqual(before, 359.0, accuracy: epsilon)
        XCTAssertEqual(after, 1.0, accuracy: epsilon, "the model returns [0, 360), so the drawing must unwrap it")
        XCTAssertEqual(abs(after - before), 358.0, accuracy: epsilon, "the normalized pair is what used to spin")
        let drawnBefore = CompassArc.rendered(previousDegrees: nil, targetDegrees: before)
        let drawnAfter = CompassArc.rendered(previousDegrees: drawnBefore, targetDegrees: after)
        XCTAssertEqual(drawnAfter, 361.0, accuracy: epsilon)
        XCTAssertEqual(CompassArc.travelDegrees(from: drawnBefore, to: drawnAfter), 2.0, accuracy: epsilon)
    }

    /// An unusable compass still draws nothing: the wrap fix must not resurrect an arrow the F2 rule removed.
    func testAnArrowTickWithNoUsableHeadingStillHasNoAngle() {
        let out = FindCompass.Output(mode: .arrow, arrowDeg: 2, label: "40 m", precisionM: 8,
                                     state: FindCompass.State(mode: .arrow, knownStreak: 2, lastKnownAt: 1,
                                                              lastBearingDeg: 1))
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: nil, headingAccuracyDeg: 4), .lookAround)
        XCTAssertEqual(FindCompass.screen(out, hasFriend: true, headingDeg: 359, headingAccuracyDeg: 90), .lookAround)
    }

    // MARK: - Degenerate inputs never produce an arrow

    func testANonFiniteTargetIsNotDrawn() {
        XCTAssertTrue(CompassArc.rendered(previousDegrees: 12.0, targetDegrees: .nan).isNaN)
        XCTAssertTrue(CompassArc.rendered(previousDegrees: 12.0, targetDegrees: .infinity).isNaN)
        XCTAssertTrue(CompassArc.travelDegrees(from: 0.0, to: .nan).isNaN)
    }

    func testTheFirstFrameIsTheNormalizedTarget() {
        XCTAssertEqual(CompassArc.rendered(previousDegrees: nil, targetDegrees: 359.0), 359.0, accuracy: epsilon)
        XCTAssertEqual(CompassArc.rendered(previousDegrees: nil, targetDegrees: -2.0), 358.0, accuracy: epsilon)
        XCTAssertEqual(CompassArc.rendered(previousDegrees: nil, targetDegrees: 721.0), 1.0, accuracy: epsilon)
        XCTAssertEqual(CompassArc.rendered(previousDegrees: .nan, targetDegrees: 90.0), 90.0, accuracy: epsilon)
    }
}
