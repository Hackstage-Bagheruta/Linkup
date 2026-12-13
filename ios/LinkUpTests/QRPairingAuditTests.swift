import Foundation
import XCTest
@testable import LinkUp

/// Pure §8 QR-payload tests for the iOS pairing path — revision R2 (main@5f5b49a, v1.3).
///
/// Added by task QR-PAIRING-AUDIT-IOS (branch `qr-audit-ios`); rewritten in R2 after
/// fix/qr-pairing (e990254) introduced `linkup://pair?v=2` (X25519 pk, Ed25519 ik, 16-byte
/// token t) and refused raw `+`/whitespace in `n`.
/// See `docs/ops/QR-PAIRING-AUDIT-IOS.md` §8 for the finding status table.
///
/// IMPORTANT: the audit host is Linux with no `swiftc`/`xcodebuild`, so this file was
/// **not executed** by the auditor — not in R1 and not in R2. It compiles and runs in CI job
/// `ios` (`.github/workflows/ci.yml:39-58`) and locally via
/// `xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' test`.
///
/// Naming:
///   `testContract…` — SPEC §8 requirements; must pass before and after a fix.
///   `testFixture…`  — replays `fixtures/qr-v1.json`, the shared cross-platform contract file
///                     this audit added; Android replays the same file from node.
///   `testPin…`      — documents TODAY's behaviour, including what the audit calls bugs. A
///                     `testPin…` that starts failing means the finding was fixed: update both.
final class QRPairingAuditTests: XCTestCase {

    // MARK: - Fixtures (fixtures/qr-v1.json)

    private struct QRFixFile: Decodable {
        let decode: [DecodeVector]
        let encode: [EncodeVector]

        enum CodingKeys: String, CodingKey { case decode, encode }
    }

    private struct DecodeVector: Decodable {
        let id: String
        let uri: String
        let expected: Expected

        enum CodingKeys: String, CodingKey { case id, uri, expected }

        struct Expected: Decodable {
            let ok: Bool
            let kind: String?
            let userIdHex: String?
            let displayName: String?
            let keyId: UInt8?
            let label: String?
            let reason: String?
            let x25519PublicHex: String?
            let ed25519PublicHex: String?
            let tokenHex: String?

            enum CodingKeys: String, CodingKey {
                case ok, kind, label, reason
                case userIdHex = "user_id_hex"
                case displayName = "display_name"
                case keyId = "key_id"
                case x25519PublicHex = "x25519_public_hex"
                case ed25519PublicHex = "ed25519_public_hex"
                case tokenHex = "token_hex"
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
        let x25519PublicHex: String?
        let ed25519PublicHex: String?
        let qrTokenHex: String?
        let expectedUri: String

        enum CodingKeys: String, CodingKey {
            case id, label
            case userIdHex = "user_id_hex"
            case displayName = "display_name"
            case keyId = "key_id"
            case publicKeyHex = "public_key_hex"
            case x25519PublicHex = "x25519_public_hex"
            case ed25519PublicHex = "ed25519_public_hex"
            case qrTokenHex = "qr_token_hex"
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

    /// Both real call sites trim the surrounding whitespace/newlines before decoding
    /// (`AppState.handleScannedQRURI`, then `QRPayload.decodeURI`), so the harness does too.
    private func appLevelDecode(_ raw: String) throws -> QRPayload {
        try QRPayload.decodeURI(raw.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Maps `QRPayloadError` onto the platform-neutral `reason` tokens of `fixtures/qr-v1.json`.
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
            case "ik": return "invalid_ed25519_key"
            case "t": return "invalid_token"
            case "l": return "invalid_label"
            default: return "invalid_parameter(\(name))"
            }
        }
    }

    // MARK: - Shared golden vectors

