import Foundation
import XCTest
@testable import LinkUp

/// UWB-FIND-GATE-DIAG (task e97f4f81): the Find start gate says WHICH condition refused.
///
/// # The defect these tests pin
///
/// `PrecisionRanging.start(friendID:)` used to open with one bare guard carrying five conditions and a silent
/// `return`:
///
/// ```swift
/// guard isEnabled || ignoringFlag, consentedFriends.contains(friendID), native.isAvailable, let exchange,
///       exchange.isAvailable, !Task.isCancelled else { return }
/// ```
///
/// Field run #2 (alex, build `feat/find-velocity-direction` `3b685f4`, Find open on both phones) recorded
/// `find_sessions > 0`, `velocity_sample > 0` with the motion permission granted, `find_uwb_used = 0` on both phones
/// and **zero** `RANGE 0x08` frames — and not one word on either screen said which of the five conditions had said
/// no. Any one of them looks exactly like "UWB does nothing".
///
/// So each refusal below is produced by its own condition, end to end through `start(friendID:)` on the real
/// `PrecisionRanging`, and the record that a field log reads (`find_gate`) is asserted on a real serialised JSONL
/// line. Everything here imports Foundation only: it compiles and runs on Linux, no Xcode, no NearbyInteraction.
///
/// What is NOT covered here (and cannot be, off-device): that `UIApplication.shared.applicationState` really is
/// `.active` when Find asks, and that `NISession.deviceCapabilities` reports what
/// `NearbyInteractionPeerRanging.capabilities` transcribes. Those two adapters are `swiftc -parse` only.
final class UWBFindGateTests: XCTestCase {
    private let friend = Data([1])
    private var fileURL: URL!

