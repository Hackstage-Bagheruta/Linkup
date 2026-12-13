import Foundation
import XCTest
@testable import LinkUp

/// PAIR-ONCE-BROKEN (7a355ed6) P0 — iOS half.
///
/// After two phones have paired once they could not pair again without wiping the app: the pairing
/// engine's consumed-token cache (`PairingEngine.consumedTokenHashes`) was a bare
/// `SHA-256(t) -> expiry` map with no record of which peer spent the token, it survived an unpair, and
/// `AppState.removeFriend` never touched the engine. A second attempt presenting the SAME QR payload was
/// refused `.usedToken` and the UI said nothing.
///
/// The fix binds each consumed token to the peer that spent it and releases exactly that peer's entries
/// when the friendship ends (`PairingEngine.onFriendUnpaired`, called from `AppState.removeFriend`), so
/// the two ex-friends can pair again while a stranger holding the same QR is still refused.
///
/// These mirror `PairOnceBrokenTest` (Android JVM), which is the runnable proof; the XCTest suite needs
/// Xcode, so this file is the Mac-lane counterpart.
final class PairOnceBrokenTests: XCTestCase {

    private func keys(_ byte: UInt8) throws -> DeviceKeyStore {
        try DeviceKeyStore(
            ed25519SeedData: Data(repeating: byte, count: 32),
            x25519PrivateData: Data(repeating: byte &+ 1, count: 32)
        )
    }

    private let idA = Data([0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1, 0xa1])
    private let idB = Data([0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2, 0xb2])
    private let idC = Data([0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3, 0xc3])

