import Foundation
import XCTest
@testable import LinkUp

final class SignalParityTests: XCTestCase {
    // MARK: - Trace Fixture Schemas (`core/signal/traces/rssi_traces.json`)

    private struct RSSITracesFile: Decodable {
        let config: TraceConfig
        let traces: [RSSITrace]
    }

    private struct TraceConfig: Decodable {
        let txPowerDbm: Double
        let pathLossExponent: Double
    }

    private struct RSSITrace: Decodable {
        let name: String
        let expectedDistanceRangeM: [Double]?
        let expectedStartDistanceMaxM: Double?
        let expectedEndDistanceMinM: Double?
        let expectedStartDistanceMinM: Double?
        let expectedEndDistanceMaxM: Double?
        let expectedFinalProximity: String?
        let samplesDbm: [Double]

        enum CodingKeys: String, CodingKey {
            case name
            case expectedDistanceRangeM = "expected_distance_range_m"
            case expectedStartDistanceMaxM = "expected_start_distance_max_m"
            case expectedEndDistanceMinM = "expected_end_distance_min_m"
            case expectedStartDistanceMinM = "expected_start_distance_min_m"
            case expectedEndDistanceMaxM = "expected_end_distance_max_m"
            case expectedFinalProximity = "expected_final_proximity"
            case samplesDbm = "samples_dbm"
        }
    }

    private var rssiTracesURL: URL {
        // #filePath = <repo>/ios/LinkUpTests/SignalParityTests.swift
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // LinkUpTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
            .appendingPathComponent("core", isDirectory: true)
            .appendingPathComponent("signal", isDirectory: true)
            .appendingPathComponent("traces", isDirectory: true)
            .appendingPathComponent("rssi_traces.json")
    }

    private func loadRSSITraces() throws -> RSSITracesFile {
        let data = try Data(contentsOf: rssiTracesURL)
        return try JSONDecoder().decode(RSSITracesFile.self, from: data)
    }

    private func variance(_ values: [Double]) -> Double {
        let mean = values.reduce(0.0, +) / Double(values.count)
        return values.reduce(0.0) { acc, v in acc + (v - mean) * (v - mean) } / Double(values.count)
    }

    private func syntheticBleMac(index: UInt32, prefix: UInt8 = 0xa4) -> String {
        let b1 = prefix
        let b2 = UInt8((index >> 24) & 0xff)
        let b3 = UInt8((index >> 16) & 0xff)
        let b4 = UInt8((index >> 8) & 0xff)
        let b5 = UInt8(index & 0xff)
        let b6 = UInt8(((index &* 37) ^ 0x5a) & 0xff)
        return String(format: "%02x:%02x:%02x:%02x:%02x:%02x", b1, b2, b3, b4, b5, b6)
    }

    // MARK: - 1. RSSI 1D Kalman Filter & Distance Parity

