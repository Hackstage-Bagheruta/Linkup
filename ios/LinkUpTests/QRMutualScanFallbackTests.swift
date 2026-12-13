import Foundation
import XCTest
@testable import LinkUp

/// QR-MUTUAL-SCAN-FALLBACK (DEBUG only, default OFF): the human lead's demo fallback.
///
/// # What this suite has to prove, and why each case exists
///
/// The lead's ask was "add the friend from the QR, skip the handshake", with four constraints that are the whole
/// risk of the feature:
///
/// 1. the friend must be indistinguishable from a handshake-completed one;
/// 2. no wire change and no new opcode;
/// 3. it must still fail closed — own code, keyless (v1) and malformed payloads are refused with a visible error;
/// 4. **flag off = byte-identical behaviour to today**.
///
/// (1) is proven at the two places it can be proven without Xcode: the seed carries exactly the four fields a
/// completed handshake writes, and the AppState call site passes them to the same writer with the same argument labels
/// (a source guard, because `AppState` needs UIKit). (2) is a source guard on the module itself: it cannot build a
/// frame because it mentions no frame, no relay and no BLE surface. (3) and (4) are pure decisions, table-driven.
///
/// The limit, stated plainly: this suite runs on Linux with no Xcode, so it cannot compile `AppState` (UIKit) or
/// `DeveloperView` (SwiftUI). The wiring — the toggle, the insert in `handleScannedQRURI`, and the fact that a scan
/// really adds a friend on a phone — is `swiftc -parse` plus a Mac/device check. What is proven here is every decision
/// that insert can take, and the shape of what it writes.
final class QRMutualScanFallbackTests: XCTestCase {
    private let ownId = Data(repeating: 0xAA, count: 8)
    private let peerId = Data(repeating: 0xBB, count: 8)
    private let peerXpk = Data(repeating: 0x11, count: 32)
    private let peerIk = Data(repeating: 0x22, count: 32)
    private let token = Data(repeating: 0x33, count: 16)

    private var peerURI: String {
        QRPayload.encodePairV2URI(
            userId: peerId, displayName: "Ana", x25519PublicKey: peerXpk,
            ed25519PublicKey: peerIk, token: token
        )
    }

    private func peerPayload() throws -> QRPayload {
        try QRPayload.decodeURI(peerURI)
    }

    private func appStateSource() throws -> String {
        try String(
            contentsOf: try repoRoot().appendingPathComponent("ios/LinkUp/AppState.swift"),
            encoding: .utf8
        )
    }

    private func repoRoot() throws -> URL {
        let env = ProcessInfo.processInfo.environment["LINKUP_REPO_ROOT"]
        // The pure harness copies product sources into a sandbox, so the source guards need the real checkout. The
        // harness exports it; without it these two tests fail loudly rather than pass vacuously.
        let path = try XCTUnwrap(env, "LINKUP_REPO_ROOT is not set: the source guards need the real checkout")
        return URL(fileURLWithPath: path)
    }

    // MARK: - 1. flag OFF: every path is the existing path (requirement 4)

    /// The load-bearing test. With the flag off, **no input can produce anything but `.existingPath`**, so
    /// `handleScannedQRURI` runs exactly the code it runs today: v2 → handshake, v1 → refused, own → refused,
    /// organizer → import, malformed → refused by the existing catch.
    func testFlagOffNeverChangesAnyScanOutcome() throws {
        let uris = [
            peerURI,                                                        // v2 from a peer
            Self.ownV2URI(ownId: ownId),                                     // v2 from this phone
            "linkup://pair?v=1&id=\(peerId.hexString)&n=Ana",                // v1, keyless
            "linkup://pair?v=1&id=\(ownId.hexString)&n=Me",                  // v1, own
            "linkup://org?v=1&kid=1&pk=\(String(repeating: "ab", count: 32))&l=Desk",
            "not a linkup uri",                                              // malformed
            "linkup://pair?v=3&id=\(peerId.hexString)&n=Ana",                // unknown version
        ]
        for uri in uris {
            XCTAssertEqual(
                QRMutualScanFallback.decide(uri: uri, ownUserId: ownId, enabled: false), .existingPath,
                "flag off must not decide anything for: \(uri)"
            )
        }
        // Same for the decoded-payload entry point, one case per payload kind.
        for payload in [
            try peerPayload(),
            try XCTUnwrap(try QRPayload.decodeURI(Self.ownV2URI(ownId: ownId))),
            try XCTUnwrap(try QRPayload.decodeURI("linkup://pair?v=1&id=\(peerId.hexString)&n=Ana")),
        ] {
            XCTAssertEqual(
                QRMutualScanFallback.decide(payload: payload, ownUserId: ownId, enabled: false), .existingPath
            )
        }
    }

