import Foundation
import XCTest
@testable import LinkUp

/// BUGHUNT-1 — one test per finding that this branch actually fixes, written so that each one is **red on
/// `origin/main`** and green with the patches on `bugfix/ios-concurrency-hunt`.
///
/// F5 (history off the main actor), F6 (LOC-sequence persistence) and F7 (the ACK path's `bleQueue.sync`) are
/// documented but deliberately **not** patched here: each of them changes a durability or diagnostic contract that
/// `PairingAckDeliveryTests:226` and `Radar3VectorTests:341` encode, and none of those contracts should be traded
/// for a latency win inside a bug hunt (see docs/audit/BUGHUNT-1-ios.md).
///
/// Status: **UNRUN**. There is no Swift toolchain in the authoring environment, so none of these has been
/// compiled or executed. Run them on a Mac with:
///
///     cd ios && xcodegen generate && \
///     xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
///         -only-testing:LinkUpTests/BugHunt1ConcurrencyTests
///
/// Some tests assert a behaviour main gets wrong (red by assertion: `testBug_chunkReassembler…`); the others also
/// depend on a seam this branch adds (`…ForTesting`), so on plain `main` they are red at compile time. Both are
/// noted per test.
@MainActor
final class BugHunt1ConcurrencyTests: XCTestCase {
    private var suiteNames: [String] = []

    override func tearDown() {
        for name in suiteNames {
            UserDefaults().removePersistentDomain(forName: name)
        }
        suiteNames.removeAll()
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeDefaults(_ label: String) throws -> UserDefaults {
        let suiteName = "org.linkup.tests.bughunt1.\(label).\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        suiteNames.append(suiteName)
        return defaults
    }

    private func makeApp(_ label: String, historyURL: URL? = nil) throws -> AppState {
        AppState(
            userDefaults: try makeDefaults(label),
            messageHistoryStorageURL: historyURL,
            deviceKeyStore: DeviceKeyStore()
        )
    }

    private func makeBareManager(name: String) throws -> LinkUpBLEManager {
        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let identity = try PeerIdentity(userId: ownId, displayName: name)
        let manager = LinkUpBLEManager(localIdentity: identity, eventLogger: nil)
        // Watchdogs would fire after 10 s of real time; keep them long, the tests never wait for them.
        manager.connectWatchdogTimeoutSeconds = 600
        manager.markRunningForTesting()
        manager.testConnectOverride = { _, _ in }
        return manager
    }

    // MARK: - F1 (wrongness, high): a peer that stopped advertising stayed on the radar forever

    /// Red on main: `discoveredPeers` was append-only, so a friend who walked away kept their last RSSI, their
    /// CAL-2 band and the derived distance, and `RadarView`'s "Friends nearby" list has no age gate of its own —
    /// it went on saying "Very close · About 1 m" for the rest of the session.
    func testBug_stalePeersAreDroppedFromTheFriendList() throws {
        let app = try makeApp("peer-prune")
        let gone = try XCTUnwrap(Data(hexString: "1122334455667788"))
        let here = try XCTUnwrap(Data(hexString: "8877665544332211"))
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        app.registerPeerForTesting(userId: gone, name: "Gone", rssi: -55, peripheralId: UUID(), now: t0)
        app.registerPeerForTesting(userId: here, name: "Here", rssi: -60, peripheralId: UUID(), now: t0)
        XCTAssertEqual(app.peerCacheCountsForTesting.peers, 2)

        // 19 s later both are still inside the 20 s window: one missed advert must not drop a peer.
        app.refreshCrowdDisplay(now: t0.addingTimeInterval(19))
        XCTAssertEqual(app.peerCacheCountsForTesting.peers, 2, "Inside the window, nobody is dropped")

        // A minute later only `here` is still advertising.
        app.registerPeerForTesting(userId: here, name: "Here", rssi: -60, peripheralId: UUID(),
                                   now: t0.addingTimeInterval(60))
        app.refreshCrowdDisplay(now: t0.addingTimeInterval(60))

        XCTAssertEqual(app.discoveredPeers.map(\.userId), [here],
                       "A peer whose last advert is 60 s old must not still be listed as nearby")
        XCTAssertEqual(app.peerCacheCountsForTesting.trackers, 1,
                       "CAL-2 filter state must not outlive the peer")
    }

    // MARK: - F2 (leak, medium): per-peripheral state grew for the whole session

    /// Red on main (no seam and no prune): CoreBluetooth hands out a new `peripheral.identifier` every time a peer
    /// rotates its resolvable private address, and every one of those handles kept an entry in five dictionaries
    /// — including a strong `CBPeripheral` — until the app was killed.
    func testBug_peripheralStateIsPrunedAfterAddressRotation() throws {
        let manager = try makeBareManager(name: "TestPhone")
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        for index in 0..<50 {
            manager.recordPeripheralAdvertForTesting(peripheralId: UUID(), rssi: -40 - index, at: t0)
        }
        XCTAssertEqual(manager.peripheralStateCountsForTesting().rssi, 50)

        // Two hours of a festival later every one of those handles is gone from the air.
        manager.pruneStalePeripheralStateForTesting(now: t0.addingTimeInterval(2 * 3600))

        let counts = manager.peripheralStateCountsForTesting()
        XCTAssertEqual(counts.rssi, 0, "The RSSI cache must not keep every rotated address of the event")
        XCTAssertEqual(counts.seen, 0, "The per-peripheral log throttle must not keep them either")
        XCTAssertEqual(counts.attempts, 0)
    }

    // MARK: - F3 (leak, medium): half-reassembled frames were bounded only by 65 536 × connections

    /// Red on main **by assertion** (this one compiles against `main` unchanged): the assembly key is
    /// `(connectionId, frame_seq)` and `frame_seq` is 16 bits, so a central that keeps sending chunk 0 of a
    /// 255-chunk frame can park 65 536 `[UInt8: Data]` assemblies in memory for the full 10 s window.
    func testBug_chunkReassemblerBoundsInFlightAssemblies() {
        let reassembler = ChunkReassembler()
        let now = Date(timeIntervalSince1970: 1_700_000_000).timeIntervalSince1970

        for seq in 0..<4_000 {
            var chunk = Data()
            chunk.append(UInt8((seq >> 8) & 0xFF)) // frame_seq hi
            chunk.append(UInt8(seq & 0xFF))        // frame_seq lo
            chunk.append(0)                        // chunk_idx 0
            chunk.append(255)                      // chunk_count 255 → never completes
            chunk.append(contentsOf: [0xAA, 0xBB, 0xCC])
            _ = reassembler.ingest(chunk: chunk, connectionId: "central-A", now: now)
        }

        XCTAssertLessThanOrEqual(
            reassembler.pendingCount, 64,
            "A peer must not be able to grow the reassembly table without bound (see ChunkReassembler.maxInFlightAssemblies)"
        )
    }

    // MARK: - F4 (perf + memory, medium): the dedup seen-set was rewritten for every accepted frame

    /// Red on main (needs the `dedupPersistWriteCount` seam): `insertDedup` runs per accepted frame and each call
    /// queued a full atomic rewrite of the whole seen-set plus a dictionary copy of up to 4 096 entries.
    func testBug_dedupSnapshotIsNotRewrittenPerFrame() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-bughunt1-dedup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("dedup-seen-set.json")

        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let peer = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let now: UInt64 = 1_700_000_000
        let engine = RelayEngine(
            ownId: ownId,
            keyStore: try OrganizerKeyStore(),
            dedupStorageURL: url,
            initialNow: now
        )

        for index in 0..<40 {
            var msgId = Data(repeating: 0, count: 8)
            msgId[7] = UInt8(index)
            let frame = LinkUpFrame(
                type: .msg,
                flags: [],
                hopCount: 0,
                maxHops: BLEConstants.defaultMaxHops,
                msgId: msgId,
                createdAt: UInt32(now),
                ttlSec: 3_600,
                srcId: peer,
                dstId: ownId,
                hopTrace: [],
                payload: Data("hi".utf8)
            )
            let outcome = engine.receive(rawFrame: try frame.encode(), now: now)
            XCTAssertNotNil(outcome.deliveredFrame)
        }
        engine.flushDedupPersistence()

        XCTAssertLessThanOrEqual(
            engine.dedupPersistWriteCount, 3,
            "40 frames must not mean 40 whole-file rewrites of the dedup set"
        )
        // Coalescing must still land the last change on disk.
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
    }

