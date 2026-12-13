import Foundation
import XCTest
@testable import LinkUp

/// UWB-GUIDED-TURN (defect 2 + defect 3): the turn is OBSERVED from the own-heading stream, and the copy is driven
/// by what was observed. Pure: headings, times and travel in, phase and words out — no device, no sensors, no clock.
///
/// Every expectation below is an exact number or an exact string, because both are the contract: the thresholds are
/// justified in `TurnGuidance`'s comments (1.68 m floor, 15°/s, 60° cliff) and the copy IS the feature.
final class TurnGuidanceTests: XCTestCase {
    /// One walk: `headingDeg` at `t` ms with `travelM` metres of PDR travel behind it.
    private func sample(_ g: inout TurnGuidance, heading: Double, t: Int64, travel: Double) -> TurnGuidance.Phase {
        g.note(headingDeg: heading, atMs: t, travelM: travel)
    }

    /// A 60 °/s turn in place: samples every 500 ms, 30° apart, standing at `travel` metres.
    private func turn(_ g: inout TurnGuidance, from startDeg: Double, by totalDeg: Double, at startMs: Int64,
                      travel: Double, stepDeg: Double = 30) -> Int64 {
        var heading = startDeg
        var t = startMs
        sample(&g, heading: heading, t: t, travel: travel)
        let step = totalDeg.sign == .minus ? -stepDeg : stepDeg
        var done = 0.0
        while abs(done) < abs(totalDeg) - 1e-9 {
            heading += step
            done += step
            t += 500
            sample(&g, heading: heading, t: t, travel: travel)
        }
        return t
    }

    // MARK: - The three states

    func testStartsWalkingBelowTheTravelFloor() {
        var g = TurnGuidance()
        XCTAssertEqual(g.phase, .walking, "a fresh walk has not reached the floor")
        XCTAssertEqual(sample(&g, heading: 0, t: 0, travel: 0), .walking)
        XCTAssertEqual(sample(&g, heading: 0, t: 500, travel: 1.0), .walking)
        XCTAssertEqual(sample(&g, heading: 0, t: 1_000, travel: 1.67), .walking,
                       "1.67 m is still under the 1.68 m floor")
        XCTAssertEqual(TurnGuidance.walkFloorM, 1.68)
    }

    func testStillStandingUnderTheFloorIsStillWalking() {
        // The floor beats SETTLED on purpose: under 1.68 m no bearing can be obtained, so a walker who stopped at
        // 1.2 m must still be asked to walk rather than congratulated for holding still.
        var g = TurnGuidance()
        sample(&g, heading: 0, t: 0, travel: 1.2)
        XCTAssertEqual(g.tick(atMs: 5_000, travelM: 1.2), .walking)
        XCTAssertTrue(g.isStill(atMs: 5_000), "the phone really is still — the floor is what keeps this WALKING")
    }

    func testTurnIsObservedFromTheHeadingStreamAndAccumulates() {
        var g = TurnGuidance()
        let end = turn(&g, from: 0, by: 90, at: 0, travel: 2.0)
        XCTAssertEqual(g.phase, .turning)
        XCTAssertTrue(g.isTurnInProgress)
        XCTAssertEqual(g.turnDeg, 90, accuracy: 1e-9, "three 30° samples at 60 °/s")
        XCTAssertEqual(g.turnMagnitudeDeg, 90, accuracy: 1e-9)
        XCTAssertTrue(g.hasCompletedTurn)
        XCTAssertEqual(end, 1_500)
    }

    func testCounterClockwiseTurnAccumulatesNegative() {
        var g = TurnGuidance()
        _ = turn(&g, from: 90, by: -90, at: 0, travel: 2.0)
        XCTAssertEqual(g.turnDeg, -90, accuracy: 1e-9, "a left turn is negative")
        XCTAssertEqual(g.turnMagnitudeDeg, 90, accuracy: 1e-9)
        XCTAssertEqual(g.phase, .turning)
    }

    func testTurnThroughNorthAccumulatesTwenty() {
        // 350° → 10° is a 20° turn to the right, not a 340° one to the left.
        var g = TurnGuidance()
        sample(&g, heading: 350, t: 0, travel: 2.0)
        sample(&g, heading: 10, t: 250, travel: 2.0)   // 80 °/s
        XCTAssertEqual(g.turnDeg, 20, accuracy: 1e-9)
    }

    func testDeadBandIgnoresCompassJitter() {
        // ±1.5° of compass noise, ten samples: no rotation, and the phone settles because nothing moved.
        var g = TurnGuidance()
        var t: Int64 = 0
        for i in 0..<10 {
            sample(&g, heading: i.isMultiple(of: 2) ? 1.5 : 358.5, t: t, travel: 2.0)
            t += 500
        }
        XCTAssertEqual(g.turnDeg, 0, accuracy: 1e-9, "under the 2° dead band nothing accumulates")
        XCTAssertFalse(g.isTurnInProgress)
        XCTAssertEqual(g.phase, .settled, "2 m of travel, nothing moving for ≥ 1 s")
    }