    /// The flag itself is OFF when unset — the one default this feature must not get wrong (contrast
    /// `linkup.uwbRangeTokenExchange.v1`, whose field-test default is ON).
    func testTheFlagDefaultsToOffAndPersistsThroughTheDefaultsKey() throws {
        let suite = "qr-mutual-scan-fallback-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(QRMutualScanFallback.defaultsKey, "linkup.qrMutualScanFallback.v1")
        XCTAssertFalse(QRMutualScanFallback.isEnabled(in: defaults), "unset must be OFF")
        defaults.set(true, forKey: QRMutualScanFallback.defaultsKey)
        XCTAssertTrue(QRMutualScanFallback.isEnabled(in: defaults))
        defaults.set(false, forKey: QRMutualScanFallback.defaultsKey)
        XCTAssertFalse(QRMutualScanFallback.isEnabled(in: defaults))
    }

    // MARK: - 2. flag ON: the add, with exactly the handshake's four fields (requirement 1)

    func testFlagOnAddsTheFriendFromTheKeysTheCodeCarries() throws {
        let decision = QRMutualScanFallback.decide(payload: try peerPayload(), ownUserId: ownId, enabled: true)
        guard case let .addLocally(seed) = decision else {
            return XCTFail("expected .addLocally, got \(decision)")
        }
        XCTAssertEqual(seed.userId, peerId)
        XCTAssertEqual(seed.displayName, "Ana")
        XCTAssertEqual(seed.ed25519PublicKey, peerIk, "ik comes off the QR unchanged (32 B)")
        XCTAssertEqual(seed.x25519PublicKey, peerXpk, "pk comes off the QR unchanged (32 B)")
    }

    /// Indistinguishable = written by the same function, with the same four fields, as a completed handshake.
    ///
    /// `AppState.addOrUpdateFriend(userId:name:ed25519PublicKey:x25519PublicKey:)` is the single writer both pairing
    /// paths use: `handleIncomingReceipt` and `confirmResponderSAS` call it from `PairedPeerResult` after the handshake,
    /// and the fallback calls it from `Seed` after a scan. This guard pins that the argument labels are the same
    /// quadruple in every call site — if the fallback ever wrote a `PairedFriend` another way (no `ik`, no `pk`, a
    /// different name field), this fails. (A compiled `AppState` is a Mac check; this is the Linux half.)
    func testTheFallbackAndTheHandshakeWriteTheFriendThroughTheSameCall() throws {
        let source = try appStateSource()
        let flat = source.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        let callPrefix = "addOrUpdateFriend("
        let labels = ["userId:", "name:", "ed25519PublicKey:", "x25519PublicKey:"]

        // The argument list: the window right after the call's `(`, wide enough for four labelled arguments.
        var sites: [String] = []
        var search = flat.startIndex
        while let range = flat.range(of: callPrefix, range: search..<flat.endIndex) {
            let tail = flat[range.upperBound...]
            sites.append(String(tail.prefix(240)))
            search = range.upperBound
        }
        XCTAssertGreaterThanOrEqual(sites.count, 3,
                                    "expected the two handshake completions plus the fallback: got \(sites.count)")

        func passesLabelsInOrder(_ site: String) -> Bool {
            var cursor = site.startIndex
            for label in labels {
                guard let found = site.range(of: label, range: cursor..<site.endIndex) else { return false }
                cursor = found.upperBound
            }
            return true
        }

        var ordered = 0
        for site in sites where passesLabelsInOrder(site) {
            ordered += 1
        }
        XCTAssertEqual(ordered, sites.count,
                       "every addOrUpdateFriend call must pass id, name, ik, pk in that order: \(sites)")
    }

    /// The display name goes through the same truncation the encoder uses, so a long name is stored the way the other
    /// phone shows it rather than 33 bytes long.
    func testALongDisplayNameIsTruncatedExactlyLikeTheEncoder() throws {
        var payload = try peerPayload()
        if case let .pairV2(id, _, xpk, ik, t) = payload {
            payload = .pairV2(
                userId: id, displayName: String(repeating: "η", count: 40),
                x25519PublicKey: xpk, ed25519PublicKey: ik, token: t
            )
        }
        guard case let .addLocally(seed) = QRMutualScanFallback.decide(
            payload: payload, ownUserId: ownId, enabled: true
        ) else {
            return XCTFail("expected .addLocally")
        }
        XCTAssertEqual(seed.displayName, PeerIdentity.truncateDisplayName(String(repeating: "η", count: 40)))
        XCTAssertLessThanOrEqual(seed.displayName.utf8.count, 32)
    }

