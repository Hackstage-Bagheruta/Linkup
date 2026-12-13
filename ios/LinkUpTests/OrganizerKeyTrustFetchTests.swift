import CryptoKit
import Foundation
#if canImport(FoundationNetworking)
// swift-corelibs-foundation keeps URLRequest/URLSession here; on iOS this file is skipped.
import FoundationNetworking
#endif
import XCTest
@testable import LinkUp

/// ANNOUNCE-TRUST-FETCH: `GET /org/v1/keys` — the desk's **public** key fetched over HTTPS, cached with a TTL, and
/// the only way a fetched key enters `OrganizerKeyStore`.
///
/// Each case names the trust rule it pins (R1–R7, see Models/OrganizerKeyFetch.swift). Everything here is
/// Foundation + CryptoKit only, so the whole suite runs without a simulator, a device or CoreBluetooth — and it is
/// the suite `tools/ios/announce_trust_pure_tests.sh` executes on Linux with Swift 6.3.2 and swift-crypto (where a
/// one-line `CryptoKit` shim re-exports `Crypto`, so these sources are byte-identical to the iOS ones).
final class OrganizerKeyTrustFetchTests: XCTestCase {

    // MARK: - Fixtures

    /// The 183-byte `sample_frame` from `fixtures/org/desk_frame.debug.json`, verbatim: header geometry 38 + payload
    /// 81 + Ed25519 signature 64, signed by that file's `test_key` (`key_id` 7). A real signed frame, not a stub.
    private static let fixtureFrameHex =
        "0103000002002ade93b8bb6424406b1e0f0f07085f3caaa427b891a6ffffffffffffffff00510701576174657220706f696e7420617420746865204e6962697275206d61696e2067617465206973206f7574206f66206f72646572202d20757365207468652047617264656e205374616765206261722ecbdb38b498845b63a990f0df0de5ed378facaa9431387db29eb035ea64dda2abd1aabfa2c2be0d9c13d0d3d47344d8ed120ee61026cad5277ec8392372b27700"

    /// `fixtures/org/desk_key.debug.json#test_key`: a repository-known seed, so a real fixture frame can be built
    /// deterministically. TEST-ONLY — the tests below rely on it being public only in the negative direction.
    private static let fixtureSeedHex = "ccaf0f37e36ded63af5de49d2a43b198949d61f0dca60b8cbaf4661f6e5031b0"
    private static let fixturePkHex = "59bfe37ca1a1ac2d79d64a2bb507d30c3a984cdf97394b815460264be6992321"
    private static let fixtureSrcIdHex = "5f3caaa427b891a6"
    private static let fixtureKeyId: UInt8 = 7

    /// The DEBUG demo key (`AnnouncementsController.demoTestKey1SeedHex`) — the key the kid-1 collision is against.
    private static let demoSeedHex = "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"
    private static let demoPkHex = "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"

    /// Inside the fixture frame's validity window (`created_at` 1797132047 + `ttl_sec` 1800).
    private static let frameNowSec: UInt64 = 1_797_132_100

    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.org-key-trust.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    // MARK: - Helpers

    private func fetchedRow(keyId: UInt8, pkHex: String, srcIdHex: String? = nil) -> FetchedOrganizerKey {
        FetchedOrganizerKey(keyId: Int(keyId), publicKeyHex: pkHex, srcIdHex: srcIdHex)
    }

    /// A store holding the DEBUG demo key at key_id 1, i.e. what `OrganizerKeyStore.loadBundled()` puts there.
    private func bundledDemoStore() throws -> OrganizerKeyStore {
        let store = try OrganizerKeyStore()
        try store.addKey(
            keyId: 1,
            publicKey: try XCTUnwrap(Data(hexString: Self.demoPkHex)),
            label: "Demo Organizer Test Key 1 (debug only)"
        )
        return store
    }

