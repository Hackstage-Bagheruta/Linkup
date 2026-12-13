import Foundation
import XCTest
@testable import LinkUp

final class PrecisionRangingTests: XCTestCase {
    private let friend = Data([1])

    @MainActor
    func testUnavailableHardwareAndDisabledFeatureKeepBluetooth() async {
        let adapter = MockNative()
        let exchange = MockExchange()
        let disabled = PrecisionRanging(native: adapter, exchange: exchange)
        disabled.setConsent(true, for: friend)
        await disabled.start(friendID: friend)
        XCTAssertEqual(disabled.state, .bluetooth)

        adapter.isAvailable = false
        let unavailable = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        unavailable.setConsent(true, for: friend)
        await unavailable.start(friendID: friend)
        XCTAssertEqual(unavailable.state, .bluetooth)
        XCTAssertEqual(adapter.prepareCount, 0)
    }

    @MainActor
    func testMissingOrFailedAuthenticatedExchangeDoesNotStartNativeSession() async {
        let adapter = MockNative()
        let missing = PrecisionRanging(native: adapter, enabled: true)
        missing.setConsent(true, for: friend)
        await missing.start(friendID: friend)
        XCTAssertEqual(missing.state, .bluetooth)
        XCTAssertEqual(adapter.prepareCount, 0)

        let exchange = MockExchange()
        exchange.shouldThrow = true
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        XCTAssertEqual(exchange.selectedFriend, friend)
        XCTAssertEqual(exchange.mode, "apple-ni-peer")
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertNil(adapter.startedWith)
    }

    @MainActor
    func testDenialAndSessionLossClearEstimateAndIgnoreDelayedEvents() async {
        let adapter = MockNative()
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        let first = adapter.events
        first?(.denied)
        XCTAssertEqual(ranging.state, .denied)
        XCTAssertNil(ranging.estimate(for: friend))

        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        let active = adapter.events
        let fix = PrecisionObservation(meters: 3, direction: nil)
        active?(.observation(fix))
        XCTAssertEqual(ranging.estimate(for: friend), fix)
        active?(.lost)
        active?(.observation(fix))
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertNil(ranging.estimate(for: friend))
    }

