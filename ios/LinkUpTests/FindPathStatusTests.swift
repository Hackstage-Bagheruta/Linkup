#if DEBUG
import Foundation
import XCTest
@testable import LinkUp

/// UWB-GUIDED-TURN: the DEBUG Find-path line exists so that nobody can run a field test against the wrong screen
/// again. The run that produced this branch logged `uwb_sample` 667/691 with distances 2–373 cm — the radio was
/// ranging — while `find_sessions`, `find_uwb_used` and `velocity_sample` were all 0 on both phones, because the test
/// was run in the UWB spike sheet (Settings › Developer) instead of Find. Nothing on the screen said so.
///
/// These tests pin the verdict order, the counter line and the two things the line may never contain (coordinates,
/// a peer identifier).
final class FindPathStatusTests: XCTestCase {
    private func inputs(_ mutate: (inout FindPathStatus.Inputs) -> Void = { _ in }) -> FindPathStatus.Inputs {
        var i = FindPathStatus.Inputs(
            findSessions: 1,
            findUWBUsed: 1,
            velocitySamples: 42,
            motionSourceStarted: true,
            findOpen: true,
            rangeExchangeWired: true,
            rangeRequestsSent: 3,
            rangeRequestsAnswered: 3,
            rangeResponsesAccepted: 2,
            lastRefusal: nil,
            activePeerIsOpenFriend: true,
            turnPhase: TurnGuidance.Phase.turning.rawValue,
            turnDeg: 45,
            travelM: 2.1,
            arrowHeld: false,
            refusal: nil
        )
        mutate(&i)
        return i
    }

    func testTheSpikeSheetRunIsCalledOutAsNotInFind() {
        // The exact shape of the field run: the radio ranged, but Find was never opened.
        let spike = inputs {
            $0.findSessions = 0
            $0.findUWBUsed = 0
            $0.velocitySamples = 0
            $0.motionSourceStarted = false
            $0.findOpen = false
            $0.activePeerIsOpenFriend = false
        }
        XCTAssertEqual(FindPathStatus.verdict(spike), .notInFind)
        XCTAssertEqual(FindPathStatus.headline(spike),
                       "find_sessions = 0: Find has never been opened on this phone. Open it from the radar card — "
                       + "the UWB spike screen does not run this path.")
        XCTAssertTrue(FindPathStatus.line(spike).contains("find_sessions 0"))
        XCTAssertTrue(FindPathStatus.line(spike).contains("velocity_sample 0"))
        XCTAssertTrue(FindPathStatus.line(spike).contains("motion not started"))
    }

    func testFindClosedAfterASessionSaysSo() {
        let closed = inputs { $0.findOpen = false }
        XCTAssertEqual(FindPathStatus.verdict(closed), .notInFind)
        XCTAssertEqual(FindPathStatus.headline(closed),
                       "Find is closed right now (find_sessions = 1). Reopen it from the radar card.")
    }

    func testMotionSourceNotStartedIsItsOwnVerdict() {
        // `startFind` is what starts the motion source, so this state and "Find never opened" are different faults
        // and the line must not conflate them.
        let found = inputs { $0.motionSourceStarted = false; $0.findUWBUsed = 0; $0.velocitySamples = 0 }
        XCTAssertEqual(FindPathStatus.verdict(found), .motionOff)
        XCTAssertTrue(FindPathStatus.headline(found).contains("own-velocity source is NOT started"))
    }

    func testOpenFindWithNoUWB() {
        let waiting = inputs { $0.findUWBUsed = 0 }
        XCTAssertEqual(FindPathStatus.verdict(waiting), .noUWB)
        XCTAssertTrue(FindPathStatus.headline(waiting).contains("find_uwb_used = 0"))
    }

    func testLivePath() {
        XCTAssertEqual(FindPathStatus.verdict(inputs()), .ranging)
        XCTAssertEqual(FindPathStatus.headline(inputs()), "Find path live: UWB fixes are reaching the screen.")
    }

    func testTheLineCarriesEveryCounterTheBriefAsksFor() {
        let line = FindPathStatus.line(inputs())
        for expected in [
            "find_sessions 1",
            "find_uwb_used 1",
            "velocity_sample 42",
            "motion started",
            "exchange req 3/ans 3/ok 2",
            "peer open friend",
            "turn turning 45 deg",
            "travel 2.1 m",
            "arrow none",
        ] {
            XCTAssertTrue(line.contains(expected), "missing \"\(expected)\" in: \(line)")
        }
    }

    func testTheLineNamesTheExchangeAndItsLastRefusal() {
        XCTAssertTrue(FindPathStatus.line(inputs { $0.rangeExchangeWired = false }).contains("exchange off"))
        let refused = FindPathStatus.line(inputs { $0.lastRefusal = "noTransport" })
        XCTAssertTrue(refused.contains("exchange req 3/ans 3/ok 2 · last noTransport"), refused)
    }

