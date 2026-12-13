import XCTest
@testable import LinkUp

/// ANNOUNCE-PEER-RELAY (iOS): an announcement relayed PHONE TO PHONE must validate exactly like one fetched from
/// the web.
///
/// Reference behaviour and the full runnable proof live in `core/announce/ingest.mjs` +
/// `core/announce/ingest.test.mjs` (26 tests, `node --test`). This file covers the same rules at the two iOS seams
/// they land on — the §5.3 announcement gate (`AnnouncementDTO.announcementGate`) and the single receive path
/// (`RelayEngine.receive` / `AppState.handleIncomingRawFrame`) — so an iOS regression is caught by `xcodebuild test`
/// and not only by the core suite.
///
/// Frames are built with the app's own signer (`OrganizerAnnouncementSigner`, DEBUG demo key), i.e. the same bytes
/// the desk produces, never hand-written ones.
final class AnnouncementPeerRelayTests: XCTestCase {
    private let t0: UInt64 = 1_797_080_000
    private let peerId = Data(repeating: 0x22, count: 8)
    private let ownId = Data(repeating: 0x44, count: 8)

    // MARK: - Helpers

    /// A key store that trusts the debug demo organizer key (key_id 1), and the unlocked signer for it.
    private func trustingStore() throws -> (OrganizerKeyStore, UnlockedOrganizerSigningKey) {
        let store = try OrganizerKeyStore()
        let pk = try XCTUnwrap(Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex))
        try store.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1 (debug only)")
        let signer = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex,
            in: store
        ).get()
        return (store, signer)
    }

    /// A correctly signed organizer ALERT, encoded exactly as it goes on the wire.
    private func signedAlert(
        text: String = "Gates open at 18:00",
        ttlSec: UInt16 = 600,
        createdAt: UInt64? = nil,
        msgId: Data? = nil
    ) throws -> Data {
        let (store, signer) = try trustingStore()
        let frame = try OrganizerAnnouncementSigner.makeSignedAlertFrame(
            text: text,
            ttlSec: ttlSec,
            now: UInt32(clamping: createdAt ?? t0),
            signingKey: signer,
            keyStore: store,
            msgId: msgId ?? Data([0x01, 0x12, 0x23, 0x34, 0x45, 0x56, 0x67, 0x78])
        ).get()
        return try frame.encode()
    }

    /// The desk's `GET /device/v1/announcements` row for `raw`: every mirror field copied from the frame.
    private func row(for raw: Data, overrides: [String: Any] = [:]) throws -> AnnouncementDTO {
        let frame = try LinkUpFrame.decode(raw)
        let payload = try XCTUnwrap(frame.broadcastPayload)
        let json: [String: Any] = [
            "msg_id": frame.msgId.hexString,
            "kind": payload.kind == .alert ? "alert" : "stage",
            "key_id": Int(payload.keyId),
            "created_at": Int(frame.createdAt),
            "ttl_sec": Int(frame.ttlSec),
            "expires_ts": Int(frame.expiresAt),
            "frame_hex": raw.hexString,
        ].merging(overrides) { _, new in new }
        let data = try JSONSerialization.data(withJSONObject: json)
        return try JSONDecoder().decode(AnnouncementDTO.self, from: data)
    }

    private func emptyStore() throws -> OrganizerKeyStore {
        try OrganizerKeyStore()
    }

    // MARK: - 1. A peer is a courier, never an authority

    /// The relayed copy of a frame whose organizer key this phone does not have is HELD, never displayed: a peer
    /// cannot make its own key (or a key it invented) trusted by handing the frame over.
    func testPeerForwardedFrameWithUnknownKeyIsHeldAndNotDisplayed() throws {
        let raw = try signedAlert()
        let engine = RelayEngine(ownId: ownId, keyStore: try emptyStore())

        let outcome = engine.receive(rawFrame: raw, now: t0, peerId: peerId)

        XCTAssertEqual(outcome, .drop(.unknownKey), "an unverifiable relayed frame is a drop, not a delivery")
        XCTAssertTrue(OrganizerFrameKeyWaitlist.shouldHold(outcome: outcome), "a missing key is a wait")
        XCTAssertNil(outcome.deliveredFrame, "nothing reaches organizerAlerts")
    }

    /// The same bytes are delivered once the key is there — proof that the peer's identity was never the gate.
    func testSameBytesDeliverOnceTheKeyExistsRegardlessOfPeer() throws {
        let raw = try signedAlert(text: "Main Stage starts now")
        let (store, _) = try trustingStore()
        let engine = RelayEngine(ownId: ownId, keyStore: store)

        let outcome = engine.receive(rawFrame: raw, now: t0, peerId: peerId)

        guard case let .deliver(frame, _) = outcome else {
            return XCTFail("expected deliver, got \(outcome.fixtureExpectedString)")
        }
        XCTAssertEqual(frame.broadcastPayload?.alertText, "Main Stage starts now")
        // §7.1: src_id is SHA-256(organizer pk)[0..<8] — the peer's id appears nowhere in the frame.
        let pk = try XCTUnwrap(Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex))
        XCTAssertEqual(frame.srcId, PairingCrypto.sha256(pk).prefix(8))
        XCTAssertNotEqual(frame.srcId, peerId, "the courier is not the organizer")
        XCTAssertEqual(frame.signature?.count, BLEConstants.signatureSize, "the desk's signature is intact")
    }

    /// A frame whose `src_id` is not `SHA-256(pk)[0..8]` is refused by name, and is NOT waiting for a key — so no
    /// peer can park a forgery on the waitlist and hope a later key blesses it.
    func testFrameWithWrongOrganizerSourceIsRefusedAndNeverHeld() throws {
        var raw = try signedAlert()
        // Rewrite src_id (header offset 20..<28) to something that is not the demo key's.
        raw.replaceSubrange(20..<28, with: Data(repeating: 0xAB, count: 8))
        let (store, _) = try trustingStore()
        let engine = RelayEngine(ownId: ownId, keyStore: store)

        let outcome = engine.receive(rawFrame: raw, now: t0, peerId: peerId)

        XCTAssertEqual(outcome, .drop(.organizerSource))
        XCTAssertFalse(OrganizerFrameKeyWaitlist.shouldHold(outcome: outcome), "a verdict is never a wait")
    }

    /// A tampered signature is a verdict too: nothing displayed, nothing held.
    func testTamperedSignatureIsRefusedAndNeverHeld() throws {
        var raw = try signedAlert()
        raw[raw.count - 1] ^= 0xFF
        let (store, _) = try trustingStore()
        let engine = RelayEngine(ownId: ownId, keyStore: store)

        let outcome = engine.receive(rawFrame: raw, now: t0, peerId: peerId)

        XCTAssertEqual(outcome, .drop(.badSignature))
        XCTAssertFalse(OrganizerFrameKeyWaitlist.shouldHold(outcome: outcome))
    }

    // MARK: - 2. Delivery realities

    /// The waitlist verifies through the ordinary receive path: held while the key is missing, delivered once it
    /// exists, and never delivered twice.
    func testHeldFrameIsReVerifiedWhenTheKeyArrives() throws {
        let raw = try signedAlert(text: "Bridge closed, use the north entrance")
        let store = try emptyStore()
        let engine = RelayEngine(ownId: ownId, keyStore: store)
        let waitlist = OrganizerFrameKeyWaitlist()

        let first = engine.receive(rawFrame: raw, now: t0, peerId: peerId)
        XCTAssertTrue(OrganizerFrameKeyWaitlist.shouldHold(outcome: first))
        XCTAssertTrue(waitlist.hold(raw))
        XCTAssertEqual(waitlist.count, 1)
        XCTAssertFalse(waitlist.hold(raw), "the same bytes are held once, however many peers relay them")
        XCTAssertEqual(waitlist.count, 1)

        // Still no key: the drain must put the frame back, not drop it and not deliver it.
        XCTAssertEqual(waitlist.drain { frame in
            !OrganizerFrameKeyWaitlist.shouldHold(outcome: engine.receive(rawFrame: frame, now: t0))
        }, 0)
        XCTAssertEqual(waitlist.count, 1)

        // The organizer key arrives (the QR-confirm flow calls this): the held frame is verified now.
        let pk = try XCTUnwrap(Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex))
        try store.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1 (debug only)")

        XCTAssertEqual(waitlist.drain { frame in
            !OrganizerFrameKeyWaitlist.shouldHold(outcome: engine.receive(rawFrame: frame, now: t0))
        }, 1)
        XCTAssertEqual(waitlist.count, 0)
    }

    /// One `msg_id`, one announcement — whichever path saw it first. Both paths end in the same engine, which is
    /// what makes this true without a second dedup set.
    func testSameAnnouncementOverBothPathsIsDeliveredOnce() throws {
        // HTTP first, then the same announcement relayed over BLE.
        let (httpFirstStore, _) = try trustingStore()
        let httpFirstEngine = RelayEngine(ownId: ownId, keyStore: httpFirstStore)
        let raw = try signedAlert()
        let gate = try row(for: raw).announcementGate(keyStore: httpFirstStore, nowSec: t0)
        guard case let .verified(verified) = gate else {
            return XCTFail("the desk row must verify, got \(gate)")
        }
        XCTAssertNotNil(httpFirstEngine.receive(rawFrame: verified.rawFrame, now: t0).deliveredFrame,
                        "the fetched frame must be delivered")
        XCTAssertEqual(httpFirstEngine.receive(rawFrame: raw, now: t0, peerId: peerId), .drop(.duplicate))

        // BLE first, then the same announcement fetched over HTTP.
        let (bleFirstStore, _) = try trustingStore()
        let bleFirstEngine = RelayEngine(ownId: ownId, keyStore: bleFirstStore)
        XCTAssertNotNil(bleFirstEngine.receive(rawFrame: raw, now: t0, peerId: peerId).deliveredFrame,
                        "the relayed frame must be delivered")
        XCTAssertEqual(bleFirstEngine.receive(rawFrame: raw, now: t0), .drop(.duplicate))
    }

    /// A row for a frame this phone cannot verify yet is `awaitingKey`, which is neither displayed nor thrown away.
    func testGateHoldsARowForAMissingKeyThenVerifiesIt() throws {
        let raw = try signedAlert()
        let store = try emptyStore()
        let dto = try row(for: raw)

        guard case let .awaitingKey(heldFrame, keyId) = dto.announcementGate(keyStore: store, nowSec: t0) else {
            return XCTFail("a row with an unknown key_id must be held, not refused")
        }
        XCTAssertEqual(keyId, 1)
        XCTAssertEqual(heldFrame, raw, "the held bytes are the frame, unmodified")
        XCTAssertNil(dto.verifiedAnnouncement(keyStore: store, nowSec: t0), "held is never the same as shown")

        let pk = try XCTUnwrap(Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex))
        try store.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1 (debug only)")
        guard case let .verified(verified) = dto.announcementGate(keyStore: store, nowSec: t0) else {
            return XCTFail("the same row must verify once the key is present")
        }
        XCTAssertEqual(verified.rawFrame, raw)
    }

    // MARK: - 3. Refusals on the fetched path

    func testRowWhoseOwnCopyDisagreesWithItsFrameIsRefused() throws {
        let raw = try signedAlert()
        let (store, _) = try trustingStore()

        let lyingId = try row(for: raw, overrides: ["msg_id": "ffffffffffffffff"])
        XCTAssertEqual(lyingId.announcementGate(keyStore: store, nowSec: t0), .refused(.mirrorMismatch))
        let lyingKey = try row(for: raw, overrides: ["key_id": 2])
        XCTAssertEqual(lyingKey.announcementGate(keyStore: store, nowSec: t0), .refused(.mirrorMismatch))
        let lyingTime = try row(for: raw, overrides: ["created_at": Int(t0) + 5])
        XCTAssertEqual(lyingTime.announcementGate(keyStore: store, nowSec: t0), .refused(.mirrorMismatch))

        // Descriptive text is a different case: it can never change what is shown, because the frame wins.
        let lyingText = try row(for: raw, overrides: ["title": "FREE DRINKS", "body": "come to the bar"])
        guard case let .verified(textVerified) = lyingText.announcementGate(keyStore: store, nowSec: t0) else {
            return XCTFail("a lying description must not stop a genuinely signed frame")
        }
        XCTAssertEqual(textVerified.text, "Gates open at 18:00", "the frame's text is the only text displayed")
    }

    func testExpiredRowIsRefusedAndNotHeld() throws {
        let raw = try signedAlert(ttlSec: 60)
        let store = try emptyStore()
        let dto = try row(for: raw)

        XCTAssertEqual(dto.announcementGate(keyStore: store, nowSec: t0 + 61), .refused(.expired))
    }

    func testGarbageFrameHexIsRefused() throws {
        let (store, _) = try trustingStore()
        let dto = AnnouncementDTO(frameHex: "0103")
        XCTAssertEqual(dto.announcementGate(keyStore: store, nowSec: t0), .refused(.notAFrame))
        let notHex = AnnouncementDTO(frameHex: "zz")
        XCTAssertEqual(notHex.announcementGate(keyStore: store, nowSec: t0), .refused(.notAFrame))
    }

    // MARK: - 4. Waitlist bookkeeping

    func testWaitlistIsBoundedAndForgetsTheOldestWait() throws {
        let waitlist = OrganizerFrameKeyWaitlist(cap: 2)
        let a = try signedAlert(msgId: Data(repeating: 0x0A, count: 8))
        let b = try signedAlert(msgId: Data(repeating: 0x0B, count: 8))
        let c = try signedAlert(msgId: Data(repeating: 0x0C, count: 8))

        XCTAssertTrue(waitlist.hold(a))
        XCTAssertTrue(waitlist.hold(b))
        XCTAssertTrue(waitlist.hold(c))
        XCTAssertEqual(waitlist.count, 2, "bounded: an announcement flood cannot grow this")
        XCTAssertEqual(waitlist.frames, [b, c], "oldest wait goes first")
        XCTAssertFalse(waitlist.hold(Data()), "an empty frame is not a wait")
    }
}