    @MainActor
    func testFreshnessMissingValuesAndPairedIdentity() async {
        let adapter = MockNative()
        var now = 15.0
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true, clock: { now })
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)
        XCTAssertEqual(adapter.startedWith, Data([3]))
        XCTAssertNil(ranging.estimate(for: friend))

        let fix = PrecisionObservation(meters: 2, direction: nil)
        adapter.events?(.observation(fix))
        XCTAssertEqual(ranging.estimate(for: friend), fix)
        XCTAssertNil(ranging.estimate(for: Data([9])))
        now += 2
        XCTAssertNil(ranging.estimate(for: friend))

        adapter.events?(.observation(fix))
        adapter.events?(.observation(nil))
        XCTAssertNil(ranging.estimate(for: friend))
        XCTAssertEqual(ranging.state, .waiting)
        adapter.events?(.observation(PrecisionObservation(meters: .infinity, direction: nil)))
        XCTAssertNil(ranging.estimate(for: friend))
    }
    @MainActor
    func testReplyMustMatchIdentityModeConsentAndFreshNonce() async {
        let adapter = MockNative()
        let exchange = MockExchange()
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        ranging.setConsent(true, for: friend)

        exchange.repliedFriend = Data([9])
        await ranging.start(friendID: friend)
        XCTAssertNil(adapter.startedWith)
        exchange.repliedFriend = nil
        exchange.repliedMode = "android-jetpack"
        await ranging.start(friendID: friend)
        XCTAssertNil(adapter.startedWith)
        exchange.repliedMode = nil
        exchange.peerConsented = false
        await ranging.start(friendID: friend)
        XCTAssertNil(adapter.startedWith)
        exchange.peerConsented = true
        exchange.repliedNonce = exchange.lastNonce
        await ranging.start(friendID: friend)
        XCTAssertNotEqual(exchange.lastNonce, exchange.repliedNonce)
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertNil(adapter.startedWith)
    }

    @MainActor
    func testPerFriendConsentAndWithdrawalDuringExchange() async {
        let adapter = MockNative()
        let exchange = MockExchange()
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: Data([9]))
        XCTAssertEqual(adapter.prepareCount, 0)
        exchange.beforeReply = { ranging.setConsent(false, for: self.friend) }
        await ranging.start(friendID: friend)
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertNil(adapter.startedWith)
        exchange.beforeReply = nil
        await ranging.start(friendID: friend)
        XCTAssertEqual(adapter.prepareCount, 1)
    }

    /// R3(b) follow-up tracked from 00ee065, amended by FIND-DISTANCE-TRUTH (task 727cf0a4): the expiry Task
    /// transitions `.precision -> .waiting`, fires `onChange`, and cancels on a fresh observation or `stop()` —
    /// but it **no longer deletes the measurement**. `estimate(for:)` (the radar's fresh-only view) goes nil, and
    /// `lastSample(for:)` keeps returning the number with its age, which is what the Find screen prints.
    @MainActor
    func testExpiryTimerMarksTheSessionQuietButKeepsTheLastSample() async throws {
        let adapter = MockNative()
        let ranging = PrecisionRanging(
            native: adapter,
            exchange: MockExchange(),
            enabled: true,
            staleAfter: 0.05
        )
        var transitions: [PrecisionRanging.State] = []
        ranging.onChange = { transitions.append(ranging.state) }

        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)

        let fix = PrecisionObservation(meters: 2.5, direction: SIMD3<Float>(0, 1, 0))
        adapter.events?(.observation(fix))
        XCTAssertEqual(ranging.state, .precision)
        XCTAssertEqual(ranging.estimate(for: friend), fix)
        let fresh = try XCTUnwrap(ranging.lastSample(for: friend))
        XCTAssertLessThan(fresh.ageSeconds, 0.05, "the sample was just delivered")
        XCTAssertFalse(fresh.isStale(staleAfter: ranging.staleAfter))

        // Wait past the staleness window (50 ms) so the expiry Task fires cleanly.
        try await Task.sleep(nanoseconds: 120_000_000)
        XCTAssertEqual(ranging.state, .waiting)
        // The radar's fresh-only view is gone...
        XCTAssertNil(ranging.estimate(for: friend))
        // ...but the measurement is not: Find shows it with its age instead of a blank.
        let stale = try XCTUnwrap(ranging.lastSample(for: friend))
        XCTAssertEqual(stale.observation.meters, 2.5)
        XCTAssertTrue(stale.isStale(staleAfter: ranging.staleAfter))
        XCTAssertEqual(transitions.last, .waiting)

        // A fresh observation restores .precision, and stopping cancels the pending expiry Task
        // so it cannot clobber a subsequent session.
        adapter.events?(.observation(fix))
        XCTAssertEqual(ranging.state, .precision)
        ranging.stop()
        XCTAssertEqual(ranging.state, .bluetooth)
        XCTAssertNil(ranging.lastSample(for: friend), "stop() drops the sample: the session is over")
        try await Task.sleep(nanoseconds: 90_000_000)
        XCTAssertEqual(ranging.state, .bluetooth)
    }

    /// FIND-DISTANCE-TRUTH: the adapter reports the NI configuration it ran, and the session keeps it, so the Find
    /// path can log the same camera-assistance decision the spike logs instead of taking the default silently.
    @MainActor
    func testAdapterReportsTheCameraAssistanceItConfigured() async {
        let adapter = MockNative()
        let ranging = PrecisionRanging(native: adapter, exchange: MockExchange(), enabled: true)
        var reported: [Bool] = []
        ranging.onConfiguration = { reported.append($0) }
        ranging.setConsent(true, for: friend)
        await ranging.start(friendID: friend)

        adapter.events?(.configured(cameraAssistance: false))
        XCTAssertEqual(reported, [false])
        XCTAssertEqual(ranging.cameraAssistance, false)

        adapter.events?(.configured(cameraAssistance: true))
        XCTAssertEqual(reported, [false, true])
        XCTAssertEqual(ranging.cameraAssistance, true)
    }

    // MARK: - UWB-TOKEN-RACE review A (bus 10105, task b38e79f6, branch review/uwb-token-retry-A)

    /// REVIEW A DEFECT A-1 (RED on 0fab560): an attempt cancelled while the token exchange is in flight — which is
    /// what `publishFindClosed()`'s immediate `findUWBTask?.cancel()` does to every attempt it interrupts, and what
    /// app backgrounding does to the one in flight — is recorded as `peer_token_refused`:
    ///
    /// ```swift
    /// } catch {
    ///     record(.peerTokenRefused, conditions: conditions,
    ///            detail: exchange.lastRefusalName ?? Self.errorName(error))
    /// ```
    ///
    /// `StartRefusal.cancelled` exists for exactly this word and the reply path already records it
    /// (`detail: "during_exchange"`); the catch path does not check `Task.isCancelled` first. The `find_gate`
    /// record a field triage reads then says "the friend's token never arrived" about an attempt the USER ended,
    /// and the Find debug line inherits the same wrong word. The teardown half is correct today (state returns to
    /// `.bluetooth`, the session is stopped) — only the recorded word is wrong.
    ///
    /// Two phones: A opens Find, the friend is slow, A taps X while attempt 2 is waiting for B's token.
    /// A's log reads `find_gate refused=peer_token_refused detail=CancellationError()` — a field lead reading it
    /// chases "why did B not answer" instead of "the user left Find".
    @MainActor
    func testACancelledAttemptIsNotRecordedAsAPeerTokenRefusal() async throws {
        let adapter = MockNative()
        let exchange = SuspendedUntilCancelledExchange()
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        ranging.setConsent(true, for: friend)

        let attempt = Task { await ranging.start(friendID: friend) }
        while !exchange.inFlight { try await Task.sleep(nanoseconds: 1_000_000) }
        attempt.cancel()
        _ = await attempt.value

        XCTAssertEqual(adapter.prepareCount, 1, "the attempt did reach the exchange")
        XCTAssertEqual(ranging.state, .bluetooth, "the interrupted attempt must still tear the session down")
        XCTAssertEqual(ranging.lastStartRefusal, .cancelled,
                       "a user/background cancel is not 'the peer's token never arrived'; the find_gate "
                       + "record and the Find debug line must say cancelled")
    }

}