    /// Signs an alert BCAST frame with `seedHex`.
    ///
    /// `srcId` defaults to the signer's own `SHA-256(pk)[0..<8]`. It is overridable on purpose: the "forged src_id"
    /// case needs a frame that *claims* the desk's source but carries another key's signature, which is the only
    /// way to reach `badSignature` rather than `organizerSourceMismatch`.
    private func signedAlertFrame(
        seedHex: String,
        keyId: UInt8,
        srcId: Data? = nil,
        text: String = "Water point at the Nibiru main gate is out of order.",
        createdAt: UInt32 = 1_797_132_047,
        ttlSec: UInt16 = 1_800
    ) throws -> LinkUpFrame {
        let seed = try XCTUnwrap(Data(hexString: seedHex))
        let privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let source = try srcId ?? Data(
            SHA256.hash(data: privateKey.publicKey.rawRepresentation)
                .prefix(BLEConstants.userIdLength)
        )
        let payload = BroadcastPayload(keyId: keyId, kind: .alert, body: Data(text.utf8)).encode()
        let unsigned = LinkUpFrame(
            type: .bcast,
            hopCount: 0,
            maxHops: 2,
            msgId: Data(repeating: 0x2A, count: 8),
            createdAt: createdAt,
            ttlSec: ttlSec,
            srcId: source,
            dstId: Data(repeating: 0xFF, count: BLEConstants.userIdLength),
            payload: payload
        )
        let signature = try privateKey.signature(for: unsigned.signedBytes())
        return LinkUpFrame(
            type: .bcast,
            hopCount: 0,
            maxHops: 2,
            msgId: unsigned.msgId,
            createdAt: createdAt,
            ttlSec: ttlSec,
            srcId: source,
            dstId: unsigned.dstId,
            payload: payload,
            signature: signature
        )
    }

    private func encoded(_ frame: LinkUpFrame) -> Data {
        // Through the real encoder/decoder pair, so the bytes the store sees are the bytes that would arrive over BLE.
        (try? frame.encode()) ?? Data()
    }

    /// The single display gate `AppState.applyAnnouncementRows` uses: nil means "never rendered".
    private func displayed(_ frame: LinkUpFrame, keyStore: OrganizerKeyStore) -> VerifiedAnnouncement? {
        AnnouncementDTO(frameHex: encoded(frame).hexString)
            .verifiedAnnouncement(keyStore: keyStore, nowSec: Self.frameNowSec)
    }

    // MARK: - R1/R3: a fetched key verifies a real fixture frame

    func testFetchedKeyVerifiesTheCheckedInFixtureFrame() throws {
        let raw = try XCTUnwrap(Data(hexString: Self.fixtureFrameHex))
        XCTAssertEqual(raw.count, 183, "the fixture must stay the 38 + 81 + 64 byte desk geometry")
        let frame = try LinkUpFrame.decode(raw)

        // Same bytes the live desk's `frame_hex` carries, parsed through the announced `/org/v1/keys` shape.
        let body = Data(
            """
            {"keys":[{"key_id":7,"pk_hex":"\(Self.fixturePkHex)","src_id":"\(Self.fixtureSrcIdHex)"}]}
            """.utf8
        )
        let response = try XCTUnwrap(OrganizerKeysResponse.parse(body))

        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        XCTAssertTrue(trust.isRefreshDue(now: Self.frameNowSec), "R1: nothing cached yet → a round is due")
        XCTAssertEqual(trust.admit(response, now: Self.frameNowSec, into: store), 1)

        // The whole point: a phone that has never seen a paste or a bundled desk key now verifies the desk.
        XCTAssertEqual(store.verify(frame: frame), .valid(try XCTUnwrap(store.key(for: 7))))
        XCTAssertNotNil(
            AnnouncementDTO(frameHex: Self.fixtureFrameHex)
                .verifiedAnnouncement(keyStore: store, nowSec: Self.frameNowSec),
            "a fetched key must make the real frame displayable through the one gate"
        )
    }

    // MARK: - Wrong key → bad_signature, and never displayed

