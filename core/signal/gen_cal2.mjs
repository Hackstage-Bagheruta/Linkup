#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) shared CAL-2 step-response,
 * body-dip, hysteresis, and 30 s timeout parity vectors in
 * core/signal/traces/cal2_rssi_vectors.json.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CAL2_CONSTANTS,
  Cal2RssiTracker,
  classifyRssiBand,
  formatProximityDisplay,
  rssiToCal2DistanceMeters,
  txPowerForPlatform,
} from './cal2_rssi.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'cal2_rssi_vectors.json');

function round6(x) {
  return Math.round(x * 1e6) / 1e6;
}

function runScenario(id, txPowerDbm, events) {
  const tracker = new Cal2RssiTracker({ txPowerDbm });
  const steps = [];
  for (const ev of events) {
    if (ev.op === 'sample') {
      const out = tracker.update(ev.rssi, ev.t);
      steps.push({
        op: 'sample',
        t: ev.t,
        rssi: ev.rssi,
        expected: {
          prefiltered_rssi: round6(out.prefilteredRssiDbm),
          filtered_rssi: round6(out.filteredRssiDbm),
          band: out.band,
          display_text: out.displayText,
          distance_m: round6(out.distanceM),
        },
      });
    } else if (ev.op === 'check_timeout') {
      const band = tracker.bandAt(ev.now);
      steps.push({
        op: 'check_timeout',
        now: ev.now,
        expected: { band },
      });
    }
  }
  return { id, tx_power_dbm: txPowerDbm, steps };
}