    override func setUp() {
        super.setUp()
        fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("find-gate-\(UUID().uuidString).jsonl")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL)
        super.tearDown()
    }

    // MARK: - Fixtures

    /// Every condition satisfied: the gate passes. Each test clears exactly one field.
    private func allowedConditions() -> PrecisionRanging.StartConditions {
        PrecisionRanging.StartConditions(
            flagEnabled: true,
            ignoringFlag: false,
            consented: true,
            nativeAvailable: true,
            osSupported: true,
            appActive: true,
            supportsPreciseDistance: true,
            exchangePresent: true,
            exchangeAvailable: true,
            cancelled: false
        )
    }

    /// Set the parts AND the composite, in the relation the real adapter keeps (`isAvailable == os && active &&
    /// precise`). Use this instead of poking `explicitCapabilities` alone: a mock that reports `active: false` while
    /// claiming `isAvailable: true` describes a phone that cannot exist, and the gate would rightly trust the
    /// composite.
    @MainActor
    @discardableResult
    private func degrade(
        _ adapter: MockNative,
        os: Bool = true,
        active: Bool = true,
        precise: Bool = true,
        direction: Bool = true
    ) -> MockNative {
        adapter.explicitCapabilities = RangingCapabilities(
            osSupported: os, appActive: active,
            supportsPreciseDistance: precise, supportsDirection: direction
        )
        adapter.isAvailable = os && active && precise
        return adapter
    }

    private func logger(_ id: UInt8 = 0x11) -> EventLogger {
        EventLogger(deviceId: Data(repeating: id, count: 8), fileURL: fileURL)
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

    // MARK: - 1. every refusal is produced by its own condition (pure decision)

    /// One row per gate refusal, each produced by clearing exactly one condition. This is the table the phone's
    /// `find_gate` record is read against, so a renamed or merged case shows up here first.
    func testEachGateRefusalIsProducedByItsOwnCondition() {
        let table: [(PrecisionRanging.StartRefusal, (inout PrecisionRanging.StartConditions) -> Void)] = [
            (.flagOff, { $0.flagEnabled = false }),
            (.noConsent, { $0.consented = false }),
            (.niUnavailableOS, { $0.nativeAvailable = false; $0.osSupported = false }),
            (.niUnavailableState, { $0.nativeAvailable = false; $0.appActive = false }),
            (.niUnavailableHardware, { $0.nativeAvailable = false; $0.supportsPreciseDistance = false }),
            (.noExchange, { $0.exchangePresent = false }),
            (.cancelled, { $0.cancelled = true }),
        ]
        for (expected, breakIt) in table {
            var conditions = allowedConditions()
            breakIt(&conditions)
            XCTAssertEqual(
                PrecisionRanging.refusal(conditions), expected,
                "clearing this one condition must refuse with \(expected.rawValue), got "
                    + "\(String(describing: PrecisionRanging.refusal(conditions)))"
            )
        }
        XCTAssertNil(PrecisionRanging.refusal(allowedConditions()), "the all-clear table must start the session")
    }

    /// `ignoringFlag` (Find's own path) is the OR, exactly as the old guard had it; an unavailable exchange is a
    /// refusal whether the object is absent or merely says it cannot run.
    func testTheFlagAndExchangeConditionsKeepTheOldSemantics() {
        var findPath = allowedConditions()
        findPath.flagEnabled = false
        findPath.ignoringFlag = true
        XCTAssertNil(PrecisionRanging.refusal(findPath), "Find's own start ignores the radar2Uwb flag, as before")

        var noExchangeObject = allowedConditions()
        noExchangeObject.exchangePresent = false
        XCTAssertEqual(PrecisionRanging.refusal(noExchangeObject), .noExchange)

        var exchangeRefuses = allowedConditions()
        exchangeRefuses.exchangeAvailable = false
        XCTAssertEqual(PrecisionRanging.refusal(exchangeRefuses), .noExchange)
    }

    /// The first condition that says no is the one reported — that is what keeps this a *replacement* for the guard
    /// rather than a re-ordering of it.
    func testTheFirstFailingConditionWinsInTheOriginalOrder() {
        var everythingWrong = PrecisionRanging.StartConditions()
        XCTAssertEqual(PrecisionRanging.refusal(everythingWrong), .flagOff)

        var noConsent = PrecisionRanging.StartConditions()
        noConsent.flagEnabled = true
        XCTAssertEqual(PrecisionRanging.refusal(noConsent), .noConsent)

        var noHardware = PrecisionRanging.StartConditions()
        noHardware.flagEnabled = true
        noHardware.consented = true
        XCTAssertEqual(PrecisionRanging.refusal(noHardware), .niUnavailableOS)
    }

    /// The composite `isAvailable` stays the gate: an adapter that cannot itemise its answer must still refuse, and
    /// the word it gets is the composite's own (`ni_unavailable_os` here, because the default reports
    /// `osSupported == isAvailable`). Nothing is ever reported as available when `isAvailable` said no.
    @MainActor
    func testAnAdapterThatCannotItemiseStillRefusesAndSaysSo() {
        let adapter = MockNative()
        adapter.isAvailable = false
        adapter.explicitCapabilities = nil // -> the default path (measured: false)
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        let caps = ranging.diagnostics.capabilities
        XCTAssertFalse(caps.osSupported, "isAvailable == false must never read as an available OS")
        XCTAssertFalse(caps.measured, "the default must admit it cannot itemise")
    }

    // MARK: - 2. the same refusals, end to end through start()

    @MainActor
    func testStartRecordsTheRefusalAndNeverReachesTheSession() async {
        // .flagOff: the feature flag off and no `ignoringFlag` (the default initialiser is `enabled: false`).
        let flagOffAdapter = MockNative()
        let flagOff = PrecisionRanging(native: flagOffAdapter, exchange: MockExchange(), enabled: false)
        flagOff.setConsent(true, for: friend)
        await flagOff.start(friendID: friend)
        XCTAssertEqual(flagOff.lastStartRefusal, .flagOff)
        XCTAssertEqual(flagOff.state, .bluetooth)
        XCTAssertEqual(flagOffAdapter.prepareCount, 0)

        // .noConsent
        let noConsentAdapter = MockNative()
        let noConsent = PrecisionRanging(native: noConsentAdapter, exchange: MockExchange(), enabled: true)
        await noConsent.start(friendID: friend)
        XCTAssertEqual(noConsent.lastStartRefusal, .noConsent)
        XCTAssertEqual(noConsentAdapter.prepareCount, 0)

        // .niUnavailableState — the one field run #2 was most likely to be (Find asked while the app was not active)
        let backgroundedAdapter = degrade(MockNative(), active: false)
        let backgrounded = PrecisionRanging(native: backgroundedAdapter, exchange: MockExchange(), enabled: true)
        backgrounded.setConsent(true, for: friend)
        await backgrounded.start(friendID: friend)
        XCTAssertEqual(backgrounded.lastStartRefusal, .niUnavailableState)
        XCTAssertEqual(backgroundedAdapter.prepareCount, 0)
        XCTAssertEqual(backgrounded.state, .bluetooth, "a refused start must not leave a half-open state")

        // .niUnavailableHardware — precise distance unavailable on this phone
        let noRadioAdapter = degrade(MockNative(), precise: false, direction: false)
        let noRadio = PrecisionRanging(native: noRadioAdapter, exchange: MockExchange(), enabled: true)
        noRadio.setConsent(true, for: friend)
        await noRadio.start(friendID: friend)
        XCTAssertEqual(noRadio.lastStartRefusal, .niUnavailableHardware)
        XCTAssertEqual(noRadioAdapter.prepareCount, 0)

        // .niUnavailableOS
        let oldOSAdapter = degrade(MockNative(), os: false, precise: false, direction: false)
        let oldOS = PrecisionRanging(native: oldOSAdapter, exchange: MockExchange(), enabled: true)
        oldOS.setConsent(true, for: friend)
        await oldOS.start(friendID: friend)
        XCTAssertEqual(oldOS.lastStartRefusal, .niUnavailableOS)

        // .noExchange
        let noExchangeAdapter = MockNative()
        let noExchange = PrecisionRanging(native: noExchangeAdapter, enabled: true)
        noExchange.setConsent(true, for: friend)
        await noExchange.start(friendID: friend)
        XCTAssertEqual(noExchange.lastStartRefusal, .noExchange)
        XCTAssertEqual(noExchangeAdapter.prepareCount, 0)
        XCTAssertFalse(noExchange.diagnostics.exchangePresent)
    }

    @MainActor
    func testCancelledStartIsRecordedRatherThanSwallowed() async {
        let adapter = MockNative()
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        // The task cancels ITSELF before calling start, so `Task.isCancelled` is deterministically true when the gate
        // reads it — no sleeping, no racing the scheduler.
        let task = Task { @MainActor () -> Void in
            withUnsafeCurrentTask { $0?.cancel() }
            await ranging.start(friendID: friend)
        }
        await task.value
        XCTAssertEqual(ranging.lastStartRefusal, .cancelled)
        XCTAssertEqual(adapter.prepareCount, 0, "a cancelled start must not prepare an NISession")
    }

    // MARK: - 3. a successful start clears the record, a stop does not

    @MainActor
    func testASuccessfulStartClearsThePreviousRefusalAndAStopKeepsTheLastOne() async {
        let adapter = MockNative()
        let exchange = MockExchange()
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        var sent: [PrecisionRanging.GateDiagnostic] = []
        ranging.onGateDiagnostic = { sent.append($0) }

        await ranging.start(friendID: friend)
        XCTAssertEqual(ranging.lastStartRefusal, .noConsent)
        XCTAssertNotNil(ranging.lastStartRefusalAt)

        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        XCTAssertNil(ranging.lastStartRefusal, "a start that got past the gate clears the old verdict")
        XCTAssertNil(ranging.lastStartRefusalAt)
        XCTAssertEqual(adapter.prepareCount, 1)
        XCTAssertEqual(sent.compactMap(\.refusal), [.noConsent], "one diagnostic per attempt, gate-pass included")
        XCTAssertEqual(sent.count, 2, "the passing attempt is recorded too (refused=none)")
        XCTAssertEqual(sent.last?.refusal, nil)
        XCTAssertTrue(sent.last?.line.contains("refused=none") == true)

        ranging.stop()
        XCTAssertNil(ranging.lastStartRefusal, "stop() must not invent a refusal")
    }

    /// The verdict survives `stop()` on purpose: a tester walks away from Find and then opens
    /// Settings › Developer, and the reason must still be there.
    @MainActor
    func testARefusalSurvivesStopSoItCanBeReadOnTheDeveloperScreen() async {
        let adapter = degrade(MockNative(), active: false)
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        XCTAssertEqual(ranging.lastStartRefusal, .niUnavailableState)
        ranging.stop()
        XCTAssertEqual(ranging.lastStartRefusal, .niUnavailableState)
        XCTAssertNotNil(ranging.diagnostics.lastRefusalAgeSec)
    }

    // MARK: - 4. the two post-gate families, and the vocabulary split

    @MainActor
    func testASessionThatNISessionItselfRefusesIsRecorded() async {
        let adapter = MockNative()
        adapter.prepareError = MockNative.SetupFailure.unavailable
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        var sent: [PrecisionRanging.GateDiagnostic] = []
        ranging.onGateDiagnostic = { sent.append($0) }
        await ranging.start(friendID: friend)
        XCTAssertEqual(ranging.lastStartRefusal, .sessionSetupFailed)
        XCTAssertEqual(sent.last?.detail, "unavailable", "the error's own name, never interpolated data")
        XCTAssertEqual(ranging.state, .bluetooth)
    }

    @MainActor
    func testARefusedTokenRequestNamesTheExchangeVocabularyNotTheGate() async {
        let adapter = MockNative()
        let exchange = MockExchange()
        exchange.shouldThrow = true
        exchange.lastRefusalName = "timedOut"
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        XCTAssertEqual(ranging.lastStartRefusal, .peerTokenRefused)
        XCTAssertEqual(ranging.diagnostics.tokenRefusal, "timedOut")
        XCTAssertNil(adapter.startedWith, "no peer token means no run()")
        XCTAssertEqual(ranging.state, .bluetooth)
    }

    @MainActor
    func testAVerifiedReplyThatFailsItsChecksIsAPeerTokenRefusalWithTheFailedCheckNamed() async {
        // Each of the five reply checks, one at a time, through the real start(): the recorded detail must name the
        // check, because "peer_token_refused" alone would not tell a field run that the peer withdrew consent.
        let cases: [(String, (MockExchange) -> Void)] = [
            ("wrong_friend", { $0.repliedFriend = Data([9]) }),
            ("wrong_mode", { $0.repliedMode = "android-jetpack" }),
            ("stale_nonce", { $0.repliedNonce = UUID() }),
            ("peer_not_consented", { $0.peerConsented = false }),
            ("empty_token", { $0.token = Data() }),
        ]
        for (expectedDetail, breakIt) in cases {
            let adapter = MockNative()
            let exchange = MockExchange()
            breakIt(exchange)
            let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
            ranging.setConsent(true, for: friend)
            var sent: [PrecisionRanging.GateDiagnostic] = []
            ranging.onGateDiagnostic = { sent.append($0) }
            await ranging.start(friendID: friend)
            XCTAssertEqual(ranging.lastStartRefusal, .peerTokenRefused, expectedDetail)
            XCTAssertEqual(sent.last?.detail, expectedDetail)
            XCTAssertEqual(ranging.state, .bluetooth)
        }
    }

    @MainActor
    func testTheReplyRejectionTableMatchesTheGuardOrder() {
        let request = RangingExchangeRequest(
            friendID: friend, mode: PrecisionRanging.mode, nonce: UUID(), localToken: Data([2])
        )
        func reply(
            friendID: Data? = nil, mode: String? = nil, nonce: UUID? = nil,
            peerToken: Data = Data([3]), consented: Bool = true
        ) -> AuthenticatedRangingReply {
            AuthenticatedRangingReply(
                friendID: friendID ?? request.friendID, mode: mode ?? request.mode,
                nonce: nonce ?? request.nonce, peerToken: peerToken, peerConsented: consented
            )
        }
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(), request: request, consented: true, age: 1), "ok"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(), request: request, consented: false, age: 1),
            "consent_withdrawn"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(friendID: Data([9])), request: request, consented: true, age: 1),
            "wrong_friend"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(mode: "nope"), request: request, consented: true, age: 1),
            "wrong_mode"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(nonce: UUID()), request: request, consented: true, age: 1),
            "stale_nonce"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(consented: false), request: request, consented: true, age: 1),
            "peer_not_consented"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(peerToken: Data()), request: request, consented: true, age: 1),
            "empty_token"
        )
        XCTAssertEqual(
            PrecisionRanging.replyRejection(reply(), request: request, consented: true, age: 15),
            "timed_out"
        )
    }

    // MARK: - 5. the line a field log reads

    func testTheGateLineNamesTheRefusalAndTheAnswersTheGuardRead() {
        var conditions = allowedConditions()
        conditions.nativeAvailable = false
        conditions.appActive = false
        let caps = RangingCapabilities(
            osSupported: true, appActive: false, supportsPreciseDistance: true, supportsDirection: true
        )
        let line = PrecisionRanging.gateLine(refusal: .niUnavailableState, conditions, caps: caps)
        XCTAssertTrue(line.hasPrefix("find_gate refused=ni_unavailable_state"), line)
        XCTAssertTrue(line.contains("active=0"), line)
        XCTAssertTrue(line.contains("os=1"), line)
        XCTAssertTrue(line.contains("precise=1"), line)
        XCTAssertTrue(line.contains("dir=1"), line)
        XCTAssertTrue(line.contains("ni=0"), line)
        XCTAssertTrue(line.contains("exchange=1/1"), line)

        let ok = PrecisionRanging.gateLine(refusal: nil, allowedConditions(), caps: caps)
        XCTAssertTrue(ok.hasPrefix("find_gate refused=none"), ok)

        let unknown = PrecisionRanging.gateLine(
            refusal: .niUnavailableHardware, conditions,
            caps: RangingCapabilities(
                osSupported: false, appActive: false, supportsPreciseDistance: false,
                supportsDirection: false, measured: false
            )
        )
        XCTAssertTrue(unknown.contains("caps=unknown"), unknown)
        XCTAssertFalse(unknown.contains("os="), "an adapter that cannot itemise must not print invented booleans")
    }

    /// The record is additive, token-free and read by its raw value — asserted on a real JSONL line, not on source.
    func testTheFindGateRecordIsSerialisedWithTheRefusalAndNothingIdentifying() throws {
        let log = logger()
        var conditions = allowedConditions()
        conditions.nativeAvailable = false
        let caps = RangingCapabilities(
            osSupported: true, appActive: false, supportsPreciseDistance: true, supportsDirection: true
        )
        let line = PrecisionRanging.gateLine(refusal: .niUnavailableState, conditions, caps: caps)
        log.logFindGate(refusal: "ni_unavailable_state", line: line)
        log.flush()

        let all = records()
        XCTAssertEqual(all.count, 1)
        let record = try XCTUnwrap(all.first)
        XCTAssertEqual(record["ev"] as? String, "find_gate")
        XCTAssertEqual(record["v"] as? Int, 1)
        let detail = try XCTUnwrap(record["detail"] as? [String: Any])
        XCTAssertEqual(detail["refusal"] as? String, "ni_unavailable_state")
        XCTAssertEqual(detail["line"] as? String, line)
        // LOG-v1 writes unused identifiers as explicit JSON null, and `peer` in particular is null here: no peer id
        // rides this record. `dev` is this phone's own id and is written by every event, so the claim is about the
        // payload this event adds, not about `dev`.
        XCTAssertTrue(record["peer"] is NSNull, "peer stays JSON null: no peer id rides this record")
        XCTAssertTrue(record["msg_id"] is NSNull)
        XCTAssertTrue(record["src"] is NSNull)
        XCTAssertTrue(record["dst"] is NSNull)
        XCTAssertEqual(Set(detail.keys), ["refusal", "line"], "no other detail key may creep in")

        // The token-free claim on the serialised payload: no 16-hex identifier (the app's peer/user encoding) and no
        // synthetic token bytes in anything this event adds.
        let added = try JSONSerialization.data(withJSONObject: detail, options: [.sortedKeys])
        let addedText = try XCTUnwrap(String(data: added, encoding: .utf8))
        XCTAssertNil(
            addedText.range(of: "[0-9a-f]{16}", options: .regularExpression),
            "a hex identifier reached the find_gate detail: \(addedText)"
        )
        XCTAssertFalse(line.contains("1111111111111111"), line)
    }

    func testFindGateIsAnAdditiveEventThatKeepsTheExistingNames() {
        XCTAssertEqual(LogEventName.findGate.rawValue, "find_gate")
        // The neighbours the field log already greps must not have moved.
        XCTAssertEqual(LogEventName.uwbExchange.rawValue, "uwb_exchange")
        XCTAssertEqual(LogEventName.uwbCaps.rawValue, "uwb_caps")
        XCTAssertEqual(LogEventName.relayStats.rawValue, "relay_stats")
        XCTAssertEqual(LogEventName.velocitySample.rawValue, "velocity_sample")
        XCTAssertTrue(LogEventName.allCases.contains(.findGate))
    }

    // MARK: - 6. the Find path (debug) line carries it to the screen

    private func inputs(_ mutate: (inout FindPathStatus.Inputs) -> Void = { _ in }) -> FindPathStatus.Inputs {
        var i = FindPathStatus.Inputs(
            findSessions: 1, findUWBUsed: 0, velocitySamples: 171, motionSourceStarted: true, findOpen: true,
            rangeExchangeWired: true, rangeRequestsSent: 0, rangeRequestsAnswered: 0, rangeResponsesAccepted: 0,
            activePeerIsOpenFriend: false, turnPhase: "walking", turnDeg: 0, travelM: 0, arrowHeld: false
        )
        mutate(&i)
        return i
    }

    func testTheLineNamesTheGateRefusalWithItsAgeAndTheCapabilityAnswers() {
        var measured = FindPathStatus.Capabilities()
        measured.osSupported = true
        measured.appActive = false
        measured.preciseDistance = true
        measured.direction = true
        measured.measured = true
        let line = FindPathStatus.line(inputs {
            $0.sessionRefusal = "ni_unavailable_state"
            $0.sessionRefusalAgeSec = 4
            $0.capabilities = measured
        })
        XCTAssertTrue(line.contains("gate ni_unavailable_state (4.0s)"), line)
        XCTAssertTrue(line.contains("active no"), line)
        XCTAssertTrue(line.contains("precise yes"), line)
        XCTAssertTrue(line.contains("dir yes"), line)

        let ok = FindPathStatus.line(inputs { $0.capabilities = measured })
        XCTAssertTrue(ok.contains("gate ok"), ok)
    }

    func testTheHeadlineExplainsWhyNoSessionStartedInsteadOfBlamingTheRadio() {
        for refusal in PrecisionRanging.StartRefusal.allCases {
            let text = FindPathStatus.headline(inputs { $0.sessionRefusal = refusal.rawValue })
            XCTAssertTrue(text.contains(refusal.rawValue), "\(refusal.rawValue) must be named on the screen: \(text)")
        }
        // A closed Find still reads as "not in find": the gate sentence is only shown for the open path.
        let closed = FindPathStatus.headline(inputs {
            $0.findOpen = false
            $0.sessionRefusal = "ni_unavailable_state"
        })
        XCTAssertTrue(closed.contains("Find is closed") || closed.contains("find_sessions = 0"), closed)
    }

    func testTheStageVocabularyIsSplitAndOrdered() {
        let both = inputs {
            $0.sessionRefusal = "no_exchange"
            $0.sessionRefusalAgeSec = 2
            $0.lastRefusal = "timedOut"
        }
        XCTAssertEqual(FindPathStatus.refusals(both), [
            FindPathStatus.Refusal(stage: .sessionStart, name: "no_exchange"),
            FindPathStatus.Refusal(stage: .tokenRequest, name: "timedOut"),
        ])
        XCTAssertEqual(FindPathStatus.refusals(inputs()).count, 0)
        // A token refusal with no exchange wired is not a token refusal: the exchange cannot have refused.
        let unwired = inputs { $0.rangeExchangeWired = false; $0.lastRefusal = "timedOut" }
        XCTAssertEqual(FindPathStatus.refusals(unwired).count, 0)
        XCTAssertEqual(FindPathStatus.RefusalStage.allCases.map(\.rawValue), ["session_start", "token_request"])
    }

    func testTheAgeTextIsReadableAtFieldScale() {
        XCTAssertEqual(FindPathStatus.ageText(0), "0.0s")
        XCTAssertEqual(FindPathStatus.ageText(4.2), "4.2s")
        XCTAssertEqual(FindPathStatus.ageText(47), "47s")
        XCTAssertEqual(FindPathStatus.ageText(-5), "0.0s")
        XCTAssertEqual(FindPathStatus.ageText(.infinity), "0s")
        XCTAssertEqual(FindPathStatus.ageText(1_000_000), "86400s")
    }

    /// The refusal the gate records is the string the screen and the log carry — one spelling, three readers.
    @MainActor
    func testTheRecordedRefusalIsWhatTheLineAndTheLogShow() async {
        let adapter = degrade(MockNative(), active: false)
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        let log = logger()
        ranging.onGateDiagnostic = { log.logFindGate(refusal: $0.refusal?.rawValue ?? "none", line: $0.line) }
        await ranging.start(friendID: friend)
        log.flush()

        let diagnostics = ranging.diagnostics
        let status = inputs {
            $0.sessionRefusal = diagnostics.lastRefusal?.rawValue
            $0.sessionRefusalAgeSec = diagnostics.lastRefusalAgeSec
            var caps = FindPathStatus.Capabilities()
            caps.osSupported = diagnostics.capabilities.osSupported
            caps.appActive = diagnostics.capabilities.appActive
            caps.preciseDistance = diagnostics.capabilities.supportsPreciseDistance
            caps.direction = diagnostics.capabilities.supportsDirection
            caps.measured = diagnostics.capabilities.measured
            $0.capabilities = caps
        }
        XCTAssertTrue(FindPathStatus.line(status).contains("gate ni_unavailable_state"), FindPathStatus.line(status))
        XCTAssertEqual(records().last?["ev"] as? String, "find_gate")
        let detail = try? XCTUnwrap(records().last?["detail"] as? [String: Any])
        XCTAssertEqual(detail?["refusal"] as? String, "ni_unavailable_state")
        XCTAssertTrue((detail?["line"] as? String)?.contains("refused=ni_unavailable_state") == true)
    }
}

