import Foundation
import XCTest
@testable import LinkUp

/// LOC-FUSE (docs/spec/LOC-FUSE.md, core task 53563268): replays `core/radar/traces/fuse_vectors.json`
/// against the Swift port (`LocFuse.fuse`, `LocFuse.peerFix`, `LocFuse.plotFused` = `plotR6Fused`).
///
/// Every `fuse` case and every `integration` case is replayed at the vectors' `float_tolerance` (1e-6);
/// method names and the `conflict` flag are compared exactly, as the reference test does.
final class LocFuseVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/fuse_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    /// A vector source entry; a JSON `null` coordinate becomes NaN so the port must drop it, as in the reference.
    private func sources(_ o: Any?) -> [LocFuse.Source] {
        (o as? [[String: Any]] ?? []).map { d in
            LocFuse.Source(
                source: d["source"] as? String ?? "",
                latitude: num(d["lat"]) ?? .nan,
                longitude: num(d["lon"]) ?? .nan,
                accuracyM: num(d["accM"]) ?? .nan,
                at: num(d["at"]) ?? .nan
            )
        }
    }

    private func fixes(_ o: Any?) -> [Radar6.Fix] {
        (o as? [[String: Any]] ?? []).map { d in
            Radar6.Fix(
                latitude: num(d["lat"]) ?? .nan,
                longitude: num(d["lon"]) ?? .nan,
                accuracyM: num(d["accuracyM"]) ?? .nan,
                t: num(d["at"]) ?? .nan
            )
        }
    }

    private func labelKind(_ p: Radar6.Precision) -> String {
        switch p {
        case .precise: return "exact"
        case .approximate: return "approx"
        case .closeBy: return "close"
        }
    }

    // MARK: - Contract

    func testConstantsMatchTheSharedContract() throws {
        let v = try vectors()
        let constants = try XCTUnwrap(v["constants"] as? [String: Any])
        let vectorK = try XCTUnwrap(num(constants["k"]))
        XCTAssertEqual(LocFuse.k, vectorK, "outlier gate k")
        let ttl = try XCTUnwrap(constants["ttlSec"] as? [String: Any])
        XCTAssertEqual(LocFuse.ttlSec.count, ttl.count, "no method may be added without a TTL")
        for (method, value) in ttl {
            XCTAssertEqual(LocFuse.ttlSec[method], num(value), "ttl \(method)")
        }
        // The TTLs are the r6 / RADAR-3 contract, not new numbers.
        XCTAssertEqual(LocFuse.ttlSec[LocFuse.Method.ble], Radar6.peerFixTtlSec)
        XCTAssertEqual(LocFuse.ttlSec[LocFuse.Method.net], Double(Radar3.netFixMaxAgeSec))
        XCTAssertEqual(LocFuse.ttlSec[LocFuse.Method.rssi], 10)
        XCTAssertEqual(LocFuse.futureToleranceSec, Radar6.smoothWindowSec)
    }

    // MARK: - fuse cases

    func testFuseVectorsReplayExactly() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["fuse"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 12)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let now = try XCTUnwrap(num(input["now"]))
            let got = LocFuse.fuse(sources(input["sources"]), now: now, k: num(input["k"]))
            guard let expected = c["expected"] as? [String: Any] else {
                XCTAssertNil(got, "\(id): expected no fix")
                continue
            }
            guard let got else {
                XCTFail("\(id): expected a fused fix")
                continue
            }
            XCTAssertEqual(got.latitude, num(expected["lat"]) ?? .nan, accuracy: tol, "\(id) lat")
            XCTAssertEqual(got.longitude, num(expected["lon"]) ?? .nan, accuracy: tol, "\(id) lon")
            XCTAssertEqual(got.accuracyM, num(expected["accM"]) ?? .nan, accuracy: tol, "\(id) accM")
            XCTAssertEqual(got.used, expected["used"] as? [String], "\(id) used")
            XCTAssertEqual(got.rejected, expected["rejected"] as? [String], "\(id) rejected")
            XCTAssertEqual(got.conflict, expected["conflict"] as? Bool, "\(id) conflict")
        }
    }

    /// The human lead's example: A=(1,2) and B=(1,2) agree, C=(4,6) is eliminated from the average.
    func testHumanLeadExampleEliminatesTheOutlier() throws {
        let v = try vectors()
        let cases = try XCTUnwrap(v["fuse"] as? [[String: Any]])
        let c = try XCTUnwrap(cases.first { ($0["id"] as? String) == "human_lead_abc_rejects_c" })
        let input = try XCTUnwrap(c["input"] as? [String: Any])
        let got = try XCTUnwrap(LocFuse.fuse(sources(input["sources"]), now: try XCTUnwrap(num(input["now"]))))
        XCTAssertEqual(got.used, ["ble", "net"])
        XCTAssertEqual(got.rejected, ["rssi"])
        XCTAssertFalse(got.conflict)
        XCTAssertEqual(got.latitude, 1, accuracy: 1e-6)
        XCTAssertEqual(got.longitude, 2, accuracy: 1e-6)
        XCTAssertEqual(got.accuracyM, 10, accuracy: 1e-6, "accuracy floored at the best single method")
    }

    /// Never invent a fix: no source at all, an unknown method, an expired fix and a bad field all give nil.
    func testNeverInventsAFix() {
        XCTAssertNil(LocFuse.fuse([], now: 1000))
        XCTAssertNil(LocFuse.fuse([LocFuse.Source(source: "uwb", latitude: 43.9, longitude: 28.6, accuracyM: 2, at: 999)],
                                  now: 1000))
        XCTAssertNil(LocFuse.fuse([LocFuse.Source(source: LocFuse.Method.ble, latitude: 43.9, longitude: 28.6,
                                                  accuracyM: 8, at: 900)], now: 1000))
        XCTAssertNil(LocFuse.fuse([LocFuse.Source(source: LocFuse.Method.ble, latitude: 43.9, longitude: 28.6,
                                                  accuracyM: 0, at: 999)], now: 1000))
    }

    /// Degrade to the BLE-GPS result when there is no NET / RSSI evidence: A alone is the fused fix, unchanged.
    func testDegradesToTheBleFixAlone() throws {
        let ble = LocFuse.Source(source: LocFuse.Method.ble, latitude: 43.96585, longitude: 28.64305,
                                 accuracyM: 8, at: 998)
        let got = try XCTUnwrap(LocFuse.fuse([ble], now: 1000))
        XCTAssertEqual(got.latitude, ble.latitude, accuracy: 1e-9)
        XCTAssertEqual(got.longitude, ble.longitude, accuracy: 1e-9)
        XCTAssertEqual(got.accuracyM, ble.accuracyM, accuracy: 1e-9)
        XCTAssertEqual(got.used, [LocFuse.Method.ble])
        XCTAssertEqual(got.rejected, [])
        XCTAssertFalse(got.conflict)
        // The peer fix handed to r6 is that same fix, re-stamped with the fuse clock.
        let peer = try XCTUnwrap(LocFuse.peerFix(got, now: 1000))
        XCTAssertEqual(peer.latitude, ble.latitude, accuracy: 1e-9)
        XCTAssertEqual(peer.accuracyM, ble.accuracyM, accuracy: 1e-9)
        XCTAssertEqual(peer.t, 1000)
    }

    /// Adding a NET copy of the same reading does not make the fix "more accurate" (LOC-FUSE §4).
    func testRedundantTransportsNeverClaimBetterAccuracy() throws {
        let ble = LocFuse.Source(source: LocFuse.Method.ble, latitude: 43.96585, longitude: 28.64305,
                                 accuracyM: 6, at: 998)
        let net = LocFuse.Source(source: LocFuse.Method.net, latitude: 43.96585, longitude: 28.64305,
                                 accuracyM: 10, at: 992)
        let fused = try XCTUnwrap(LocFuse.fuse([ble, net], now: 1000))
        XCTAssertEqual(fused.accuracyM, 6, accuracy: 1e-9)
        XCTAssertEqual(fused.used, [LocFuse.Method.ble, LocFuse.Method.net])
    }

    // MARK: - integration cases (the r6 hand-off)

    func testIntegrationVectorsReplayExactly() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["integration"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 3)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let expected = try XCTUnwrap(c["expected"] as? [String: Any])
            let now = try XCTUnwrap(num(input["now"]))
            let own = (input["own"] as? [String: Any]).map {
                Radar6.OwnNow(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                              accuracyM: num($0["accuracyM"]) ?? .nan, ageSec: num($0["age"]) ?? .nan)
            }
            let (fused, plot) = LocFuse.plotFused(sources(input["sources"]), now: now, own: own,
                                                  ownHistory: fixes(input["ownHistory"]),
                                                  peerHistory: fixes(input["peerHistory"]))

            if let ef = expected["fused"] as? [String: Any] {
                guard let fused else {
                    XCTFail("\(id): expected a fused fix")
                    continue
                }
                XCTAssertEqual(fused.latitude, num(ef["lat"]) ?? .nan, accuracy: tol, "\(id) fused lat")
                XCTAssertEqual(fused.longitude, num(ef["lon"]) ?? .nan, accuracy: tol, "\(id) fused lon")
                XCTAssertEqual(fused.accuracyM, num(ef["accM"]) ?? .nan, accuracy: tol, "\(id) fused accM")
                XCTAssertEqual(fused.used, ef["used"] as? [String], "\(id) fused used")
                XCTAssertEqual(fused.rejected, ef["rejected"] as? [String], "\(id) fused rejected")
                XCTAssertEqual(fused.conflict, ef["conflict"] as? Bool, "\(id) fused conflict")
                // r6 receives the fused fix itself, stamped with the fuse clock (LOC-FUSE §6).
                let peer = try XCTUnwrap(LocFuse.peerFix(fused, now: now))
                XCTAssertEqual(peer.latitude, fused.latitude, accuracy: 1e-12, "\(id) peer lat")
                XCTAssertEqual(peer.longitude, fused.longitude, accuracy: 1e-12, "\(id) peer lon")
                XCTAssertEqual(peer.accuracyM, fused.accuracyM, accuracy: 1e-12, "\(id) peer accM")
                XCTAssertEqual(peer.t, now, accuracy: 1e-12, "\(id) peer rxAt")
            } else {
                XCTAssertNil(fused, id)
                XCTAssertNil(LocFuse.peerFix(fused, now: now), "\(id): no fix is handed to r6")
            }

            let ep = try XCTUnwrap(expected["plot"] as? [String: Any])
            switch ep["kind"] as? String {
            case "point":
                guard let plot else {
                    XCTFail("\(id): expected a point")
                    continue
                }
                XCTAssertEqual(plot.bearingDeg, num(ep["bearingDeg"]) ?? .nan, accuracy: tol, "\(id) bearingDeg")
                XCTAssertEqual(plot.distanceM, num(ep["trueDistanceM"]) ?? .nan, accuracy: tol, "\(id) distanceM")
                XCTAssertEqual(plot.haloM, num(ep["haloM"]) ?? .nan, accuracy: tol, "\(id) haloM")
                XCTAssertEqual(plot.label, ep["label"] as? String, "\(id) label")
                XCTAssertEqual(labelKind(plot.precision), ep["labelKind"] as? String, "\(id) labelKind")
                XCTAssertEqual(ep["kind"] as? String, "point", "\(id): the fused friend is a point, never a ring")
                if let range = num(input["rangeM"]) {
                    let screen = Radar6.screenRadius(distanceM: plot.distanceM, rangeM: range, maxRadius: 100)
                    XCTAssertEqual(screen.clamped, ep["clamped"] as? Bool, "\(id) clamped")
                    XCTAssertEqual(screen.radius, (num(ep["distanceM"]) ?? .nan) / range * 100, accuracy: 1e-6,
                                   "\(id) screen radius")
                } else {
                    XCTAssertEqual(ep["clamped"] as? Bool, false, "\(id) clamped")
                }
            case "list":
                XCTAssertNil(plot, "\(id): expected the no-direction list")
                XCTAssertEqual(Radar6.listLabel(rssiDistanceM: num(input["rssiDistanceM"])), ep["label"] as? String,
                               "\(id) list label")
            default:
                XCTFail("\(id): unknown plot kind \(String(describing: ep["kind"]))")
            }
        }
    }
}
