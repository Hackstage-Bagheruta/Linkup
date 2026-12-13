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