    /// One full v2.2 handshake, A scanning B's QR. Returns B's FRIEND_REQ outcome so a refusal is visible.
    @discardableResult
    private func handshake(
        _ pairingA: PairingEngine,
        _ pairingB: PairingEngine,
        qrURI: String,
        label: String,
        now base: UInt32 = 1_000
    ) throws -> FriendReqOutcome {
        let scanned = try QRPayload.decodeURI(qrURI)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: base)
        let outcome = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(try reqFrame.encode()), now: base + 1)
        guard case let .promptAndSendAck(promptB, ackFrame) = outcome else { return outcome }

        let ackOutcome = pairingA.handleIncomingFriendAck(try LinkUpFrame.decode(try ackFrame.encode()), now: base + 2)
        guard case let .showSAS(sessionA) = ackOutcome else {
            XCTFail("\(label): A rejected B's FRIEND_ACK -> \(ackOutcome)")
            return outcome
        }
        XCTAssertEqual(sessionA.sasCode, promptB.sasCode, "\(label): SAS mismatch")

        // B confirms FIRST (the proven iOS order): B waits for A's FRIEND_CONFIRM, then completes on it.
        XCTAssertEqual(pairingB.confirmOnResponder(now: base + 3), .waitingForInitiatorConfirm,
                       "\(label): B did not enter waitingForInitiatorConfirm")

        let confirmFrame = try XCTUnwrap(try pairingA.confirmOnInitiator(now: base + 4), "\(label): no FRIEND_CONFIRM")
        let confirmOutcome = pairingB.handleIncomingFriendConfirm(
            try LinkUpFrame.decode(try confirmFrame.encode()), now: base + 5
        )
        guard case let .completed(peerOnB, receiptFrame) = confirmOutcome else {
            XCTFail("\(label): B did not complete -> \(confirmOutcome)")
            return outcome
        }
        XCTAssertEqual(peerOnB.userId, idA, "\(label): B stored the wrong friend")

        let receiptOutcome = pairingA.handleIncomingReceipt(try LinkUpFrame.decode(try receiptFrame.encode()))
        guard case let .completed(peerOnA) = receiptOutcome else {
            XCTFail("\(label): A did not finalize on B's RECEIPT")
            return outcome
        }
        XCTAssertEqual(peerOnA.userId, idB, "\(label): A stored the wrong friend")
        return outcome
    }

    // MARK: - The fix: the same QR payload works again after an unpair

    func testRePairAfterUnpairWithSameQrPayload() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)

        try handshake(pairingA, pairingB, qrURI: qr, label: "round 1", now: 1_000)

        // Unpair: exactly what AppState.removeFriend now does.
        pairingB.onFriendUnpaired(idA)

        // Re-pair with the SAME payload (friend re-shows the same code / initiator re-opens a saved one).
        let round2 = try handshake(pairingA, pairingB, qrURI: qr, label: "round 2", now: 1_100)
        guard case .promptAndSendAck = round2 else {
            return XCTFail("re-pairing with the same QR payload after an unpair must be allowed, got \(round2)")
        }
    }

    func testRePairAfterUnpairWithFreshTokenAlsoWorks() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))

        try handshake(pairingA, pairingB,
                      qrURI: pairingB.buildPairV2URI(displayName: "Bella", now: 1_000),
                      label: "round 1", now: 1_000)
        pairingB.onFriendUnpaired(idA)
        let round2 = try handshake(pairingA, pairingB,
                                   qrURI: pairingB.buildPairV2URI(displayName: "Bella", now: 1_100),
                                   label: "round 2", now: 1_100)
        guard case .promptAndSendAck = round2 else { return XCTFail("got \(round2)") }
    }

    // MARK: - Security invariant: the token stays dead for everyone else

    func testAConsumedTokenIsStillRejectedForADifferentPeer() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)
        try handshake(pairingA, pairingB, qrURI: qr, label: "A with B", now: 1_000)

        // A is unpaired, so A may re-pair from the same payload...
        pairingB.onFriendUnpaired(idA)

        // ...but a stranger C who swept the same QR must still be refused. This is why the fix flags
        // the entry instead of deleting it.
        let pairingC = PairingEngine(ownId: idC, deviceKeys: try keys(0x33))
        let scanned = try QRPayload.decodeURI(qr)
        let (reqFrame, _) = try pairingC.startOutboundPairing(scannedV2: scanned, ownName: "Carol", now: 1_100)
        let outcome = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(try reqFrame.encode()), now: 1_101)
        guard case let .drop(reason) = outcome else {
            return XCTFail("a token consumed by peer A must still refuse peer C, got \(outcome)")
        }
        XCTAssertEqual(reason, .usedToken)
    }

    // MARK: - The other state that outlives an unpair: a pending SAS prompt

    /// Alex's second suspect: a prompt that stays pending after an unpair makes every later request fail
    /// `.promptBusy` with nothing on screen explaining it.
    func testAPendingPromptDoesNotWedgeRePairingAfterUnpair() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)

        // Round 1 stops at the prompt: B never confirms, so the prompt is still pending.
        let scanned = try QRPayload.decodeURI(qr)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: 1_000)
        let first = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(try reqFrame.encode()), now: 1_001)
        guard case .promptAndSendAck = first else { return XCTFail("expected a prompt, got \(first)") }
        XCTAssertNotNil(pairingB.activeInboundPrompt, "the prompt must still be pending")

        // Unpair while that prompt is open.
        pairingB.onFriendUnpaired(idA)
        XCTAssertNil(pairingB.activeInboundPrompt, "unpair must clear the pending prompt for that peer")

        // A second attempt must not be refused promptBusy.
        let second = try handshake(pairingA, pairingB, qrURI: qr, label: "round 2 after pending prompt", now: 2_000)
        guard case .promptAndSendAck = second else {
            return XCTFail("a stale prompt must not wedge re-pairing, got \(second)")
        }
    }

    // MARK: - Field data: a FRESH pair is not blocked by any pairing guard

    /// Two iPhones on 27103fb: S sends FRIEND_REQ, Q shows the six digits, and the ACK never lands on S.
    /// That is a FRESH pair, so no consumed-token / promptBusy guard can be behind it — the engine emits
    /// and accepts the ACK correctly here, which isolates the field symptom to ACK delivery.
    func testAFreshPairIsNotBlockedByAnyGuard() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)

        let scanned = try QRPayload.decodeURI(qr)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: 1_000)
        let first = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(try reqFrame.encode()), now: 1_001)
        guard case let .promptAndSendAck(_, ackFrame) = first else {
            return XCTFail("a fresh pair must not hit usedToken/promptBusy, got \(first)")
        }
        let ackOutcome = pairingA.handleIncomingFriendAck(try LinkUpFrame.decode(try ackFrame.encode()), now: 1_002)
        guard case .showSAS = ackOutcome else {
            return XCTFail("the responder's ACK must be accepted on a fresh pair, got \(ackOutcome)")
        }
    }

    /// The only guard that can swallow a real ACK is `.unknownReq`: the initiator's session is gone when
    /// it arrives. On a fresh pair the session is present (test above), so a lost ACK in the field is
    /// transport, not this guard. Task 632ae482 owns the copy of the timeout that the user ends up seeing.
    func testAnAckForARetiredInitiatorSessionIsDroppedUnknownReq() throws {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: try keys(0x11))
        let pairingB = PairingEngine(ownId: idB, deviceKeys: try keys(0x22))
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)

        let scanned = try QRPayload.decodeURI(qr)
        let (reqFrame, _) = try pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: 1_000)
        let first = pairingB.handleIncomingFriendReq(try LinkUpFrame.decode(try reqFrame.encode()), now: 1_001)
        guard case let .promptAndSendAck(_, ackFrame) = first else { return XCTFail("expected a prompt") }

        pairingA.cancelOutboundPairing()
        let late = pairingA.handleIncomingFriendAck(try LinkUpFrame.decode(try ackFrame.encode()), now: 1_002)
        guard case let .drop(reason) = late else { return XCTFail("expected a drop, got \(late)") }
        XCTAssertEqual(reason, .unknownReq)
    }

    /// The initiator's ACK timeout must be attributed to the initiator, not the responder.
    func testInitiatorAckTimeoutIsAttributedToTheInitiator() {
        let pairingA = PairingEngine(ownId: idA, deviceKeys: (try? keys(0x11))!)
        _ = PairingEngine(ownId: idB, deviceKeys: (try? keys(0x22))!)
        // No peer scanned: the outbound wait starts at startOutboundPairing. Use the v2 QR of a third
        // engine so the session exists.
        let pairingB = PairingEngine(ownId: idB, deviceKeys: (try? keys(0x22))!)
        let qr = pairingB.buildPairV2URI(displayName: "Bella", now: 1_000)
        guard let scanned = try? QRPayload.decodeURI(qr),
              let (_, _) = try? pairingA.startOutboundPairing(scannedV2: scanned, ownName: "Alex", now: 1_000) else {
            return XCTFail("could not start the outbound pairing")
        }
        let events = pairingA.tickTimeouts(now: 1_000 + PairingEngine.outboundAckTimeoutSec + 1)
        XCTAssertEqual(events.count, 1)
        if case let .outboundAckTimeout(name) = events[0] {
            XCTAssertEqual(name, "Bella")
        } else {
            XCTFail("expected .outboundAckTimeout, got \(events[0])")
        }
    }
}
