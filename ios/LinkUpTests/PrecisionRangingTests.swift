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
        await disabled.start(friendID: friend)
        XCTAssertEqual(disabled.state, .bluetooth)

        adapter.isAvailable = false
        let unavailable = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
        await unavailable.start(friendID: friend)
        XCTAssertEqual(unavailable.state, .bluetooth)
        XCTAssertEqual(adapter.prepareCount, 0)
    }

    @MainActor
    func testMissingOrFailedAuthenticatedExchangeDoesNotStartNativeSession() async {
        let adapter = MockNative()
        let missing = PrecisionRanging(native: adapter, enabled: true)
        await missing.start(friendID: friend)
        XCTAssertEqual(missing.state, .bluetooth)
        XCTAssertEqual(adapter.prepareCount, 0)

        let exchange = MockExchange()
        exchange.shouldThrow = true
        let ranging = PrecisionRanging(native: adapter, exchange: exchange, enabled: true)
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
        await ranging.start(friendID: friend)
        let first = adapter.events
        first?(.denied)
        XCTAssertEqual(ranging.state, .denied)
        XCTAssertNil(ranging.estimate(for: friend))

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

    func exchangeToken(for friendID: Data, mode: String, localToken: Data) async throws -> Data {
        selectedFriend = friendID
        self.mode = mode
        if shouldThrow { throw ExchangeError.unavailable }
        return Data([3])
    }
}
