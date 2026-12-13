import Foundation
import XCTest
@testable import LinkUp

final class DedupPersistenceTests: XCTestCase {
    // MARK: - Helpers

    private func makeTempURL(prefix: String, ext: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString).\(ext)")
    }

    private func loadCanonicalFixtures() throws -> (keyStore: OrganizerKeyStore, frames: [String: (Data, UInt64, Data)]) {
        let fixturesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("ble-v1.json")

        let data = try Data(contentsOf: fixturesURL)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let orgKeyObj = try XCTUnwrap(root["organizer_test_key"] as? [String: Any])
        let keyId = UInt8(try XCTUnwrap(orgKeyObj["key_id"] as? Int))
        let pkHex = try XCTUnwrap(orgKeyObj["public_key_hex"] as? String)
        let keyStore = try OrganizerKeyStore(keys: [
            try OrganizerKey(keyId: keyId, publicKeyHex: pkHex, label: "Test Org")
        ])

        let rawFrames = try XCTUnwrap(root["frames"] as? [[String: Any]])
        var parsed: [String: (Data, UInt64, Data)] = [:]
        for item in rawFrames {
            let id = try XCTUnwrap(item["id"] as? String)
            let hex = try XCTUnwrap(item["hex"] as? String)
            let now = UInt64(try XCTUnwrap(item["now_unix_sec"] as? Int))
            let receiverHex = try XCTUnwrap(item["receiver_id"] as? String)
            let raw = try XCTUnwrap(Data(hexString: hex))
            let receiverId = try XCTUnwrap(Data(hexString: receiverHex))
            parsed[id] = (raw, now, receiverId)
        }
        return (keyStore, parsed)
    }

    private func readJSONLines(from url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        let rawLines = content.split(separator: "\n", omittingEmptySubsequences: true)
        return try rawLines.map { line in
            let obj = try JSONSerialization.jsonObject(with: Data(line.utf8), options: [])
            return try XCTUnwrap(obj as? [String: Any])
        }
    }

    // MARK: - 1. Restart Drops Duplicate MSG & Logs reason=duplicate (Bug #782 / F4-04)

    func testRestartDropsDuplicateDirectMessageAndLogsDuplicate() throws {
        let dedupURL = makeTempURL(prefix: "linkup-dedup-direct", ext: "json")
        let logURL1 = makeTempURL(prefix: "linkup-dedup-log1", ext: "jsonl")
        let logURL2 = makeTempURL(prefix: "linkup-dedup-log2", ext: "jsonl")
        defer {
            try? FileManager.default.removeItem(at: dedupURL)
            try? FileManager.default.removeItem(at: logURL1)
            try? FileManager.default.removeItem(at: logURL2)
        }

        let (keyStore, frames) = try loadCanonicalFixtures()
        let (directRaw, directNow, idC) = try XCTUnwrap(frames["direct"])
        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))

        // Session 1: receive canonical direct MSG -> delivered and persisted
        do {
            let logger1 = EventLogger(deviceId: idC, fileURL: logURL1)
            let engine1 = RelayEngine(
                ownId: idC,
                keyStore: keyStore,
                eventLogger: logger1,
                dedupStorageURL: dedupURL
            )
            let firstOutcome = engine1.receive(rawFrame: directRaw, now: directNow, peerId: idA)
            XCTAssertEqual(firstOutcome.fixtureExpectedString, "deliver")
            XCTAssertNotNil(firstOutcome.deliveredFrame)
            engine1.flushDedupPersistence()
            logger1.flush()
        }

        XCTAssertTrue(FileManager.default.fileExists(atPath: dedupURL.path))

        // Session 2 (simulated app restart): same frame must be dropped as duplicate with 0 re-deliveries
        let logger2 = EventLogger(deviceId: idC, fileURL: logURL2)
        let engine2 = RelayEngine(
            ownId: idC,
            keyStore: keyStore,
            eventLogger: logger2,
            dedupStorageURL: dedupURL
        )
        let secondOutcome = engine2.receive(rawFrame: directRaw, now: directNow + 1, peerId: idA)
        XCTAssertEqual(secondOutcome, .drop(.duplicate))
        XCTAssertNil(secondOutcome.deliveredFrame)
        logger2.flush()

        let lines = try readJSONLines(from: logURL2)
        let deliverEvents = lines.filter { ($0["ev"] as? String) == "deliver" }
        XCTAssertEqual(deliverEvents.count, 0, "Restarted engine must not re-deliver persisted msg_id")

        let dropEvents = lines.filter { ($0["ev"] as? String) == "drop" }
        XCTAssertEqual(dropEvents.count, 1)
        XCTAssertEqual((dropEvents[0]["detail"] as? [String: Any])?["reason"] as? String, "duplicate")
    }

    // MARK: - 2. Restart Drops Duplicate Signed Broadcast

    func testRestartDropsDuplicateBroadcast() throws {
        let dedupURL = makeTempURL(prefix: "linkup-dedup-bcast", ext: "json")
        defer { try? FileManager.default.removeItem(at: dedupURL) }

        let (keyStore, frames) = try loadCanonicalFixtures()
        let (bcastRaw, bcastNow, idC) = try XCTUnwrap(frames["signed_broadcast"])

        do {
            let engine1 = RelayEngine(
                ownId: idC,
                keyStore: keyStore,
                dedupStorageURL: dedupURL
            )
            let outcome1 = engine1.receive(rawFrame: bcastRaw, now: bcastNow)
            XCTAssertEqual(outcome1.fixtureExpectedString, "deliver_and_relay")
            engine1.flushDedupPersistence()
        }

        let engine2 = RelayEngine(
            ownId: idC,
            keyStore: keyStore,
            dedupStorageURL: dedupURL
        )
        let outcome2 = engine2.receive(rawFrame: bcastRaw, now: bcastNow + 5)
        XCTAssertEqual(outcome2, .drop(.duplicate))
    }

    // MARK: - 3. TTL Expiry Pruned Across Restart

    func testTTLExpiryPrunedAcrossRestart() throws {
        let dedupURL = makeTempURL(prefix: "linkup-dedup-ttl", ext: "json")
        defer { try? FileManager.default.removeItem(at: dedupURL) }

        let (keyStore, frames) = try loadCanonicalFixtures()
        let (directRaw, directNow, idC) = try XCTUnwrap(frames["direct"])
        let decoded = try LinkUpFrame.decode(directRaw)
        let dedupExpiry = decoded.expiresAt + BLEConstants.clockSkewSec

        do {
            let engine1 = RelayEngine(
                ownId: idC,
                keyStore: keyStore,
                dedupStorageURL: dedupURL
            )
            let outcome = engine1.receive(rawFrame: directRaw, now: directNow)
            XCTAssertEqual(outcome.fixtureExpectedString, "deliver")
            // 2 entries: the received MSG + the emitted RECEIPT
            XCTAssertEqual(engine1.dedupCount, 2)
            engine1.flushDedupPersistence()
        }

        // Restart well past dedup expiry (`created_at + ttl_sec + 300`)
        let expiredNow = dedupExpiry + 10
        let engine2 = RelayEngine(
            ownId: idC,
            keyStore: keyStore,
            dedupStorageURL: dedupURL,
            initialNow: expiredNow
        )
        XCTAssertEqual(engine2.dedupCount, 0, "Expired persisted dedup entries must be pruned at init")
        XCTAssertFalse(engine2.isSeen(msgId: decoded.msgId, now: expiredNow))
        engine2.flushDedupPersistence()

        // Verify persisted file was cleaned up as well
        let persistedData = try Data(contentsOf: dedupURL)
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: persistedData) as? [String: Any])
        let entries = try XCTUnwrap(json["entries"] as? [String: Any])
        XCTAssertTrue(entries.isEmpty)
    }

    // MARK: - 4. Bounded Cap (4096) Enforced Across Restart

    func testBoundedCap4096EnforcedAcrossRestart() throws {
        let dedupURL = makeTempURL(prefix: "linkup-dedup-cap", ext: "json")
        defer { try? FileManager.default.removeItem(at: dedupURL) }

        let idC = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let keyStore = try OrganizerKeyStore()
        let totalToInsert = BLEConstants.dedupCap + 100
        let baseExpiry: UInt64 = 2_000_000_000

        func makeMsgId(_ index: Int) -> Data {
            var value = UInt64(index + 1).bigEndian
            return withUnsafeBytes(of: &value) { Data($0) }
        }

        do {
            let engine1 = RelayEngine(
                ownId: idC,
                keyStore: keyStore,
                dedupStorageURL: dedupURL
            )
            let batch: [(msgId: Data, expiresAt: UInt64)] = (0..<totalToInsert).map { i in
                (makeMsgId(i), baseExpiry + UInt64(i))
            }
            engine1.seedSeenEntries(batch)
            XCTAssertEqual(engine1.dedupCount, BLEConstants.dedupCap)
            engine1.flushDedupPersistence()
        }

        let engine2 = RelayEngine(
            ownId: idC,
            keyStore: keyStore,
            dedupStorageURL: dedupURL,
            initialNow: baseExpiry - 1
        )
        XCTAssertEqual(engine2.dedupCount, BLEConstants.dedupCap)

        // Earliest 100 entries (0..<100) must have been evicted
        for i in 0..<100 {
            XCTAssertFalse(
                engine2.isSeen(msgId: makeMsgId(i), now: baseExpiry - 1),
                "Earliest-expiring entry \(i) should have been evicted"
            )
        }
        // Latest 4096 entries (100..<totalToInsert) must survive restart
        XCTAssertTrue(engine2.isSeen(msgId: makeMsgId(100), now: baseExpiry - 1))
        XCTAssertTrue(engine2.isSeen(msgId: makeMsgId(totalToInsert - 1), now: baseExpiry - 1))
    }

    // MARK: - 5. Originated Frames Also Persist Across Restart

    func testOriginatedFramePersistsAcrossRestart() throws {
        let dedupURL = makeTempURL(prefix: "linkup-dedup-orig", ext: "json")
        defer { try? FileManager.default.removeItem(at: dedupURL) }

        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let idB = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let keyStore = try OrganizerKeyStore()
        let now: UInt32 = 1_797_064_800

        let encodedWire: Data
        do {
            let engine1 = RelayEngine(
                ownId: idA,
                keyStore: keyStore,
                dedupStorageURL: dedupURL
            )
            let originated = try XCTUnwrap(
                engine1.originateMessage(to: idB, text: "hello after restart", now: now)
            )
            encodedWire = try originated.encode()
            engine1.flushDedupPersistence()
        }

        // After restart, receiving our own originated frame echoed back must be dropped as duplicate
        let engine2 = RelayEngine(
            ownId: idA,
            keyStore: keyStore,
            dedupStorageURL: dedupURL
        )
        let outcome = engine2.receive(rawFrame: encodedWire, now: UInt64(now) + 2)
        XCTAssertEqual(outcome, .drop(.duplicate))
    }
}
