import Foundation
import XCTest
@testable import LinkUp

/// LOC-RSSI-EST (docs/spec/LOC-RSSI-EST.md, core task 59fd3132): replays
/// `core/radar/traces/rssi_est_vectors.json` against the Swift port (`RssiEst.estimateFromWalk`,
/// `RssiEst.estimateBearingFromTurn`, `RssiEst.toFuseSource`).
///
/// Tolerance: lat/lon are compared at 1e-6 (the vectors store them at 7 decimal places, so the residual
/// rounding is ~5e-8), and `contrastDb` at 1e-6 too. The generator stores `accM`, `apertureM`, `bearingDeg`
/// and `spreadDeg` rounded to 4 decimal places (`gen_rssi_est.mjs`), which leaves up to 5e-5 of rounding in
/// the golden value itself, so those four fields are compared at the vectors' `float_tolerance` (1e-4).
final class RssiEstVectorTests: XCTestCase {
    private static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // LinkUpTests
        .deletingLastPathComponent() // ios
        .deletingLastPathComponent() // repo root

    /// The generator's 4-decimal-place rounding is 5e-5 at most; the vector's own tolerance covers it.
    private static let roundedFieldTolerance = 1e-4
    private static let strictTolerance = 1e-6

    private func vectors() throws -> [String: Any] {
        let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent("core/radar/traces/rssi_est_vectors.json"))
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func num(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !(v is NSNull) else { return nil }
        return n.doubleValue
    }

    private func walkSamples(_ o: Any?) -> [RssiEst.Sample] {
        (o as? [[String: Any]] ?? []).map {
            RssiEst.Sample(t: num($0["t"]), at: num($0["at"]), tSec: num($0["tSec"]),
                           rssi: num($0["rssi"]), rssiDbm: num($0["rssiDbm"]))
        }
    }

    private func ownTrack(_ o: Any?) -> [RssiEst.TrackPoint] {
        (o as? [[String: Any]] ?? []).map {
            RssiEst.TrackPoint(latitude: num($0["lat"]) ?? .nan, longitude: num($0["lon"]) ?? .nan,
                               t: num($0["t"]), accuracyM: num($0["accM"]))
        }
    }

    private func turnSamples(_ o: Any?) -> [RssiEst.HeadingSample] {
        (o as? [[String: Any]] ?? []).map {
            RssiEst.HeadingSample(headingDeg: num($0["headingDeg"]) ?? .nan,
                                  rssi: num($0["rssi"]), rssiDbm: num($0["rssiDbm"]))
        }
    }

    // MARK: - Contract

    func testConstantsMatchTheGoldenVectorContract() throws {
        let v = try vectors()
        let constants = try XCTUnwrap(v["constants"] as? [String: Any])
        let mine: [String: Double] = [
            "earthRadiusM": RssiEst.earthRadiusM,
            "txPowerDbm": RssiEst.txPowerDbm,
            "pathLossN": RssiEst.pathLossN,
            "rssiSigmaDb": RssiEst.rssiSigmaDb,
            "huberK": RssiEst.huberK,
            "minWalkSamples": RssiEst.minWalkSamples,
            "minTrackApertureM": RssiEst.minTrackApertureM,
            "maxSampleTrackGapSec": RssiEst.maxSampleTrackGapSec,
            "maxWalkWindowSec": RssiEst.maxWalkWindowSec,
            "minAccM": RssiEst.minAccM,
            "maxAccM": RssiEst.maxAccM,
            "maxAmbiguousAccM": RssiEst.maxAmbiguousAccM,
            "defaultOwnAccM": RssiEst.defaultOwnAccM,
            "coarseStepM": RssiEst.coarseStepM,
            "fineStepM": RssiEst.fineStepM,
            "minTurnSamples": RssiEst.minTurnSamples,
            "turnSectorCount": RssiEst.turnSectorCount,
            "minTurnCoverageDeg": RssiEst.minTurnCoverageDeg,
            "minTurnContrastDb": RssiEst.minTurnContrastDb,
            "minSpreadDeg": RssiEst.minSpreadDeg,
            "maxSpreadDeg": RssiEst.maxSpreadDeg,
            "minValidRssiDbm": RssiEst.minValidRssiDbm,
            "maxValidRssiDbm": RssiEst.maxValidRssiDbm,
        ]
        XCTAssertEqual(mine.count, constants.count, "every contract constant must be ported")
        for (key, want) in constants {
            let value = try XCTUnwrap(mine[key], "constant \(key) is not ported")
            let vectorValue = try XCTUnwrap(num(want), "constant \(key) is not a number")
            XCTAssertEqual(value, vectorValue, accuracy: 0, "constant \(key)")
        }
    }