    /// UWB-RANGE-STALE-TOKEN: "asked, nobody answered in time" now has its own numbers on the line, next to the gate
    /// refusal, so a walk that loses the mint-then-answer race reads `defer 2/stale 2 · last staleToken` instead of
    /// the old `last wrongPeer` that said the wrong thing.
    func testTheLineNamesDeferredAndStaleTokenWork() {
        let lost = FindPathStatus.line(inputs {
            $0.rangeRequestsDeferred = 2
            $0.rangeStaleRefusals = 2
            $0.lastRefusal = "staleToken"
        })
        XCTAssertTrue(lost.contains("exchange req 3/ans 3/ok 2/defer 2/stale 2 · last staleToken"), lost)
        // The two segments are additive: a clean run keeps the short form the exact-line test pins.
        XCTAssertTrue(FindPathStatus.line(inputs()).contains("exchange req 3/ans 3/ok 2"))
        XCTAssertFalse(FindPathStatus.line(inputs()).contains("defer"))
        XCTAssertFalse(FindPathStatus.line(inputs()).contains("stale"))
    }

    /// The refusal list, which is the one place both vocabularies meet, names the token stage with the exchange's own
    /// word — `staleToken` and `unknownPeer` are two different failures and must not collapse into one.
    func testTheTokenStageRefusalKeepsItsOwnWord() {
        for name in ["staleToken", "unknownPeer", "wrongPeer", "noLocalTokenYet"] {
            let listed = FindPathStatus.refusals(inputs { $0.lastRefusal = name })
            XCTAssertEqual(listed.first { $0.stage == .tokenRequest }?.name, name)
        }
        XCTAssertTrue(FindPathStatus.refusals(inputs { $0.lastRefusal = "staleToken" })
            .contains(FindPathStatus.Refusal(stage: .tokenRequest, name: "staleToken")))
    }

    func testTheLineNamesAPeerThatIsNotTheOpenFriend() {
        XCTAssertTrue(FindPathStatus.line(inputs { $0.activePeerIsOpenFriend = false })
            .contains("peer not the open friend"))
    }

    func testTheLineIsExactAndCarriesNoCoordinateOrPeerId() {
        // Pinned whole: the line is read off a phone screen in the field, so its shape is the contract. Note what is
        // NOT in it — no latitude/longitude, no hex user id, no token, no message id.
        // UWB-FIND-GATE-DIAG (task e97f4f81) appended two segments: `gate` (the Find start refusal, `ok` when the
        // session start was not refused) and `caps` (the capability answers that gate read; `unknown` when the
        // adapter cannot itemise them — the default here, and the honest answer for an adapter that cannot).
        XCTAssertEqual(FindPathStatus.line(inputs()),
                       "find_sessions 1 \u{00b7} find_uwb_used 1 \u{00b7} velocity_sample 42 \u{00b7} motion started "
                       + "\u{00b7} exchange req 3/ans 3/ok 2 \u{00b7} peer open friend \u{00b7} turn turning 45 deg "
                       + "\u{00b7} travel 2.1 m \u{00b7} pitch assumed 45 deg \u{00b7} arrow none "
                       + "\u{00b7} gate ok \u{00b7} caps unknown")
        let line = FindPathStatus.line(inputs())
        XCTAssertFalse(line.lowercased().contains("user_id"))
        XCTAssertFalse(line.contains("@"))
        XCTAssertFalse(line.lowercased().contains("lat"))
        XCTAssertFalse(line.lowercased().contains("lon"))
    }

    func testTheLineSaysWhyThereIsNoArrow() {
        // The solver's own reason, appended only while there is no arrow: this is the sentence that replaces "the
        // arrow did not appear" in the next field report.
        let refused = FindPathStatus.line(inputs { $0.refusal = "peer_stationary" })
        XCTAssertTrue(refused.hasSuffix(" · why peer_stationary"), refused)
        // With an arrow held the reason is moot and must not compete with it.
        XCTAssertFalse(FindPathStatus.line(inputs { $0.arrowHeld = true; $0.refusal = "peer_stationary" })
            .contains("why"))
        XCTAssertFalse(FindPathStatus.line(inputs { $0.refusal = "" }).contains("why"))
    }

    func testTravelTextIsClampedAndFinite() {
        XCTAssertEqual(FindPathStatus.travelText(0), "0.0 m")
        XCTAssertEqual(FindPathStatus.travelText(1.68), "1.7 m")
        XCTAssertEqual(FindPathStatus.travelText(-4), "0.0 m")
        XCTAssertEqual(FindPathStatus.travelText(.nan), "0.0 m")
        XCTAssertEqual(FindPathStatus.travelText(.infinity), "0.0 m", "not a distance, not a number to print")
        XCTAssertEqual(FindPathStatus.travelText(1_500), "999.0 m")
    }

    func testVerdictOrderIsFindThenMotionThenUWB() {
        // Cheapest-to-check first, and every earlier state masks the later ones: a tester is never told "no UWB"
        // when the real problem is that Find is not open.
        var i = inputs()
        i.findOpen = false
        i.motionSourceStarted = false
        i.findUWBUsed = 0
        XCTAssertEqual(FindPathStatus.verdict(i), .notInFind)
        i.findOpen = true
        XCTAssertEqual(FindPathStatus.verdict(i), .motionOff)
        i.motionSourceStarted = true
        XCTAssertEqual(FindPathStatus.verdict(i), .noUWB)
        i.findUWBUsed = 2
        XCTAssertEqual(FindPathStatus.verdict(i), .ranging)
        XCTAssertEqual(FindPathStatus.Verdict.allCases.map(\.rawValue),
                       ["not_in_find", "motion_off", "no_uwb", "ranging"])
    }
}
#endif
