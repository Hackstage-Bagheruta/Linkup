import CryptoKit
import Foundation
import XCTest
@testable import LinkUp

/// HEAT-GRID v2 (docs/spec/HEAT-GRID.md): replays every group of core/heatmap/traces/heatgrid_vectors.json against
/// `HeatGrid` (counts asserted, so a vector added to the file without a port fails here), then the iOS-only
/// surface: v2 frame verify, the 63-byte `POST /grid` preimage signed with the crowd key, the client store, the
/// response shape gate and the relay verify step.
final class HeatGridTests: XCTestCase {
    private static var repoRoot: URL {
        // #filePath = <repo>/ios/LinkUpTests/HeatGridTests.swift
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    }

    private func loadVectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/heatmap/traces/heatgrid_vectors.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func group(_ name: String) throws -> [[String: Any]] {
        try XCTUnwrap(try loadVectors()[name] as? [[String: Any]], name)
    }

    private func i64(_ v: Any?) throws -> Int64 { try XCTUnwrap(v as? NSNumber).int64Value }
    private func int(_ v: Any?) throws -> Int { try XCTUnwrap(v as? NSNumber).intValue }
    private func optInt(_ v: Any?) -> Int? { (v as? NSNumber)?.intValue }

    private func cells(_ input: [String: Any]) throws -> [HeatGrid.PayloadCell] {
        try XCTUnwrap(input["cells"] as? [[String: Any]]).map {
            HeatGrid.PayloadCell(cellId: try i64($0["cellId"]), level: optInt($0["level"]), reporterBucket: try int($0["reporterBucket"]))
        }
    }

    private func aggregated(_ e: [String: Any]) throws -> HeatGrid.AggregatedCell {
        HeatGrid.AggregatedCell(
            cellId: try i64(e["cellId"]),
            status: try XCTUnwrap(HeatGrid.Status(rawValue: try XCTUnwrap(e["status"] as? String))),
            level: optInt(e["level"]),
            reporters: try int(e["reporters"]),
            reporterBucket: optInt(e["reporterBucket"]),
            inlierCount: try int(e["inlierCount"]),
            rejectedCount: try int(e["rejectedCount"]),
            organizer: try XCTUnwrap(e["organizer"] as? Bool)
        )
    }

    // MARK: - Vector replay

    func testConstantsMatchVectors() throws {
        let c = try XCTUnwrap(try loadVectors()["constants"] as? [String: Any])
        XCTAssertEqual(try int(c["payloadVersion"]), HeatGrid.payloadVersion)
        XCTAssertEqual(try i64(c["microDegPerCell"]), HeatGrid.microDegPerCell)
        XCTAssertEqual(try i64(c["latCellMin"]), HeatGrid.latCellMin)
        XCTAssertEqual(try i64(c["latCellMax"]), HeatGrid.latCellMax)
        XCTAssertEqual(try i64(c["lonCellMin"]), HeatGrid.lonCellMin)
        XCTAssertEqual(try i64(c["lonCellMax"]), HeatGrid.lonCellMax)
        XCTAssertEqual(try i64(c["lonSpan"]), HeatGrid.lonSpan)
        XCTAssertEqual(try int(c["cellIdScheme"]), HeatGrid.cellIdScheme)
        XCTAssertEqual(try int(c["minReporters"]), HeatGrid.minReporters)
        XCTAssertEqual(try i64(c["windowSec"]), HeatGrid.windowSec)
        XCTAssertEqual(try i64(c["organizerFreshSec"]), HeatGrid.organizerFreshSec)
        XCTAssertEqual(try i64(c["organizerFutureSkewSec"]), HeatGrid.organizerFutureSkewSec)
        XCTAssertEqual(try int(c["maxCellsPerPayload"]), HeatGrid.maxCellsPerPayload)
        XCTAssertEqual(try int(c["payloadHeaderLen"]), HeatGrid.payloadHeaderLen)
        XCTAssertEqual(try int(c["cellRecordLen"]), HeatGrid.cellRecordLen)
        XCTAssertEqual(c["reporterBuckets"] as? [Int], HeatGrid.reporterBuckets)
    }