    func testFrameSignedByAnotherKeyIsBadSignatureAndIsNotDisplayed() throws {
        // The store trusts the fixture key at slot 7 …
        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        _ = trust.admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: 7, pkHex: Self.fixturePkHex)]),
            now: Self.frameNowSec,
            into: store
        )
        XCTAssertNotNil(store.key(for: 7))

        // … and a frame arrives that claims the desk's src_id but is signed by the demo key.
        let forged = try signedAlertFrame(
            seedHex: Self.demoSeedHex,
            keyId: 7,
            srcId: try XCTUnwrap(Data(hexString: Self.fixtureSrcIdHex))
        )
        let decoded = try LinkUpFrame.decode(encoded(forged))
        XCTAssertEqual(store.verify(frame: decoded), .badSignature)
        XCTAssertNil(displayed(decoded, keyStore: store), "a bad signature is never displayed")

        // The same wrong key without the forged src_id is caught one step earlier — the src_id binding — which is
        // an even cheaper rejection and equally undisplayable.
        let wrongKeyOnly = try signedAlertFrame(seedHex: Self.demoSeedHex, keyId: 7)
        let decodedWrongKey = try LinkUpFrame.decode(encoded(wrongKeyOnly))
        XCTAssertEqual(store.verify(frame: decodedWrongKey), .organizerSourceMismatch)
        XCTAssertNil(displayed(decodedWrongKey, keyStore: store))
    }

    func testTamperedFixtureFrameIsBadSignature() throws {
        // The fixture's own tamper recipe: flip bit 0 of payload[2] (byte offset 40 of the frame).
        var raw = try XCTUnwrap(Data(hexString: Self.fixtureFrameHex))
        raw[40] ^= 0x01
        let frame = try LinkUpFrame.decode(raw)

        let store = try OrganizerKeyStore()
        _ = OrganizerKeyTrustStore(defaults: defaults).admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: 7, pkHex: Self.fixturePkHex)]),
            now: Self.frameNowSec,
            into: store
        )
        XCTAssertEqual(store.verify(frame: frame), .badSignature)
        XCTAssertNil(
            AnnouncementDTO(frameHex: raw.hexString)
                .verifiedAnnouncement(keyStore: store, nowSec: Self.frameNowSec)
        )
    }

    // MARK: - R4: no keys → unknown_key, and NO display

    func testNoKeysMeansUnknownKeyAndNoDisplay() throws {
        let store = try OrganizerKeyStore()   // release before this task: the shipping trust store is []
        let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: Self.fixtureFrameHex)))

        XCTAssertEqual(store.verify(frame: frame), .unknownKey(7))
        XCTAssertTrue(store.allKeys.isEmpty)
        XCTAssertNil(
            AnnouncementDTO(frameHex: Self.fixtureFrameHex)
                .verifiedAnnouncement(keyStore: store, nowSec: Self.frameNowSec),
            "R4: an unknown key must never reach the screen"
        )

        // ANNOUNCE-TRUST-FETCH x ANNOUNCE-PEER-RELAY: the richer gate must call this `.awaitingKey` — the row is
        // HELD for a re-check once the fetch lands (`OrganizerFrameKeyWaitlist`), never `refused`, and never shown.
        // Both behaviours have to survive together: holding is what makes a fresh install's first announcement
        // arrive a moment later, and the nil above is what keeps "held" from ever meaning "displayed unverified".
        let raw = try XCTUnwrap(Data(hexString: Self.fixtureFrameHex))
        XCTAssertEqual(
            AnnouncementDTO(frameHex: Self.fixtureFrameHex).announcementGate(
                keyStore: store, nowSec: Self.frameNowSec
            ),
            .awaitingKey(rawFrame: raw, keyId: 7)
        )
    }

    func testFailedFetchAdmitsNothingAndLeavesTheStoreAlone() async throws {
        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)

        // Every failure mode of the round collapses into "no response", i.e. no `admit` call at all.
        for error: OrganizerKeyFetchError in [.offline, .server(status: 500), .badResponse] {
            let service = MockOrganizerKeysService(
                response: OrganizerKeysResponse(keys: [fetchedRow(keyId: 7, pkHex: Self.fixturePkHex)]),
                error: error
            )
            do {
                _ = try await service.fetchKeys()
                XCTFail("expected \(error)")
            } catch {
                // AppState does `guard let response = try? await service.fetchKeys() else { return }`
                XCTAssertTrue(trust.isRefreshDue(now: Self.frameNowSec))
                XCTAssertNil(trust.snapshot)
            }
        }
        XCTAssertTrue(store.allKeys.isEmpty, "a failed round must not widen trust")
        let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: Self.fixtureFrameHex)))
        XCTAssertEqual(store.verify(frame: frame), .unknownKey(7))
    }

    // MARK: - R1/R2/R5: TTL, and a stale cache admits nothing new

    func testExpiredCacheKeepsVerifyingButAdmitsNoNewKey() throws {
        let ttl = OrganizerKeyFetchSettings.ttlSec
        let now = Self.frameNowSec
        let stale = OrganizerKeyCacheSnapshot(
            fetchedAt: now - (ttl + 60),     // one minute past the TTL
            keys: [fetchedRow(keyId: 7, pkHex: Self.fixturePkHex, srcIdHex: Self.fixtureSrcIdHex)]
        )
        XCTAssertFalse(stale.isFresh(now: now))

        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(snapshot: stale, defaults: defaults)

        // R2: the key the phone already knew still verifies the frame it signed, TTL or not.
        XCTAssertEqual(trust.restore(into: store), 1)
        let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: Self.fixtureFrameHex)))
        XCTAssertEqual(store.verify(frame: frame), .valid(try XCTUnwrap(store.key(for: 7))))

        // R1: restoring is not refreshing — the lapsed snapshot still asks for a network round, so a stale cache
        // can never quietly become "current" without an HTTPS answer.
        XCTAssertTrue(trust.isRefreshDue(now: now))
        XCTAssertEqual(trust.snapshot?.fetchedAt, stale.fetchedAt, "restore must not re-stamp the snapshot")

        // R5: with the round unable to reach the host, a key that only ever existed in a *newer* claim is not
        // trusted, and its frame is neither verified nor displayed.
        let stranger = try signedAlertFrame(seedHex: Self.demoSeedHex, keyId: 7)
        let strangerFrame = try LinkUpFrame.decode(encoded(stranger))
        XCTAssertEqual(store.verify(frame: strangerFrame), .organizerSourceMismatch)
        XCTAssertNil(displayed(strangerFrame, keyStore: store))

        // Only a real, current admission flips that — and only over the fetched provenance (R3's second gate).
        let forged = OrganizerKeysResponse(keys: [fetchedRow(keyId: 7, pkHex: Self.demoPkHex)])
        XCTAssertEqual(
            trust.admit(forged, now: now, into: store, over: .imported), 0,
            "R3: the network path must refuse any non-fetched provenance"
        )
        XCTAssertEqual(
            trust.admit(forged, now: now, into: store, over: .bundled), 0,
            "a bundled anchor may never be laundered through the fetch path"
        )
        XCTAssertEqual(store.key(for: 7)?.publicKey, Data(hexString: Self.fixturePkHex))
    }

    func testFreshCacheSkipsTheNetworkRoundAndSurvivesRestart() throws {
        let now = Self.frameNowSec
        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        XCTAssertEqual(
            trust.admit(
                OrganizerKeysResponse(keys: [fetchedRow(keyId: Self.fixtureKeyId, pkHex: Self.fixturePkHex)]),
                now: now,
                into: store
            ),
            1
        )
        // R1: inside the TTL no second round is spent.
        XCTAssertFalse(trust.isRefreshDue(now: now + 60))
        XCTAssertTrue(trust.isRefreshDue(now: now + OrganizerKeyFetchSettings.ttlSec + 1))

        // R2 across a cold start: the persisted snapshot puts the key back with no network at all.
        let reloaded = OrganizerKeyTrustStore.load(defaults: defaults)
        XCTAssertEqual(reloaded.snapshot?.keys.count, 1)
        let freshStore = try OrganizerKeyStore()
        XCTAssertEqual(reloaded.restore(into: freshStore), 1)
        let frame = try LinkUpFrame.decode(try XCTUnwrap(Data(hexString: Self.fixtureFrameHex)))
        XCTAssertEqual(freshStore.verify(frame: frame), .valid(try XCTUnwrap(freshStore.key(for: 7))))
    }

    // MARK: - R3: a hostile plain-HTTP fetch is refused

    func testPlainHTTPFetchIsRefusedAndSendsNothing() async throws {
        final class CallRecorder: @unchecked Sendable { var requests: [URLRequest] = [] }
        let recorder = CallRecorder()

        for base in ["http://desk.example.com/", "http://127.0.0.1:8080/", "http://localhost:8443/"] {
            let client = OrganizerKeysClient(baseURL: try XCTUnwrap(URL(string: base))) { request in
                // Must never run: R3 refuses a plaintext host before a request object exists.
                recorder.requests.append(request)
                throw OrganizerKeyFetchError.offline
            }
            do {
                _ = try await client.fetchKeys()
                XCTFail("\(base) must be refused")
            } catch let error as OrganizerKeyFetchError {
                XCTAssertEqual(error, .insecureTransport(base))
            }
        }
        XCTAssertTrue(recorder.requests.isEmpty, "R3: a plaintext host must not even be asked")
        XCTAssertNil(OrganizerKeysClient.secureURL(base: try XCTUnwrap(URL(string: "http://desk.example.com/"))))
        XCTAssertNotNil(OrganizerKeysClient.secureURL(base: try XCTUnwrap(URL(string: "https://desk.example.com/"))))
    }

    func testPlainHTTPAnswerIsRefusedEvenWithAnHTTPSBaseURL() throws {
        // A TLS host that answers over plaintext (or downgrades), with a perfectly valid key body: R3 says the body
        // is worthless because of *how* it arrived, so nothing is parsed and nothing can be admitted.
        let body = Data("""
        {"keys":[{"key_id":7,"pk_hex":"\(Self.fixturePkHex)"}]}
        """.utf8)
        let plainURL = try XCTUnwrap(URL(string: "http://desk.example.com/org/v1/keys"))
        XCTAssertThrowsError(try OrganizerKeysClient.classify(status: 200, url: plainURL, body: body)) { error in
            XCTAssertEqual(error as? OrganizerKeyFetchError, .insecureTransport("http://desk.example.com/org/v1/keys"))
        }

        // And a redirect off HTTPS is never followed, while https → https still is.
        XCTAssertFalse(OrganizerKeysClient.permitsRedirect(to: try XCTUnwrap(URL(string: "http://desk.example.com/"))))
        XCTAssertTrue(OrganizerKeysClient.permitsRedirect(to: try XCTUnwrap(URL(string: "https://desk.example.com/"))))
    }

    // MARK: - The answer classification (status, body, transport)

    func testAnswerClassification() throws {
        let good = Data("""
        {"keys":[{"key_id":7,"pk_hex":"\(Self.fixturePkHex)","src_id":"\(Self.fixtureSrcIdHex)"}]}
        """.utf8)
        let httpsURL = try XCTUnwrap(URL(string: "https://desk.example.com/org/v1/keys"))

        XCTAssertEqual(
            try OrganizerKeysClient.classify(status: 200, url: httpsURL, body: good).usableKeys.first?.keyId, 7
        )
        XCTAssertThrowsError(try OrganizerKeysClient.classify(status: 500, url: httpsURL, body: good)) {
            XCTAssertEqual($0 as? OrganizerKeyFetchError, .server(status: 500))
        }
        XCTAssertThrowsError(try OrganizerKeysClient.classify(status: 404, url: httpsURL, body: good)) {
            XCTAssertEqual($0 as? OrganizerKeyFetchError, .server(status: 404))
        }
        // A captive portal in front of a hotel network answers 200 with HTML: not a key list.
        XCTAssertThrowsError(
            try OrganizerKeysClient.classify(status: 200, url: httpsURL, body: Data("<html>login</html>".utf8))
        ) {
            XCTAssertEqual($0 as? OrganizerKeyFetchError, .badResponse)
        }
    }

    func testFetchGoesToTheContractPathOverHTTPS() async throws {
        // The exact route and scheme this branch codes against: GET /org/v1/keys over https, no bearer.
        final class Recorder: @unchecked Sendable { var request: URLRequest? }
        let recorder = Recorder()
        let client = OrganizerKeysClient(baseURL: try XCTUnwrap(URL(string: "https://desk.example.com/"))) { request in
            recorder.request = request
            throw OrganizerKeyFetchError.offline
        }
        _ = try? await client.fetchKeys()
        XCTAssertEqual(recorder.request?.url?.absoluteString, "https://desk.example.com/org/v1/keys")
        XCTAssertEqual(recorder.request?.httpMethod, "GET")
        XCTAssertNil(recorder.request?.value(forHTTPHeaderField: "Authorization"), "public route: no bearer")
    }

    // MARK: - The src_id pin that rotation cannot break

    func testSrcIdClaimThatDisagreesWithItsOwnKeyIsDropped() throws {
        // A server may publish any key, but not one whose src_id the key does not own. Pinning the *desk's* src_id
        // globally would break its own rotation (a republished key_id 1 legitimately has a new src_id); pinning the
        // derived value does not.
        let liar = fetchedRow(keyId: 1, pkHex: Self.fixturePkHex, srcIdHex: "332fdabfc91856f6")
        XCTAssertNil(liar.organizerKey(), "src_id must match SHA-256(pk)[0..<8]")

        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        XCTAssertEqual(
            trust.admit(OrganizerKeysResponse(keys: [liar]), now: Self.frameNowSec, into: store),
            0
        )
        XCTAssertTrue(store.allKeys.isEmpty)
        XCTAssertNil(trust.snapshot, "R6/R4: an all-invalid answer must not replace a good snapshot")

        // The honest row for the same key is accepted, and yields exactly the derived src_id.
        let honest = fetchedRow(keyId: 1, pkHex: Self.fixturePkHex)
        XCTAssertEqual(honest.verifiedSourceId?.hexString, Self.fixtureSrcIdHex)
        XCTAssertEqual(trust.admit(OrganizerKeysResponse(keys: [honest]), now: Self.frameNowSec, into: store), 1)
    }

    // MARK: - R6/R7: rotation replaces a slot; the fetched key beats the bundled demo key

    func testFetchedKeyWinsKeyIdOneOverTheBundledDemoKey() throws {
        // The exact collision: the live desk publishes key_id 1, and a DEBUG build already bundles the RFC 8032
        // demo key at key_id 1. (Release bundles nothing, so the rule is a no-op there.)
        let store = try bundledDemoStore()
        XCTAssertEqual(store.key(for: 1)?.publicKey, Data(hexString: Self.demoPkHex))

        let trust = OrganizerKeyTrustStore(defaults: defaults)
        _ = trust.admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: 1, pkHex: Self.fixturePkHex)]),
            now: Self.frameNowSec,
            into: store
        )
        XCTAssertEqual(
            store.key(for: 1)?.publicKey, Data(hexString: Self.fixturePkHex),
            "R7: the fetched key takes slot 1 from the bundled demo key"
        )

        // The desk's own announcement at key_id 1 now verifies …
        let deskFrame = try LinkUpFrame.decode(
            encoded(try signedAlertFrame(seedHex: Self.fixtureSeedHex, keyId: 1))
        )
        XCTAssertEqual(store.verify(frame: deskFrame), .valid(try XCTUnwrap(store.key(for: 1))))
        XCTAssertNotNil(displayed(deskFrame, keyStore: store))

        // … and the demo key's seed (public in this repository) no longer gets anything accepted at that slot.
        let demoFrame = try LinkUpFrame.decode(
            encoded(try signedAlertFrame(seedHex: Self.demoSeedHex, keyId: 1))
        )
        XCTAssertEqual(store.verify(frame: demoFrame), .organizerSourceMismatch)
        XCTAssertNil(displayed(demoFrame, keyStore: store))

        // Forged to carry the desk's src_id, it is still refused, now on the signature itself.
        let demoForgingDeskSource = try LinkUpFrame.decode(encoded(try signedAlertFrame(
            seedHex: Self.demoSeedHex,
            keyId: 1,
            srcId: try XCTUnwrap(Data(hexString: Self.fixtureSrcIdHex))
        )))
        XCTAssertEqual(store.verify(frame: demoForgingDeskSource), .badSignature)
        XCTAssertNil(displayed(demoForgingDeskSource, keyStore: store))
    }

    func testRotationReplacesTheSlotAndTheOldKeyStopsVerifying() throws {
        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        _ = trust.admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: 1, pkHex: Self.demoPkHex)]),
            now: Self.frameNowSec,
            into: store
        )
        let demoFrame = try LinkUpFrame.decode(encoded(try signedAlertFrame(seedHex: Self.demoSeedHex, keyId: 1)))
        XCTAssertEqual(store.verify(frame: demoFrame).isValid, true)

        // The desk republishes key_id 1 with a new key: one slot, one winner.
        _ = trust.admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: 1, pkHex: Self.fixturePkHex)]),
            now: Self.frameNowSec + 10,
            into: store
        )
        XCTAssertEqual(store.allKeys.count, 1)
        XCTAssertEqual(store.key(for: 1)?.publicKey, Data(hexString: Self.fixturePkHex))
        XCTAssertEqual(store.verify(frame: demoFrame).isValid, false, "the retired key stops verifying")
        let rotatedFrame = try LinkUpFrame.decode(encoded(try signedAlertFrame(seedHex: Self.fixtureSeedHex, keyId: 1)))
        XCTAssertEqual(store.verify(frame: rotatedFrame).isValid, true)
    }

    // MARK: - R4/R6: a body that is not the announced shape admits nothing

    func testMalformedBodiesAreRejectedAndEmptyAnswerChangesNothing() throws {
        XCTAssertNil(OrganizerKeysResponse.parse(Data()))
        XCTAssertNil(OrganizerKeysResponse.parse(Data("<html>captive portal</html>".utf8)))
        XCTAssertNil(OrganizerKeysResponse.parse(Data("[1,2,3]".utf8)))

        // `{}` is a host that is rolling the route out: valid, admits nothing.
        let empty = try XCTUnwrap(OrganizerKeysResponse.parse(Data("{}".utf8)))
        XCTAssertTrue(empty.usableKeys.isEmpty)

        // A good snapshot is not destroyed by a later empty answer (R6: fetching never revokes).
        let store = try OrganizerKeyStore()
        let trust = OrganizerKeyTrustStore(defaults: defaults)
        _ = trust.admit(
            OrganizerKeysResponse(keys: [fetchedRow(keyId: Self.fixtureKeyId, pkHex: Self.fixturePkHex)]),
            now: Self.frameNowSec,
            into: store
        )
        XCTAssertEqual(trust.admit(empty, now: Self.frameNowSec + 60, into: store), 0)
        XCTAssertEqual(trust.snapshot?.keys.count, 1)
        XCTAssertNotNil(store.key(for: 7))

        // Out-of-range rows are skipped, never clamped onto a slot that means something else.
        let outOfRange = OrganizerKeysResponse(keys: [
            fetchedRow(keyId: 0, pkHex: Self.fixturePkHex),
            fetchedRow(keyId: 9, pkHex: Self.fixturePkHex),
            FetchedOrganizerKey(keyId: 2, publicKeyHex: "not-hex"),
            FetchedOrganizerKey(keyId: nil, publicKeyHex: Self.fixturePkHex),
        ])
        XCTAssertTrue(outOfRange.usableKeys.isEmpty)
    }

    // MARK: - The persisted snapshot is the only thing trusted after a restart

    func testCorruptPersistedSnapshotTrustsNothing() throws {
        defaults.set(Data("{\"fetchedAt\":".utf8), forKey: OrganizerKeyTrustStore.defaultsKey)
        let trust = OrganizerKeyTrustStore.load(defaults: defaults)
        XCTAssertNil(trust.snapshot, "R5: a corrupt cache is 'nothing known yet', never 'everything allowed'")
        let store = try OrganizerKeyStore()
        XCTAssertEqual(trust.restore(into: store), 0)
        XCTAssertTrue(store.allKeys.isEmpty)
        XCTAssertTrue(trust.isRefreshDue(now: Self.frameNowSec))
    }
}

private extension BroadcastVerificationResult {
    var isValid: Bool {
        if case .valid = self { return true }
        return false
    }
}
