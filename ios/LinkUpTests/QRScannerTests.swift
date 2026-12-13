import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

final class QRScannerTests: XCTestCase {

    // MARK: - 1. Friend Pairing URI Encoding & Decoding (SPEC §8.1, F2-01)

    func testPairURIAlexDoePercent20EncodingRoundTrip() throws {
        let userId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))
        let uri = QRPayload.pair(userId: userId, displayName: "Alex Doe!").encodeURI()

        XCTAssertEqual(uri, "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21")
        XCTAssertFalse(uri.contains("+"), "RFC 3986 encoding MUST use %20, never '+'")

        let decoded = try QRPayload.decodeURI(uri)
        XCTAssertEqual(decoded, .pair(userId: userId, displayName: "Alex Doe!"))
    }

    func testPairURIUTF8MultiByteAnaStefanRoundTrip() throws {
        let userId = try XCTUnwrap(Data(hexString: "b2b2b2b2b2b2b2b2"))
        let uri = QRPayload.pair(userId: userId, displayName: "Ana Ștefan").encodeURI()

        // 'Ș' (U+0218) is UTF-8 C8 98; space is %20
        XCTAssertEqual(uri, "linkup://pair?v=1&id=b2b2b2b2b2b2b2b2&n=Ana%20%C8%98tefan")
        XCTAssertFalse(uri.contains("+"))

        let decoded = try QRPayload.decodeURI(uri)
        XCTAssertEqual(decoded, .pair(userId: userId, displayName: "Ana Ștefan"))
    }

    func testPairURIRejectsUnknownVersion() {
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=3&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion("3"))
        }
    }

    func testPairURIRejectsUppercaseHexId() {
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=A1A1A1A1A1A1A1A1&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("id"))
        }
    }

    func testPairURIRejectsFormEncodedPlusInName() {
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex+Doe")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("n"))
        }
    }

    func testPairURIRejectsEmptyNameMalformedHexAndWrongScheme() {
        // Empty n=
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("n"))
        }

        // Invalid percent-encoding
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%ZZ")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("n"))
        }

        // Short / malformed hex id
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=a1a1&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("id"))
        }

        // All-zero and all-ff reserved IDs
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=0000000000000000&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("id"))
        }
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://pair?v=1&id=ffffffffffffffff&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("id"))
        }

        // Wrong scheme
        XCTAssertThrowsError(
            try QRPayload.decodeURI("https://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedScheme("https"))
        }
    }

    // MARK: - 2. Organizer Key URI & Signed Broadcast Verification (SPEC §8.2, F4-06)

    func testOrganizerQRAddsKeyAndVerifiesSignedBroadcast() throws {
        let privateKey = Curve25519.Signing.PrivateKey()
        let publicKeyData = privateKey.publicKey.rawRepresentation
        let pkHex = publicKeyData.hexString
        let orgURI = "linkup://org?v=1&kid=2&pk=\(pkHex)&l=Main%20Org"

        let keyStore = try OrganizerKeyStore()
        let added = try keyStore.addFromQR(orgURI)
        XCTAssertEqual(added.keyId, 2)
        XCTAssertEqual(added.label, "Main Org")
        XCTAssertEqual(added.publicKey, publicKeyData)

        // Construct and sign a valid BCAST frame using key_id = 2
        let alertBody = Data("Main stage doors open".utf8)
        let bcastPayload = BroadcastPayload(keyId: 2, kind: .alert, body: alertBody).encode()
        let msgId = try XCTUnwrap(Data(hexString: "2222222222222222"))
        let unsignedFrame = LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: msgId,
            createdAt: 1_797_064_800,
            ttlSec: 1800,
            srcId: added.expectedSourceId,
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: bcastPayload,
            signature: nil
        )
        let sig = try privateKey.signature(for: unsignedFrame.signedBytes())
        let signedFrame = LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: 2,
            msgId: msgId,
            createdAt: 1_797_064_800,
            ttlSec: 1800,
            srcId: added.expectedSourceId,
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: bcastPayload,
            signature: sig
        )

        XCTAssertEqual(keyStore.verify(frame: signedFrame), .valid(added))
    }

    func testOrganizerURIRejectsInvalidInputs() {
        let validPk = String(repeating: "a", count: 64)

        // Unknown version v=99
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=99&kid=2&pk=\(validPk)&l=Main%20Org")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .unsupportedVersion("99"))
        }

        // Uppercase public key hex
        let upperPk = String(repeating: "A", count: 64)
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=1&kid=2&pk=\(upperPk)&l=Main%20Org")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("pk"))
        }

        // Short public key hex
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=1&kid=2&pk=deadbeef&l=Main%20Org")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("pk"))
        }

        // Empty label
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=1&kid=2&pk=\(validPk)&l=")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("l"))
        }

        // '+' in label (form-encoding forbidden)
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=1&kid=2&pk=\(validPk)&l=Main+Org")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("l"))
        }

        // Out-of-range kid (> 255)
        XCTAssertThrowsError(
            try QRPayload.decodeURI("linkup://org?v=1&kid=256&pk=\(validPk)&l=Main%20Org")
        ) { error in
            XCTAssertEqual(error as? QRPayloadError, .invalidParameter("kid"))
        }
    }

    // MARK: - 3. End-to-End AppState QR Scanner Handler

    @MainActor
    func testAppStateScannedPairAndOrgURIAndVisibleErrors() throws {
        let suiteName = "org.linkup.tests.qrscanner.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let appState = AppState(userDefaults: defaults)
        let alexId = try XCTUnwrap(Data(hexString: "a1a1a1a1a1a1a1a1"))

        // Pre-seed a radar peer with empty/short name to verify pairing updates it too
        appState.discoveredPeers = [
            RadarPeer(
                userId: alexId,
                displayName: "a1a1a1a1",
                rawRSSI: -62,
                smoothedRSSI: -62.0,
                estimatedMeters: 1.4,
                peripheralId: UUID()
            )
        ]

        // 1. AUDIT-3: a v1 QR has no LOW-2 location keys and must not add a keyless friend.
        let pairResult = appState.handleScannedQRURI(
            "linkup://pair?v=1&id=a1a1a1a1a1a1a1a1&n=Alex%20Doe%21"
        )
        if case .failure(let err) = pairResult {
            XCTAssertEqual(err.message, "Ask your friend to update LinkUp.")
        } else {
            XCTFail("Expected v1 QR to be refused, got \(pairResult)")
        }
        XCTAssertFalse(appState.isPaired(alexId))
        XCTAssertEqual(appState.errorMessage, "Ask your friend to update LinkUp.")

        // 1b. Scanning your own v1 QR is refused with the own-code message.
        let ownV1 = "linkup://pair?v=1&id=\(appState.ownUserId.hexString)&n=Me"
        if case .failure(let err) = appState.handleScannedQRURI(ownV1) {
            XCTAssertEqual(err.message, "That's your own LinkUp QR code.")
        } else {
            XCTFail("Expected own v1 QR to be refused")
        }
        XCTAssertFalse(appState.isPaired(appState.ownUserId))

        // 2. Valid organizer key QR (AUDIT-2: staged for confirmation, then applied on confirm)
        let pkHex = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.hexString
        let orgResult = appState.handleScannedQRURI(
            "linkup://org?v=1&kid=2&pk=\(pkHex)&l=Main%20Org"
        )
        switch orgResult {
        case .success(.organizerKeyNeedsConfirmation(let label)):
            XCTAssertEqual(label, "Main Org")
        default:
            XCTFail("Expected .organizerKeyNeedsConfirmation success, got \(orgResult)")
        }
        XCTAssertNil(appState.keyStore.key(for: 2), "Key must not be trusted before confirmation")
        _ = appState.confirmPendingOrganizerKeyImport()
        XCTAssertEqual(appState.keyStore.label(for: 2), "Main Org")

        // 3. Invalid URI (unknown version v=3) produces visible error message
        let badVersionResult = appState.handleScannedQRURI(
            "linkup://pair?v=3&id=c3c3c3c3c3c3c3c3&n=Bad"
        )
        if case .failure(let err) = badVersionResult {
            XCTAssertTrue(err.message.contains("different LinkUp version"), "plain wording (30f6662a), no raw v=3")
            XCTAssertEqual(appState.errorMessage, err.message)
        } else {
            XCTFail("Expected failure for v=3")
        }

        // 4. Invalid URI ('+' in name) produces visible error message
        let badPlusResult = appState.handleScannedQRURI(
            "linkup://pair?v=1&id=c3c3c3c3c3c3c3c3&n=Alex+Doe"
        )
        if case .failure(let err) = badPlusResult {
            XCTAssertFalse(err.message.isEmpty)
            XCTAssertEqual(appState.errorMessage, err.message)
        } else {
            XCTFail("Expected failure for '+' in n=")
        }
    }
}