@MainActor
private final class MockNative: NativePeerRanging {
    var isAvailable = true
    var prepareCount = 0
    var events: ((PrecisionRangingEvent) -> Void)?
    var startedWith: Data?

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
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
    var selectedFriend: Data?
    var mode: String?

    var lastNonce: UUID?
    var repliedNonce: UUID?
    var repliedFriend: Data?
    var repliedMode: String?
    var peerConsented = true
    var beforeReply: (() -> Void)?

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        selectedFriend = request.friendID
        mode = request.mode
        lastNonce = request.nonce
        if shouldThrow { throw ExchangeError.unavailable }
        beforeReply?()
        return AuthenticatedRangingReply(
            friendID: repliedFriend ?? request.friendID, mode: repliedMode ?? request.mode,
            nonce: repliedNonce ?? request.nonce, peerToken: Data([3]), peerConsented: peerConsented
        )
    }
}

/// REVIEW A (UWB-TOKEN-RACE): stands in for the real exchange's poll loop, whose `try Task.checkCancellation()`
/// fires every ~20 ms. It suspends until the asking task is cancelled, then fails exactly the way the real one
/// does — with `CancellationError` — so the catch in `PrecisionRanging.start` sees the same error shape the
/// phone produces when `findUWBTask?.cancel()` lands mid-attempt.
@MainActor
private final class SuspendedUntilCancelledExchange: AuthenticatedRangingExchange {
    var isAvailable = true
    private(set) var inFlight = false

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        inFlight = true
        while !Task.isCancelled { try? await Task.sleep(nanoseconds: 1_000_000) }
        throw CancellationError()
    }
}
