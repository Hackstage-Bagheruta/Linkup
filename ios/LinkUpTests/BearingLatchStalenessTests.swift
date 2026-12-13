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

    // MARK: - The rule that measures the quantity a moving peer changes

    /// A peer who side-steps across the line of sight changes the BEARING and barely changes the RANGE. This is
    /// the case the old invalidation set could not see at all.
    func testPeerMotionAtConstantRangeIsDetected() {
        // INVERTED (task 194edba9 follow-up). This test used to pin the opposite: the shipped latch held this
        // arrow for 6.8 s while the true bearing drifted 48.2 deg, because rule 2 needed a BARE 1.5 m of range
        // change and a tangential side-step only produces sqrt(2*rho*s + s^2) of it. Measured now: caught at
        // 3.0 s with 26.6 deg of drift, by the range rule once it is net of the walker's own travel.
        var latch = BearingLatch()
        latch.update(nowMs: 0, peerKey: "peer", rangeM: 3.0, travelM: 0,
                     solve: BearingLatch.Candidate(bearingDeg: 0, sigmaDeg: 2.0))
        // The peer walks 0.5 m/s tangentially; the walker stands still; ranges arrive every 100 ms.
        var trip: BearingLatch.Invalidation?
        var t = 0.0
        while t < 5.0 {
            t += 0.1
            let peerEast = 0.5 * t
            let range = (9.0 + peerEast * peerEast).squareRoot()
            let truth = atan2(peerEast, 3.0) * 180 / Double.pi
            trip = latch.update(nowMs: Int64((t * 1000).rounded()), peerKey: "peer", rangeM: range,
                                travelM: 0, solve: nil)
            if trip != nil {
                XCTAssertLessThan(abs(truth), 30.0, "the drop must arrive before the arrow is 30 deg wrong")
                break
            }
        }
        XCTAssertNotNil(trip, "a peer walking across the line of sight must not keep a stale arrow")
        XCTAssertNil(latch.held)
    }

    /// Walking straight AT a stationary peer moves the range at walking speed and the bearing not at all.
    func testRadialApproachDoesNotInvalidate() {
        // The false invalidation this follow-up exists to remove: measured on the shipped latch, walking 1.4 m/s
        // toward a peer 6 m away dropped a bearing that was 0.0 deg wrong after 1.07 s, because the range closed
        // 1.5 m and rule 2 could not tell whose motion that was.
        var latch = BearingLatch()
        latch.update(nowMs: 0, peerKey: "peer", rangeM: 6.0, travelM: 0,
                     solve: BearingLatch.Candidate(bearingDeg: 0, sigmaDeg: 2.0))
        var t = 0.0
        var travel = 0.0
        var range = 6.0
        while t < 1.5 {
            t += 0.1
            travel += 0.14
            range -= 0.14
            XCTAssertNil(
                latch.update(nowMs: Int64((t * 1000).rounded()), peerKey: "peer", rangeM: range,
                             travelM: travel, solve: BearingLatch.Candidate(bearingDeg: 0, sigmaDeg: 2.0)),
                "closing the range by MY walking is not evidence the peer moved"
            )
        }
        XCTAssertNotNil(latch.held, "the arrow was correct the whole way; it must still be up")
    }

    /// A newer solve that disagrees is the direct measurement of the same quantity.
    func testANewerSolveThatDisagreesInvalidatesAndOneThatAgreesDoesNot() {
        var latch = BearingLatch()
        latch.update(nowMs: 0, peerKey: "peer", rangeM: 5.0, travelM: 0,
                     solve: BearingLatch.Candidate(bearingDeg: 100, sigmaDeg: 2.0))
        // Inside both sigmas plus the deadband: a noisy re-solve of the same window must not move the arrow.
        XCTAssertNil(latch.update(nowMs: 100, peerKey: "peer", rangeM: 5.0, travelM: 0.05,
                                  solve: BearingLatch.Candidate(bearingDeg: 106, sigmaDeg: 2.0)))
        XCTAssertEqual(latch.held?.bearingDeg, 100)
        // Past it: the solver is telling us the peer is elsewhere.
        XCTAssertEqual(latch.update(nowMs: 200, peerKey: "peer", rangeM: 5.0, travelM: 0.1,
                                    solve: BearingLatch.Candidate(bearingDeg: 140, sigmaDeg: 2.0)),
                       .bearingChanged)
        XCTAssertNil(latch.held)
    }

    func testTheAngularDeadbandIsBothSigmasPlusTheMargin() {
        XCTAssertEqual(BearingLatch.angularMarginDeg, 5.0, accuracy: 1e-9)
        // 2 deg + 2 deg + 5 deg = 9 deg of allowed disagreement; 9.5 must not be.
        var a = BearingLatch()
        a.update(nowMs: 0, peerKey: "p", rangeM: 5, travelM: 0, solve: .init(bearingDeg: 0, sigmaDeg: 2))
        XCTAssertNil(a.update(nowMs: 100, peerKey: "p", rangeM: 5, travelM: 0, solve: .init(bearingDeg: 9, sigmaDeg: 2)))
        var b = BearingLatch()
        b.update(nowMs: 0, peerKey: "p", rangeM: 5, travelM: 0, solve: .init(bearingDeg: 0, sigmaDeg: 2))
        XCTAssertEqual(b.update(nowMs: 100, peerKey: "p", rangeM: 5, travelM: 0, solve: .init(bearingDeg: 9.5, sigmaDeg: 2)),
                       .bearingChanged)
    }
}
