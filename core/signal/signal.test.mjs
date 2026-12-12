import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { dirname, join } from 'node:path';

import {
  RssiKalmanFilter,
  rssiToDistanceMeters,
  distanceToProximityBucket,
  CompassGate,
  normalizeAngleDeg,
  shortestSignedAngleDiffDeg,
  angularDistanceDeg,
  isWithinBearingWindow,
  circularEmaStepDeg,
  HyperLogLog,
  StageCrowdAggregator,
  normalizeBleAddress,
  hash64,
  classifyCrowdLevel,
} from './index.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
const tracesDoc = JSON.parse(
  readFileSync(join(__dirname, 'traces', 'rssi_traces.json'), 'utf8')
);

function variance(values) {
  const mean = values.reduce((a, b) => a + b, 0) / values.length;
  return values.reduce((acc, v) => acc + (v - mean) ** 2, 0) / values.length;
}

function syntheticBleMac(index, prefix = 0xa4) {
  const b1 = prefix & 0xff;
  const b2 = (index >>> 24) & 0xff;
  const b3 = (index >>> 16) & 0xff;
  const b4 = (index >>> 8) & 0xff;
  const b5 = index & 0xff;
  const b6 = ((index * 37) ^ 0x5a) & 0xff;
  return [b1, b2, b3, b4, b5, b6]
    .map((b) => b.toString(16).padStart(2, '0'))
    .join(':');
}

// ---------------------------------------------------------------------------
// 1. RSSI 1D Kalman Filter & Distance Tests
// ---------------------------------------------------------------------------

test('rssiToDistanceMeters matches log-distance formula and clamps bounds', () => {
  // At txPowerDbm (-59 dBm), distance is exactly 1.0 m
  assert.ok(Math.abs(rssiToDistanceMeters(-59.0) - 1.0) < 1e-12);
  // -59 - 22 = -81 dBm with n=2.2 -> 10^(22/22) = 10.0 m
  assert.ok(Math.abs(rssiToDistanceMeters(-81.0) - 10.0) < 1e-12);
  // Clamping at lower and upper bounds
  assert.equal(rssiToDistanceMeters(0.0), 0.1);
  assert.equal(rssiToDistanceMeters(-127.0), 100.0);
  // Proximity buckets
  assert.equal(distanceToProximityBucket(1.5), 'IMMEDIATE');
  assert.equal(distanceToProximityBucket(5.0), 'NEAR');
  assert.equal(distanceToProximityBucket(20.0), 'FAR');
  assert.equal(distanceToProximityBucket(45.0), 'OUT_OF_RANGE');
});

test('RssiKalmanFilter validates inputs and supports dtSec scaling', () => {
  const kf = new RssiKalmanFilter();
  assert.equal(kf.state(), null);
  assert.throws(() => kf.update(Number.NaN), RangeError);
  assert.throws(() => kf.update(-130), RangeError);
  assert.throws(() => kf.update(127), RangeError);
  assert.throws(() => kf.update(-65, 0), RangeError);
  assert.throws(() => kf.update(-65, -1), RangeError);

  const s1 = kf.update(-65, 1.0);
  assert.equal(s1.filteredRssiDbm, -65);
  assert.equal(s1.kalmanGain, 1.0);
  assert.equal(s1.sampleCount, 1);

  const s2 = kf.update(-70, 5.0);
  assert.ok(s2.filteredRssiDbm < -65 && s2.filteredRssiDbm > -70);
  assert.ok(s2.covariance > 0 && s2.covariance < s1.covariance);
});

