import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// QR-FIXTURES-V2 replay gate, iOS side. Mirrors
/// `android/app/src/test/java/org/linkup/app/protocol/QrFixturesReplayTest.kt`:
/// the same two JSON files, replayed through the REAL `QRPayload.decodeURI` /
/// `encodeURI` on this platform.
///
/// The two SHA-256 constants are the same values the Kotlin suite pins, so a vector cannot be
/// edited for one platform alone.
///
/// NOTE ON SCOPE: this file was written on a Linux host with no Swift toolchain, so it has
/// never been compiled. It first compiles in the CI job `ios` (xcodebuild test, macos-latest).
/// Everything it asserts was checked by hand against `IdentityCodec.swift` and, for the
/// Android side of each divergence, by executing the Kotlin suite.
final class QrFixturesReplayTests: XCTestCase {

    private static let qrV1SHA256 = "c6a4533021f542cd2d8f7a469f4303f0e1bcc457f8b40df185fbf397b48c611c"
    private static let qrV2SHA256 = "369fa1bd35f4cc276e4380fba620a4b1875d251724672785a3b9508bfbd5254a"

    // MARK: - Fixture schema (mirrors fixtures/qr-v1.json and fixtures/qr-v2.json)

    private struct Verdicts: Decodable {
        let android: String
        let ios: String
    }

    private struct Expected: Decodable {
        let ok: Bool
        let kind: String
        let userIdHex: String?
        let displayName: String?
        let x25519PublicHex: String?
        let ed25519PublicHex: String?
        let tokenHex: String?
        let displayNameUtf8Bytes: Int?
        let keyId: Int?
        let publicKeyHex: String?
        let label: String?

        enum CodingKeys: String, CodingKey {
            case ok, kind, label
            case userIdHex = "user_id_hex"
            case displayName = "display_name"
            case x25519PublicHex = "x25519_public_hex"
            case ed25519PublicHex = "ed25519_public_hex"
            case tokenHex = "token_hex"
            case displayNameUtf8Bytes = "display_name_utf8_bytes"
            case keyId = "key_id"
            case publicKeyHex = "public_key_hex"
        }
    }

    private struct AcceptedRow: Decodable {
        let id: String
        let uri: String
        let expected: Expected
        let verdicts: Verdicts
    }

    private struct RefusalRow: Decodable {
        let id: String
        let reason: String
        let uri: String
        let verdicts: Verdicts
        let iosError: String?

        enum CodingKeys: String, CodingKey {
            case id, reason, uri, verdicts
            case iosError = "ios_error"
        }
    }

    private struct Side: Decodable {
        let verdict: String
        let displayName: String?
        let label: String?
        let keyId: Int?

        enum CodingKeys: String, CodingKey {
            case verdict, label
            case displayName = "display_name"
            case keyId = "key_id"
        }
    }

    private struct DivergenceRow: Decodable {
        let id: String
        let uri: String
        let android: Side
        let ios: Side
    }

    private struct EncodeRow: Decodable {
        let id: String
        let userIdHex: String?
        let displayName: String?
        let x25519PublicHex: String?
        let ed25519PublicHex: String?
        let qrTokenHex: String?
        let expectedUri: String?
        let keyId: Int?
        let publicKeyHex: String?
        let label: String?

        enum CodingKeys: String, CodingKey {
            case id, label
            case userIdHex = "user_id_hex"
            case displayName = "display_name"
            case x25519PublicHex = "x25519_public_hex"
            case ed25519PublicHex = "ed25519_public_hex"
            case qrTokenHex = "qr_token_hex"
            case expectedUri = "expected_uri"
            case keyId = "key_id"
            case publicKeyHex = "public_key_hex"
        }
    }

    private struct EncodeDivergenceRow: Decodable {
        let id: String
        let displayName: String
        let userIdHex: String
        let x25519PublicHex: String?
        let ed25519PublicHex: String?
        let qrTokenHex: String?
        let androidExpectedUri: String
        let iosExpectedUri: String
        let keyId: Int?
        let publicKeyHex: String?
        let label: String?