    func testDistanceFormulaClampingAndProximityBuckets() {
        // At txPowerDbm (-59 dBm), distance is exactly 1.0 m
        XCTAssertEqual(RSSIKalmanFilter.distanceMeters(rssi: -59.0), 1.0, accuracy: 1e-12)
        // -59 - 22 = -81 dBm with n=2.2 -> 10^(22/22) = 10.0 m
        XCTAssertEqual(RSSIKalmanFilter.distanceMeters(rssi: -81.0), 10.0, accuracy: 1e-12)
        // Clamping at [0.1, 100.0]
        XCTAssertEqual(RSSIKalmanFilter.distanceMeters(rssi: 0.0), 0.1, accuracy: 1e-12)
        XCTAssertEqual(RSSIKalmanFilter.distanceMeters(rssi: -127.0), 100.0, accuracy: 1e-12)

        // Proximity buckets
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 1.5), .immediate)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 2.0), .immediate)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 5.0), .near)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 10.0), .near)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 20.0), .far)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 30.0), .far)
        XCTAssertEqual(ProximityBucket.from(distanceMeters: 45.0), .outOfRange)
    }

    func testKalmanValidationAndDtSecScaling() throws {
        var kf = RSSIKalmanFilter()
        XCTAssertNil(kf.currentRSSI)
        XCTAssertNil(kf.covariance)
        XCTAssertEqual(kf.sampleCount, 0)

        XCTAssertThrowsError(try kf.tryUpdate(rssi: .nan))
        XCTAssertThrowsError(try kf.tryUpdate(rssi: -130.0))
        XCTAssertThrowsError(try kf.tryUpdate(rssi: 127.0))
        XCTAssertThrowsError(try kf.tryUpdate(rssi: -65.0, dtSec: 0.0))
        XCTAssertThrowsError(try kf.tryUpdate(rssi: -65.0, dtSec: -1.0))

        let s1 = try kf.tryUpdate(rssi: -65.0, dtSec: 1.0)
        XCTAssertEqual(s1.smoothedRSSI, -65.0, accuracy: 1e-12)
        XCTAssertEqual(s1.covariance, 4.0, accuracy: 1e-12)
        XCTAssertEqual(s1.kalmanGain, 1.0, accuracy: 1e-12)
        XCTAssertEqual(s1.sampleCount, 1)

        // Verify exact dtSec = 5.0 scaling: qEff = 0.125 * 5 = 0.625, pPred = 4.625, k = 4.625 / 8.625
        let s2 = try kf.tryUpdate(rssi: -70.0, dtSec: 5.0)
        let expectedK = 4.625 / 8.625
        let expectedX = -65.0 + expectedK * (-70.0 - (-65.0))
        let expectedP = (1.0 - expectedK) * 4.625
        XCTAssertEqual(s2.kalmanGain, expectedK, accuracy: 1e-12)
        XCTAssertEqual(s2.smoothedRSSI, expectedX, accuracy: 1e-12)
        XCTAssertEqual(s2.covariance, expectedP, accuracy: 1e-12)
        XCTAssertEqual(s2.sampleCount, 2)
    }

    func testKalmanParityOnAllRecordedTraces() throws {
        let doc = try loadRSSITraces()
        XCTAssertEqual(doc.traces.count, 4)

        for trace in doc.traces {
            var kf = RSSIKalmanFilter(
                txPowerDbm: doc.config.txPowerDbm,
                pathLossExponent: doc.config.pathLossExponent
            )
            var filteredRssis: [Double] = []
            var distances: [Double] = []
            var last: RSSIReading?

            for sample in trace.samplesDbm {
                let reading = try kf.tryUpdate(rssi: sample)
                filteredRssis.append(reading.smoothedRSSI)
                distances.append(reading.estimatedMeters)
                last = reading
            }

            let finalReading = try XCTUnwrap(last)
            let rawVar = variance(trace.samplesDbm)
            let filtVar = variance(filteredRssis)

            switch trace.name {
            case "stationary_1m_noisy":
                XCTAssertLessThan(filtVar, rawVar * 0.30, "Expected <30% variance ratio")
                let range = try XCTUnwrap(trace.expectedDistanceRangeM)
                XCTAssertGreaterThanOrEqual(finalReading.estimatedMeters, range[0])
                XCTAssertLessThanOrEqual(finalReading.estimatedMeters, range[1])
                XCTAssertEqual(finalReading.proximity.rawValue, trace.expectedFinalProximity)

            case "stationary_5m_multipath_spike":
                let minFiltered = try XCTUnwrap(filteredRssis.min())
                XCTAssertGreaterThan(minFiltered, -80.0, "Multipath dip not attenuated enough")
                let range = try XCTUnwrap(trace.expectedDistanceRangeM)
                XCTAssertGreaterThanOrEqual(finalReading.estimatedMeters, range[0])
                XCTAssertLessThanOrEqual(finalReading.estimatedMeters, range[1])
                XCTAssertEqual(finalReading.proximity.rawValue, trace.expectedFinalProximity)

            case "walk_away_1m_to_15m":
                let startMax = try XCTUnwrap(trace.expectedStartDistanceMaxM)
                let endMin = try XCTUnwrap(trace.expectedEndDistanceMinM)
                XCTAssertLessThanOrEqual(distances[0], startMax)
                XCTAssertGreaterThanOrEqual(finalReading.estimatedMeters, endMin)
                XCTAssertGreaterThan(finalReading.estimatedMeters, distances[0] * 5.0)
                XCTAssertEqual(finalReading.proximity.rawValue, trace.expectedFinalProximity)

            case "walk_closer_15m_to_1m":
                let startMin = try XCTUnwrap(trace.expectedStartDistanceMinM)
                let endMax = try XCTUnwrap(trace.expectedEndDistanceMaxM)
                XCTAssertGreaterThanOrEqual(distances[0], startMin)
                XCTAssertLessThanOrEqual(finalReading.estimatedMeters, endMax)
                XCTAssertLessThan(finalReading.estimatedMeters, distances[0] / 5.0)

            default:
                XCTFail("Unexpected trace name: \(trace.name)")
            }
        }
    }

    func testKalmanGate1JitterAndStepConvergence() throws {
        // Part A: +/- 10 dBm stationary jitter
        var kfJitter = RSSIKalmanFilter()
        var rawJitter: [Double] = []
        var filtJitter: [Double] = []
        for i in 0..<60 {
            let noise = Double(i % 2 == 0 ? 1 : -1) * Double(6 + (i % 5))
            let z = -65.0 + noise
            rawJitter.append(z)
            filtJitter.append(try kfJitter.tryUpdate(rssi: z).smoothedRSSI)
        }
        let rawVar = variance(Array(rawJitter.dropFirst(10)))
        let filtVar = variance(Array(filtJitter.dropFirst(10)))
        XCTAssertLessThan(filtVar / rawVar, 0.30)

        // Part B: Step -55 -> -80 dBm converges >= 90% within <= 15 samples
        var kfStep = RSSIKalmanFilter()
        for _ in 0..<20 {
            _ = try kfStep.tryUpdate(rssi: -55.0)
        }
        var n90: Int?
        for i in 1...15 {
            let filtered = try kfStep.tryUpdate(rssi: -80.0).smoothedRSSI
            let pct = ((-55.0 - filtered) / (-55.0 - (-80.0))) * 100.0
            if n90 == nil && pct >= 90.0 {
                n90 = i
            }
        }
        let convergedAt = try XCTUnwrap(n90)
        XCTAssertLessThanOrEqual(convergedAt, 15)
    }

    // MARK: - 2. Compass Gating, Hysteresis & Circular EMA Parity

    func testCompassNormalizationAndWrapAround() {
        XCTAssertEqual(CompassGate.normalizeAngleDeg(0), 0)
        XCTAssertEqual(CompassGate.normalizeAngleDeg(360), 0)
        XCTAssertEqual(CompassGate.normalizeAngleDeg(-10), 350)
        XCTAssertEqual(CompassGate.normalizeAngleDeg(725.5), 5.5)

        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 355, to: 5), 10)
        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 5, to: 355), -10)
        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 358, to: 2), 4)
        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 2, to: 358), -4)
        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 0, to: 180), 180)
        XCTAssertEqual(CompassGate.shortestSignedAngleDiffDeg(from: 180, to: 0), 180)
        XCTAssertEqual(CompassGate.angularDistanceDeg(350, 20), 30)

        let inside = CompassGate.isWithinBearingWindow(headingDeg: 355, targetBearingDeg: 10, halfWindowDeg: 22.5)
        XCTAssertTrue(inside.inGate)
        XCTAssertEqual(inside.signedErrorDeg, 15)
        XCTAssertEqual(inside.absErrorDeg, 15)

        let edge = CompassGate.isWithinBearingWindow(headingDeg: 0, targetBearingDeg: 22.5, halfWindowDeg: 22.5)
        XCTAssertTrue(edge.inGate)
        XCTAssertEqual(edge.normalizedOffset, 1.0, accuracy: 1e-12)

        let outside = CompassGate.isWithinBearingWindow(headingDeg: 0, targetBearingDeg: 23.0, halfWindowDeg: 22.5)
        XCTAssertFalse(outside.inGate)
    }

    func testCompassGateHysteresisAndCircularEMA() {
        var gate = CompassGate(halfWindowDeg: 22.5, hysteresisDeg: 3.0)
        // Outside initially
        XCTAssertFalse(gate.evaluate(headingDeg: 0, targetBearingDeg: 24.0).inGate)
        // Enter gate at 20° (<= 22.5°)
        XCTAssertTrue(gate.evaluate(headingDeg: 0, targetBearingDeg: 20.0).inGate)
        // Drift to 24.5° (<= 22.5 + 3.0 = 25.5°) -> stays IN gate
        XCTAssertTrue(gate.evaluate(headingDeg: 0, targetBearingDeg: 24.5).inGate)
        // Boundary 25.5° -> stays IN gate
        XCTAssertTrue(gate.evaluate(headingDeg: 0, targetBearingDeg: 25.5).inGate)
        // Drift to 26.0° (> 25.5°) -> exits gate
        XCTAssertFalse(gate.evaluate(headingDeg: 0, targetBearingDeg: 26.0).inGate)
        // Return to 24.0° -> stays OUT until <= 22.5°
        XCTAssertFalse(gate.evaluate(headingDeg: 0, targetBearingDeg: 24.0).inGate)
        XCTAssertTrue(gate.evaluate(headingDeg: 0, targetBearingDeg: 22.0).inGate)

        // Circular EMA across North: 358° and 2° with alpha=0.5 -> 0° (NOT 180°)
        let smoothed = CompassGate.circularEmaStepDeg(prevHeadingDeg: 358, newHeadingDeg: 2, alpha: 0.5)
        XCTAssertLessThan(CompassGate.angularDistanceDeg(smoothed, 0), 1e-9)

        // Stateful smoothing across North
        var smoothedGate = CompassGate(halfWindowDeg: 22.5, hysteresisDeg: 3.0, smoothingAlpha: 0.5)
        _ = smoothedGate.evaluate(headingDeg: 358, targetBearingDeg: 0)
        let second = smoothedGate.evaluate(headingDeg: 2, targetBearingDeg: 0)
        XCTAssertLessThan(CompassGate.angularDistanceDeg(second.headingDeg, 0), 1e-9)
        XCTAssertTrue(second.inGate)
    }

    // MARK: - 3. HyperLogLog Passive Crowd Estimator & StageCrowdAggregator Parity

    func testHLLGoldenVectorAndAddressNormalization() {
        let a = HyperLogLogCrowdEstimator.normalizeBleAddress("aa:bb:cc:dd:ee:ff")
        let b = HyperLogLogCrowdEstimator.normalizeBleAddress("AA-BB-CC-DD-EE-FF")
        let c = HyperLogLogCrowdEstimator.normalizeBleAddress("  AABBCCDDEEFF  ")

        XCTAssertEqual(a, b)
        XCTAssertEqual(b, c)
        XCTAssertEqual(HyperLogLogCrowdEstimator.hash64(a), HyperLogLogCrowdEstimator.hash64(b))

        // Cross-platform golden vector from core/signal/hll.mjs
        let golden = HyperLogLogCrowdEstimator.hash64(
            HyperLogLogCrowdEstimator.normalizeBleAddress("AA:BB:CC:DD:EE:FF")
        )
        XCTAssertEqual(golden, 0xaf8dd0b76162d85f)
    }

    func testHLLPrecision11MemorySerializationAndLosslessMerge() throws {
        var full = HyperLogLogCrowdEstimator()
        var partA = HyperLogLogCrowdEstimator()
        var partB = HyperLogLogCrowdEstimator()

        XCTAssertEqual(full.precision, 11)
        XCTAssertEqual(full.memoryBytes, 2048)
        XCTAssertEqual(full.serializedBytes, 2049)

        for i: UInt32 in 0..<6_000 {
            let mac = syntheticBleMac(index: i, prefix: 0x11)
            full.observe(address: mac)
            partA.observe(address: mac)
        }
        for i: UInt32 in 4_000..<10_000 {
            let mac = syntheticBleMac(index: i, prefix: 0x11)
            full.observe(address: mac)
            partB.observe(address: mac)
        }

        let wire = partB.serialize()
        XCTAssertEqual(wire.count, 2049)
        let decodedB = try HyperLogLogCrowdEstimator.deserialize(wire)
        XCTAssertEqual(decodedB.registers, partB.registers)

        try partA.merge(decodedB)
        XCTAssertEqual(partA.registers, full.registers)
        XCTAssertEqual(partA.estimatedCountDouble, full.estimatedCountDouble, accuracy: 1e-12)

        // Precision mismatch must throw
        let p10 = HyperLogLogCrowdEstimator(precision: 10)
        XCTAssertThrowsError(try partA.merge(p10)) { error in
            XCTAssertEqual(error as? SignalError, .precisionMismatch(expected: 11, actual: 10))
        }
    }

    func testHLLTenThousandSyntheticIDsAccuracyAndDuplicateInvariance() {
        let count = 10_000
        var hll = HyperLogLogCrowdEstimator()
        XCTAssertEqual(hll.memoryBytes, 2048)

        for i: UInt32 in 0..<UInt32(count) {
            hll.observe(address: syntheticBleMac(index: i, prefix: 0xaa))
        }
        let regsBeforeDup = hll.registers
        let estBeforeDup = hll.estimatedCountDouble

        // Re-insert 5,000 duplicates in mixed case/delimiter format -> zero drift
        for i: UInt32 in 0..<5_000 {
            let alt = syntheticBleMac(index: i, prefix: 0xaa)
                .replacingOccurrences(of: ":", with: "-")
                .uppercased()
            hll.observe(address: alt)
        }
        XCTAssertEqual(hll.registers, regsBeforeDup)
        XCTAssertEqual(hll.estimatedCountDouble, estBeforeDup, accuracy: 1e-12)

        let relErr = abs(estBeforeDup - Double(count)) / Double(count)
        XCTAssertLessThanOrEqual(relErr, 0.05, "HLL 10k relative error \(relErr * 100)% exceeded 5%")
        XCTAssertEqual(hll.memoryBytes, 2048)
    }

    func testStageCrowdAggregatorPerStageAndTotalUnique() {
        var agg = StageCrowdAggregator(precision: 11)

        // main-stage: 1,500 unique devices (PACKED)
        for i: UInt32 in 0..<1_500 {
            agg.observe(stageId: "main-stage", deviceAddress: syntheticBleMac(index: i, prefix: 0xc1))
        }
        // tent-a: 400 unique devices, 200 overlapping main-stage (HIGH)
        for i: UInt32 in 1_300..<1_700 {
            agg.observe(stageId: "tent-a", deviceAddress: syntheticBleMac(index: i, prefix: 0xc1))
        }
        // chill-zone: 25 unique devices (LOW)
        for i: UInt32 in 2_000..<2_025 {
            agg.observe(stageId: "chill-zone", deviceAddress: syntheticBleMac(index: i, prefix: 0xc1))
        }

        let mainEst = agg.estimateStage("main-stage")
        let tentEst = agg.estimateStage("tent-a")
        let chillEst = agg.estimateStage("chill-zone")
        let totalEst = agg.estimateTotalUnique()

        XCTAssertEqual(mainEst.crowdLevel, .packed)
        XCTAssertEqual(tentEst.crowdLevel, .high)
        XCTAssertEqual(chillEst.crowdLevel, .low)
        XCTAssertEqual(CrowdLevel.classify(estimatedCount: 100), .moderate)

        // True total unique = 1700 (0..1699) + 25 (2000..2024) = 1725
        let totalErr = abs(Double(totalEst.estimatedCount) - 1725.0) / 1725.0
        XCTAssertLessThanOrEqual(totalErr, 0.05)
        XCTAssertEqual(totalEst.stageCount, 3)
        XCTAssertEqual(totalEst.totalMemoryBytes, 3 * 2048)
    }
}
