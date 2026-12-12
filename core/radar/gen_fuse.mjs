#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/fuse_vectors.json,
 * the shared LOC-FUSE vectors for iOS and Android (docs/spec/LOC-FUSE.md).
 *
 *   node core/radar/gen_fuse.mjs          # write
 *   node core/radar/gen_fuse.mjs --check  # verify, exit 1 on drift
 *
 * Every expected value here is produced by core/radar/fuse.mjs itself; the ports must reproduce it.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { FUSE, fuseLocations, plotR6Fused } from './fuse.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'fuse_vectors.json');

// Nibiru main stage (same anchor as the RADAR-3/RADAR-6 vectors) and 100 m due east of it.
const STAGE = { lat: 43.96585, lon: 28.64305 };
const E100 = { lat: 43.96585, lon: 28.64305 + 100 / (111320 * Math.cos((43.96585 * Math.PI) / 180)) };
const N500 = { lat: STAGE.lat + 500 / 111320, lon: STAGE.lon };
const S500 = { lat: STAGE.lat - 500 / 111320, lon: STAGE.lon };
const NE4 = { lat: STAGE.lat + 4 / 111320, lon: STAGE.lon + 4 / (111320 * Math.cos((STAGE.lat * Math.PI) / 180)) };

const T = 1000; // `now` for every fuse case (local seconds)

const src = (source, p, accM, ageSec) => ({ source, lat: p.lat, lon: p.lon, accM, at: T - ageSec });

function fuseCase(id, note, sources, opts) {
  const input = opts == null ? { now: T, sources } : { now: T, sources, k: opts.k };
  return { id, note, input, expected: fuseLocations(sources, T, opts) };
}

const fuse = [
  fuseCase(
    'human_lead_abc_rejects_c',
    'The human lead example: A=(1,2), B=(1,2) agree, C=(4,6) is eliminated from the average',
    [src('ble', { lat: 1, lon: 2 }, 10, 4), src('net', { lat: 1, lon: 2 }, 12, 20), src('rssi', { lat: 4, lon: 6 }, 10, 2)],
  ),
  fuseCase(
    'all_agree_three_sources',
    'BLE + NET + RSSI all inside the gate: weighted mean of the three, accuracy never better than the best method',
    [src('ble', STAGE, 6, 3), src('net', NE4, 10, 12), src('rssi', NE4, 15, 5)],
  ),
  fuseCase('single_source_ble', 'One method only: the fix is passed through unchanged', [src('ble', STAGE, 8, 2)]),
  fuseCase(
    'two_conflict_keeps_more_precise',
    'Two contradictory methods: the more precise one wins and the result is flagged conflict=true',
    [src('ble', STAGE, 8, 3), src('rssi', E100, 5, 2)],
  ),
  fuseCase(
    'two_agree_both_used',
    'Two methods 6 m apart with 8 m / 10 m accuracy are consistent, so nothing is rejected',
    [src('ble', STAGE, 8, 3), src('net', NE4, 10, 30)],
  ),
  fuseCase(
    'ble_stale_net_fresh_both_used',
    'A 40 s old BLE fix is still inside its 45 s TTL while a 5 s old NET fix is fresher: both stay in',
    [src('ble', STAGE, 9, 40), src('net', NE4, 9, 5)],
  ),
  fuseCase(
    'all_expired_returns_null',
    'BLE 50 s (> 45), NET 70 s (> 60), RSSI 11 s (> 10): no usable method, so no fix at all',
    [src('ble', STAGE, 8, 50), src('net', NE4, 9, 70), src('rssi', NE4, 12, 11)],
  ),
  fuseCase(
    'invalid_and_unknown_dropped',
    'NaN coordinates, a zero accuracy, a NaN timestamp and an unknown method (uwb) are all ignored',
    [
      { source: 'ble', lat: Number.NaN, lon: 28.64305, accM: 8, at: T - 2 },
      src('net', NE4, 0, 4),
      { source: 'rssi', lat: STAGE.lat, lon: STAGE.lon, accM: 12, at: Number.NaN },
      src('uwb', STAGE, 2, 1),
    ],
  ),
  fuseCase(
    'rssi_huge_acc_does_not_shift_centre',
    'A 100 m RSSI estimate with 200 m accuracy (w = 1/40000) moves the BLE fix by centimetres, not metres',
    [src('ble', STAGE, 8, 3), src('rssi', E100, 200, 4)],
  ),
  fuseCase(
    'three_split_no_consensus',
    'BLE with nobody agreeing: no 2 consistent methods, so the most precise one carries the fix and conflict=true',
    [src('ble', STAGE, 5, 3), src('net', N500, 50, 10), src('rssi', S500, 50, 4)],
  ),
  fuseCase(
    'k_param_widens_gate',
    'Same pair as two_conflict_keeps_more_precise with k=50: the gate is 471 m, so both methods survive',
    [src('ble', STAGE, 8, 3), src('rssi', E100, 5, 2)],
    { k: 50 },
  ),
  fuseCase(
    'ble_precise_survives_wide_net',
    'A 60 m NET fix (acc 20 m) is outside the 21 m gate of a 6 m BLE fix: eliminated, and with one method left the flag is conflict=true',
    [src('ble', STAGE, 6, 2), src('net', { lat: STAGE.lat + 60 / 111320, lon: STAGE.lon }, 20, 15)],
  ),
];