        enum CodingKeys: String, CodingKey {
            case id, label
            case displayName = "display_name"
            case userIdHex = "user_id_hex"
            case x25519PublicHex = "x25519_public_hex"
            case ed25519PublicHex = "ed25519_public_hex"
            case qrTokenHex = "qr_token_hex"
            case androidExpectedUri = "android_expected_uri"
            case iosExpectedUri = "ios_expected_uri"
            case keyId = "key_id"
            case publicKeyHex = "public_key_hex"
        }
    }

    private struct Doc: Decodable {
        let fixtureVersion: Int
        let accepted: [AcceptedRow]
        let refusals: [RefusalRow]
        let divergences: [DivergenceRow]
        let encode: [EncodeRow]
        let encodeDivergences: [EncodeDivergenceRow]

        enum CodingKeys: String, CodingKey {
            case accepted, refusals, divergences, encode
            case fixtureVersion = "fixture_version"
            case encodeDivergences = "encode_divergences"
        }
    }

    // MARK: - Loading

    private var fixturesDirectoryURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/QrFixturesReplayTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("fixtures", isDirectory: true)
    }

    private func load(_ name: String, sha256 expectedHash: String) throws -> Doc {
        let url = fixturesDirectoryURL.appendingPathComponent(name)
        let raw = try Data(contentsOf: url)
        let text = String(decoding: raw, as: UTF8.self).replacingOccurrences(of: "\r\n", with: "\n")
        let normalized = Data(text.utf8)
        let actual = SHA256.hash(data: normalized).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(
            actual, expectedHash,
            "\(name) changed: a QR payload vector is a cross-platform contract, so an edit must update this hash AND QrFixturesReplayTest.kt in the same commit"
        )
        return try JSONDecoder().decode(Doc.self, from: normalized)
    }

    private func hex(_ value: String) throws -> Data {
        try XCTUnwrap(Data(hexString: value), "fixture hex is not valid hex: \(value)")
    }

    // MARK: - v=1 legacy pair + org

    func testV1AcceptedVectorsDecodeToTheDeclaredPayload() throws {
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        XCTAssertGreaterThanOrEqual(doc.accepted.count, 10)
        for row in doc.accepted {
            XCTAssertEqual(row.verdicts.ios, "accept", row.id)
            let payload = try QRPayload.decodeURI(row.uri)
            switch row.expected.kind {
            case "pair":
                guard case let .pair(userId, displayName) = payload else {
                    return XCTFail("\(row.id): expected .pair, got \(payload)")
                }
                XCTAssertEqual(userId.hexString, row.expected.userIdHex, row.id)
                XCTAssertEqual(displayName, row.expected.displayName, row.id)
            case "org":
                guard case let .organizer(keyId, publicKey, label) = payload else {
                    return XCTFail("\(row.id): expected .organizer, got \(payload)")
                }
                XCTAssertEqual(Int(keyId), row.expected.keyId, row.id)
                XCTAssertEqual(publicKey.hexString, row.expected.publicKeyHex, row.id)
                XCTAssertEqual(label, row.expected.label, row.id)
            default:
                XCTFail("\(row.id): unknown expected kind")
            }
        }
    }

    func testV1RefusalVectorsRefuse() throws {
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        XCTAssertGreaterThanOrEqual(doc.refusals.count, 20)
        for row in doc.refusals {
            XCTAssertEqual(row.verdicts.ios, "refuse", row.id)
            XCTAssertThrowsError(try QRPayload.decodeURI(row.uri), "\(row.id) (\(row.reason)) must be refused")
        }
    }

    func testV1DivergencesPinTodaysIOSBehaviour() throws {
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        XCTAssertGreaterThanOrEqual(doc.divergences.count, 4) // F-08 closed by QR-DEVICE-PASS (46ddc776): the row is now a refusal
        for row in doc.divergences {
            // A divergence is worth pinning only if the platforms really differ.
            let differs = row.android.verdict != row.ios.verdict
                || row.android.label != row.ios.label
                || row.android.displayName != row.ios.displayName
            XCTAssertTrue(differs, "\(row.id) is filed as a divergence but declares identical behaviour")

            switch row.ios.verdict {
            case "refuse":
                XCTAssertThrowsError(try QRPayload.decodeURI(row.uri), "\(row.id) must be refused on iOS")
            case "accept":
                let payload = try QRPayload.decodeURI(row.uri)
                if let expectedName = row.ios.displayName {
                    guard case let .pair(_, displayName) = payload else {
                        return XCTFail("\(row.id): expected .pair, got \(payload)")
                    }
                    XCTAssertEqual(displayName, expectedName, row.id)
                }
                if let expectedLabel = row.ios.label {
                    guard case let .organizer(_, _, label) = payload else {
                        return XCTFail("\(row.id): expected .organizer, got \(payload)")
                    }
                    XCTAssertEqual(label, expectedLabel, row.id)
                }
                if let expectedKid = row.ios.keyId {
                    guard case let .organizer(keyId, _, _) = payload else {
                        return XCTFail("\(row.id): expected .organizer, got \(payload)")
                    }
                    XCTAssertEqual(Int(keyId), expectedKid, row.id)
                }
            default:
                XCTFail("\(row.id): invalid ios verdict")
            }
        }
    }

    func testV1EncodeVectorsMatchTheDeclaredUri() throws {
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        XCTAssertGreaterThanOrEqual(doc.encode.count, 5)
        for row in doc.encode {
            let uri: String
            if let keyId = row.keyId, let publicKeyHex = row.publicKeyHex, let label = row.label {
                uri = QRPayload.organizer(keyId: UInt8(keyId), publicKey: try hex(publicKeyHex), label: label).encodeURI()
            } else {
                let userId = try hex(try XCTUnwrap(row.userIdHex))
                uri = QRPayload.pair(userId: userId, displayName: try XCTUnwrap(row.displayName)).encodeURI()
            }
            XCTAssertEqual(uri, row.expectedUri, row.id)
        }
    }

    func testV1EncodeDivergencesPinTodaysIOSNoTrim() throws {
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        XCTAssertGreaterThanOrEqual(doc.encodeDivergences.count, 2)
        for row in doc.encodeDivergences {
            let uri = QRPayload
                .pair(userId: try hex(row.userIdHex), displayName: row.displayName)
                .encodeURI()
            // F-09: iOS does not trim the display name; Android does.
            XCTAssertEqual(uri, row.iosExpectedUri, "\(row.id) (F-09: iOS keeps the space)")
            XCTAssertNotEqual(row.androidExpectedUri, row.iosExpectedUri, row.id)
        }
    }

    // MARK: - v=2 pair

    func testV2AcceptedVectorsCarryRealByteForByteKeyMaterial() throws {
        let doc = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        XCTAssertGreaterThanOrEqual(doc.accepted.count, 1)
        for row in doc.accepted {
            XCTAssertEqual(row.verdicts.ios, "accept", row.id)
            guard case let .pairV2(userId, displayName, x25519, ed25519, token) = try QRPayload.decodeURI(row.uri) else {
                return XCTFail("\(row.id): expected .pairV2")
            }
            XCTAssertEqual(userId.hexString, row.expected.userIdHex, row.id)
            XCTAssertEqual(displayName, row.expected.displayName, row.id)
            XCTAssertEqual(displayName.utf8.count, row.expected.displayNameUtf8Bytes, row.id)
            XCTAssertLessThanOrEqual(displayName.utf8.count, BLEConstants.maxDisplayNameBytes, row.id)
            XCTAssertEqual(x25519.hexString, row.expected.x25519PublicHex, row.id)
            XCTAssertEqual(ed25519.hexString, row.expected.ed25519PublicHex, row.id)
            XCTAssertEqual(token.hexString, row.expected.tokenHex, row.id)
            XCTAssertEqual(x25519.count, 32, row.id)
            XCTAssertEqual(ed25519.count, 32, row.id)
            XCTAssertEqual(token.count, 16, "\(row.id): t is 16 bytes (§8.1)")
        }
    }

    func testV2RefusalVectorsRefuse() throws {
        let doc = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        XCTAssertGreaterThanOrEqual(doc.refusals.count, 20)
        for row in doc.refusals {
            XCTAssertEqual(row.verdicts.ios, "refuse", row.id)
            XCTAssertThrowsError(try QRPayload.decodeURI(row.uri), "\(row.id) (\(row.reason)) must be refused")
        }
    }

    func testV2DivergencesPinTodaysIOSBehaviour() throws {
        let doc = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        XCTAssertGreaterThanOrEqual(doc.divergences.count, 3)
        for row in doc.divergences {
            let differs = row.android.verdict != row.ios.verdict
                || row.android.displayName != row.ios.displayName
            XCTAssertTrue(differs, "\(row.id) is filed as a divergence but declares identical behaviour")
            switch row.ios.verdict {
            case "refuse":
                XCTAssertThrowsError(try QRPayload.decodeURI(row.uri), "\(row.id) must be refused on iOS")
            case "accept":
                guard case let .pairV2(_, displayName, _, _, _) = try QRPayload.decodeURI(row.uri) else {
                    return XCTFail("\(row.id): expected .pairV2")
                }
                XCTAssertEqual(displayName, row.ios.displayName, row.id)
            default:
                XCTFail("\(row.id): invalid ios verdict")
            }
        }
    }

    func testV2EncodeVectorsMatchTheDeclaredUri() throws {
        let doc = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        XCTAssertGreaterThanOrEqual(doc.encode.count, 1)
        for row in doc.encode {
            let uri = QRPayload.pairV2(
                userId: try hex(try XCTUnwrap(row.userIdHex)),
                displayName: try XCTUnwrap(row.displayName),
                x25519PublicKey: try hex(try XCTUnwrap(row.x25519PublicHex)),
                ed25519PublicKey: try hex(try XCTUnwrap(row.ed25519PublicHex)),
                token: try hex(try XCTUnwrap(row.qrTokenHex))
            ).encodeURI()
            XCTAssertEqual(uri, row.expectedUri, row.id)
            // encode -> decode -> same payload: the two directions cannot drift apart.
            let reparsed = try QRPayload.decodeURI(uri)
            guard case .pairV2 = reparsed else {
                return XCTFail("\(row.id): re-parse must stay .pairV2, got \(reparsed)")
            }
        }
    }

    func testV2EncodeDivergencesPinTodaysIOSNoTrim() throws {
        let doc = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        XCTAssertGreaterThanOrEqual(doc.encodeDivergences.count, 1)
        for row in doc.encodeDivergences {
            let uri = QRPayload.pairV2(
                userId: try hex(row.userIdHex),
                displayName: row.displayName,
                x25519PublicKey: try hex(try XCTUnwrap(row.x25519PublicHex)),
                ed25519PublicKey: try hex(try XCTUnwrap(row.ed25519PublicHex)),
                token: try hex(try XCTUnwrap(row.qrTokenHex))
            ).encodeURI()
            XCTAssertEqual(uri, row.iosExpectedUri, "\(row.id) (F-09: iOS keeps the space)")
            XCTAssertNotEqual(row.androidExpectedUri, row.iosExpectedUri, row.id)
        }
    }

    // MARK: - cross-file guards

    func testFixtureFilesDoNotHideTheVersionBump() throws {
        let v1 = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        let v2 = try load("qr-v2.json", sha256: Self.qrV2SHA256)
        for row in v1.accepted {
            XCTAssertFalse(row.uri.contains("pair?v=2"), "\(row.id): v=2 vectors belong in fixtures/qr-v2.json")
        }
        for row in v1.refusals {
            XCTAssertFalse(row.uri.contains("pair?v=2"), "\(row.id): v=2 vectors belong in fixtures/qr-v2.json")
        }
        for row in v2.accepted {
            XCTAssertFalse(row.uri.contains("pair?v=1"), "\(row.id): v=1 vectors belong in fixtures/qr-v1.json")
        }
        for row in v2.refusals {
            XCTAssertFalse(row.uri.contains("pair?v=1"), "\(row.id): v=1 vectors belong in fixtures/qr-v1.json")
        }
        XCTAssertEqual(v1.fixtureVersion, 1)
        XCTAssertEqual(v2.fixtureVersion, 2)
    }

    func testF2_01NamesAreStillPinned() throws {
        // docs/TEST_MATRIX.md F2-01 names these two display names; keep the vectors literal.
        let doc = try load("qr-v1.json", sha256: Self.qrV1SHA256)
        let names = doc.accepted.compactMap { $0.expected.displayName }
        XCTAssertTrue(names.contains("Alex Doe!"), "F2-01 'Alex Doe!' vector disappeared")
        XCTAssertTrue(names.contains("Ana Ștefan"), "F2-01 'Ana Ștefan' vector disappeared")
    }
}