    func testPathLossModel() {
        // d ≤ 1 m clamps to the reference RSSI; the model is P0 - 10·n·log10(d).
        XCTAssertEqual(RssiEst.expectedRssiDbm(0), RssiEst.txPowerDbm, accuracy: 1e-9)
        XCTAssertEqual(RssiEst.expectedRssiDbm(1), RssiEst.txPowerDbm, accuracy: 1e-9)
        XCTAssertEqual(RssiEst.expectedRssiDbm(10), -59 - 24, accuracy: 1e-9)
        XCTAssertEqual(RssiEst.expectedRssiDbm(10, txPowerDbm: -56, pathLossN: 2), -56 - 20, accuracy: 1e-9)
    }

    // MARK: - Method C1: walk aperture

    func testWalkVectorsReplayDeterministically() throws {
        let v = try vectors()
        let cases = try XCTUnwrap(v["walk"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 15)
        var known = 0
        var withinAcc = 0
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let got = RssiEst.estimateFromWalk(walkSamples(c["samples"]), ownTrack: ownTrack(c["ownTrack"]))
            guard let expected = c["expected"] as? [String: Any] else {
                XCTAssertNil(got, "\(id): expected no estimate")
                continue
            }
            guard let got else {
                XCTFail("\(id): expected a walk estimate")
                continue
            }
            XCTAssertEqual(got.latitude, num(expected["lat"]) ?? .nan, accuracy: Self.strictTolerance, "\(id) lat")
            XCTAssertEqual(got.longitude, num(expected["lon"]) ?? .nan, accuracy: Self.strictTolerance, "\(id) lon")
            XCTAssertEqual(got.accuracyM, num(expected["accM"]) ?? .nan, accuracy: Self.roundedFieldTolerance,
                           "\(id) accM")
            XCTAssertEqual(got.apertureM, num(expected["apertureM"]) ?? .nan, accuracy: Self.roundedFieldTolerance,
                           "\(id) apertureM")
            XCTAssertEqual(got.samplesUsed, (expected["samplesUsed"] as? NSNumber)?.intValue, "\(id) samplesUsed")
            // Honest uncertainty: the reported accuracy stays inside the realistic bounds, and the error the
            // vector records for the estimator is the one recomputed from the replayed position.
            XCTAssertGreaterThanOrEqual(got.accuracyM, RssiEst.minAccM - 1e-9, "\(id) accM below minAccM")
            XCTAssertLessThanOrEqual(got.accuracyM, RssiEst.maxAccM + 1e-9, "\(id) accM above maxAccM")
            if let truth = c["trueFriend"] as? [String: Any] {
                let errM = RadarDirectionMath.haversineDistanceMeters(
                    lat1: got.latitude, lon1: got.longitude,
                    lat2: num(truth["lat"]) ?? .nan, lon2: num(truth["lon"]) ?? .nan
                )
                XCTAssertEqual(errM, num(expected["errorM"]) ?? .nan, accuracy: 0.002, "\(id) errorM")
                known += 1
                if errM <= got.accuracyM { withinAcc += 1 }
            }
        }
        // LOC-RSSI-EST §4 acceptance: >= 80% of the known-position traces land within their stated accM.
        XCTAssertGreaterThanOrEqual(known, 10)
        XCTAssertGreaterThanOrEqual(Double(withinAcc) / Double(known), 0.8, "within-accM hit rate")
    }

    func testWalkGatesRefuseToInventAPosition() {
        // Nothing to work with, a stationary finder, and too few paired samples all give nil.
        XCTAssertNil(RssiEst.estimateFromWalk([], ownTrack: []))
        XCTAssertNil(RssiEst.estimateFromWalk(
            [RssiEst.Sample(t: 1, rssi: -70)],
            ownTrack: [RssiEst.TrackPoint(latitude: 43.9, longitude: 28.6, t: 1, accuracyM: 4)]
        ))
    }

    // MARK: - Method C2: body turn

