import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CAL2_CONSTANTS,
  Cal2RssiTracker,
  RssiP75Prefilter,
  classifyRssiBand,
  formatProximityDisplay,
  p75OfSorted,
  rssiToCal2DistanceMeters,
  txPowerForPlatform,
} from './cal2_rssi.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const VECTORS = JSON.parse(
  fs.readFileSync(path.join(__dirname, 'traces', 'cal2_rssi_vectors.json'), 'utf8'),
);

test('p75 prefilter absorbs 2-sample body dip while stationary', () => {
  const pre = new RssiP75Prefilter(2.0);
  assert.equal(p75OfSorted([-95, -70]), -70);
  assert.equal(p75OfSorted([-95, -95, -70, -70]), -70);
  for (let i = 0; i < 6; i++) pre.push(-70, i * 0.2);
  assert.equal(pre.push(-95, 1.2), -70);
  assert.equal(pre.push(-95, 1.4), -70);
});

test('all CAL-2 hysteresis & display vectors match reference', () => {
  for (const v of VECTORS.hysteresis_vectors) {
    assert.equal(classifyRssiBand(v.rssi, v.current), v.expected);
  }
  for (const d of VECTORS.display_vectors) {
    assert.equal(formatProximityDisplay(d.band, d.distance_m), d.expected);
    if (d.band !== 'IMMEDIATE') {
      assert.ok(!d.expected.includes('m'), `Non-IMMEDIATE band must hide meters: ${d.expected}`);
    }
  }
});

test('all CAL-2 step-response, body-dip, and timeout scenarios replay within 1e-5 dB', () => {
  for (const sc of VECTORS.scenarios) {
    const tracker = new Cal2RssiTracker({ txPowerDbm: sc.tx_power_dbm });
    for (const st of sc.steps) {
      if (st.op === 'sample') {
        const out = tracker.update(st.rssi, st.t);
        assert.ok(Math.abs(out.prefilteredRssiDbm - st.expected.prefiltered_rssi) <= 1e-5);
        assert.ok(Math.abs(out.filteredRssiDbm - st.expected.filtered_rssi) <= 1e-5);
        assert.equal(out.band, st.expected.band);
        assert.equal(out.displayText, st.expected.display_text);
        if (typeof st.expected.distance_m === 'number') {
          assert.ok(Math.abs(out.distanceM - st.expected.distance_m) <= 1e-5);
        }
      } else if (st.op === 'check_timeout') {
        assert.equal(tracker.bandAt(st.now), st.expected.band);
      }
    }
    if (sc.id === 'body_dip_95dbm_no_flicker') {
      const bands = sc.steps.filter((s) => s.op === 'sample').map((s) => s.expected.band);
      assert.ok(bands.every((b) => b === 'NEAR'), `Body dip must never flicker to FAR: ${bands}`);
    }
  }
});

test('CAL2_CONSTANTS exposes expected Q/R and UNCALIBRATED txPower values', () => {
  assert.equal(CAL2_CONSTANTS.processNoiseQPerSec, 0.8);
  assert.equal(CAL2_CONSTANTS.measurementNoiseR, 25.0);
  assert.equal(CAL2_CONSTANTS.txPowerAndroidDbm, -56.0);
  assert.equal(CAL2_CONSTANTS.txPowerIosDbm, -60.0);
  assert.equal(CAL2_CONSTANTS.timeoutSec, 30.0);
  assert.equal(CAL2_CONSTANTS.breakpointDistanceM, 1.0);
});

test('RADAR-CAL-1: distanceM is strictly monotonic across -65/-65.1 dBm and respects peerPlatform txPower', () => {
  for (const v of VECTORS.platform_tx_vectors) {
    assert.equal(txPowerForPlatform(v.peer_platform), v.expected_tx_power_dbm);
  }
  const iosTracker = new Cal2RssiTracker({ peerPlatform: 'ios' });
  assert.equal(iosTracker.txPowerDbm, CAL2_CONSTANTS.txPowerIosDbm);
  const androidTracker = new Cal2RssiTracker({ peerPlatform: 'android' });
  assert.equal(androidTracker.txPowerDbm, CAL2_CONSTANTS.txPowerAndroidDbm);

  // Verify every vector and strict monotonicity per platform (no 2.82 -> 2.17 m backward jump)
  for (const platform of ['android', 'ios']) {
    const rows = VECTORS.distance_monotonicity_vectors.filter((r) => r.peer_platform === platform);
    assert.ok(rows.length >= 10);
    let prevDist = 0;
    for (const r of rows) {
      const actual = rssiToCal2DistanceMeters(r.filtered_rssi, r.tx_power_dbm);
      assert.ok(Math.abs(actual - r.expected_distance_m) <= 1e-5);
      assert.ok(actual > prevDist, `distanceM must strictly increase as RSSI drops (${platform} @ ${r.filtered_rssi}: ${actual} <= ${prevDist})`);
      prevDist = actual;
    }
  }
});
