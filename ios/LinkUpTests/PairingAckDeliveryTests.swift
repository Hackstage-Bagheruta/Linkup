import Foundation
import XCTest
@testable import LinkUp

/// PAIR-ACK (field bug fe31fd99 / 362c3875 — `FRIEND_REQ` msgs `3e9a9b18c4d9adfd` and `362c3875907c69d1`).
///
/// Field evidence: the responder received `FRIEND_REQ`, showed the 6-digit SAS prompt, and the queued
/// `FRIEND_ACK` never left the phone. The responder had no `IDENTITY`-identified peripheral for the initiator,
/// and `notifyNewEligibleFrame(for:)` only connects to **known** peripherals, so the ACK sat in the outbox until
/// its 30 s TTL (`PairingEngine.friendAckTTLSec`) expired — the initiator therefore never got a SAS.
///
/// Acceptance rule encoded here: **REQ received from an UNIDENTIFIED peer → the ACK has a delivery path within
/// ≤ 3 s.**
///
/// The tests drive the real responder state machine (`AppState.handleIncomingRawFrame` →
/// `PairingEngine.handleIncomingFriendReq` → `RelayEngine.originate`), the real outbox
/// (`RelayEngine.eligibleFrames`) and the real transport policy (`LinkUpBLEManager.beginUnknownPeripheralConnect`,
/// reached through `simulateUnknownPeerAdvertForTesting`). CoreBluetooth is never touched, and no test waits on
/// the wall clock: the deadline is *measured*, not slept through.
final class PairingAckDeliveryTests: XCTestCase {
    private var suites: [(name: String, defaults: UserDefaults)] = []

