import CoreBluetooth
import Foundation
import XCTest
@testable import LinkUp

final class OutboundAsymmetryTests: XCTestCase {
    private func makeManager(logURL: URL) throws -> (LinkUpBLEManager, EventLogger) {
        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let identity = try PeerIdentity(userId: ownId, displayName: "PhoneA")
        let logger = EventLogger(deviceId: ownId, fileURL: logURL)
        let manager = LinkUpBLEManager(localIdentity: identity, eventLogger: logger)
        return (manager, logger)
    }

    private func makeWireFrame(msgIdHex: String) throws -> OutboundWireFrame {
        let msgId = try XCTUnwrap(Data(hexString: msgIdHex))
        return OutboundWireFrame(
            msgId: msgId,
            wireData: Data(repeating: 0x42, count: 41),
            type: "MSG",
            hop: 0,
            maxHops: 2
        )
    }

    private func staleBondNSError() -> NSError {
        NSError(
            domain: CBErrorDomain,
            code: CBError.Code.peerRemovedPairingInformation.rawValue,
            userInfo: [NSLocalizedDescriptionKey: "Peer removed pairing information"]
        )
    }

    // MARK: - RC-2: Connect watchdog frees activeSessions slot & logs connect_timeout

    func testConnectWatchdogFreesStalledSessionSlotAndLogsConnectTimeout() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-watchdog-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, logger) = try makeManager(logURL: logURL)
        // Long enough that the real timer never fires during the test; the watchdog is fired
        // explicitly below (a 0.08 s timer raced the session-count assertion on slow simulators).
        manager.connectWatchdogTimeoutSeconds = 600

        let peerId = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let peerIdentity = try PeerIdentity(userId: peerId, displayName: "PeerB")
        let peripheralId = UUID()
        let frame = try makeWireFrame(msgIdHex: "1111111111111101")

        let connectedExp = expectation(description: "connect invoked")
        let cancelledExp = expectation(description: "watchdog cancels hung connect")

        manager.eligibleFramesProvider = { uid in uid == peerId ? [frame] : [] }
        manager.testConnectOverride = { pId, uId in
            XCTAssertEqual(pId, peripheralId)
            XCTAssertEqual(uId, peerId)
            connectedExp.fulfill()
        }
        manager.testCancelConnectOverride = { pId in
            XCTAssertEqual(pId, peripheralId)
            cancelledExp.fulfill()
        }

        manager.registerKnownPeerForTesting(peripheralId: peripheralId, identity: peerIdentity)
        manager.notifyNewEligibleFrame(for: nil)

        wait(for: [connectedExp], timeout: 5.0)
        XCTAssertEqual(manager.activeSessionCountForTesting(), 1)

        // Watchdog fires -> cancels connection & frees activeSessions slot
        XCTAssertTrue(manager.fireConnectWatchdogForTesting(peripheralId: peripheralId), "connect must schedule a watchdog")
        wait(for: [cancelledExp], timeout: 5.0)
        manager.flushBleQueueForTesting()
        XCTAssertEqual(manager.activeSessionCountForTesting(), 0)

        // Verify LOG-v1 gatt_disconnect reason == "connect_timeout"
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
        XCTAssertEqual(detail["reason"] as? String, "connect_timeout")
    }

    // MARK: - RC-3c: cooldownBypass is NOT consumed on connect failure

    func testCooldownBypassPreservedAfterConnectFailureUntilTransferStarts() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-bypass-preserve-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        manager.connectWatchdogTimeoutSeconds = 600

        let peerId = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let peerIdentity = try PeerIdentity(userId: peerId, displayName: "PeerC")
        let peripheralId = UUID()
        let frame = try makeWireFrame(msgIdHex: "2222222222222202")

        var connectAttempts = 0
        let firstConnect = expectation(description: "first connect attempt")
        let secondConnect = expectation(description: "retry immediately bypasses 10s cooldown")

        manager.eligibleFramesProvider = { uid in uid == peerId ? [frame] : [] }
        manager.testConnectOverride = { _, _ in
            connectAttempts += 1
            if connectAttempts == 1 {
                firstConnect.fulfill()
            } else if connectAttempts == 2 {
                secondConnect.fulfill()
            }
        }

        manager.registerKnownPeerForTesting(peripheralId: peripheralId, identity: peerIdentity)
        manager.notifyNewEligibleFrame(for: nil)
        wait(for: [firstConnect], timeout: 5.0)

        // Connect fails transiently before transfer starts -> cooldownBypass MUST still be set
        manager.triggerFailToConnectForTesting(peripheralId: peripheralId, error: nil)
        XCTAssertEqual(manager.activeSessionCountForTesting(), 0)
        XCTAssertTrue(manager.hasCooldownBypassForTesting(userId: peerId))

        // Immediate retry trigger must NOT be trapped behind the 10 s cooldown
        manager.triggerTransferCheck()
        wait(for: [secondConnect], timeout: 5.0)
        XCTAssertEqual(connectAttempts, 2)
    }

    // MARK: - RC-3b: Frame queued mid-disconnect triggers automatic re-drain on didDisconnect

    func testMidDisconnectNewFrameTriggersAutomaticRedrainOnDidDisconnect() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-redrain-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        manager.connectWatchdogTimeoutSeconds = 600
        manager.postDisconnectRedrainDelay = 0.05

        let peerId = try XCTUnwrap(Data(hexString: "d4d4d4d4d4d4d4d4"))
        let peerIdentity = try PeerIdentity(userId: peerId, displayName: "PeerD")
        let peripheralId = UUID()
        let frame1 = try makeWireFrame(msgIdHex: "3333333333333301")
        let frame2 = try makeWireFrame(msgIdHex: "3333333333333302")

        var queuedFrames: [OutboundWireFrame] = [frame1]
        var connectCount = 0
        let initialConnect = expectation(description: "initial connect for frame1")
        let redrainConnect = expectation(description: "post-disconnect auto re-drain for frame2")

        manager.eligibleFramesProvider = { uid in uid == peerId ? queuedFrames : [] }
        manager.testConnectOverride = { _, _ in
            connectCount += 1
            if connectCount == 1 {
                initialConnect.fulfill()
            } else if connectCount == 2 {
                redrainConnect.fulfill()
            }
        }

        manager.registerKnownPeerForTesting(peripheralId: peripheralId, identity: peerIdentity)
        manager.notifyNewEligibleFrame(for: nil)
        wait(for: [initialConnect], timeout: 5.0)

        // Frame 1 finished transferring; session is disconnecting while user sends Frame 2
        manager.simulateConnectedAndTransferredForTesting(
            peripheralId: peripheralId,
            userId: peerId,
            eligibleMsgIds: [frame1.msgId]
        )
        queuedFrames = [frame2]
        manager.notifyNewEligibleFrame(for: nil) // activeSessions[peripheralId] != nil, so sets bypass and waits
        manager.flushBleQueueForTesting()
        XCTAssertEqual(connectCount, 1)

        // Now didDisconnectPeripheral arrives -> must auto-schedule re-drain after 0.05 s
        manager.triggerDisconnectForTesting(peripheralId: peripheralId, error: nil)
        wait(for: [redrainConnect], timeout: 5.0)
        XCTAssertEqual(connectCount, 2)
    }

    // MARK: - RC-1 + RC-3a: Stale bond publishes chat warning banner & relay peer still gets nudged

    func testStaleBondPublishesChatWarningAndRelayPeerStillReceivesNudge() throws {
        let logURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-stale-relay-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }

        let (manager, _) = try makeManager(logURL: logURL)
        manager.connectWatchdogTimeoutSeconds = 600

        let directPeerId = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let relayPeerId = try XCTUnwrap(Data(hexString: "e5e5e5e5e5e5e5e5"))
        let directIdentity = try PeerIdentity(userId: directPeerId, displayName: "DirectB")
        let relayIdentity = try PeerIdentity(userId: relayPeerId, displayName: "RelayE")
        let directPeripheralId = UUID()
        let relayPeripheralId = UUID()
        let frame = try makeWireFrame(msgIdHex: "4444444444444404")

        manager.registerKnownPeerForTesting(peripheralId: directPeripheralId, identity: directIdentity)
        manager.registerKnownPeerForTesting(peripheralId: relayPeripheralId, identity: relayIdentity)

        // Direct peer hits CBError 14 (stale_bond) -> published UI warning turns ON
        manager.handleDisconnectError(
            for: directPeripheralId,
            peerId: directPeerId,
            error: staleBondNSError(),
            defaultReason: "connect_failed"
        )
        let warnExp = expectation(description: "main queue publishes stale bond warning")
        DispatchQueue.main.async {
            XCTAssertTrue(manager.hasStaleBondError)
            XCTAssertTrue(manager.staleBondPeerIds.contains(directPeerId))
            warnExp.fulfill()
        }
        wait(for: [warnExp], timeout: 5.0)

        // Sending a new message calls notifyNewEligibleFrame(for: nil) -> direct peer stays backed off,
        // but relay peer IS woken immediately!
        let relayConnectedExp = expectation(description: "relay peer connected around stale-bonded direct peer")
        manager.eligibleFramesProvider = { uid in
            (uid == directPeerId || uid == relayPeerId) ? [frame] : []
        }
        manager.testConnectOverride = { pId, uId in
            XCTAssertEqual(pId, relayPeripheralId)
            XCTAssertEqual(uId, relayPeerId)
            relayConnectedExp.fulfill()
        }

        manager.notifyNewEligibleFrame(for: nil)
        wait(for: [relayConnectedExp], timeout: 5.0)

        // Clearing stale-bond backoff (e.g. after Forget Device + successful didConnect) clears UI warning
        manager.clearStaleBondBackoff(for: directPeripheralId)
        let clearExp = expectation(description: "main queue clears stale bond warning")
        DispatchQueue.main.async {
            XCTAssertFalse(manager.hasStaleBondError)
            XCTAssertFalse(manager.staleBondPeerIds.contains(directPeerId))
            clearExp.fulfill()
        }
        wait(for: [clearExp], timeout: 5.0)
    }
}