    func testSlowDriftBelowTheRateFloorIsNotATurn() {
        // 4° per sample over 2 s = 2 °/s: above the dead band, under the 15 °/s floor. Not a turn.
        var g = TurnGuidance()
        var heading = 0.0
        var t: Int64 = 0
        for _ in 0..<5 {
            sample(&g, heading: heading, t: t, travel: 2.0)
            heading += 4
            t += 2_000
        }
        XCTAssertEqual(g.turnDeg, 0, accuracy: 1e-9)
        XCTAssertFalse(g.isTurnInProgress)
    }

    func testTurnEndsAndSettlesOnTheTick() {
        var g = TurnGuidance()
        let turnedEnd = turn(&g, from: 0, by: 90, at: 0, travel: 2.0)
        // Still mid-turn inside the idle window...
        XCTAssertEqual(g.tick(atMs: turnedEnd + 1_000, travelM: 2.0), .turning)
        // ...and SETTLED once the turn has gone idle for longer than `turnEndIdleMs` and nothing moves.
        XCTAssertEqual(g.tick(atMs: turnedEnd + TurnGuidance.turnEndIdleMs + 1, travelM: 2.0), .settled)
        XCTAssertEqual(g.turnDeg, 90, accuracy: 1e-9, "the accumulated total survives the end of the turn")
    }

    func testWalkingForwardPastTheFloorStaysWalking() {
        var g = TurnGuidance()
        sample(&g, heading: 0, t: 0, travel: 2.0)
        sample(&g, heading: 0, t: 500, travel: 2.6)
        XCTAssertEqual(sample(&g, heading: 0, t: 1_000, travel: 3.2), .walking,
                       "no turn yet, and the phone is moving")
    }

    func testOutOfOrderSampleIsDropped() {
        var g = TurnGuidance()
        sample(&g, heading: 0, t: 1_000, travel: 2.0)
        sample(&g, heading: 90, t: 1_000, travel: 2.0)   // same instant: dt = 0, must not divide
        XCTAssertEqual(g.turnDeg, 0, accuracy: 1e-9)
        sample(&g, heading: 90, t: 900, travel: 2.0)     // earlier instant: dropped
        XCTAssertEqual(g.turnDeg, 0, accuracy: 1e-9)
    }

    func testNewFindSessionRestartsTheTravelBaseline() {
        // A travel total that goes backwards is a new session, not negative movement.
        var g = TurnGuidance()
        sample(&g, heading: 0, t: 0, travel: 4.0)
        XCTAssertTrue(g.isStill(atMs: 2_000))
        sample(&g, heading: 0, t: 2_000, travel: 0.1)
        XCTAssertFalse(g.isStill(atMs: 2_000), "the restart itself is movement")
    }

    // MARK: - Guided copy (defect 3) — the exact words

    func testGuidedCopyIsExact() {
        XCTAssertEqual(GuidedTurnCopy.walk, "Walk a few steps while holding the phone up")
        XCTAssertEqual(GuidedTurnCopy.turn, "Turn left or right until the arrow appears")
        XCTAssertEqual(GuidedTurnCopy.keepTurning, "Keep turning a little more")
        XCTAssertEqual(GuidedTurnCopy.holdStill, "Hold still for a second")
    }

    func testTheOldUnobservableSentenceIsGone() {
        // "turn a corner (about 90°)" asked the user to judge an angle they cannot judge; nothing may say 90° again.
        for line in [GuidedTurnCopy.walk, GuidedTurnCopy.turn, GuidedTurnCopy.keepTurning, GuidedTurnCopy.holdStill] {
            XCTAssertFalse(line.contains("90"), "no line may name an angle: \(line)")
            XCTAssertFalse(line.lowercased().contains("corner"), "no line may name a corner: \(line)")
        }
    }

    func testWalkLineCarriesTheProgressHintTowardTwoMetres() {
        XCTAssertEqual(GuidedTurnCopy.progress(travelM: 0), "0.0 m of 2 m")
        XCTAssertEqual(GuidedTurnCopy.progress(travelM: 1.2), "1.2 m of 2 m")
        XCTAssertEqual(GuidedTurnCopy.progress(travelM: 7), "2.0 m of 2 m", "clamped at the goal")
        XCTAssertEqual(GuidedTurnCopy.progress(travelM: -3), "0.0 m of 2 m")
        XCTAssertEqual(GuidedTurnCopy.walkingText(travelM: 1.2),
                       "Walk a few steps while holding the phone up · 1.2 m of 2 m")
    }

