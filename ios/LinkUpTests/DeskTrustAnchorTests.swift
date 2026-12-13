import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// ANNOUNCE-KEY: the iOS half of the desk trust anchor.
///
/// Same bytes as the Android suite and the node suite: `fixtures/org/desk_frame.debug.json`
///   - `sample_frame`: 183 B organizer BCAST (38 + 81 + 64) — the geometry of the live desk frame
///     `2ade93b8bb642440` (docs/ops/ORG-DESK-QA.md §4.4) — signed by `fixtures/org/desk_key.debug.json#test_key`;
///   - `live_capture`: the REAL 51-byte prefix of that frame, signature absent.
///
/// What is under test is the trust predicate, not the fixture: a store holding the desk key verifies the
/// frame and rejects one flipped byte; a store holding the demo key fails on the src_id binding; an empty
/// (release) store drops the frame before any crypto runs.
final class DeskTrustAnchorTests: XCTestCase {

    private let demoPublicKeyHex = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

    // MARK: - Fixtures

    private var repoRoot: URL {
        // #filePath = <repo>/ios/LinkUpTests/DeskTrustAnchorTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func json(_ relativePath: String) throws -> [String: Any] {
        let url = repoRoot.appendingPathComponent(relativePath)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func keyFixtureBlock() throws -> [String: Any] {
        try XCTUnwrap(try json("fixtures/org/desk_key.debug.json")["test_key"] as? [String: Any])
    }

    private func frameFixtureBlock(_ name: String) throws -> [String: Any] {
        try XCTUnwrap(try json("fixtures/org/desk_frame.debug.json")[name] as? [String: Any])
    }

    private struct TestKey {
        let keyId: UInt8
        let publicKey: Data
        let seed: Data
        let label: String
        /// src_id = SHA-256(pk)[0..8] (SPEC §7.1), the same rule as `OrganizerKey.expectedSourceId`.
        var expectedSourceId: Data { Data(SHA256.hash(data: publicKey).prefix(8)) }
    }

    private func testKey() throws -> TestKey {
        let block = try keyFixtureBlock()
        let keyId = try XCTUnwrap(block["key_id"] as? Int)
        return TestKey(
            keyId: UInt8(keyId),
            publicKey: try XCTUnwrap(Data(hexString: try XCTUnwrap(block["pk_hex"] as? String))),
            seed: try XCTUnwrap(Data(hexString: try XCTUnwrap(block["seed_hex"] as? String))),
            label: try XCTUnwrap(block["label"] as? String)
        )
    }

    private func sampleHex() throws -> String {
        try XCTUnwrap(try frameFixtureBlock("sample_frame")["hex"] as? String)
    }

    private func sampleText() throws -> String {
        try XCTUnwrap(try frameFixtureBlock("sample_frame")["text"] as? String)
    }

    private func liveCapture() throws -> Data {
        try XCTUnwrap(Data(hexString: try XCTUnwrap(try frameFixtureBlock("live_capture")["hex"] as? String)))
    }

    private func trustedStore(_ key: TestKey) throws -> OrganizerKeyStore {
        try OrganizerKeyStore(keys: [try OrganizerKey(keyId: key.keyId, publicKey: key.publicKey, label: key.label)])
    }

    // MARK: - Tests

    func testDebugAnchorThatHoldsTheDeskKeyVerifiesTheFrame() throws {
        let key = try testKey()
        let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: sampleHex())))
        XCTAssertEqual(frame.type, .bcast)
        XCTAssertEqual(frame.hopCount, 0, "organizer-originated broadcast")
        XCTAssertEqual(frame.broadcastPayload?.keyId, key.keyId, "key_id sits at payload[0]")
        XCTAssertEqual(frame.payload.count, 81, "payload_len sits at header offset 36")
        XCTAssertEqual(frame.srcId, key.expectedSourceId, "src_id == SHA-256(pk)[0..8]")

        let verdict = try trustedStore(key).verify(frame: frame)
        guard case let .valid(trusted) = verdict else {
            return XCTFail("a store holding the desk key must verify the desk frame, got \(verdict)")
        }
        XCTAssertEqual(trusted.keyId, key.keyId)
        XCTAssertEqual(frame.broadcastPayload?.alertText, try sampleText())
    }

    func testOneTamperedPayloadByteIsRejected() throws {
        let key = try testKey()
        var bytes = [UInt8](try XCTUnwrap(Data(hexString: sampleHex())))
        bytes[40] ^= 0x01 // payload[2]: the frame still decodes, Ed25519 must fail
        let frame = try LinkUpFrame.decode(Data(bytes))
        XCTAssertEqual(try trustedStore(key).verify(frame: frame), .badSignature)
    }

    func testDemoKeyAloneFailsOnSrcIdNotOnTheSignature() throws {
        // The live desk's own shape: key_id 1, signed by a key that is not the demo key.
        let key = try testKey()
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: key.seed)
        var payload = Data([0x01, 0x01]) // key_id 1, kind ALERT
        payload.append(try XCTUnwrap(try sampleText().data(using: .utf8)))
        let unsigned = LinkUpFrame(
            type: .bcast,
            msgId: try XCTUnwrap(Data(hexString: "2ade93b8bb642440")),
            createdAt: 1_797_132_047,
            ttlSec: 1800,
            srcId: key.expectedSourceId,
            dstId: Data(repeating: 0xFF, count: BLEConstants.userIdLength),
            payload: payload
        )
        let signed = LinkUpFrame(
            type: .bcast,
            msgId: unsigned.msgId,
            createdAt: unsigned.createdAt,
            ttlSec: unsigned.ttlSec,
            srcId: unsigned.srcId,
            dstId: unsigned.dstId,
            payload: unsigned.payload,
            signature: try privateKey.signature(for: unsigned.signedBytes())
        )

        let demoOnly = try OrganizerKeyStore(keys: [
            try OrganizerKey(keyId: 1, publicKeyHex: demoPublicKeyHex, label: "Demo Organizer Test Key 1 (debug only)"),
        ])
        XCTAssertEqual(demoOnly.verify(frame: signed), .organizerSourceMismatch,
                       "a demo-key phone must fail the src_id binding first, never report a bad signature")
        XCTAssertEqual(try OrganizerKeyStore().verify(frame: signed), .unknownKey(1),
                       "an empty (release) store drops the frame before any crypto")
    }

    func testTheRealTruncatedCaptureNeverVerifies() throws {
        let capture = try liveCapture()
        XCTAssertEqual(capture.count, 51, "the capture is 51 of 183 bytes")
        XCTAssertEqual(capture[0], 0x01)
        XCTAssertEqual(capture[1], 0x03)
        XCTAssertEqual((UInt16(capture[36]) << 8) | UInt16(capture[37]), 81,
                       "the header still claims an 81-byte payload")
        XCTAssertThrowsError(try LinkUpFrame.decode(capture),
                             "a 51-byte prefix of a 183-byte frame must not decode")
    }

    func testFixtureTestKeyIsDerivedAndCannotCollideWithTheDemoKey() throws {
        let key = try testKey()
        let block = try keyFixtureBlock()
        XCTAssertNotEqual(key.keyId, 1, "the test key must never occupy key_id 1 (the bundled demo key)")
        XCTAssertEqual(key.expectedSourceId.hexString, try XCTUnwrap(block["src_id_hex"] as? String))
        XCTAssertNotEqual(key.publicKey.hexString, demoPublicKeyHex)
    }

    func testBundledStoreIsEmptyInReleaseAndCarriesTheDebugAnchorsInDebug() throws {
        let store = OrganizerKeyStore.loadBundled(bundle: .main)
        #if DEBUG
        XCTAssertNotNil(store.key(for: 1), "debug builds preload the RFC 8032 demo organizer key")
        let anchors = try json("fixtures/org/desk_key.debug.json")["desk"] as? [String: Any]
        if let pk = anchors?["pk_hex"] as? String, pk != "null" {
            let keyId = try XCTUnwrap(anchors?["key_id"] as? Int)
            XCTAssertEqual(store.key(for: UInt8(keyId))?.publicKey.hexString, pk.lowercased(),
                           "the generated debug anchor must reach the store")
        }
        #else
        XCTAssertTrue(store.allKeys.isEmpty, "a release build must ship an empty organizer table")
        #endif
    }
}
