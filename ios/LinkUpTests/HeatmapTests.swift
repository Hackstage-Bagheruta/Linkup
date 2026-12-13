import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// HEAT-2 (1212a965): replays core/heatmap/traces/heatmap_vectors.json byte for byte (docs/spec/HEAT.md) and
/// checks the relay pipeline, the client store, the uplink gating, the sync mock and the AppState wiring.
/// Aggregation / Sybil vectors are server-side (HEAT-1) and are not replayed here.
final class HeatmapTests: XCTestCase {
    // MARK: - Fixtures

    private static var repoRoot: URL {
        // #filePath = <repo>/ios/LinkUpTests/HeatmapTests.swift
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func loadVectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/heatmap/traces/heatmap_vectors.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func loadZones() throws -> HeatZonesDocument {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("fixtures/map/heat_zones.json"))
        return try XCTUnwrap(HeatZonesDocument.decode(data))
    }

    private func orgKey(_ v: [String: Any]) throws -> [String: Any] {
        let keys = try XCTUnwrap(v["test_keys"] as? [String: Any])
        return try XCTUnwrap(keys["org_key_1"] as? [String: Any])
    }

    private func keyStore(_ v: [String: Any]) throws -> OrganizerKeyStore {
        let pk = try XCTUnwrap(try orgKey(v)["pubkey_hex"] as? String)
        return try OrganizerKeyStore(keys: [OrganizerKey(keyId: 1, publicKeyHex: pk, label: "Test server")])
    }

    private func bytes(_ hex: Any?) throws -> Data {
        try XCTUnwrap(Data(hexString: try XCTUnwrap(hex as? String)))
    }

    private func u64(_ value: Any?) throws -> UInt64 {
        try XCTUnwrap(value as? NSNumber).uint64Value
    }

    private func levels(_ value: Any?) throws -> [UInt8?] {
        try XCTUnwrap(value as? [Any]).map { ($0 as? NSNumber).map { UInt8($0.intValue) } }
    }

    private func frameCase(_ v: [String: Any], _ name: String) throws -> [String: Any] {
        let frames = try XCTUnwrap(v["frames"] as? [[String: Any]])
        return try XCTUnwrap(frames.first { $0["name"] as? String == name })
    }

    // MARK: - Vectors

    func testConstantsMatchVectors() throws {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        XCTAssertEqual(c["kindHeatmap"] as? Int, Int(BroadcastKind.heatmap.rawValue))
        XCTAssertEqual(c["typeBcast"] as? Int, Int(FrameType.bcast.rawValue))
        XCTAssertEqual(c["payloadVersion"] as? Int, Int(HeatConstants.payloadVersion))
        XCTAssertEqual(c["payloadHeaderLen"] as? Int, HeatConstants.payloadHeaderLen)
        XCTAssertEqual(c["headerLen"] as? Int, BLEConstants.headerSize)
        XCTAssertEqual(c["signatureLen"] as? Int, BLEConstants.signatureSize)
        XCTAssertEqual(c["maxHops"] as? Int, Int(HeatConstants.maxHops))
        XCTAssertEqual(c["ttlSec"] as? Int, Int(HeatConstants.ttlSec))
        XCTAssertEqual(c["reemitSec"] as? Int, Int(HeatConstants.reemitSec))
        XCTAssertEqual(c["windowSec"] as? Int, Int(HeatConstants.windowSec))
        XCTAssertEqual(c["maxClockSkewSec"] as? Int, Int(HeatConstants.maxClockSkewSec))
        XCTAssertEqual(c["organizerFreshSec"] as? Int, Int(HeatConstants.organizerFreshSec))
        XCTAssertEqual(c["rateLimitSec"] as? Int, Int(HeatConstants.rateLimitSec))
        XCTAssertEqual(c["maxFixAgeSec"] as? Double, HeatConstants.maxFixAgeSec)
        XCTAssertEqual(c["maxAccuracyM"] as? Double, HeatConstants.maxAccuracyM)
        XCTAssertEqual(c["maxLevel"] as? Int, Int(HeatConstants.maxLevel))
        XCTAssertEqual(c["unknownNibble"] as? Int, Int(HeatConstants.unknownNibble))
        XCTAssertEqual(c["minZones"] as? Int, HeatConstants.minZones)
        XCTAssertEqual(c["maxZones"] as? Int, HeatConstants.maxZones)
        XCTAssertEqual(c["bucketUnknown"] as? Int, Int(HeatConstants.bucketUnknown))
        XCTAssertEqual(c["uplinkDomain"] as? String, HeatConstants.uplinkDomain)
    }