// MARK: - Doubles

@MainActor
private final class MockNative: NativePeerRanging {
    enum SetupFailure: Error { case unavailable, invalidToken }

    var isAvailable = true
    /// What this adapter claims to know. `nil` reproduces an adapter that cannot itemise its answer: the protocol's
    /// own default then applies (`measured: false`), exactly like a conformer that does not implement it.
    var explicitCapabilities: RangingCapabilities? = RangingCapabilities(
        osSupported: true, appActive: true, supportsPreciseDistance: true, supportsDirection: true
    )
    var capabilities: RangingCapabilities {
        guard let explicitCapabilities else {
            return RangingCapabilities(
                osSupported: isAvailable, appActive: isAvailable, supportsPreciseDistance: isAvailable,
                supportsDirection: false, measured: false
            )
        }
        return explicitCapabilities
    }
    var prepareError: Error?
    var prepareCount = 0
    var events: ((PrecisionRangingEvent) -> Void)?
    var startedWith: Data?

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
        if let prepareError { throw prepareError }
        self.events = events
        return Data([2])
    }

    func run(peerToken: Data) throws { startedWith = peerToken }
    func stop() { events = nil }
}

@MainActor
private final class MockExchange: AuthenticatedRangingExchange {
    private enum ExchangeError: Error { case unavailable }

    var isAvailable = true
    var shouldThrow = false
    var lastRefusalName: String?
    var repliedFriend: Data?
    var repliedMode: String?
    var repliedNonce: UUID?
    var peerConsented = true
    var token = Data([3])

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        if shouldThrow { throw ExchangeError.unavailable }
        return AuthenticatedRangingReply(
            friendID: repliedFriend ?? request.friendID,
            mode: repliedMode ?? request.mode,
            nonce: repliedNonce ?? request.nonce,
            peerToken: token,
            peerConsented: peerConsented
        )
    }
}
