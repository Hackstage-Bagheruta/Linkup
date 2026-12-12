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
