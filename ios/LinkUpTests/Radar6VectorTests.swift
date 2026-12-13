import Foundation
import XCTest
@testable import LinkUp

/// RADAR r6 (9ba33e47): replays core/radar/traces/radar6_vectors.json (core task 2c543821) against `Radar6`
/// (`smoothFixes`, `plotGPS` = `plotR6`, `pickRangeM`, `screenRadius` clamp, list label) and the Find cadence
/// of `Radar3.senderDecision`.
final class Radar6VectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/radar6_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    private func fix(_ o: Any?) -> Radar6.Fix? {
        guard let d = o as? [String: Any] else { return nil }
        return Radar6.Fix(
            latitude: num(d["lat"]) ?? .nan,
            longitude: num(d["lon"]) ?? .nan,
            accuracyM: num(d["accuracyM"]) ?? .nan,
            t: num(d["at"]) ?? num(d["rxAt"]) ?? .nan
        )
    }

    private func fixes(_ o: Any?) -> [Radar6.Fix] {
        (o as? [Any] ?? []).compactMap { fix($0) }
    }

    private func checkSmoothed(_ got: Radar6.Smoothed?, _ want: Any?, tol: Double, _ id: String) {
        guard let want = want as? [String: Any] else {
            XCTAssertNil(got, id)
            return
        }
        guard let got else { return XCTFail("\(id): expected smoothed fix") }
        XCTAssertEqual(got.latitude, num(want["lat"]) ?? .nan, accuracy: tol, id)
        XCTAssertEqual(got.longitude, num(want["lon"]) ?? .nan, accuracy: tol, id)
        XCTAssertEqual(got.accuracyM, num(want["accuracyM"]) ?? .nan, accuracy: tol, id)
        XCTAssertEqual(got.samples, (want["samples"] as? NSNumber)?.intValue, id)
        XCTAssertEqual(got.reset, want["reset"] as? Bool, id)
    }

    func testSmoothVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["smooth"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 8)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let now = try XCTUnwrap(num(input["now"]))
            checkSmoothed(Radar6.smoothFixes(fixes(input["fixes"]), now: now), c["expected"], tol: tol, id)
        }
    }

    func testRangeVectors() throws {
        let cases = try XCTUnwrap(try vectors()["range"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 10)
        for c in cases {
            XCTAssertEqual(Radar6.pickRangeM(closestM: num(c["input"])), num(c["expected"]), "\(String(describing: c["input"]))")
        }
    }

    func testPlotVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let cases = try XCTUnwrap(v["plot"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 25)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let expected = try XCTUnwrap(c["expected"] as? [String: Any])
            let now = try XCTUnwrap(num(input["now"]))
            let own = (input["own"] as? [String: Any]).map {
                Radar6.OwnNow(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                              accuracyM: num($0["accuracyM"]) ?? .nan, ageSec: num($0["age"]) ?? .nan)
            }
            let peerDict = input["peer"] as? [String: Any]
            let peer = peerDict.map {
                Radar6.Fix(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                           accuracyM: num($0["accuracyM"]) ?? .nan, t: num($0["rxAt"]) ?? .nan)
            }
            let plot = Radar6.plotGPS(
                now: now, own: own, peer: peer,
                ownHistory: fixes(input["ownHistory"]), peerHistory: fixes(input["peerHistory"]),
                peerMaxAgeSec: num(input["peerMaxAgeSec"]) ?? Radar6.peerFixTtlSec,
                rssiDbm: num(input["rssiDbm"]), rssiAgeSec: num(input["rssiAgeSec"]),
                rssiDistanceM: num(input["rssiDistanceM"])
            )
            switch expected["kind"] as? String {
            case "point":
                guard let plot else {
                    XCTFail("\(id): expected a point")
                    continue
                }
                XCTAssertEqual(plot.bearingDeg, num(expected["bearingDeg"]) ?? .nan, accuracy: tol, id)
                // LOC-FAR: on an RSSI override the plotted distance is the RSSI one; the GPS distance stays
                // available as `gpsDistanceM` (= reference trueDistanceM).
                XCTAssertEqual(plot.rssiOverride, expected["rssiOverride"] as? Bool, "\(id) rssiOverride")
                XCTAssertEqual(plot.gpsDistanceM ?? .nan, num(expected["trueDistanceM"]) ?? .nan, accuracy: tol, id)
                if plot.rssiOverride {
                    XCTAssertEqual(plot.distanceM, num(expected["distanceM"]) ?? .nan, accuracy: tol, id)
                } else {
                    XCTAssertEqual(plot.distanceM, num(expected["trueDistanceM"]) ?? .nan, accuracy: tol, id)
                }
                XCTAssertEqual(plot.haloM, num(expected["haloM"]) ?? .nan, accuracy: tol, id)
                XCTAssertEqual(plot.label, expected["label"] as? String, id)
                let kind: String
                switch plot.precision {
                case .precise: kind = "exact"
                case .approximate: kind = "approx"
                case .closeBy: kind = "close"
                }
                XCTAssertEqual(kind, expected["labelKind"] as? String, id)
                // Rim clamp: screen radius at range R on a 100 px radar.
                if let range = num(input["rangeM"]) {
                    let s = Radar6.screenRadius(distanceM: plot.distanceM, rangeM: range, maxRadius: 100)
                    XCTAssertEqual(s.clamped, expected["clamped"] as? Bool, id)
                    let shown = num(expected["distanceM"]) ?? .nan
                    // `shown` is the vector's rounded distance (RADAR-6d rounds the generator inputs so libm
                    // drift stays out of the JSON), so this ratio mixes that rounding with the port's
                    // full-precision distance, amplified by 100/range. At range 25 (×4) the worst case over
                    // the 40 plot vectors is 1.4e-6 px — above the 1e-6 used for the plain doubles by
                    // construction, not by drift — so the rim gets 1e-5, which still pins it to 4e-4 px on a
                    // 100 px radar and would catch any change in the clamp or the scale.
                    XCTAssertEqual(s.radius, shown / range * 100, accuracy: 1e-5, id)
                } else {
                    XCTAssertEqual(expected["clamped"] as? Bool, false, id)
                }
                // Never a ring; the halo is never wider than the sum of both accuracies.
                XCTAssertNotEqual(expected["kind"] as? String, "ring", id)
            case "list":
                XCTAssertNil(plot, "\(id): expected the no-direction list")
                XCTAssertEqual(Radar6.listLabel(rssiDistanceM: num(input["rssiDistanceM"])), expected["label"] as? String, id)
            default:
                XCTFail("\(id): unknown kind \(String(describing: expected["kind"]))")
            }
        }
    }

    func testFindCadenceVectors() throws {
        let cases = try XCTUnwrap(try vectors()["find_cadence"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 6)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let e = try XCTUnwrap(c["expected"] as? [String: Any])
            let own = (i["ownFix"] as? [String: Any]).map {
                Radar3.OwnFixState(ageSec: num($0["age"]) ?? .nan, accuracyMeters: num($0["accuracyM"]) ?? .nan)
            }
            let input = Radar3.SenderInput(
                now: UInt32(try XCTUnwrap(num(i["now"]))),
                sharingEnabled: i["sharingEnabled"] as? Bool ?? false,
                radarOpen: i["radarOpen"] as? Bool ?? false,
                appForeground: i["appForeground"] as? Bool ?? false,
                backgroundLocation: i["backgroundLocation"] as? Bool ?? false,
                friendHasKey: i["friendHasKey"] as? Bool ?? false,
                friendSeenAgo: num(i["friendSeenAgo"]),
                lastTxAt: num(i["lastTxAt"]).map { UInt32($0) },
                reqUntil: num(i["reqUntil"]).map { UInt32($0) },
                ownFix: own,
                lastReqAt: num(i["lastReqAt"]).map { UInt32($0) }
            )
            let want: Radar3.SenderDecision
            if e["send"] as? Bool == true {
                want = .send(
                    flags: UInt8(try XCTUnwrap(num(e["flags"]))),
                    coords: e["coords"] as? Bool ?? false,
                    intervalSec: UInt32(try XCTUnwrap(num(e["intervalSec"])))
                )
            } else {
                want = .skip(reason: e["reason"] as? String ?? "?")
            }
            XCTAssertEqual(Radar3.senderDecision(input), want, id)
        }
    }

    /// LOC-FAR (6db53ab1): the Sala Halo field bug, phones ~2 m apart, indoor GPS 180 m off.
    func testIndoorPoorGpsStrongRssiIsCloseBy() throws {
        let cases = try XCTUnwrap(try vectors()["plot"] as? [[String: Any]])
        let ids = Set(cases.compactMap { $0["id"] as? String })
        for id in ["indoor_poor_gps_close_rssi", "indoor_poor_gps_rssi_boundary_minus65_no_override",
                   "indoor_poor_gps_rssi_just_over_minus65_override", "indoor_poor_gps_rssi_stale_11s_no_override",
                   "near_gps_strong_rssi_keeps_gps", "weak_rssi_far_gps_keeps_gps",
                   "both_acc_bigger_than_distance_close_by", "stale_fix_far"] {
            XCTAssertTrue(ids.contains(id), "missing vector \(id)")
        }
        XCTAssertTrue(Radar6.strongRssiOverridesGps(gpsDistanceM: 180, rssiDbm: -64.9, rssiAgeSec: 1))
        XCTAssertFalse(Radar6.strongRssiOverridesGps(gpsDistanceM: 180, rssiDbm: -65, rssiAgeSec: 1), "strict")
        XCTAssertFalse(Radar6.strongRssiOverridesGps(gpsDistanceM: 180, rssiDbm: -50, rssiAgeSec: 10.5), "stale RSSI")
        XCTAssertFalse(Radar6.strongRssiOverridesGps(gpsDistanceM: 9, rssiDbm: -50, rssiAgeSec: 1), "near GPS kept")
        XCTAssertFalse(Radar6.strongRssiOverridesGps(gpsDistanceM: 180, rssiDbm: nil, rssiAgeSec: nil))
    }

    func testConstantsIncludeLocFar() throws {
        let c = try XCTUnwrap(try vectors()["constants"] as? [String: Any])
        XCTAssertEqual(num(c["closeRssiDbm"]), Radar6.closeRssiDbm)
        XCTAssertEqual(num(c["closeRssiMaxAgeSec"]), Radar6.closeRssiMaxAgeSec)
        XCTAssertEqual(num(c["closeRssiMinGpsM"]), Radar6.closeRssiMinGpsM)
    }

    /// LOC-FAR LOG-v1 `radar_plot` buckets (LOC-FUSE §8) against `log_buckets`.
    func testRadarPlotLogBucketVectors() throws {
        let v = try vectors()
        let lb = try XCTUnwrap(v["log_buckets"] as? [String: Any])
        for c in try XCTUnwrap(lb["meters"] as? [[String: Any]]) {
            XCTAssertEqual(Radar6.meterBucket(num(c["m"])), c["bucket"] as? String, "\(String(describing: c["m"]))")
        }
        for c in try XCTUnwrap(lb["rssi"] as? [[String: Any]]) {
            XCTAssertEqual(Radar6.rssiBucket(num(c["dbm"])), c["bucket"] as? String, "\(String(describing: c["dbm"]))")
        }
        let plots = try XCTUnwrap(v["plot"] as? [[String: Any]])
        let byId = Dictionary(plots.compactMap { c in (c["id"] as? String).map { ($0, c) } }, uniquingKeysWith: { a, _ in a })
        let cases = try XCTUnwrap(lb["plots"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 6)
        for c in cases {
            let id = try XCTUnwrap(c["id"] as? String)
            let input = try XCTUnwrap(byId[id]?["input"] as? [String: Any])
            let o = try XCTUnwrap(input["own"] as? [String: Any])
            let p = try XCTUnwrap(input["peer"] as? [String: Any])
            let plot = try XCTUnwrap(Radar6.plotGPS(
                now: try XCTUnwrap(num(input["now"])),
                own: Radar6.OwnNow(latitude: num(o["lat"]) ?? .nan, longitude: num(o["lon"]) ?? .nan,
                                   accuracyM: num(o["accuracyM"]) ?? .nan, ageSec: num(o["age"]) ?? .nan),
                peer: Radar6.Fix(latitude: num(p["lat"]) ?? .nan, longitude: num(p["lon"]) ?? .nan,
                                 accuracyM: num(p["accuracyM"]) ?? .nan, t: num(p["rxAt"]) ?? .nan),
                rssiDbm: num(input["rssiDbm"]), rssiAgeSec: num(input["rssiAgeSec"]),
                rssiDistanceM: num(input["rssiDistanceM"])), id)
            let age = num(input["rssiAgeSec"]) ?? .infinity
            let fresh = age <= Radar6.closeRssiMaxAgeSec ? num(input["rssiDbm"]) : nil
            let got = Radar6.logDetail(plot, freshRssiDbm: fresh)
            let exp = try XCTUnwrap(c["detail"] as? [String: Any])
            for key in ["halo_b", "gps_dist_b", "rssi_b", "label"] {
                XCTAssertEqual(got[key], exp[key] as? String, "\(id) \(key)")
            }
            XCTAssertEqual(got["rssi_override"], (exp["rssi_override"] as? Bool) == true ? "true" : "false", id)
        }
    }
}
