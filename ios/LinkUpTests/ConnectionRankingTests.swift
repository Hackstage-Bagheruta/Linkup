import Foundation
import XCTest
@testable import LinkUp

/// TE-1 iOS (cc0aa6fc) §4.5 connection ranking in `LinkUpBLEManager`: dst first, RSSI floor with one
/// exploration slot, and the last free slot going to the best-ranked peer instead of the first advert.
final class ConnectionRankingTests: XCTestCase {
    private func makeManager(policy: RelayPolicy) throws -> LinkUpBLEManager {
        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let manager = LinkUpBLEManager(localIdentity: try PeerIdentity(userId: ownId, displayName: "PhoneA"))
        manager.connectWatchdogTimeoutSeconds = 600
        manager.setRelayPolicyForTesting(policy)
        return manager
    }

    private func peerId(_ n: Int) -> Data {
        Data([0xB0 + UInt8(n), 1, 2, 3, 4, 5, 6, 7])
    }

    private func frames(_ count: Int, dst: Data? = nil, seed: Int) -> [OutboundWireFrame] {
        (0..<count).map { i in
            OutboundWireFrame(
                msgId: Data([UInt8(seed), UInt8(i), 0, 0, 0, 0, 0, 1]),
                wireData: Data(repeating: 0x42, count: 41),
                type: "MSG",
                hop: 1,
                maxHops: 2,
                dstId: i == 0 ? dst : nil
            )
        }
    }

    /// Registers peers 1...n with RSSI and eligible frames; returns their peripheral ids and the connect log.
    private func setUp(
        _ manager: LinkUpBLEManager,
        peers: [(n: Int, rssi: Int, frames: [OutboundWireFrame])]
    ) throws -> (ids: [Int: UUID], connected: () -> [Int]) {
        var ids: [Int: UUID] = [:]
        var byUser: [Data: [OutboundWireFrame]] = [:]
        var userByPeripheral: [UUID: Int] = [:]
        let lock = NSLock()
        var log: [Int] = []
        for peer in peers {
            let peripheralId = UUID()
            ids[peer.n] = peripheralId
            userByPeripheral[peripheralId] = peer.n
            byUser[peerId(peer.n)] = peer.frames
            manager.registerKnownPeerForTesting(
                peripheralId: peripheralId,
                identity: try PeerIdentity(userId: peerId(peer.n), displayName: "Peer\(peer.n)")
            )
            manager.setPeerRSSIForTesting(peripheralId: peripheralId, rssi: peer.rssi)
        }
        manager.eligibleFramesProvider = { byUser[$0] ?? [] }
        manager.testConnectOverride = { peripheralId, _ in
            lock.lock()
            log.append(userByPeripheral[peripheralId] ?? -1)
            lock.unlock()
        }
        return (ids, { lock.lock(); defer { lock.unlock() }; return log })
    }

    func testLastSlotGoesToTheBestRankedPeer() throws {
        let manager = try makeManager(policy: .te1)
        let me = try setUp(manager, peers: [
            (1, -60, frames(1, seed: 1)),
            (2, -60, frames(1, seed: 2)),
            (3, -60, frames(1, seed: 3)),
            (4, -50, frames(1, seed: 4)),
            (5, -70, frames(3, seed: 5)),
            (6, -80, frames(2, dst: peerId(6), seed: 6)),
        ])
        for n in 1...4 {
            manager.tryConnectKnownPeerForTesting(userId: peerId(n))
        }
        XCTAssertEqual(me.connected(), [1, 2, 3], "the last slot is not given to the first advert (peer 4)")

        manager.runRankedPassForTesting()
        manager.flushBleQueueForTesting()
        XCTAssertEqual(me.connected(), [1, 2, 3, 6], "dst first, ahead of more frames (5) or stronger RSSI (4)")
        XCTAssertEqual(manager.activeSessionCountForTesting(), 4)
    }

    func testRankedPassOrdersByFrameCountThenRssi() throws {
        let manager = try makeManager(policy: .te1)
        let me = try setUp(manager, peers: [
            (1, -60, frames(1, seed: 1)),
            (2, -60, frames(1, seed: 2)),
            (3, -50, frames(1, seed: 3)),
            (4, -75, frames(4, seed: 4)),
            (5, -55, frames(1, seed: 5)),
        ])
        manager.tryConnectKnownPeerForTesting(userId: peerId(1))
        manager.tryConnectKnownPeerForTesting(userId: peerId(2))
        manager.runRankedPassForTesting()
        XCTAssertEqual(me.connected(), [1, 2, 4, 3], "4 has the most frames, then 3 has the strongest RSSI")
    }

    func testBelowFloorPeersOnlyUseTheExplorationSlot() throws {
        let manager = try makeManager(policy: .te1)
        let me = try setUp(manager, peers: [
            (1, -95, frames(1, seed: 1)),
            (2, -92, frames(1, seed: 2)),
            (3, -99, frames(1, dst: peerId(3), seed: 3)),
        ])
        manager.tryConnectKnownPeerForTesting(userId: peerId(1))
        manager.tryConnectKnownPeerForTesting(userId: peerId(2))
        manager.tryConnectKnownPeerForTesting(userId: peerId(3))
        XCTAssertEqual(me.connected(), [1, 3], "one exploration slot; a dst peer ignores the floor")
        XCTAssertEqual(manager.explorationSessionCountForTesting(), 1)
    }

    func testBaselineConnectsInAdvertOrder() throws {
        let manager = try makeManager(policy: .baseline)
        let me = try setUp(manager, peers: [
            (1, -95, frames(1, seed: 1)),
            (2, -60, frames(1, seed: 2)),
            (3, -60, frames(1, seed: 3)),
            (4, -60, frames(1, seed: 4)),
            (5, -60, frames(1, dst: peerId(5), seed: 5)),
        ])
        for n in 1...5 {
            manager.tryConnectKnownPeerForTesting(userId: peerId(n))
        }
        manager.runRankedPassForTesting()
        XCTAssertEqual(me.connected(), [1, 2, 3, 4], "baseline: first four adverts, no floor, no ranking")
    }
}
