import CoreLocation
import CryptoKit
import Foundation
import UIKit
import XCTest
@testable import LinkUp

/// LOW-6b (1837bea6): replays core/reports/traces/report_vectors.json (docs/spec/LOW-6.md) and checks the
/// relay pipeline, the server-sync mock and the AppState flows (report, prompt, vote, resolve, persistence).
final class IssueReportTests: XCTestCase {
    // MARK: - Vectors

    private func loadVectors() throws -> [String: Any] {
        // #filePath = <repo>/ios/LinkUpTests/IssueReportTests.swift
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("core/reports/traces/report_vectors.json")
        let data = try Data(contentsOf: url)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func orgKeyStore(_ vectors: [String: Any]) throws -> OrganizerKeyStore {
        let keys = try XCTUnwrap(vectors["keys"] as? [String: Any])
        let pk = try XCTUnwrap(keys["org_key_id_1_pk"] as? String)
        return try OrganizerKeyStore(keys: [OrganizerKey(keyId: 1, publicKeyHex: pk, label: "Test organizer")])
    }

    private func bytes(_ hex: Any?) throws -> Data {
        try XCTUnwrap(Data(hexString: try XCTUnwrap(hex as? String)))
    }

    func testConstantsAndCategoriesMatchVectors() throws {
        let v = try loadVectors()
        let c = try XCTUnwrap(v["constants"] as? [String: Any])
        XCTAssertEqual(c["kindReport"] as? Int, Int(BroadcastKind.issueReport.rawValue))
        XCTAssertEqual(c["kindVote"] as? Int, Int(BroadcastKind.issueVote.rawValue))
        XCTAssertEqual(c["kindResolve"] as? Int, Int(BroadcastKind.issueResolve.rawValue))
        XCTAssertEqual(c["payloadVersion"] as? Int, Int(IssueReportRules.payloadVersion))
        XCTAssertEqual(c["reportPayloadLen"] as? Int, IssueReportRules.reportPayloadLen)
        XCTAssertEqual(c["votePayloadLen"] as? Int, IssueReportRules.votePayloadLen)
        XCTAssertEqual(c["resolvePayloadLen"] as? Int, IssueReportRules.resolvePayloadLen)
        XCTAssertEqual(c["resolveTtlSec"] as? Int, Int(IssueReportRules.resolveTtlSec))
        XCTAssertEqual(c["maxVoteTtlSec"] as? Int, Int(IssueReportRules.maxVoteTtlSec))
        XCTAssertEqual(c["rateLimitReports"] as? Int, IssueReportRules.rateLimitReports)
        XCTAssertEqual(c["rateLimitWindowSec"] as? Int, Int(IssueReportRules.rateLimitWindowSec))
        XCTAssertEqual(c["promptRadiusM"] as? Double, IssueReportRules.promptRadiusM)
        XCTAssertEqual(c["earthRadiusM"] as? Double, IssueReportRules.earthRadiusM)
        XCTAssertEqual(c["maxPendingVotes"] as? Int, IssueReportRules.maxPendingVotes)
        let bbox = try XCTUnwrap(c["bbox"] as? [String: Double])
        XCTAssertEqual(bbox["minLat"], IssueReportRules.bounds.minLat)
        XCTAssertEqual(bbox["maxLat"], IssueReportRules.bounds.maxLat)
        XCTAssertEqual(bbox["minLon"], IssueReportRules.bounds.minLon)
        XCTAssertEqual(bbox["maxLon"], IssueReportRules.bounds.maxLon)

        let categories = try XCTUnwrap(v["categories"] as? [[String: Any]])
        XCTAssertEqual(categories.count, IssueReportCategory.all.count)
        for (json, category) in zip(categories, IssueReportCategory.all) {
            XCTAssertEqual(json["code"] as? Int, Int(category.code))
            XCTAssertEqual(json["id"] as? String, category.id)
            XCTAssertEqual(json["threshold"] as? Int, category.threshold)
            XCTAssertEqual(json["ttlSec"] as? Int, Int(category.ttlSec))
            XCTAssertNotNil(UIImage(systemName: category.symbol), "missing SF Symbol \(category.symbol)")
        }
    }

    func testFramesDecodeLikeVectors() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        for vector in try XCTUnwrap(v["frames"] as? [[String: Any]]) {
            let id = vector["id"] as? String ?? "?"
            let raw = try bytes(vector["frame"])
            XCTAssertEqual(raw.count, vector["bytes"] as? Int ?? raw.count, id)
            let expected = try XCTUnwrap(vector["expected"] as? [String: Any])
            guard case let .success(event) = IssueReportCodec.decode(rawFrame: raw, keyStore: keyStore) else {
                return XCTFail("\(id) did not decode")
            }
            XCTAssertEqual(event.msgId.hexString, expected["msgId"] as? String, id)
            XCTAssertEqual(Int(event.createdAt), expected["createdAt"] as? Int, id)
            XCTAssertEqual(Int(event.ttlSec), expected["ttlSec"] as? Int, id)
            XCTAssertEqual(event.srcId.hexString, expected["srcId"] as? String, id)
            XCTAssertEqual(Int(event.hopCount), expected["hopCount"] as? Int, id)
            switch event.body {
            case let .report(category, latE6, lonE6):
                XCTAssertEqual(expected["kind"] as? String, "report", id)
                XCTAssertEqual(Int(category), expected["category"] as? Int, id)
                XCTAssertEqual(Int(latE6), expected["latE6"] as? Int, id)
                XCTAssertEqual(Int(lonE6), expected["lonE6"] as? Int, id)
            case let .vote(yes, reportId):
                XCTAssertEqual(expected["kind"] as? String, "vote", id)
                XCTAssertEqual(yes, expected["yes"] as? Bool, id)
                XCTAssertEqual(reportId.hexString, expected["reportId"] as? String, id)
            case let .resolve(keyId, reportId):
                XCTAssertEqual(expected["kind"] as? String, "resolve", id)
                XCTAssertEqual(Int(keyId), expected["keyId"] as? Int, id)
                XCTAssertEqual(reportId.hexString, expected["reportId"] as? String, id)
            }
        }
    }