    func testFixtureDecodeVectors() throws {
        let file = try loadQRFixFile()
        XCTAssertGreaterThanOrEqual(file.decode.count, 40, "fixtures/qr-v1.json decode set shrank")

        for vector in file.decode {
            do {
                let payload = try appLevelDecode(vector.uri)
                XCTAssertTrue(
                    vector.expected.ok,
                    "\(vector.id): iOS ACCEPTED a payload the shared contract rejects (\(vector.uri))"
                )
                switch payload {
                case let .pair(userId, displayName):
                    XCTAssertEqual(vector.expected.kind, "pair", vector.id)
                    XCTAssertEqual(userId.hexString, vector.expected.userIdHex, vector.id)
                    XCTAssertEqual(displayName, vector.expected.displayName, vector.id)
                case let .pairV2(userId, displayName, xpk, ik, token):
                    XCTAssertEqual(vector.expected.kind, "pairV2", vector.id)
                    XCTAssertEqual(userId.hexString, vector.expected.userIdHex, vector.id)
                    XCTAssertEqual(displayName, vector.expected.displayName, vector.id)
                    XCTAssertEqual(xpk.hexString, vector.expected.x25519PublicHex, vector.id)
                    XCTAssertEqual(ik.hexString, vector.expected.ed25519PublicHex, vector.id)
                    XCTAssertEqual(token.hexString, vector.expected.tokenHex, vector.id)
                case let .organizer(keyId, publicKey, label):
                    XCTAssertEqual(vector.expected.kind, "org", vector.id)
                    XCTAssertEqual(keyId, vector.expected.keyId, vector.id)
                    XCTAssertEqual(publicKey.count, 32, vector.id)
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
            if let tokenHex = vector.qrTokenHex {
                let xpk = try XCTUnwrap(Data(hexString: vector.x25519PublicHex ?? ""), vector.id)
                let ik = try XCTUnwrap(Data(hexString: vector.ed25519PublicHex ?? ""), vector.id)
                let token = try XCTUnwrap(Data(hexString: tokenHex), vector.id)
                XCTAssertEqual(
                    QRPayload.pairV2(
                        userId: userId,
                        displayName: name,
                        x25519PublicKey: xpk,
                        ed25519PublicKey: ik,
                        token: token
                    ).encodeURI(),
                    vector.expectedUri,
                    vector.id
                )
            } else {
                XCTAssertEqual(
                    QRPayload.pair(userId: userId, displayName: name).encodeURI(),
                    vector.expectedUri,
                    vector.id
                )
            }
        }
    }

    // MARK: - Contract (SPEC §8, version-tolerant)

    func testContractPercentEncodingOfSpace() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let uri = QRPayload.pair(userId: userId, displayName: "Alex Doe!").encodeURI()
        XCTAssertEqual(uri, "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21")
        XCTAssertFalse(uri.contains("+"), "SPEC §8: space is %20, never '+'")
        XCTAssertEqual(try QRPayload.decodeURI(uri), .pair(userId: userId, displayName: "Alex Doe!"))
    }

    func testContractVersionMatrix() throws {
        // pair accepts v1 and v2; org accepts v1 only; v2 without key material is a missing parameter.
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .missingParameter("pk"))
        }
        for version in ["3", "01", "1.0", "ONE"] {
            XCTAssertThrowsError(
                try QRPayload.decodeURI("linkup://pair?v=\(version)&id=a1a1a1a1a1a1a1a1&n=Alex"),
                "v=\(version) must be rejected"
            ) { error in
                XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion(version))
            }
        }
        let pk = try XCTUnwrap(Data(hexString: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"))
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=2&kid=1&pk=\(pk.hexString)&l=Ops")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion("2"))
        }
    }

