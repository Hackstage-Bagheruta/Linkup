import XCTest

@testable import LinkUp

/// FIND-X-BUTTON-HANG (task `aeb2124f`): what can be proved about "the X does nothing / the screen hangs" on a host
/// with no SwiftUI.
///
/// The defect is a UI defect, so the honest split is:
///
///  * The **numbers** are testable here, and they are the half that decides the outcome: a 28 pt target is not a
///    44 pt target, a tap 20 pt below the glyph centre misses one and lands on the other, the teardown delay is
///    longer than two frames, and the pin cooldown says how long it has left.
///  * The **order** of the close path is testable here as text: `AppState.stopFind()` must publish the state before
///    it defers the blocking teardown, must never call the teardown on the tap's own runloop turn, and must log a
///    retry instead of returning silently.
///  * What is **not** testable here: whether SwiftUI lays the 44 pt frame out, whether the cover actually dismisses
///    before the teardown blocks, and whether a finger lands where it aims. That is the Mac lane
///    (`docs/ops/FIND-CLOSE-BUTTON.md` §4: `FindCloseUITests`).
///
/// The source-reading tests take the repository root from `LINKUP_REPO_ROOT`, which
/// `tools/ios/find_close_tests.sh` exports. They are a grep with a failure message, which is what a layout defect
/// gets on a host that cannot run the layout.
final class FindCloseTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("find-close-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: - The hit target: 28 pt is what the X was, 44 pt is what it must be

    func testTheTitleGlyphIsSmallerThanTheMinimumTapTarget() {
        // `.font(.title)` in a Button label with no `.frame` — the X as shipped.
        let shipped = FindChromeMetrics.TapTarget.square(FindChromeMetrics.titleGlyph)
        XCTAssertEqual(shipped.width, 28)
        XCTAssertFalse(shipped.isCompliant, "a 28 pt glyph must not pass the 44 pt minimum")
        XCTAssertGreaterThan(FindChromeMetrics.minTapTarget, FindChromeMetrics.titleGlyph)
    }

    func testTheCaptionTextButtonIsEvenSmaller() {
        let shipped = FindChromeMetrics.TapTarget.square(FindChromeMetrics.captionGlyph)
        XCTAssertFalse(shipped.isCompliant, "'Turn again' / 'Cancel' at .caption were far below the minimum")
    }

    func testATapTwentyPointsBelowTheGlyphCentreMissesBeforeAndLandsAfter() {
        // A finger aiming at the X commonly lands 15-25 pt off centre (thumb, walking, one-handed). 20 pt is the
        // realistic case the human lead hit.
        let shipped = FindChromeMetrics.TapTarget.square(FindChromeMetrics.titleGlyph)
        let fixed = FindChromeMetrics.clamped(shipped)

        XCTAssertFalse(shipped.contains(x: 0, y: 20), "the 28 pt target cannot accept a tap 20 pt off centre")
        XCTAssertTrue(fixed.contains(x: 0, y: 20), "the clamped 44 pt target must accept the same tap")

        // …and the same tap at the centre lands on both, which is why the bug is intermittent rather than constant.
        XCTAssertTrue(shipped.contains(x: 0, y: 0))
        XCTAssertTrue(fixed.contains(x: 0, y: 0))
    }

    func testClampingRaisesToTheMinimumAndNeverShrinksACompliantTarget() {
        XCTAssertEqual(FindChromeMetrics.clamped(.square(28)), .square(44))
        XCTAssertEqual(FindChromeMetrics.clamped(.square(22)), .square(44))
        XCTAssertEqual(FindChromeMetrics.clamped(.square(60)), .square(60))
        XCTAssertEqual(FindChromeMetrics.clamped(FindChromeMetrics.TapTarget(width: 200, height: 12)),
                       FindChromeMetrics.TapTarget(width: 200, height: 44))
        XCTAssertTrue(FindChromeMetrics.clamped(.square(28)).isCompliant)
    }

    // MARK: - The deferred teardown: the delay must outlast the frame it is hiding behind

    func testTheTeardownDelayIsLongerThanTwoFrames() {
        // The fix relies on the dismissal being committed to the render server before the blocking teardown runs.
        // One frame is not enough (the commit for the tap's own turn may still be pending), so the constant must be
        // strictly greater than two frames and small enough that sensors are not left running.
        XCTAssertGreaterThan(FindCloseTiming.teardownDelaySeconds, 2 * FindCloseTiming.frameSeconds)
        XCTAssertLessThanOrEqual(FindCloseTiming.teardownDelaySeconds, 0.5)
    }

    // MARK: - The pin cooldown: a disabled button that says how long it is disabled for

    func testThePinCooldownCountsDownInsteadOfGoingQuiet() {
        let requested = Date(timeIntervalSince1970: 1_000)
        let label = "Request Location"

        // Just after the tap: disabled, with the full 10 s named.
        XCTAssertEqual(FindPinCooldown.remaining(lastRequestedAt: requested, now: requested), 10)
        XCTAssertFalse(FindPinCooldown.isEnabled(lastRequestedAt: requested, now: requested))
        XCTAssertEqual(FindPinCooldown.label(remaining: 10, readyLabel: label), "Location requested · 10s")

        // Halfway: the countdown moves, which is the whole point — the button is never silently dead.
        let mid = requested.addingTimeInterval(3)
        XCTAssertEqual(FindPinCooldown.remaining(lastRequestedAt: requested, now: mid), 7)
        XCTAssertEqual(FindPinCooldown.label(remaining: 7, readyLabel: label), "Location requested · 7s")
        XCTAssertFalse(FindPinCooldown.isEnabled(lastRequestedAt: requested, now: mid))

        // A partial second rounds UP, so the label never reads "0s" while the tap is still swallowed.
        XCTAssertEqual(FindPinCooldown.label(remaining: 0.2, readyLabel: label), "Location requested · 1s")

        // At and past the boundary it is live again, with the caller's own copy back.
        let expiry = requested.addingTimeInterval(FindPinCooldown.seconds)
        XCTAssertEqual(FindPinCooldown.remaining(lastRequestedAt: requested, now: expiry), 0)
        XCTAssertTrue(FindPinCooldown.isEnabled(lastRequestedAt: requested, now: expiry))
        XCTAssertEqual(FindPinCooldown.label(remaining: 0, readyLabel: label), label)

        // Never negative, and never fired a request before: ready.
        XCTAssertEqual(FindPinCooldown.remaining(lastRequestedAt: requested,
                                                 now: requested.addingTimeInterval(99)), 0)
        XCTAssertTrue(FindPinCooldown.isEnabled(lastRequestedAt: nil, now: requested))
        XCTAssertEqual(FindPinCooldown.label(remaining: FindPinCooldown.remaining(lastRequestedAt: nil,
                                                                                  now: requested),
                                             readyLabel: label), label)
    }

    // MARK: - The event: one field tap must answer "handler ran / state was / teardown undid it"

    private func logger() -> EventLogger {
        EventLogger(deviceId: Data(repeating: 0x22, count: 8), fileURL: fileURL)
    }

    private func records() -> [[String: Any]] {
        guard let data = try? Data(contentsOf: fileURL),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .split(separator: "\n")
            .compactMap { line in
                guard let lineData = line.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any]
            }
    }

    func testTheEventNameIsFindClose() {
        XCTAssertEqual(LogEventName.findClose.rawValue, "find_close")
    }

    func testEveryPhaseOfOneTapIsPinned() {
        // A renamed phase silently breaks the one grep a field run is read with, so the names are asserted, not
        // assumed.
        XCTAssertEqual(EventLogger.FindCloseLogEvent.tap, "close_tap")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.begin, "stop_begin")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.end, "stop_end")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.noop, "stop_noop")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.skipped, "stop_skipped")
        XCTAssertEqual(Set(EventLogger.FindCloseLogEvent.all).count, 5)
        XCTAssertEqual(EventLogger.FindCloseLogEvent.phaseKey, "phase")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.friendPresentKey, "friend_present")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.turnActiveKey, "turn_active")
        XCTAssertEqual(EventLogger.FindCloseLogEvent.elapsedKey, "elapsed_ms")
    }

    func testOneTapWritesTheFourLinesAndNothingElse() throws {
        let log = logger()
        // What the new `stopFind()` writes for a tap that closes an active turn.
        log.logFindClose(phase: EventLogger.FindCloseLogEvent.tap, friendPresent: true, turnActive: true)
        log.logFindClose(phase: EventLogger.FindCloseLogEvent.begin, friendPresent: false, turnActive: false)
        log.logFindClose(phase: EventLogger.FindCloseLogEvent.end, friendPresent: false, turnActive: false, elapsedMs: 37)
        log.flush()

        let rows = records()
        XCTAssertEqual(rows.count, 3)
        XCTAssertEqual(rows.map { $0["ev"] as? String }, ["find_close", "find_close", "find_close"])

        let tap = rows[0]
        let detail = try XCTUnwrap(tap["detail"] as? [String: Any])
        XCTAssertEqual(detail["phase"] as? String, "close_tap")
        XCTAssertEqual(detail["friend_present"] as? Bool, true,
                       "the tap must see Find still open — that is the proof the handler ran on a live session")
        XCTAssertEqual(detail["turn_active"] as? Bool, true)
        XCTAssertNil(detail["elapsed_ms"], "elapsed_ms belongs to stop_end, not to the tap")

        let end = rows[2]
        let endDetail = try XCTUnwrap(end["detail"] as? [String: Any])
        XCTAssertEqual(endDetail["phase"] as? String, "stop_end")
        XCTAssertEqual(endDetail["elapsed_ms"] as? Int, 37)

        // LOG-v1 framing: `v` is 1, and the identifiers this event does not carry stay explicit JSON null — `peer`
        // in particular, so nothing here can name the friend.
        for row in rows {
            XCTAssertEqual(row["v"] as? Int, 1)
            for key in ["peer", "msg_id", "src", "dst", "type"] {
                XCTAssertTrue(row[key] is NSNull, "\(key) must stay JSON null")
            }
            let recordDetail = try XCTUnwrap(row["detail"] as? [String: Any])
            XCTAssertTrue(Set(recordDetail.keys).isSubset(of: ["phase", "friend_present", "turn_active", "elapsed_ms"]),
                          "no other detail key may creep in")
        }
    }

    func testARetryDuringTeardownIsLoggedNotSwallowed() {
        let log = logger()
        log.logFindClose(phase: EventLogger.FindCloseLogEvent.tap, friendPresent: true, turnActive: false)
        log.logFindClose(phase: EventLogger.FindCloseLogEvent.noop, friendPresent: false, turnActive: false)
        log.flush()

        let rows = records()
        XCTAssertEqual(rows.count, 2)
        let retry = rows[1]["detail"] as? [String: Any]
        XCTAssertEqual(retry?["phase"] as? String, "stop_noop")
        XCTAssertEqual(retry?["friend_present"] as? Bool, false,
                       "a retry sees Find already closed — which is why the second tap looked dead before it was logged")
    }

    // MARK: - The close path's order, read from the product source

    private func repoRoot() throws -> URL {
        guard let root = ProcessInfo.processInfo.environment["LINKUP_REPO_ROOT"], !root.isEmpty else {
            throw XCTSkip("LINKUP_REPO_ROOT is not set; run tools/ios/find_close_tests.sh")
        }
        return URL(fileURLWithPath: root)
    }

    private func source(_ relativePath: String) throws -> String {
        let url = try repoRoot().appendingPathComponent(relativePath)
        return try String(contentsOf: url, encoding: .utf8)
    }

    /// The text of a brace-delimited block starting at `marker`, e.g. one function body. The marker must include
    /// the block's own opening brace, so the scan starts already one level deep; braces inside string literals are
    /// skipped, because a log line or a copy string may contain one.
    private func block(after marker: String, in source: String) throws -> String {
        let start = try XCTUnwrap(source.range(of: marker)?.upperBound, "marker not found: \(marker)")
        var depth = 1
        var inString = false
        var escaped = false
        var index = start
        while index < source.endIndex {
            let character = source[index]
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "{" {
                depth += 1
            } else if character == "}" {
                depth -= 1
                if depth == 0 {
                    return String(source[start..<source.index(after: index)])
                }
            }
            index = source.index(after: index)
        }
        XCTFail("unbalanced braces after \(marker)")
        return ""
    }

    private func appStateStopFind() throws -> String {
        try block(after: "func stopFind() {", in: try source("ios/LinkUp/AppState.swift"))
    }

    func testTheTapPublishesStateBeforeItDefersTheTeardown() throws {
        let body = try appStateStopFind()
        let publish = try XCTUnwrap(body.range(of: "publishFindClosed()")?.lowerBound,
                                    "stopFind must publish the state change synchronously")
        let deferred = try XCTUnwrap(body.range(of: "asyncAfter")?.lowerBound,
                                     "stopFind must defer the blocking teardown off the tap's runloop turn")
        let teardown = try XCTUnwrap(body.range(of: "teardownFindSensors(")?.lowerBound,
                                     "stopFind must still tear the sensors down")
        XCTAssertLessThan(publish, deferred, "the cover cannot dismiss if the state change waits for the deferral")
        XCTAssertLessThan(deferred, teardown, "the teardown must run inside the deferred block, after the commit")
    }

    func testTheBlockingTeardownIsNotOnTheTapTurn() throws {
        let body = try appStateStopFind()
        // This is the freeze: NI invalidation + CoreMotion stop were inline in the tap handler.
        XCTAssertFalse(body.contains("uwbCoordinator.stopFind("),
                       "the NI session must not be invalidated on the tap's runloop turn")
        XCTAssertFalse(body.contains("ownVelocitySource.stop()"),
                       "CoreMotion must not be stopped on the tap's runloop turn")

        let teardown = try block(after: "func teardownFindSensors(for id: Data) {",
                                 in: try source("ios/LinkUp/AppState.swift"))
        XCTAssertTrue(teardown.contains("uwbCoordinator.stopFind(for: id)"))
        XCTAssertTrue(teardown.contains("ownVelocitySource.stop()"))
        XCTAssertTrue(teardown.contains("headingMonitor.setFindMode(false)"))
    }

    func testTheStaleDeferredTeardownCannotKillANewerSession() throws {
        let body = try appStateStopFind()
        XCTAssertTrue(body.contains("findStopGeneration"),
                      "the deferred block must be guarded by the generation it was queued for")

        // And the path that starts a session does the teardown synchronously, so nothing stale can stop it later.
        let startFind = try block(after: "func startFind(_ friendId: Data) {",
                                   in: try source("ios/LinkUp/AppState.swift"))
        let publish = try XCTUnwrap(startFind.range(of: "publishFindClosed()")?.lowerBound)
        let teardown = try XCTUnwrap(startFind.range(of: "teardownFindSensors(for: previous)")?.lowerBound)
        let assign = try XCTUnwrap(startFind.range(of: "findFriendId = friendId")?.lowerBound)
        XCTAssertLessThan(publish, teardown)
        XCTAssertLessThan(teardown, assign, "the previous session must be gone before the new one starts")
    }

    func testTheTapHandlerAndTheRetryAreBothLogged() throws {
        let body = try appStateStopFind()
        XCTAssertTrue(body.contains("EventLogger.FindCloseLogEvent.tap"), "one field tap must say the handler ran")
        XCTAssertTrue(body.contains("EventLogger.FindCloseLogEvent.noop"), "a retry during teardown must not be silent")
        XCTAssertTrue(body.contains("EventLogger.FindCloseLogEvent.begin"))
        XCTAssertTrue(body.contains("EventLogger.FindCloseLogEvent.end"))
        XCTAssertTrue(body.contains("elapsedMs:"), "stop_end must carry how long the freeze lasted")
    }

    // MARK: - The chrome, read from the view source

    /// The text around a control's accessibility identifier — enough to see the modifiers applied to it.
    private func chromeWindow(identifier: String, in source: String, back: Int = 1_400) throws -> String {
        let marker = ".accessibilityIdentifier(\"\(identifier)\")"
        let end = try XCTUnwrap(source.range(of: marker)?.upperBound, "control not found: \(identifier)")
        let start = source.index(end, offsetBy: -min(back, source.distance(from: source.startIndex, to: end)))
        return String(source[start..<end])
    }

    func testTheCloseAndMinimizeButtonsDeclareTheMinimumTapTarget() throws {
        let view = try source("ios/LinkUp/Views/FindFriendView.swift")
        for identifier in ["find.close", "find.minimize"] {
            let window = try chromeWindow(identifier: identifier, in: view)
            XCTAssertTrue(window.contains("FindChromeMetrics.minTapTarget"),
                          "\(identifier) must size itself from the pinned minimum, not from the glyph")
            XCTAssertTrue(window.contains(".contentShape(Rectangle())"),
                          "\(identifier) must declare the whole frame tappable")
        }
    }

    func testTheTurnCancelButtonsAreNotCaptionSizedTargets() throws {
        let view = try source("ios/LinkUp/Views/FindFriendView.swift")
        for identifier in ["find.turn.again", "find.turn.cancel"] {
            let window = try chromeWindow(identifier: identifier, in: view)
            XCTAssertTrue(window.contains("minHeight: FindChromeMetrics.minTapTarget"),
                          "\(identifier) was a ~22 pt text button")
            XCTAssertTrue(window.contains(".contentShape(Rectangle())"))
        }
    }

    func testThePinButtonUsesTheCooldownInsteadOfASilentDisable() throws {
        let view = try source("ios/LinkUp/Views/FindFriendView.swift")
        let window = try chromeWindow(identifier: "find.requestLocation", in: view)
        XCTAssertTrue(window.contains("FindPinCooldown.isEnabled"),
                      "the disabled state must come from the same arithmetic as the label")
        XCTAssertTrue(window.contains("FindPinCooldown.label"),
                      "a disabled pin button must say how long it is disabled for")
        XCTAssertFalse(window.contains("now.timeIntervalSince($0) < 10"),
                       "the hard-coded 10 s silent window must be gone")
    }

    // MARK: - UWB-TOKEN-RACE review A (bus 10105, task b38e79f6, branch review/uwb-token-retry-A)
    //
    // The retry loop `RadarUWBCoordinator.startFind` runs inside `findUWBTask`, and its whole exit story is
    // "the task is cancelled, or the consent is withdrawn, or the state leaves .bluetooth". Backgrounding
    // breaks that story in both directions: `didEnterBackground` cancels `uwbStartTask` but NOT `findUWBTask`,
    // and `uwbCoordinator.handleAppBackground()` stops the session WITHOUT withdrawing Find's consent — so the
    // loop runs on in the background until its next attempt is refused by the gate with `ni_unavailable_state`
    // (the gate's `appActive` answer), which `shouldRetryFind` treats as terminal. `willEnterForeground` starts
    // the motion source for an open Find but never re-arms its UWB attempt. The two tests below pin the
    // contract "background must not leave the loop alive; foreground must re-arm an open Find" and are RED on
    // 0fab560.

    /// REVIEW A DEFECT A-2a (RED on 0fab560): the background handler must cancel the Find retry loop like it
    /// cancels the RADAR-2 toggle's loop. Two phones: A opens Find, B is slow to open theirs, A gets a phone
    /// call (app backgrounds) — A's loop wakes from its 1 s pause still inside the ~5-10 s background grace
    /// window, `shouldRetryFind` sees consent held + .bluetooth + peerTokenRefused, the attempt is refused by
    /// the gate with `ni_unavailable_state`, and the loop dies — while the Find sheet is still open. A returns
    /// to the app and Find never tries again until it is closed and reopened.
    func testBackgroundCancelsTheFindRetryLoop() throws {
        let appState = try source("ios/LinkUp/AppState.swift")
        let backgroundStart = try XCTUnwrap(
            appState.range(of: "for: UIApplication.didEnterBackgroundNotification)")?.upperBound,
            "the background handler must exist"
        )
        let backgroundEnd = try XCTUnwrap(
            appState.range(of: "Publishers.CombineLatest(", range: backgroundStart..<appState.endIndex)?.lowerBound,
            "the background handler must be followed by the CombineLatest publisher"
        )
        let backgroundHandler = String(appState[backgroundStart..<backgroundEnd])
        XCTAssertTrue(backgroundHandler.contains("findUWBTask?.cancel()"),
                      "backgrounding must cancel findUWBTask (the Find retry loop) exactly as it cancels "
                      + "uwbStartTask; leaving it alive lets the loop consume its attempts in the background "
                      + "and never resume on foreground")
    }

    /// REVIEW A DEFECT A-2b (RED on 0fab560): the foreground handler re-arms the motion source for an open
    /// Find (`if self?.findFriendId != nil { self?.ownVelocitySource.start() }`) but not the UWB attempt whose
    /// loop the backgrounding killed — whatever shape the re-arm takes, it must reference the Find task. Two
    /// phones: the same call as A-2a, and A returns to an open Find sheet that shows the last frozen distance
    /// forever. (Even with A-2a fixed by cancelling, this half is still needed: a cancelled loop is a dead loop.)
    func testForegroundRearmsTheFindUWBAttemptWhileFindIsOpen() throws {
        let appState = try source("ios/LinkUp/AppState.swift")
        let foregroundStart = try XCTUnwrap(
            appState.range(of: "for: UIApplication.willEnterForegroundNotification)")?.upperBound,
            "the foreground handler must exist"
        )
        let foregroundEnd = try XCTUnwrap(
            appState.range(of: "for: UIApplication.didEnterBackgroundNotification)",
                           range: foregroundStart..<appState.endIndex)?.lowerBound,
            "the foreground handler must be followed by the background handler"
        )
        let foregroundHandler = String(appState[foregroundStart..<foregroundEnd])
        XCTAssertTrue(foregroundHandler.contains("findFriendId"),
                      "the foreground handler already tests findFriendId for the motion source")
        XCTAssertTrue(foregroundHandler.contains("findUWBTask"),
                      "an open Find must get its UWB attempt loop back on foreground; today the sheet stays "
                      + "open, consent stays held, and nothing ever ranges again")
    }
}