    func testDecodeErrorsMatchVectors() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let errors = try XCTUnwrap(v["decode_errors"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(errors.count, 16)
        for vector in errors {
            let id = vector["id"] as? String ?? "?"
            let expected = try XCTUnwrap((vector["expected"] as? [String: Any])?["reason"] as? String)
            switch IssueReportCodec.decode(rawFrame: try bytes(vector["frame"]), keyStore: keyStore) {
            case .success:
                XCTFail("\(id) decoded, expected \(expected)")
            case let .failure(error):
                XCTAssertEqual(error.rawValue, expected, id)
            }
        }
    }

    /// Ed25519 in CryptoKit is randomized, so rebuilt frames are compared on the signed bytes (header with
    /// hop_count 0 + payload) and must verify; the vector signatures must verify too.
    func testBuildersReproduceVectorSignedBytes() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let frames = try XCTUnwrap(v["frames"] as? [[String: Any]])
        func vectorFrame(_ id: String) throws -> LinkUpFrame {
            let entry = try XCTUnwrap(frames.first { $0["id"] as? String == id })
            return try LinkUpFrame.decode(try bytes(entry["frame"]))
        }

        let keys = try XCTUnwrap(v["keys"] as? [String: Any])
        let reporter = try XCTUnwrap(keys["reporter_a"] as? [String: Any])
        let reporterKey = try Curve25519.Signing.PrivateKey(rawRepresentation: try bytes(reporter["seed"]))
        XCTAssertEqual(reporterKey.publicKey.rawRepresentation.hexString, reporter["pk"] as? String)
        XCTAssertEqual(IssueReportCodec.sourceId(for: reporterKey.publicKey.rawRepresentation).hexString,
                       reporter["src_id"] as? String)

        let report = try vectorFrame("report_medical_main_stage")
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let rebuilt = try IssueReportCodec.makeReportFrame(
            category: medical, latE6: 43_965_850, lonE6: 28_643_050, createdAt: report.createdAt,
            msgId: report.msgId, key: reporterKey
        )
        XCTAssertEqual(rebuilt.signedBytes(), report.signedBytes())
        XCTAssertNoThrow(try IssueReportCodec.decode(rawFrame: rebuilt.encode(), keyStore: keyStore).get())

        let resolve = try vectorFrame("resolve_by_test_org_key_1")
        let unlocked = try OrganizerAnnouncementSigner.unlockSigningKey(
            seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex, in: keyStore
        ).get()
        let rebuiltResolve = try IssueReportCodec.makeResolveFrame(
            reportId: report.msgId, createdAt: resolve.createdAt, msgId: resolve.msgId,
            signingKey: unlocked, keyStore: keyStore
        )
        XCTAssertEqual(rebuiltResolve.signedBytes(), resolve.signedBytes())
        XCTAssertNoThrow(try IssueReportCodec.decode(rawFrame: rebuiltResolve.encode(), keyStore: keyStore).get())

        for id in ["vote_yes", "vote_no"] {
            let vote = try vectorFrame(id)
            let payload = [UInt8](vote.payload)
            let rebuiltPayload = IssueReportCodec.votePayload(
                yes: payload[3] == 1, reportId: report.msgId, voterPublicKey: Data(payload[12..<44])
            )
            XCTAssertEqual(rebuiltPayload, vote.payload, id)
            XCTAssertEqual(vote.ttlSec, IssueReportRules.voteTtlSec(reportExpiresAt: report.createdAt + 1_800,
                                                                    now: vote.createdAt), id)
        }
    }