    func testContractRawPlusAndSpaceInNameRefused() throws {
        XCTAssertThrowsError(try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A+B"))
        XCTAssertThrowsError(try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex Doe"))
        XCTAssertEqual(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=A%2BB"),
            .pair(userId: try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1")), displayName: "A+B")
        )
    }

    func testContractBase64URLIsStrictAndCanonical() throws {
        let key = Data(repeating: 0x11, count: 32)
        XCTAssertEqual(key.base64URLEncodedString(), "ERERERERERERERERERERERERERERERERERERERERERE")
        XCTAssertEqual(Data(base64URLUnpadded: key.base64URLEncodedString()), key)
        XCTAssertNil(Data(base64URLUnpadded: key.base64URLEncodedString() + "=="), "padding")
        XCTAssertNil(
            Data(base64URLUnpadded: String(key.base64URLEncodedString().dropLast()) + "F"),
            "non-canonical trailing bits"
        )
    }

    func testContractPaddedURIFromPaste() throws {
        let padded = "  \n\t linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%21 \n\n"
        XCTAssertEqual(try appLevelDecode(padded), .pair(
            userId: try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1")),
            displayName: "Alex!"
        ))
    }

    // MARK: - Pins of today's behaviour (finding IDs refer to docs/ops/QR-PAIRING-AUDIT-IOS.md §8)

    /// F-06 (open): iOS accepts an encoded whitespace-only name; Android refuses it
    /// (`QrPayloadCodec.kt` `name.isBlank()`).
    func testPinWhitespaceOnlyDisplayNameIsAccepted() throws {
        let payload = try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=%20%20")
        guard case let .pair(_, name) = payload else { return XCTFail("expected .pair") }
        XCTAssertEqual(name, "  ", "F-06 fixed? then update the finding and this pin")
    }

    /// N-01 (open, new in R2): a raw TAB inside `n` is accepted by iOS (which only refuses
    /// U+0020) and refused by Android (`it.isWhitespace()`). Same for raw newline.
    func testPinRawTabInsideNameIsAccepted() throws {
        let payload = try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex\tBob")
        guard case let .pair(_, name) = payload else { return XCTFail("expected .pair") }
        XCTAssertEqual(name, "Alex\tBob", "N-01 fixed? iOS now refuses all raw whitespace")
    }

    /// N-02 (corrected in R3): the org branch applies the same raw `+`/U+0020 guard as the pair
    /// branch (`IdentityCodec.swift:360-364`), so `l=Main Stage` and `l=A+B` are refused on iOS
    /// too. What still diverges is the whitespace *class* (a raw TAB or newline parses on iOS,
    /// Android refuses it) and the blank label `l=%20`.
    func testGuardOrganizerLabelRawSpaceAndPlusAreRefused() throws {
        let pk = try XCTUnwrap(Data(hexString: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"))
        XCTAssertThrowsError(try QRPayload.decodeURI("linkup://org?v=1&kid=1&pk=\(pk.hexString)&l=Main Stage")) {
            XCTAssertEqual($0 as? QRPayloadError, .invalidParameter("l"))
        }
        XCTAssertThrowsError(try QRPayload.decodeURI("linkup://org?v=1&kid=1&pk=\(pk.hexString)&l=A+B")) {
            XCTAssertEqual($0 as? QRPayloadError, .invalidParameter("l"))
        }
    }

    /// N-02 residue (open): a raw TAB in the organizer label parses on iOS, Android refuses any
    /// raw whitespace (`QrPayloadCodec.kt:188`). A blank label (`l=%20`) is also accepted here.
    func testPinOrganizerLabelRawTabIsAccepted() throws {
        let pk = try XCTUnwrap(Data(hexString: "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"))
        XCTAssertEqual(
            try QRPayload.decodeURI("linkup://org?v=1&kid=1&pk=\(pk.hexString)&l=Main\tStage"),
            .organizer(keyId: 1, publicKey: pk, label: "Main\tStage"),
            "N-02 fixed? iOS now refuses all raw whitespace in l — update the finding"
        )
        XCTAssertEqual(
            try QRPayload.decodeURI("linkup://org?v=1&kid=1&pk=\(pk.hexString)&l=%20"),
            .organizer(keyId: 1, publicKey: pk, label: " "),
            "blank label accepted"
        )
    }

    /// F-09 (open): `encodeURI` does not trim the display name, while Android
    /// `encodeFriendPair`/`encodeFriendPairV2` do (`displayName.trim()`).
    func testPinEncodeDoesNotTrimDisplayName() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        XCTAssertEqual(
            QRPayload.pair(userId: userId, displayName: "Alex ").encodeURI(),
            "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20",
            "F-09 fixed? then update the finding and this pin"
        )
    }

    /// F-03 (fixed at e990254): the own-QR refusal lives in `AppState.handleScannedQRURI`, not in
    /// the codec — so this pin documents that the *codec* alone still accepts your own id and only
    /// the app layer protects you.
    func testPinCodecAloneAcceptsYourOwnId() throws {
        let ownId = try XCTUnwrap(Data(hexString: "c3c3c3c3c3c3c3c3"))
        XCTAssertEqual(
            try QRPayload.decodeURI("linkup://pair?v=1&id=c3c3c3c3c3c3c3c3&n=Me"),
            .pair(userId: ownId, displayName: "Me")
        )
    }
}