    func testCopyFollowsThePhase() {
        // WALKING under ~1 m: walk + progress.
        XCTAssertEqual(GuidedTurnCopy.text(phase: .walking, travelM: 0.4, turnDeg: 0, hasArrow: false),
                       GuidedTurnCopy.walkingText(travelM: 0.4))
        // WALKING at/after ~1 m: the turn is asked for, and the sentence says how, not how much.
        XCTAssertEqual(GuidedTurnCopy.text(phase: .walking, travelM: 1.0, turnDeg: 0, hasArrow: false),
                       GuidedTurnCopy.turn)
        XCTAssertEqual(GuidedTurnCopy.text(phase: .walking, travelM: 1.9, turnDeg: 0, hasArrow: false),
                       GuidedTurnCopy.turn)
        // SETTLED with no bearing.
        XCTAssertEqual(GuidedTurnCopy.text(phase: .settled, travelM: 2.2, turnDeg: 85, hasArrow: false),
                       GuidedTurnCopy.holdStill)
        // A bearing on screen: the prompt disappears.
        XCTAssertNil(GuidedTurnCopy.text(phase: .walking, travelM: 0.4, turnDeg: 0, hasArrow: true))
        XCTAssertNil(GuidedTurnCopy.text(phase: .settled, travelM: 2.2, turnDeg: 90, hasArrow: true))
    }

    func testUnderTurnAdvisoryAtTheMeasuredCliff() {
        // Under 60°: "Keep turning a little more" — 45° resolves only 65% at 2 m past the corner and 34% at 4 m.
        XCTAssertEqual(GuidedTurnCopy.text(phase: .turning, travelM: 2.0, turnDeg: 45, hasArrow: false),
                       GuidedTurnCopy.keepTurning)
        XCTAssertEqual(GuidedTurnCopy.text(phase: .turning, travelM: 2.0, turnDeg: 59.9, hasArrow: false),
                       GuidedTurnCopy.keepTurning)
        // 60° and beyond: enough — stop asking for more.
        XCTAssertEqual(GuidedTurnCopy.text(phase: .turning, travelM: 2.0, turnDeg: 60, hasArrow: false),
                       GuidedTurnCopy.turn)
        XCTAssertEqual(GuidedTurnCopy.text(phase: .turning, travelM: 2.0, turnDeg: -90, hasArrow: false),
                       GuidedTurnCopy.turn, "a left turn of 90° is as good as a right one")
        XCTAssertEqual(TurnGuidance.underTurnDeg, 60)
    }

    /// End to end through the state machine: the walk line while walking, the under-turn line at 45°, and no prompt
    /// with the arrow up. This is the field flow the old one-shot sentence could not express.
    func testGuidedFlowFromWalkToArrow() {
        var g = TurnGuidance()
        // 0.4 m of travel: WALKING with a progress hint.
        sample(&g, heading: 0, t: 0, travel: 0.4)
        XCTAssertEqual(GuidedTurnCopy.text(phase: g.phase, travelM: g.travelM, turnDeg: g.turnDeg, hasArrow: false),
                       "Walk a few steps while holding the phone up · 0.4 m of 2 m")
        // Two metres of walking straight: the turn is asked for.
        sample(&g, heading: 0, t: 1_000, travel: 1.2)
        sample(&g, heading: 0, t: 2_000, travel: 2.0)
        XCTAssertEqual(GuidedTurnCopy.text(phase: g.phase, travelM: g.travelM, turnDeg: g.turnDeg, hasArrow: false),
                       GuidedTurnCopy.turn)
        // A 45° turn: not enough, and the copy says so instead of leaving the user guessing.
        sample(&g, heading: 45, t: 2_500, travel: 2.0)
        XCTAssertEqual(g.phase, .turning)
        XCTAssertEqual(GuidedTurnCopy.text(phase: g.phase, travelM: g.travelM, turnDeg: g.turnDeg, hasArrow: false),
                       GuidedTurnCopy.keepTurning)
        // On to 90°, then stop: SETTLED asks for the second the window needs...
        sample(&g, heading: 90, t: 3_000, travel: 2.0)
        XCTAssertEqual(g.turnDeg, 90, accuracy: 1e-9)
        XCTAssertEqual(g.tick(atMs: 5_000, travelM: 2.0), .settled)
        XCTAssertEqual(GuidedTurnCopy.text(phase: g.phase, travelM: g.travelM, turnDeg: g.turnDeg, hasArrow: false),
                       GuidedTurnCopy.holdStill)
        // ...and the arrow replaces the prompt entirely.
        XCTAssertNil(GuidedTurnCopy.text(phase: g.phase, travelM: g.travelM, turnDeg: g.turnDeg, hasArrow: true))
    }

    func testPhaseRawValuesAreTheLoggedStateNames() {
        // The `prompt_state_changed` detail value names the state, so these three strings are the log contract.
        XCTAssertEqual(TurnGuidance.Phase.allCases.map(\.rawValue), ["walking", "turning", "settled"])
    }
}
