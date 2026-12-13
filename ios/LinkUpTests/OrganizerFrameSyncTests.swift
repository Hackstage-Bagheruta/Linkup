import CoreLocation
import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

// ORG-IOS (task f0ff4363): the `/device/v1` sync — ORGANIZER-PLATFORM v1.2 @ 4cdb2dc §5 (four RULED routes, LOW-6
// §6 bodies) — driven against a stub transport, with no network and no wall-clock sleeping.
//
// HONESTY NOTE: this file was written on a Linux host with no Swift toolchain and no Xcode, so it has NOT been run.
// What did run is the static probe in the task report (JSON key names against core/reports/traces/report_vectors.json,
// brace/structure check) and `node --test core/reports/report.test.mjs`. A Mac must run:
//
//   xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
//     -skip-testing:LinkUpUITests -only-testing:LinkUpTests/OrganizerFrameSyncTests
//
// and, because this branch also turns `ReportSyncSettings.isEnabled` into a consent gate, the neighbours:
//
//   xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
//     -skip-testing:LinkUpUITests \
//     -only-testing:LinkUpTests/IssueReportTests \
//     -only-testing:LinkUpTests/AnnouncementsTests \
//     -only-testing:LinkUpTests/LogV1Tests

// Two traps this file used to fall into, kept as comments because both looked like product bugs on the Mac:
//   * `issueReportStoreState(for:)` evaluates the LOW-6 TTL. Called without `now:` it uses the WALL clock, so a
//     fixture created at a fake `t` is already `.expired` in real time (TTLs are 1 200–10 800 s). Every call site
//     here passes the round's own `t`; the accessor's default stays the wall clock for UI callers.
//   * `sendIssueReport` needs a fix at most 120 s old (§5). A second report at `t + 600` therefore needs its own
//     `handleLocationFix`, otherwise the call returns `.failure(.unavailable(.noFix))` and a `try ... .get()` turns
//     that into an opaque "caught error" instead of a named expectation — no `.get()` in the outbox test any more.
//
/// A stub of the whole device transport: records what the app did and answers what the test needs. The app is driven
/// through its real state machine (`AppState`), never through a re-implementation of it.
private final class StubOrganizerTransport: OrganizerDeviceTransport {
    enum Mode {
        case accept
        case offline
        case unauthorized
        case rateLimited
        case server(Int)
        case rejectFrame(String)
    }

    var mode: Mode = .accept
    var activeResponse: ActiveReportsResponse?
    var announcementResponse: DeviceAnnouncementsResponse?
    var enrolledAlready = true

    let installBearer: String

    private(set) var enrollCalls = 0
    /// Every `POST /device/v1/frames` the app made, including the ones that threw. The outbox tests assert on it so a
    /// second, unintended round (a stray foreground tick) is caught by name instead of quietly bumping `attempts`.
    private(set) var postAttempts = 0
    private(set) var postedFrames: [Data] = []
    private(set) var activeSinceCalls: [UInt32] = []
    private(set) var announcementSinceCalls: [UInt32] = []

    init(installBearer: String = String(repeating: "ab", count: 32)) {
        self.installBearer = installBearer
    }

    func enroll() async throws -> DeviceEnrollResponse {
        enrollCalls += 1
        if case .offline = mode { throw OrganizerDeviceError.offline }
        if case .rateLimited = mode { throw OrganizerDeviceError.rateLimited }
        return DeviceEnrollResponse(enrolled: enrolledAlready, installPubkey: installBearer)
    }

    func postFrame(_ frame: Data) async throws -> PostFrameResponse {
        postAttempts += 1
        if case let .rejectFrame(reason) = mode { return PostFrameResponse(accepted: false, reason: reason) }
        try failIfNeeded()
        postedFrames.append(frame)
        // An idempotent re-post answers `accepted` with no msg_id, which is success for the outbox.
        return PostFrameResponse(accepted: true)
    }

    func fetchActiveReports(since: UInt32) async throws -> ActiveReportsResponse {
        activeSinceCalls.append(since)
        try failIfNeeded()
        return activeResponse ?? ActiveReportsResponse(serverTime: since, reports: [], frames: [])
    }

    func fetchAnnouncements(since: UInt32) async throws -> DeviceAnnouncementsResponse {
        announcementSinceCalls.append(since)
        try failIfNeeded()
        return announcementResponse ?? DeviceAnnouncementsResponse(serverTime: since, announcements: [])
    }

    private func failIfNeeded() throws {
        switch mode {
        case .offline: throw OrganizerDeviceError.offline
        case .unauthorized: throw OrganizerDeviceError.unauthorized
        case .rateLimited: throw OrganizerDeviceError.rateLimited
        case let .server(status): throw OrganizerDeviceError.server(status: status)
        case .accept, .rejectFrame: return
        }
    }
}