    func testZonesFixtureLoads() throws {
        let doc = try loadZones()
        XCTAssertEqual(doc.zoneCount, 32)
        XCTAssertEqual(doc.zones[0].stage, "Main Stage")
        XCTAssertEqual(doc.zones[1].stage, "Garden Stage")
        XCTAssertNil(doc.zones[2].stage)
    }

    func testZoneAttributionVectors() throws {
        let zones = try loadZones().zones
        let cases = try XCTUnwrap(try loadVectors()["zone_attribution"] as? [[String: Any]])
        XCTAssertFalse(cases.isEmpty)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let fix = try XCTUnwrap(c["fix"] as? [String: Any])
            let expected = try XCTUnwrap(c["expected"] as? [String: Any])
            let result = HeatZoneAttribution.attribute(
                zones: zones,
                lat: try XCTUnwrap(fix["lat"] as? Double),
                lon: try XCTUnwrap(fix["lon"] as? Double),
                accuracyM: try XCTUnwrap(fix["accuracyM"] as? NSNumber).doubleValue,
                fixTimestampSec: try XCTUnwrap(fix["fixTimestampSec"] as? NSNumber).doubleValue,
                nowSec: try XCTUnwrap(c["now_sec"] as? NSNumber).doubleValue
            )
            switch result {
            case let .success(zoneId):
                XCTAssertEqual(expected["ok"] as? Bool, true, name)
                XCTAssertEqual(expected["zoneId"] as? Int, zoneId, name)
            case let .failure(reason):
                XCTAssertEqual(expected["ok"] as? Bool, false, name)
                XCTAssertEqual(expected["reason"] as? String, reason.rawValue, name)
            }
        }
    }

    func testZoneCentersResolveToTheirZoneOrALowerNestedOne() throws {
        // Same property as heatmap.test.mjs after the closed-ring fix: nothing is trapped in zone 0.
        let zones = try loadZones().zones
        for zone in zones {
            let result = HeatZoneAttribution.attribute(
                zones: zones, lat: zone.center[1], lon: zone.center[0], accuracyM: 10, fixTimestampSec: 995, nowSec: 1_000
            )
            let id = try XCTUnwrap(try? result.get(), zone.slug)
            XCTAssertLessThanOrEqual(id, zone.id, zone.slug)
        }
        XCTAssertEqual(
            HeatZoneAttribution.attribute(zones: zones, lat: 43.95, lon: 28.62, accuracyM: 10, fixTimestampSec: 995, nowSec: 1_000),
            .failure(.outsideZones)
        )
    }

    func testUplinkPreimageAndServerChecksMatchVectors() throws {
        let cases = try XCTUnwrap(try loadVectors()["uplink_verification"] as? [[String: Any]])
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let uplink = try JSONDecoder().decode(
                CrowdUplink.self, from: JSONSerialization.data(withJSONObject: try XCTUnwrap(c["uplink"]))
            )
            let expected = try XCTUnwrap(c["expected"] as? [String: Any])
            XCTAssertEqual(MockHeatmapSyncService.verify(uplink, zoneCount: 32, nowSec: try u64(c["now_sec"])),
                           expected["reason"] as? String, name)
            if let preimageHex = c["preimage_hex"] as? String {
                let preimage = HeatmapCodec.uplinkSignedBytes(
                    zoneId: UInt8(uplink.zoneId), level: UInt8(uplink.level),
                    peopleRangeBucket: UInt8(uplink.peopleRangeBucket), windowEnd: uplink.windowEnd,
                    installPublicKey: try bytes(uplink.installPubkey)
                )
                XCTAssertEqual(preimage.count, 56, name)
                XCTAssertEqual(preimage.hexString, preimageHex, name)
            }
            // JSON field names round-trip exactly.
            let reencoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(uplink)) as? [String: Any])
            XCTAssertEqual(Set(reencoded.keys), Set(try XCTUnwrap(c["uplink"] as? [String: Any]).keys), name)
        }
    }

    func testRateLimitVector() throws {
        let rl = try XCTUnwrap(try loadVectors()["rate_limit_check"] as? [String: Any])
        XCTAssertFalse(HeatmapUplinkRules.canUpload(lastUploadAt: try u64(rl["first_accepted_at"]), nowSec: try u64(rl["second_attempt_at"])))
        XCTAssertTrue(HeatmapUplinkRules.canUpload(lastUploadAt: try u64(rl["first_accepted_at"]), nowSec: try u64(rl["first_accepted_at"]) + 60))
        // Symmetric: a last upload "in the future" (clock moved back) also waits.
        XCTAssertFalse(HeatmapUplinkRules.canUpload(lastUploadAt: 1_000, nowSec: 941))
    }

    func testFrameVectorsDecodeByteForByte() throws {
        let v = try loadVectors()
        let store = try keyStore(v)
        let frames = try XCTUnwrap(v["frames"] as? [[String: Any]])
        XCTAssertEqual(frames.count, 4)
        for c in frames {
            let name = c["name"] as? String ?? "?"
            let raw = try bytes(c["frame_hex"])
            XCTAssertEqual(raw.count, c["frame_len"] as? Int, name)
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let snapshot = try HeatmapCodec.decode(rawFrame: raw, keyStore: store, nowSec: try u64(c["now_sec"])).get()
            XCTAssertEqual(Int(snapshot.keyId), e["keyId"] as? Int, name)
            XCTAssertEqual(e["kind"] as? Int, 6, name)
            XCTAssertEqual(e["payloadVer"] as? Int, 1, name)
            XCTAssertEqual(snapshot.msgId.hexString, e["msgId"] as? String, name)
            XCTAssertEqual(snapshot.srcId.hexString, e["srcId"] as? String, name)
            XCTAssertEqual(Int(snapshot.hopCount), e["hopCount"] as? Int, name)
            XCTAssertEqual(Int(snapshot.maxHops), e["maxHops"] as? Int, name)
            XCTAssertEqual(snapshot.trace.map(\.hexString), e["trace"] as? [String], name)
            XCTAssertEqual(Int(snapshot.createdAt), e["createdAt"] as? Int, name)
            XCTAssertEqual(Int(snapshot.snapshotAt), e["snapshotAt"] as? Int, name)
            XCTAssertEqual(Int(snapshot.ttlSec), e["ttlSec"] as? Int, name)
            XCTAssertEqual(snapshot.zoneCount, e["zoneCount"] as? Int, name)
            XCTAssertEqual(snapshot.levels, try levels(e["levels"]), name)
            if let payloadHex = c["payload_hex"] as? String {
                XCTAssertEqual(
                    HeatmapCodec.payload(keyId: snapshot.keyId, snapshotAt: snapshot.snapshotAt, levels: snapshot.levels)?.hexString,
                    payloadHex, name
                )
            }
            // SPEC §5 decode + re-encode is lossless, and the relay-pipeline entry point gives the same snapshot.
            let frame = try LinkUpFrame.decode(raw)
            XCTAssertEqual(try frame.encode(), raw, name)
            XCTAssertEqual(try HeatmapCodec.decode(frame: frame, keyStore: store).get(), snapshot, name)
        }
    }

    func testHttpExampleGoesThroughTheSameDecodePath() throws {
        let v = try loadVectors()
        let json = try JSONSerialization.data(withJSONObject: try XCTUnwrap(v["http_get_heatmap_example"]))
        let response = try JSONDecoder().decode(HeatmapResponse.self, from: json)
        let raw = try XCTUnwrap(response.frameData)
        XCTAssertEqual(raw.hexString, response.frameHex)
        XCTAssertEqual(Data(base64Encoded: response.frameB64), raw)
        let snapshot = try HeatmapCodec.decode(rawFrame: raw, keyStore: try keyStore(v), nowSec: UInt64(response.snapshotAt)).get()
        XCTAssertEqual(snapshot.snapshotAt, response.snapshotAt)
        XCTAssertEqual(snapshot.zoneCount, response.zoneCount)
        XCTAssertEqual(Int(snapshot.ttlSec), response.ttlSec)
        XCTAssertEqual(raw, try bytes(try frameCase(v, "nibiru_32_zones_hop0")["frame_hex"]))
    }

    func testDecodeErrorVectors() throws {
        let v = try loadVectors()
        let store = try keyStore(v)
        let cases = try XCTUnwrap(v["decode_errors"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 13)
        for c in cases {
            let name = c["name"] as? String ?? "?"
            let result = HeatmapCodec.decode(rawFrame: try bytes(c["frame_hex"]), keyStore: store, nowSec: try u64(c["now_sec"]))
            guard case let .failure(error) = result else {
                XCTFail("\(name) decoded")
                continue
            }
            XCTAssertEqual(error.rawValue, c["expected_reason"] as? String, name)
        }
    }

    func testBuiltFrameHasReferenceSignedBytesAndVerifies() throws {
        // CryptoKit Ed25519 signatures are randomized: compare the signed bytes, then verify.
        let v = try loadVectors()
        let store = try keyStore(v)
        let seed = try bytes(try orgKey(v)["seed_hex"])
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
        for name in ["nibiru_32_zones_hop0", "odd_5_zones_hop0"] {
            let raw = try bytes(try frameCase(v, name)["frame_hex"])
            let reference = try HeatmapCodec.decode(rawFrame: raw, keyStore: store).get()
            let built = try HeatmapCodec.makeFrame(
                keyId: 1, signingKey: key, snapshotAt: reference.snapshotAt, levels: reference.levels, msgId: reference.msgId
            )
            XCTAssertEqual(built.signedBytes(), try LinkUpFrame.decode(raw).signedBytes(), name)
            XCTAssertNoThrow(try HeatmapCodec.decode(rawFrame: try built.encode(), keyStore: store).get(), name)
        }
        XCTAssertNil(HeatmapCodec.payload(keyId: 0, snapshotAt: 1, levels: [1]), "key_id 0 is never built")
        XCTAssertNil(HeatmapCodec.packLevels([5]))
        XCTAssertNil(HeatmapCodec.packLevels([]))
        XCTAssertEqual(HeatmapCodec.packLevels([0, 1, 2]), Data([0x01, 0x2F]))
    }

    // MARK: - Client store (§5.5)

    func testClientStoreNewerOnlyFutureExpiredAndOrganizerOverride() throws {
        let v = try loadVectors()
        let store = try keyStore(v)
        let hop0 = try bytes(try frameCase(v, "nibiru_32_zones_hop0")["frame_hex"])
        let hop1 = try bytes(try frameCase(v, "nibiru_32_zones_hop1")["frame_hex"])
        let t0: UInt64 = 1_797_100_000
        var client = HeatmapClientStore()

        XCTAssertEqual(client.effectiveLevel(zoneId: 0, nowSec: t0).source, .unknown)
        guard case .applied = client.apply(rawFrame: hop0, keyStore: store, nowSec: t0 + 10) else {
            return XCTFail("hop0 not applied")
        }
        // The same snapshot relayed (hop 1) is not newer.
        guard case .notNewer = client.apply(rawFrame: hop1, keyStore: store, nowSec: t0 + 20) else {
            return XCTFail("relayed copy applied twice")
        }
        XCTAssertEqual(client.effectiveLevel(zoneId: 0, nowSec: t0 + 10), .init(level: 4, source: .heatmap, updatedAt: UInt32(t0)))
        XCTAssertEqual(client.effectiveLevel(zoneId: 2, nowSec: t0 + 10), .init(level: nil, source: .unknown, updatedAt: UInt32(t0)))
        XCTAssertEqual(client.effectiveLevel(zoneId: 40, nowSec: t0 + 10).source, .unknown)

        // A fresh local organizer STAGE_UPDATE wins on its zone for < 15 min.
        client.recordOrganizerStageLevel(zoneId: 1, level: 0, updatedAt: UInt32(t0 + 30))
        XCTAssertEqual(client.effectiveLevel(zoneId: 1, nowSec: t0 + 40), .init(level: 0, source: .organizer, updatedAt: UInt32(t0 + 30)))
        client.recordOrganizerStageLevel(zoneId: 1, level: 3, updatedAt: UInt32(t0 + 10))
        XCTAssertEqual(client.effectiveLevel(zoneId: 1, nowSec: t0 + 40).level, 0, "older organizer update ignored")

        // After the 300 s TTL the snapshot is expired while the organizer level (< 900 s) stays.
        XCTAssertEqual(client.effectiveLevel(zoneId: 0, nowSec: t0 + 301), .init(level: nil, source: .expired, updatedAt: UInt32(t0)))
        XCTAssertEqual(client.effectiveLevel(zoneId: 1, nowSec: t0 + 301).source, .organizer)
        XCTAssertEqual(client.effectiveLevel(zoneId: 1, nowSec: t0 + 30 + 900).source, .expired)

        // Future-dated or expired frames are rejected by the store.
        var fresh = HeatmapClientStore()
        XCTAssertEqual(fresh.apply(rawFrame: hop0, keyStore: store, nowSec: t0 - 61), .rejected(.futureTimestamp))
        XCTAssertEqual(fresh.apply(rawFrame: hop0, keyStore: store, nowSec: t0 + 301), .rejected(.expired))
        XCTAssertNil(fresh.latestSnapshot)
    }

    func testOrganizerLevelFromTheFutureBeyondSkewIsIgnored() {
        var client = HeatmapClientStore()
        client.recordOrganizerStageLevel(zoneId: 0, level: 4, updatedAt: 2_000)
        XCTAssertEqual(client.effectiveLevel(zoneId: 0, nowSec: 1_939).source, .unknown)
        XCTAssertEqual(client.effectiveLevel(zoneId: 0, nowSec: 1_940).source, .organizer)
    }

    // MARK: - Relay pipeline (§5.5: verify before dedup / relay)

    @MainActor
    func testRelayEngineVerifiesDeliversAndRelaysHeatmap() throws {
        let v = try loadVectors()
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones())
        let t0: UInt32 = 1_797_100_000
        let hop0 = try bytes(try frameCase(v, "nibiru_32_zones_hop0")["frame_hex"])

        let outcome = app.handleIncomingRawFrame(hop0, now: t0 + 10)
        XCTAssertTrue(outcome.relayed)
        XCTAssertNotNil(outcome.deliveredFrame)
        let relayed = try XCTUnwrap(app.relayEngine.queuedFrames.map(\.frame).first { $0.broadcastPayload?.kind == .heatmap })
        XCTAssertEqual(relayed.hopCount, 1)
        XCTAssertEqual(try HeatmapCodec.decode(frame: relayed, keyStore: app.keyStore).get().levels.count, 32)

        XCTAssertEqual(app.heatmapZoneLevels.count, 32)
        XCTAssertEqual(app.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: 4, source: .heatmap))
        XCTAssertEqual(app.heatmapZoneLevels[1].level, 2)
        XCTAssertEqual(app.heatmapZoneLevels[7].level, 1)
        XCTAssertEqual(app.heatmapZoneLevels[2], HeatmapZoneLevel(id: 2, level: nil, source: .unknown))
        XCTAssertEqual(app.heatmapUpdatedAt, Date(timeIntervalSince1970: TimeInterval(t0)))

        // Same frame again: dedup.
        XCTAssertEqual(app.handleIncomingRawFrame(hop0, now: t0 + 11), .drop(.duplicate))
    }

    @MainActor
    func testRelayEngineDropsBadHeatmapFramesBeforeDedup() throws {
        let v = try loadVectors()
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones())
        let t0: UInt32 = 1_797_100_000
        let errors = try XCTUnwrap(v["decode_errors"] as? [[String: Any]])
        func frame(_ name: String) throws -> Data {
            try bytes(try XCTUnwrap(errors.first { $0["name"] as? String == name })["frame_hex"])
        }
        XCTAssertEqual(app.handleIncomingRawFrame(try frame("tampered_signature_byte"), now: t0 + 10), .drop(.badSignature))
        XCTAssertEqual(app.handleIncomingRawFrame(try frame("key_id_zero_self_signed_forbidden"), now: t0 + 10), .drop(.broadcastKind))
        XCTAssertEqual(app.handleIncomingRawFrame(try frame("unknown_key_id_2"), now: t0 + 10), .drop(.unknownKey))
        XCTAssertEqual(app.handleIncomingRawFrame(try frame("invalid_nibble_value_5"), now: t0 + 10), .drop(.payloadLen))
        XCTAssertEqual(app.handleIncomingRawFrame(try frame("ttl_exceeds_300s_cap"), now: t0 + 10), .drop(.ttl))
        XCTAssertTrue(app.relayEngine.queuedFrames.isEmpty)
        XCTAssertTrue(app.heatmapZoneLevels.allSatisfy { $0.level == nil })
        // The valid frame (same msg_id as the bad ones) is still accepted: nothing was deduped.
        XCTAssertTrue(app.handleIncomingRawFrame(try bytes(try frameCase(v, "nibiru_32_zones_hop0")["frame_hex"]), now: t0 + 10).relayed)
    }

    // MARK: - AppState wiring

    @MainActor
    func testShareCrowdDataDefaultsOffAndPersists() {
        let defaults = freshDefaults()
        let app = makeApp(defaults: defaults)
        XCTAssertFalse(app.shareCrowdData)
        XCTAssertTrue(app.showsHeatmapLayer)
        app.shareCrowdData = true
        app.showsHeatmapLayer = false
        let relaunched = makeApp(defaults: defaults)
        XCTAssertTrue(relaunched.shareCrowdData)
        XCTAssertFalse(relaunched.showsHeatmapLayer)
        // UPLINK-IOS: the crowd server exists (CloudBackend), but consent is still the gate for both requests.
        XCTAssertFalse(HeatmapSyncSettings.isEnabled(shareCrowdData: false, isConfigured: true))
        XCTAssertTrue(HeatmapSyncSettings.isEnabled(shareCrowdData: true, isConfigured: true))
        XCTAssertFalse(HeatmapSyncSettings.isEnabled(shareCrowdData: true, isConfigured: false))
    }

    /// UPLINK-IOS: opted out (the default) means no `POST /crowd` **and** no `GET /heatmap`, even though the
    /// app now owns a real transport; opting in turns both on.
    @MainActor
    func testCrowdServerIsSilentUntilTheUserOptsIn() async throws {
        let t0: UInt64 = 1_797_100_000
        let mock = MockHeatmapSyncService(now: { t0 })
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones(), sync: mock)

        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0)))
        app.refreshHeatmap(now: Date(timeIntervalSince1970: TimeInterval(t0 + 2)))
        XCTAssertEqual(mock.fetchCount, 0, "sharing is off by default")
        XCTAssertTrue(mock.acceptedUplinks.isEmpty)

        app.shareCrowdData = true
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 4)))
        XCTAssertEqual(mock.fetchCount, 1, "opted in → GET /heatmap")
        XCTAssertTrue(mock.acceptedUplinks.isEmpty, "still no crowd reading / fix to report")

        app.shareCrowdData = false
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 200)))
        XCTAssertEqual(mock.fetchCount, 1, "opting out stops GET /heatmap again")
    }

    @MainActor
    func testFreshOrganizerStageUpdateWinsOnStageZone() throws {
        let v = try loadVectors()
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones())
        let t0: UInt64 = 1_797_100_000
        app.applyHeatmapFrame(try bytes(try frameCase(v, "nibiru_32_zones_hop0")["frame_hex"]), nowSec: t0 + 10)
        XCTAssertEqual(app.heatmapZoneLevels[0].level, 4)

        app.stages = [StageUpdateRecord(stage: "Main Stage", act: "Headliner", crowd: 1, updatedAt: UInt32(t0 + 20))]
        app.refreshHeatmap(now: Date(timeIntervalSince1970: TimeInterval(t0 + 30)))
        XCTAssertEqual(app.heatmapZoneLevels[0], HeatmapZoneLevel(id: 0, level: 1, source: .organizer))
        XCTAssertEqual(app.heatmapZoneLevels[1], HeatmapZoneLevel(id: 1, level: 2, source: .heatmap))
        XCTAssertEqual(app.heatmapUpdatedAt, Date(timeIntervalSince1970: TimeInterval(t0 + 20)))
    }

    @MainActor
    func testGetHeatmapIsVerifiedAppliedAndQueuedForBLE() async throws {
        let v = try loadVectors()
        let t0: UInt64 = 1_797_100_000
        let mock = MockHeatmapSyncService(now: { t0 + 10 })
        let json = try JSONSerialization.data(withJSONObject: try XCTUnwrap(v["http_get_heatmap_example"]))
        mock.heatmapResponse = try JSONDecoder().decode(HeatmapResponse.self, from: json)
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones(), sync: mock)
        // UPLINK-IOS: GET /heatmap is gated on the same opt-in as POST /crowd.
        app.shareCrowdData = true

        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 10)))
        XCTAssertEqual(mock.fetchCount, 1)
        XCTAssertTrue(mock.acceptedUplinks.isEmpty, "no crowd reading / fix to report yet")
        XCTAssertEqual(app.heatmapZoneLevels[0].level, 4)
        let queued = try XCTUnwrap(app.relayEngine.queuedFrames.map(\.frame).first { $0.broadcastPayload?.kind == .heatmap })
        XCTAssertEqual(queued.hopCount, 0)
        XCTAssertEqual(try queued.encode(), mock.heatmapResponse?.frameData, "injected unchanged")

        // Next GET only after the 90 s re-emit period; the same snapshot is not queued twice.
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 50)))
        XCTAssertEqual(mock.fetchCount, 1)
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 + 100)))
        XCTAssertEqual(mock.fetchCount, 2)
        XCTAssertEqual(app.relayEngine.queuedFrames.filter { $0.frame.broadcastPayload?.kind == .heatmap }.count, 1)

        // Over BLE the same frame is now a duplicate.
        let raw = try XCTUnwrap(mock.heatmapResponse?.frameData)
        XCTAssertEqual(app.handleIncomingRawFrame(raw, now: UInt32(t0 + 101)), .drop(.duplicate))
    }

    @MainActor
    func testGetHeatmapReemitWindowIsSymmetricAfterClockGoesBack() async throws {
        let t0: UInt64 = 1_797_100_000
        let mock = MockHeatmapSyncService(now: { t0 })
        let app = makeApp(defaults: freshDefaults(), zones: try loadZones(), sync: mock)
        app.shareCrowdData = true // UPLINK-IOS: GET /heatmap needs the opt-in

        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0)))
        XCTAssertEqual(mock.fetchCount, 1)
        // Clock set back by less than the re-emit period: still inside the window.
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 - 60)))
        XCTAssertEqual(mock.fetchCount, 1)
        // Clock set back by more than the period: fetch now instead of waiting for the clock to catch up.
        await app.runHeatmapSync(now: Date(timeIntervalSince1970: TimeInterval(t0 - 600)))
        XCTAssertEqual(mock.fetchCount, 2)
    }

    @MainActor
    func testUplinkPlanNeedsEveryCondition() throws {
        let zones = try loadZones().zones
        let now: UInt64 = 1_797_100_000
        let crowd = CrowdDisplay.make(estimate: 120, foregroundSec: 60) // range → bucket from its midpoint
        let mainStage = HeatmapUplinkRules.Fix(lat: 43.96585, lon: 28.64305, accuracyM: 12, timestampSec: Double(now - 15))
        func plan(
            sharing: Bool = true, crowd: CrowdDisplay = crowd, level: Int? = 3,
            fix: HeatmapUplinkRules.Fix? = mainStage, last: UInt64? = nil
        ) -> Result<HeatmapUplinkRules.Plan, HeatmapUplinkRules.Blocked> {
            HeatmapUplinkRules.plan(sharingEnabled: sharing, crowd: crowd, crowdLevel: level, fix: fix,
                                    zones: zones, lastUploadAt: last, nowSec: now)
        }

        guard case let .range(_, low, high, _) = crowd else { return XCTFail("expected a range") }
        let expectedBucket = HeatmapUplinkRules.level(forPeople: Double(low + high) / 2)
        XCTAssertEqual(try plan().get(), HeatmapUplinkRules.Plan(
            zoneId: 0, level: 3, peopleRangeBucket: try XCTUnwrap(expectedBucket), windowEnd: UInt32(now)
        ))
        XCTAssertEqual(plan(sharing: false), .failure(.sharingOff))
        XCTAssertEqual(plan(crowd: .insufficient(devices: 3)), .failure(.noCrowdReading))
        XCTAssertEqual(plan(level: nil), .failure(.noCrowdReading))
        XCTAssertEqual(plan(fix: nil), .failure(.noFix))
        XCTAssertEqual(plan(last: now - 59), .failure(.rateLimited))
        XCTAssertNoThrow(try plan(last: now - 60).get())
        XCTAssertEqual(plan(fix: .init(lat: 43.96585, lon: 28.64305, accuracyM: 12, timestampSec: Double(now - 121))), .failure(.staleFix))
        XCTAssertEqual(plan(fix: .init(lat: 43.96585, lon: 28.64305, accuracyM: 31, timestampSec: Double(now - 5))), .failure(.lowAccuracy))
        XCTAssertEqual(plan(fix: .init(lat: 43.955, lon: 28.655, accuracyM: 8, timestampSec: Double(now - 5))), .failure(.outsideZones))

        XCTAssertEqual(HeatmapUplinkRules.peopleRangeBucket(for: .insufficient(devices: 0)), 255)
        XCTAssertEqual([0, 24.9, 25, 99, 100, 299, 300, 999, 1000].map { HeatmapUplinkRules.level(forPeople: $0) },
                       [0, 0, 1, 1, 2, 2, 3, 3, 4])
    }

    func testSignedUplinkIsAcceptedOnceThenRateLimited() async throws {
        let now: UInt64 = 1_797_100_000
        let mock = MockHeatmapSyncService(now: { now })
        let key = try Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x42, count: 32))
        let plan = HeatmapUplinkRules.Plan(zoneId: 5, level: 2, peopleRangeBucket: 2, windowEnd: UInt32(now - 10))
        let uplink = try CrowdUplink.signed(plan, key: key)
        XCTAssertEqual(uplink.installPubkey, key.publicKey.rawRepresentation.hexString)
        XCTAssertEqual(uplink.sig.count, 128)

        let first = try await mock.postCrowd(uplink)
        XCTAssertEqual(first, CrowdUplinkResponse(accepted: true))
        let second = try await mock.postCrowd(uplink)
        XCTAssertEqual(second, CrowdUplinkResponse(accepted: false, reason: "rate_limited"))
        XCTAssertEqual(mock.acceptedUplinks, [uplink])

        // No forbidden fields in the JSON body (HEAT.md §3.1).
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(uplink)) as? [String: Any])
        XCTAssertEqual(Set(body.keys), ["zone_id", "level", "people_range_bucket", "window_end", "install_pubkey", "sig"])
    }

    // MARK: - Helpers

    @MainActor
    private func makeApp(defaults: UserDefaults, zones: HeatZonesDocument? = nil, sync: HeatmapSyncService? = nil) -> AppState {
        AppState(
            userDefaults: defaults,
            dedupStorageURL: nil,
            messageHistoryStorageURL: nil,
            anonymousReportKeyStore: InMemoryAnonymousReportKeyStore(seed: Data(repeating: 0x21, count: 32)),
            heatmapSyncService: sync,
            heatZones: zones
        )
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "linkup.tests.heat2.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}