    // MARK: - 3. flag ON still fails closed (requirement 3)

    func testFlagOnStillRefusesYourOwnCode() throws {
        let ownURI = Self.ownV2URI(ownId: ownId)
        XCTAssertEqual(
            QRMutualScanFallback.decide(uri: ownURI, ownUserId: ownId, enabled: true), .refuse(.ownCode),
            "scanning your own code must still be refused with the flag on"
        )
        XCTAssertEqual(QRMutualScanFallback.refusalMessage(.ownCode), "That's your own LinkUp QR code.")

        // The refusal is about identity, not about the code: the same code on the OTHER phone is a peer code and is
        // added normally. (This is what makes the mutual scan work — each phone adds the other's code.)
        guard case let .addLocally(seed) = QRMutualScanFallback.decide(
            uri: ownURI, ownUserId: peerId, enabled: true
        ) else {
            return XCTFail("the same code scanned by the other phone must be added, not refused")
        }
        XCTAssertEqual(seed.userId, ownId)
        XCTAssertEqual(seed.displayName, "Me")
    }

    func testFlagOnRefusesAKeylessV1CodeAndNeverResurrectsV1() throws {
        let v1 = "linkup://pair?v=1&id=\(peerId.hexString)&n=Ana"
        XCTAssertEqual(
            QRMutualScanFallback.decide(uri: v1, ownUserId: ownId, enabled: true), .refuse(.v1Keyless)
        )
        // The message is the existing one, so the refuse reads exactly as it does today.
        XCTAssertEqual(QRMutualScanFallback.refusalMessage(.v1Keyless), "Ask your friend to update LinkUp.")
        // And a v1 payload has no keys to add, by construction.
        if case let .pair(userId, name) = try QRPayload.decodeURI(v1) {
            XCTAssertEqual(userId, peerId)
            XCTAssertEqual(name, "Ana")
        } else {
            XCTFail("a v=1 URI must decode to .pair")
        }
    }

    func testFlagOnRefusesMalformedAndUndecodablePayloads() {
        for uri in [
            "",
            "hello",
            "linkup://pair?v=2",
            "linkup://pair?v=2&id=\(peerId.hexString)&n=Ana",                       // no pk/ik/t
            "linkup://pair?v=2&id=nothex&n=Ana&pk=x&ik=y&t=z",
            "linkup://pair?v=9&id=\(peerId.hexString)&n=Ana",
            "linkup://org?v=1&kid=1&pk=abcd&l=x",
        ] {
            XCTAssertEqual(
                QRMutualScanFallback.decide(uri: uri, ownUserId: ownId, enabled: true), .refuse(.malformed),
                "must refuse: \(uri)"
            )
        }
        XCTAssertEqual(
            QRMutualScanFallback.refusalMessage(.malformed),
            "That link didn't work. Ask your friend to show their LinkUp code again."
        )
    }

    /// A v2 payload whose keys are not 32 bytes cannot come out of the decoder, but the decision refuses it anyway:
    /// fail-closed does not depend on a decoder staying strict.
    func testFlagOnRefusesAKeyOfTheWrongLength() throws {
        let shortXpk = Data(repeating: 0x11, count: 31)
        let shortIk = Data(repeating: 0x22, count: 31)
        let payloads: [QRPayload] = [
            .pairV2(userId: peerId, displayName: "Ana", x25519PublicKey: shortXpk,
                    ed25519PublicKey: peerIk, token: token),
            .pairV2(userId: peerId, displayName: "Ana", x25519PublicKey: peerXpk,
                    ed25519PublicKey: shortIk, token: token),
            .pairV2(userId: peerId, displayName: "Ana", x25519PublicKey: Data(),
                    ed25519PublicKey: Data(), token: token),
        ]
        for payload in payloads {
            XCTAssertEqual(
                QRMutualScanFallback.decide(payload: payload, ownUserId: ownId, enabled: true),
                .refuse(.malformed)
            )
        }
    }

