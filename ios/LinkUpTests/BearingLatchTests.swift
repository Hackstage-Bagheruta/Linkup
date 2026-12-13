import Foundation
import XCTest
@testable import LinkUp

/// UWB-GUIDED-TURN (defect 1): a bearing, once obtained for a peer, is HELD until one of four explicit rules says
/// the held direction no longer describes where the peer is. One test per rule, plus the persistence the rule set
/// exists for, plus the log-value contract.
final class BearingLatchTests: XCTestCase {
    private func candidate(_ bearing: Double, _ sigma: Double = 8) -> BearingLatch.Candidate {
        BearingLatch.Candidate(bearingDeg: bearing, sigmaDeg: sigma)
    }

    /// Obtain one bearing for peer "a" at 4.0 m with 2.0 m of travel behind the walker, at `atMs`.
    @discardableResult
    private func obtain(_ latch: inout BearingLatch, at atMs: Int64 = 1_000, bearing: Double = 45,
                        sigma: Double = 8, range: Double = 4.0, travel: Double = 2.0) -> BearingLatch.Invalidation? {
        latch.update(nowMs: atMs, peerKey: "a", rangeM: range, travelM: travel, solve: candidate(bearing, sigma))
    }

    // MARK: - The latch itself

    func testObtainsABearingAndHoldsItThroughLaterRefusals() {
        var latch = BearingLatch()
        XCTAssertNil(latch.held)
        XCTAssertNil(obtain(&latch))
        let held = latch.held
        XCTAssertEqual(held?.bearingDeg, 45)
        XCTAssertEqual(held?.sigmaDeg, 8)
        XCTAssertEqual(held?.peerKey, "a")
        XCTAssertEqual(held?.rangeM, 4.0)
        XCTAssertEqual(held?.travelM, 2.0)

        // The solver refuses in every later window (`solve: nil`) while ranges keep arriving: still held, no reason.
        for step in 1...6 {
            let t = 1_000 + Int64(step) * 300
            XCTAssertNil(latch.update(nowMs: t, peerKey: "a", rangeM: 4.02, travelM: 2.0, solve: nil))
            XCTAssertEqual(latch.held?.bearingDeg, 45, "refusals must never retract an arrow")
        }
        XCTAssertEqual(latch.held?.bearingDeg, 45)
    }

    func testHoldsThroughLaterWindowsAndIsNeverReplaced() {
        // A DIFFERENT usable bearing in a later window does not move the arrow: replacing it would jitter at the
        // window rate, which is the retraction-that-looks-like-a-bug with extra steps.
        var latch = BearingLatch()
        obtain(&latch, at: 1_000, bearing: 45)
        XCTAssertNil(latch.update(nowMs: 1_500, peerKey: "a", rangeM: 4.05, travelM: 2.1, solve: candidate(120, 3)))
        XCTAssertEqual(latch.held?.bearingDeg, 45)
        XCTAssertEqual(latch.held?.sigmaDeg, 8)
    }

    func testAHeldBearingStaysPutWhileTheWalkerHoldsStillAndRangesArrive() {
        // The whole point: turn, stop, and the arrow stays up. Ten seconds of standing still and ranging.
        var latch = BearingLatch()
        obtain(&latch)
        for step in 1...20 {
            XCTAssertNil(latch.update(nowMs: 1_000 + Int64(step) * 500, peerKey: "a", rangeM: 4.0,
                                      travelM: 2.0, solve: nil))
        }
        XCTAssertEqual(latch.held?.bearingDeg, 45)
    }

    // MARK: - RULE 1: the peer is not the same peer

    func testRule1PeerChangedDropsTheBearing() {
        var latch = BearingLatch()
        obtain(&latch)
        XCTAssertEqual(latch.update(nowMs: 1_200, peerKey: "b", rangeM: 4.0, travelM: 2.0, solve: nil),
                       .peerChanged)
        XCTAssertNil(latch.held, "a bearing belongs to one peer and is never carried across")
    }

