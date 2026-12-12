import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

// ORG-IOS (task f0ff4363, ruling 4bbac11d): the `/device/v1` transport — the LOW-6 §6 frame mirror and the
// announcements read — driven against a stub service, with no network and no wall-clock sleeping.
//
// HONESTY NOTE: this file was written on a Linux host with no Swift toolchain and no Xcode, so it has NOT been run.
// The only thing that ran was a brace/structure check and the greps quoted in the task report. A Mac must run:
//
//   xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15' \
//     -skip-testing:LinkUpUITests -only-testing:LinkUpTests/OrganizerDeviceTests
//
// Everything asserted here is a contract point, not an implementation detail: exact JSON key names, the exact
// signed frame bytes, one queue entry per `msg_id`, the backoff ladder, "server counts are exact / server resolved
// renders resolved", and Ed25519 accept/reject with `since` dedup.

/// A stub of the whole device transport. It records what the app did and answers what the test needs — the app is
/// driven through its real state machine (`AppState`), never through a re-implementation.
private final class StubOrganizerDeviceAPI: OrganizerDeviceAPI {
    enum Mode {
        case accept
        case offline
        case unauthorized
        case reject(String)
    }

    var mode: Mode = .accept
    /// What `GET /device/v1/reports/active` returns; `nil` = the call fails.
    var activeResponse: ActiveReportsResponse?
    /// What `GET /device/v1/announcements` returns.
    var announcements: [DeviceAnnouncementDTO] = []
    var tokenToMint = "device-token-1"

    private(set) var enrollCalls: [(installPublicKey: Data, proof: Data)] = []
    private(set) var postedFrames: [Data] = []
    private(set) var activeSinceCalls: [UInt32] = []
    private(set) var announcementSinceCalls: [UInt32] = []

    func enroll(installPublicKey: Data, proof: Data) async throws -> String {
        enrollCalls.append((installPublicKey, proof))
        if case .offline = mode { throw OrganizerDeviceAPIError.offline }
        return tokenToMint
    }

    func fetchAnnouncements(since: UInt32, deviceToken: String) async throws -> [DeviceAnnouncementDTO] {
        announcementSinceCalls.append(since)
        try failIfNeeded()
        return announcements
    }

    func postFrame(_ frame: Data) async throws -> PostFrameResponse {
        if case let .reject(reason) = mode { return PostFrameResponse(accepted: false, reason: reason) }
        try failIfNeeded()
        postedFrames.append(frame)
        // 204/duplicate: `accepted` with no `msg_id`, which is success for the outbox.
        return PostFrameResponse(accepted: true)
    }

    func fetchActive(since: UInt32) async throws -> ActiveReportsResponse {
        activeSinceCalls.append(since)
        try failIfNeeded()
        guard let activeResponse else { throw OrganizerDeviceAPIError.badResponse }
        return activeResponse
    }

    private func failIfNeeded() throws {
        switch mode {
        case .offline: throw OrganizerDeviceAPIError.offline
        case .unauthorized: throw OrganizerDeviceAPIError.unauthorized
        case .accept, .reject(_): return
        }
    }
}

