import Foundation
import XCTest
@testable import LinkUp

/// Pure §8 QR-payload tests for the iOS pairing path.
///
/// Added by task QR-PAIRING-AUDIT-IOS (branch `qr-audit-ios`).
/// See `docs/ops/QR-PAIRING-AUDIT-IOS.md` for the failure-mode catalogue these pin.
///
/// IMPORTANT: the audit host is Linux with no `swiftc`/`xcodebuild`, so this file was
/// **not executed** by the auditor. It compiles and runs in CI job `ios`
/// (`.github/workflows/ci.yml:39-58`, `xcodebuild … test`) and locally via
/// `xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' test`.
///
/// Test naming:
///   * `testContract…` — SPEC §8 requirements. Must pass before and after the fix.
///   * `testFixture…`  — replays `fixtures/qr-v1.json`, the shared cross-platform contract
///                       file that this audit added. Android replays the same file.
///   * `testPin…`      — documents TODAY's behaviour, including the parts the audit calls
///                       bugs. A `testPin…` that starts failing means the matching finding
///                       was fixed: update the expectation and the finding together.
final class QRPairingAuditTests: XCTestCase {

    // MARK: - Fixtures (fixtures/qr-v1.json)

    private struct QRFixFile: Decodable {
        let decode: [DecodeVector]
        let encode: [EncodeVector]
    }

    private struct DecodeVector: Decodable {
        let id: String
        let uri: String
        let expected: Expected

        struct Expected: Decodable {
            let ok: Bool
            let kind: String?
            let userIdHex: String?
            let displayName: String?
            let keyId: UInt8?
            let label: String?
            let reason: String?

            enum CodingKeys: String, CodingKey {
                case ok, kind, label, reason
                case userIdHex = "user_id_hex"
                case displayName = "display_name"
                case keyId = "key_id"
            }
        }
    }

    private struct EncodeVector: Decodable {
        let id: String
        let userIdHex: String?
        let displayName: String?
        let keyId: UInt8?
        let publicKeyHex: String?
        let label: String?
        let expectedUri: String

        enum CodingKeys: String, CodingKey {
            case id, label
            case userIdHex = "user_id_hex"
            case displayName = "display_name"
            case keyId = "key_id"
            case publicKeyHex = "public_key_hex"
            case expectedUri = "expected_uri"
        }
    }

    private func loadQRFixFile() throws -> QRFixFile {
        // #filePath = <repo>/ios/LinkUpTests/QRPairingAuditTests.swift — same convention as
        // BLEFixturesTests.swift:77-84.
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
        let url = repoRoot.appendingPathComponent("fixtures").appendingPathComponent("qr-v1.json")
        return try JSONDecoder().decode(QRFixFile.self, from: Data(contentsOf: url))
    }

    /// Mirrors `AppState.handleURIString` (AppState.swift:428-452) without touching
    /// UserDefaults or CoreBluetooth: the whole URI is trimmed, then decoded.
    private func appLevelDecode(_ raw: String) throws -> QRPayload {
        try QRPayload.decodeURI(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Maps `QRPayloadError` onto the platform-neutral `reason` tokens used by
    /// `fixtures/qr-v1.json` (see that file's `note`).
    private func reasonToken(_ error: Error) -> String {
        guard let qrError = error as? QRPayloadError else { return "non_qr_error(\(error))" }
        switch qrError {
        case .invalidURI: return "invalid_uri"
        case .unsupportedScheme: return "unsupported_scheme"
        case .unsupportedHost: return "unknown_host"
        case .unsupportedVersion: return "unsupported_version"
        case .missingParameter: return "missing_parameter"
        case let .invalidParameter(name):
            switch name {
            case "id": return "invalid_id"
            case "n": return "invalid_name"
            case "kid": return "invalid_key_id"
            case "pk": return "invalid_public_key"
            case "l": return "invalid_label"
            default: return "invalid_parameter(\(name))"
            }
        }
    }

    // MARK: - Shared golden vectors

    func testFixtureDecodeVectors() throws {
        let file = try loadQRFixFile()
        XCTAssertGreaterThanOrEqual(file.decode.count, 25, "fixtures/qr-v1.json decode set shrank")

        for vector in file.decode {
            do {
                let payload = try appLevelDecode(vector.uri)
                XCTAssertTrue(
                    vector.expected.ok,
                    "\(vector.id): iOS ACCEPTED a payload the shared contract rejects (\(vector.uri)) -> \(payload)"
                )
                switch payload {
                case let .pair(userId, displayName):
                    XCTAssertEqual(vector.expected.kind, "pair", vector.id)
                    XCTAssertEqual(userId.hexString, vector.expected.userIdHex, vector.id)
                    XCTAssertEqual(displayName, vector.expected.displayName, vector.id)
                case let .organizer(keyId, publicKey, label):
                    XCTAssertEqual(vector.expected.kind, "org", vector.id)
                    XCTAssertEqual(keyId, vector.expected.keyId, vector.id)
                    XCTAssertEqual(publicKey.count, 32, vector.id) // §7: Ed25519 pk is 32 bytes
                    XCTAssertEqual(label, vector.expected.label, vector.id)
                }
            } catch {
                XCTAssertFalse(
                    vector.expected.ok,
                    "\(vector.id): iOS REJECTED a payload the shared contract accepts (\(vector.uri)) -> \(reasonToken(error))"
                )
                XCTAssertEqual(reasonToken(error), vector.expected.reason, vector.id)
            }
        }
    }

    func testFixtureEncodeVectors() throws {
        let file = try loadQRFixFile()
        for vector in file.encode {
            if let label = vector.label {
                let keyId = try XCTUnwrap(vector.keyId, vector.id)
                let publicKey = try XCTUnwrap(Data(hexString: vector.publicKeyHex ?? ""), vector.id)
                XCTAssertEqual(
                    QRPayload.organizer(keyId: keyId, publicKey: publicKey, label: label).encodeURI(),
                    vector.expectedUri,
                    vector.id
                )
                continue
            }
            let userId = try XCTUnwrap(Data(hexString: vector.userIdHex ?? ""), vector.id)
            let name = try XCTUnwrap(vector.displayName, vector.id)
            XCTAssertEqual(
                QRPayload.pair(userId: userId, displayName: name).encodeURI(),
                vector.expectedUri,
                vector.id
            )
        }
    }

    // MARK: - Contract (SPEC §8, must hold before and after the fix)

    func testContractPercentEncodingOfSpace() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let uri = QRPayload.pair(userId: userId, displayName: "Alex Doe!").encodeURI()
        XCTAssertEqual(uri, "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21")
        XCTAssertFalse(uri.contains("+"), "SPEC §8: space is %20, never '+'")
        XCTAssertEqual(try QRPayload.decodeURI(uri), .pair(userId: userId, displayName: "Alex Doe!"))
    }

    func testContractVersionGate() throws {
        for version in ["2", "01", "1.0", "ONE"] {
            XCTAssertThrowsError(
                try QRPayload.decodeURI("linkup://pair?v=\(version)&id=a1a1a1a1a1a1a1a1&n=Alex"),
                "v=\(version) must be rejected"
            ) { error in
                XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion(version))
            }
        }
    }

