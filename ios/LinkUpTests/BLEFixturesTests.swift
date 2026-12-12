import Foundation
import XCTest
@testable import LinkUp

final class BLEFixturesTests: XCTestCase {
    // MARK: - Fixture Schemas

    private struct BLEFixturesFile: Decodable {
        let specVersion: String
        let identityValueHex: String
        let organizerTestKey: OrganizerTestKeyFixture
        let frames: [FrameFixture]
        let sequences: [SequenceFixture]
        let chunkTransfers: [ChunkTransferFixture]

        enum CodingKeys: String, CodingKey {
            case specVersion = "spec_version"
            case identityValueHex = "identity_value_hex"
            case organizerTestKey = "organizer_test_key"
            case frames
            case sequences
            case chunkTransfers = "chunk_transfers"
        }
    }

    private struct OrganizerTestKeyFixture: Decodable {
        let keyId: UInt8
        let seedHex: String
        let publicKeyHex: String

        enum CodingKeys: String, CodingKey {
            case keyId = "key_id"
            case seedHex = "seed_hex"
            case publicKeyHex = "public_key_hex"
        }
    }

    private struct FrameFixture: Decodable {
        let id: String
        let hex: String
        let nowUnixSec: UInt64
        let receiverId: String
        let seenMessageIds: [String]
        let expected: String

        enum CodingKeys: String, CodingKey {
            case id
            case hex
            case nowUnixSec = "now_unix_sec"
            case receiverId = "receiver_id"
            case seenMessageIds = "seen_message_ids"
            case expected
        }
    }

    private struct SequenceFixture: Decodable {
        let id: String
        let frames: [String]
    }

    private struct ChunkTransferFixture: Decodable {
        let frame: String
        let mtu: Int
        let frameSeq: UInt16
        let chunksHex: [String]

        enum CodingKeys: String, CodingKey {
            case frame
            case mtu
            case frameSeq = "frame_seq"
            case chunksHex = "chunks_hex"
        }
    }

    // MARK: - Fixture Loading Helpers