    override func tearDown() {
        for suite in suites {
            suite.defaults.removePersistentDomain(forName: suite.name)
        }
        suites.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    @MainActor
    private func makeApp(_ label: String, name: String) throws -> AppState {
        let suiteName = "org.linkup.tests.pairaack.\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suites.append((suiteName, defaults))
        let app = AppState(userDefaults: defaults, deviceKeyStore: DeviceKeyStore())
        _ = app.updateDisplayName(name)
        return app
    }

    private func makeBareManager(name: String) throws -> LinkUpBLEManager {
        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let identity = try PeerIdentity(userId: ownId, displayName: name)
        let manager = LinkUpBLEManager(localIdentity: identity, eventLogger: nil)
        // Watchdogs would fire after 10 s of real time in these tests; they only free sessions we never
        // resolve, so keep them long and never wait for them.
        manager.connectWatchdogTimeoutSeconds = 600
        manager.markRunningForTesting()
        manager.testConnectOverride = { _, _ in }
        return manager
    }

    /// Performs the QR half of the flow (B shows the v2 QR, A scans it) and returns the `FRIEND_REQ` A queued.
    @MainActor
    private func scanPairingQRCode(initiator a: AppState, responder b: AppState) throws -> LinkUpFrame {
        b.refreshPairingV2Token()
        _ = a.handleScannedQRURI(b.ownPairingV2URI)
        let now = UInt64(Date().timeIntervalSince1970)
        return try XCTUnwrap(
            a.relayEngine.eligibleFrames(for: b.ownUserId, now: now).first { $0.type == .friendReq },
            "scanning the QR must queue FRIEND_REQ"
        )
    }

    // MARK: - 1. Acceptance rule: REQ from an UNIDENTIFIED peer → ACK path within 3 s

    @MainActor
    func testAckHasADeliveryPathWithinThreeSecondsForAnUnidentifiedInitiator() throws {
        let initiator = try makeApp("initiator", name: "Rares")
        let responder = try makeApp("responder", name: "Ania")
        responder.bleManager.markRunningForTesting()

        var connectAttempts: [(peripheralId: UUID, peerId: Data?)] = []
        responder.bleManager.testConnectOverride = { peripheralId, peerId in
            connectAttempts.append((peripheralId, peerId))
        }

        let reqFrame = try scanPairingQRCode(initiator: initiator, responder: responder)

        // The field precondition: the responder has never identified the initiator's peripheral. This is the
        // state in which the old code could not deliver the ACK at all.
        XCTAssertFalse(responder.bleManager.hasIdentifiedLinkForTesting(userId: initiator.ownUserId))

        let reqAt = Date()
        responder.handleIncomingRawFrame(try reqFrame.encode(), fromPeerId: initiator.ownUserId)

        // 1. The real outbox holds the ACK for the initiator (SPEC §6.2: `dst_id == P` first).
        let ack = try XCTUnwrap(
            responder.relayEngine
                .eligibleFrames(for: initiator.ownUserId, now: UInt64(Date().timeIntervalSince1970))
                .first { $0.type == .friendAck },
            "the responder must queue FRIEND_ACK for the initiator"
        )
        XCTAssertEqual(ack.dstId, initiator.ownUserId)

        // 2. The transport knows the ACK is urgent and that it has no link yet.
        XCTAssertTrue(
            responder.bleManager.hasUrgentDeliveryForTesting(userId: initiator.ownUserId),
            "queueing the ACK must open an urgent delivery window"
        )

        // 3. The initiator keeps advertising in its peripheral role; the responder's next advert from it must
        //    become an IDENTITY connect, which is what makes the ACK leave (`SPEC §3`: the sender — here the
        //    responder acting as central — writes into the peer's INBOX).
        let initiatorPeripheral = UUID()
        XCTAssertTrue(
            responder.bleManager.simulateUnknownPeerAdvertForTesting(peripheralId: initiatorPeripheral),
            "an unidentified advert must start an IDENTITY connect while the ACK is urgent"
        )
        XCTAssertEqual(connectAttempts.count, 1)
        XCTAssertEqual(connectAttempts.first?.peripheralId, initiatorPeripheral)
        XCTAssertNil(connectAttempts.first?.peerId, "peer still unidentified: this connect is the IDENTITY read")

        // 4. The acceptance rule: the ACK had a path within 3 s of the REQ. Nothing above waited.
        XCTAssertLessThanOrEqual(
            Date().timeIntervalSince(reqAt),
            3.0,
            "ACK delivery path must open within 3 s (it used to wait for the 30 s TTL to expire)"
        )

        // 5. After the IDENTITY read the transport pushes exactly that one frame to the peer.
        XCTAssertEqual(responder.bleManager.eligibleFrameCountForTesting(userId: initiator.ownUserId), 1)
    }

    // MARK: - 2. The gates that used to eat the TTL, and the urgent override

    func testUnknownPeerBackoffAndIdentityThrottleAreBypassedOnlyWhileUrgent() throws {
        let manager = try makeBareManager(name: "Responder")
        let peerUserId = try XCTUnwrap(Data(hexString: "c403ff201b3f4a95"))
        let peripheral = UUID()

        // (a) A failed IDENTITY read 1.2 s ago blocks the next advert for the full 5 s (SPEC §3.3 unchanged).
        manager.markUnknownConnectAttemptForTesting(peripheralId: peripheral, at: Date().addingTimeInterval(-1.2))
        XCTAssertFalse(
            manager.simulateUnknownPeerAdvertForTesting(peripheralId: peripheral),
            "the 5 s unknown-peer backoff must still apply when nothing is urgent"
        )

        // (b) TE-1 §4.6 identity throttle: at density ≥ 30, at most one IDENTITY connect per 2.5 s.
        let throttledPeripheral = UUID()
        manager.setRelayPolicyForTesting(
            RelayPolicy(name: "throttle", identityThrottle: .init(density: 30, minIntervalSec: 2.5))
        )
        manager.setLinkUpDensityForTesting(30)
        XCTAssertTrue(
            manager.simulateUnknownPeerAdvertForTesting(peripheralId: throttledPeripheral),
            "the first IDENTITY connect at density passes the throttle"
        )
        let secondPeripheral = UUID()
        XCTAssertFalse(
            manager.simulateUnknownPeerAdvertForTesting(peripheralId: secondPeripheral),
            "a second unknown-peer connect inside 2.5 s is throttled (unchanged TE-1 rule)"
        )

        // (c) Now the responder queues a FRIEND_ACK for a peer it has not identified: the window opens and the
        //     *same* advert that was just refused is accepted, because the ACK only has 30 s to live.
        XCTAssertFalse(
            manager.requestUrgentDelivery(for: peerUserId).hasIdentifiedLink,
            "no identified link yet — this is the field-bug case"
        )
        manager.markUnknownConnectAttemptForTesting(peripheralId: peripheral, at: Date().addingTimeInterval(-1.2))
        XCTAssertTrue(
            manager.simulateUnknownPeerAdvertForTesting(peripheralId: peripheral),
            "while the ACK is urgent the backoff and the throttle are replaced by urgentDeliveryRetryInterval"
        )
        XCTAssertTrue(manager.hasUrgentDeliveryForTesting(userId: peerUserId))

        // (d) The urgent path is still rate limited (1 per urgentDeliveryRetryInterval), so a crowd cannot turn
        //     the ACK into a connect storm.
        let stormPeripheral = UUID()
        XCTAssertFalse(
            manager.simulateUnknownPeerAdvertForTesting(peripheralId: stormPeripheral),
            "urgent IDENTITY connects are capped at one per second"
        )
    }

    // MARK: - 3. The working case stays working (and reports a known link)

    @MainActor
    func testUrgentDeliveryReportsAKnownLinkWhenThePeerWasAlreadyIdentified() throws {
        let initiator = try makeApp("initiator", name: "Rares")
        let responder = try makeApp("responder", name: "Ania")
        responder.bleManager.testConnectOverride = { _, _ in }

        // The 1797105672 case that worked: the responder already had an identified link to the initiator.
        let identity = try PeerIdentity(userId: initiator.ownUserId, displayName: "Rares")
        responder.bleManager.registerKnownPeerForTesting(peripheralId: UUID(), identity: identity)
        XCTAssertTrue(responder.bleManager.hasIdentifiedLinkForTesting(userId: initiator.ownUserId))

        let context = responder.bleManager.requestUrgentDelivery(for: initiator.ownUserId)
        XCTAssertTrue(
            context.hasIdentifiedLink,
            "an identified peer needs no discovery: requestUrgentDelivery reports the known link"
        )
        XCTAssertTrue(context.isTransportRunning)
        XCTAssertEqual(context.freeSlots, LinkUpBLEManager.maxConcurrentConnections)
    }

    // MARK: - 4. `pairing_ack_queued` / `pairing_ack_tx_path` carry the cause into the field log

    @MainActor
    func testAckQueueAndDeliveryPathAreLogged() async throws {
        let initiator = try makeApp("initiator", name: "Rares")
        let responder = try makeApp("responder", name: "Ania")
        responder.bleManager.markRunningForTesting()
        responder.bleManager.testConnectOverride = { _, _ in }

        // Both apps log to the default Documents file; start from a clean one and read it back.
        let logURL = responder.eventLogger.fileURL
        responder.eventLogger.clear()

        let reqFrame = try scanPairingQRCode(initiator: initiator, responder: responder)
        responder.handleIncomingRawFrame(try reqFrame.encode(), fromPeerId: initiator.ownUserId)

        let ack = try XCTUnwrap(
            responder.relayEngine
                .eligibleFrames(for: initiator.ownUserId, now: UInt64(Date().timeIntervalSince1970))
                .first { $0.type == .friendAck }
        )

        // `pairing_ack_queued` must already be on disk, with the reason the ACK might not leave.
        responder.eventLogger.flush()
        let queued = try logEvents(from: logURL, named: "pairing_ack_queued")
        XCTAssertEqual(queued.count, 1)
        let queuedEvent = try XCTUnwrap(queued.first, "the queued ACK must be logged")
        XCTAssertEqual(queuedEvent["msg_id"] as? String, EventLogger.hex16(ack.msgId))
        XCTAssertEqual(queuedEvent["peer"] as? String, EventLogger.hex16(initiator.ownUserId))
        XCTAssertEqual(queuedEvent["type"] as? String, "FRIEND_ACK")
        let queuedDetail = try XCTUnwrap(queuedEvent["detail"] as? [String: Any])
        XCTAssertEqual(queuedDetail["had_identified_link"] as? Bool, false, "the field-bug case")
        XCTAssertEqual(queuedDetail["window_s"] as? Int, 30, "the ACK TTL is the delivery budget")

        // The transport confirms the write (§6.2 `sent_to`): that is the `onFrameDeliveredToPeer` callback.
        responder.bleManager.onFrameDeliveredToPeer?(ack.msgId, initiator.ownUserId)
        // The handler hops to the main actor. Poll with a hard 2 s bound instead of counting yields, so this can
        // neither race nor hang a CI/simulator run.
        var path = try await waitForLogEvents(
            from: logURL,
            named: "pairing_ack_tx_path",
            count: 1,
            logger: responder.eventLogger
        )
        XCTAssertEqual(path.count, 1, "the ACK leaving the phone must be logged once")
        let pathEvent = try XCTUnwrap(path.first, "the ACK leaving the phone must be logged")
        XCTAssertEqual(pathEvent["msg_id"] as? String, EventLogger.hex16(ack.msgId))
        let pathDetail = try XCTUnwrap(pathEvent["detail"] as? [String: Any])
        XCTAssertEqual(pathDetail["path"] as? String, "identity-connect")
        XCTAssertEqual(pathDetail["had_identified_link"] as? Bool, false)
        let msSinceReq = try XCTUnwrap(pathDetail["ms_since_req"] as? Int)
        XCTAssertGreaterThanOrEqual(msSinceReq, 0)

        // A second confirmation for the same frame must not log twice.
        responder.bleManager.onFrameDeliveredToPeer?(ack.msgId, initiator.ownUserId)
        try? await Task.sleep(nanoseconds: 100_000_000)
        responder.eventLogger.flush()
        path = try logEvents(from: logURL, named: "pairing_ack_tx_path")
        XCTAssertEqual(path.count, 1, "one ACK, one delivery record")
    }

    // MARK: - Log helpers

    /// Polls the JSONL file until `count` events named `event` exist, bounded to `timeout`. The event is written
    /// from a `Task { @MainActor }` hop, so polling with a deadline is deterministic; the deadline means a missing
    /// event fails the test instead of hanging the suite.
    private func waitForLogEvents(
        from url: URL,
        named event: String,
        count: Int,
        logger: EventLogger,
        timeout: TimeInterval = 2.0
    ) async throws -> [[String: Any]] {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            logger.flush()
            let found = try logEvents(from: url, named: event)
            if found.count >= count || Date() >= deadline {
                return found
            }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
    }

    private func logEvents(from url: URL, named event: String) throws -> [[String: Any]] {
        let content = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return try content
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map { line in
                try XCTUnwrap(
                    try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                    "every line must be a JSON object: \(line)"
                )
            }
            .filter { $0["ev"] as? String == event }
    }
}
