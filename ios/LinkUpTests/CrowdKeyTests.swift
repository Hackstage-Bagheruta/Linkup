import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// PRIV-KEYLINK (docs/spec/HEAT.md §3.1): replays core/heatmap/traces/crowd_key_vectors.json and checks that the
/// app signs crowd uplinks with the crowd key while REPORT/VOTE stay on the anonymous report key.
/// CryptoKit Ed25519 signatures are randomized, so vector signatures are verified (not byte-compared); the
/// seeds, public keys, preimages and JSON bodies are compared byte for byte.
final class CrowdKeyTests: XCTestCase {
    private static var repoRoot: URL {
        // #filePath = <repo>/ios/LinkUpTests/CrowdKeyTests.swift
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func loadVectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/heatmap/traces/crowd_key_vectors.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func hex(_ s: Any?) throws -> Data {
        try XCTUnwrap(Data(hexString: try XCTUnwrap(s as? String)))
    }

    func testConstantsMatchVectors() throws {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        XCTAssertEqual(c["hkdf_hash"] as? String, "sha256")
        XCTAssertEqual(try hex(c["hkdf_salt"]), CrowdKey.hkdfSalt)
        XCTAssertEqual(c["hkdf_info_ascii"] as? String, CrowdKey.hkdfInfo)
        XCTAssertEqual(c["seed_bytes"] as? Int, CrowdKey.seedBytes)
    }

    func testDeriveVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["derive"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 9)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let exp = try XCTUnwrap(c["expected"] as? [String: Any])
            let seedHex = try XCTUnwrap(input["report_seed"] as? String)
            let reportKey = try Curve25519.Signing.PrivateKey(rawRepresentation: try hex(seedHex))
            XCTAssertEqual(reportKey.publicKey.rawRepresentation, try hex(exp["report_pubkey"]), id)

            XCTAssertEqual(try CrowdKey.crowdSeed(fromReportSeedHex: seedHex), try hex(exp["crowd_seed"]), id)
            let crowdKey = CrowdKey.signingKey(fromReportKey: reportKey)
            XCTAssertEqual(crowdKey.rawRepresentation, try hex(exp["crowd_seed"]), id)
            let crowdPub = crowdKey.publicKey.rawRepresentation
            XCTAssertEqual(crowdPub, try hex(exp["crowd_pubkey"]), id)
            XCTAssertNotEqual(crowdPub, reportKey.publicKey.rawRepresentation, id)
            XCTAssertNotEqual(crowdKey.rawRepresentation, reportKey.rawRepresentation, id)

            let up = try XCTUnwrap(exp["crowd_uplink"] as? [String: Any])
            let body = try XCTUnwrap(up["body"] as? [String: Any])
            let plan = HeatmapUplinkRules.Plan(
                zoneId: UInt8(try XCTUnwrap(body["zone_id"] as? Int)),
                level: UInt8(try XCTUnwrap(body["level"] as? Int)),
                peopleRangeBucket: UInt8(try XCTUnwrap(body["people_range_bucket"] as? Int)),
                windowEnd: UInt32(try XCTUnwrap(body["window_end"] as? Int))
            )
            let preimage = HeatmapCodec.uplinkSignedBytes(
                zoneId: plan.zoneId, level: plan.level, peopleRangeBucket: plan.peopleRangeBucket,
                windowEnd: plan.windowEnd, installPublicKey: crowdPub
            )
            XCTAssertEqual(preimage, try hex(up["preimage"]), id)
            XCTAssertEqual(preimage.count, 56, id)
            // The vector signature verifies under the crowd key and NOT under the report key.
            let vectorSig = try hex(body["sig"])
            XCTAssertTrue(crowdKey.publicKey.isValidSignature(vectorSig, for: preimage), id)
            XCTAssertFalse(reportKey.publicKey.isValidSignature(vectorSig, for: preimage), id)

            let uplink = try CrowdUplink.signed(plan, key: crowdKey)
            XCTAssertEqual(uplink.installPubkey, body["install_pubkey"] as? String, id)
            XCTAssertTrue(crowdKey.publicKey.isValidSignature(try hex(uplink.sig), for: preimage), id)
            XCTAssertEqual([uplink.zoneId, uplink.level, uplink.peopleRangeBucket],
                           [body["zone_id"], body["level"], body["people_range_bucket"]].map { $0 as? Int ?? -1 }, id)
            XCTAssertEqual(Int(uplink.windowEnd), body["window_end"] as? Int, id)
        }
    }

    func testErrorVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["errors"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 3)
        for c in cases {
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let exp = try XCTUnwrap(c["expected"] as? [String: Any])
            XCTAssertEqual(exp["error"] as? String, "invalid_seed")
            XCTAssertThrowsError(try CrowdKey.crowdSeed(fromReportSeedHex: try XCTUnwrap(input["report_seed"] as? String)),
                                 c["id"] as? String ?? "?") { XCTAssertEqual($0 as? CrowdKey.DeriveError, .invalidSeed) }
        }
        XCTAssertThrowsError(try CrowdKey.crowdSeed(fromReportSeed: Data(repeating: 1, count: 31)))
        XCTAssertThrowsError(try CrowdKey.crowdSeed(fromReportSeed: Data(repeating: 1, count: 33)))
    }

    /// The app's crowd uplink carries the crowd pubkey, not the report pubkey; REPORT frames still carry the
    /// report key's source id and verify under the report key (bytes unchanged by PRIV-KEYLINK).
    @MainActor
    func testAppSignsCrowdUplinkWithCrowdKeyAndReportsWithReportKey() throws {
        let seed = Data(repeating: 0x21, count: 32)
        let reportKey = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        let crowdKey = CrowdKey.signingKey(fromReportKey: reportKey)
        let suite = "linkup.tests.keylink.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let app = AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: seed)
        )
        let plan = HeatmapUplinkRules.Plan(zoneId: 3, level: 2, peopleRangeBucket: 1, windowEnd: 1_797_100_000)
        let uplink = try app.signCrowdUplink(plan)
        XCTAssertEqual(uplink.installPubkey, crowdKey.publicKey.rawRepresentation.hexString)
        XCTAssertNotEqual(uplink.installPubkey, reportKey.publicKey.rawRepresentation.hexString)
        let preimage = HeatmapCodec.uplinkSignedBytes(
            zoneId: 3, level: 2, peopleRangeBucket: 1, windowEnd: 1_797_100_000,
            installPublicKey: crowdKey.publicKey.rawRepresentation
        )
        XCTAssertTrue(crowdKey.publicKey.isValidSignature(try XCTUnwrap(Data(hexString: uplink.sig)), for: preimage))
        XCTAssertFalse(reportKey.publicKey.isValidSignature(try XCTUnwrap(Data(hexString: uplink.sig)), for: preimage))

        // REPORT path unchanged: same report key, same source id.
        let report = try IssueReportCodec.makeReportFrame(
            category: try XCTUnwrap(IssueReportCategory.category(code: 1)), latE6: 44_426_000, lonE6: 26_102_000, createdAt: 1_797_100_000, key: reportKey
        )
        XCTAssertTrue(reportKey.publicKey.isValidSignature(try XCTUnwrap(report.signature), for: report.signedBytes()))
        XCTAssertNotEqual(IssueReportCodec.sourceId(for: crowdKey.publicKey.rawRepresentation),
                          IssueReportCodec.sourceId(for: reportKey.publicKey.rawRepresentation))
    }

    func testCrowdPubkeyDiffersFromReportPubkeyForRandomKeys() {
        for _ in 0..<32 {
            let reportKey = Curve25519.Signing.PrivateKey()
            let crowdKey = CrowdKey.signingKey(fromReportKey: reportKey)
            XCTAssertNotEqual(crowdKey.publicKey.rawRepresentation, reportKey.publicKey.rawRepresentation)
            // Stable per install: re-deriving gives the same key (rate limit / one vote per device keep working).
            XCTAssertEqual(CrowdKey.signingKey(fromReportKey: reportKey).rawRepresentation, crowdKey.rawRepresentation)
        }
    }
}