    func testRule1DoesNotFireOnATickThatCarriesNoPeerIdentity() {
        // A timer tick passes `peerKey: nil`: it makes no identity claim, so it must not look like a peer change.
        var latch = BearingLatch()
        obtain(&latch)
        XCTAssertNil(latch.update(nowMs: 1_200, peerKey: nil, rangeM: nil, travelM: 2.0, solve: nil))
        XCTAssertEqual(latch.held?.bearingDeg, 45)
    }

    func testRule1AlsoAppliesToThePeerKeysOfTwoFindSessions() {
        var latch = BearingLatch()
        obtain(&latch, bearing: 10)
        XCTAssertEqual(latch.update(nowMs: 1_100, peerKey: "a2", rangeM: nil, travelM: 2.0, solve: candidate(200)),
                       .peerChanged)
        // The new peer's own bearing can be latched immediately afterwards, under the NEW key (a stale key would
        // make every later rule compare against the wrong peer).
        XCTAssertNil(latch.update(nowMs: 1_200, peerKey: "a2", rangeM: 3.0, travelM: 2.0, solve: candidate(200)))
        XCTAssertEqual(latch.held?.bearingDeg, 200)
        XCTAssertEqual(latch.held?.peerKey, "a2")
    }

    // MARK: - RULE 2: the peer's range jumped

    func testRule2DistanceJumpDropsTheBearing() {
        var latch = BearingLatch()
        obtain(&latch, range: 4.0)
        // 1.4 m of change is inside the 1.5 m budget (and inside the peer's own walking speed over a few samples).
        XCTAssertNil(latch.update(nowMs: 1_300, peerKey: "a", rangeM: 5.4, travelM: 2.0, solve: nil))
        XCTAssertNotNil(latch.held)
        // 1.6 m is not: the solve declared the peer stationary, and it is not.
        XCTAssertEqual(latch.update(nowMs: 1_400, peerKey: "a", rangeM: 5.6, travelM: 2.0, solve: nil),
                       .distanceJumped)
        XCTAssertNil(latch.held)
    }

    func testRule2IsMeasuredFromTheObtainedRangeNotFromTheLastSample() {
        // A slow drift never trips the rule (each step is small), which is exactly why it is measured from the
        // baseline: 0.3 m per sample for 6 samples is 1.6 m from where the bearing was obtained.
        var latch = BearingLatch()
        obtain(&latch, range: 4.0)
        var range = 4.0
        var trip: BearingLatch.Invalidation?
        for step in 1...6 {
            range += 0.3
            trip = latch.update(nowMs: 1_000 + Int64(step) * 100, peerKey: "a", rangeM: range, travelM: 2.0, solve: nil)
            if trip != nil { break }
        }
        XCTAssertEqual(trip, .distanceJumped)
        XCTAssertNil(latch.held)
    }

    func testRule2IsSkippedWhenNoRangeWasEverSeen() {
        var latch = BearingLatch()
        // A candidate with no range at all: obtainable, but there is nothing to compare a jump against.
        XCTAssertNil(latch.update(nowMs: 1_000, peerKey: "a", rangeM: nil, travelM: 2.0, solve: candidate(45)))
        XCTAssertNotNil(latch.held)
        XCTAssertNil(latch.held?.rangeM)
        XCTAssertNil(latch.update(nowMs: 1_200, peerKey: "a", rangeM: nil, travelM: 2.0, solve: nil))
        XCTAssertNotNil(latch.held)
    }

    // MARK: - RULE 3: the peer's ranges stopped arriving

    func testRule3TtlDropsTheBearingWhenSamplesStop() {
        var latch = BearingLatch()
        obtain(&latch, at: 1_000, range: 4.0)
        // 3.0 s after the last range: still inside the TTL (the rule is strictly greater).
        XCTAssertNil(latch.update(nowMs: 4_000, peerKey: nil, rangeM: nil, travelM: 2.0, solve: nil))
        XCTAssertNotNil(latch.held)
        // 3.001 s: the measurement stopped arriving, so the arrow goes.
        XCTAssertEqual(latch.update(nowMs: 4_001, peerKey: nil, rangeM: nil, travelM: 2.0, solve: nil),
                       .ttlExpired)
        XCTAssertNil(latch.held)
        XCTAssertEqual(BearingLatch.ttlMs, 3_000)
    }

