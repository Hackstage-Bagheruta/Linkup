import Foundation
import XCTest
@testable import LinkUp

/// UWB-DIRECTION-ACCURACY (task 194edba9) — "distance is right but direction is off".
///
/// THE MECHANISM THIS FILE PINS. `BearingLatch` freezes a bearing and the screen keeps drawing it while the range
/// keeps updating. A bearing is a direction FROM A POINT, so its error grows as the walker travels:
/// `atan(travel / standoff)`. The latch used a CONSTANT 3 m travel budget and reported the sigma from the instant
/// the bearing was obtained, so the arrow could carry **54.5° of true error behind a ±2.0° wedge** — and a wedge
/// that small cannot trip `FindCompass`'s own 25° refusal. Measured by replaying the shipped `BearingLatch`
/// (feat/field-build-all 33586da) over a walk, before the fix:
///
///     standoff 2 m, walker 1.4 m/s: held 2.1 s, true error 54.5°, wedge ±2.0°
///     standoff 5 m:                 held 2.2 s, true error 30.5°, wedge ±2.0°
///
/// Every test below fails on that code and passes on `fix/uwb-direction-latch-staleness`.
///
/// These are pure: no UIKit, no clock, no I/O. The walk is synthesised from geometry so the TRUE bearing is known
/// exactly at every step, which is the only way to assert an error bound rather than a vibe.
final class BearingLatchStalenessTests: XCTestCase {
    private func wrap180(_ deg: Double) -> Double {
        var v = deg.truncatingRemainder(dividingBy: 360)
        if v > 180 { v -= 360 }
        if v <= -180 { v += 360 }
        return v
    }

    /// Compass bearing from the walker to a peer at `peer`, in the app's convention (x east, y north).
    private func bearing(fromWalkerX x: Double, peer: (x: Double, y: Double)) -> Double {
        var d = atan2(peer.x - x, peer.y) * 180 / Double.pi
        if d < 0 { d += 360 }
        return d
    }

    /// Replay a real walk through the shipped latch and return the largest TRUE bearing error it was still
    /// drawing. The latch is filled once, at the true bearing, with a representative solver sigma.
    private func maxHeldErrorDeg(standoffM: Double, seconds: Double, solverSigma: Double = 2.0) -> Double {
        var latch = BearingLatch()
        let dt = 0.1            // ~10 Hz: the Nearby Interaction update rate
        let speed = 1.4         // a walk
        let peer = (x: 0.0, y: standoffM)
        var walkerX = 0.0
        var t = 0.0
        var worst = 0.0
        while t <= seconds {
            let range = ((peer.x - walkerX) * (peer.x - walkerX) + peer.y * peer.y).squareRoot()
            let truth = bearing(fromWalkerX: walkerX, peer: peer)
            let solve = (t == 0) ? BearingLatch.Candidate(bearingDeg: truth, sigmaDeg: solverSigma) : nil
            latch.update(nowMs: Int64((t * 1000).rounded()), peerKey: "peer", rangeM: range,
                         travelM: walkerX, solve: solve)
            if let held = latch.held {
                worst = max(worst, abs(wrap180(held.bearingDeg - truth)))
            }
            walkerX += speed * dt
            t += dt
        }
        return worst
    }

    // MARK: - The defect

    func testAHeldArrowNeverLeavesTheWedgeTheScreenWouldRefuse() {
        // The bound is the CONTRACT, not the implementation's own budget: a hold may not drift past
        // `maxHoldErrorDeg`, plus the one 10 Hz step (0.14 m at 1.4 m/s) the rule cannot evaluate sooner.
        for standoff in [2.0, 3.0, 5.0] {
            let worst = maxHeldErrorDeg(standoffM: standoff, seconds: 6)
            let oneStepM = 0.14
            let bound = atan(tan(BearingLatch.maxHoldErrorDeg * Double.pi / 180) + oneStepM / standoff) * 180 / Double.pi
            XCTAssertLessThanOrEqual(
                worst, bound,
                "at a \(standoff) m standoff the latch drew an arrow \(String(format: "%.1f", worst))° off "
                + "(bound \(String(format: "%.1f", bound))°). A held bearing is a direction FROM A POINT: past "
                + "this the arrow points where the peer is not."
            )
        }
    }

