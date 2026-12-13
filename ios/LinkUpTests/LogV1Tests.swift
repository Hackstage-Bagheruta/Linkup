import Foundation
import XCTest
@testable import LinkUp

final class LogV1Tests: XCTestCase {
    private let requiredKeys: Set<String> = [
        "v", "ts_ms", "dev", "os", "ev",
        "msg_id", "type", "hop", "src", "dst", "peer", "detail"
    ]

    private func makeTempLogURL(name: String = UUID().uuidString) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("linkup-logv1-tests-\(name).jsonl")
    }

    private func readJSONLines(from url: URL) throws -> [[String: Any]] {
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.isEmpty || content.hasSuffix("\n"), "JSONL must be newline-terminated")
        let rawLines = content.split(separator: "\n", omittingEmptySubsequences: true)
        return try rawLines.map { line in
            let data = Data(line.utf8)
            let obj = try JSONSerialization.jsonObject(with: data, options: [])
            return try XCTUnwrap(obj as? [String: Any], "Line is not a JSON object: \(line)")
        }
    }

    // MARK: - 1. All Events Schema & Explicit Null Keys

    func testAllEventsSchemaAndExplicitNullKeys() throws {
        let url = makeTempLogURL(name: "all14")
        defer { try? FileManager.default.removeItem(at: url) }

        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let peerId = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let dstId = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let msgId = try XCTUnwrap(Data(hexString: "0102030405060708"))
        let receiptId = try XCTUnwrap(Data(hexString: "1112131415161718"))
        let bcastId = try XCTUnwrap(Data(hexString: "0b0b0b0b0b0b0b0b"))
        let orgSrcId = try XCTUnwrap(Data(hexString: "21fe31dfa154a261"))
        let ts: Int64 = 1_797_070_969_000

        let logger = EventLogger(deviceId: ownId, fileURL: url)

        let msgFrame = LinkUpFrame(
            type: .msg,
            flags: .needsReceipt,
            hopCount: 1,
            maxHops: 2,
            msgId: msgId,
            createdAt: 1_797_064_800,
            ttlSec: 3600,
            srcId: ownId,
            dstId: dstId,
            hopTrace: [peerId],
            payload: Data("hi C".utf8)
        )
        let receiptFrame = LinkUpFrame(
            type: .receipt,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: receiptId,
            createdAt: 1_797_064_805,
            ttlSec: 3600,
            srcId: dstId,
            dstId: ownId,
            hopTrace: [],
            payload: msgId
        )
        let bcastFrame = LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: bcastId,
            createdAt: 1_797_064_800,
            ttlSec: 1800,
            srcId: orgSrcId,
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: Data([0x01, 0x01]) + Data("Alert".utf8),
            signature: Data(repeating: 0xaa, count: 64)
        )

        // Emit all 14 LOG-v1 events plus the TE-0 addendum's relay_stats
        logger.logAdvStart(nowMs: ts)
        logger.logScanStart(nowMs: ts + 1)
        logger.logPeerSeen(peerId: peerId, rssi: -64, nowMs: ts + 2)
        logger.logGattConnect(peerId: peerId, mtu: 185, writeSize: 182, nowMs: ts + 3)
        logger.logGattDisconnect(peerId: peerId, reason: "normal", nowMs: ts + 4)
        logger.logTxFrame(
            msgId: msgId,
            type: "MSG",
            hop: 1,
            srcId: ownId,
            dstId: dstId,
            peerId: peerId,
            chunks: 4,
            maxHops: 2,
            nowMs: ts + 5
        )
        logger.logTxDone(
            msgId: msgId,
            type: "MSG",
            hop: 1,
            srcId: ownId,
            dstId: dstId,
            peerId: peerId,
            nowMs: ts + 6
        )
        logger.logRxFrame(byteCount: 50, frame: msgFrame, peerId: peerId, nowMs: ts + 7)
        logger.logDrop(reason: "duplicate", frame: msgFrame, peerId: peerId, nowMs: ts + 8)
        logger.logDeliver(frame: msgFrame, peerId: peerId, nowMs: ts + 9)
        logger.logRelayEnqueue(frame: msgFrame, peerId: peerId, nowMs: ts + 10)
        logger.logReceiptRx(frame: receiptFrame, peerId: peerId, nowMs: ts + 11)
        logger.logBcastVerify(frame: bcastFrame, ok: true, keyId: 1, peerId: peerId, nowMs: ts + 12)
        logger.logHLLEstimate(stage: "Main Stage", estimate: 142, nowMs: ts + 13)
        logger.logRelayStats(["policy": .string("baseline"), "tx_frames": .int(3)], nowMs: ts + 14)
        logger.logPairingPrompt(state: "shown", peerId: peerId, reqMsgId: msgId, nowMs: ts + 15)
        // PAIR-ACK (field bug fe31fd99): the two FRIEND_ACK delivery diagnostics, appended last so the
        // `allCases` order assertion below still walks the file in enum order.
        logger.logPairingAckQueued(
            msgId: msgId,
            peerId: peerId,
            context: LinkUpBLEManager.PairingDeliveryContext(
                hasIdentifiedLink: false,
                isTransportRunning: true,
                isBackgroundScanMode: false,
                activeSessions: 2
            ),
            windowSec: 30,
            nowMs: ts + 16
        )
        logger.logPairingAckTxPath(
            msgId: msgId,
            peerId: peerId,
            path: "identity-connect",
            hadIdentifiedLink: false,
            msSinceReq: 1_240,
            nowMs: ts + 17
        )
        logger.logRadarPlot(peerId: peerId, detail: ["halo_b": .string("le100"), "rssi_override": .bool(true)],
                            nowMs: ts + 18)
        // DEBUG-only events are appended in ENUM order (`uwb_sample` sits where the enum puts it, between radar_plot
        // and uwb_caps), because the assertion below walks `LogEventName.allCases`. UWB-GUIDED-TURN added the last
        // four; before that this test was one line short of `allCases` (uwb_sample was never written), so the
        // equality could not hold in a Debug build.
        logger.logUWBSample(distanceB: 214, hasDirection: false, ageMs: 0, nowMs: ts + 19)
        logger.logUWBCaps(detail: ["precise_distance": .bool(true)], nowMs: ts + 20)
        logger.logVelocitySample(buckets: ["speed_b": "1-1.5", "source": "pdr", "hdg_acc_b": "le20",
                                           "sigma_b": "le0.5"], nowMs: ts + 21)
        logger.logPromptStateChanged("turning", nowMs: ts + 22)
        logger.logTurnAccumulatedDeg(90, nowMs: ts + 23)
        logger.logArrowObtained(bearingDeg: 12, sigmaDeg: 9, travelM: 2.0, nowMs: ts + 24)
        logger.logArrowInvalidated(reason: "travelled", nowMs: ts + 25)
        logger.flush()

        let lines = try readJSONLines(from: url)
        XCTAssertEqual(lines.count, 26)

        let expectedEventNames = LogEventName.allCases.map(\.rawValue)
        XCTAssertEqual(lines.compactMap { $0["ev"] as? String }, expectedEventNames)

        // Validate common 12-key LOG-v1 envelope on every line
        for (idx, obj) in lines.enumerated() {
            XCTAssertEqual(Set(obj.keys), requiredKeys, "Line \(idx) missing or extra keys")
            XCTAssertEqual(obj["v"] as? Int, 1)
            XCTAssertEqual(obj["os"] as? String, "ios")
            XCTAssertEqual(obj["dev"] as? String, "a1a1a1a1a1a1a1a1")
            XCTAssertEqual((obj["ts_ms"] as? NSNumber)?.int64Value, ts + Int64(idx))
            XCTAssertNotNil(obj["detail"] as? [String: Any], "Line \(idx) detail must be a JSON object")
        }

        // Verify explicit JSON null on nullable keys for adv_start
        let adv = lines[0]
        XCTAssertTrue(adv["msg_id"] is NSNull)
        XCTAssertTrue(adv["type"] is NSNull)
        XCTAssertTrue(adv["hop"] is NSNull)
        XCTAssertTrue(adv["src"] is NSNull)
        XCTAssertTrue(adv["dst"] is NSNull)
        XCTAssertTrue(adv["peer"] is NSNull)
        XCTAssertTrue((adv["detail"] as? [String: Any])?.isEmpty == true)

        // Verify per-event detail schemas
        // OWN-VELOCITY: velocity_sample carries the four buckets and nothing else (no coordinates, no course).
        let velocityDetail = try XCTUnwrap(lines[20]["detail"] as? [String: Any])
        XCTAssertEqual(Set(velocityDetail.keys), ["speed_b", "source", "hdg_acc_b", "sigma_b"])
        XCTAssertTrue(lines[20]["peer"] is NSNull)
        XCTAssertEqual((lines[2]["detail"] as? [String: Any])?["rssi"] as? Int, -64)
        XCTAssertEqual(lines[2]["peer"] as? String, "b2b2b2b2b2b2b2b2")

        let connDetail = try XCTUnwrap(lines[3]["detail"] as? [String: Any])
        XCTAssertEqual(connDetail["mtu"] as? Int, 185)
        XCTAssertEqual(connDetail["w"] as? Int, 182)

        XCTAssertEqual((lines[4]["detail"] as? [String: Any])?["reason"] as? String, "normal")
        let txDetail = try XCTUnwrap(lines[5]["detail"] as? [String: Any])
        XCTAssertEqual(txDetail["chunks"] as? Int, 4)
        XCTAssertEqual(txDetail["max_hops"] as? Int, 2)
        XCTAssertEqual(lines[5]["type"] as? String, "MSG")
        XCTAssertEqual(lines[5]["hop"] as? Int, 1)

        XCTAssertTrue((lines[6]["detail"] as? [String: Any])?.isEmpty == true)
        XCTAssertEqual((lines[7]["detail"] as? [String: Any])?["bytes"] as? Int, 50)
        XCTAssertEqual((lines[8]["detail"] as? [String: Any])?["reason"] as? String, "duplicate")

        let deliverDetail = try XCTUnwrap(lines[9]["detail"] as? [String: Any])
        XCTAssertEqual(deliverDetail["hop_trace"] as? [String], ["b2b2b2b2b2b2b2b2"])

        let relayDetail = try XCTUnwrap(lines[10]["detail"] as? [String: Any])
        XCTAssertEqual(relayDetail["max_hops"] as? Int, 2)
        let relayTrace = relayDetail["hop_trace"] as? [String] ?? []
        XCTAssertFalse(relayTrace.contains("a1a1a1a1a1a1a1a1"))

        XCTAssertEqual(lines[11]["type"] as? String, "RECEIPT")
        let receiptDetail = try XCTUnwrap(lines[11]["detail"] as? [String: Any])
        XCTAssertEqual(receiptDetail["acked_msg_id"] as? String, "0102030405060708")
        XCTAssertEqual(receiptDetail["queue_pruned"] as? Bool, true)

        let bcastDetail = try XCTUnwrap(lines[12]["detail"] as? [String: Any])
        XCTAssertEqual(bcastDetail["ok"] as? Bool, true)
        XCTAssertEqual(bcastDetail["key_id"] as? Int, 1)
        XCTAssertEqual(lines[12]["type"] as? String, "BCAST")

        let hllDetail = try XCTUnwrap(lines[13]["detail"] as? [String: Any])
        XCTAssertEqual(hllDetail["stage"] as? String, "Main Stage")
        XCTAssertEqual(hllDetail["est"] as? Int, 142)

        // PAIR-ACK: the ACK delivery diagnostics (`pairing_ack_queued` / `pairing_ack_tx_path`).
        XCTAssertEqual(lines[16]["ev"] as? String, "pairing_ack_queued")
        XCTAssertEqual(lines[16]["type"] as? String, "FRIEND_ACK")
        let ackQueuedDetail = try XCTUnwrap(lines[16]["detail"] as? [String: Any])
        XCTAssertEqual(ackQueuedDetail["had_identified_link"] as? Bool, false)
        XCTAssertEqual(ackQueuedDetail["transport_running"] as? Bool, true)
        XCTAssertEqual(ackQueuedDetail["background_scan"] as? Bool, false)
        XCTAssertEqual(ackQueuedDetail["active_sessions"] as? Int, 2)
        XCTAssertEqual(ackQueuedDetail["free_slots"] as? Int, 2)
        XCTAssertEqual(ackQueuedDetail["window_s"] as? Int, 30)

        XCTAssertEqual(lines[17]["ev"] as? String, "pairing_ack_tx_path")
        XCTAssertEqual(lines[17]["msg_id"] as? String, "0102030405060708")
        let ackPathDetail = try XCTUnwrap(lines[17]["detail"] as? [String: Any])
        XCTAssertEqual(ackPathDetail["path"] as? String, "identity-connect")
        XCTAssertEqual(ackPathDetail["had_identified_link"] as? Bool, false)
        XCTAssertEqual(ackPathDetail["ms_since_req"] as? Int, 1_240)
    }

    // MARK: - 2. Ring Cap Trimming on Newline Boundary

    func testRingCapTrimmingPreservesValidJSONLines() throws {
        let url = makeTempLogURL(name: "ringcap")
        defer { try? FileManager.default.removeItem(at: url) }

        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let maxBytes = 1024
        let logger = EventLogger(deviceId: ownId, fileURL: url, maxBytes: maxBytes)

        for i in 0..<40 {
            logger.logHLLEstimate(stage: "Main Stage", estimate: i, nowMs: 1_797_070_969_000 + Int64(i))
        }
        logger.flush()

        let rawData = try Data(contentsOf: url)
        XCTAssertGreaterThan(rawData.count, 0)
        XCTAssertLessThanOrEqual(rawData.count, maxBytes)

        let lines = try readJSONLines(from: url)
        XCTAssertGreaterThan(lines.count, 0)
        XCTAssertLessThan(lines.count, 40)

        for obj in lines {
            XCTAssertEqual(Set(obj.keys), requiredKeys)
            XCTAssertEqual(obj["ev"] as? String, "hll_estimate")
        }

        // Newest event (est == 39) must be preserved
        let lastDetail = try XCTUnwrap(lines.last?["detail"] as? [String: Any])
        XCTAssertEqual(lastDetail["est"] as? Int, 39)
    }

    // MARK: - 3. Export File Creation & Clear

    func testClearAndExportFileURL() throws {
        let url = makeTempLogURL(name: "clear")
        defer { try? FileManager.default.removeItem(at: url) }

        let ownId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let logger = EventLogger(deviceId: ownId, fileURL: url)

        let exported = logger.exportFileURL()
        XCTAssertEqual(exported, url)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.path))
        XCTAssertEqual(logger.stats().lineCount, 0)

        logger.logAdvStart(nowMs: 1_797_070_969_000)
        logger.flush()
        XCTAssertEqual(logger.stats().lineCount, 1)
        XCTAssertGreaterThan(logger.stats().byteCount, 0)

        logger.clear()
        XCTAssertEqual(logger.stats().lineCount, 0)
        XCTAssertEqual(logger.stats().byteCount, 0)
        XCTAssertEqual(try Data(contentsOf: url).count, 0)
    }

    // MARK: - 4. RelayEngine Integration

    func testRelayEngineIntegrationEmitsLogV1Events() throws {
        let url = makeTempLogURL(name: "relay")
        defer { try? FileManager.default.removeItem(at: url) }

        // Load canonical fixtures/ble-v1.json via #filePath
        let fixturesURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("fixtures", isDirectory: true)
            .appendingPathComponent("ble-v1.json")

        let fixtureData = try Data(contentsOf: fixturesURL)
        let root = try XCTUnwrap(try JSONSerialization.jsonObject(with: fixtureData) as? [String: Any])
        let orgKeyObj = try XCTUnwrap(root["organizer_test_key"] as? [String: Any])
        let keyId = UInt8(try XCTUnwrap(orgKeyObj["key_id"] as? Int))
        let pkHex = try XCTUnwrap(orgKeyObj["public_key_hex"] as? String)
        let framesList = try XCTUnwrap(root["frames"] as? [[String: Any]])

        func frameHex(_ id: String) throws -> (Data, UInt64) {
            let item = try XCTUnwrap(framesList.first { ($0["id"] as? String) == id })
            let hex = try XCTUnwrap(item["hex"] as? String)
            let now = UInt64(try XCTUnwrap(item["now_unix_sec"] as? Int))
            return (try XCTUnwrap(Data(hexString: hex)), now)
        }

        let keyStore = try OrganizerKeyStore(keys: [
            try OrganizerKey(keyId: keyId, publicKeyHex: pkHex, label: "Test Org")
        ])

        // Receiver C: receives direct MSG (deliver), forged BCAST (bcast_verify ok=false + drop),
        // valid BCAST (bcast_verify ok=true + deliver + relay_enqueue)
        let idC = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let logger = EventLogger(deviceId: idC, fileURL: url)
        let engineC = RelayEngine(ownId: idC, keyStore: keyStore, eventLogger: logger)

        let (directRaw, directNow) = try frameHex("direct")
        _ = engineC.receive(rawFrame: directRaw, now: directNow, peerId: idA)

        let (forgedRaw, forgedNow) = try frameHex("forged_broadcast")
        _ = engineC.receive(rawFrame: forgedRaw, now: forgedNow, peerId: idA)

        let (validBcastRaw, bcastNow) = try frameHex("signed_broadcast")
        _ = engineC.receive(rawFrame: validBcastRaw, now: bcastNow, peerId: idA)
        logger.flush()

        // Receiver A: receives RECEIPT (receipt_rx + deliver)
        let loggerA = EventLogger(deviceId: idA, fileURL: url)
        let engineA = RelayEngine(ownId: idA, keyStore: keyStore, eventLogger: loggerA)
        let (receiptRaw, receiptNow) = try frameHex("receipt")
        _ = engineA.receive(rawFrame: receiptRaw, now: receiptNow, peerId: idC)
        loggerA.flush()

        let lines = try readJSONLines(from: url)
        let eventNames = lines.compactMap { $0["ev"] as? String }

        XCTAssertTrue(eventNames.contains("deliver"))
        XCTAssertTrue(eventNames.contains("relay_enqueue"))
        XCTAssertTrue(eventNames.contains("receipt_rx"))
        XCTAssertTrue(eventNames.contains("drop"))

        let bcastVerifies = lines.filter { ($0["ev"] as? String) == "bcast_verify" }
        XCTAssertEqual(bcastVerifies.count, 2)
        XCTAssertEqual((bcastVerifies[0]["detail"] as? [String: Any])?["ok"] as? Bool, false)
        XCTAssertEqual((bcastVerifies[1]["detail"] as? [String: Any])?["ok"] as? Bool, true)

        let relayEnqueues = lines.filter { ($0["ev"] as? String) == "relay_enqueue" }
        XCTAssertEqual(relayEnqueues.count, 1)
        let relayDetail = try XCTUnwrap(relayEnqueues[0]["detail"] as? [String: Any])
        XCTAssertEqual(relayDetail["max_hops"] as? Int, 2)
        let relayDev = try XCTUnwrap(relayEnqueues[0]["dev"] as? String)
        XCTAssertEqual(relayDev, "c3c3c3c3c3c3c3c3")
        XCTAssertFalse((relayDetail["hop_trace"] as? [String] ?? []).contains(relayDev))

        let receiptEvents = lines.filter { ($0["ev"] as? String) == "receipt_rx" }
        XCTAssertEqual(receiptEvents.count, 1)
        XCTAssertEqual(receiptEvents[0]["dev"] as? String, "a1a1a1a1a1a1a1a1")
        let receiptDetail = try XCTUnwrap(receiptEvents[0]["detail"] as? [String: Any])
        XCTAssertEqual(receiptDetail["acked_msg_id"] as? String, "0102030405060708")
        XCTAssertEqual(receiptDetail["queue_pruned"] as? Bool, true)

        let drops = lines.filter { ($0["ev"] as? String) == "drop" }
        XCTAssertEqual((drops.first?["detail"] as? [String: Any])?["reason"] as? String, "bad_signature")
    }
}