    func testRule3TimerIsRefreshedByEveryArrivingRange() {
        var latch = BearingLatch()
        obtain(&latch, at: 1_000, range: 4.0)
        // A range every 2.5 s keeps the arrow alive indefinitely.
        var t: Int64 = 1_000
        for _ in 0..<8 {
            t += 2_500
            XCTAssertNil(latch.update(nowMs: t, peerKey: "a", rangeM: 4.0, travelM: 2.0, solve: nil))
        }
        XCTAssertNotNil(latch.held, "ranges are still arriving — the arrow is being measured, not remembered")
    }

    func testRule3TimesABearingObtainedBeforeAnyRange() {
        // No range ever seen: the TTL runs from the moment the bearing was obtained, so no held arrow is immortal.
        var latch = BearingLatch()
        latch.update(nowMs: 1_000, peerKey: "a", rangeM: nil, travelM: 2.0, solve: candidate(45))
        XCTAssertNil(latch.update(nowMs: 4_000, peerKey: nil, rangeM: nil, travelM: 2.0, solve: nil))
        XCTAssertEqual(latch.update(nowMs: 4_001, peerKey: nil, rangeM: nil, travelM: 2.0, solve: nil), .ttlExpired)
    }

    // MARK: - RULE 4: the walker moved

    func testRule4TravelDropsTheBearing() {
        var latch = BearingLatch()
        obtain(&latch, travel: 2.0)
        // UWB-DIRECTION-ACCURACY (task 194edba9): this test USED to assert that 3.0 m of travel at a 4 m standoff
        // was still inside the budget. That expectation was itself the defect: 3 m at 4 m is 36.9 deg of accumulated
        // bearing error held behind a single-digit wedge, and at the 2 m standoff the screen actually uses it is 56 deg.
        // The budget is `tan(25 deg) x standoff` now, so at 4 m it is 1.865 m and the boundary moved with it. The
        // old numbers are not relaxed anywhere else: the 25 deg contract is pinned end-to-end in
        // `BearingLatchStalenessTests`.
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 4.0), 1.8652, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.maxTravelM, 3.0, "the cap still applies to distant peers")
        // 1.86 m of travel at 4 m: still inside the budget (the rule is strictly greater).
        XCTAssertNil(latch.update(nowMs: 1_500, peerKey: "a", rangeM: 4.0, travelM: 3.86, solve: nil))
        XCTAssertNotNil(latch.held)
        // 1.87 m: the bearing from the old point is no longer the bearing.
        XCTAssertEqual(latch.update(nowMs: 1_600, peerKey: "a", rangeM: 4.0, travelM: 3.87, solve: nil), .travelled)
        XCTAssertNil(latch.held)
    }

    func testRule4BudgetGrowsWithStandoffAndIsCappedForDistantPeers() {
        // A bearing is a direction FROM A POINT: the error a hold accumulates is atan(travel / standoff), so the
        // budget has to know the standoff. 25 deg is the number the Find screen already refuses arrows beyond.
        XCTAssertEqual(BearingLatch.maxHoldErrorDeg, 25.0, "must stay equal to FindCompass.maxWedgeDeg")
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 2.0), 0.9326, accuracy: 0.001)
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: 8.0), 3.0, accuracy: 0.001, "capped for distant peers")
        XCTAssertEqual(BearingLatch.travelBudgetM(standoffM: nil), BearingLatch.maxTravelM,
                       "an unknown standoff keeps the historical cap; rule 3 bounds that case on time")
    }

    func testRule4FiresInEitherDirectionOfTravel() {
        // Travel that went backwards (a new Find session) is movement too: |Δ|, not Δ.
        var latch = BearingLatch()
        obtain(&latch, travel: 5.0)
        XCTAssertEqual(latch.update(nowMs: 1_500, peerKey: "a", rangeM: 4.0, travelM: 1.5, solve: nil), .travelled)
    }

    // MARK: - Rule order, reset and the log contract

    func testPeerChangeIsReportedBeforeTheOtherRules() {
        // One reason per call, and a peer change is the reason worth logging first.
        var latch = BearingLatch()
        obtain(&latch, range: 4.0, travel: 2.0)
        XCTAssertEqual(latch.update(nowMs: 9_000, peerKey: "b", rangeM: 40.0, travelM: 40.0, solve: nil),
                       .peerChanged)
    }

    func testExpiryAndDistanceCannotBothFireOnOneCall() {
        // RULE 2 and RULE 3 are mutually exclusive BY CONSTRUCTION: a range refreshes the TTL clock at the top of
        // the call, so the only call that can report `ttl_expired` is one that carried no range — and that call has
        // nothing to compare a distance jump against. The pair is unambiguous without an arbitrary tie-break.
        var latch = BearingLatch()
        obtain(&latch, at: 1_000, range: 4.0, travel: 2.0)
        // A range at t=9 s: the clock is refreshed, so the TTL is NOT expired and the jump is what fires.
        XCTAssertEqual(latch.update(nowMs: 9_000, peerKey: "a", rangeM: 9.0, travelM: 2.0, solve: nil),
                       .distanceJumped)
        obtain(&latch, at: 20_000, range: 4.0, travel: 2.0)
        // No range for 9 s: the TTL fires and the distance rule has nothing to read.
        XCTAssertEqual(latch.update(nowMs: 29_000, peerKey: "a", rangeM: nil, travelM: 2.0, solve: nil),
                       .ttlExpired)
    }

    func testDistanceIsReportedBeforeTravel() {
        // Distance and travel can both be broken on the same call: the peer's motion is the more specific reason.
        var latch = BearingLatch()
        obtain(&latch, at: 1_000, range: 4.0, travel: 2.0)
        XCTAssertEqual(latch.update(nowMs: 1_500, peerKey: "a", rangeM: 9.0, travelM: 9.0, solve: nil),
                       .distanceJumped)
    }

    func testRefusesAnUnusableCandidate() {
        var latch = BearingLatch()
        XCTAssertNil(latch.update(nowMs: 1_000, peerKey: "a", rangeM: 4.0, travelM: 2.0,
                                  solve: BearingLatch.Candidate(bearingDeg: .nan, sigmaDeg: 5)))
        XCTAssertNil(latch.held)
        XCTAssertNil(latch.update(nowMs: 1_100, peerKey: "a", rangeM: 4.0, travelM: 2.0,
                                  solve: BearingLatch.Candidate(bearingDeg: 40, sigmaDeg: .infinity)))
        XCTAssertNil(latch.held)
        XCTAssertNil(latch.update(nowMs: 1_200, peerKey: "a", rangeM: 4.0, travelM: 2.0,
                                  solve: BearingLatch.Candidate(bearingDeg: 40, sigmaDeg: -1)))
        XCTAssertNil(latch.held, "a negative sigma is not a measurement")
        // Nothing is latched without a peer key either: a bearing nobody owns cannot be checked by rule 1.
        XCTAssertNil(latch.update(nowMs: 1_300, peerKey: nil, rangeM: 4.0, travelM: 2.0, solve: candidate(40)))
        XCTAssertNil(latch.held)
    }

    func testResetForgetsEverything() {
        var latch = BearingLatch()
        obtain(&latch)
        latch.reset()
        XCTAssertNil(latch.held)
        XCTAssertNil(latch.lastSampleMs)
        XCTAssertNil(latch.lastRangeM)
        // ...and the next peer's bearing starts from a clean baseline.
        obtain(&latch, at: 5_000, bearing: 300, range: 2.0, travel: 0)
        XCTAssertEqual(latch.held?.bearingDeg, 300)
    }

    func testSigmaIsOfferedForTheHeldPeerOnly() {
        var latch = BearingLatch()
        obtain(&latch, sigma: 12)
        XCTAssertEqual(latch.sigmaDeg(for: "a"), 12)
        XCTAssertNil(latch.sigmaDeg(for: "b"), "the wedge is never drawn for a peer with no held bearing")
    }

    func testInvalidationRawValuesAreTheLoggedReasons() {
        // `arrow_invalidated.reason` carries these strings: they are the field run's vocabulary, so they are pinned.
        XCTAssertEqual(BearingLatch.Invalidation.allCases.map(\.rawValue),
                       ["peer_changed", "distance_jumped", "ttl_expired", "travelled"])
    }
}