test('RssiKalmanFilter passes all recorded RSSI traces', () => {
  for (const trace of tracesDoc.traces) {
    const kf = new RssiKalmanFilter(tracesDoc.config);
    const filteredRssis = [];
    const distances = [];
    let last = null;

    for (const sample of trace.samples_dbm) {
      last = kf.update(sample);
      filteredRssis.push(last.filteredRssiDbm);
      distances.push(last.distanceM);
    }

    const rawVar = variance(trace.samples_dbm);
    const filtVar = variance(filteredRssis);

    if (trace.name === 'stationary_1m_noisy') {
      assert.ok(
        filtVar < rawVar * 0.35,
        `expected strong variance reduction: raw=${rawVar.toFixed(2)}, filt=${filtVar.toFixed(2)}`
      );
      const [lo, hi] = trace.expected_distance_range_m;
      assert.ok(last.distanceM >= lo && last.distanceM <= hi, `dist=${last.distanceM}`);
      assert.equal(last.proximity, trace.expected_final_proximity);
    } else if (trace.name === 'stationary_5m_multipath_spike') {
      // Multipath -95 dBm dip must be attenuated so filtered RSSI never drops below -80 dBm
      const minFiltered = Math.min(...filteredRssis);
      assert.ok(minFiltered > -80.0, `spike not damped enough: minFiltered=${minFiltered.toFixed(2)}`);
      const [lo, hi] = trace.expected_distance_range_m;
      assert.ok(last.distanceM >= lo && last.distanceM <= hi, `dist=${last.distanceM}`);
      assert.equal(last.proximity, trace.expected_final_proximity);
    } else if (trace.name === 'walk_away_1m_to_15m') {
      assert.ok(distances[0] <= trace.expected_start_distance_max_m);
      assert.ok(last.distanceM >= trace.expected_end_distance_min_m);
      assert.ok(last.distanceM > distances[0] * 5.0);
      assert.equal(last.proximity, trace.expected_final_proximity);
    } else if (trace.name === 'walk_closer_15m_to_1m') {
      assert.ok(distances[0] >= trace.expected_start_distance_min_m);
      assert.ok(last.distanceM <= trace.expected_end_distance_max_m);
      assert.ok(last.distanceM < distances[0] / 5.0);
    }
  }
});

// ---------------------------------------------------------------------------
// 2. Compass Gating & Circular Heading Tests
// ---------------------------------------------------------------------------

test('Compass angle normalization and wrap-around differences', () => {
  assert.equal(normalizeAngleDeg(0), 0);
  assert.equal(normalizeAngleDeg(360), 0);
  assert.equal(normalizeAngleDeg(-10), 350);
  assert.equal(normalizeAngleDeg(725.5), 5.5);

  assert.equal(shortestSignedAngleDiffDeg(355, 5), 10);
  assert.equal(shortestSignedAngleDiffDeg(5, 355), -10);
  assert.equal(shortestSignedAngleDiffDeg(0, 180), 180);
  assert.equal(shortestSignedAngleDiffDeg(180, 0), 180);
  assert.equal(angularDistanceDeg(350, 20), 30);
});

test('isWithinBearingWindow handles wrap-around and boundaries', () => {
  const inside = isWithinBearingWindow(355, 10, 22.5);
  assert.equal(inside.inGate, true);
  assert.equal(inside.signedErrorDeg, 15);
  assert.equal(inside.absErrorDeg, 15);

  const edge = isWithinBearingWindow(0, 22.5, 22.5);
  assert.equal(edge.inGate, true);
  assert.equal(edge.normalizedOffset, 1.0);

  const outside = isWithinBearingWindow(0, 23.0, 22.5);
  assert.equal(outside.inGate, false);
});

test('CompassGate hysteresis prevents boundary flicker and circular EMA wraps cleanly', () => {
  const gate = new CompassGate({ halfWindowDeg: 22.5, hysteresisDeg: 3.0 });
  // Outside initially
  assert.equal(gate.evaluate(0, 24.0).inGate, false);
  // Enter gate at 20°
  assert.equal(gate.evaluate(0, 20.0).inGate, true);
  // Drift to 24.5° (within 22.5 + 3.0 = 25.5°) -> stays IN gate
  assert.equal(gate.evaluate(0, 24.5).inGate, true);
  // Drift to 26.0° (> 25.5°) -> exits gate
  assert.equal(gate.evaluate(0, 26.0).inGate, false);
  // Return to 24.0° -> stays OUT until <= 22.5°
  assert.equal(gate.evaluate(0, 24.0).inGate, false);
  assert.equal(gate.evaluate(0, 22.0).inGate, true);

  // Circular EMA across North: 358° and 2° with alpha=0.5 should average to 0° (NOT 180°)
  const smoothed = circularEmaStepDeg(358, 2, 0.5);
  assert.ok(angularDistanceDeg(smoothed, 0) < 1e-9, `got ${smoothed}`);
});

// ---------------------------------------------------------------------------
// 3. HyperLogLog Passive Crowd Estimator & Per-Stage Aggregation Tests
// ---------------------------------------------------------------------------

test('BLE address normalization and deterministic 64-bit hash parity', () => {
  const a = normalizeBleAddress('aa:bb:cc:dd:ee:ff');
  const b = normalizeBleAddress('AA-BB-CC-DD-EE-FF');
  const c = normalizeBleAddress('  AABBCCDDEEFF  ');
  assert.deepEqual(a, b);
  assert.deepEqual(b, c);
  assert.equal(hash64(a), hash64(b));

  // Golden hash vector for cross-platform Kotlin/Swift parity verification
  const golden = hash64(normalizeBleAddress('AA:BB:CC:DD:EE:FF'));
  assert.equal(golden, 0xaf8dd0b76162d85fn);
});

