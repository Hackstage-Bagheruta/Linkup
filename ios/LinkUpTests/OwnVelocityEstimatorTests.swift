import Foundation
import XCTest
@testable import LinkUp

/// OWN-VELOCITY: synthetic sequences through the pure `OwnVelocityEstimator` (no sensors). Time in ms.
final class OwnVelocityEstimatorTests: XCTestCase {
    /// Steps at `hz` from `fromMs` (exclusive end `toMs`); heading samples every 100 ms.
    private func walk(_ e: inout OwnVelocityEstimator, fromMs: Int64, toMs: Int64, hz: Double,
                      headingDeg: Double, headingAcc: Double = 5, trueNorth: Bool = true) {
        let stepEvery = Int64((1000 / hz).rounded())
        var nextStep = fromMs
        var t = fromMs
        while t < toMs {
            e.ingest(verticalAccelG: 0, atMs: t) // keeps the detector "alive" without firing a step
            e.ingest(heading: .init(tsMs: t, headingDeg: headingDeg, isTrueNorth: trueNorth, accuracyDeg: headingAcc))
            if t >= nextStep {
                e.ingest(stepAtMs: t)
                nextStep += stepEvery
            }
            t += 20
        }
    }

    /// Quiet motion samples (phone held, no steps) every 40 ms.
    private func still(_ e: inout OwnVelocityEstimator, fromMs: Int64, toMs: Int64) {
        var t = fromMs
        while t < toMs {
            e.ingest(verticalAccelG: 0, atMs: t)
            t += 40
        }
    }

