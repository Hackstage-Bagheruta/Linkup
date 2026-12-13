import Foundation
import XCTest
@testable import LinkUp

/// FIND-WARMTH (d4b9c76f): replays core/radar/traces/warmth_vectors.json (core/radar/warmth.mjs) against
/// `FindWarmth`: level + hysteresis, 2 s median, 3 dB / 4 s trend, best distance and step-by-step sequences
/// (incl. the field bug: ±4 dB noise at 1.5 m stays Very hot).
final class FindWarmthVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/warmth_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    private func level(_ v: Any?) -> FindWarmth.Level? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return FindWarmth.Level(rawValue: n.intValue)
    }

    private func near(_ got: Double?, _ want: Double?, _ tol: Double, _ id: String) {
        guard let want else { return XCTAssertNil(got, id) }
        guard let got else { return XCTFail("\(id): expected \(want), got nil") }
        XCTAssertEqual(got, want, accuracy: tol, id)
    }

    func testConstants() throws {
        let c = try XCTUnwrap(try vectors()["constants"] as? [String: Any])
        XCTAssertEqual((c["boundariesM"] as? [NSNumber])?.map(\.doubleValue), FindWarmth.boundariesM)
        XCTAssertEqual((c["hysteresisM"] as? [NSNumber])?.map(\.doubleValue), FindWarmth.hysteresisM)
        XCTAssertEqual(num(c["medianWindowSec"]), FindWarmth.medianWindowSec)
        XCTAssertEqual(num(c["trendMinSpanSec"]), FindWarmth.trendMinSpanSec)
        XCTAssertEqual(num(c["trendMinDeltaDb"]), FindWarmth.trendMinDeltaDb)
        XCTAssertEqual(num(c["trendKeepSec"]), FindWarmth.trendKeepSec)
        XCTAssertEqual(num(c["trendWarmupSec"]), FindWarmth.trendWarmupSec)
        XCTAssertEqual(c["levels"] as? [String], FindWarmth.Level.allCases.map(\.name))
    }

    func testLevelVectors() throws {
        let cases = try XCTUnwrap(try vectors()["level"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 30)
        for c in cases {
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let d = num(input["distanceM"]) ?? .nan
            let got = FindWarmth.level(distanceM: d, previous: level(input["prevLevel"]))
            XCTAssertEqual(got, level(c["expected"]), "\(input)")
        }
    }

    func testMedianVectors() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        for c in try XCTUnwrap(v["median"] as? [[String: Any]]) {
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let samples = (input["samples"] as? [[String: Any]] ?? []).map { (t: num($0["t"]) ?? .nan, d: num($0["d"]) ?? .nan) }
            near(FindWarmth.medianDistanceM(samples, now: num(input["now"]) ?? .nan), num(c["expected"]), tol,
                 c["id"] as? String ?? "?")
        }
    }

    func testTrendVectors() throws {
        for c in try XCTUnwrap(try vectors()["trend"] as? [[String: Any]]) {
            let input = try XCTUnwrap(c["input"] as? [String: Any])
            let samples = (input["samples"] as? [[String: Any]] ?? []).map { (t: num($0["t"]) ?? .nan, rssi: num($0["rssi"]) ?? .nan) }
            XCTAssertEqual(FindWarmth.trend(samples)?.rawValue, c["expected"] as? String, c["id"] as? String ?? "?")
        }
    }

    func testBestDistanceVectors() throws {
        for c in try XCTUnwrap(try vectors()["best_distance"] as? [[String: Any]]) {
            let id = c["id"] as? String ?? "?"
            let i = try XCTUnwrap(c["input"] as? [String: Any])
            let got = FindWarmth.bestDistance(uwbM: num(i["uwbM"]), gpsDistanceM: num(i["gpsDistanceM"]),
                                              gpsHaloM: num(i["gpsHaloM"]), rssiDistanceM: num(i["rssiDistanceM"]))
            guard let want = c["expected"] as? [String: Any] else {
                XCTAssertNil(got.map(\.distanceM), id)
                continue
            }
            XCTAssertEqual(got?.distanceM, num(want["distanceM"]), id)
            XCTAssertEqual(got?.source.rawValue, want["source"] as? String, id)
        }
    }

    func testSequencesReplayStepByStep() throws {
        let v = try vectors()
        let tol = num(v["float_tolerance"]) ?? 1e-6
        let seqs = try XCTUnwrap(v["sequences"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(seqs.count, 10)
        for seq in seqs {
            let sid = seq["id"] as? String ?? "?"
            var tracker = FindWarmth.Tracker()
            for (i, step) in (seq["steps"] as? [[String: Any]] ?? []).enumerated() {
                let input = try XCTUnwrap(step["input"] as? [String: Any])
                let want = try XCTUnwrap(step["expected"] as? [String: Any])
                // `restart: true` = Find closed and reopened: a fresh tracker before this step.
                if input["restart"] as? Bool == true { tracker = FindWarmth.Tracker() }
                let out = tracker.step(now: num(input["now"]) ?? .nan, distanceM: num(input["distanceM"]),
                                       rssi: num(input["rssi"]))
                let id = "\(sid)[\(i)]"
                XCTAssertEqual(out.level, level(want["level"]), "\(id) level")
                XCTAssertEqual(out.level?.name, want["levelName"] as? String, "\(id) levelName")
                near(out.medianM, num(want["medianM"]), tol, "\(id) median")
                XCTAssertEqual(out.trend?.rawValue, want["trend"] as? String, "\(id) trend")
                XCTAssertEqual(out.changed, want["changed"] as? Bool, "\(id) changed")
                near(tracker.startedAt, num(want["startedAt"]), tol, "\(id) startedAt")
            }
        }
    }

    /// The field bug: "Colder" at 1.5 m. With ±4 dB noise the level is Very hot on every step.
    func testNoiseAtOnePointFiveMetresStaysVeryHot() throws {
        let seqs = try XCTUnwrap(try vectors()["sequences"] as? [[String: Any]])
        let seq = try XCTUnwrap(seqs.first { $0["id"] as? String == "noise_pm4db_at_1p5m" })
        var tracker = FindWarmth.Tracker()
        var steps = 0
        for step in seq["steps"] as? [[String: Any]] ?? [] {
            let input = try XCTUnwrap(step["input"] as? [String: Any])
            let out = tracker.step(now: num(input["now"]) ?? .nan, distanceM: num(input["distanceM"]), rssi: num(input["rssi"]))
            XCTAssertEqual(out.level, .veryHot)
            XCTAssertNil(out.trend) // 6 s warm-up hides the Kalman convergence; no false arrow afterwards
            steps += 1
        }
        XCTAssertGreaterThan(steps, 100)
    }

    /// teodor-mistral review F1/F5: re-initialising the Tracker (Find reopened) restarts the 6 s warm-up even
    /// though the RSSI keeps rising; the arrow is nil at +5.9 s and +6.0 s and back at +6.1 s.
    func testReinitTrackerRestartsTrendWarmup() {
        func rssi(_ t: Double) -> Double { -80 + t } // +1 dB/s: ≥ 3 dB over 4 s once 4 s of history exist
        var tracker = FindWarmth.Tracker()
        var t = 0.0
        while t <= 10 { tracker.step(now: t, distanceM: 15, rssi: rssi(t)); t += 0.5 }
        XCTAssertEqual(tracker.last?.trend, .closer, "session 1 shows the arrow after its warm-up")
        XCTAssertEqual(tracker.startedAt, 0)

        tracker = FindWarmth.Tracker() // Find closed and reopened
        for t in stride(from: 10.5, through: 16.0, by: 0.5) {
            XCTAssertNil(tracker.step(now: t, distanceM: 15, rssi: rssi(t)).trend, "t=\(t)")
        }
        XCTAssertEqual(tracker.startedAt, 10.5)
        XCTAssertNil(tracker.step(now: 16.4, distanceM: 15, rssi: rssi(16.4)).trend, "+5.9 s")
        XCTAssertNil(tracker.step(now: 16.5, distanceM: 15, rssi: rssi(16.5)).trend, "+6.0 s (inclusive)")
        XCTAssertEqual(tracker.step(now: 16.6, distanceM: 15, rssi: rssi(16.6)).trend, .closer, "+6.1 s")
        XCTAssertEqual(tracker.level, .warm)
    }
}