    func testContractUserIdValidation() throws {
        // lowercase 16 hex, never all-00 / all-FF (SPEC §2, §8.1)
        let bad = [
            "A1A1A1A1A1A1A1A1", // uppercase
            "a1a1", // short
            "zzzzzzzzzzzzzzzz", // not hex
            "0000000000000000", // reserved zero
            "ffffffffffffffff", // reserved broadcast
        ]
        for id in bad {
            XCTAssertThrowsError(try QRPayload.decodeURI("linkup://pair?v=1&id=\(id)&n=Alex"), id) { error in
                XCTAssertEqual(error as? QRPayloadError, .invalidParameter("id"), id)
            }
        }
    }

    func testContractDisplayNameBoundaries() throws {
        let atCap = "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=" + String(repeating: "x", count: 32)
        let payload = try QRPayload.decodeURI(atCap)
        guard case let .pair(_, name) = payload else { return XCTFail("expected .pair") }
        XCTAssertEqual(name, String(repeating: "x", count: 32))

        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=" + String(repeating: "x", count: 33))
        )
        // 9 x 4-byte scalars = 36 bytes -> 8 whole scalars on encode (no split scalar)
        XCTAssertEqual(PeerIdentity.truncateDisplayName(String(repeating: "🎵", count: 9)),
                       String(repeating: "🎵", count: 8))
    }

    func testContractPercentDecodeStrictness() throws {
        // Trailing '%', truncated escape, non-hex escape, overlong UTF-8 -> all rejected.
        for badName in ["Alex%2", "Alex%ZZ", "%C0%AF"] {
            XCTAssertThrowsError(
                try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=\(badName)"),
                badName
            )
        }
        XCTAssertEqual(QRPayload.rfc3986PercentDecode("A%2BB"), "A+B") // '+' stays literal
        XCTAssertEqual(QRPayload.rfc3986PercentDecode("A+B"), "A+B")
    }

    func testContractPaddedURIFromPaste() throws {
        let padded = "  \n\t linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21 \n\n"
        XCTAssertEqual(try appLevelDecode(padded), .pair(
            userId: try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1")),
            displayName: "Alex!"
        ))
    }

    // MARK: - Pins of today's behaviour (finding IDs refer to docs/ops/QR-PAIRING-AUDIT-IOS.md)

    /// F-06: iOS accepts a whitespace-only display name; Android rejects it
    /// (`QrPayloadCodec.kt:95` `name.isBlank()`). Fix: reject blank names in
    /// IdentityCodec.swift:235-238, then delete this pin.
    func testPinWhitespaceOnlyDisplayNameIsAccepted() throws {
        let payload = try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=%20%20")
        guard case let .pair(_, name) = payload else { return XCTFail("expected .pair") }
        XCTAssertEqual(name, "  ", "F-06 fixed? then update the finding and this pin")
    }

    /// F-09: `encodeURI` (IdentityCodec.swift:182-194) does not trim, while Android
    /// `encodeFriendPair` does (QrPayloadCodec.kt:36). UI-reachable only if the display
    /// name bypasses `updateDisplayName`'s trim (AppState.swift:125).
    func testPinEncodeDoesNotTrimDisplayName() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        XCTAssertEqual(
            QRPayload.pair(userId: userId, displayName: "Alex ").encodeURI(),
            "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20",
            "F-09 fixed? then update the finding and this pin"
        )
    }

    /// F-10: the payload layer will happily accept your own `user_id`, and
    /// `AppState.addOrUpdateFriend` (AppState.swift:474-482) has no self-pair guard,
    /// so "pair with yourself" is a real, reachable state that can never deliver.
    func testPinSelfPairPayloadIsAccepted() throws {
        let ownId = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        let payload = try QRPayload.decodeURI("linkup://pair?v=1&id=c3c3c3c3c3c3c3c3&n=Me")
        XCTAssertEqual(payload, .pair(userId: ownId, displayName: "Me"),
                       "F-10 fixed? then update the finding and this pin")
    }
}