    // 2 Hz × 0.65 m (cadence model) = 1.3 m/s.
    func testStraightWalkNorthViaPDR() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        XCTAssertEqual(v.source, .pdr)
        XCTAssertFalse(v.isStationary)
        XCTAssertEqual(v.northMps, 1.3, accuracy: 0.05)
        XCTAssertEqual(v.eastMps, 0, accuracy: 0.05)
        XCTAssertGreaterThan(v.sigmaMps, 0.2)
        XCTAssertLessThan(v.sigmaMps, 0.6)
    }

    func testGoodGPSOverridesPDR() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        e.ingest(gps: .init(tsMs: 4_800, speedMps: 1.4, courseDeg: 90, speedAccuracyMps: 0.3, courseAccuracyDeg: 8))
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        XCTAssertEqual(v.source, .gps)
        XCTAssertEqual(v.eastMps, 1.4, accuracy: 0.01)
        XCTAssertEqual(v.northMps, 0, accuracy: 0.01)
        XCTAssertEqual(v.sigmaMps, (0.3 * 0.3 + pow(1.4 * 8 * .pi / 180, 2)).squareRoot(), accuracy: 1e-9)
    }

    func testPoorGPSFallsBackToPDR() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        e.ingest(gps: .init(tsMs: 4_900, speedMps: 1.4, courseDeg: 90, speedAccuracyMps: 2.0, courseAccuracyDeg: 8))
        XCTAssertEqual(try XCTUnwrap(e.estimate(nowMs: 5_000)).source, .pdr)
        e.ingest(gps: .init(tsMs: 4_950, speedMps: 1.4, courseDeg: 90, speedAccuracyMps: 0.3, courseAccuracyDeg: -1))
        XCTAssertEqual(try XCTUnwrap(e.estimate(nowMs: 5_000)).source, .pdr)
        e.ingest(gps: .init(tsMs: 4_980, speedMps: 0.3, courseDeg: 90, speedAccuracyMps: 0.2, courseAccuracyDeg: 8))
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        XCTAssertEqual(v.source, .pdr)
        XCTAssertEqual(v.northMps, 1.3, accuracy: 0.05)
    }

    func testStaleGoodGPSFallsBackToPDR() throws {
        var e = OwnVelocityEstimator()
        e.ingest(gps: .init(tsMs: 0, speedMps: 1.4, courseDeg: 90, speedAccuracyMps: 0.3, courseAccuracyDeg: 8))
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        XCTAssertEqual(try XCTUnwrap(e.estimate(nowMs: 5_000)).source, .pdr)
    }

    func testStopBecomesStationaryWithin1500ms() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 4_001, hz: 2, headingDeg: 0) // last step at 4000
        // Even a fresh "good" GPS fix (Doppler lags the stop) does not hold the walk.
        e.ingest(gps: .init(tsMs: 4_500, speedMps: 1.2, courseDeg: 0, speedAccuracyMps: 0.3, courseAccuracyDeg: 8))
        still(&e, fromMs: 4_020, toMs: 5_520)
        XCTAssertNotEqual(e.estimate(nowMs: 5_400)?.source, .stationary)
        let v = try XCTUnwrap(e.estimate(nowMs: 5_500))
        XCTAssertEqual(v.source, .stationary)
        XCTAssertTrue(v.isStationary)
        XCTAssertEqual(v.eastMps, 0)
        XCTAssertEqual(v.northMps, 0)
        XCTAssertEqual(v.sigmaMps, OwnVelocityEstimator.stationarySigmaMps)
    }

    func testTurn90RotatesVector() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 4_000, hz: 2, headingDeg: 0)
        let before = try XCTUnwrap(e.estimate(nowMs: 4_000))
        XCTAssertEqual(before.northMps, 1.3, accuracy: 0.05)
        walk(&e, fromMs: 4_000, toMs: 6_000, hz: 2, headingDeg: 90)
        let after = try XCTUnwrap(e.estimate(nowMs: 6_000))
        XCTAssertEqual(after.source, .pdr)
        XCTAssertEqual(after.eastMps, 1.3, accuracy: 0.05)
        XCTAssertEqual(after.northMps, 0, accuracy: 0.05)
    }

    func testNoMotionNoGPSIsNil() {
        let e = OwnVelocityEstimator()
        XCTAssertNil(e.estimate(nowMs: 10_000))
        var s = OwnVelocityEstimator()
        still(&s, fromMs: 0, toMs: 1_000)
        XCTAssertNil(s.estimate(nowMs: 1_000), "too early to call stationary")
    }

    func testInvalidHeadingGivesZeroVectorWithFullSpeedSigma() throws {
        var e = OwnVelocityEstimator()
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0, headingAcc: -1)
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        XCTAssertEqual(v.source, .pdr)
        XCTAssertEqual(v.eastMps, 0)
        XCTAssertEqual(v.northMps, 0)
        XCTAssertGreaterThanOrEqual(v.sigmaMps, 1.3)
    }

    func testMagneticHeadingWidensSigma() throws {
        var t = OwnVelocityEstimator(), m = OwnVelocityEstimator()
        walk(&t, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0, trueNorth: true)
        walk(&m, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0, trueNorth: false)
        XCTAssertGreaterThan(try XCTUnwrap(m.estimate(nowMs: 5_000)).sigmaMps,
                             try XCTUnwrap(t.estimate(nowMs: 5_000)).sigmaMps)
    }

    func testPedometerPaceCalibratesStepLength() throws {
        var e = OwnVelocityEstimator()
        // 1.8 steps/s at 1.5 m/s → 0.833 m steps.
        e.ingest(pedometer: .init(tsMs: 0, paceSecPerM: 1 / 1.5, cadenceStepsPerSec: 1.8))
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        XCTAssertEqual(v.northMps, 2 * (1.5 / 1.8), accuracy: 0.05)
    }

    func testStepDetectorCountsSineSteps() {
        var e = OwnVelocityEstimator()
        // 2 Hz vertical oscillation, ±0.25 g, 50 Hz samples for 5 s → about 10 steps.
        var t: Int64 = 0
        var steps = 0
        while t < 5_000 {
            let a = 0.25 * sin(2 * .pi * 2 * Double(t) / 1000)
            let before = e.stepDetector.lastStepMs
            e.ingest(verticalAccelG: a, atMs: t)
            if e.stepDetector.lastStepMs != before { steps += 1 }
            t += 20
        }
        XCTAssertTrue((9...10).contains(steps), "steps=\(steps)")
        XCTAssertEqual(try XCTUnwrap(e.cadenceHz(nowMs: 4_990)), 2, accuracy: 0.1)
    }

    func testDeterministic() {
        var a = OwnVelocityEstimator(), b = OwnVelocityEstimator()
        walk(&a, fromMs: 0, toMs: 5_000, hz: 1.9, headingDeg: 33)
        walk(&b, fromMs: 0, toMs: 5_000, hz: 1.9, headingDeg: 33)
        XCTAssertEqual(a, b)
        XCTAssertEqual(a.estimate(nowMs: 5_000), b.estimate(nowMs: 5_000))
    }

    // MARK: - UWB-GUIDED-TURN: PDR travel

    /// The travel total is a STEP SUM, so it must track the same step length the PDR speed uses and grow with walking.
    func testTravelAccumulatesOneStepLengthPerStep() throws {
        var e = OwnVelocityEstimator()
        XCTAssertEqual(e.travelM, 0, "a fresh estimator has walked nowhere")
        walk(&e, fromMs: 0, toMs: 5_000, hz: 2, headingDeg: 0)
        let v = try XCTUnwrap(e.estimate(nowMs: 5_000))
        // 2 Hz × 0.65 m (cadence model) = 1.3 m/s of PDR walking for 5 s = 6.5 m, less the first step's shorter
        // charge (no cadence yet at step one).
        XCTAssertEqual(e.travelM, 6.5, accuracy: 0.8, "travel=\(e.travelM)")
        XCTAssertEqual(e.travelM, v.speedMps * 5, accuracy: 0.9,
                       "travel and the PDR speed are the same step length, so they cannot disagree")
    }

    func testTravelDoesNotMoveWithoutSteps() {
        var e = OwnVelocityEstimator()
        still(&e, fromMs: 0, toMs: 3_000)
        XCTAssertEqual(e.travelM, 0, "motion samples without steps are not walking")
    }

    func testTravelIsMonotonicAndIsAStateVariableEquality() {
        var a = OwnVelocityEstimator(), b = OwnVelocityEstimator()
        walk(&a, fromMs: 0, toMs: 4_000, hz: 2, headingDeg: 0)
        walk(&b, fromMs: 0, toMs: 4_000, hz: 2, headingDeg: 0)
        XCTAssertEqual(a, b, "the travel total is part of the estimator's state and must replay identically")
        XCTAssertGreaterThan(a.travelM, 0)
    }

    func testLogBucketsHaveNoCoordinatesOrCourse() {
        let v = OwnVelocity(eastMps: 0.9, northMps: 0.9, sigmaMps: 0.3, source: .pdr, isStationary: false, tsMs: 1)
        let b = OwnVelocityEstimator.logBuckets(v, headingAccuracyDeg: 15)
        XCTAssertEqual(b, ["speed_b": "1-1.5", "source": "pdr", "hdg_acc_b": "le20", "sigma_b": "le0.5"])
        XCTAssertEqual(OwnVelocityEstimator.headingAccuracyBucket(-1), "invalid")
        XCTAssertEqual(OwnVelocityEstimator.headingAccuracyBucket(nil), "invalid")
    }
}
