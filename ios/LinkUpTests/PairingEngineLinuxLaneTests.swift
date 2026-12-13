import Foundation
import XCTest
#if canImport(LinkUp)
@testable import LinkUp
#endif

/// FIRST-COMPILE GUARD for `PairingEngine.swift` (task 632ae482, alex 2026-12-13).
///
/// `feat/field-build-all` passed a "Linux lane 240/0" and then failed its first Xcode build at
/// `PairingEngine.swift:1032` — `operator '<=' requires that 'PairingEngine.ConsumedToken' conform to
/// 'BinaryInteger'` — because the token-replay prune still compared `ts <= $0.value` after the cache values became a
/// `ConsumedToken` struct. No Linux lane compiled `PairingEngine.swift` at all, since `PairingCrypto.swift` needs
/// CryptoKit and Security, and the scope lint cannot see type errors.
///
/// This suite is the harness that compiles the real state machine (`tools/ios/pairing_engine_pure_tests.sh`): the
/// engine is copied byte-identically and only `PairingCrypto`/`DeviceKeyStore` are stubbed, so **any** type error in
/// `PairingEngine.swift` — including one inside a closure like that prune — is a compile failure here, before a Mac is
/// involved. The behaviours below run two real engines against each other, so the file is not dead weight.
///
/// What this lane cannot prove: real Curve25519 (the stub's "signature" is a keyed digest), the Keychain, and anything
/// on a phone. `Low2PairingV13Tests` remains the Xcode suite for the cryptography; this one is about the type-check and
/// the guard order.
final class PairingEngineLinuxLaneTests: XCTestCase {
    private let scannerId = Data([0x51, 1, 2, 3, 4, 5, 6, 7])      // S, the initiator
    private let showerId = Data([0x52, 1, 2, 3, 4, 5, 6, 7])       // Q, the responder
    private let token = Data(repeating: 0x7A, count: 16)
    /// The peer's keys as the SCANNED QR carries them: in this lane both engines are built from the same
    /// `DeviceKeyStore` seed, so the shower's real `ik`/`pk` are these. (A wrong key here is exactly how S rejects a
    /// genuine ACK as `badSignature`, which is why the fixture uses the true pair rather than a convenient one.)
    private let showerIk = Data(repeating: 0x11, count: 32)
    private let showerXpk = Data(repeating: 0x22, count: 32)

    private func makeEngine(ownId: Data, now: UInt32 = 1_000) -> PairingEngine {
        let engine = PairingEngine(
            ownId: ownId,
            // `try!`: the real DeviceKeyStore init throws on iOS; the Linux stub does not (a warning there only).
            deviceKeys: try! DeviceKeyStore(ed25519SeedData: Data(repeating: 0x11, count: 32),
                                       x25519PrivateData: Data(repeating: 0x22, count: 32)),
            initialNow: now,
            nowProvider: { now },
            randomBytesProvider: { Data(repeating: 0x33, count: $0) }
        )
        engine.setActiveQRToken(token: token, expiresAt: now + 600, issuedAt: now)
        return engine
    }

    /// The prune that broke the Xcode build, exercised as behaviour: a consumed token stops being refused once its
    /// cache entry (expiry + clock skew) has passed. The closure is the one that did not type-check.
    func testTheConsumedTokenCachePrunesAtItsExpiry() {
        let engine = makeEngine(ownId: showerId)
        engine.markTokenConsumed(token, expiresAt: 1_100)

        XCTAssertTrue(engine.isTokenConsumed(token, now: 1_050), "inside the cache window")
        XCTAssertTrue(engine.tickTimeouts(now: 1_050).isEmpty)
        XCTAssertTrue(engine.isTokenConsumed(token, now: 1_050), "the tick must not prune a live entry")

        // Well past expiry + BLEConstants.clockSkewSec: the entry goes, and the token is usable again.
        XCTAssertTrue(engine.tickTimeouts(now: 1_100 + UInt32(BLEConstants.clockSkewSec) + 10).isEmpty)
        XCTAssertFalse(engine.isTokenConsumed(token, now: 1_100 + UInt32(BLEConstants.clockSkewSec) + 10),
                       "the prune must read the entry's expiresAt, not the entry itself")
    }

