import XCTest
@testable import LinkUp

/// ANNOUNCE-IOS (4a890f62): `GET /device/v1/announcements?since=` (ORGANIZER-PLATFORM §5.3) — the fetch, the
/// verification gate, and the feed into the BLE receive path.
///
/// Every case here starts from a real Ed25519-signed `BCAST` frame built with the debug demo organizer key
/// (`org_keys.json` key_id 1), i.e. exactly the shape the live desk returns in `frame_hex`.
@MainActor
final class AnnouncementsSyncTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    /// RFC 6761 reserved TLD: never resolves, so a stray real request could not leave the machine.
    private static let placeholderBase = URL(string: "https://cloud.invalid/")!

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.announcements-sync.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        StubURLProtocol.reset(handler: nil)
    }

    override func tearDown() {
        StubURLProtocol.reset(handler: nil)
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    // MARK: - Fixtures

    private func makeKeyStore() throws -> OrganizerKeyStore {
        let store = try OrganizerKeyStore()
        let publicKey = try XCTUnwrap(Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex))
        try store.addKey(keyId: 1, publicKey: publicKey, label: "Demo Organizer Test Key 1")
        return store
    }

    private func signedAlertFrame(
        text: String,
        createdAt: UInt32,
        ttlSec: UInt16 = 3_600,
        keyStore: OrganizerKeyStore,
        msgId: Data? = nil
    ) throws -> LinkUpFrame {
        let unlocked = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex,
            in: keyStore
        ).get()
        return try OrganizerAnnouncementSigner.makeSignedAlertFrame(
            text: text,
            ttlSec: ttlSec,
            now: createdAt,
            signingKey: unlocked,
            keyStore: keyStore,
            msgId: msgId
        ).get()
    }

    /// The same frame with one signature byte flipped: well formed, correct key_id, wrong signature.
    private func tampered(_ frame: LinkUpFrame) -> LinkUpFrame {
        var signature = frame.signature ?? Data(repeating: 0, count: BLEConstants.signatureSize)
        signature[0] ^= 0xFF
        return LinkUpFrame(
            type: frame.type,
            flags: frame.flags,
            hopCount: frame.hopCount,
            maxHops: frame.maxHops,
            msgId: frame.msgId,
            createdAt: frame.createdAt,
            ttlSec: frame.ttlSec,
            srcId: frame.srcId,
            dstId: frame.dstId,
            hopTrace: frame.hopTrace,
            payload: frame.payload,
            signature: signature
        )
    }

    /// One row exactly as the device route spells it, including the live desk's `title: null` / `body: null` and
    /// an `audience` that carries only `kind`.
    private func rowJSON(
        frame: LinkUpFrame?,
        raw: Data,
        msgId: String? = nil,
        kind: String = "alert",
        keyId: Int? = 1,
        createdAt: UInt64? = nil,
        ttlSec: Int? = nil,
        expiresTs: UInt64? = nil
    ) -> String {
        let resolvedMsgId = msgId ?? frame?.msgId.hexString ?? "0000000000000001"
        let resolvedCreatedAt = createdAt ?? UInt64(frame?.createdAt ?? 0)
        let resolvedTTL = ttlSec ?? Int(frame?.ttlSec ?? 0)
        let resolvedExpires = expiresTs ?? frame?.expiresAt ?? 0
        return """
        {"id":"\(resolvedMsgId)","msg_id":"\(resolvedMsgId)","kind":"\(kind)",\
        "key_id":\(keyId.map(String.init) ?? "null"),"created_at":\(resolvedCreatedAt),\
        "ttl_sec":\(resolvedTTL),"expires_ts":\(resolvedExpires),"title":null,"body":null,\
        "priority":0,"audience":{"kind":"all"},"frame_hex":"\(raw.hexString)",\
        "signed_frame_b64":"\(raw.base64EncodedString())"}
        """
    }

    private func responseJSON(serverTime: UInt64, rows: [String]) -> Data {
        Data("{\"server_time\":\(serverTime),\"announcements\":[\(rows.joined(separator: ","))]}".utf8)
    }

    private func makeAppState(service: AnnouncementsSyncService) -> AppState {
        let state = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            announcementsSyncService: service
        )
        // Ensure demo test key #1 is present even if the test bundle omits org_keys.json.
        if state.keyStore.key(for: 1) == nil,
           let publicKey = Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex) {
            try? state.keyStore.addKey(keyId: 1, publicKey: publicKey, label: "Demo Organizer Test Key 1")
        }
        return state
    }

    // MARK: - 1. Wire shape (§5.3)

    func testLiveDeskRowShapeParsesAndVerifies() throws {
        let keyStore = try makeKeyStore()
        let text = "Water point at the Nibiru main gate is out of order - use the Garden Stage bar."
        let frame = try signedAlertFrame(text: text, createdAt: 1_797_099_900, keyStore: keyStore)
        let raw = try frame.encode()

        let response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: 1_797_100_000, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        XCTAssertEqual(response.serverTime, 1_797_100_000)
        XCTAssertEqual(response.announcements.count, 1)

        let row = response.announcements[0]
        XCTAssertNil(row.title, "the live desk sends title: null and it is never rendered")
        XCTAssertNil(row.body)
        XCTAssertEqual(row.audience?.zoneIds, [], "audience {kind:\"all\"} carries no zone_ids")

        let verified = try XCTUnwrap(row.verifiedAnnouncement(keyStore: keyStore, nowSec: 1_797_100_000))
        XCTAssertEqual(verified.kind, .alert)
        XCTAssertEqual(verified.rawFrame, raw)
        XCTAssertEqual(verified.text, text, "the text comes from the frame, not from the DTO")
        XCTAssertEqual(verified.frame.msgId.hexString, row.msgId)
    }

    func testResponseWithoutServerTimeIsNotUsable() throws {
        let keyStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Gate A opens", createdAt: 1_797_099_900, keyStore: keyStore)
        let raw = try frame.encode()
        let body = Data("{\"server_time\":0,\"announcements\":[\(rowJSON(frame: frame, raw: raw))]}".utf8)
        XCTAssertNil(AnnouncementsResponse.parse(body), "no cursor = no usable response")
    }

    // MARK: - 2. The verification gate (never display an unverified frame)

    func testTamperedSignatureIsRejected() throws {
        let keyStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Gate B closed", createdAt: 1_797_099_900, keyStore: keyStore)
        let raw = try tampered(frame).encode()
        let response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: 1_797_100_000, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        XCTAssertNil(response.announcements[0].verifiedAnnouncement(keyStore: keyStore, nowSec: 1_797_100_000))
    }

    func testFrameFromAnUnenrolledOrganizerKeyIsRejected() throws {
        let signingStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Gate B closed", createdAt: 1_797_099_900, keyStore: signingStore)
        let raw = try frame.encode()
        let response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: 1_797_100_000, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        let emptyKeyStore = try OrganizerKeyStore()
        XCTAssertNil(
            response.announcements[0].verifiedAnnouncement(keyStore: emptyKeyStore, nowSec: 1_797_100_000),
            "a key this phone does not trust signs nothing it will show"
        )
    }

    func testExpiredFrameIsRejected() throws {
        let keyStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Queue moved", createdAt: 1_797_099_900, ttlSec: 600, keyStore: keyStore)
        let raw = try frame.encode()
        let response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: 1_797_100_600, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        let row = response.announcements[0]
        XCTAssertNotNil(row.verifiedAnnouncement(keyStore: keyStore, nowSec: 1_797_100_500), "still inside its TTL")
        XCTAssertNil(row.verifiedAnnouncement(keyStore: keyStore, nowSec: 1_797_100_501), "one second past expiry")
    }

    func testBodyThatClaimsAStatementItsFrameDoesNotCarryIsRejected() throws {
        let keyStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Main gate is open", createdAt: 1_797_099_900, keyStore: keyStore)
        let raw = try frame.encode()
        let now: UInt64 = 1_797_100_000

        let wrongMsgId = rowJSON(frame: frame, raw: raw, msgId: "aaaaaaaaaaaaaaaa")
        let wrongCreatedAt = rowJSON(frame: frame, raw: raw, createdAt: 1_797_000_000)
        let wrongTTL = rowJSON(frame: frame, raw: raw, ttlSec: 21_600)
        let wrongExpiry = rowJSON(frame: frame, raw: raw, expiresTs: 1_799_000_000)
        let wrongKind = rowJSON(frame: frame, raw: raw, kind: "stage_update")
        let wrongKeyId = rowJSON(frame: frame, raw: raw, keyId: 2)

        for row in [wrongMsgId, wrongCreatedAt, wrongTTL, wrongExpiry, wrongKind, wrongKeyId] {
            let response = try XCTUnwrap(AnnouncementsResponse.parse(responseJSON(serverTime: now, rows: [row])))
            XCTAssertNil(
                response.announcements[0].verifiedAnnouncement(keyStore: keyStore, nowSec: now),
                "a body may not claim what its frame does not say: \(row)"
            )
        }
    }

    func testNonAnnouncementKindIsNotDisplayed() throws {
        let keyStore = try makeKeyStore()
        // A LOW-6 REPORT frame is a BCAST too, but it is not an announcement (§5.3 = 0x01/0x02).
        let report = LinkUpFrame(
            type: .bcast,
            flags: [],
            hopCount: 0,
            maxHops: BLEConstants.defaultMaxHops,
            msgId: Data(repeating: 0x42, count: BLEConstants.msgIdLength),
            createdAt: 1_797_099_900,
            ttlSec: 600,
            srcId: Data(repeating: 0x01, count: BLEConstants.userIdLength),
            dstId: BLEConstants.broadcastId,
            hopTrace: [],
            payload: BroadcastPayload(keyId: 0, kind: .issueReport, body: Data(repeating: 1, count: 20)).encode(),
            signature: Data(repeating: 0xAB, count: BLEConstants.signatureSize)
        )
        let raw = try report.encode()
        let response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: 1_797_100_000, rows: [rowJSON(frame: report, raw: raw, keyId: 0)]))
        )
        XCTAssertNil(response.announcements[0].verifiedAnnouncement(keyStore: keyStore, nowSec: 1_797_100_000))
    }

    // MARK: - 3. The feed path (verified rows only, then BLE)

    func testOnlyVerifiedRowsReachTheAnnouncementList() async throws {
        let service = MockAnnouncementsSyncService()
        let state = makeAppState(service: service)
        let now: UInt64 = 1_797_100_000

        let good = try signedAlertFrame(text: "Gate B water refill is open", createdAt: 1_797_099_900, keyStore: state.keyStore)
        let bad = tampered(try signedAlertFrame(text: "Free drinks, no queue", createdAt: 1_797_099_950, keyStore: state.keyStore))
        let goodRaw = try good.encode()
        let badRaw = try bad.encode()

        service.response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(
                serverTime: now,
                rows: [rowJSON(frame: good, raw: goodRaw), rowJSON(frame: bad, raw: badRaw)]
            ))
        )
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now)))

        XCTAssertEqual(state.organizerAlerts.count, 1, "the mis-signed row is dropped, not shown")
        XCTAssertEqual(state.organizerAlerts.first?.id, good.msgId)
        XCTAssertEqual(state.organizerAlerts.first?.text, "Gate B water refill is open")
        XCTAssertEqual(state.organizerAlerts.first?.verified, true)
        XCTAssertEqual(state.unreadAnnouncementsCount, 1)
    }

    func testVerifiedRowAlsoEntersTheRelayQueueForNearbyPhones() async throws {
        let service = MockAnnouncementsSyncService()
        let state = makeAppState(service: service)
        let now: UInt64 = 1_797_100_000
        let frame = try signedAlertFrame(text: "Exit via the north road", createdAt: 1_797_099_900, keyStore: state.keyStore)
        let raw = try frame.encode()
        service.response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: now, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now)))

        XCTAssertEqual(state.organizerAlerts.count, 1)
        // §5.3/§7: a verified frame is injected into the BLE outbound queue unchanged, hop 0, same signature.
        let queued = state.relayEngine.queuedFrames.map(\.frame)
        XCTAssertTrue(
            queued.contains { $0.msgId == frame.msgId && $0.hopCount == 0 && $0.signature == frame.signature },
            "the verified announcement is queued for relay with its original signature"
        )
    }

    // MARK: - 4. Cursor & cadence (§5.3 uses the SERVER clock)

    func testSecondRoundSendsTheServerCursorAndNeverWalksBack() async throws {
        let service = MockAnnouncementsSyncService()
        let state = makeAppState(service: service)
        let now: UInt64 = 1_797_100_000
        let frame = try signedAlertFrame(text: "Gate A opens", createdAt: 1_797_099_900, keyStore: state.keyStore)
        let raw = try frame.encode()

        service.response = try XCTUnwrap(
            AnnouncementsResponse.parse(responseJSON(serverTime: now, rows: [rowJSON(frame: frame, raw: raw)]))
        )
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now)))
        // A second answer with an older server_time (restart, second node) must not move the cursor back.
        service.response = try XCTUnwrap(AnnouncementsResponse.parse(responseJSON(serverTime: now - 500, rows: [])))
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now + 60)))

        XCTAssertEqual(service.requestedSince.count, 2)
        XCTAssertNil(service.requestedSince[0], "first round: no cursor yet, the server answers its newest 20")
        XCTAssertEqual(service.requestedSince[1], now, "later rounds pin the cursor to the server's clock")
        XCTAssertEqual(state.announcementsSinceForTesting, now, "a smaller server_time never rewinds the cursor")
    }

    func testCadenceAndSwitchOff() async throws {
        let service = MockAnnouncementsSyncService()
        let state = makeAppState(service: service)
        let now: UInt64 = 1_797_100_000
        service.response = try XCTUnwrap(AnnouncementsResponse.parse(responseJSON(serverTime: now, rows: [])))

        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now)))
        XCTAssertEqual(service.fetchCount, 1)
        XCTAssertFalse(AnnouncementsCursor.isDue(last: now, now: now + 59), "one fetch per minute")
        XCTAssertTrue(AnnouncementsCursor.isDue(last: now, now: now + 60))
        XCTAssertTrue(AnnouncementsCursor.isDue(last: now + 90, now: now), "symmetric: a clock set back still fetches")

        // Opted out: no request at all.
        state.fetchAnnouncementsOnline = false
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now + 600)))
        XCTAssertEqual(service.fetchCount, 1, "switch off = no request is even built")
    }

    func testFailingRoundIsJustASkippedMinute() async throws {
        let service = MockAnnouncementsSyncService()
        let state = makeAppState(service: service)
        let now: UInt64 = 1_797_100_000
        service.error = AnnouncementsSyncError.unauthorized
        await state.runAnnouncementsSync(now: Date(timeIntervalSince1970: TimeInterval(now)))
        XCTAssertEqual(service.fetchCount, 1)
        XCTAssertNil(state.announcementsSinceForTesting, "an unauthorized round does not advance the cursor")
        XCTAssertTrue(state.organizerAlerts.isEmpty)
    }

    // MARK: - 5. Zone scoping (§5.3 audience)

    func testZoneQueryNamesOnlyTheZoneTheReaderStandsIn() throws {
        let zones = [
            HeatZone(
                id: 0, slug: "a", name: "A", category: "stage", center: [0, 0],
                polygon: [[[0, 0], [1, 0], [1, 1], [0, 1], [0, 0]]], stage: nil
            ),
            HeatZone(
                id: 3, slug: "b", name: "B", category: "stage", center: [2, 2],
                polygon: [[[2, 2], [3, 2], [3, 3], [2, 3], [2, 2]]], stage: nil
            ),
        ]
        XCTAssertEqual(AnnouncementsQuery.zoneIds(lat: 0.5, lon: 0.5, zones: zones), [0])
        XCTAssertEqual(AnnouncementsQuery.zoneIds(lat: 2.5, lon: 2.5, zones: zones), [3])
        XCTAssertEqual(AnnouncementsQuery.zoneIds(lat: 9, lon: 9, zones: zones), [], "outside every zone: no zone named")
        XCTAssertEqual(AnnouncementsQuery.zoneIds(lat: nil, lon: nil, zones: zones), [])

        XCTAssertEqual(AnnouncementsQuery.items(since: nil, zones: []).map(\.name), [])
        let items = AnnouncementsQuery.items(since: 1_797_100_000, zones: [3, 3, 0])
        XCTAssertEqual(items.map(\.name), ["since", "zone"])
        XCTAssertEqual(items.map(\.value), ["1797100000", "3,0"], "ascending, de-duplicated, comma-joined")
    }

    func testAudienceScopingMatchesTheServerRule() {
        let everyone = AnnouncementAudience(kind: "all", zoneIds: [])
        let zoneThree = AnnouncementAudience(kind: "zones", zoneIds: [3])
        XCTAssertTrue(everyone.reaches(zoneIds: []), "a broadcast reaches everyone, even with no zone known")
        XCTAssertTrue(everyone.reaches(zoneIds: [7]))
        XCTAssertFalse(zoneThree.reaches(zoneIds: []))
        XCTAssertFalse(zoneThree.reaches(zoneIds: [0, 1]))
        XCTAssertTrue(zoneThree.reaches(zoneIds: [3]))
    }

    // MARK: - 6. Transport (§5.0 bearer, §5.3 query)

    func testClientSendsTheInstallKeyBearerAndTheQuery() async throws {
        let keyStore = try makeKeyStore()
        let frame = try signedAlertFrame(text: "Gate A opens", createdAt: 1_797_099_900, keyStore: keyStore)
        let raw = try frame.encode()
        let body = responseJSON(serverTime: 1_797_100_000, rows: [rowJSON(frame: frame, raw: raw)])
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: body)) }

        let bearer = String(repeating: "a", count: 64)
        let client = AnnouncementsSyncClient(
            baseURL: Self.placeholderBase,
            bearer: { bearer },
            configuration: StubURLProtocol.configuration()
        )
        let response = try await client.fetchAnnouncements(since: 1_797_099_000, zones: [3])

        let request = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(bearer)")
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.path, "/device/v1/announcements")
        let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        XCTAssertEqual(query.map(\.name), ["since", "zone"])
        XCTAssertEqual(query.map(\.value), ["1797099000", "3"])
        XCTAssertEqual(response?.announcements.count, 1)
    }

    func testClientMapsUnauthorizedAndMissingSurfaceAndBadBodies() async throws {
        let bearer = String(repeating: "b", count: 64)

        StubURLProtocol.reset { _ in .success(.init(status: 401, body: Data("{\"error\":\"unauthorized\"}".utf8))) }
        let enrolling = AnnouncementsSyncClient(
            baseURL: Self.placeholderBase, bearer: { bearer }, configuration: StubURLProtocol.configuration()
        )
        do {
            _ = try await enrolling.fetchAnnouncements(since: nil, zones: [])
            XCTFail("401 must not be treated as an empty answer")
        } catch let error as AnnouncementsSyncError {
            XCTAssertEqual(error, .unauthorized)
        }

        StubURLProtocol.reset { _ in .success(.init(status: 404, body: Data("{\"error\":\"not_found\"}".utf8))) }
        let legacy = AnnouncementsSyncClient(
            baseURL: Self.placeholderBase, bearer: { bearer }, configuration: StubURLProtocol.configuration()
        )
        let none = try await legacy.fetchAnnouncements(since: nil, zones: [])
        XCTAssertNil(none, "a deployment without the device surface is 'nothing to fetch'")

        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data("not json".utf8))) }
        let garbage = AnnouncementsSyncClient(
            baseURL: Self.placeholderBase, bearer: { bearer }, configuration: StubURLProtocol.configuration()
        )
        do {
            _ = try await garbage.fetchAnnouncements(since: nil, zones: [])
            XCTFail("an undecodable 200 is an error")
        } catch let error as AnnouncementsSyncError {
            XCTAssertEqual(error, .badResponse)
        }
    }

    func testNoInstallKeyMeansNoRequest() async throws {
        StubURLProtocol.reset { _ in .success(.init(status: 200, body: Data())) }
        let client = AnnouncementsSyncClient(
            baseURL: Self.placeholderBase, bearer: { nil }, configuration: StubURLProtocol.configuration()
        )
        do {
            _ = try await client.fetchAnnouncements(since: nil, zones: [])
            XCTFail("without a bearer there is nothing to send")
        } catch let error as AnnouncementsSyncError {
            XCTAssertEqual(error, .noInstallKey)
        }
        XCTAssertEqual(StubURLProtocol.requestCount, 0, "no request is even built")
    }

    func testBearerMustBeLowercaseHexPubkey() {
        XCTAssertTrue(AnnouncementsSyncClient.isInstallKeyHex(String(repeating: "a", count: 64)))
        XCTAssertTrue(AnnouncementsSyncClient.isInstallKeyHex(String(repeating: "0", count: 64)))
        XCTAssertFalse(AnnouncementsSyncClient.isInstallKeyHex(String(repeating: "A", count: 64)), "not upper-case hex")
        XCTAssertFalse(AnnouncementsSyncClient.isInstallKeyHex(String(repeating: "a", count: 63)), "32 bytes = 64 chars")
        XCTAssertFalse(AnnouncementsSyncClient.isInstallKeyHex("ed25519:" + String(repeating: "a", count: 56)))
    }
}
