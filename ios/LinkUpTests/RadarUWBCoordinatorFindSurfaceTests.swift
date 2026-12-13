import Foundation
import XCTest
@testable import LinkUp

/// FIND-COMPASS-TAB-STARTFIND (bus 10124, task b38e79f6) — the call half: the REAL `RadarUWBCoordinator` and the REAL
/// `PrecisionRanging`, driven by a mock Nearby Interaction adapter and a mock token exchange, so the assertion is on
/// the path a phone takes rather than on a copy of it.
///
/// # The claim under test
///
/// A Find session whose NI session was refused at open time, or died since, gets its start **re-attempted** by the
/// Find surfaces (the 1 s tick, the Compass dial, the Find screen), through the same consent + gate path as
/// `RadarView.openFind` — so a `find_gate` record is written for every attempt, which is the one piece of evidence
/// the 09:03–09:06 trace lacked (an open Find session, `prompt_state_changed` ticking, zero `find_gate`, zero
/// ranging, the opener's token requests unanswered).
///
/// The observable is the gate itself: `PrecisionRanging.record` hands one `GateDiagnostic` per `start` attempt to
/// `onGateDiagnostic` — the DEBUG sink that writes the `find_gate` record — plus the mock adapter's `prepareCount`.
/// Run with no Xcode: `tools/ios/compass_tab_startfind_tests.sh`.
final class RadarUWBCoordinatorFindSurfaceTests: XCTestCase {
    private let friend = Data([1, 2, 3])
    private let stranger = Data([9])