@MainActor
final class OrganizerFrameSyncTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var installKeys: InMemoryAnonymousReportKeyStore!

    private let installSeed = Data(repeating: 0x21, count: 32)
    private let festivalSpot = CLLocationCoordinate2D(latitude: 43.96585, longitude: 28.64305)
    /// Just outside the LOW-6 bbox (lat 43.945..43.985, lon 28.610..28.665).
    private let outsideSpot = CLLocationCoordinate2D(latitude: 44.50000, longitude: 28.64305)

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.orgframes.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        installKeys = InMemoryAnonymousReportKeyStore(seed: installSeed)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        suiteName = nil
        installKeys = nil
        super.tearDown()
    }

    // MARK: - Fixtures & helpers

    private func loadVectors() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/OrganizerFrameSyncTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("core/reports/traces/report_vectors.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func vectorFrame(_ id: String, in vectors: [String: Any]) throws -> Data {
        let frames = try XCTUnwrap(vectors["frames"] as? [[String: Any]])
        let errors = try XCTUnwrap(vectors["decode_errors"] as? [[String: Any]])
        for entry in frames + errors where entry["id"] as? String == id {
            return try XCTUnwrap(Data(hexString: try XCTUnwrap(entry["frame"] as? String)))
        }
        // A renamed or missing vector must FAIL the test, never be skipped (review F2: `XCTFail` followed by
        // `throw XCTSkip` reports the whole test as SKIPPED, so a renamed vector silently switches off every
        // canonical assertion below it). Throwing a plain error keeps this helper `throws` and leaves the test red.
        XCTFail("vector frame \(id) is missing from core/reports/traces/report_vectors.json")
        throw NSError(domain: "OrganizerFrameSyncTests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "vector frame \(id) is missing from core/reports/traces/report_vectors.json"
        ])
    }

    /// A real organizer-signed RESOLVE frame (LOW-6 §2.3, `key_id` 1), optionally with a broken signature.
    private func makeSignedResolveFrame(
        reportId: Data,
        createdAt: UInt32,
        keyStore: OrganizerKeyStore,
        tamperSignature: Bool = false
    ) throws -> String {
        let unlocked = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex,
            in: keyStore
        ).get()
        var frame = try IssueReportCodec.makeResolveFrame(
            reportId: reportId, createdAt: createdAt, signingKey: unlocked, keyStore: keyStore
        )
        if tamperSignature, var sig = frame.signature {
            sig[0] ^= 0xFF
            frame = LinkUpFrame(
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
                signature: sig
            )
        }
        return try frame.encode().hexString
    }

    private func fix(_ coordinate: CLLocationCoordinate2D, at date: Date) -> CLLocation {
        CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: date)
    }

    /// Builds the app with a stub transport. `shareIssueReportsOnline` defaults to **OFF** in the app (lead ruling),
    /// so the tests that exercise the mirror turn it on explicitly; `consent: false` keeps it off.
    private func makeApp(
        transport: StubOrganizerTransport?,
        consent: Bool = true,
        outboxURL: URL? = nil
    ) -> AppState {
        let app = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            consumedTokensStorageURL: nil,
            anonymousReportKeyStore: installKeys,
            organizerTransport: transport,
            deviceOutboxFileURL: outboxURL
        )
        // The "sent one, try now" tick is foreground-only; switching it off makes each round explicit below instead of
        // racing a background Task.
        app.setAppActive(false)
        if consent { app.shareIssueReportsOnline = true }
        // Demo Organizer Test Key #1, as in AnnouncementsTests (the test bundle may omit org_keys.json).
        if app.keyStore.key(for: 1) == nil,
           let pk = Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex) {
            try? app.keyStore.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1")
        }
        return app
    }

    private func makeSignedAlertBytes(
        text: String,
        createdAt: UInt32,
        ttlSec: UInt16 = 3600,
        keyStore: OrganizerKeyStore,
        tamperSignature: Bool = false
    ) throws -> Data {
        let unlocked = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex,
            in: keyStore
        ).get()
        var frame = try OrganizerAnnouncementSigner.makeSignedAlertFrame(
            text: text,
            ttlSec: ttlSec,
            now: createdAt,
            signingKey: unlocked,
            keyStore: keyStore
        ).get()
        if tamperSignature, var sig = frame.signature {
            sig[0] ^= 0xFF
            frame = LinkUpFrame(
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
                signature: sig
            )
        }
        return try frame.encode()
    }

    // MARK: - 1. §5.0 enroll: exact body, 55-byte preimage, bearer = install pubkey

    func testEnrollRequestBodyAndRuledPreimage() throws {
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(DeviceEnrollRequest(
                    installPubkey: String(repeating: "ab", count: 32),
                    sig: String(repeating: "cd", count: 64)
                ))
            ) as? [String: Any]
        )
        XCTAssertEqual(json.keys.sorted(), ["install_pubkey", "sig"], "§5.0 frozen body")

        let publicKey = installKeys.loadOrCreate().publicKey.rawRepresentation
        let preimage = OrganizerDeviceClient.enrollPreimage(installPublicKey: publicKey)
        XCTAssertEqual(preimage.count, 55, "23-byte ASCII domain + 32-byte pubkey, nothing else")
        XCTAssertEqual(preimage.count, OrganizerDeviceClient.enrollPreimageLength)
        XCTAssertTrue(preimage.starts(with: Data("linkup-device-enroll-v1".utf8)))
        XCTAssertEqual(Data(preimage.suffix(32)), publicKey)

        // The bearer token IS the pubkey hex, and the signature is pure Ed25519 over the preimage.
        let client = OrganizerDeviceClient(
            baseURL: try XCTUnwrap(URL(string: "https://example.invalid")),
            installPublicKey: publicKey,
            sign: { _ in Data(repeating: 0, count: 64) }
        )
        XCTAssertEqual(client.installBearer, publicKey.hexString)
        XCTAssertEqual(client.installBearer.count, 64, "64 lowercase hex")
        XCTAssertEqual(client.installBearer, client.installBearer.lowercased())

        let signature = try installKeys.loadOrCreate().signature(for: preimage)
        XCTAssertEqual(signature.count, 64)
        XCTAssertTrue(
            installKeys.loadOrCreate().publicKey.isValidSignature(signature, for: preimage),
            "the install key verifies its own 55-byte enroll preimage"
        )
        // Domain separation: the same key signing the preimage must not verify as a frame signature.
        XCTAssertFalse(
            installKeys.loadOrCreate().publicKey.isValidSignature(signature, for: Data(publicKey.prefix(8))),
            "an enroll signature is not a frame signature"
        )

        let response = try JSONDecoder().decode(
            DeviceEnrollResponse.self,
            from: Data(#"{"enrolled":true,"install_pubkey":"aabb"}"#.utf8)
        )
        XCTAssertTrue(response.enrolled)
        XCTAssertEqual(response.installPubkey, "aabb")
    }

    // MARK: - 2. §5.1/§5.2/§5.3 DTO key names

    func testFramesRequestAndResponseKeys() throws {
        let request = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(PostFrameRequest(frame: "0a0b0c")))
                as? [String: Any]
        )
        XCTAssertEqual(request.keys.sorted(), ["frame"], "§5.1: {\"frame\":\"<hex>\"} and nothing else")
        XCTAssertEqual(request["frame"] as? String, "0a0b0c")

        let ok = try JSONDecoder().decode(
            PostFrameResponse.self,
            from: Data(#"{"accepted":true,"msg_id":"3e9a9b18c4d9adfd"}"#.utf8)
        )
        XCTAssertTrue(ok.accepted)
        XCTAssertEqual(ok.msgId, "3e9a9b18c4d9adfd")

        let refused = try JSONDecoder().decode(
            PostFrameResponse.self,
            from: Data(#"{"accepted":false,"reason":"expired"}"#.utf8)
        )
        XCTAssertFalse(refused.accepted)
        XCTAssertEqual(refused.reason, "expired")
    }

    func testActiveReportsResponseFrozenShape() throws {
        let json = """
        {"server_time":1797100000,
         "reports":[{"report_id":"bf01a55f0f3e164a","category":1,"lat":"43.971234","lon":"28.633210",
                     "created_at":1797099800,"expires_at":1797101600,"yes":4,"no":0,"status":"escalated"}],
         "frames":["0b0b"]}
        """
        let decoded = try JSONDecoder().decode(ActiveReportsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.serverTime, 1_797_100_000)
        let report = try XCTUnwrap(decoded.reports.first)
        XCTAssertEqual(report.reportId, "bf01a55f0f3e164a")
        XCTAssertEqual(report.category, 1)
        XCTAssertEqual(report.lat, "43.971234", "6 dp string, never a float")
        XCTAssertEqual(report.lon, "28.633210")
        XCTAssertEqual(report.createdAt, 1_797_099_800)
        XCTAssertEqual(report.expiresAt, 1_797_101_600)
        XCTAssertEqual(report.yes, 4)
        XCTAssertEqual(report.no, 0)
        XCTAssertEqual(report.status, "escalated")
        XCTAssertEqual(decoded.frames, ["0b0b"])

        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(ActiveReportDTO(
                    reportId: "aa", category: 2, lat: "1.000000", lon: "2.000000",
                    createdAt: 1, expiresAt: 2, yes: 3, no: 4, status: "active"
                ))
            ) as? [String: Any]
        )
        XCTAssertEqual(
            encoded.keys.sorted(),
            ["category", "created_at", "expires_at", "lat", "lon", "no", "report_id", "status", "yes"]
        )
    }

    func testAnnouncementsResponseKeysAndTolerantPriority() throws {
        let json = """
        {"server_time":1797100000,
         "announcements":[{"msg_id":"0123456789abcdef","kind":"alert","key_id":1,
                           "created_at":1797099900,"ttl_sec":1800,"frame_hex":"0a0b",
                           "unknown_future_key":true}]}
        """
        let decoded = try JSONDecoder().decode(DeviceAnnouncementsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.serverTime, 1_797_100_000)
        let item = try XCTUnwrap(decoded.announcements.first)
        XCTAssertEqual(item.msgId, "0123456789abcdef")
        XCTAssertEqual(item.kind, "alert")
        XCTAssertEqual(item.keyId, 1)
        XCTAssertEqual(item.createdAt, 1_797_099_900)
        XCTAssertEqual(item.ttlSec, 1_800)
        XCTAssertEqual(item.frameHex, "0a0b")
        XCTAssertEqual(item.frameData, Data([0x0a, 0x0b]))
        XCTAssertFalse(item.isPriorityBanner, "absent priority = 0 = no banner")
        XCTAssertNil(item.priority, "and it is not invented")

        // `priority` is not in the pinned item shape but is read when present; 0..2 is the ruled range.
        let priorityJSON = """
        {"server_time":1,"announcements":[{"frame_hex":"0a0b","priority":2}]}
        """
        let withPriority = try JSONDecoder().decode(DeviceAnnouncementsResponse.self, from: Data(priorityJSON.utf8))
        XCTAssertEqual(withPriority.announcements.first?.priority, 2)
        XCTAssertTrue(try XCTUnwrap(withPriority.announcements.first).isPriorityBanner)
        XCTAssertNil(withPriority.announcements.first?.msgId, "msg_id is optional: the frame has one")

        // N1: `priority` is not in the §5.3 device item at all (v1.2 §6.1: desk-side ordering only), so only 0...2 is
        // honoured — an out-of-range or hostile number can never promote an announcement to urgent.
        XCTAssertEqual(DeviceAnnouncementDTO(frameHex: "0a0b", priority: 0).priorityLevel, 0)
        XCTAssertEqual(DeviceAnnouncementDTO(frameHex: "0a0b", priority: 1).priorityLevel, 1)
        XCTAssertEqual(DeviceAnnouncementDTO(frameHex: "0a0b", priority: 2).priorityLevel, 2)
        for junk in [3, 7, 255, -1, Int.min, Int.max] {
            let junkItem = DeviceAnnouncementDTO(frameHex: "0a0b", priority: junk)
            XCTAssertNil(junkItem.priorityLevel, "priority \(junk) is out of range")
            XCTAssertFalse(junkItem.isPriorityBanner, "priority \(junk) must not raise a banner")
        }
        XCTAssertFalse(DeviceAnnouncementDTO(frameHex: "0a0b").isPriorityBanner, "absent = no banner")

        // Impossible payloads never reach the decoder.
        XCTAssertNil(DeviceAnnouncementDTO(frameHex: "zz").frameData)
        XCTAssertNil(DeviceAnnouncementDTO(frameHex: "").frameData)
        XCTAssertNil(
            DeviceAnnouncementDTO(
                frameHex: Data(repeating: 0, count: LinkUpBLEManager.maxFrameBytes + 1).hexString
            ).frameData
        )
    }

    // MARK: - 3. Ten categories, codes 0..9, 10..255 dropped

    func testTenCategoriesAndOutOfRangeCodesAreDropped() throws {
        // The ruled table, verbatim (ORGANIZER-PLATFORM §8.2 = LOW-6 §3).
        let expected: [(code: UInt8, id: String, threshold: Int, ttl: UInt16)] = [
            (0, "overcrowding", 10, 1_800),
            (1, "medical", 3, 1_800),
            (2, "fight", 3, 1_200),
            (3, "lost_person", 3, 3_600),
            (4, "fire_smoke", 3, 1_800),
            (5, "blocked_exit", 10, 3_600),
            (6, "toilets_unusable", 25, 10_800),
            (7, "no_water", 25, 10_800),
            (8, "spill_flooding", 25, 7_200),
            (9, "long_queue", 25, 1_800),
        ]
        XCTAssertEqual(IssueReportCategory.all.count, 10)
        for row in expected {
            let category = try XCTUnwrap(IssueReportCategory.category(code: row.code), "code \(row.code)")
            XCTAssertEqual(category.id, row.id)
            XCTAssertEqual(category.threshold, row.threshold)
            XCTAssertEqual(category.ttlSec, row.ttl)
        }
        for code in UInt8(10)...UInt8(255) {
            XCTAssertNil(IssueReportCategory.category(code: code), "§8.2: 10..255 is dropped, code \(code)")
        }

        // The frame decoder agrees, on the official victim frames from the vectors.
        let vectors = try loadVectors()
        let store = try OrganizerKeyStore()
        for id in ["report_category_10", "report_category_255"] {
            let raw = try vectorFrame(id, in: vectors)
            guard case let .failure(reason) = IssueReportCodec.decode(rawFrame: raw, keyStore: store) else {
                return XCTFail("\(id) must not decode")
            }
            XCTAssertEqual(reason, .category, "\(id)")
        }
    }

    @MainActor
    func testServerRowWithAnOutOfRangeCategoryIsDroppedNotInvented() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let t: UInt32 = 1_797_100_000
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t,
            reports: [
                ActiveReportDTO(reportId: "aa11bb22cc33dd44", category: 10, lat: "43.970000", lon: "28.630000",
                                createdAt: t, expiresAt: t + 1_800, yes: 3, no: 0, status: "active"),
                ActiveReportDTO(reportId: "aa11bb22cc33dd45", category: 255, lat: "43.970000", lon: "28.630000",
                                createdAt: t, expiresAt: t + 1_800, yes: 3, no: 0, status: "active"),
            ],
            frames: []
        )
        await app.refreshActiveReports(transport: transport, now: t)
        XCTAssertTrue(app.issueReportPins.isEmpty, "nothing was invented for codes 10/255")
        XCTAssertTrue(app.pendingResolutionHints.isEmpty, "and no lifecycle hint was derived from them")
        // Nothing is kept for a row this app cannot render: no pin, no hint, and no exact-count overlay either.
        let unrenderable = try XCTUnwrap(Data(hexString: "aa11bb22cc33dd44"))
        XCTAssertNil(app.serverExactCounts(for: unrenderable), "no exact-count overlay for an unrenderable category")
    }

    // MARK: - 4. The bbox gate (§8.1/§8.2: the phone's own fix, inside the festival bbox)

    @MainActor
    func testReportIsGatedOnAFreshInBBoxFix() throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))

        XCTAssertEqual(app.issueReportAvailability(now: now), .noFix)
        XCTAssertEqual(app.sendIssueReport(category: medical, now: now), .failure(.unavailable(.noFix)))

        app.handleLocationFix(fix(outsideSpot, at: now), now: now)
        XCTAssertEqual(app.issueReportAvailability, .outsideFestival)
        XCTAssertEqual(app.sendIssueReport(category: medical, now: now), .failure(.unavailable(.outsideFestival)))
        XCTAssertEqual(app.deviceOutboxCount, 0, "no in-bbox fix, nothing queued")

        app.handleLocationFix(fix(festivalSpot, at: now.addingTimeInterval(-121)), now: now)
        XCTAssertEqual(app.issueReportAvailability, .noFix, "fix older than 2 min")

        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        XCTAssertEqual(app.issueReportAvailability, .ready)
        XCTAssertNoThrow(try app.sendIssueReport(category: medical, now: now).get())
        XCTAssertEqual(app.deviceOutboxCount, 1)

        // The bbox itself: 43.945..43.985 / 28.610..28.665 inclusive, and rejected just outside.
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 43_945_000, lonE6: 28_610_000))
        XCTAssertTrue(IssueReportRules.inBounds(latE6: 43_985_000, lonE6: 28_665_000))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_944_999, lonE6: 28_643_000))
        XCTAssertFalse(IssueReportRules.inBounds(latE6: 43_965_000, lonE6: 28_665_001))

        // The official out-of-bbox victim frame is refused by the decoder as well.
        let vectors = try loadVectors()
        let raw = try vectorFrame("report_outside_bbox", in: vectors)
        guard case let .failure(reason) = IssueReportCodec.decode(rawFrame: raw, keyStore: try OrganizerKeyStore()) else {
            return XCTFail("report_outside_bbox must not decode")
        }
        XCTAssertEqual(reason, .outOfBounds)
    }

    // MARK: - 5. Outbox + backoff state machine (§5.1, §11)

    func testOutboxIsKeyedByMsgIdAndBoundedByFifty() {
        var outbox = DeviceFrameOutbox()
        XCTAssertTrue(outbox.enqueue(id: "aa", frameHex: "01", kind: .report, isOwn: true, createdAt: 10, expiresAt: 100))
        XCTAssertFalse(
            outbox.enqueue(id: "aa", frameHex: "01", kind: .report, isOwn: true, createdAt: 10, expiresAt: 100),
            "same msg_id: one entry, the idempotency key"
        )
        XCTAssertEqual(outbox.count, 1)

        for index in 0..<DeviceFrameOutbox.maxEntries {
            outbox.enqueue(
                id: String(format: "%02d", index), frameHex: "02", kind: .vote, isOwn: false,
                createdAt: UInt32(1_000 + index), expiresAt: 9_999
            )
        }
        XCTAssertEqual(outbox.count, DeviceFrameOutbox.maxEntries, "§11: at most 50 queued frames")
        XCTAssertNil(outbox.entry(id: "aa"), "the oldest frame made room for the newest")
        XCTAssertNotNil(outbox.entry(id: "49"))
        XCTAssertEqual(outbox.entries.first?.id, "00")
    }

    func testBackoffLadderIsMin900And30TimesTwoToTheNMinusOne() {
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 0), 0)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 1), 30)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 2), 60)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 3), 120)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 4), 240)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 5), 480)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 6), 900)
        XCTAssertEqual(DeviceFrameOutbox.backoffSeconds(failureCount: 40), 900, "capped, never unbounded")

        var outbox = DeviceFrameOutbox()
        outbox.enqueue(id: "aa", frameHex: "01", kind: .report, isOwn: true, createdAt: 10, expiresAt: 10_000)
        XCTAssertEqual(outbox.dueEntries(now: 10).count, 1, "a fresh entry is due immediately")
        outbox.recordFailure(id: "aa", now: 100, error: "offline")
        XCTAssertEqual(outbox.entry(id: "aa")?.attempts, 1)
        XCTAssertEqual(outbox.entry(id: "aa")?.nextAttemptAt, 130)
        XCTAssertEqual(outbox.entry(id: "aa")?.lastError, "offline")
        XCTAssertTrue(outbox.dueEntries(now: 129).isEmpty, "still backing off")
        XCTAssertEqual(outbox.dueEntries(now: 130).count, 1)
        outbox.recordFailure(id: "aa", now: 130, error: "offline")
        XCTAssertEqual(outbox.entry(id: "aa")?.nextAttemptAt, 190, "30 -> 60")
        outbox.prune(now: 10_000 + DeviceFrameOutbox.pruneSlackSec + 1)
        XCTAssertTrue(outbox.entries.isEmpty, "an expired frame is dropped, the server would reject it")
    }

    func testOutboxSurvivesARelaunch() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("org-outbox-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        var outbox = DeviceFrameOutbox(fileURL: url)
        outbox.enqueue(id: "aa", frameHex: "0102", kind: .report, isOwn: true, createdAt: 10, expiresAt: 5_000)
        outbox.recordFailure(id: "aa", now: 20, error: "offline")
        outbox.save()
        let reloaded = DeviceFrameOutbox(fileURL: url)
        XCTAssertEqual(reloaded.entries, outbox.entries, "the queue survives a relaunch")
    }

    // MARK: - 6. The mirror: exact bytes, own + relayed frames, idempotent re-post

    @MainActor
    func testOwnReportIsPostedAsTheExactSignedFrameOnceIdempotently() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let raw = try frame.encode()

        XCTAssertTrue(app.organizerSyncAllowed)
        let entry = try XCTUnwrap(app.deviceOutboxEntries.first)
        XCTAssertEqual(entry.id, frame.msgId.hexString, "idempotency key = msg_id")
        XCTAssertEqual(entry.frameHex, raw.hexString, "the exact bytes the radio broadcast, not a re-encode")
        XCTAssertEqual(entry.kind, .report)
        XCTAssertTrue(entry.isOwn)
        XCTAssertEqual(entry.expiresAt, UInt32(clamping: frame.expiresAt))
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId }, "BLE first")

        let t = UInt32(now.timeIntervalSince1970)
        await app.flushDeviceOutbox(transport: transport, now: t)
        XCTAssertEqual(transport.postedFrames.first, raw)
        XCTAssertEqual(app.deviceOutboxCount, 0)

        await app.flushDeviceOutbox(transport: transport, now: t + 1)
        XCTAssertEqual(transport.postedFrames.count, 1, "a cleared entry is never re-posted")
    }

    @MainActor
    func testRelayedReportFromAnotherPhoneIsPostedToo() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let t: UInt32 = 1_797_100_000
        let otherKey = Curve25519.Signing.PrivateKey()
        let fire = try XCTUnwrap(IssueReportCategory.category(code: 4))
        let frame = try IssueReportCodec.makeReportFrame(
            category: fire, latE6: 43_965_800, lonE6: 28_643_000, createdAt: t, key: otherKey
        )
        let raw = try frame.encode()

        XCTAssertNotNil(app.handleIncomingRawFrame(raw, now: t).deliveredFrame, "delivered over the BLE path")
        let entry = try XCTUnwrap(app.deviceOutboxEntries.first, "§5.1: relayed frames are posted too")
        XCTAssertEqual(entry.id, frame.msgId.hexString)
        XCTAssertEqual(entry.frameHex, raw.hexString)
        XCTAssertEqual(entry.kind, .report)
        XCTAssertFalse(entry.isOwn)
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId }, "and relayed onward")
    }

    @MainActor
    func testConsentDefaultsOffAndNoHostKeepsEverythingOffline() throws {
        let transport = StubOrganizerTransport()
        // No explicit consent here: the app's own default must be OFF (lead ruling on the review).
        let fresh = makeApp(transport: transport, consent: false)
        XCTAssertFalse(fresh.shareIssueReportsOnline, "the switch ships OFF")
        XCTAssertFalse(fresh.organizerSyncAllowed)

        let app = makeApp(transport: transport)
        app.shareIssueReportsOnline = false
        XCTAssertFalse(app.organizerSyncAllowed)

        let now = Date(timeIntervalSince1970: 1_797_100_000)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        XCTAssertEqual(app.deviceOutboxCount, 0, "no consent: nothing is queued for the server")
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId }, "BLE unchanged")

        let withoutHost = makeApp(transport: nil)
        XCTAssertFalse(withoutHost.organizerDeviceSyncAvailable, "no host: no switch in Settings")
        XCTAssertFalse(withoutHost.organizerSyncAllowed)
        XCTAssertNil(withoutHost.organizerInstallBearer)
    }

    // MARK: - 7. Offline / rejected / unauthorized handling

    @MainActor
    func testOfflineKeepsTheEntryAndUnauthorizedReEnrolls() async throws {
        let transport = StubOrganizerTransport()
        transport.mode = .offline
        let app = makeApp(transport: transport)
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        // Deliberately no `try ... .get()` in this test: on a `.failure` it throws out of the test and XCTest reports
        // an opaque `caught error: unavailable(...)` with no line pointing at the real expectation. `guard case` +
        // `XCTFail` keeps every expectation named and cannot hide a second problem behind the first.
        guard case let .success(firstFrame) = app.sendIssueReport(category: medical, now: now) else {
            return XCTFail("the fixture needs a successful report at t (fresh fix, in the bbox, not rate limited)")
        }
        let t = UInt32(now.timeIntervalSince1970)
        XCTAssertEqual(transport.postAttempts, 0, "no round has run yet, so nothing reached the transport")

        await app.flushDeviceOutbox(transport: transport, now: t)
        XCTAssertEqual(transport.postAttempts, 1, "exactly one attempt: no stray foreground round hit the stub")
        XCTAssertEqual(app.deviceOutboxCount, 1, "offline keeps everything queued")
        XCTAssertEqual(app.deviceOutboxEntries.first?.id, firstFrame.msgId.hexString, "queued under the report's msg_id")
        XCTAssertEqual(app.deviceOutboxEntries.first?.attempts, 1)
        XCTAssertEqual(app.deviceOutboxEntries.first?.nextAttemptAt, t + 30, "§11 first rung")
        XCTAssertEqual(app.deviceOutboxEntries.first?.lastError, "offline")

        // A frame the server decodes and refuses is permanent: the entry is dropped, not retried forever.
        transport.mode = .rejectFrame("expired")
        await app.flushDeviceOutbox(transport: transport, now: t + 30)
        XCTAssertEqual(app.deviceOutboxCount, 0, "accepted:false / 400 drops the entry")
        XCTAssertEqual(transport.postAttempts, 2)

        // A refused bearer makes the next round enroll again (the enrolling flag is cleared).
        // The second report needs its OWN fresh fix: LOW-6 §5 accepts a fix at most 120 s old, and this one is at
        // t + 600 — reusing the t fix here would make `sendIssueReport` return `.failure(.unavailable(.noFix))` and
        // throw out of the test, which is what took this test down before. §4.1 still allows the report itself
        // (|Δt| = 600 s is not inside the 600 s window).
        transport.mode = .unauthorized
        let later = now.addingTimeInterval(600)
        app.handleLocationFix(fix(festivalSpot, at: later), now: later)
        guard case let .success(second) = app.sendIssueReport(category: medical, now: later) else {
            return XCTFail("§4.1 allows a report at t+600 and a fresh fix was just recorded for it")
        }
        await app.flushDeviceOutbox(transport: transport, now: t + 600)
        XCTAssertEqual(app.deviceOutboxEntries.first?.id, second.msgId.hexString)
        XCTAssertEqual(app.deviceOutboxEntries.first?.lastError, "unauthorized")
        XCTAssertEqual(transport.postAttempts, 3, "the 401 kept the entry instead of retrying in a loop")

        transport.mode = .accept
        transport.enrolledAlready = true
        let before = transport.enrollCalls
        await app.runOrganizerSyncRound(now: Date(timeIntervalSince1970: TimeInterval(t + 1_000)))
        XCTAssertEqual(transport.enrollCalls, before + 1, "exactly one new enroll")
        XCTAssertEqual(transport.postAttempts, 4, "and exactly one more post: the queued frame")
        XCTAssertEqual(app.deviceOutboxCount, 0, "then the queued frame goes through")
    }

    // MARK: - 8. §5.2 exact counts, status, and the resolved/dismissed feed

    @MainActor
    func testServerCountsAreExactButResolutionNeedsTheSignedFrame() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let t = UInt32(now.timeIntervalSince1970)

        let offlinePin = try XCTUnwrap(app.issueReportPins.first { $0.id == frame.msgId })
        XCTAssertTrue(offlinePin.countsAreApproximate, "offline: the LOW-6 \"~\" stays")
        XCTAssertEqual(offlinePin.confirmationsText, "~0/3")

        // (1) Exact counts come from the server, and Confirmed is the local §4 rule on that exact count.
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t + 60,
            reports: [
                ActiveReportDTO(reportId: frame.msgId.hexString, category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 2, no: 1, status: "active")
            ],
            frames: []
        )
        await app.refreshActiveReports(transport: transport, now: t + 60)
        var pin = try XCTUnwrap(app.issueReportPins.first { $0.id == frame.msgId })
        XCTAssertFalse(pin.countsAreApproximate, "the server counts every vote: no \"~\"")
        XCTAssertEqual(pin.confirmationsText, "2/3")
        XCTAssertEqual(pin.no, 1)
        XCTAssertFalse(pin.isConfirmed)
        XCTAssertTrue(app.pendingResolutionHints.isEmpty)
        XCTAssertEqual(app.serverExactCounts(for: frame.msgId)?.yes, 2)

        // (2) F1 (a): the lifecycle mirror says "resolved" but NO signed frame has arrived. The report must stay on
        // the map — pending, never hidden — and nothing may be persisted as resolved.
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t + 120,
            reports: [
                ActiveReportDTO(reportId: frame.msgId.hexString, category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 3, no: 1, status: "resolved")
            ],
            frames: []
        )
        await app.refreshActiveReports(transport: transport, now: t + 120)
        pin = try XCTUnwrap(app.issueReportPins.first { $0.id == frame.msgId },
                            "a status string must never hide a report on its own")
        XCTAssertEqual(app.pendingResolutionHints.map(\.id), [frame.msgId], "it is listed as pending instead")
        XCTAssertEqual(app.pendingResolutionHints.first?.status, .resolved)
        XCTAssertNil(defaults.array(forKey: "linkup.org.resolvedReportIds.v1"),
                     "the old latch key is gone: nothing about resolution is persisted")
        // The hint is a fetch trigger: the cursor is dropped so the next round re-reads frames[].
        XCTAssertEqual(defaults.integer(forKey: "linkup.org.reportsSince.v1"), 0)
        XCTAssertEqual(transport.activeSinceCalls.last, t + 60, "the previous round advanced the cursor")

        // (3) F1 (b): the *signed* RESOLVE frame arrives through frames[] — that is what ends the report.
        let resolveFrame = try makeSignedResolveFrame(reportId: frame.msgId, createdAt: t + 130, keyStore: app.keyStore)
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t + 180,
            reports: [
                ActiveReportDTO(reportId: frame.msgId.hexString, category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 3, no: 1, status: "resolved")
            ],
            frames: [resolveFrame]
        )
        await app.refreshActiveReports(transport: transport, now: t + 180)
        XCTAssertNil(app.issueReportPins.first { $0.id == frame.msgId }, "the verified RESOLVE frame ends the report")
        XCTAssertEqual(app.issueReportStoreState(for: frame.msgId, now: t + 180)?.status, .resolved,
                       "state comes from the frame (evaluated on the round's clock, not the wall clock)")
        XCTAssertTrue(app.pendingResolutionHints.isEmpty, "the hint clears once the frame verifies")
        XCTAssertEqual(defaults.integer(forKey: "linkup.org.reportsSince.v1"), Int(t + 180),
                       "and the cursor advances again on the server clock")
    }

    @MainActor
    func testStatusOnlyResolveNeverHidesAndAForgedResolveChangesNothing() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let now = Date(timeIntervalSince1970: 1_797_100_000)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let t = UInt32(now.timeIntervalSince1970)

        // F1 (c): a forged RESOLVE (bad signature) inside frames[] must change nothing at all.
        let forged = try makeSignedResolveFrame(
            reportId: frame.msgId, createdAt: t + 10, keyStore: app.keyStore, tamperSignature: true
        )
        let forgedRaw = try XCTUnwrap(Data(hexString: forged))
        XCTAssertEqual(app.handleIncomingRawFrame(forgedRaw, now: t + 10), .drop(.badSignature))
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t + 20,
            reports: [
                ActiveReportDTO(reportId: frame.msgId.hexString, category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 0, no: 0, status: "active")
            ],
            frames: [forged]
        )
        await app.refreshActiveReports(transport: transport, now: t + 20)
        XCTAssertNotNil(app.issueReportPins.first { $0.id == frame.msgId }, "a forged RESOLVE hides nothing")
        XCTAssertEqual(app.issueReportStoreState(for: frame.msgId, now: t + 20)?.status, .active,
                       "and applies nothing (evaluated on the round's clock, not the wall clock)")
        XCTAssertTrue(app.pendingResolutionHints.isEmpty)

        // A row the desk is still working on, plus an unknown lifecycle value: dropped, never guessed (review N4).
        transport.activeResponse = ActiveReportsResponse(
            serverTime: t + 40,
            reports: [
                ActiveReportDTO(reportId: "aa11bb22cc33dd46", category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 0, no: 0, status: "dismissed"),
                ActiveReportDTO(reportId: "aa11bb22cc33dd47", category: 1, lat: "43.965850", lon: "28.643050",
                                createdAt: t, expiresAt: t + 1_800, yes: 0, no: 0, status: ""),
                ActiveReportDTO(reportId: "aa11bb22cc33dd48", category: 1, lat: "0.000000", lon: "0.000000",
                                createdAt: t, expiresAt: t + 1_800, yes: 0, no: 0, status: "resolved"),
            ],
            frames: []
        )
        await app.refreshActiveReports(transport: transport, now: t + 40)
        XCTAssertTrue(app.pendingResolutionHints.isEmpty, "unknown workflow values and out-of-bbox rows are dropped")
        XCTAssertNil(app.serverExactCounts(for: try XCTUnwrap(Data(hexString: "aa11bb22cc33dd46"))))
    }

    @MainActor
    func testFetchedFramesTakeTheSamePathAsBle() async throws {
        let otherKey = Curve25519.Signing.PrivateKey()
        let fire = try XCTUnwrap(IssueReportCategory.category(code: 4))
        let t: UInt32 = 1_797_100_000
        let frame = try IssueReportCodec.makeReportFrame(
            category: fire, latE6: 43_965_800, lonE6: 28_643_000, createdAt: t, key: otherKey
        )
        let hex = try frame.encode().hexString

        let transport = StubOrganizerTransport()
        transport.activeResponse = ActiveReportsResponse(serverTime: t, reports: [], frames: [hex])
        let app = makeApp(transport: transport)
        await app.refreshActiveReports(transport: transport, now: t)

        XCTAssertNotNil(app.issueReportPins.first { $0.id == frame.msgId }, "verified and applied")
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId },
                      "and relayed onward, exactly like a radio frame")
    }

    // MARK: - 9. §5.3 announcements: verify, banner, LOG, ?since dedup

    @MainActor
    func testAnnouncementIsVerifiedRejectedAndDedupedBySince() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let t: UInt32 = 1_797_100_000
        let raw = try makeSignedAlertBytes(text: "Gate 3 closed", createdAt: t, keyStore: app.keyStore)
        let item = DeviceAnnouncementDTO(frameHex: raw.hexString, msgId: "0123456789abcdef", kind: "alert", keyId: 1)

        XCTAssertTrue(app.ingestOrganizerAnnouncement(item, now: t), "verified against org_keys.json")
        XCTAssertEqual(app.organizerAlerts.count, 1, "and shows in Messages")
        XCTAssertFalse(app.ingestOrganizerAnnouncement(item, now: t), "same id: deduped")
        XCTAssertEqual(app.organizerAlerts.count, 1)

        // A tampered signature is dropped by the BLE verify step: never in Messages, and the radio's own LOG record.
        let badRaw = try makeSignedAlertBytes(
            text: "Gate 4 closed", createdAt: t, keyStore: app.keyStore, tamperSignature: true
        )
        let bad = DeviceAnnouncementDTO(frameHex: badRaw.hexString, msgId: "fedcba9876543210")
        XCTAssertFalse(app.ingestOrganizerAnnouncement(bad, now: t))
        XCTAssertEqual(app.organizerAlerts.count, 1, "unverifiable frames never reach Messages")
        XCTAssertEqual(app.handleIncomingRawFrame(badRaw, now: t), .drop(.badSignature))

        // A frame_hex that is not a frame at all: ignored and logged as organizer_announcement_rejected.
        let broken = DeviceAnnouncementDTO(frameHex: "zz", msgId: "broken")
        XCTAssertFalse(app.ingestOrganizerAnnouncement(broken, now: t))
        XCTAssertTrue(logContains(app, reason: "organizer_announcement_rejected", needle: "broken"))

        // `?since=` follows the **server's** clock (review N2): the device clock is deliberately 3 h ahead here, and
        // the next poll must still resume from the server's own `server_time` — using `now` would skip every
        // announcement published in between, permanently.
        transport.announcementResponse = DeviceAnnouncementsResponse(
            serverTime: t + 30, announcements: [item]
        )
        await app.refreshOrganizerAnnouncements(transport: transport, now: t + 10_800)
        XCTAssertEqual(transport.announcementSinceCalls, [0], "the first poll asks for everything")
        await app.refreshOrganizerAnnouncements(transport: transport, now: t + 21_600)
        XCTAssertEqual(transport.announcementSinceCalls, [0, t + 30],
                       "the cursor is the server's clock, never the skewed device clock")
        XCTAssertEqual(app.organizerAlerts.count, 1, "re-fetching the same announcement changed nothing")
        XCTAssertNotNil(defaults.data(forKey: "linkup.org.announcementCursor.v1"), "cursor persisted")

    }

    /// Review F1 (blocking) regression: a frame fetched over HTTPS has its TTL and its `created_at` judged on the
    /// **server's** clock. A phone 3 h ahead used to drop a live announcement as `.expired`, a phone 3 h behind as
    /// `.clockSkew` — and because the `since` cursor then advanced past it, the announcement was lost for good.
    /// Both directions must deliver now, and the two drop reasons are still what the skewed clock produces (control).
    @MainActor
    func testAnnouncementValidityIsJudgedOnTheServerClockInBothSkewDirections() async throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let t: UInt32 = 1_797_100_000

        // (a) device 3 h AHEAD of the server: by its own clock this 1 h alert expired 2 h ago.
        let control = try makeSignedAlertBytes(text: "Control, ahead", createdAt: t, keyStore: app.keyStore)
        XCTAssertEqual(app.handleIncomingRawFrame(try XCTUnwrap(Data(hexString: control)), now: t + 10_800),
                       .drop(.expired), "the skewed device clock does drop it — that was the bug")

        let ahead = try makeSignedAlertBytes(text: "Gate 3 closed", createdAt: t, keyStore: app.keyStore)
        transport.announcementResponse = DeviceAnnouncementsResponse(
            serverTime: t + 60,
            announcements: [DeviceAnnouncementDTO(frameHex: ahead.hexString, msgId: "skew-ahead", kind: "alert",
                                                  keyId: 1)]
        )
        await app.refreshOrganizerAnnouncements(transport: transport, now: t + 10_800)
        XCTAssertEqual(app.organizerAlerts.map(\.text), ["Gate 3 closed"],
                       "judged on server_time: still live, delivered to Messages")

        // (b) device 3 h BEHIND: the same announcement looks like it arrived from the future.
        let controlBehind = try makeSignedAlertBytes(text: "Control, behind", createdAt: t + 1, keyStore: app.keyStore)
        XCTAssertEqual(app.handleIncomingRawFrame(try XCTUnwrap(Data(hexString: controlBehind)), now: t - 10_800),
                       .drop(.clockSkew), "the other skew direction produces the other clock drop")

        let behind = try makeSignedAlertBytes(text: "Water point open", createdAt: t + 1, keyStore: app.keyStore)
        transport.announcementResponse = DeviceAnnouncementsResponse(
            serverTime: t + 60,
            announcements: [DeviceAnnouncementDTO(frameHex: behind.hexString, msgId: "skew-behind", kind: "alert",
                                                  keyId: 1)]
        )
        await app.refreshOrganizerAnnouncements(transport: transport, now: t - 10_800)
        XCTAssertEqual(app.organizerAlerts.count, 2, "both announcements delivered on the server's clock")
        XCTAssertTrue(app.organizerAlerts.contains { $0.text == "Water point open" })
    }

    @MainActor
    func testPriorityTwoAnnouncementRaisesTheBanner() throws {
        let transport = StubOrganizerTransport()
        let app = makeApp(transport: transport)
        let t: UInt32 = 1_797_100_000
        let normalRaw = try makeSignedAlertBytes(text: "Bar closes at 1", createdAt: t, keyStore: app.keyStore)
        XCTAssertTrue(app.ingestOrganizerAnnouncement(
            DeviceAnnouncementDTO(frameHex: normalRaw.hexString, msgId: "n1"), now: t
        ))
        XCTAssertNil(app.priorityAnnouncementBanner, "priority 0/1: no banner")

        let urgentRaw = try makeSignedAlertBytes(text: "Evacuate now", createdAt: t + 1, keyStore: app.keyStore)
        XCTAssertTrue(app.ingestOrganizerAnnouncement(
            DeviceAnnouncementDTO(frameHex: urgentRaw.hexString, msgId: "p2", priority: 2), now: t + 1
        ))
        XCTAssertEqual(app.priorityAnnouncementBanner?.text, "Evacuate now")
        XCTAssertEqual(app.organizerAlerts.count, 2, "and it is in Messages too")

        app.dismissPriorityAnnouncementBanner()
        XCTAssertNil(app.priorityAnnouncementBanner)
        XCTAssertEqual(app.organizerAlerts.count, 2, "dismissing the banner keeps the announcement")

        // An out-of-range priority is ignored: still a verified announcement, but no banner.
        let junkRaw = try makeSignedAlertBytes(text: "Priority 7", createdAt: t + 2, keyStore: app.keyStore)
        XCTAssertTrue(app.ingestOrganizerAnnouncement(
            DeviceAnnouncementDTO(frameHex: junkRaw.hexString, msgId: "p7", priority: 7), now: t + 2
        ))
        XCTAssertNil(app.priorityAnnouncementBanner, "priority 7 is not 2")
        XCTAssertEqual(app.organizerAlerts.count, 3, "it is still in Messages")

        // Review N4: the clamp is 0...2, so the negative control has to cover the whole rejected range, not just 7.
        for (offset, code) in [UInt32(3), UInt32(255)].enumerated() {
            let at = t + 3 + UInt32(offset)
            let raw = try makeSignedAlertBytes(text: "Priority \(code)", createdAt: at, keyStore: app.keyStore)
            XCTAssertTrue(app.ingestOrganizerAnnouncement(
                DeviceAnnouncementDTO(frameHex: raw.hexString, msgId: "p\(code)", priority: Int(code)),
                now: at
            ))
            XCTAssertNil(app.priorityAnnouncementBanner, "priority \(code) is not 2: no banner")
        }
        XCTAssertEqual(app.organizerAlerts.count, 5, "and both are still verified announcements in Messages")
    }

    func testAnnouncementCursorOnlyMovesForwardAndStaysBounded() {
        var cursor = OrganizerAnnouncementCursor()
        XCTAssertEqual(cursor.requestSince, 0)
        cursor.advanceSince(100)
        XCTAssertEqual(cursor.requestSince, 100)
        cursor.advanceSince(50)
        XCTAssertEqual(cursor.requestSince, 100, "a clock that went backwards must not skip announcements")
        XCTAssertTrue(cursor.markSeen(id: "a"))
        XCTAssertFalse(cursor.markSeen(id: "a"), "dedup hit")
        for index in 0..<(OrganizerAnnouncementCursor.maxSeenIds + 10) {
            cursor.markSeen(id: "id-\(index)")
        }
        XCTAssertEqual(cursor.seenIds.count, OrganizerAnnouncementCursor.maxSeenIds, "bounded")
        let round = OrganizerAnnouncementCursor.decode(cursor.encoded())
        XCTAssertEqual(round, cursor, "persisted verbatim")
    }

    // MARK: - Log helper

    /// Reads the LOG-v1 JSONL the app is writing, with a short bounded wait (the logger writes on its own queue).
    private func logContains(_ app: AppState, reason: String, needle: String, timeout: TimeInterval = 2) -> Bool {
        let url = app.eventLogger.fileURL
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               text.split(separator: "\n").contains(where: { $0.contains(reason) && $0.contains(needle) }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
}