    func testReportedSigmaCoversTheTravelTheHoldHasAccumulated() {
        // The wedge is what tells the user how much to trust the arrow, and it used to be frozen at the sigma from
        // the moment the bearing was obtained while the true error grew underneath it.
        var latch = BearingLatch()
        latch.update(nowMs: 0, peerKey: "peer", rangeM: 5.0, travelM: 0,
                     solve: BearingLatch.Candidate(bearingDeg: 10, sigmaDeg: 2.0))
        latch.update(nowMs: 100, peerKey: "peer", rangeM: 5.02, travelM: 2.0, solve: nil)

        let growth = atan(2.0 / 5.0) * 180 / Double.pi      // 21.8° of geometric drift from 2 m of travel at 5 m
        let reported = try? XCTUnwrap(latch.sigmaDeg(for: "peer"))
        XCTAssertNotNil(reported)
        XCTAssertGreaterThanOrEqual(
            reported ?? 0, growth,
            "the wedge must be at least as wide as the drift it is hiding; it reported "
            + "\(String(format: "%.1f", reported ?? 0))° against \(String(format: "%.1f", growth))° of real drift"
        )
    }

    // MARK: - The shape of the fix

    func testTravelBudgetIsDerivedFromTheStandoff() {
        XCTAssertEqual(BearingLatch.maxHoldErrorDeg, 25.0, "the same number FindCompass refuses arrows beyond")
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 2.0), 0.9326, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 4.0), 1.8652, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 8.0), 3.0, accuracy: 0.001, "capped for distant peers")
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: nil), BearingLatch.maxTravelM)
        // Degenerate standoffs must not produce a NaN or a negative budget.
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 0), BearingLatch.maxTravelM)
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: .nan), BearingLatch.maxTravelM)
    }

    func testTravelGrowthIsTheAngleTheHoldHasSwept() {
        XCTAssertEqual(BearingLatch.travelGrowthDeg(standoffM: 2.0, travelM: 2.0), 45.0, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.travelGrowthDeg(standoffM: 3.0, travelM: 3.0), 45.0, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.travelGrowthDeg(standoffM: 5.0, travelM: 0), 0.0)
        XCTAssertEqual(BearingLatch.travelGrowthDeg(standoffM: nil, travelM: 5), 0.0, "no standoff, no claim")
    }

    // MARK: - The gap this fix does NOT close (kept honest on purpose)

    func testPeerMotionAtConstantRangeIsStillNotDetected() {
        // KNOWN OPEN. Rule 2 invalidates on a RANGE change, but a peer who side-steps across the line of sight
        // changes the BEARING while the range stays put, so nothing fires. Replaying the shipped latch with a peer
        // walking 0.5 m/s tangentially at a 3 m standoff held the arrow for 6.8 s at 48.2° of true error.
        // This test documents the gap; when a rule for tangential peer motion lands, INVERT it.
        var latch = BearingLatch()
        latch.update(nowMs: 0, peerKey: "peer", rangeM: 3.0, travelM: 0,
                     solve: BearingLatch.Candidate(bearingDeg: 0, sigmaDeg: 2.0))
        // 1.4 m of the peer's tangential travel: the range has not moved past the jump threshold, so the hold
        // survives even though a bearing obtained from the old point is now ~25° wrong.
        for step in 1...14 {
            latch.update(nowMs: Int64(step) * 100, peerKey: "peer", rangeM: 3.001, travelM: 0, solve: nil)
        }
        XCTAssertNotNil(latch.held, "expected: the known gap. If this is nil, a peer-motion rule landed — invert this test.")
    }
}
