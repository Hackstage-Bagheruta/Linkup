import XCTest
@testable import LinkUp

/// FIND-COMPASS-WRAP-UI (task `cf58ecdf`): proof that the value handed to `.rotationEffect` always moves by the
/// shorter arc, so a heading crossing north moves 2° instead of spinning 358°.
///
/// Runs two ways: in Xcode with the app's test target (macOS/iOS simulator), and — the point of this file existing
/// in this shape — on a Linux host with no Xcode at all, via `tools/ios/find_compass_shortest_arc_tests.sh`
/// (SwiftPM, byte-identical copy of `ShortestArc.swift`). It imports Foundation only, so it compiles anywhere the
/// toolchain does.
///
/// Every assertion is about a NUMBER a renderer receives, never about what SwiftUI draws: `+361°` and `+1°` are
/// the same needle position, and that identity is what the view relies on. The rendering half is Mac-only.
final class ShortestArcTests: XCTestCase {
    private let accuracy = 1e-9

    // MARK: - the two directions of one wrap

    func testCrossingNorthForwardsIsPlusTwoDegrees() {
        // 359° -> 1°: the phone turned 2° clockwise. The old UI animated -358° here.
        XCTAssertEqual(ShortestArc.delta(from: 359, to: 1), 2, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.advance(359, toward: 1), 361, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.residual(361, target: 2), 1, accuracy: accuracy,
                       "the next sample at 2° moves the continuous value forward by exactly 1° more")
    }

    func testCrossingNorthBackwardsIsMinusTwoDegrees() {
        // 1° -> 359°: the phone turned 2° anticlockwise.
        XCTAssertEqual(ShortestArc.delta(from: 1, to: 359), -2, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.advance(1, toward: 359), -1, accuracy: accuracy)
    }

    func testTheWrapIsNeverTheLongWayRound() {
        // The failure mode in one assertion: the naive difference for 359 -> 1 is -358.
        XCTAssertEqual(1 - 359, -358, "sanity: this is the number the view used to animate")
        XCTAssertEqual(ShortestArc.delta(from: 359, to: 1), 2, accuracy: accuracy)
        XCTAssertNotEqual(ShortestArc.delta(from: 359, to: 1), 1 - 359)
    }

    // MARK: - exactly half a turn

    func testExactlyHalfATurnDoesNotSpin() {
        // 180° is its own mirror: the sign is a convention, the MAGNITUDE is what must not become a full turn.
        let forward = ShortestArc.delta(from: 0, to: 180)
        let backward = ShortestArc.delta(from: 180, to: 0)
        XCTAssertEqual(abs(forward), 180, accuracy: accuracy)
        XCTAssertEqual(abs(backward), 180, accuracy: accuracy)
        XCTAssertEqual(forward, 180, accuracy: accuracy, "+180 is in range, so it keeps its sign")
        // Both halves are the same length, so neither can be "the long way": a half turn is a half turn.
        XCTAssertEqual(ShortestArc.advance(0, toward: 180), 180, accuracy: accuracy)
        // Coming back the other way lands on 360, which is the same needle position as 0: the value keeps
        // counting up rather than snapping back through zero, and that equivalence is what the renderer shows.
        XCTAssertEqual(ShortestArc.advance(180, toward: 0), 360, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.residual(360, target: 0), 0, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.advance(360, toward: 0), 360, accuracy: accuracy, "already there: no move")
        // And the pathological input the renderer could receive if a source wrapped to -180:
        XCTAssertEqual(ShortestArc.delta(from: -180, to: 180), 0, accuracy: accuracy,
                       "-180 and +180 are the same needle position, so this is a no-op, not a spin")
    }

    // MARK: - a whole turn

    func testAFullTurnWalkIsMonotonicWithNoJump() {
        // 0 -> 360 in 1° steps: the rendered value must increase by 1 every step and never jump.
        var continuous = 0.0
        var previous = 0.0
        var maxStep = 0.0
        for raw in stride(from: 1.0, through: 360.0, by: 1.0) {
            let next = ShortestArc.advance(continuous, toward: raw.truncatingRemainder(dividingBy: 360))
            let step = next - previous
            XCTAssertEqual(step, 1, accuracy: 1e-9, "step \(raw) of a full clockwise turn")
            maxStep = max(maxStep, abs(step))
            XCTAssertLessThanOrEqual(maxStep, 1 + 1e-9, "no step may exceed 1° in a 1° walk")
            previous = next
            continuous = next
        }
        // One full clockwise turn from 0 lands on exactly 360, not on 0 (which would be a spin backwards).
        XCTAssertEqual(continuous, 360, accuracy: 1e-9)
        XCTAssertEqual(ShortestArc.normalize180(continuous), 0, accuracy: 1e-9, "and it is the same position")
    }

