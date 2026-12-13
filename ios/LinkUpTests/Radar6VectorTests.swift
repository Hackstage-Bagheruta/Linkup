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

    /// FIELD-LOC-FAR (human lead, Halo Arena): indoors a pair of 50-100 m fixes can claim 100 m+ for
    /// friends standing next to each other. A strong RSSI (> `Radar6.strongRssiDbm`) overrides that
    /// distance; weak or exactly-threshold RSSI does not, and a fix older than the TTL is never a distance.
    func testStrongRssiOverridesAFarPoorGpsDistance() throws {
        let cases = try XCTUnwrap(try vectors()["plot"] as? [[String: Any]])
        func input(_ id: String) throws -> [String: Any] {
            let match = try XCTUnwrap(cases.first { $0["id"] as? String == id }, id)
            return try XCTUnwrap(match["input"] as? [String: Any], id)
        }
        func plot(_ id: String) throws -> Radar6.Plot? {
            let i = try input(id)
            let now = try XCTUnwrap(num(i["now"]))
            let own = (i["own"] as? [String: Any]).map {
                Radar6.OwnNow(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                              accuracyM: num($0["accuracyM"]) ?? .nan, ageSec: num($0["age"]) ?? .nan)
            }
            let peer = (i["peer"] as? [String: Any]).map {
                Radar6.Fix(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                           accuracyM: num($0["accuracyM"]) ?? .nan, t: num($0["rxAt"]) ?? .nan)
            }
            return Radar6.plotGPS(now: now, own: own, peer: peer,
                                  ownHistory: fixes(i["ownHistory"]), peerHistory: fixes(i["peerHistory"]),
                                  rssiDistanceM: num(i["rssiDistanceM"]), rssiDbm: num(i["rssiDbm"]),
                                  peerMaxAgeSec: num(i["peerMaxAgeSec"]) ?? Radar6.peerFixTtlSec)
        }

        let close = try XCTUnwrap(try plot("indoor_poor_gps_close_rssi"))
        XCTAssertTrue(close.rssiOverride)
        XCTAssertEqual(close.precision, .closeBy)
        XCTAssertEqual(close.label, "close by (~2 m)")
        XCTAssertEqual(close.gpsPrecision, .approximate)
        XCTAssertEqual(close.gpsLabel, "~120 m")
        XCTAssertFalse(close.label.contains("120"), "label must not carry the far GPS distance")

        for id in ["indoor_poor_gps_weak_rssi_no_override", "indoor_poor_gps_rssi_at_threshold_no_override"] {
            let point = try XCTUnwrap(try plot(id), id)
            XCTAssertFalse(point.rssiOverride, id)
            XCTAssertEqual(point.precision, .approximate, id)
            XCTAssertEqual(point.label, point.gpsLabel, id)
        }

        // A stale far fix is never drawn as a distance: only the RSSI distance appears, in the list.
        XCTAssertNil(try plot("stale_fix_far"), "a 300 m fix older than the TTL is not a position")
        XCTAssertEqual(Radar6.listLabel(rssiDistanceM: 2), "Nearby, no direction (~2 m)")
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
                rssiDistanceM: num(input["rssiDistanceM"]), rssiDbm: num(input["rssiDbm"]),
                peerMaxAgeSec: num(input["peerMaxAgeSec"]) ?? Radar6.peerFixTtlSec
            )
            switch expected["kind"] as? String {
            case "point":
                guard let plot else {
                    XCTFail("\(id): expected a point")
                    continue
                }
                XCTAssertEqual(plot.bearingDeg, num(expected["bearingDeg"]) ?? .nan, accuracy: tol, id)
                XCTAssertEqual(plot.distanceM, num(expected["trueDistanceM"]) ?? .nan, accuracy: tol, id)
                XCTAssertEqual(plot.haloM, num(expected["haloM"]) ?? .nan, accuracy: tol, id)
                XCTAssertEqual(plot.label, expected["label"] as? String, id)
                let kind: String
                switch plot.precision {
                case .precise: kind = "exact"
                case .approximate: kind = "approx"
                case .closeBy: kind = "close"
                }
                XCTAssertEqual(kind, expected["labelKind"] as? String, id)
                // FIELD-LOC-FAR: the raw GPS label stays available for diagnostics.
                XCTAssertEqual(plot.gpsLabel, expected["gpsLabel"] as? String, id)
                XCTAssertEqual(plot.rssiOverride, expected["rssiOverride"] as? Bool, id)
                // Rim clamp: screen radius at range R on a 100 px radar.
                if let range = num(input["rangeM"]) {
                    let s = Radar6.screenRadius(distanceM: plot.distanceM, rangeM: range, maxRadius: 100)
                    XCTAssertEqual(s.clamped, expected["clamped"] as? Bool, id)
                    let shown = num(expected["distanceM"]) ?? .nan
                    XCTAssertEqual(s.radius, shown / range * 100, accuracy: 1e-6, id)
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
}
