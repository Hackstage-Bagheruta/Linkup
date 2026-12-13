import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// RE-REVIEW of `fix/range-carrier-central-peer` @ `4bc09c6` (b476a32 + one commit closing my three blockers).
///
/// These pin the *closure* of each blocker against the API Alex actually shipped, so "closed" is a test result
/// and not a commit message. Nothing here re-asserts his 11 cases; each test names the blocker it belongs to.
final class CentralPeerBinderR2Tests: XCTestCase {
    private let central = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
    private let secondCentral = UUID(uuidString: "99999999-0000-1111-2222-333333333333")!
    private let friend = Data([0x16, 0xFD, 0x95, 0xCA, 0x24, 0x56, 0x20, 0xAF])
    private let t0 = Date(timeIntervalSince1970: 1_797_140_000)

    // MARK: - BLOCKER 1: only an authenticated writer binds

    /// The b476a32 hole, stated as an API fact: there is no way to bind from a raw `src_id` any more. The only
    /// binding entry point is `learnVerified`, and its single caller in the app is the LOC `.accepted` branch
    /// (`AppState.swift:1646`, verified by grep: `bindVerifiedWriter` has exactly one call site). This test pins
    /// the remaining guard the binder itself owns: a relayed frame (hop > 0) never binds, whatever the caller says.
    func testHopAboveZeroNeverBindsEvenWhenCallerClaimsVerification() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 1, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 2, srcId: friend, now: t0)
        XCTAssertNil(binder.userId(for: central), "a hop>0 frame carries someone else's src_id; never binds")
    }

    /// A non-friend identity cannot be expressed through the bind path either: the app resolves the LOC key from
    /// `pairedFriends` (`handleIncomingLoc`), and `LocationSharingEngine.handleIncomingLocFrame` returns
    /// `.drop(.unauthorizedPeer)` when that key is absent (`LocationSharingEngine.swift:180-184`), so `.accepted`
    /// — the only branch that binds — is unreachable for an unpaired src_id. Binder-side, the shape rule still
    /// holds: no all-zero / short src_id binds.
    func testUnpairedShapedIdsNeverBind() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: Data(repeating: 0, count: 8), now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: Data([1, 2, 3]), now: t0)
        XCTAssertNil(binder.userId(for: central))
    }

    /// The parked carrier of an *unverified* central is never handed to a friend: it can only be released by a
    /// binding for that same central, and the release carries the bound id (not a global "current peer").
    func testParkedCarrierIsOnlyReleasedByItsOwnCentralsBinding() {
        var binder = CentralPeerBinder()
        binder.park(carrier: Data([0x08, 0x0A]), centralId: secondCentral, now: t0)
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        XCTAssertEqual(binder.userId(for: secondCentral), nil, "another central's binding must not leak across")
        XCTAssertEqual(binder.parkedCentralCount, 1, "its carrier is still waiting, not delivered to a friend")
    }

    // MARK: - BLOCKER 2: global sweep + a window that matches the request

    /// The 201-central scenario: five waves of 200 handles must not accumulate. Each `park` sweeps *every*
    /// central by age, so only the current window survives.
    func testTwoHundredCentralsCannotPinMemoryAcrossWindows() {
        var binder = CentralPeerBinder()
        for round in 0..<5 {
            let at = t0.addingTimeInterval(TimeInterval(round) * (CentralPeerBinder.parkedMaxAgeSec + 1))
            for i in 0..<200 {
                let id = UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", i))!
                binder.park(carrier: Data([0x08, UInt8(i % 256)]), centralId: id, now: at)
            }
            XCTAssertLessThanOrEqual(
                binder.parkedCentralCount, 200,
                "round \(round): earlier windows must be reclaimed, not retained"
            )
        }
        XCTAssertEqual(binder.parkedCentralCount, 200, "exactly the live window is held")
    }

    /// A single vanished central is reclaimed by *someone else's* park, not only its own.
    func testVanishedCentralIsSweptByAnotherCentralsPark() {
        var binder = CentralPeerBinder()
        binder.park(carrier: Data([0x08, 0x01]), centralId: secondCentral, now: t0)
        XCTAssertEqual(binder.parkedCentralCount, 1)
        binder.park(carrier: Data([0x08, 0x02]), centralId: central, now: t0.addingTimeInterval(CentralPeerBinder.parkedMaxAgeSec + 1))
        XCTAssertEqual(binder.parkedCentralCount, 1, "the vanished central was swept by an unrelated park")
    }

    /// The window is the asker's window: no carrier can outlive the request it answers.
    func testParkedWindowIsTheExchangeResponseWindow() {
        XCTAssertEqual(CentralPeerBinder.parkedMaxAgeSec, 8, "must equal UWBRangeTokenExchange.responseWindowSec")
        var binder = CentralPeerBinder()
        binder.park(carrier: Data([0x08, 0x01]), centralId: central, now: t0)
        let justInside = t0.addingTimeInterval(7.9)
        XCTAssertEqual(
            binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: justInside),
            [Data([0x08, 0x01])],
            "inside the response window a parked carrier is still useful"
        )
        var stale = CentralPeerBinder()
        stale.park(carrier: Data([0x08, 0x01]), centralId: central, now: t0)
        XCTAssertEqual(
            stale.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0.addingTimeInterval(8.1)),
            [],
            "past the response window it can only be judged stale, so it is not delivered"
        )
    }

    // MARK: - BLOCKER 3: a removed friend stops being named

    func testForgetDropsEveryBindingThatNamesTheRemovedFriend() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: secondCentral, hopCount: 0, srcId: friend, now: t0)
        binder.forget(userId: friend)
        XCTAssertNil(binder.userId(for: central), "no central may keep naming a removed friend")
        XCTAssertNil(binder.userId(for: secondCentral), "…including a second handle for the same phone")
    }

    func testForgetLeavesOtherFriendsAlone() {
        let otherFriend = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        _ = binder.learnVerified(centralId: secondCentral, hopCount: 0, srcId: otherFriend, now: t0)
        binder.forget(userId: friend)
        XCTAssertEqual(binder.userId(for: secondCentral), otherFriend, "an unrelated friendship is untouched")
    }

    /// After removal the app cannot re-bind the removed friend by itself: the LOC key lookup goes through
    /// `pairedFriends` (`handleIncomingLoc`), which no longer contains them, so `handleIncomingLocFrame` drops
    /// `.unauthorizedPeer` and `bindVerifiedWriter` is never called. Pinned here as the binder's own guarantee:
    /// a forgotten id is only restored by an explicit `learnVerified`.
    func testForgottenFriendIsNotSilentlyRestored() {
        var binder = CentralPeerBinder()
        _ = binder.learnVerified(centralId: central, hopCount: 0, srcId: friend, now: t0)
        binder.forget(userId: friend)
        binder.park(carrier: Data([0x08, 0x01]), centralId: central, now: t0)
        XCTAssertEqual(binder.userId(for: central), nil, "parking a carrier does not re-bind anything")
        XCTAssertEqual(binder.parkedCentralCount, 1)
    }
}