const own = { lat: 43.96585, lon: 28.64305, accuracyM: 5, age: 2 };

function plotCase(id, note, sources, extra = {}) {
  const args = { now: T, own, sources, ...extra };
  const { fused, plot } = plotR6Fused(args);
  return { id, note, input: args, expected: { fused, plot } };
}

const integration = [
  plotCase(
    'fused_point_from_ble_and_net',
    'plotR6 receives the fused fix instead of only the BLE one: the friend is a point with a halo',
    [src('ble', NE4, 6, 3), src('net', NE4, 10, 8)],
  ),
  plotCase(
    'fused_point_from_rssi_only',
    'Method C alone (walk-aperture estimate, 12 m) still puts the friend on the radar as a point',
    [src('rssi', E100, 12, 4)],
    { rangeM: 250 },
  ),
  plotCase(
    'fused_list_when_all_expired',
    'Every method expired: the fused fix is null and the friend falls back to the "no direction" list',
    [src('ble', NE4, 6, 50), src('net', NE4, 10, 70), src('rssi', NE4, 12, 11)],
    { rssiDistanceM: 47 },
  ),
];

const doc = {
  spec: 'LOC-FUSE: redundant per-friend location from 3 methods, outlier-rejected weighted average (human lead 2026-12-13)',
  generator: 'node core/radar/gen_fuse.mjs',
  float_tolerance: 0.000001,
  constants: { k: FUSE.k, ttlSec: FUSE.ttlSec },
  fuse,
  integration,
};

/** Platform trig (libm) differs in the last bits; round vector OUTPUTS so --check is stable across macOS/Linux. */
function roundNum(value, dp = 6) {
  return Number.isFinite(value) && !Number.isInteger(value) ? Number(value.toFixed(dp)) : value;
}

function roundFix(f) {
  if (f == null) return f;
  return { ...f, lat: roundNum(f.lat), lon: roundNum(f.lon), accM: roundNum(f.accM) };
}

function roundPlot(plot) {
  if (plot == null || plot.kind !== 'point') return plot;
  return {
    ...plot,
    bearingDeg: roundNum(plot.bearingDeg),
    distanceM: roundNum(plot.distanceM),
    trueDistanceM: roundNum(plot.trueDistanceM),
    haloM: roundNum(plot.haloM),
    own: roundFix(plot.own),
    peer: roundFix(plot.peer),
  };
}

const rounded = {
  ...doc,
  fuse: doc.fuse.map((c) => ({ ...c, expected: roundFix(c.expected) })),
  integration: doc.integration.map((c) => ({
    ...c,
    expected: { fused: roundFix(c.expected.fused), plot: roundPlot(c.expected.plot) },
  })),
};

const text = `${JSON.stringify(rounded, null, 2)}\n`;
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    console.error('fuse_vectors.json drift: run node core/radar/gen_fuse.mjs');
    process.exit(1);
  }
  console.log('fuse_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