    /// An organizer QR is not a friend code: the fallback declines it and the existing (AUDIT-2 confirmation) path
    /// handles it, flag or no flag.
    func testFlagOnLeavesOrganizerCodesToTheExistingPath() throws {
        let org = "linkup://org?v=1&kid=1&pk=\(Data(repeating: 0xAB, count: 32).hexString)&l=Desk"
        XCTAssertEqual(
            QRMutualScanFallback.decide(uri: org, ownUserId: ownId, enabled: true), .existingPath
        )
        XCTAssertEqual(
            QRMutualScanFallback.decide(uri: org, ownUserId: ownId, enabled: false), .existingPath
        )
    }

    // MARK: - 4. no wire change, no new opcode, same writer (requirements 1 and 2)

    /// The module that decides cannot send anything: it names no frame type, no relay, no BLE surface and no signature
    /// API. If this ever fails, the feature stopped being "skip the round-trip" and became a wire change.
    func testTheFallbackModuleCannotBuildAFrameOrReachTheRadio() throws {
        let source = try String(
            contentsOf: try repoRoot().appendingPathComponent("ios/LinkUp/Protocol/QRMutualScanFallback.swift"),
            encoding: .utf8
        )
        // Comments are allowed to *describe* the wire; only code is checked. Strip them first.
        var inBlockComment = false
        let code = source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if inBlockComment {
                    if trimmed.contains("*/") { inBlockComment = false }
                    return ""
                }
                if trimmed.hasPrefix("/*") {
                    if !trimmed.contains("*/") { inBlockComment = true }
                    return ""
                }
                return trimmed.hasPrefix("//") ? "" : String(line)
            }
            .joined(separator: "\n")

        for forbidden in [
            "LinkUpFrame", "friendReq", "friendAck", "friendConfirm", "FrameType", "relayEngine",
            "bleManager", "PairingEngine(", "signature", "send(", "originate(",
            "import CoreBluetooth", "import CryptoKit", "import Network", "import UIKit", "import OSLog",
        ] {
            XCTAssertFalse(code.contains(forbidden), "the fallback module's code must not mention \(forbidden)")
        }
        XCTAssertTrue(source.contains("#if DEBUG"), "the whole module must be DEBUG-only")
    }

    /// The one insert in the scan handler: it must call the pure decision, add the friend through the same writer a
    /// completed handshake uses (`addOrUpdateFriend(userId:name:ed25519PublicKey:x25519PublicKey:)`), and must not
    /// start the handshake it is replacing. Flag off, the block is skipped entirely.
    func testTheScanHandlerAddsThroughTheHandshakeWriterAndNeverStartsTheHandshake() throws {
        let source = try appStateSource()
        let marker = "QR-MUTUAL-SCAN-FALLBACK (DEBUG, default OFF): add the friend from the keys"
        let start = try XCTUnwrap(source.range(of: marker)?.lowerBound, "the fallback insert is missing")
        let rest = source[start...]
        let end = try XCTUnwrap(rest.range(of: "\n                #endif")?.lowerBound, "the insert is not closed")
        let block = String(rest[..<end])

        XCTAssertTrue(block.contains("if qrMutualScanFallbackEnabled {"), "the insert must be behind the flag")
        XCTAssertTrue(block.contains("QRMutualScanFallback.decide(payload: payload, ownUserId: ownUserId"),
                      "the insert must use the pure decision")
        XCTAssertTrue(block.contains("addOrUpdateFriend("), "the insert must use the handshake's writer")
        XCTAssertTrue(block.contains("ed25519PublicKey: seed.ed25519PublicKey"))
        XCTAssertTrue(block.contains("x25519PublicKey: seed.x25519PublicKey"))
        XCTAssertFalse(block.contains("startOutboundPairing"), "the fallback must not start the handshake")
        XCTAssertFalse(block.contains("relayEngine"), "the fallback must queue no frame")
        XCTAssertFalse(block.contains("requestUrgentDelivery"), "the fallback needs no BLE nudge")
    }

    // MARK: - Helpers

    /// A `v=2` URI that carries `ownId`, i.e. this phone's own code, built with the real encoder.
    private static func ownV2URI(ownId: Data) -> String {
        QRPayload.encodePairV2URI(
            userId: ownId,
            displayName: "Me",
            x25519PublicKey: Data(repeating: 0x44, count: 32),
            ed25519PublicKey: Data(repeating: 0x55, count: 32),
            token: Data(repeating: 0x66, count: 16)
        )
    }
}