function buildVectors() {
  // 1. Step response: 5 Hz advertising (dt = 0.2 s), walk from Very close (-56 dBm) -> Far (-84 dBm)
  const stepAway = [];
  for (let i = 0; i < 10; i++) stepAway.push({ op: 'sample', t: round6(i * 0.2), rssi: -56 });
  for (let i = 10; i < 40; i++) stepAway.push({ op: 'sample', t: round6(i * 0.2), rssi: -84 });

  // 2. Rate invariance / dtSec parity: 1 Hz (dt = 1.0 s) step from -56 -> -84
  const step1Hz = [];
  for (let i = 0; i < 4; i++) step1Hz.push({ op: 'sample', t: i * 1.0, rssi: -56 });
  for (let i = 4; i < 14; i++) step1Hz.push({ op: 'sample', t: i * 1.0, rssi: -84 });

  // 3. Body/pocket -95 dBm dip at 5 Hz while standing in Nearby (-70 dBm): must NOT flicker to FAR!
  const bodyDip = [];
  for (let i = 0; i < 12; i++) bodyDip.push({ op: 'sample', t: round6(i * 0.2), rssi: -70 });
  bodyDip.push({ op: 'sample', t: 2.4, rssi: -95 });
  bodyDip.push({ op: 'sample', t: 2.6, rssi: -95 });
  for (let i = 14; i < 20; i++) bodyDip.push({ op: 'sample', t: round6(i * 0.2), rssi: -70 });

  // 4. Hysteresis around -62/-65 dBm and -78/-81 dBm boundaries (3 dB exit guard)
  const hysteresisChecks = [
    { current: 'OUT_OF_RANGE', rssi: -62.0, expected: 'IMMEDIATE' },
    { current: 'IMMEDIATE', rssi: -63.0, expected: 'IMMEDIATE' },
    { current: 'IMMEDIATE', rssi: -64.9, expected: 'IMMEDIATE' },
    { current: 'IMMEDIATE', rssi: -65.1, expected: 'NEAR' },
    { current: 'NEAR', rssi: -63.0, expected: 'NEAR' },
    { current: 'NEAR', rssi: -62.0, expected: 'IMMEDIATE' },
    { current: 'NEAR', rssi: -78.5, expected: 'NEAR' },
    { current: 'NEAR', rssi: -80.9, expected: 'NEAR' },
    { current: 'NEAR', rssi: -81.1, expected: 'FAR' },
    { current: 'FAR', rssi: -79.0, expected: 'FAR' },
    { current: 'FAR', rssi: -78.0, expected: 'NEAR' },
  ].map((c) => ({ ...c, verified: classifyRssiBand(c.rssi, c.current) }));

  for (const c of hysteresisChecks) {
    if (c.verified !== c.expected) {
      throw new Error(`Hysteresis mismatch for ${JSON.stringify(c)}`);
    }
  }

  // 5. 30 s timeout -> OUT_OF_RANGE, then fresh recovery on new advert
  const timeoutScenario = [
    { op: 'sample', t: 100.0, rssi: -58 },
    { op: 'check_timeout', now: 129.9 },
    { op: 'check_timeout', now: 130.1 },
    { op: 'sample', t: 135.0, rssi: -72 },
  ];

  return {
    generator: 'core/signal/gen_cal2.mjs',
    source: 'docs/research/crowd-calibration.md (§1 points 4-5, §2.1, §7, §8 — CAL-2 63ec22e0)',
    constants: {
      ...CAL2_CONSTANTS,
      uncalibrated: [
        'txPowerAndroidDbm',
        'txPowerIosDbm',
        'rxOffsetAndroidDbm',
        'rxOffsetIosDbm',
        'pathLossCrowdN',
      ],
    },
    p75_rule: 'sort ascending samples in [t - 2.0, t]; pick index floor((3 * n - 1) / 4)',
    hysteresis_rule: 'IMMEDIATE >= -62 (exit < -65), NEAR >= -78 (exit < -81), FAR < -78, > 30 s -> OUT_OF_RANGE',
    hysteresis_vectors: hysteresisChecks.map(({ current, rssi, expected }) => ({ current, rssi, expected })),
    display_vectors: [
      { band: 'IMMEDIATE', distance_m: 1.2, expected: formatProximityDisplay('IMMEDIATE', 1.2) },
      { band: 'IMMEDIATE', distance_m: 0.3, expected: formatProximityDisplay('IMMEDIATE', 0.3) },
      { band: 'NEAR', distance_m: 4.7, expected: formatProximityDisplay('NEAR', 4.7) },
      { band: 'FAR', distance_m: 18.0, expected: formatProximityDisplay('FAR', 18.0) },
      { band: 'OUT_OF_RANGE', distance_m: 50.0, expected: formatProximityDisplay('OUT_OF_RANGE', 50.0) },
    ],
    platform_tx_vectors: [
      { peer_platform: 'ios', expected_tx_power_dbm: txPowerForPlatform('ios') },
      { peer_platform: 'android', expected_tx_power_dbm: txPowerForPlatform('android') },
      { peer_platform: 'unknown', expected_tx_power_dbm: txPowerForPlatform('unknown') },
    ],
    distance_monotonicity_vectors: [
      ...['android', 'ios'].flatMap((platform) => {
        const tx = txPowerForPlatform(platform);
        const rssis = [-40.0, -56.0, -60.0, -62.0, -65.0, -65.1, -73.0, -75.0, -85.0, -90.0];
        return rssis.map((rssi) => ({
          peer_platform: platform,
          tx_power_dbm: tx,
          filtered_rssi: rssi,
          expected_distance_m: round6(rssiToCal2DistanceMeters(rssi, tx)),
        }));
      }),
    ],
    scenarios: [
      runScenario('step_away_5hz_android_tx', CAL2_CONSTANTS.txPowerAndroidDbm, stepAway),
      runScenario('step_away_1hz_ios_tx', CAL2_CONSTANTS.txPowerIosDbm, step1Hz),
      runScenario('body_dip_95dbm_no_flicker', CAL2_CONSTANTS.txPowerAndroidDbm, bodyDip),
      runScenario('timeout_30s_and_recovery', CAL2_CONSTANTS.txPowerAndroidDbm, timeoutScenario),
    ],
  };
}

const json = `${JSON.stringify(buildVectors(), null, 2)}\n`;
if (process.argv.includes('--check')) {
  const existing = fs.readFileSync(OUT_PATH, 'utf8');
  if (existing !== json) {
    console.error('cal2_rssi_vectors.json is out of date; run node core/signal/gen_cal2.mjs');
    process.exit(1);
  }
  console.log('cal2_rssi_vectors.json matches generator byte-for-byte.');
} else {
  fs.writeFileSync(OUT_PATH, json, 'utf8');
  console.log(`Wrote ${OUT_PATH} (${json.length} bytes)`);
}