    func testAnAnticlockwiseWalkIsMonotonicTheOtherWay() {
        var continuous = 0.0
        for raw in stride(from: -1.0, through: -360.0, by: -1.0) {
            let next = ShortestArc.advance(continuous, toward: raw.truncatingRemainder(dividingBy: 360))
            XCTAssertEqual(next - continuous, -1, accuracy: 1e-9)
            continuous = next
        }
        XCTAssertEqual(continuous, -360, accuracy: 1e-9)
    }

    // MARK: - repeated wraps do not accumulate error

    func testConsecutiveWrapsDoNotAccumulate() {
        // Ten laps across north, both directions, always 2° at a time. The continuous value must stay exactly
        // on the raw angle (a whole number of turns away) after every single step, forever.
        // Crossing north once moves +2 and lands on 361. Re-feeding the same 1° target must move ZERO: 361 and 1
        // are the same angle, so there is nothing left to travel and nothing to accumulate.
        var continuous = ShortestArc.advance(359, toward: 1)
        XCTAssertEqual(continuous, 361, accuracy: 1e-9)
        for lap in 0..<10 {
            let next = ShortestArc.advance(continuous, toward: 1)
            XCTAssertEqual(next, 361, accuracy: 1e-9, "lap \(lap): a repeated target is a zero move, not a turn")
            continuous = next
        }
        // And a real 1° walk across north, ten times, stays exactly on the raw angle after every step. The walk
        // starts at 359 and its first step lands on 1 (raw), i.e. continuous 361.
        var walked2 = ShortestArc.advance(359, toward: 1)
        var expected = 361.0
        for step in 0..<3600 {
            let raw = Double((2 + step) % 360)
            walked2 = ShortestArc.advance(walked2, toward: raw)
            expected += 1
            XCTAssertEqual(ShortestArc.residual(walked2, target: raw), 0, accuracy: 1e-9, "step \(step)")
            XCTAssertEqual(walked2, expected, accuracy: 1e-9, "step \(step) must be exactly +1° from the last")
        }
        // Every value on the way is a real angle: the residual is always ≤ half a turn.
        var walked = 0.0
        for i in 0..<1000 {
            walked = ShortestArc.advance(walked, toward: Double(i % 360))
            XCTAssertLessThanOrEqual(abs(ShortestArc.residual(walked, target: Double(i % 360))), 180 + 1e-9)
        }
    }

    // MARK: - the arrow/wedge bearing straddling 0

    func testArrowBearingStraddlingNorthMovesTheShortArc() {
        // The compass arrow angle is a relative bearing in [0, 360): target bearing 350°, device heading 10°.
        // The needle must move 340° -> 350° the short way when the heading drifts across north.
        // `FindCompass.liveArrowDeg` gives the renderer a relative bearing in [0, 360) — the app's
        // `normalizeDegrees(target - heading)`. Target bearing 350°, heading 1° then 359°: the needle target goes
        // 349 -> 351, so the screen must move +2, and the naive `351 - 349` is the only reason it can.
        let before = (350.0 - 1.0).truncatingRemainder(dividingBy: 360)    // 349
        let after = (350.0 - 359.0).truncatingRemainder(dividingBy: 360) + 360  // 351
        XCTAssertEqual(before, 349, accuracy: accuracy)
        XCTAssertEqual(after, 351, accuracy: accuracy)
        let rendered = ShortestArc.advance(before, toward: after)
        XCTAssertEqual(rendered - before, 2, accuracy: accuracy,
                       "1° of heading change across north is 2° of needle, never 358°")

        // The wrap in the other direction, with the same target: heading 359° then 1°.
        let backAgain = ShortestArc.advance(after, toward: before)
        XCTAssertEqual(backAgain - after, -2, accuracy: accuracy)
    }

    // MARK: - degenerate inputs

    func testNonFiniteInputsHoldTheNeedleInsteadOfSendingItToNorth() {
        XCTAssertEqual(ShortestArc.normalize180(.nan), 0)
        XCTAssertEqual(ShortestArc.normalize180(.infinity), 0)
        XCTAssertEqual(ShortestArc.advance(123, toward: .nan), 123, "a dropped sample must not move the needle")
        XCTAssertEqual(ShortestArc.advance(123, toward: .infinity), 123)
        XCTAssertEqual(ShortestArc.advance(.nan, toward: 42), 42, "and a first tick with no previous value takes the target")
    }

    func testNegativeZeroIsFoldedSoVectorsStayStable() {
        // `-0.0` formats as "-0.0" and would make a rendered-value diff look dirty for no geometric reason.
        XCTAssertEqual(ShortestArc.normalize180(-360), 0)
        XCTAssertEqual(ShortestArc.normalize180(-0.0), 0)
        XCTAssertFalse(ShortestArc.normalize180(-360).sign == .minus)
    }

    func testFirstAngleJumpsInsteadOfAnimatingFromZero() {
        XCTAssertEqual(ShortestArc.advance(from: nil, toward: 213), 213, accuracy: accuracy)
        XCTAssertEqual(ShortestArc.advance(from: nil, toward: 213), 213, accuracy: accuracy)
    }
}