    // MARK: - F8 (wrongness, low): a backward wall-clock jump froze the per-peer reconnect cooldown

    /// Red on main (needs the seam that lets a disconnect be stamped in the future): `evaluateKnownPeer` compared
    /// `Date().timeIntervalSince(lastDisconnect) < 10`, so after an NTP correction that moved the clock back the
    /// elapsed time went negative, the comparison stayed true, and every queued frame for that peer sat behind a
    /// cooldown that could not expire until the clock caught up. The patched gate only applies the cooldown to a
    /// non-negative elapsed time, i.e. to a measurement it can trust.
    func testBug_backwardClockJumpDoesNotTrapThePeerCooldown() throws {
        let manager = try makeBareManager(name: "TestPhone")
        let peerId = try XCTUnwrap(Data(hexString: "e5e5e5e5e5e5e5e5"))
        let peripheralId = UUID()
        manager.registerKnownPeerForTesting(
            peripheralId: peripheralId,
            identity: try PeerIdentity(userId: peerId, displayName: "Peer")
        )
        var queued: [OutboundWireFrame] = []
        manager.eligibleFramesProvider = { _ in queued }
        let msgId = try XCTUnwrap(Data(hexString: "0011223344556677"))
        queued = [OutboundWireFrame(msgId: msgId, wireData: Data(repeating: 0x42, count: 40))]

        // A disconnect stamped in the future is exactly what a backward clock jump looks like to the cooldown.
        manager.stampDisconnectForTesting(peerId: peerId, at: Date().addingTimeInterval(3_600))
        XCTAssertTrue(
            manager.canConnectKnownPeerForTesting(userId: peerId),
            "A clock that moved backwards must not keep the 10 s cooldown 'unexpired'"
        )
    }
}