test('HyperLogLog accuracy <= 5% on 10,000 synthetic BLE IDs with stated memory', () => {
  const N = 10_000;
  const hll = new HyperLogLog(11); // default p=11 -> 2048 bytes (2 KB)

  assert.equal(hll.memoryBytes(), 2048);
  assert.equal(hll.serializedBytes(), 2049);

  // Add 10,000 unique synthetic BLE MACs, plus 5,000 duplicate re-sightings
  for (let i = 0; i < N; i++) {
    hll.add(syntheticBleMac(i, 0xaa));
  }
  for (let i = 0; i < 5_000; i++) {
    // Re-sightings in mixed delimiter/case format must not inflate count
    hll.add(syntheticBleMac(i, 0xaa).replace(/:/g, '-').toUpperCase());
  }

  const est = hll.estimate();
  const relErr = Math.abs(est - N) / N;
  assert.ok(
    relErr <= 0.05,
    `HLL 10k error ${(relErr * 100).toFixed(2)}% exceeded 5% (est=${est.toFixed(1)}, mem=${hll.memoryBytes()}B)`
  );

  // Second independent 10k synthetic set with different OUI prefix
  const hll2 = new HyperLogLog(11);
  for (let i = 0; i < N; i++) {
    hll2.add(syntheticBleMac(i + 50_000, 0xde));
  }
  const est2 = hll2.estimate();
  const relErr2 = Math.abs(est2 - N) / N;
  assert.ok(
    relErr2 <= 0.05,
    `HLL 10k set#2 error ${(relErr2 * 100).toFixed(2)}% exceeded 5% (est=${est2.toFixed(1)})`
  );
});

test('HyperLogLog merge and serialization round-trip are exact', () => {
  const full = new HyperLogLog(11);
  const partA = new HyperLogLog(11);
  const partB = new HyperLogLog(11);

  for (let i = 0; i < 6000; i++) {
    const mac = syntheticBleMac(i, 0x11);
    full.add(mac);
    partA.add(mac);
  }
  for (let i = 4000; i < 10000; i++) {
    const mac = syntheticBleMac(i, 0x11);
    full.add(mac);
    partB.add(mac);
  }

  // Round-trip partB through bytes before merging
  const wire = partB.toBytes();
  assert.equal(wire.length, 2049);
  const decodedB = HyperLogLog.fromBytes(wire);

  partA.merge(decodedB);
  assert.deepEqual(partA.registers, full.registers);
  assert.equal(partA.estimate(), full.estimate());
});

test('StageCrowdAggregator aggregates per stage and deduplicates festival-wide union', () => {
  const agg = new StageCrowdAggregator({ precision: 11 });

  // main-stage: 1,500 unique devices (PACKED)
  for (let i = 0; i < 1500; i++) {
    agg.observe('main-stage', syntheticBleMac(i, 0xc1));
  }
  // tent-a: 400 unique devices, 200 of which also visited main-stage (HIGH)
  for (let i = 1300; i < 1700; i++) {
    agg.observe('tent-a', syntheticBleMac(i, 0xc1));
  }
  // chill-zone: 25 unique devices (LOW)
  for (let i = 2000; i < 2025; i++) {
    agg.observe('chill-zone', syntheticBleMac(i, 0xc1));
  }

  const mainEst = agg.estimateStage('main-stage');
  const tentEst = agg.estimateStage('tent-a');
  const chillEst = agg.estimateStage('chill-zone');
  const totalEst = agg.estimateTotalUnique();

  assert.equal(mainEst.crowdLevel, 'PACKED');
  assert.equal(tentEst.crowdLevel, 'HIGH');
  assert.equal(chillEst.crowdLevel, 'LOW');
  assert.equal(classifyCrowdLevel(100), 'MODERATE');

  // True total unique = 1700 (0..1699) + 25 (2000..2024) = 1725
  const totalErr = Math.abs(totalEst.estimatedCount - 1725) / 1725;
  assert.ok(
    totalErr <= 0.05,
    `Total unique error ${(totalErr * 100).toFixed(2)}% exceeded 5% (est=${totalEst.estimatedCount})`
  );
  assert.equal(totalEst.stageCount, 3);
  assert.equal(totalEst.totalMemoryBytes, 3 * 2048);
});
