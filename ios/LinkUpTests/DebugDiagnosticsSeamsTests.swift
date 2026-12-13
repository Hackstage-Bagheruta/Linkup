import Foundation
import XCTest
@testable import LinkUp

/// PARITY iOS<-Android (42c15e2f): verifies DEBUG-only obstacle filter (`setDemoBlockedPeer`) and
/// passive HLL counter reset (`resetPassiveCrowdCounter`).
final class DebugDiagnosticsSeamsTests: XCTestCase {
    private func freshDefaults(_ tag: String) -> UserDefaults {
        let suite = "linkup.tests.debugseams.\(tag).\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @MainActor
    private func makeApp(tag: String) -> AppState {
        let app = AppState(
            userDefaults: freshDefaults(tag),
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil
        )
        app.clearEventLog()
        return app
    }

    private func makeMessageFrame(
        srcId: Data,
        dstId: Data,
        text: String,
        hopCount: UInt8 = 0,
        hopTrace: [Data] = [],
        msgId: Data = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x80]),
        createdAt: UInt32 = 1_797_150_000
    ) throws -> Data {
        let frame = LinkUpFrame(
            type: .msg,
            flags: [],
            hopCount: hopCount,
            maxHops: 2,
            msgId: msgId,
            createdAt: createdAt,
            ttlSec: 3600,
            srcId: srcId,
            dstId: dstId,
            hopTrace: hopTrace,
            payload: Data(text.utf8),
            signature: nil
        )
        return try frame.encode()
    }

    private func readLogEvents(from url: URL) throws -> [[String: Any]] {
        let raw = try String(contentsOf: url, encoding: .utf8)
        return raw
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return nil
                }
                return obj
            }
    }

    @MainActor
    func testBlockedPeerDirectRxDroppedWithDemoObstacleAndRelayedTwoHopDelivered() throws {
        let appC = makeApp(tag: "phoneC")
        let peerA = Data([0xAA, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07])
        let peerB = Data([0xBB, 0x11, 0x12, 0x13, 0x14, 0x15, 0x16, 0x17])
        let now: UInt32 = 1_797_150_010

        // Block direct RX from peerA on Phone C.
        appC.setDemoBlockedPeer(peerA, true)
        XCTAssertTrue(appC.bleManager.isDemoBlockedPeer(peerA))
        XCTAssertTrue(appC.demoBlockedPeers.contains(peerA))

        // 1. Direct hop-0 frame from peerA (explicit fromPeerId) -> dropped as demo_obstacle.
        let msgId = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        let directRaw = try makeMessageFrame(
            srcId: peerA,
            dstId: appC.ownUserId,
            text: "hello via relay",
            hopCount: 0,
            hopTrace: [],
            msgId: msgId,
            createdAt: now - 2
        )
        let directOutcome = appC.handleIncomingRawFrame(directRaw, fromPeerId: peerA, now: now)
        XCTAssertEqual(directOutcome, .drop(.demoObstacle))
        XCTAssertTrue(appC.messages.isEmpty, "blocked direct RX must not deliver")

        // 2. Direct hop-0 frame from peerA with nil fromPeerId (live CoreBluetooth RX path) -> also dropped.
        let directNilPeerOutcome = appC.handleIncomingRawFrame(directRaw, fromPeerId: nil, now: now)
        XCTAssertEqual(directNilPeerOutcome, .drop(.demoObstacle))
        XCTAssertTrue(appC.messages.isEmpty)

        // 3. Same message relayed via peerB (hopCount=1, hopTrace=[peerB]) -> delivered!
        let relayedRaw = try makeMessageFrame(
            srcId: peerA,
            dstId: appC.ownUserId,
            text: "hello via relay",
            hopCount: 1,
            hopTrace: [peerB],
            msgId: msgId,
            createdAt: now - 2
        )
        let relayedOutcome = appC.handleIncomingRawFrame(relayedRaw, fromPeerId: peerB, now: now + 1)
        guard case .deliver = relayedOutcome else {
            return XCTFail("Expected relayed frame from peerB to be delivered, got \(relayedOutcome)")
        }
        XCTAssertEqual(appC.messages.count, 1)
        XCTAssertEqual(appC.messages.first?.text, "hello via relay")
        XCTAssertEqual(appC.messages.first?.hopTrace, [peerB])

        // 4. Verify LOG-v1 contains drop event with detail.reason == "demo_obstacle".
        appC.eventLogger.flush()
        let events = try readLogEvents(from: appC.logFileURL)
        let obstacleDrops = events.filter { ev in
            guard ev["ev"] as? String == "drop",
                  let detail = ev["detail"] as? [String: Any] else { return false }
            return detail["reason"] as? String == "demo_obstacle"
        }
        XCTAssertGreaterThanOrEqual(obstacleDrops.count, 2, "Expected LOG-v1 demo_obstacle drop events")
        XCTAssertEqual(obstacleDrops.first?["peer"] as? String, peerA.hexString)

        // 5. Unblocking peerA restores direct RX delivery.
        appC.setDemoBlockedPeer(peerA, false)
        XCTAssertFalse(appC.bleManager.isDemoBlockedPeer(peerA))
        XCTAssertFalse(appC.demoBlockedPeers.contains(peerA))
        let directRaw2 = try makeMessageFrame(
            srcId: peerA,
            dstId: appC.ownUserId,
            text: "direct after unblock",
            hopCount: 0,
            hopTrace: [],
            msgId: Data([0x99, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08]),
            createdAt: now + 2
        )
        let unblockedOutcome = appC.handleIncomingRawFrame(directRaw2, fromPeerId: peerA, now: now + 3)
        guard case .deliver = unblockedOutcome else {
            return XCTFail("Expected direct RX after unblock to deliver, got \(unblockedOutcome)")
        }
        XCTAssertEqual(appC.messages.count, 2)
    }

    @MainActor
    func testResetPassiveCrowdCounterZerosCountAndLogsEstimate() throws {
        let app = makeApp(tag: "hll")
        let baseNow = Date()

        // Feed passive observations through the BLE callback and refresh crowd display.
        for i in 0..<25 {
            app.bleManager.onPassiveDeviceObserved?("AA:BB:CC:DD:EE:\(String(format: "%02X", i))", -62)
        }
        app.refreshCrowdDisplay(now: baseNow.addingTimeInterval(2))
        XCTAssertGreaterThan(app.hllCrowdCount, 0, "Expected non-zero passive HLL count before reset")

        // Reset passive crowd counter -> back to 0 and insufficient display.
        app.resetPassiveCrowdCounter()
        XCTAssertEqual(app.hllCrowdCount, 0)
        XCTAssertEqual(app.crowdDisplay, .insufficient(devices: 0))
        XCTAssertNil(app.localCrowdLevel)

        // Refreshing again without new adverts keeps the counter at 0.
        app.refreshCrowdDisplay(now: baseNow.addingTimeInterval(4))
        XCTAssertEqual(app.hllCrowdCount, 0)

        // LOG-v1 records an hll_estimate event with 0.
        app.eventLogger.flush()
        let events = try readLogEvents(from: app.logFileURL)
        let zeroHll = events.contains { ev in
            guard ev["ev"] as? String == "hll_estimate",
                  let detail = ev["detail"] as? [String: Any] else { return false }
            return (detail["est"] as? Int) == 0
        }
        XCTAssertTrue(zeroHll, "Expected LOG-v1 hll_estimate=0 after resetPassiveCrowdCounter")
    }
}
