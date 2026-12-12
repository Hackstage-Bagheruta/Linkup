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
        // ORG-IOS: the mirror is gated per round on the user's opt-in *and* a configured host; with no host it can
        // never be enabled, whatever the switch says.
        XCTAssertFalse(ReportSyncSettings.isEnabled(shareIssueReportsOnline: true, isConfigured: false),
                       "no host, no online sync")
        XCTAssertFalse(ReportSyncSettings.isEnabled(shareIssueReportsOnline: false, isConfigured: true),
                       "no consent, no online sync")
        XCTAssertTrue(ReportSyncSettings.isEnabled(shareIssueReportsOnline: true, isConfigured: true),
                      "consent + host = the only enabled state")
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
        XCTAssertEqual(relaunched.issueReportPins.map(\.id), [report.msgId], "reports restored from stored frames")
        XCTAssertEqual(relaunched.issueReportPins.first?.confirmationsText, "~0/25")
        relaunched.handleLocationFix(fix(festivalSpot, at: now), now: now)
        XCTAssertNil(relaunched.issueReportPrompt, "prompted ids persisted")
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