    /// The shipped handshake, end to end, on two engines: REQ -> ACK -> the same six-digit code on both phones. This is
    /// the path the field run's "Q shows codes, S never matches an ACK" was supposed to walk, and it is the guard order
    /// (reqMsgId, dst, expiry, signature, ackProof) that decides an ACK is accepted.
    func testTheHandshakeProducesTheSameCodeOnBothPhones() throws {
        let scanner = makeEngine(ownId: scannerId)
        let shower = makeEngine(ownId: showerId)
        shower.setActiveQRToken(token: token, expiresAt: 1_600, issuedAt: 1_000)

        let (request, _) = try scanner.startOutboundPairing(
            peerUserId: showerId, peerDisplayName: "Rares",
            peerX25519PublicKey: showerXpk, peerEd25519PublicKey: showerIk,
            token: token, ownName: "Ania"
        )
        guard case let .promptAndSendAck(prompt, ackFrame) = shower.handleIncomingFriendReq(
            try LinkUpFrame.decode(try request.encode()), now: 1_001
        ) else { return XCTFail("Q must answer a valid REQ") }

        guard case let .showSAS(session) = scanner.handleIncomingFriendAck(ackFrame, now: 1_002) else {
            return XCTFail("S must accept the ACK it asked for")
        }
        XCTAssertEqual(session.sasCode, prompt.sasCode, "both phones must show one code")
        XCTAssertNotNil(session.nonceB)
    }

    /// The initiator's 30 s wait, which is what the field run's wrong copy came from: no ACK inside
    /// `outboundAckTimeoutSec` retires the session, and an ACK that arrives afterwards can only be `unknownReq`.
    func testAnUnansweredRequestTimesOutAndALateAckIsUnknownReq() throws {
        let scanner = makeEngine(ownId: scannerId)
        let shower = makeEngine(ownId: showerId)
        shower.setActiveQRToken(token: token, expiresAt: 1_600, issuedAt: 1_000)

        let (request, _) = try scanner.startOutboundPairing(
            peerUserId: showerId, peerDisplayName: "Rares",
            peerX25519PublicKey: showerXpk, peerEd25519PublicKey: showerIk,
            token: token, ownName: "Ania"
        )
        guard case let .promptAndSendAck(_, ackFrame) = shower.handleIncomingFriendReq(
            try LinkUpFrame.decode(try request.encode()), now: 1_001
        ) else { return XCTFail("Q must answer a valid REQ") }

        let late = 1_000 + PairingEngine.outboundAckTimeoutSec + 1
        let events = scanner.tickTimeouts(now: late)
        XCTAssertEqual(events.count, 1)
        guard case .outboundAckTimeout = events[0] else { return XCTFail("expected outboundAckTimeout") }
        XCTAssertNil(scanner.outboundSession, "the initiator gives up at outboundAckTimeoutSec")

        guard case .drop(let reason) = scanner.handleIncomingFriendAck(ackFrame, now: late) else {
            return XCTFail("a late ACK must not start a session")
        }
        XCTAssertEqual(reason.rawValue, "unknown_req")
    }

    /// A second REQ from the same peer while our prompt is open is `prompt_busy`, and the token is left unused: the
    /// idempotence the stale-bond retry depends on, so a retried route can never show two codes.
    func testASecondRequestIsDroppedPromptBusyAndLeavesTheTokenUnused() throws {
        let scanner = makeEngine(ownId: scannerId)
        let shower = makeEngine(ownId: showerId)
        shower.setActiveQRToken(token: token, expiresAt: 1_600, issuedAt: 1_000)

        let (request, _) = try scanner.startOutboundPairing(
            peerUserId: showerId, peerDisplayName: "Rares",
            peerX25519PublicKey: showerXpk, peerEd25519PublicKey: showerIk,
            token: token, ownName: "Ania"
        )
        let decoded = try LinkUpFrame.decode(try request.encode())
        guard case .promptAndSendAck = shower.handleIncomingFriendReq(decoded, now: 1_001) else {
            return XCTFail("first REQ opens the prompt")
        }
        guard case .drop(let reason) = shower.handleIncomingFriendReq(decoded, now: 1_002) else {
            return XCTFail("a second REQ must not open a second prompt")
        }
        XCTAssertEqual(reason.rawValue, PairingDropReason.promptBusy.rawValue)
        XCTAssertFalse(shower.isTokenConsumed(token, now: 1_002), "the token stays unused for the live prompt")
    }
}