    func testTurnVectorsReplayDeterministically() throws {
        let v = try vectors()
        let cases = try XCTUnwrap(v["turn"] as? [[String: Any]])
        XCTAssertGreaterThanOrEqual(cases.count, 11)
        var known = 0
        var withinSpread = 0
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let got = RssiEst.estimateBearingFromTurn(turnSamples(c["samples"]))
            guard let expected = c["expected"] as? [String: Any] else {
                XCTAssertNil(got, "\(id): expected no bearing")
                continue
            }
            guard let got else {
                XCTFail("\(id): expected a body-turn bearing")
                continue
            }
            XCTAssertEqual(got.bearingDeg, num(expected["bearingDeg"]) ?? .nan,
                           accuracy: Self.roundedFieldTolerance, "\(id) bearingDeg")
            XCTAssertEqual(got.spreadDeg, num(expected["spreadDeg"]) ?? .nan,
                           accuracy: Self.roundedFieldTolerance, "\(id) spreadDeg")
            XCTAssertEqual(got.contrastDb, num(expected["contrastDb"]) ?? .nan,
                           accuracy: Self.strictTolerance, "\(id) contrastDb")
            XCTAssertEqual(got.coverageDeg, num(expected["coverageDeg"]) ?? .nan, accuracy: 1e-9, "\(id) coverageDeg")
            XCTAssertEqual(got.samplesUsed, (expected["samplesUsed"] as? NSNumber)?.intValue, "\(id) samplesUsed")
            // A cone, never a position: the spread stays inside the realistic body-turn bounds.
            XCTAssertGreaterThanOrEqual(got.spreadDeg, RssiEst.minSpreadDeg - 1e-9, "\(id) spread below min")
            XCTAssertLessThanOrEqual(got.spreadDeg, RssiEst.maxSpreadDeg + 1e-9, "\(id) spread above max")
            if let truth = num(c["trueBearingDeg"]) {
                let raw = abs(RadarDirectionMath.normalizeDegrees(got.bearingDeg)
                              - RadarDirectionMath.normalizeDegrees(truth))
                let errorDeg = raw > 180 ? 360 - raw : raw
                XCTAssertEqual(errorDeg, num(expected["errorDeg"]) ?? .nan, accuracy: 0.002, "\(id) errorDeg")
                known += 1
                if errorDeg <= got.spreadDeg { withinSpread += 1 }
            }
        }
        // LOC-RSSI-EST §4 acceptance: >= 80% of the known-bearing turns land inside their spread cone.
        XCTAssertGreaterThanOrEqual(known, 8)
        XCTAssertGreaterThanOrEqual(Double(withinSpread) / Double(known), 0.8, "within-spread hit rate")
    }

    /// RADAR-PRECISION F4 (5151407c): the same 12 s turn fed raw vs CAL-2-filtered; raw is unbiased (≤ 15°),
    /// filtered lags ~60° in the turn direction — the reason `findTurnSamples` takes the raw advert RSSI.
    func testTurnLagVectorsRawUnbiasedFilteredBiased() throws {
        let cases = try XCTUnwrap(try vectors()["turn_lag"] as? [[String: Any]])
        XCTAssertEqual(cases.count, 4)
        for c in cases {
            let id = c["id"] as? String ?? "?"
            let expected = try XCTUnwrap(c["expected"] as? [String: Any], id)
            let got = try XCTUnwrap(RssiEst.estimateBearingFromTurn(turnSamples(c["samples"])), id)
            XCTAssertEqual(got.bearingDeg, num(expected["bearingDeg"]) ?? .nan, accuracy: Self.roundedFieldTolerance, id)
            let err = try XCTUnwrap(num(expected["errorDeg"]))
            if (c["input"] as? String) == "raw" {
                XCTAssertLessThanOrEqual(err, 15, id)
            } else {
                XCTAssertGreaterThanOrEqual(err, 30, id)
            }
        }
    }

    func testTurnRefusesToInventADirection() {
        XCTAssertNil(RssiEst.estimateBearingFromTurn([]))
        // A partial turn (one sector) has neither coverage nor contrast.
        let partial = (0..<10).map { RssiEst.HeadingSample(headingDeg: Double($0), rssi: -70) }
        XCTAssertNil(RssiEst.estimateBearingFromTurn(partial))
    }

    // MARK: - LOC-FUSE hand-off

    func testWalkEstimateBecomesFuseSourceC() throws {
        let v = try vectors()
        let cases = try XCTUnwrap(v["walk"] as? [[String: Any]])
        let c = try XCTUnwrap(cases.first { $0["expected"] is [String: Any] })
        let estimate = try XCTUnwrap(RssiEst.estimateFromWalk(walkSamples(c["samples"]), ownTrack: ownTrack(c["ownTrack"])))
        let source = try XCTUnwrap(RssiEst.toFuseSource(estimate, at: 1000))
        XCTAssertEqual(source.source, LocFuse.Method.rssi)
        XCTAssertEqual(source.latitude, estimate.latitude, accuracy: 1e-12)
        XCTAssertEqual(source.longitude, estimate.longitude, accuracy: 1e-12)
        XCTAssertEqual(source.accuracyM, estimate.accuracyM, accuracy: 1e-12)
        XCTAssertEqual(source.at, 1000)
        XCTAssertNil(RssiEst.toFuseSource(nil, at: 1000))
        // Source C alone is a usable fused fix (LOC-FUSE `fused_point_from_rssi_only`).
        let fused = try XCTUnwrap(LocFuse.fuse([source], now: 1000))
        XCTAssertEqual(fused.used, [LocFuse.Method.rssi])
        XCTAssertFalse(fused.conflict)
        XCTAssertEqual(fused.latitude, estimate.latitude, accuracy: 1e-12)
    }
}