@MainActor
final class OrganizerDeviceTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var installKeys: InMemoryAnonymousReportKeyStore!

    private let installSeed = Data(repeating: 0x21, count: 32)
    private let festivalSpot = CLLocationCoordinate2D(latitude: 43.9658, longitude: 28.6430)

    override func setUp() {
        super.setUp()
        suiteName = "linkup.tests.orgdevice.\(UUID().uuidString)"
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

    // MARK: - Helpers

    private func makeApp(
        api: StubOrganizerDeviceAPI?,
        outboxURL: URL? = nil
    ) -> AppState {
        let app = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            consumedTokensStorageURL: nil,
            anonymousReportKeyStore: installKeys,
            organizerDeviceAPI: api,
            deviceOutboxFileURL: outboxURL
        )
        // The immediate "sent one, try now" tick is foreground-only. Switching it off here makes every test
        // deterministic: each round is driven by an explicit call below, never by a background Task.
        app.setAppActive(false)
        // Demo Organizer Test Key #1, as in AnnouncementsTests (the test bundle may omit org_keys.json).
        if app.keyStore.key(for: 1) == nil,
           let pk = Data(hexString: OrganizerAnnouncementSigner.demoTestKey1PublicKeyHex) {
            try? app.keyStore.addKey(keyId: 1, publicKey: pk, label: "Demo Organizer Test Key 1")
        }
        return app
    }

    private func fix(_ coordinate: CLLocationCoordinate2D, at date: Date) -> CLLocation {
        CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: -1, timestamp: date)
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

    // MARK: - 1. Transport DTOs: the exact §6 key names

    func testPostFrameRequestCarriesTheFrameHexAndNothingElse() throws {
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(PostFrameRequest(frame: "0a0b0c")))
                as? [String: Any]
        )
        XCTAssertEqual(json.keys.sorted(), ["frame"], "§6: POST /device/v1/frames {\"frame\":\"<hex>\"}")
        XCTAssertEqual(json["frame"] as? String, "0a0b0c")

        let response = try JSONDecoder().decode(
            PostFrameResponse.self,
            from: Data(#"{"accepted":true,"msg_id":"3e9a9b18c4d9adfd"}"#.utf8)
        )
        XCTAssertTrue(response.accepted)
        XCTAssertEqual(response.msgId, "3e9a9b18c4d9adfd")
    }

    func testActiveReportsResponseDecodesTheFrozenSection6Shape() throws {
        let json = """
        {"server_time":1797110700,
         "reports":[{"report_id":"3e9a9b18c4d9adfd","category":1,"lat":"43.965850","lon":"28.643010",
                     "created_at":1797110000,"expires_at":1797111800,"yes":4,"no":1,"status":"escalated"}],
         "frames":["0b0b"]}
        """
        let decoded = try JSONDecoder().decode(ActiveReportsResponse.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.serverTime, 1_797_110_700)
        let report = try XCTUnwrap(decoded.reports.first)
        XCTAssertEqual(report.reportId, "3e9a9b18c4d9adfd")
        XCTAssertEqual(report.category, 1)
        XCTAssertEqual(report.lat, "43.965850", "6 dp string, never a float")
        XCTAssertEqual(report.lon, "28.643010")
        XCTAssertEqual(report.createdAt, 1_797_110_000)
        XCTAssertEqual(report.expiresAt, 1_797_111_800)
        XCTAssertEqual(report.yes, 4)
        XCTAssertEqual(report.no, 1)
        XCTAssertEqual(report.status, "escalated")
        XCTAssertEqual(decoded.frames, ["0b0b"])

        // …and the app writes the same names back (the DTOs are the contract, not a private format).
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

    func testAnnouncementDTOMapsBase64FramesAndReadsPriorityTolerantly() throws {
        let item = try JSONDecoder().decode(
            DeviceAnnouncementDTO.self,
            from: Data(#"{"id":"ann-1","expires_ts":1797111800,"frame_b64":"AQID"}"#.utf8)
        )
        XCTAssertEqual(item.id, "ann-1")
        XCTAssertEqual(item.expiresTs, 1_797_111_800)
        XCTAssertEqual(item.frameData, Data([1, 2, 3]))
        XCTAssertFalse(item.isPriorityBanner, "absent priority is 0: no banner")

        let priority = DeviceAnnouncementDTO(id: "ann-2", expiresTs: 1, frameB64: "AQID", priority: 2)
        XCTAssertTrue(priority.isPriorityBanner)
        XCTAssertFalse(DeviceAnnouncementDTO(id: "ann-3", expiresTs: 1, frameB64: "AQID", priority: 1).isPriorityBanner)

        let oversized = DeviceAnnouncementDTO(
            id: "ann-4", expiresTs: 1,
            frameB64: Data(repeating: 0, count: LinkUpBLEManager.maxFrameBytes + 1).base64EncodedString()
        )
        XCTAssertNil(oversized.frameData, "no real broadcast could be this big")
        XCTAssertNil(DeviceAnnouncementDTO(id: "ann-5", expiresTs: 1, frameB64: "!!!!").frameData)
    }

    // MARK: - 2. The mirror: one queue entry per msg_id, exact bytes, idempotent resend

    @MainActor
    func testReportIsMirroredOnceWithTheExactSignedFrameAndAnIdempotentResendClearsIt() async throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let raw = try frame.encode()

        XCTAssertTrue(app.issueReportSyncAllowed)
        XCTAssertEqual(app.deviceOutboxCount, 1)
        let entry = try XCTUnwrap(app.deviceOutboxEntries.first)
        XCTAssertEqual(entry.id, frame.msgId.hexString, "the idempotency key is the LOW-6 msg_id")
        XCTAssertEqual(entry.frameHex, raw.hexString, "the exact signed frame — not a re-encoded report")
        XCTAssertEqual(entry.kind, .report)
        XCTAssertEqual(entry.createdAt, frame.createdAt)
        XCTAssertEqual(entry.expiresAt, UInt32(clamping: frame.expiresAt))

        let t = UInt32(now.timeIntervalSince1970)
        await app.flushDeviceOutbox(api: api, now: t)
        XCTAssertEqual(api.postedFrames.first, raw, "posted as-is")
        XCTAssertEqual(app.deviceOutboxCount, 0, "accepted (a 204 duplicate is success too)")

        // Draining again posts nothing: the same msg_id is never sent twice by this phone.
        await app.flushDeviceOutbox(api: api, now: t + 1)
        XCTAssertEqual(api.postedFrames.count, 1)
    }

    @MainActor
    func testOnlyThisPhonesVoteIsMirrored() async throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        let t = UInt32(now.timeIntervalSince1970)

        // Another phone's REPORT over BLE, then this phone votes on it.
        let otherKey = Curve25519.Signing.PrivateKey()
        let fire = try XCTUnwrap(IssueReportCategory.category(code: 4))
        let report = try IssueReportCodec.makeReportFrame(
            category: fire, latE6: 43_965_800, lonE6: 28_643_000, createdAt: t, key: otherKey
        )
        XCTAssertNotNil(app.handleIncomingRawFrame(try report.encode(), now: t).deliveredFrame)
        XCTAssertTrue(app.voteOnIssueReport(id: report.msgId, yes: true, now: now))

        XCTAssertEqual(app.deviceOutboxEntries.map(\.kind), [.vote], "only the phone's own VOTE is queued")
        let queued = try XCTUnwrap(app.deviceOutboxEntries.first)
        let decoded = try XCTUnwrap(Data(hexString: queued.frameHex))
        guard case let .success(event) = IssueReportCodec.decode(rawFrame: decoded, keyStore: app.keyStore) else {
            return XCTFail("the queued entry is not a decodable LOW-6 frame")
        }
        guard case let .vote(yes, reportId) = event.body else {
            return XCTFail("the queued entry is not a VOTE")
        }
        XCTAssertTrue(yes)
        XCTAssertEqual(reportId, report.msgId)
        XCTAssertEqual(queued.id, event.msgId.hexString, "idempotency key = the frame's own msg_id")
    }

    @MainActor
    func testConsentOffKeepsEverythingOfflineAndBleUnchanged() throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        app.shareIssueReportsOnline = false
        XCTAssertFalse(app.issueReportSyncAllowed)

        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()

        XCTAssertEqual(app.deviceOutboxCount, 0, "no consent: nothing is queued for the server")
        XCTAssertTrue(app.deviceOutboxEntries.isEmpty)
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId },
                      "LOW-6 over BLE is exactly as before")
    }

    @MainActor
    func testWithoutAHostTheTransportIsInert() throws {
        let app = makeApp(api: nil)
        XCTAssertFalse(app.organizerDeviceSyncAvailable, "no host, no switch in Settings")
        XCTAssertFalse(app.issueReportSyncAllowed)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        _ = try app.sendIssueReport(category: medical, now: now).get()
        XCTAssertEqual(app.deviceOutboxCount, 0)
    }

    // MARK: - 3. Offline queue + backoff

    @MainActor
    func testOfflineKeepsTheEntryAndFollowsTheBackoffLadder() async throws {
        let api = StubOrganizerDeviceAPI()
        api.mode = .offline
        let app = makeApp(api: api)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let t = UInt32(now.timeIntervalSince1970)

        await app.flushDeviceOutbox(api: api, now: t)
        XCTAssertEqual(app.deviceOutboxCount, 1, "offline keeps everything queued")
        var entry = try XCTUnwrap(app.deviceOutboxEntries.first)
        XCTAssertEqual(entry.attempts, 1)
        XCTAssertEqual(entry.nextAttemptAt, t + 5, "first rung of [5, 15, 60, 300, 900]")
        XCTAssertEqual(entry.lastError, "offline")
        XCTAssertTrue(api.postedFrames.isEmpty)

        await app.flushDeviceOutbox(api: api, now: t + 4)
        XCTAssertEqual(app.deviceOutboxEntries.first?.attempts, 1, "4 s later: still in backoff, not retried")

        await app.flushDeviceOutbox(api: api, now: t + 5)
        entry = try XCTUnwrap(app.deviceOutboxEntries.first)
        XCTAssertEqual(entry.attempts, 2)
        XCTAssertEqual(entry.nextAttemptAt, t + 5 + 15, "second rung")

        api.mode = .accept
        await app.flushDeviceOutbox(api: api, now: t + 20)
        XCTAssertEqual(app.deviceOutboxCount, 0, "the network came back: the entry is gone")
        let raw = try frame.encode()
        XCTAssertEqual(api.postedFrames.first, raw)
    }

    @MainActor
    func testServerRejectionIsKeptUntilBackoffAndUnauthorizedReEnrollsNextRound() async throws {
        let api = StubOrganizerDeviceAPI()
        api.mode = .reject("expired")
        let app = makeApp(api: api)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        _ = try app.sendIssueReport(category: medical, now: now).get()
        let t = UInt32(now.timeIntervalSince1970)

        await app.flushDeviceOutbox(api: api, now: t)
        XCTAssertEqual(app.deviceOutboxEntries.first?.lastError, "expired")
        XCTAssertEqual(app.deviceOutboxCount, 1)

        // A dead token: the entry stays, the token is dropped so the next round enrolls again.
        api.mode = .unauthorized
        await app.flushDeviceOutbox(api: api, now: t + 900)
        XCTAssertEqual(app.deviceOutboxCount, 1)
        XCTAssertEqual(app.deviceOutboxEntries.first?.lastError, "unauthorized")

        api.mode = .accept
        api.activeResponse = ActiveReportsResponse(serverTime: t + 1_000, reports: [], frames: [])
        await app.runOrganizerSyncRound(now: Date(timeIntervalSince1970: TimeInterval(t + 1_000)))
        XCTAssertEqual(api.enrollCalls.count, 1, "a rejected token means exactly one new enroll")
        XCTAssertEqual(app.deviceOutboxCount, 0, "then the queued frame goes through")
    }

    @MainActor
    func testFirstRoundEnrollsOnceWithAProofOverThePinnedPreimage() async throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let token = await app.ensureDeviceToken(api: api)
        XCTAssertEqual(token, api.tokenToMint)

        let call = try XCTUnwrap(api.enrollCalls.first)
        let installPublicKey = installKeys.loadOrCreate().publicKey.rawRepresentation
        XCTAssertEqual(call.installPublicKey, installPublicKey, "CONTRACT v0 install_pubkey")
        let message = OrganizerDeviceClient.enrollProofMessage(installPublicKey: installPublicKey)
        XCTAssertTrue(message.starts(with: Data(OrganizerDeviceClient.enrollProofPrefix.utf8)))
        XCTAssertEqual(message.count, OrganizerDeviceClient.enrollProofPrefix.utf8.count + 32)
        let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: call.installPublicKey)
        XCTAssertTrue(verifier.isValidSignature(call.proof, for: message), "Ed25519 over the pinned preimage")
        XCTAssertEqual(defaults.string(forKey: "linkup.org.deviceToken.v1"), api.tokenToMint, "persisted")

        // The stored token is reused: one enroll per install, not one per round.
        _ = await app.ensureDeviceToken(api: api)
        XCTAssertEqual(api.enrollCalls.count, 1)
    }

    // MARK: - 4. Server counts and status

    @MainActor
    func testServerCountsAreExactAndAServerResolvedReportRendersResolved() async throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let now = Date(timeIntervalSince1970: 1_797_110_700)
        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        let t = UInt32(now.timeIntervalSince1970)

        // Offline: exactly the LOW-6 "~" approximation, unchanged.
        let offline = try XCTUnwrap(app.issueReportPins.first { $0.id == frame.msgId })
        XCTAssertTrue(offline.countsAreApproximate)
        XCTAssertEqual(offline.confirmationsText, "~0/3")

        api.activeResponse = ActiveReportsResponse(
            serverTime: t + 60,
            reports: [
                ActiveReportDTO(
                    reportId: frame.msgId.hexString, category: 1, lat: "43.965800", lon: "28.643000",
                    createdAt: t, expiresAt: t + 1_800, yes: 2, no: 0, status: "active"
                )
            ],
            frames: []
        )
        await app.refreshActiveReports(api: api, now: t + 60)
        let exact = try XCTUnwrap(app.issueReportPins.first { $0.id == frame.msgId })
        XCTAssertFalse(exact.countsAreApproximate, "the server counts every vote, so no \"~\"")
        XCTAssertEqual(exact.confirmationsText, "2/3")
        XCTAssertFalse(exact.isConfirmed)

        // The server flips it to resolved (the signed RESOLVE frame has not arrived yet over BLE).
        api.activeResponse = ActiveReportsResponse(
            serverTime: t + 120,
            reports: [
                ActiveReportDTO(
                    reportId: frame.msgId.hexString, category: 1, lat: "43.965800", lon: "28.643000",
                    createdAt: t, expiresAt: t + 1_800, yes: 3, no: 0, status: "resolved"
                )
            ],
            frames: []
        )
        await app.refreshActiveReports(api: api, now: t + 120)
        XCTAssertTrue(app.serverResolvedReportIds.contains(frame.msgId))
        XCTAssertNil(app.issueReportPins.first { $0.id == frame.msgId }, "resolved renders as resolved")
        XCTAssertEqual(
            (defaults.array(forKey: "linkup.org.serverResolvedReportIds.v1") as? [String]) ?? [],
            [frame.msgId.hexString],
            "and survives a relaunch, before the signed RESOLVE arrives"
        )

        // The `since` cursor follows the server clock forward.
        XCTAssertEqual(api.activeSinceCalls, [0, t + 60])
    }

    @MainActor
    func testFetchedFramesGoThroughTheSamePathAsBleFrames() async throws {
        let otherKey = Curve25519.Signing.PrivateKey()
        let fire = try XCTUnwrap(IssueReportCategory.category(code: 4))
        let t: UInt32 = 1_797_110_700
        let frame = try IssueReportCodec.makeReportFrame(
            category: fire, latE6: 43_965_800, lonE6: 28_643_000, createdAt: t, key: otherKey
        )
        let hex = try frame.encode().hexString

        let api = StubOrganizerDeviceAPI()
        api.activeResponse = ActiveReportsResponse(serverTime: t, reports: [], frames: [hex])
        let app = makeApp(api: api)
        await app.refreshActiveReports(api: api, now: t)

        XCTAssertNotNil(app.issueReportPins.first { $0.id == frame.msgId }, "verified and applied")
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId },
                      "and relayed onward, exactly like a radio frame")
    }

    // MARK: - 5. Announcements: accept, reject, banner, since dedup

    @MainActor
    func testFetchedAnnouncementIsVerifiedTwiceSafeAndDedupedBySince() async throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let t: UInt32 = 1_797_110_700
        let raw = try makeSignedAlertBytes(text: "Gate 3 closed", createdAt: t, keyStore: app.keyStore)
        let item = DeviceAnnouncementDTO(id: "ann-1", expiresTs: t + 3_600, frameB64: raw.base64EncodedString())

        XCTAssertTrue(app.ingestOrganizerAnnouncement(item, now: t), "verified against org_keys.json")
        XCTAssertEqual(app.organizerAlerts.count, 1, "and shows in Messages")
        XCTAssertFalse(app.ingestOrganizerAnnouncement(item, now: t), "same id: deduped")
        XCTAssertEqual(app.organizerAlerts.count, 1)

        // A tampered signature: dropped by the BLE verify step, so it never reaches the feed.
        let badRaw = try makeSignedAlertBytes(
            text: "Gate 4 closed", createdAt: t, keyStore: app.keyStore, tamperSignature: true
        )
        let bad = DeviceAnnouncementDTO(id: "ann-2", expiresTs: t + 3_600, frameB64: badRaw.base64EncodedString())
        XCTAssertFalse(app.ingestOrganizerAnnouncement(bad, now: t))
        XCTAssertEqual(app.organizerAlerts.count, 1, "unverifiable frames never reach Messages")

        // The same frame taken straight through the frame path drops with the radio's own reason (LOG-v1 records it).
        let badFrame = try LinkUpFrame.decode(badRaw)
        XCTAssertEqual(app.handleIncomingRawFrame(badRaw, now: t), .drop(.badSignature))
        XCTAssertTrue(logContains(app, reason: "bad_signature", msgIdHex16: EventLogger.hex16(badFrame.msgId)),
                      "the reject is logged, like a radio frame's")

        // `since` = when the poll started; the id set makes the overlap a no-op.
        api.announcements = [item]
        await app.refreshOrganizerAnnouncements(api: api, deviceToken: "tok", now: t + 30)
        XCTAssertEqual(api.announcementSinceCalls, [0], "the first poll asks for everything")
        await app.refreshOrganizerAnnouncements(api: api, deviceToken: "tok", now: t + 90)
        XCTAssertEqual(api.announcementSinceCalls, [0, t + 30], "then it resumes from the previous poll's start")
        XCTAssertEqual(app.organizerAlerts.count, 1, "re-fetching ann-1 changed nothing")
    }

    @MainActor
    func testPriorityTwoAnnouncementRaisesTheBannerAndCanBeDismissed() throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let t: UInt32 = 1_797_110_700
        let raw = try makeSignedAlertBytes(text: "Everyone leave by the north exit", createdAt: t, keyStore: app.keyStore)

        let normal = DeviceAnnouncementDTO(id: "ann-normal", expiresTs: t + 3_600, frameB64: raw.base64EncodedString())
        XCTAssertTrue(app.ingestOrganizerAnnouncement(normal, now: t))
        XCTAssertNil(app.priorityAnnouncementBanner, "priority 0/1: no banner")

        let otherRaw = try makeSignedAlertBytes(text: "Evacuate now", createdAt: t + 1, keyStore: app.keyStore)
        let priority = DeviceAnnouncementDTO(
            id: "ann-p2", expiresTs: t + 3_600, frameB64: otherRaw.base64EncodedString(), priority: 2
        )
        XCTAssertTrue(app.ingestOrganizerAnnouncement(priority, now: t + 1))
        XCTAssertEqual(app.priorityAnnouncementBanner?.text, "Evacuate now")
        XCTAssertEqual(app.organizerAlerts.count, 2, "it is also in Messages")

        app.dismissPriorityAnnouncementBanner()
        XCTAssertNil(app.priorityAnnouncementBanner)
        XCTAssertEqual(app.organizerAlerts.count, 2, "dismissing the banner keeps the announcement")
    }

    // MARK: - 6. A late announcement is not an error

    func testExpiredAnnouncementIsSkippedWithoutAnAlert() throws {
        let api = StubOrganizerDeviceAPI()
        let app = makeApp(api: api)
        let t: UInt32 = 1_797_110_700
        let raw = try makeSignedAlertBytes(text: "Yesterday", createdAt: t - 7_200, keyStore: app.keyStore)
        let item = DeviceAnnouncementDTO(id: "ann-old", expiresTs: t - 3_600, frameB64: raw.base64EncodedString())
        XCTAssertFalse(app.ingestOrganizerAnnouncement(item, now: t))
        XCTAssertTrue(app.organizerAlerts.isEmpty)
    }

    // MARK: - Log helper

    /// Reads the LOG-v1 JSONL the app is writing, with a short bounded wait (the logger writes on its own queue).
    private func logContains(
        _ app: AppState,
        reason: String,
        msgIdHex16: String,
        timeout: TimeInterval = 2
    ) -> Bool {
        let url = app.eventLogger.fileURL
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               text.split(separator: "\n").contains(where: { $0.contains(reason) && $0.contains(msgIdHex16) }) {
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }
}