    private var fixturesDirectoryURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/BLEFixturesTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("fixtures", isDirectory: true)
    }

    private func loadBLEFixtures() throws -> BLEFixturesFile {
        let url = fixturesDirectoryURL.appendingPathComponent("ble-v1.json")
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(BLEFixturesFile.self, from: data)
    }

    private func makeTestKeyStore(from fixtures: BLEFixturesFile) throws -> OrganizerKeyStore {
        let key = try OrganizerKey(
            keyId: fixtures.organizerTestKey.keyId,
            publicKeyHex: fixtures.organizerTestKey.publicKeyHex,
            label: "Festival Organizer Test Key"
        )
        return try OrganizerKeyStore(keys: [key])
    }

    // MARK: - 1. Identity & QR Fixtures (§3.2, §8, §9.6)

    func testIdentityValueFixture() throws {
        let fixtures = try loadBLEFixtures()
        let rawIdentity = try XCTUnwrap(Data(hexString: fixtures.identityValueHex))

        let decoded = try PeerIdentity.decode(rawIdentity)
        XCTAssertEqual(decoded.userId.hexString, "a1a1a1a1a1a1a1a1")
        XCTAssertEqual(decoded.displayName, "Alex!")
        XCTAssertEqual(decoded.encode().hexString, fixtures.identityValueHex)
    }

    func testDisplayNameUTF8CodePointTruncation() throws {
        // 9 four-byte emoji = 36 bytes -> truncates to 8 emoji = 32 bytes without splitting a scalar
        let emojis = String(repeating: "🎵", count: 9)
        let truncated = PeerIdentity.truncateDisplayName(emojis)
        XCTAssertEqual(truncated.utf8.count, 32)
        XCTAssertEqual(truncated, String(repeating: "🎵", count: 8))

        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let identity = try PeerIdentity(userId: userId, displayName: emojis)
        XCTAssertEqual(identity.displayName.utf8.count, 32)
    }

    func testQRPayloadRFC3986AndVersionRejection() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let pairURI = QRPayload.pair(userId: userId, displayName: "Alex!").encodeURI()
        XCTAssertEqual(pairURI, "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21")
        XCTAssertEqual(try QRPayload.decodeURI(pairURI), .pair(userId: userId, displayName: "Alex!"))

        // Space MUST be %20, never '+'
        let spaceURI = QRPayload.pair(userId: userId, displayName: "Main Stage").encodeURI()
        XCTAssertTrue(spaceURI.contains("Main%20Stage"))
        XCTAssertFalse(spaceURI.contains("+"))
        XCTAssertEqual(try QRPayload.decodeURI(spaceURI), .pair(userId: userId, displayName: "Main Stage"))

        // Organizer QR round-trip
        let fixtures = try loadBLEFixtures()
        let pk = try XCTUnwrap(Data(hexString: fixtures.organizerTestKey.publicKeyHex))
        let orgURI = QRPayload.organizer(keyId: 1, publicKey: pk, label: "Stage Ops").encodeURI()
        XCTAssertTrue(orgURI.contains("Stage%20Ops"))
        XCTAssertEqual(try QRPayload.decodeURI(orgURI), .organizer(keyId: 1, publicKey: pk, label: "Stage Ops"))

        // Unknown version MUST be rejected
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion("2"))
        }
    }

    // MARK: - 2. All Canonical Frames (fixtures/ble-v1.json)

    func testAllCanonicalFrames() throws {
        let fixtures = try loadBLEFixtures()
        XCTAssertFalse(fixtures.frames.isEmpty)

        var framesById = [String: FrameFixture]()
        for item in fixtures.frames {
            framesById[item.id] = item
        }

        for item in fixtures.frames {
            let keyStore = try makeTestKeyStore(from: fixtures)
            let receiverId = try XCTUnwrap(Data(hexString: item.receiverId))
            let engine = RelayEngine(ownId: receiverId, keyStore: keyStore)

            if !item.seenMessageIds.isEmpty {
                let seenIds = try item.seenMessageIds.map { try XCTUnwrap(Data(hexString: $0)) }
                engine.seedSeenMessageIds(seenIds, expiresAt: item.nowUnixSec + 3600)
            }

            let raw = try XCTUnwrap(Data(hexString: item.hex), "Invalid hex in fixture \(item.id)")
            let outcome = engine.receive(rawFrame: raw, now: item.nowUnixSec)

            XCTAssertEqual(
                outcome.fixtureExpectedString,
                item.expected,
                "Fixture '\(item.id)' mismatch: got \(outcome.fixtureExpectedString), expected \(item.expected)"
            )

            // Additional semantic checks for key positive fixtures
            switch item.id {
            case "direct":
                if case let .deliver(frame, receipt) = outcome {
                    XCTAssertEqual(frame.messageText, "hi C")
                    XCTAssertNotNil(receipt)
                    XCTAssertEqual(receipt?.type, .receipt)
                    XCTAssertEqual(receipt?.dstId, frame.srcId)
                    XCTAssertEqual(receipt?.receiptAcknowledgedMsgId, frame.msgId)
                } else {
                    XCTFail("Expected .deliver for 'direct'")
                }

            case "direct_at_relay":
                if case let .relay(relayed) = outcome {
                    let expectedOneHopHex = try XCTUnwrap(framesById["one_hop"]?.hex)
                    XCTAssertEqual(try relayed.encode().hexString, expectedOneHopHex)
                } else {
                    XCTFail("Expected .relay for 'direct_at_relay'")
                }

            case "one_hop":
                if case let .deliver(frame, _) = outcome {
                    let alexId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
                    let display = frame.hopTraceDisplay(ownId: receiverId) { id in
                        id == alexId ? "Alex" : nil
                    }
                    XCTAssertEqual(display, "Alex → b2b2b2b2 → me")
                } else {
                    XCTFail("Expected .deliver for 'one_hop'")
                }

            case "signed_broadcast":
                if case let .deliverAndRelay(frame, _) = outcome {
                    let expectedRelayedHex = try XCTUnwrap(framesById["relayed_broadcast"]?.hex)
                    let relayB = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
                    let relayedByB = try frame.relayed(by: relayB)
                    XCTAssertEqual(try relayedByB.encode().hexString, expectedRelayedHex)
                } else {
                    XCTFail("Expected .deliverAndRelay for 'signed_broadcast'")
                }

            default:
                break
            }
        }
    }

    // MARK: - 3. Forged-Then-Real Dedup Non-Poisoning Sequence (§6.1 steps 3–5)

    func testForgedThenRealSequence() throws {
        let fixtures = try loadBLEFixtures()
        let framesById = Dictionary(uniqueKeysWithValues: fixtures.frames.map { ($0.id, $0) })

        let sequence = try XCTUnwrap(fixtures.sequences.first { $0.id == "forged_then_real" })
        XCTAssertEqual(sequence.frames, ["forged_broadcast", "signed_broadcast"])

        let forgedFixture = try XCTUnwrap(framesById["forged_broadcast"])
        let realFixture = try XCTUnwrap(framesById["signed_broadcast"])

        let keyStore = try makeTestKeyStore(from: fixtures)
        let receiverId = try XCTUnwrap(Data(hexString: forgedFixture.receiverId))
        let engine = RelayEngine(ownId: receiverId, keyStore: keyStore)

        let forgedRaw = try XCTUnwrap(Data(hexString: forgedFixture.hex))
        let firstOutcome = engine.receive(rawFrame: forgedRaw, now: forgedFixture.nowUnixSec)
        XCTAssertEqual(firstOutcome.fixtureExpectedString, "drop:bad_signature")
        XCTAssertEqual(engine.dedupCount, 0, "Forged broadcast must NOT poison dedup seen-set")

        let realRaw = try XCTUnwrap(Data(hexString: realFixture.hex))
        let secondOutcome = engine.receive(rawFrame: realRaw, now: realFixture.nowUnixSec)
        XCTAssertEqual(secondOutcome.fixtureExpectedString, "deliver_and_relay")
        XCTAssertEqual(engine.dedupCount, 1)
    }

    // MARK: - 4. Chunk Transfers at MTU 23 (§4, §9.7)

    func testChunkTransfersAtMTU23() throws {
        let fixtures = try loadBLEFixtures()
        let framesById = Dictionary(uniqueKeysWithValues: fixtures.frames.map { ($0.id, $0) })

        XCTAssertEqual(fixtures.chunkTransfers.count, 2)

        for transfer in fixtures.chunkTransfers {
            let frameFixture = try XCTUnwrap(framesById[transfer.frame])
            let rawFrame = try XCTUnwrap(Data(hexString: frameFixture.hex))
            let writeSize = transfer.mtu - 3

            // Encode chunks and verify exact byte-for-byte match
            let encodedChunks = try ChunkEncoder.chunk(
                frame: rawFrame,
                frameSeq: transfer.frameSeq,
                writeSize: writeSize
            )
            XCTAssertEqual(
                encodedChunks.map(\.hexString),
                transfer.chunksHex,
                "Chunk encoding mismatch for '\(transfer.frame)'"
            )

            // Reassemble chunks
            let reassembler = ChunkReassembler()
            var finalResult: ChunkIngestResult = .incomplete
            for (idx, chunk) in encodedChunks.enumerated() {
                let result = reassembler.ingest(chunk: chunk, connectionId: "conn-1", now: 1_000)
                if idx < encodedChunks.count - 1 {
                    XCTAssertEqual(result, .incomplete)
                } else {
                    finalResult = result
                }
            }

            if transfer.frame == "oversized" {
                XCTAssertEqual(finalResult, .dropped(.oversizedFrame))
            } else {
                XCTAssertEqual(finalResult, .complete(rawFrame))
            }
            XCTAssertEqual(reassembler.pendingCount, 0)
        }
    }

    func testChunkReassemblerEdgeCases() throws {
        let reassembler = ChunkReassembler()

        // < 5 bytes dropped
        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x01, 0x00, 0x01]), connectionId: "c1", now: 10),
            .dropped(.chunkTooShort)
        )

        // chunk_idx >= chunk_count dropped
        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x01, 0x02, 0x02, 0xAA]), connectionId: "c1", now: 10),
            .dropped(.chunkIndexOutOfBounds)
        )

        // chunk_count mismatch discards frame_seq
        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x02, 0x00, 0x02, 0xAA]), connectionId: "c1", now: 10),
            .incomplete
        )
        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x02, 0x01, 0x03, 0xBB]), connectionId: "c1", now: 11),
            .dropped(.chunkCountMismatch)
        )
        XCTAssertEqual(reassembler.pendingCount, 0)

        // 10s expiry & disconnect cleanup
        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x03, 0x00, 0x02, 0xAA]), connectionId: "c1", now: 100),
            .incomplete
        )
        XCTAssertEqual(reassembler.pendingCount, 1)
        reassembler.pruneExpired(now: 111)
        XCTAssertEqual(reassembler.pendingCount, 0)

        XCTAssertEqual(
            reassembler.ingest(chunk: Data([0x00, 0x04, 0x00, 0x02, 0xAA]), connectionId: "c2", now: 200),
            .incomplete
        )
        reassembler.handleDisconnect(connectionId: "c2")
        XCTAssertEqual(reassembler.pendingCount, 0)
    }

    // MARK: - 5. Widget Seed Decoding (fixtures/widget-seed.json)

    func testWidgetSeedDecoding() throws {
        let url = fixturesDirectoryURL.appendingPathComponent("widget-seed.json")
        let data = try Data(contentsOf: url)
        let seed = try JSONDecoder().decode(WidgetSeed.self, from: data)

        XCTAssertEqual(seed.stages.count, 2)
        XCTAssertEqual(seed.stages[0].stage, "Main Stage")
        XCTAssertEqual(seed.stages[0].act, "Signal Coast")
        XCTAssertNil(seed.stages[0].next)
        XCTAssertEqual(seed.stages[0].queueMin, 12)
        XCTAssertEqual(seed.stages[0].crowd, 3)
        XCTAssertTrue(seed.stages[0].isValid)

        XCTAssertEqual(seed.stages[1].stage, "Garden Stage")
        XCTAssertEqual(seed.stages[1].act, "Night Bloom")
        XCTAssertEqual(seed.stages[1].queueMin, 3)
        XCTAssertEqual(seed.stages[1].crowd, 1)
        XCTAssertTrue(seed.stages[1].isValid)
    }

    // MARK: - 6. Outbound Queue Eligibility, Priority & Receipt Eviction (§6.2)

    func testOutboundQueueRules() throws {
        let idA = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let idB = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let idC = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let idD = try XCTUnwrap(Data(hexString: "d4d4d4d4d4d4d4d4"))

        let engine = RelayEngine(ownId: idA, keyStore: try OrganizerKeyStore())
        let now: UInt64 = 1_797_064_800

        let msgToC = LinkUpFrame(
            type: .msg,
            flags: .needsReceipt,
            msgId: try XCTUnwrap(Data(hexString: "0102030405060708")),
            createdAt: UInt32(now),
            ttlSec: 3600,
            srcId: idA,
            dstId: idC,
            payload: Data("to C".utf8)
        )
        let msgToB = LinkUpFrame(
            type: .msg,
            flags: .needsReceipt,
            msgId: try XCTUnwrap(Data(hexString: "090a0b0c0d0e0f10")),
            createdAt: UInt32(now),
            ttlSec: 3600,
            srcId: idA,
            dstId: idB,
            payload: Data("to B".utf8)
        )

        engine.originate(msgToC, now: now)
        engine.originate(msgToB, now: now)

        // Direct frame to B MUST be prioritized before relayed frame to C
        let forB = engine.eligibleFrames(for: idB, now: now)
        XCTAssertEqual(forB.map(\.msgId), [msgToB.msgId, msgToC.msgId])

        // Mark msgToB sent to B -> no longer eligible for B, still eligible for D
        engine.markSent(msgId: msgToB.msgId, to: idB)
        XCTAssertEqual(engine.eligibleFrames(for: idB, now: now).map(\.msgId), [msgToC.msgId])
        XCTAssertEqual(engine.eligibleFrames(for: idD, now: now).count, 2)

        // Receiving a RECEIPT for msgToC removes msgToC from the outbound queue
        let receipt = LinkUpFrame(
            type: .receipt,
            flags: [],
            msgId: try XCTUnwrap(Data(hexString: "1112131415161718")),
            createdAt: UInt32(now + 5),
            ttlSec: 3600,
            srcId: idC,
            dstId: idA,
            payload: msgToC.msgId
        )
        let receiptOutcome = engine.receive(rawFrame: try receipt.encode(), now: now + 5)
        XCTAssertEqual(receiptOutcome.fixtureExpectedString, "deliver")
        XCTAssertTrue(engine.eligibleFrames(for: idB, now: now + 5).isEmpty)
    }
}