    /// A coordinator whose NI adapter answers everything, so the gate passes and a session really starts.
    @MainActor
    private func makeCoordinator() -> (coordinator: RadarUWBCoordinator, native: MockNative, exchange: MockExchange,
                                       gate: GateRecorder) {
        let native = MockNative()
        let exchange = MockExchange()
        let gate = GateRecorder()
        let ranging = PrecisionRanging(native: native, exchange: exchange, enabled: false)
        ranging.onGateDiagnostic = { gate.records.append($0) }
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { $0 == self.friend },
                                              rangeRateEnabled: false)
        return (coordinator, native, exchange, gate)
    }

    // MARK: The Radar path (the reference behaviour, unchanged)

    /// `RadarView.openFind` → `AppState.startFind` → `RadarUWBCoordinator.startFind`: one consent grant, one gate
    /// record, one `native.prepare`. This is the path every other surface must reuse.
    @MainActor
    func testTheRadarPathStartsOnceAndWritesOneGateRecord() async {
        let (coordinator, native, _, gate) = makeCoordinator()
        XCTAssertEqual(coordinator.state, .bluetooth)
        await coordinator.startFind(for: friend)
        XCTAssertEqual(gate.records.count, 1, "one find_gate record per start attempt")
        XCTAssertNil(gate.records.last?.refusal, "the gate passed: refused = none")
        XCTAssertEqual(native.prepareCount, 1)
        XCTAssertEqual(coordinator.state, .waiting, "a session exists after the exchange answered")
    }

    /// An unpaired friend never starts and never gets consent — the tap path and the keepalive agree on this.
    @MainActor
    func testAnUnpairedFriendNeverStarts() async {
        let (coordinator, native, _, gate) = makeCoordinator()
        await coordinator.startFind(for: stranger)
        XCTAssertEqual(gate.records.count, 0, "no attempt, so no find_gate record")
        XCTAssertEqual(native.prepareCount, 0)
        await coordinator.ensureFindRanging(for: stranger)
        XCTAssertEqual(gate.records.count, 0, "the keepalive does not attempt for an unpaired friend either")
        XCTAssertEqual(native.prepareCount, 0)
    }

    // MARK: The Find surfaces (the fix)

    /// THE FIELD CASE. A session that dies (`PrecisionRangingEvent.lost` → `stop()`, the adapter going away, the
    /// app backgrounding) leaves the Find session open with `state == .bluetooth`. The keepalive seam re-attempts it
    /// and writes a second `find_gate` record — on the base there is no such call at all, which is the hole.
    @MainActor
    func testASessionThatDiedIsReAttemptedByTheFindSurfaces() async {
        let (coordinator, native, _, gate) = makeCoordinator()
        await coordinator.startFind(for: friend)
        XCTAssertEqual(gate.records.count, 1)
        XCTAssertEqual(coordinator.state, .waiting)

        // The session dies: the adapter reports `.lost`, `PrecisionRanging.stop()` runs, state is back to `.bluetooth`.
        native.emit(.lost)
        XCTAssertEqual(coordinator.state, .bluetooth, "no session behind the still-open Find")
        XCTAssertEqual(gate.records.count, 1, "the death itself writes no new gate record")

        // The 1 s tick / the Compass dial / the Find screen all ask the same seam.
        await coordinator.ensureFindRanging(for: friend)
        XCTAssertEqual(gate.records.count, 2, "the Find surface re-attempted the start")
        XCTAssertEqual(native.prepareCount, 2)
        XCTAssertNil(gate.records.last?.refusal)
        XCTAssertEqual(coordinator.state, .waiting, "the session is live again")
    }

    /// A gate refusal at open time is the other half of the field case: `ni_unavailable_state` is exactly the state
    /// a phone is in when Find is tapped while the app is still launching or coming back from the background. The
    /// Find session is open, there is no session, and the keepalive must be able to try again once the phone is
    /// ready — and to keep naming the refusal in a fresh `find_gate` record while it cannot.
    @MainActor
    func testARefusedStartIsReAttemptedAndKeepsNamingTheRefusal() async {
        let native = MockNative()
        native.isAvailable = false                    // -> ni_unavailable_state / ni_unavailable_hardware
        let gate = GateRecorder()
        let ranging = PrecisionRanging(native: native, exchange: MockExchange(), enabled: false)
        ranging.onGateDiagnostic = { gate.records.append($0) }
        let coordinator = RadarUWBCoordinator(ranging: ranging, isPairedFriend: { $0 == self.friend },
                                              rangeRateEnabled: false)

        await coordinator.startFind(for: friend)
        XCTAssertEqual(gate.records.count, 1)
        XCTAssertNotNil(gate.records.last?.refusal, "the gate refused and said so")

        native.isAvailable = true                     // the phone is ready now
        await coordinator.ensureFindRanging(for: friend)
        XCTAssertEqual(gate.records.count, 2, "the Find surface re-attempted after the refusal")
        XCTAssertNil(gate.records.last?.refusal, "the retry got through the gate")
    }

    /// The seam is a no-op while a session exists, in every state that means one.
    @MainActor
    func testTheSeamDoesNothingWhileASessionExists() async {
        let (coordinator, native, _, gate) = makeCoordinator()
        await coordinator.startFind(for: friend)
        XCTAssertEqual(coordinator.state, .waiting)

        await coordinator.ensureFindRanging(for: friend)
        XCTAssertEqual(gate.records.count, 1, "no second attempt while a session exists")
        XCTAssertEqual(native.prepareCount, 1)

        // Ranging: the adapter delivers an observation, the state becomes `.precision`.
        native.emit(.observation(PrecisionObservation(meters: 2.34, direction: nil)))
        XCTAssertEqual(coordinator.state, .precision)
        await coordinator.ensureFindRanging(for: friend)
        XCTAssertEqual(gate.records.count, 1, "no attempt while ranging")
        XCTAssertEqual(native.prepareCount, 1)
    }

    /// A peer denial is not retried by the surfaces — the peer said no, and only a fresh Find may ask again.
    @MainActor
    func testAPeerDenialIsNotRetriedByTheSurfaces() async {
        let (coordinator, native, _, gate) = makeCoordinator()
        await coordinator.startFind(for: friend)
        native.emit(.denied)
        XCTAssertEqual(coordinator.state, .denied)

        await coordinator.ensureFindRanging(for: friend)
        XCTAssertEqual(gate.records.count, 1, "the surfaces do not ask again after a denial")
        XCTAssertEqual(native.prepareCount, 1)
    }
}

/// Collects one `GateDiagnostic` per start attempt — the same values `AppState`'s sink writes to the `find_gate`
/// record, so "the find_gate diagnostic must fire exactly as on the Radar path" is asserted on the real object.
@MainActor
private final class GateRecorder {
    var records: [PrecisionRanging.GateDiagnostic] = []
}

@MainActor
private final class MockNative: NativePeerRanging {
    var isAvailable = true
    var prepareCount = 0
    private var events: ((PrecisionRangingEvent) -> Void)?

    func prepare(events: @escaping (PrecisionRangingEvent) -> Void) throws -> Data {
        prepareCount += 1
        self.events = events
        return Data([2])
    }

    func run(peerToken: Data) throws {}

    func stop() { events = nil }

    /// Delivers an adapter event, the way `NISession`'s delegate would.
    func emit(_ event: PrecisionRangingEvent) { events?(event) }
}

@MainActor
private final class MockExchange: AuthenticatedRangingExchange {
    private enum ExchangeError: Error { case unavailable }
    var isAvailable = true

    func exchangeToken(_ request: RangingExchangeRequest) async throws -> AuthenticatedRangingReply {
        guard isAvailable else { throw ExchangeError.unavailable }
        return AuthenticatedRangingReply(
            friendID: request.friendID, mode: request.mode, nonce: request.nonce,
            peerToken: Data([3]), peerConsented: true
        )
    }
}