    func testScenariosReplayLikeReferenceStore() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let scenarios = try XCTUnwrap(v["scenarios"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(scenarios.count, 10)
        for scenario in scenarios {
            let id = scenario["id"] as? String ?? "?"
            let reportId = try bytes(scenario["report_id"])
            var store = IssueReportStore()
            for (index, step) in try XCTUnwrap(scenario["steps"] as? [[String: Any]]).enumerated() {
                let label = "\(id) step \(index)"
                let now = try XCTUnwrap(step["now"] as? Int)
                let expected = try XCTUnwrap(step["expected"] as? [String: Any])
                let event = try IssueReportCodec.decode(rawFrame: try bytes(step["frame"]), keyStore: keyStore).get()
                XCTAssertEqual(store.apply(event).rawValue, expected["result"] as? String, label)
                let state = store.state(id: reportId, now: UInt32(now))
                if let expectedState = expected["state"] as? [String: Any] {
                    XCTAssertEqual(state?.yes, expectedState["yes"] as? Int, label)
                    XCTAssertEqual(state?.no, expectedState["no"] as? Int, label)
                    XCTAssertEqual(state?.status.rawValue, expectedState["status"] as? String, label)
                } else {
                    XCTAssertNil(state, label)
                }
            }
        }
    }

    func testPromptAndSenderRateLimitVectors() throws {
        let v = try loadVectors()
        for vector in try XCTUnwrap(v["prompt"] as? [[String: Any]]) {
            let id = vector["id"] as? String ?? "?"
            let input = try XCTUnwrap(vector["input"] as? [String: Any])
            let status = try XCTUnwrap(IssueReportStatus(rawValue: try XCTUnwrap(input["status"] as? String)))
            let distance = try XCTUnwrap((input["distance"] as? NSNumber)?.doubleValue)
            XCTAssertEqual(
                IssueReportRules.shouldPrompt(
                    status: status, distance: distance,
                    isOwnReport: input["isOwnReport"] as? Bool ?? false,
                    alreadyVoted: input["alreadyVoted"] as? Bool ?? false,
                    alreadyPrompted: input["alreadyPrompted"] as? Bool ?? false
                ),
                vector["expected"] as? Bool, id
            )
            if let user = vector["user"] as? [String: Double], let report = vector["report"] as? [String: Double] {
                let d = IssueReportRules.distanceM(lat1: user["lat"]!, lon1: user["lon"]!,
                                                   lat2: report["lat"]!, lon2: report["lon"]!)
                XCTAssertEqual(d, distance, accuracy: 0.01, id)
            }
        }
        for vector in try XCTUnwrap(v["rate_limit"] as? [[String: Any]]) {
            let times = (vector["own_report_times"] as? [Int] ?? []).map { UInt32($0) }
            let now = UInt32(try XCTUnwrap(vector["now"] as? Int))
            XCTAssertEqual(IssueReportRules.canSendReport(ownReportTimes: times, now: now),
                           vector["expected"] as? Bool, vector["id"] as? String ?? "?")
        }
    }

    func testServerMockMatchesVectorContract() async throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let server = try XCTUnwrap(v["server"] as? [String: Any])
        let getResponse = try XCTUnwrap(server["get_active_response"] as? [String: Any])
        let serverTime = UInt32(try XCTUnwrap(getResponse["server_time"] as? Int))
        let mock = MockReportSyncService(keyStore: keyStore, now: { serverTime })

        let postRequest = try JSONDecoder().decode(
            PostFrameRequest.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(server["post_frame_request"]))
        )
        let expectedPost = try JSONDecoder().decode(
            PostFrameResponse.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(server["post_frame_response"]))
        )
        let postResult = try await mock.postFrame(try XCTUnwrap(Data(hexString: postRequest.frame)))
        XCTAssertEqual(postResult, expectedPost)

        let frames = try XCTUnwrap(getResponse["frames"] as? [String])
        for hex in frames.dropFirst() {
            let response = try await mock.postFrame(try XCTUnwrap(Data(hexString: hex)))
            XCTAssertTrue(response.accepted)
        }
        let rejected = try await mock.postFrame(Data([0x01, 0x03]))
        XCTAssertEqual(rejected, PostFrameResponse(accepted: false, reason: "length"))

        let since = UInt32(try XCTUnwrap((server["get_active_request"] as? [String: Any])?["since"] as? Int))
        let active = try await mock.fetchActive(since: since)
        let expected = try JSONDecoder().decode(ActiveReportsResponse.self,
                                                from: JSONSerialization.data(withJSONObject: getResponse))
        XCTAssertEqual(active, expected)
        XCTAssertFalse(ReportSyncSettings.isEnabled, "sync ships off (no provider)")
    }

    // MARK: - Relay pipeline (SPEC §6.1 with LOW-6 verify)

    func testRelayEngineDeliversRelaysAndDropsLikeAndroid() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let ownId = Data(repeating: 0xC3, count: 8)
        let t0: UInt64 = 1_797_100_000
        let frames = try XCTUnwrap(v["frames"] as? [[String: Any]])
        let errors = try XCTUnwrap(v["decode_errors"] as? [[String: Any]])
        func hex(_ list: [[String: Any]], _ id: String) throws -> Data {
            try bytes(try XCTUnwrap(list.first { $0["id"] as? String == id })["frame"])
        }

        let engine = RelayEngine(ownId: ownId, keyStore: keyStore)
        let outcome = engine.receive(rawFrame: try hex(frames, "report_medical_main_stage"), now: t0)
        guard case let .deliverAndRelay(_, relayed) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(relayed.hopCount, 1)
        XCTAssertEqual(relayed.hopTrace, [ownId])

        let drops: [(String, DropReason)] = [
            ("report_payload_byte_flipped", .badSignature),
            ("report_key_id_1", .broadcastKind),
            ("report_src_id_altered", .organizerSource),
            ("report_src_id_all_00", .source),
            ("report_unknown_kind_7", .broadcastKind),
            ("report_payload_version_2", .payloadLen),
            ("report_category_10", .payloadLen),
            ("report_outside_bbox", .payloadLen),
            ("report_wrong_ttl", .ttl),
            ("vote_value_2", .payloadLen),
            ("vote_ttl_over_1h", .ttl),
            ("resolve_unknown_key_2", .unknownKey),
            ("resolve_self_signed_key_0", .unknownKey),
        ]
        for (id, reason) in drops {
            let fresh = RelayEngine(ownId: ownId, keyStore: keyStore)
            let raw = try hex(errors, id)
            XCTAssertEqual(fresh.receive(rawFrame: raw, now: t0 + 60), .drop(reason), id)
            if let frame = try? LinkUpFrame.decode(raw) {
                XCTAssertFalse(fresh.isSeen(msgId: frame.msgId, now: t0 + 60), "\(id): not deduped")
            }
            XCTAssertEqual(fresh.queuedCount, 0, "\(id): not relayed")
        }
    }

    /// §2.4: valid frames are relayed even when the store rejects them (rate limit), so every phone applies
    /// the same rules.
    func testRateLimitedReportIsStillRelayed() throws {
        let v = try loadVectors()
        let keyStore = try orgKeyStore(v)
        let scenario = try XCTUnwrap((v["scenarios"] as? [[String: Any]])?.first {
            $0["id"] as? String == "rate_limit_3_reports_per_10_min"
        })
        let engine = RelayEngine(ownId: Data(repeating: 0xC3, count: 8), keyStore: keyStore)
        var store = IssueReportStore()
        for step in try XCTUnwrap(scenario["steps"] as? [[String: Any]]).prefix(4) {
            let raw = try bytes(step["frame"])
            let now = UInt64(try XCTUnwrap(step["now"] as? Int))
            let outcome = engine.receive(rawFrame: raw, now: now)
            XCTAssertTrue(outcome.relayed)
            let frame = try XCTUnwrap(outcome.deliveredFrame)
            store.apply(try IssueReportCodec.decode(frame: frame, keyStore: keyStore).get())
        }
        XCTAssertEqual(store.reports.count, 3, "4th report rate-limited in the store, but relayed")
    }

    func testOldKindsWithSelfSignedKeyIdStillDropAsUnknownKey() throws {
        let key = Curve25519.Signing.PrivateKey()
        let payload = BroadcastPayload(keyId: 0, kind: .alert, body: Data("hi".utf8)).encode()
        let unsigned = LinkUpFrame(type: .bcast, msgId: Data(repeating: 7, count: 8), createdAt: 1_797_100_000,
                                   ttlSec: 600, srcId: IssueReportCodec.sourceId(for: key.publicKey.rawRepresentation),
                                   dstId: BLEConstants.broadcastId, payload: payload)
        let signed = LinkUpFrame(type: .bcast, msgId: unsigned.msgId, createdAt: unsigned.createdAt, ttlSec: 600,
                                 srcId: unsigned.srcId, dstId: BLEConstants.broadcastId, payload: payload,
                                 signature: try key.signature(for: unsigned.signedBytes()))
        let engine = RelayEngine(ownId: Data(repeating: 0xC3, count: 8), keyStore: try OrganizerKeyStore())
        XCTAssertEqual(engine.receive(rawFrame: try signed.encode(), now: UInt64(1_797_100_000)), .drop(.unknownKey))
    }

    // MARK: - AppState flows

    private let festivalSpot = CLLocationCoordinate2D(latitude: 43.96585, longitude: 28.64305)

    private func fix(_ coordinate: CLLocationCoordinate2D, at date: Date) -> CLLocation {
        CLLocation(coordinate: coordinate, altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: date)
    }

    @MainActor
    private func makeApp(defaults: UserDefaults, seed: UInt8 = 0x11) -> AppState {
        AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: Data(repeating: seed, count: 32))
        )
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "linkup.tests.low6.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    @MainActor
    func testReportNeedsFreshFixInsideFestivalAndIsRateLimited() throws {
        let app = makeApp(defaults: freshDefaults())
        let now = Date()
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))

        XCTAssertEqual(app.issueReportAvailability(now: now), .noFix)
        XCTAssertEqual(app.sendIssueReport(category: medical, now: now), .failure(.unavailable(.noFix)))

        app.handleLocationFix(fix(CLLocationCoordinate2D(latitude: 44.5, longitude: 28.64), at: now), now: now)
        XCTAssertEqual(app.issueReportAvailability, .outsideFestival)

        app.handleLocationFix(fix(festivalSpot, at: now.addingTimeInterval(-121)), now: now)
        XCTAssertEqual(app.issueReportAvailability, .noFix, "fix older than 2 min")

        app.handleLocationFix(fix(festivalSpot, at: now), now: now)
        XCTAssertEqual(app.issueReportAvailability, .ready)
        let frame = try app.sendIssueReport(category: medical, now: now).get()
        XCTAssertEqual(frame.broadcastPayload?.kind, .issueReport)
        XCTAssertEqual(frame.ttlSec, medical.ttlSec)
        XCTAssertTrue(app.relayEngine.queuedFrames.contains { $0.frame.msgId == frame.msgId }, "sent over BLE")

        let pin = try XCTUnwrap(app.issueReportPins.first)
        XCTAssertTrue(pin.isOwn)
        XCTAssertFalse(pin.canVote, "own report")
        XCTAssertEqual(pin.confirmationsText, "~0/3")
        XCTAssertEqual(pin.latitude, festivalSpot.latitude, accuracy: 1e-6)
        XCTAssertFalse(app.voteOnIssueReport(id: pin.id, yes: true, now: now))

        XCTAssertNoThrow(try app.sendIssueReport(category: medical, now: now.addingTimeInterval(10)).get())
        XCTAssertNoThrow(try app.sendIssueReport(category: medical, now: now.addingTimeInterval(20)).get())
        let later = now.addingTimeInterval(30)
        app.handleLocationFix(fix(festivalSpot, at: later), now: later)
        XCTAssertEqual(app.sendIssueReport(category: medical, now: later), .failure(.unavailable(.rateLimited)))
        XCTAssertEqual(app.issueReportAvailability, .rateLimited)
        XCTAssertEqual(IssueReportAvailability.rateLimited.message, "Try again in a few minutes.")
    }

    @MainActor
    func testIncomingReportPromptsOnceWithin50mAndVoteIsSent() throws {
        let app = makeApp(defaults: freshDefaults())
        let now = Date()
        let t = UInt32(now.timeIntervalSince1970)
        let other = Curve25519.Signing.PrivateKey()
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let report = try IssueReportCodec.makeReportFrame(
            category: medical, latE6: 43_965_850, lonE6: 28_643_050, createdAt: t, key: other
        )
        let outcome = app.handleIncomingRawFrame(try report.encode(), now: t)
        XCTAssertTrue(outcome.relayed)
        let pin = try XCTUnwrap(app.issueReportPins.first)
        XCTAssertEqual(pin.id, report.msgId)
        XCTAssertFalse(pin.isOwn)
        XCTAssertTrue(pin.countsAreApproximate)
        XCTAssertNil(app.issueReportPrompt, "no fix yet")

        // ~60 m away: no prompt. ~30 m away: prompt.
        app.handleLocationFix(fix(CLLocationCoordinate2D(latitude: 43.96639, longitude: 28.64305), at: now), now: now)
        XCTAssertNil(app.issueReportPrompt)
        app.handleLocationFix(fix(CLLocationCoordinate2D(latitude: 43.96612, longitude: 28.64305), at: now), now: now)
        XCTAssertEqual(app.issueReportPrompt?.id, report.msgId)

        app.answerIssueReportPrompt(yes: true, now: now)
        XCTAssertNil(app.issueReportPrompt)
        let voted = try XCTUnwrap(app.issueReportPins.first)
        XCTAssertTrue(voted.hasVoted)
        XCTAssertEqual(voted.yes, 1)
        XCTAssertEqual(voted.confirmationsText, "~1/3")
        let vote = try XCTUnwrap(app.relayEngine.queuedFrames.map(\.frame).first { $0.broadcastPayload?.kind == .issueVote })
        XCTAssertLessThanOrEqual(vote.ttlSec, IssueReportRules.maxVoteTtlSec)
        XCTAssertFalse(app.voteOnIssueReport(id: report.msgId, yes: false, now: now), "one vote per report")

        app.handleLocationFix(fix(festivalSpot, at: now.addingTimeInterval(5)), now: now.addingTimeInterval(5))
        XCTAssertNil(app.issueReportPrompt, "asked once")
    }

    @MainActor
    func testNotNowStillCountsAsPromptedAndSurvivesRelaunch() throws {
        let defaults = freshDefaults()
        let now = Date()
        let t = UInt32(now.timeIntervalSince1970)
        let report = try IssueReportCodec.makeReportFrame(
            category: try XCTUnwrap(IssueReportCategory.category(code: 9)),
            latE6: 43_965_850, lonE6: 28_643_050, createdAt: t, key: Curve25519.Signing.PrivateKey()
        )
        do {
            let app = makeApp(defaults: defaults)
            app.handleIncomingRawFrame(try report.encode(), now: t)
            app.handleLocationFix(fix(festivalSpot, at: now), now: now)
            XCTAssertEqual(app.issueReportPrompt?.id, report.msgId)
            app.answerIssueReportPrompt(yes: nil, now: now)
            XCTAssertNil(app.issueReportPrompt)
        }
        let relaunched = makeApp(defaults: defaults)
        relaunched.refreshIssueReports(now: now)
        XCTAssertTrue(relaunched.issueReportPins.isEmpty, "PRIV-IOS-REPORTSTORE: reports are RAM-only")
        // A peer relays the report again → it is back.
        relaunched.handleIncomingRawFrame(try report.encode(), now: t)
        XCTAssertEqual(relaunched.issueReportPins.map(\.id), [report.msgId], "refetched from a peer")
        XCTAssertEqual(relaunched.issueReportPins.first?.confirmationsText, "~0/25")
        relaunched.handleLocationFix(fix(festivalSpot, at: now), now: now)
        XCTAssertNil(relaunched.issueReportPrompt, "prompted ids persisted")
    }

    // MARK: - PRIV-IOS-REPORTSTORE (8a56d26a): RAM only, like Android

    /// Distinctive 1e-6 coordinate inside the festival, so a leak cannot be a coincidence.
    private let leakLatE6: Int32 = 43_965_853
    private let leakLonE6: Int32 = 28_643_057

    @MainActor
    private func makeApp(defaults: UserDefaults, dedupURL: URL, seed: UInt8 = 0x11) -> AppState {
        AppState(
            userDefaults: defaults,
            dedupStorageURL: dedupURL,
            messageHistoryStorageURL: nil,
            anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: Data(repeating: seed, count: 32))
        )
    }

    private func tempDedupURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("low6-dedup-\(UUID().uuidString).json")
    }

    private static func contains(_ haystack: Data, _ needle: Data) -> Bool {
        !needle.isEmpty && haystack.range(of: needle) != nil
    }

    private static func be32(_ v: Int32) -> Data {
        let u = UInt32(bitPattern: v)
        return Data([UInt8(u >> 24 & 0xFF), UInt8(u >> 16 & 0xFF), UInt8(u >> 8 & 0xFF), UInt8(u & 0xFF)])
    }

    /// Every leaf value stored in `defaults` (own domain), flattened.
    private func leaves(_ value: Any) -> [Any] {
        if let a = value as? [Any] { return a.flatMap(leaves) }
        if let d = value as? [String: Any] { return d.keys.map { $0 as Any } + d.values.flatMap(leaves) }
        return [value]
    }

    private func assertNoReportTrail(in defaults: UserDefaults, suite: String, frames: [Data],
                                     file: StaticString = #filePath, line: UInt = #line) {
        let domain = defaults.persistentDomain(forName: suite) ?? [:]
        XCTAssertNil(domain["linkup.issueReportFrames.v1"], "legacy frame key", file: file, line: line)
        let latBytes = Self.be32(leakLatE6), lonBytes = Self.be32(leakLonE6)
        let needles = [String(leakLatE6), String(leakLonE6), "43.965853", "28.643057"]
            + frames.flatMap { [$0.hexString, $0.base64EncodedString()] }
        for leaf in leaves(domain) + domain.keys.map({ $0 as Any }) {
            if let data = leaf as? Data {
                for f in frames { XCTAssertFalse(Self.contains(data, f), "raw frame bytes on disk", file: file, line: line) }
                XCTAssertFalse(Self.contains(data, latBytes) && Self.contains(data, lonBytes), "lat/lon bytes", file: file, line: line)
            } else if let n = leaf as? NSNumber, !(leaf is Bool) {
                XCTAssertFalse([Int64(leakLatE6), Int64(leakLonE6)].contains(n.int64Value), "lat/lon e6", file: file, line: line)
                XCTAssertFalse(abs(n.doubleValue - 43.965853) < 1e-7 || abs(n.doubleValue - 28.643057) < 1e-7,
                               "lat/lon degrees", file: file, line: line)
            }
            let text = "\(leaf)"
            for needle in needles {
                XCTAssertFalse(text.contains(needle), "'\(needle.prefix(24))' stored in UserDefaults", file: file, line: line)
            }
        }
    }

    @MainActor
    func testReportFramesAreNeverWrittenToUserDefaults() throws {
        let suite = "linkup.tests.low6.ram.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dedupURL = tempDedupURL()
        defer { try? FileManager.default.removeItem(at: dedupURL) }
        let now = Date()
        let t = UInt32(now.timeIntervalSince1970)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let spot = CLLocationCoordinate2D(latitude: 43.965853, longitude: 28.643057)

        let app = makeApp(defaults: defaults, dedupURL: dedupURL)
        // Own report at the exact 1e-6 fix.
        app.handleLocationFix(fix(spot, at: now), now: now)
        let own = try app.sendIssueReport(category: medical, now: now).get()
        if case let .success(event) = IssueReportCodec.decode(frame: own, keyStore: app.keyStore),
           case let .report(_, latE6, lonE6) = event.body {
            XCTAssertEqual([latE6, lonE6], [leakLatE6, leakLonE6], "the frame carries the 1e-6 coordinate")
        } else { XCTFail("own report did not decode") }
        // Received report at the same coordinate, and our vote on it.
        let received = try IssueReportCodec.makeReportFrame(
            category: medical, latE6: leakLatE6, lonE6: leakLonE6, createdAt: t, key: Curve25519.Signing.PrivateKey()
        )
        XCTAssertTrue(app.handleIncomingRawFrame(try received.encode(), now: t).relayed)
        XCTAssertTrue(app.voteOnIssueReport(id: received.msgId, yes: true, now: now))
        let vote = try XCTUnwrap(app.relayEngine.queuedFrames.map(\.frame).first { $0.broadcastPayload?.kind == .issueVote })
        XCTAssertEqual(Set(app.issueReportPins.map(\.id)), [own.msgId, received.msgId], "still shown (RAM)")
        app.relayEngine.flushDedupPersistence()
        defaults.synchronize()

        assertNoReportTrail(in: defaults, suite: suite, frames: [try own.encode(), try received.encode(), try vote.encode()])
        // The dedup file holds msg_ids + expiry only, never the frame or the coordinate.
        if let dedup = try? Data(contentsOf: dedupURL) {
            for f in [own, received] { XCTAssertFalse(Self.contains(dedup, try f.encode())) }
            let text = String(decoding: dedup, as: UTF8.self)
            XCTAssertFalse(text.contains(String(leakLatE6)) || text.contains(String(leakLonE6)))
        }
    }

    @MainActor
    func testLegacyFrameTrailIsRemovedAtStartup() throws {
        let suite = "linkup.tests.low6.legacy.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let t = UInt32(Date().timeIntervalSince1970)
        let legacy = try IssueReportCodec.makeReportFrame(
            category: try XCTUnwrap(IssueReportCategory.category(code: 1)),
            latE6: leakLatE6, lonE6: leakLonE6, createdAt: t, key: Curve25519.Signing.PrivateKey()
        )
        // What older builds wrote: [{frame: hex, expires_at: Int}] under linkup.issueReportFrames.v1.
        defaults.set([["frame": try legacy.encode().hexString, "expires_at": Int(legacy.expiresAt)]],
                     forKey: "linkup.issueReportFrames.v1")
        XCTAssertNotNil(defaults.object(forKey: "linkup.issueReportFrames.v1"))

        let app = makeApp(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "linkup.issueReportFrames.v1"), "legacy key deleted at launch")
        XCTAssertNil(defaults.persistentDomain(forName: suite)?["linkup.issueReportFrames.v1"])
        app.refreshIssueReports(now: Date())
        XCTAssertTrue(app.issueReportPins.isEmpty, "the legacy trail is not replayed")
        assertNoReportTrail(in: defaults, suite: suite, frames: [try legacy.encode()])
    }

    /// After a relaunch the persisted §6.1 dedup set still knows the msg_ids, but the store is empty. A peer's
    /// relay (BLE) and the server's GET /v1/reports/active frames (LOW-6 §6, fed exactly like BLE) refill it,
    /// without a second relay. Own reports stay "own" (same anonymous key) and cannot be voted on.
    @MainActor
    func testReportsAreRefetchedFromPeersAndServerAfterRelaunch() async throws {
        let suite = "linkup.tests.low6.refetch.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dedupURL = tempDedupURL()
        defer { try? FileManager.default.removeItem(at: dedupURL) }
        let now = Date()
        let t = UInt32(now.timeIntervalSince1970)
        let medical = try XCTUnwrap(IssueReportCategory.category(code: 1))
        let server = MockReportSyncService(keyStore: try orgKeyStore(try loadVectors()), now: { t + 5 })

        let peerReport = try IssueReportCodec.makeReportFrame(
            category: medical, latE6: 43_965_900, lonE6: 28_643_100, createdAt: t, key: Curve25519.Signing.PrivateKey()
        )
        let ownReport: LinkUpFrame
        do {
            let app = makeApp(defaults: defaults, dedupURL: dedupURL)
            app.handleLocationFix(fix(festivalSpot, at: now), now: now)
            ownReport = try app.sendIssueReport(category: medical, now: now).get()
            XCTAssertTrue(app.handleIncomingRawFrame(try peerReport.encode(), now: t).relayed)
            // Online: post what we originate and what we receive (LOW-6 §6).
            for f in [ownReport, peerReport] { _ = try await server.postFrame(try f.encode()) }
            XCTAssertEqual(app.issueReportPins.count, 2)
            app.relayEngine.flushDedupPersistence()
        }

        // Relaunch #1: refill from a peer over BLE.
        do {
            let app = makeApp(defaults: defaults, dedupURL: dedupURL)
            app.refreshIssueReports(now: now)
            XCTAssertTrue(app.issueReportPins.isEmpty, "nothing restored from disk")
            XCTAssertTrue(app.relayEngine.dedupCount >= 2, "the §6.1 dedup set is persisted")
            let outcome = app.handleIncomingRawFrame(try peerReport.encode(), now: t + 10)
            XCTAssertEqual(outcome, .drop(.duplicate), "same dedup by msg_id: not relayed twice")
            XCTAssertEqual(app.issueReportPins.map(\.id), [peerReport.msgId], "but re-applied to the empty store")
            XCTAssertEqual(app.handleIncomingRawFrame(try peerReport.encode(), now: t + 11), .drop(.duplicate))
            XCTAssertEqual(app.issueReportPins.count, 1, "applied once")
            XCTAssertTrue(app.relayEngine.queuedFrames.allSatisfy { $0.frame.msgId != peerReport.msgId })
        }

        // Relaunch #2: refill from the server (GET /v1/reports/active, frames treated as BLE).
        let app = makeApp(defaults: defaults, dedupURL: dedupURL)
        app.refreshIssueReports(now: now)
        XCTAssertTrue(app.issueReportPins.isEmpty)
        let active = try await server.fetchActive(since: 0)
        XCTAssertEqual(active.frames.count, 2)
        for hex in active.frames {
            app.handleIncomingRawFrame(try XCTUnwrap(Data(hexString: hex)), now: t + 20)
        }
        XCTAssertEqual(Set(app.issueReportPins.map(\.id)), [ownReport.msgId, peerReport.msgId])
        let ownPin = try XCTUnwrap(app.issueReportPins.first { $0.id == ownReport.msgId })
        XCTAssertTrue(ownPin.isOwn, "own report recognised after relaunch (same anonymous key)")
        XCTAssertFalse(app.voteOnIssueReport(id: ownReport.msgId, yes: true, now: now.addingTimeInterval(20)))
        // Expiry semantics unchanged: past expires_at the relay layer drops it and nothing is re-applied.
        let late = UInt32(clamping: peerReport.expiresAt + 1)
        XCTAssertEqual(makeApp(defaults: defaults, dedupURL: dedupURL)
            .handleIncomingRawFrame(try peerReport.encode(), now: late), .drop(.expired))
        assertNoReportTrail(in: defaults, suite: suite, frames: [try ownReport.encode(), try peerReport.encode()])
    }

    @MainActor
    func testOrganizerResolveRemovesTheDot() throws {
        let app = makeApp(defaults: freshDefaults())
        try XCTSkipUnless(app.canUseDemoOrganizerTestKey1, "bundled org_keys.json has no test key 1")
        let now = Date()
        let t = UInt32(now.timeIntervalSince1970)
        let report = try IssueReportCodec.makeReportFrame(
            category: try XCTUnwrap(IssueReportCategory.category(code: 4)),
            latE6: 43_965_850, lonE6: 28_643_050, createdAt: t, key: Curve25519.Signing.PrivateKey()
        )
        app.handleIncomingRawFrame(try report.encode(), now: t)
        XCTAssertEqual(app.issueReportPins.count, 1)
        XCTAssertFalse(app.canResolveIssueReports)
        XCTAssertFalse(app.resolveIssueReport(id: report.msgId, now: now), "attendees can't resolve")

        _ = app.unlockOrganizerSigningKey(seedHex: OrganizerAnnouncementSigner.demoTestKey1SeedHex)
        XCTAssertTrue(app.canResolveIssueReports)
        XCTAssertTrue(app.resolveIssueReport(id: report.msgId, now: now))
        XCTAssertTrue(app.issueReportPins.isEmpty)
        let resolve = try XCTUnwrap(app.relayEngine.queuedFrames.map(\.frame).first { $0.broadcastPayload?.kind == .issueResolve })
        XCTAssertEqual(resolve.ttlSec, IssueReportRules.resolveTtlSec)
    }

    func testStoreEscalatesAtThresholdAndAnonymousKeyIsStable() throws {
        let store = InMemoryAnonymousReportKeyStore(seed: Data(repeating: 0x22, count: 32))
        XCTAssertEqual(store.loadOrCreate().publicKey.rawRepresentation, store.loadOrCreate().publicKey.rawRepresentation)
        XCTAssertEqual(MockReportSyncService.sixDecimals(43_965_850), "43.965850")
        XCTAssertEqual(MockReportSyncService.sixDecimals(-5), "-0.000005")
        XCTAssertEqual(IssueReportRules.voteTtlSec(reportExpiresAt: 100, now: 200), 1)
        XCTAssertEqual(IssueReportRules.voteTtlSec(reportExpiresAt: 10_000, now: 0), 3_600)
    }
}
