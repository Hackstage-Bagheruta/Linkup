import CoreBluetooth
import Foundation
import XCTest
@testable import LinkUp

final class StaleBondBackoffTests: XCTestCase {
    private func makeManager(logURL: URL) throws -> (LinkUpBLEManager, EventLogger) {
        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let identity = try PeerIdentity(userId: ownId, displayName: "TestPhone")
        let logger = EventLogger(deviceId: ownId, fileURL: logURL)
        let manager = LinkUpBLEManager(localIdentity: identity, eventLogger: logger)
        return (manager, logger)
    }

    private func staleBondNSError() -> NSError {
        NSError(
            domain: CBErrorDomain,
            code: CBError.Code.peerRemovedPairingInformation.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Peer removed pairing information"]
        )
    }

    private func connectionTimeoutNSError() -> NSError {
        NSError(
            domain: CBErrorDomain,
            code: CBError.Code.connectionTimeout.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "The connection has timed out unexpectedly."]
        )
    }

    func testStaleBondErrorTriggers60SecondBackoffWindow() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-window-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        let peripheralId = UUID()
        let baseTime = Date(timeIntervalSince1970: 1_797_070_000)

        var loggedMessages: [String] = []
        manager.onLog = { loggedMessages.append($0) }

        XCTAssertEqual(LinkUpBLEManager.pairingErrorBackoffSeconds, 60.0)
        XCTAssertTrue(LinkUpBLEManager.isStaleBondError(staleBondNSError()))
        XCTAssertFalse(manager.isInStaleBondBackoff(peripheralId: peripheralId, now: baseTime))

        let matched = manager.handleDisconnectError(
            for: peripheralId,
            peerId: nil,
            error: staleBondNSError(),
            defaultReason: "normal",
            now: baseTime
        )
        XCTAssertTrue(matched)

        // Active at +1s and +59s, expired at +61s
        XCTAssertTrue(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(1.0)
            )
        )
        XCTAssertTrue(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(59.0)
            )
        )
        XCTAssertFalse(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(61.0)
            )
        )

        // Actionable user hint logged
        XCTAssertTrue(loggedMessages.contains { $0.contains("Forget Device") && $0.contains("Settings > Bluetooth") })
    }

    /// PAIR-ACK-STALE-BOND (632ae482): field trace 07:55 - a stale-bond failure on the initiator's peripheral
    /// blocked every connect for 60 s while the FRIEND_ACK lived 30 s, so the ACK was never attempted.
    func testUrgentDeliveryShrinksStaleBondBackoffToRetryInterval() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-urgent-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        let peripheralId = UUID()
        let initiator = try XCTUnwrap(Data(hexString: "16fd95ca245620af"))
        let failedAt = Date()
        manager.handleDisconnectError(
            for: peripheralId,
            peerId: initiator,
            error: staleBondNSError(),
            defaultReason: "normal",
            now: failedAt
        )

        // No urgent delivery: the historical 60 s backoff holds.
        XCTAssertTrue(manager.isStaleBondBlockingConnect(peripheralId: peripheralId, now: failedAt.addingTimeInterval(5)))

        // A FRIEND_ACK becomes urgent (AppState.requestUrgentDelivery after FRIEND_REQ).
        manager.requestUrgentDelivery(for: initiator, windowSeconds: 30)
        XCTAssertTrue(
            manager.isStaleBondBlockingConnect(peripheralId: peripheralId, now: failedAt.addingTimeInterval(1)),
            "right after a failure the retry still waits urgentStaleBondRetryInterval"
        )
        XCTAssertFalse(
            manager.isStaleBondBlockingConnect(
                peripheralId: peripheralId,
                now: failedAt.addingTimeInterval(LinkUpBLEManager.urgentStaleBondRetryInterval + 0.5)
            ),
            "inside the ACK's 30 s window a stale-bond peripheral is retried, not skipped for 60 s"
        )
        XCTAssertTrue(
            manager.isInStaleBondBackoff(peripheralId: peripheralId, now: failedAt.addingTimeInterval(10)),
            "the 60 s window itself (and the Forget Device hint) is unchanged"
        )
        XCTAssertLessThan(LinkUpBLEManager.urgentStaleBondRetryInterval, 30)
    }

    /// Review of 9b14579, change 1: a pairing window for peer Z must not unblock peer Q's stale-bond peripheral,
    /// and the RANGE carrier's window never shortens the backoff at all.
    func testUrgentDeliveryForOnePeerDoesNotUnblockAnotherPeersStaleBond() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-scope-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let (manager, _) = try makeManager(logURL: logURL)
        let peripheralQ = UUID()
        let peerQ = try XCTUnwrap(Data(hexString: "16fd95ca245620af"))
        let peerZ = try XCTUnwrap(Data(hexString: "b01d2ff0621614dd"))
        let failedAt = Date()
        manager.handleDisconnectError(for: peripheralQ, peerId: peerQ, error: staleBondNSError(),
                                      defaultReason: "normal", now: failedAt)
        let later = failedAt.addingTimeInterval(LinkUpBLEManager.urgentStaleBondRetryInterval + 0.5)

        manager.requestUrgentDelivery(for: peerQ, windowSeconds: 15, isPairing: false)
        XCTAssertTrue(manager.isStaleBondBlockingConnect(peripheralId: peripheralQ, now: later),
                      "a RANGE carrier window is not a pairing window")

        manager.requestUrgentDelivery(for: peerZ, windowSeconds: 30)
        XCTAssertTrue(manager.isStaleBondBlockingConnect(peripheralId: peripheralQ, now: later),
                      "Z's pairing window does not unblock Q's peripheral")

        manager.requestUrgentDelivery(for: peerQ, windowSeconds: 30)
        XCTAssertFalse(manager.isStaleBondBlockingConnect(peripheralId: peripheralQ, now: later),
                       "Q's own pairing window does")
    }

    /// Review of 9b14579, change 3: no early retry is started in the last `urgentStaleBondDeadlineMargin` of the
    /// pairing window, when the initiator has stopped waiting.
    func testARetryAttemptIsNotStartedAfterTheInitiatorDeadline() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-deadline-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let (manager, _) = try makeManager(logURL: logURL)
        let peripheral = UUID()
        let initiator = try XCTUnwrap(Data(hexString: "16fd95ca245620af"))
        let failedAt = Date()
        manager.handleDisconnectError(for: peripheral, peerId: initiator, error: staleBondNSError(),
                                      defaultReason: "normal", now: failedAt)
        manager.requestUrgentDelivery(for: initiator, windowSeconds: 10)
        XCTAssertFalse(manager.isStaleBondBlockingConnect(peripheralId: peripheral, now: failedAt.addingTimeInterval(4)))
        XCTAssertTrue(
            manager.isStaleBondBlockingConnect(
                peripheralId: peripheral,
                now: failedAt.addingTimeInterval(10 - LinkUpBLEManager.urgentStaleBondDeadlineMargin + 0.5)
            ),
            "inside the last margin of the window no retry starts"
        )
    }

    /// Review nit 2: a permanently stale bond under a persistently urgent window is retried at most
    /// `urgentStaleBondMaxRetries` times, then the full 60 s backoff holds.
    func testUrgentStaleBondRetriesAreCappedPerPeripheral() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-cap-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let (manager, _) = try makeManager(logURL: logURL)
        let peripheral = UUID()
        let initiator = try XCTUnwrap(Data(hexString: "16fd95ca245620af"))
        manager.markRunningForTesting()
        manager.testConnectOverride = { _, _ in }
        manager.requestUrgentDelivery(for: initiator, windowSeconds: 30)
        var t = Date()
        var started = 0
        for _ in 0..<8 {
            manager.handleDisconnectError(for: peripheral, peerId: initiator, error: staleBondNSError(),
                                          defaultReason: "normal", now: t)
            t = t.addingTimeInterval(LinkUpBLEManager.urgentStaleBondRetryInterval + 0.1)
            if manager.beginUnknownPeripheralConnect(peripheralId: peripheral, now: t) {
                started += 1
                manager.simulateConnectFailedForTesting(peripheralId: peripheral)
            }
        }
        XCTAssertLessThanOrEqual(started, LinkUpBLEManager.urgentStaleBondMaxRetries)
    }

    func testClearStaleBondBackoffOnConnectRemovesWindowImmediately() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-clear-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        let peripheralId = UUID()
        let baseTime = Date(timeIntervalSince1970: 1_797_070_000)

        manager.handleDisconnectError(
            for: peripheralId,
            peerId: nil,
            error: staleBondNSError(),
            defaultReason: "connect_failed",
            now: baseTime
        )
        XCTAssertTrue(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(10.0)
            )
        )

        manager.clearStaleBondBackoff(for: peripheralId)
        XCTAssertFalse(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(10.0)
            )
        )
    }

    func testNonPairingErrorDoesNotTriggerStaleBondBackoff() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-nonpairing-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        let peripheralId = UUID()
        let baseTime = Date(timeIntervalSince1970: 1_797_070_000)

        XCTAssertFalse(LinkUpBLEManager.isStaleBondError(nil))
        XCTAssertFalse(LinkUpBLEManager.isStaleBondError(connectionTimeoutNSError()))

        let timeoutMatched = manager.handleDisconnectError(
            for: peripheralId,
            peerId: nil,
            error: connectionTimeoutNSError(),
            defaultReason: "normal",
            now: baseTime
        )
        XCTAssertFalse(timeoutMatched)
        XCTAssertFalse(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(1.0)
            )
        )

        let nilMatched = manager.handleDisconnectError(
            for: peripheralId,
            peerId: nil,
            error: nil,
            defaultReason: "normal",
            now: baseTime
        )
        XCTAssertFalse(nilMatched)
        XCTAssertFalse(
            manager.isInStaleBondBackoff(
                peripheralId: peripheralId,
                now: baseTime.addingTimeInterval(1.0)
            )
        )
    }

    func testStaleBondEmitsGattDisconnectWithStaleBondReasonInEventLogger() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-bond-log-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, logger) = try makeManager(logURL: logURL)
        let peripheralId = UUID()
        let peerId = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))

        manager.handleDisconnectError(
            for: peripheralId,
            peerId: peerId,
            error: staleBondNSError(),
            defaultReason: "normal"
        )
        logger.flush()

        let content = try String(contentsOf: logURL, encoding: .utf8)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 1)

        let obj = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        )
        XCTAssertEqual(obj["ev"] as? String, "gatt_disconnect")
        XCTAssertEqual(obj["peer"] as? String, "b2b2b2b2b2b2b2b2")
        let detail = try XCTUnwrap(obj["detail"] as? [String: Any])
        XCTAssertEqual(detail["reason"] as? String, "stale_bond")
    }
}