    func testCellSize() throws {
        let v = try loadVectors()
        let tol = try XCTUnwrap(v["float_tolerance"] as? Double)
        let sizes = try XCTUnwrap(v["cellSize"] as? [String: [String: Double]])
        XCTAssertEqual(sizes.count, 2)
        for (key, lat) in [("at_0_deg", 0.0), ("at_44_5_deg", 44.5)] {
            let got = HeatGrid.cellSizeMetersAt(latDeg: lat)
            XCTAssertEqual(got.latM, try XCTUnwrap(sizes[key]?["latM"]), accuracy: tol, key)
            XCTAssertEqual(got.lonM, try XCTUnwrap(sizes[key]?["lonM"]), accuracy: tol, key)
        }
    }

    func testCellVectors() throws {
        let cases = try group("cells")
        XCTAssertEqual(cases.count, 20)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let exp = try XCTUnwrap(v["expected"] as? [String: Any])
            let got = try HeatGrid.cellOf(latE6: try i64(v["latE6"]), lonE6: try i64(v["lonE6"]))
            XCTAssertEqual(got.latCell, try i64(exp["latCell"]), id)
            XCTAssertEqual(got.lonCell, try i64(exp["lonCell"]), id)
            XCTAssertEqual(got.cellId, try i64(exp["cellId"]), id)
            let back = try HeatGrid.unpackCell(got.cellId)
            XCTAssertEqual([back.latCell, back.lonCell], [got.latCell, got.lonCell], id)
        }
    }

    func testOutOfDomainVectors() throws {
        let cases = try group("outOfDomain")
        XCTAssertEqual(cases.count, 6)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            func number(_ any: Any?) throws -> Double {
                if (any as? String) == "NaN" { return .nan }
                return try XCTUnwrap(any as? NSNumber).doubleValue
            }
            XCTAssertThrowsError(try HeatGrid.cellOf(latE6: try number(v["latE6"]), lonE6: try number(v["lonE6"])), id) { error in
                XCTAssertEqual((error as? HeatGrid.GridError)?.message, v["error"] as? String, id)
            }
        }
    }

    func testEdgeEpsilonVectors() throws {
        let cases = try group("edgeEpsilon")
        XCTAssertEqual(cases.count, 3)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let a = try XCTUnwrap(v["a"] as? [String: Any])
            let b = try XCTUnwrap(v["b"] as? [String: Any])
            let ca = try HeatGrid.cellIdOf(latE6: try i64(a["latE6"]), lonE6: try i64(a["lonE6"]))
            let cb = try HeatGrid.cellIdOf(latE6: try i64(b["latE6"]), lonE6: try i64(b["lonE6"]))
            XCTAssertEqual(ca, try i64(a["cellId"]), id)
            XCTAssertEqual(cb, try i64(b["cellId"]), id)
            XCTAssertEqual(ca == cb, v["sameCell"] as? Bool, id)
        }
    }

    func testBboxVectors() throws {
        let v0 = try loadVectors()
        let tol = try XCTUnwrap(v0["float_tolerance"] as? Double)
        let cases = try group("bboxes")
        XCTAssertEqual(cases.count, 6)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let exp = try XCTUnwrap(v["expected"] as? [String: Any])
            let cellId = try i64(v["cellId"])
            let box = try HeatGrid.cellBbox(cellId)
            XCTAssertEqual(box.minLatE6, try i64(exp["minLatE6"]), id)
            XCTAssertEqual(box.maxLatE6, try i64(exp["maxLatE6"]), id)
            XCTAssertEqual(box.minLonE6, try i64(exp["minLonE6"]), id)
            XCTAssertEqual(box.maxLonE6, try i64(exp["maxLonE6"]), id)
            XCTAssertEqual(box.centerLat, try XCTUnwrap(exp["centerLat"] as? Double), accuracy: tol, id)
            XCTAssertEqual(box.centerLon, try XCTUnwrap(exp["centerLon"] as? Double), accuracy: tol, id)
            // The max edge is the next cell or the excluded edge of the world, never this box.
            func edge(lat: Int64, lon: Int64, step: Int64) -> String {
                guard let probe = try? HeatGrid.cellIdOf(latE6: lat, lonE6: lon) else { return "edge_of_world" }
                if probe == cellId { return "overlap" }
                return probe == cellId + step ? "next_cell" : "not_adjacent"
            }
            XCTAssertEqual(edge(lat: box.maxLatE6, lon: box.minLonE6, step: HeatGrid.lonSpan), exp["latEdge"] as? String, id)
            XCTAssertEqual(edge(lat: box.minLatE6, lon: box.maxLonE6, step: 1), exp["lonEdge"] as? String, id)
            XCTAssertEqual(try? HeatGrid.cellIdOf(latE6: box.minLatE6, lonE6: box.minLonE6), cellId, id)
            XCTAssertEqual(exp["minCornerInside"] as? Bool, true, id)
            XCTAssertEqual(exp["halfOpen"] as? Bool, true, id)
        }
    }

    func testAggregationVectors() throws {
        let cases = try group("aggregation")
        XCTAssertEqual(cases.count, 10)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let reports = try XCTUnwrap(v["reports"] as? [[String: Any]]).map { r in
                HeatGrid.Report(
                    latE6: try i64(r["latE6"]), lonE6: try i64(r["lonE6"]), level: try int(r["level"]),
                    installPubkey: try XCTUnwrap(r["installPubkey"] as? String), windowEnd: try i64(r["windowEnd"]),
                    receivedAt: (r["receivedAt"] as? NSNumber)?.int64Value ?? 0, ipPrefix: r["ipPrefix"] as? String
                )
            }
            let organizer = try XCTUnwrap(v["organizer"] as? [[String: Any]]).map {
                HeatGrid.OrganizerLevel(cellId: try i64($0["cellId"]), level: try int($0["level"]), updatedAt: try i64($0["updatedAt"]))
            }
            let expected = try XCTUnwrap(v["expected"] as? [[String: Any]]).map(aggregated)
            XCTAssertEqual(HeatGrid.aggregateCells(reports, now: try i64(v["now"]), organizer: organizer), expected, id)
        }
    }

    func testLookupVectors() throws {
        let cases = try group("lookup")
        XCTAssertEqual(cases.count, 3)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let exp = try XCTUnwrap(v["expected"] as? [String: Any])
            let agg = try XCTUnwrap((v["aggregation"] as? [String: Any])?["cells"] as? [[String: Any]]).map(aggregated)
            let got = HeatGrid.lookupCell(agg, cellId: try i64(v["cellId"]))
            XCTAssertEqual(got.status.rawValue, exp["status"] as? String, id)
            XCTAssertEqual(got.level, optInt(exp["level"]), id)
            XCTAssertEqual(got.reporters, try int(exp["reporters"]), id)
            XCTAssertEqual(got.reporterBucket, optInt(exp["reporterBucket"]), id)
        }
    }

    func testPayloadVectors() throws {
        let cases = try group("payloads")
        XCTAssertEqual(cases.count, 3)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            let exp = try XCTUnwrap(v["expected"] as? [String: Any])
            let encoded = try HeatGrid.encodeGridPayload(
                cells: try cells(input), keyId: try int(input["keyId"]), snapshotAt: try i64(input["snapshotAt"])
            )
            XCTAssertEqual(encoded.hexString, exp["hex"] as? String, id)
            XCTAssertEqual(encoded.count, try int(exp["byteLength"]), id)
            let decodedExp = try XCTUnwrap(exp["decoded"] as? [String: Any])
            let decoded = try HeatGrid.decodeGridPayload(try XCTUnwrap(Data(hexString: try XCTUnwrap(exp["hex"] as? String)))).get()
            XCTAssertEqual(decoded.keyId, try int(decodedExp["keyId"]), id)
            XCTAssertEqual(Int64(decoded.snapshotAt), try i64(decodedExp["snapshotAt"]), id)
            XCTAssertEqual(decoded.cells, try cells(decodedExp), id)
        }
    }

    func testPayloadRejectVectors() throws {
        let cases = try group("payloadRejects")
        XCTAssertEqual(cases.count, 12)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let exp = try XCTUnwrap(v["expected"] as? [String: Any])
            XCTAssertEqual(exp["ok"] as? Bool, false, id)
            let raw = try XCTUnwrap(Data(hexString: try XCTUnwrap(v["payloadHex"] as? String)))
            switch HeatGrid.decodeGridPayload(raw) {
            case .success: XCTFail("\(id): accepted")
            case let .failure(reason): XCTAssertEqual(reason.rawValue, exp["reason"] as? String, id)
            }
        }
    }

    func testEncodeRejectVectors() throws {
        let cases = try group("encodeRejects")
        XCTAssertEqual(cases.count, 8)
        for v in cases {
            let id = v["id"] as? String ?? "?"
            let input = try XCTUnwrap(v["input"] as? [String: Any])
            XCTAssertThrowsError(try HeatGrid.encodeGridPayload(
                cells: try cells(input), keyId: try int(input["keyId"]), snapshotAt: try i64(input["snapshotAt"])
            ), id) { error in
                XCTAssertEqual((error as? HeatGrid.GridError)?.message, v["error"] as? String, id)
            }
        }
    }

    // MARK: - POST /grid preimage + crowd key

    func testGridPreimageIsThe63ByteV2Layout() throws {
        let pk = Data((0..<32).map { UInt8($0) })
        let bytes = try HeatGridUplinkPreimage.signedBytes(
            cellId: 239_070_057_917, level: 3, peopleBucket: 2, windowEnd: 1_797_126_000, installPublicKey: pk
        )
        // Same bytes as server/heatmap/server.mjs gridUplinkSignedBytes (cross-checked by the swiftc harness).
        XCTAssertEqual(bytes.count, 63)
        XCTAssertEqual(String(data: bytes.prefix(17), encoding: .ascii), "linkup-heat-up-v2")
        XCTAssertEqual(bytes.subdata(in: 17..<25).hexString, "00000037a9af95bd")
        XCTAssertEqual(bytes[25], 3)
        XCTAssertEqual(bytes[26], 2)
        XCTAssertEqual(bytes.subdata(in: 27..<31).hexString, "6b1df770")
        XCTAssertEqual(bytes.suffix(32), pk)
        XCTAssertThrowsError(try HeatGridUplinkPreimage.signedBytes(cellId: 1 << 40, level: 1, peopleBucket: 0, windowEnd: 1, installPublicKey: pk))
        XCTAssertThrowsError(try HeatGridUplinkPreimage.signedBytes(cellId: 1, level: 5, peopleBucket: 0, windowEnd: 1, installPublicKey: pk))
        XCTAssertThrowsError(try HeatGridUplinkPreimage.signedBytes(cellId: 1, level: 1, peopleBucket: 8, windowEnd: 1, installPublicKey: pk))
        XCTAssertNoThrow(try HeatGridUplinkPreimage.signedBytes(cellId: 1, level: 1, peopleBucket: 255, windowEnd: 1, installPublicKey: pk))
    }

    func testGridUplinkIsSignedWithTheCrowdKeyNotTheReportKey() throws {
        let reportKey = Curve25519.Signing.PrivateKey()
        let crowdKey = CrowdKey.signingKey(fromReportKey: reportKey)
        let plan = HeatGridUplinkRules.Plan(cellId: 239_070_057_917, level: 4, peopleBucket: 1, windowEnd: 1_797_126_000)
        let uplink = try GridUplink.signed(plan, key: crowdKey)
        let pk = try XCTUnwrap(Data(hexString: uplink.installPubkey))
        XCTAssertEqual(pk, crowdKey.publicKey.rawRepresentation)
        XCTAssertNotEqual(pk, reportKey.publicKey.rawRepresentation)
        let preimage = try HeatGridUplinkPreimage.signedBytes(
            cellId: plan.cellId, level: 4, peopleBucket: 1, windowEnd: 1_797_126_000, installPublicKey: pk
        )
        let sig = try XCTUnwrap(Data(hexString: uplink.sig))
        XCTAssertTrue(crowdKey.publicKey.isValidSignature(sig, for: preimage))
        XCTAssertFalse(reportKey.publicKey.isValidSignature(sig, for: preimage))
        XCTAssertNil(MockHeatmapSyncService.verifyGrid(uplink, nowSec: 1_797_126_010))
        // JSON body: exactly the §4.1 fields.
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(uplink)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["cell_id", "level", "people_bucket", "window_end", "install_pubkey", "sig"])
        XCTAssertEqual((json["cell_id"] as? NSNumber)?.int64Value, 239_070_057_917)
    }

    func testGridUplinkGatesMatchCrowdV1() {
        let crowd = CrowdDisplay.range(devices: 40, low: 30, high: 60, text: "About 30–60 people around")
        let now: UInt64 = 1_000
        let good = HeatmapUplinkRules.Fix(lat: 44.476798, lon: 26.062843, accuracyM: 20, timestampSec: 990)
        func plan(sharing: Bool = true, crowd: CrowdDisplay = crowd, level: Int? = 2,
                  fix: HeatmapUplinkRules.Fix? = good, last: UInt64? = nil) -> Result<HeatGridUplinkRules.Plan, HeatGridUplinkRules.Blocked> {
            HeatGridUplinkRules.plan(sharingEnabled: sharing, crowd: crowd, crowdLevel: level, fix: fix, lastUploadAt: last, nowSec: now)
        }
        guard case let .success(p) = plan() else { return XCTFail("eligible fix refused") }
        // Any venue: Halo is outside every Nibiru zone and still gets its own cell.
        XCTAssertEqual(p.cellId, 239_070_057_917)
        XCTAssertEqual(p.level, 2)
        XCTAssertEqual(p.windowEnd, 1_000)
        XCTAssertEqual(plan(sharing: false), .failure(.sharingOff))
        XCTAssertEqual(plan(crowd: .insufficient(devices: 2)), .failure(.noCrowdReading))
        XCTAssertEqual(plan(level: nil), .failure(.noCrowdReading))
        XCTAssertEqual(plan(fix: nil), .failure(.noFix))
        XCTAssertEqual(plan(last: 970), .failure(.rateLimited))
        if case .failure = plan(last: 940) { XCTFail("60 s floor reached") }
        XCTAssertEqual(plan(fix: .init(lat: 44.47, lon: 26.06, accuracyM: 20, timestampSec: 879)), .failure(.staleFix))
        XCTAssertEqual(plan(fix: .init(lat: 44.47, lon: 26.06, accuracyM: 31, timestampSec: 990)), .failure(.lowAccuracy))
        XCTAssertEqual(plan(fix: .init(lat: 44.47, lon: 26.06, accuracyM: 0, timestampSec: 990)), .failure(.lowAccuracy))
        XCTAssertEqual(plan(fix: .init(lat: 90, lon: 26.06, accuracyM: 10, timestampSec: 990)), .failure(.outsideDomain))
    }

    // MARK: - v2 frames (BLE + GET /grid)

    private let orgSeed = Data((0..<32).map { UInt8(0x40 + $0) })
    private let snapshotAt: UInt32 = 1_797_126_000

    private func orgKey() throws -> Curve25519.Signing.PrivateKey {
        try Curve25519.Signing.PrivateKey(rawRepresentation: orgSeed)
    }

    private func store() throws -> OrganizerKeyStore {
        try OrganizerKeyStore(keys: [OrganizerKey(keyId: 1, publicKey: try orgKey().publicKey.rawRepresentation, label: "Grid test")])
    }

    /// A hop-0 v2 frame signed like server.mjs `buildGridFrame` (v1 BCAST envelope around a v2 payload).
    private func gridFrame(
        payload: Data? = nil,
        createdAt: UInt32? = nil,
        cells: [HeatGrid.PayloadCell] = [HeatGrid.PayloadCell(cellId: 239_070_057_917, level: 3, reporterBucket: 2)]
    ) throws -> LinkUpFrame {
        let key = try orgKey()
        let body = try payload ?? HeatGrid.encodeGridPayload(cells: cells, keyId: 1, snapshotAt: Int64(snapshotAt))
        let msgId = IssueReportCodec.randomMsgId()
        func frame(_ signature: Data?) -> LinkUpFrame {
            LinkUpFrame(
                type: .bcast, hopCount: 0, maxHops: HeatConstants.maxHops,
                msgId: msgId, createdAt: createdAt ?? snapshotAt, ttlSec: HeatConstants.ttlSec,
                srcId: IssueReportCodec.sourceId(for: key.publicKey.rawRepresentation), dstId: BLEConstants.broadcastId,
                payload: body, signature: signature
            )
        }
        return frame(try key.signature(for: frame(nil).signedBytes()))
    }

    func testGridFrameVerifiesAndDecodes() throws {
        let raw = try gridFrame().encode()
        let snapshot = try HeatGridCodec.decode(rawFrame: raw, keyStore: try store(), nowSec: UInt64(snapshotAt) + 10).get()
        XCTAssertEqual(snapshot.snapshotAt, snapshotAt)
        XCTAssertEqual(snapshot.cells, [HeatGrid.PayloadCell(cellId: 239_070_057_917, level: 3, reporterBucket: 2)])
        XCTAssertEqual(snapshot.expiresAt, UInt64(snapshotAt) + 300)
        // The decoded frame passes the generic §5 decoder too (BLE relay path).
        XCTAssertNoThrow(try LinkUpFrame.decode(raw))
    }

    func testGridFrameRejections() throws {
        let s = try store()
        let now = UInt64(snapshotAt) + 10
        var tampered = [UInt8](try gridFrame().encode())
        tampered[tampered.count - 1] ^= 0x01
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: Data(tampered), keyStore: s, nowSec: now).failureValue, .frame(.badSignature))
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: try gridFrame().encode(), keyStore: try OrganizerKeyStore(), nowSec: now).failureValue,
                       .frame(.unknownKeyId))
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: try gridFrame().encode(), keyStore: s, nowSec: UInt64(snapshotAt) + 301).failureValue,
                       .frame(.expired))
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: try gridFrame().encode(), keyStore: s, nowSec: UInt64(snapshotAt) - 61).failureValue,
                       .frame(.futureTimestamp))
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: try gridFrame(createdAt: snapshotAt + 1).encode(), keyStore: s, nowSec: now).failureValue,
                       .frame(.timestampMismatch))
        // A v1 payload is never reinterpreted as a grid, and a v2 payload never as zones.
        let v1 = try XCTUnwrap(HeatmapCodec.payload(keyId: 1, snapshotAt: snapshotAt, levels: Array(repeating: 2, count: 32)))
        XCTAssertEqual(HeatGridCodec.decode(rawFrame: try gridFrame(payload: v1).encode(), keyStore: s, nowSec: now).failureValue,
                       .payload(.wrongVersion))
        XCTAssertEqual(HeatmapCodec.decode(rawFrame: try gridFrame().encode(), keyStore: s, nowSec: now).failureValue, .badPayloadVer)
    }

    func testClientStoreKeepsOnlyNewerUnexpiredSnapshots() throws {
        let s = try store()
        var grid = HeatGridClientStore()
        let first = try gridFrame().encode()
        guard case .applied = grid.apply(rawFrame: first, keyStore: s, nowSec: UInt64(snapshotAt) + 5) else {
            return XCTFail("fresh frame not applied")
        }
        guard case .notNewer = grid.apply(rawFrame: try gridFrame().encode(), keyStore: s, nowSec: UInt64(snapshotAt) + 6) else {
            return XCTFail("same snapshot applied twice")
        }
        XCTAssertNotNil(grid.current(nowSec: UInt64(snapshotAt) + 300))
        XCTAssertNil(grid.current(nowSec: UInt64(snapshotAt) + 301), "expired snapshots are not drawn")
    }

    func testResponseShapeGateAndAgreement() throws {
        let raw = try gridFrame().encode()
        let body: [String: Any] = [
            "version": 2, "snapshot_at": Int(snapshotAt), "ttl_sec": 300, "reemit_sec": 90, "cell_count": 1,
            "frame_hex": raw.hexString, "frame_b64": raw.base64EncodedString(),
        ]
        let parsed = try XCTUnwrap(HeatGridResponse.parse(try JSONSerialization.data(withJSONObject: body)))
        let s = try store()
        XCTAssertNotNil(parsed.verifiedSnapshot(keyStore: s, nowSec: UInt64(snapshotAt) + 10))
        let lying = HeatGridResponse(version: 2, snapshotAt: snapshotAt + 1, ttlSec: 300, reemitSec: 90, cellCount: 1, frameHex: raw.hexString)
        XCTAssertNil(lying.verifiedSnapshot(keyStore: s, nowSec: UInt64(snapshotAt) + 10))
        let wrongCount = HeatGridResponse(version: 2, snapshotAt: snapshotAt, ttlSec: 300, reemitSec: 90, cellCount: 2, frameHex: raw.hexString)
        XCTAssertNil(wrongCount.verifiedSnapshot(keyStore: s, nowSec: UInt64(snapshotAt) + 10))

        func parse(_ json: String) -> HeatGridResponse? { HeatGridResponse.parse(Data(json.utf8)) }
        XCTAssertNil(parse(#"{"version":1,"cell_count":1}"#), "v1 body")
        XCTAssertNil(parse(#"{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1}"#), "no frame")
        XCTAssertNil(parse(#"{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1,"frame_hex":"abc"}"#), "odd hex")
        XCTAssertNil(parse(#"{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":1,"frame_hex":"zz"}"#), "non-hex")
        XCTAssertNil(parse(#"{"version":2,"snapshot_at":1,"ttl_sec":300,"reemit_sec":90,"cell_count":0,"frame_hex":"00"}"#), "zero cells")
        XCTAssertNil(parse("<html>404</html>"), "not json")
    }

    func testRelayVerifyStepAcceptsV2AndRejectsForgedV2() throws {
        let s = try store()
        let engine = RelayEngine(ownId: Data(repeating: 0x11, count: 8), keyStore: s)
        let now = UInt64(snapshotAt) + 10
        if case let .drop(reason) = engine.receive(rawFrame: try gridFrame().encode(), now: now) {
            XCTFail("verified v2 frame dropped by the relay verify step: \(reason)")
        }
        let other = try OrganizerKeyStore(keys: [
            OrganizerKey(keyId: 1, publicKey: Curve25519.Signing.PrivateKey().publicKey.rawRepresentation, label: "x"),
        ])
        let strict = RelayEngine(ownId: Data(repeating: 0x11, count: 8), keyStore: other)
        XCTAssertEqual(strict.receive(rawFrame: try gridFrame().encode(), now: now), .drop(.organizerSource),
                       "a v2 frame not bound to the organizer key must not be relayed")
    }
}

private extension Result {
    var failureValue: Failure? {
        if case let .failure(e) = self { return e }
        return nil
    }
}
