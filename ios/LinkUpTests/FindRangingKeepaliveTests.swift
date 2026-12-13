import Foundation
import XCTest
@testable import LinkUp

/// FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6) — the decision half.
///
/// The field trace (09:03–09:06, build deab131) is a Find session that was OPEN — `prompt_state_changed` can only be
/// written with `findFriendId != nil` (`AppState.logFindTurn`, `AppState.swift:4628`) — with **zero** `find_gate`
/// records and zero ranging in the window, while the other phone retried its token request every ~9 s into a phone
/// that had no `NISession` and therefore no token to answer with.
///
/// The pure rule below is what closes that hole: every Find surface (the 1 s tick, the Compass dial's tap, the Find
/// screen's `onAppear`) asks "may I attempt the start now?", and the answer is `false` for everything except "the
/// session has no NI session behind it, and the last attempt is older than the retry window". Each allowed attempt
/// re-enters the same consent + gate path as `RadarView.openFind`, so it writes a `find_gate` record — the evidence
/// the trace was missing.
///
/// The call half is `RadarUWBCoordinatorFindSurfaceTests`, which drives the REAL coordinator with a mock NI adapter
/// and counts the gate records. Cheap to run with no Xcode: `tools/ios/compass_tab_startfind_tests.sh`.
final class FindRangingKeepaliveTests: XCTestCase {
    private let friend = Data([1, 2, 3])

    // MARK: The four surfaces that ask

    /// The 1 s tick runs while Find is open whether the Find screen is showing, minimised behind the Compass dial,
    /// or the tab is in the background (`radar6CountTick`'s guard is `isRadarVisible || findFriendId != nil`).
    func testTheTickSurfaceAsksWhileFindIsOpenAndThereIsNoSession() {
        XCTAssertTrue(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                         lastAttemptAt: nil, now: 100))
        // ...and keeps asking at the rate bound, never faster.
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: 100, now: 101))
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: 100, now: 104.9))
        XCTAssertTrue(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: 100, now: 105),
                      "one attempt per retryIntervalSec, at the boundary")
    }

    /// The Compass dial's tap and the Find screen's `onAppear` go through the SAME rule, so a user who returns to
    /// the surface cannot outpace it either — but a surface that has never attempted (a session opened before this
    /// fix shipped, or a first ask after the app resumed) gets its attempt immediately.
    func testTheTapSurfacesUseTheSameRule() {
        XCTAssertTrue(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                         lastAttemptAt: nil, now: 0))
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: 0, now: 1))
    }

    /// Find closed: no surface asks, and leaving a Find surface still means `stopFind()` (unchanged — the Find
    /// screen's X, `RadarView`'s cover binding and `handleFriendUnpaired` all call it).
    func testNoSurfaceAsksWhenFindIsClosedOrTheFriendIsNotPaired() {
        for session in FindRangingKeepalive.Session.allCases {
            XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: false, paired: true, session: session,
                                                             lastAttemptAt: nil, now: 0),
                           "find closed, session \(session)")
            XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: false, session: session,
                                                             lastAttemptAt: nil, now: 0),
                           "friend not paired, session \(session)")
        }
    }

    /// A session that exists is never re-attempted: `negotiating` (token exchange in flight), `waiting` (a session
    /// with no fresh observation yet) and `precision` (ranging) all answer "no".
    func testALiveSessionIsNeverReAttempted() {
        for session in [FindRangingKeepalive.Session.negotiating, .waiting, .precision] {
            XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: session,
                                                              lastAttemptAt: nil, now: 0),
                           "session \(session) must not be re-attempted")
        }
    }

    /// A peer DENIAL is never retried automatically. The peer said no; asking again every 5 s is not honesty, it is
    /// nagging. A fresh Find (a user action, `startFind`) may ask again.
    func testAPeerDenialIsNotRetriedAutomatically() {
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .denied,
                                                          lastAttemptAt: nil, now: 0))
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .denied,
                                                          lastAttemptAt: 0, now: 1_000))
    }

    /// A non-finite clock is not a free attempt, and a non-finite last-attempt stamp is treated as "never
    /// attempted" — the same convention as `UWBFindDistance.isStale` ("an unknown age is not evidence of an old
    /// sample").
    func testTheClockRules() {
        XCTAssertFalse(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: nil, now: .nan))
        XCTAssertTrue(FindRangingKeepalive.shouldAttempt(findOpen: true, paired: true, session: .none,
                                                          lastAttemptAt: .nan, now: 10))
    }

    /// The retry window is the constant the docs and the tests name, and it is shorter than the opener's own token
    /// retry cycle (~9 s: `responseWindowSec` 8 s + a beat), so a retry lands inside one of the opener's windows.
    func testTheRetryWindowIsShorterThanTheOpenersTokenCycle() {
        XCTAssertEqual(FindRangingKeepalive.retryIntervalSec, 5)
        XCTAssertLessThan(FindRangingKeepalive.retryIntervalSec, 9)
    }
}
