#!/usr/bin/env node
/**
 * Generates golden test vectors for LOC-RSSI-EST (`core/radar/traces/rssi_est_vectors.json`).
 *
 * Synthetic traces model:
 * - Walk-aperture: log-distance path-loss (txPower = -59 dBm, n = 2.4) + Gaussian multipath noise
 *   (sigma 2–4 dB) + occasional body-shadow dips (-8 to -14 dB) along realistic festival walks
 *   (L-turns, arcs, S-curves, circles, and negative controls: stationary, too few samples, track gap).
 * - Body-turn: cardioid body attenuation (10–20 dB) + Gaussian noise across 360° / 270° turns,
 *   plus negative controls (partial turn < 240°, flat RSSI, too few samples).
 *
 * Usage:
 *   node core/radar/gen_rssi_est.mjs          # write traces/rssi_est_vectors.json
 *   node core/radar/gen_rssi_est.mjs --check  # verify traces/rssi_est_vectors.json is up to date
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RSSI_EST,
  expectedRssiDbm,
  estimateFromWalk,
  estimateBearingFromTurn,
  haversineMeters,
  normalizeDegrees,
} from './rssi_est.mjs';
import { Cal2RssiTracker } from '../signal/cal2_rssi.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'rssi_est_vectors.json');

const BASE_LAT = 43.9245; // Nibiru festival venue reference latitude
const BASE_LON = 28.6365;
const DEG_TO_RAD = Math.PI / 180;
const RAD_TO_DEG = 180 / Math.PI;

/** Deterministic Mulberry32 PRNG for reproducible synthetic RF traces. */
function mulberry32(seed) {
  let a = seed >>> 0;
  return function next() {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

function gaussian(rng, sigma) {
  const u1 = Math.max(1e-9, rng());
  const u2 = rng();
  return sigma * Math.sqrt(-2 * Math.log(u1)) * Math.cos(2 * Math.PI * u2);
}

function xyToLatLon(x, y) {
  const cosLat = Math.cos(BASE_LAT * DEG_TO_RAD);
  return {
    lat: Number((BASE_LAT + (y / RSSI_EST.earthRadiusM) * RAD_TO_DEG).toFixed(7)),
    lon: Number((BASE_LON + (x / (RSSI_EST.earthRadiusM * cosLat)) * RAD_TO_DEG).toFixed(7)),
  };
}

function round(v, dp = 6) {
  const f = Math.pow(10, dp);
  return Math.round(v * f) / f;
}

function angleDiffDeg(a, b) {
  const d = Math.abs(normalizeDegrees(a) - normalizeDegrees(b));
  return d > 180 ? 360 - d : d;
}

/** Signed angular difference a - b in (-180, 180]: negative means b leads a. */
function signedDiffDeg(a, b) {
  const d = normalizeDegrees(a) - normalizeDegrees(b);
  return ((d + 540) % 360) - 180;
}

/** Builds a synthetic walk-aperture trace around a known friend position `(fx, fy)`. */
function makeWalkTrace({ id, seed, friendXY, waypoints, sampleCount, noiseSigmaDb, shadowProb = 0.1, shadowDipDb = 11, ownAccM = 4, t0 = 1_797_100_000 }) {
  const rng = mulberry32(seed);
  const friend = xyToLatLon(friendXY[0], friendXY[1]);
  const ownTrack = [];
  const samples = [];

  for (let i = 0; i < sampleCount; i += 1) {
    const frac = sampleCount > 1 ? i / (sampleCount - 1) : 0;
    const segFloat = frac * (waypoints.length - 1);
    const segIdx = Math.min(waypoints.length - 2, Math.floor(segFloat));
    const segFrac = segFloat - segIdx;
    const [x0, y0] = waypoints[segIdx];
    const [x1, y1] = waypoints[segIdx + 1];
    const tx = x0 + segFrac * (x1 - x0);
    const ty = y0 + segFrac * (y1 - y0);
    const t = t0 + i * 2;

    // Finder GPS track with small realistic jitter.
    const gpsPos = xyToLatLon(tx + gaussian(rng, ownAccM * 0.25), ty + gaussian(rng, ownAccM * 0.25));
    ownTrack.push({ t, lat: gpsPos.lat, lon: gpsPos.lon, accM: ownAccM });

    const trueD = Math.hypot(friendXY[0] - tx, friendXY[1] - ty);
    let rssi = expectedRssiDbm(trueD) + gaussian(rng, noiseSigmaDb);
    if (rng() < shadowProb) {
      rssi -= shadowDipDb; // transient body-shadow dip
    }
    samples.push({ t, rssi: round(rssi, 2) });
  }

  const est = estimateFromWalk(samples, ownTrack);
  const errM = est ? round(haversineMeters(est.lat, est.lon, friend.lat, friend.lon), 3) : null;
  return {
    id,
    trueFriend: friend,
    samples,
    ownTrack,
    expected: est
      ? {
          lat: round(est.lat, 7),
          lon: round(est.lon, 7),
          accM: round(est.accM, 4),
          samplesUsed: est.samplesUsed,
          apertureM: round(est.apertureM, 4),
          errorM: errM,
          withinAccM: errM <= est.accM,
        }
      : null,
  };
}

/** Builds a synthetic 360°/partial body-turn trace with body attenuation `shadowDb`. */
function makeTurnTrace({ id, seed, trueBearingDeg, baseRssiDbm = -68, shadowDb = 14, noiseSigmaDb = 2.5, startDeg = 0, spanDeg = 360, count = 24 }) {
  const rng = mulberry32(seed);
  const samples = [];
  for (let i = 0; i < count; i += 1) {
    const h = normalizeDegrees(startDeg + (spanDeg * i) / count + gaussian(rng, 2.0));
    const deltaRad = (h - trueBearingDeg) * DEG_TO_RAD;
    // Cardioid body attenuation: max when facing friend (cos = +1), -shadowDb when back is turned (cos = -1).
    const rssi = baseRssiDbm - 0.5 * shadowDb * (1 - Math.cos(deltaRad)) + gaussian(rng, noiseSigmaDb);
    samples.push({ headingDeg: round(h, 2), rssi: round(rssi, 2) });
  }
  const est = estimateBearingFromTurn(samples);
  const errDeg = est ? round(angleDiffDeg(est.bearingDeg, trueBearingDeg), 3) : null;
  return {
    id,
    trueBearingDeg,
    samples,
    expected: est
      ? {
          bearingDeg: round(est.bearingDeg, 4),
          spreadDeg: round(est.spreadDeg, 4),
          samplesUsed: est.samplesUsed,
          coverageDeg: est.coverageDeg,
          contrastDb: round(est.contrastDb, 4),
          errorDeg: errDeg,
          withinSpread: errDeg <= est.spreadDeg,
        }
      : null,
  };
}

function buildVectors() {
  const walkCases = [
    // 12 realistic known-position walks (L-turns, arcs, triangles, S-curves) with path-loss + noise + body-shadow
    makeWalkTrace({ id: 'walk_l_turn_ne_15m', seed: 101, friendXY: [12, 14], waypoints: [[0, 0], [18, 0], [18, 16]], sampleCount: 16, noiseSigmaDb: 2.5 }),
    makeWalkTrace({ id: 'walk_l_turn_nw_18m', seed: 102, friendXY: [-10, 15], waypoints: [[0, 0], [-16, 0], [-16, 18]], sampleCount: 16, noiseSigmaDb: 3.0 }),
    makeWalkTrace({ id: 'walk_l_turn_sw_12m', seed: 103, friendXY: [-8, -10], waypoints: [[0, 0], [0, -14], [-14, -14]], sampleCount: 14, noiseSigmaDb: 2.5 }),
    makeWalkTrace({ id: 'walk_arc_close_8m', seed: 104, friendXY: [6, 8], waypoints: [[0, 0], [8, -2], [14, 4], [12, 12]], sampleCount: 16, noiseSigmaDb: 2.5 }),
    makeWalkTrace({ id: 'walk_arc_mid_20m', seed: 105, friendXY: [16, 12], waypoints: [[0, 0], [12, -4], [24, 4], [22, 18]], sampleCount: 18, noiseSigmaDb: 3.0 }),
    makeWalkTrace({ id: 'walk_s_curve_shadow', seed: 106, friendXY: [10, 12], waypoints: [[0, 0], [10, 2], [4, 14], [16, 18]], sampleCount: 18, noiseSigmaDb: 3.0, shadowProb: 0.2, shadowDipDb: 13 }),
    makeWalkTrace({ id: 'walk_triangle_close', seed: 107, friendXY: [5, 5], waypoints: [[0, 0], [14, 0], [7, 12], [0, 0]], sampleCount: 16, noiseSigmaDb: 2.5 }),
    makeWalkTrace({ id: 'walk_u_turn_noisy', seed: 108, friendXY: [14, 6], waypoints: [[0, 0], [20, 0], [20, 12], [6, 12]], sampleCount: 18, noiseSigmaDb: 3.5 }),
    makeWalkTrace({ id: 'walk_diagonal_bend_se', seed: 109, friendXY: [15, -12], waypoints: [[0, 0], [14, -4], [20, -18]], sampleCount: 14, noiseSigmaDb: 2.5 }),
    makeWalkTrace({ id: 'walk_wide_arc_25m', seed: 110, friendXY: [-18, 16], waypoints: [[0, 0], [-14, 4], [-26, 12], [-22, 26]], sampleCount: 18, noiseSigmaDb: 3.0 }),
    makeWalkTrace({ id: 'walk_short_l_10m', seed: 111, friendXY: [7, 7], waypoints: [[0, 0], [10, 0], [10, 10]], sampleCount: 12, noiseSigmaDb: 2.0 }),
    makeWalkTrace({ id: 'walk_heavy_body_shadow', seed: 112, friendXY: [-12, -8], waypoints: [[0, 0], [-10, 4], [-18, -6], [-8, -16]], sampleCount: 20, noiseSigmaDb: 3.0, shadowProb: 0.25, shadowDipDb: 14 }),
    // Negative controls -> must return null
    makeWalkTrace({ id: 'walk_null_stationary', seed: 201, friendXY: [10, 10], waypoints: [[0, 0], [1, 1]], sampleCount: 10, noiseSigmaDb: 2.0 }),
    makeWalkTrace({ id: 'walk_null_too_few_samples', seed: 202, friendXY: [10, 10], waypoints: [[0, 0], [15, 0], [15, 15]], sampleCount: 4, noiseSigmaDb: 2.0 }),
    {
      id: 'walk_null_track_time_gap',
      trueFriend: xyToLatLon(10, 10),
      samples: [
        { t: 1000, rssi: -72 },
        { t: 1002, rssi: -70 },
        { t: 1004, rssi: -68 },
        { t: 1006, rssi: -67 },
        { t: 1008, rssi: -69 },
        { t: 1010, rssi: -71 },
      ],
      ownTrack: [
        { t: 1050, ...xyToLatLon(0, 0), accM: 4 },
        { t: 1060, ...xyToLatLon(20, 0), accM: 4 },
      ],
      expected: null,
    },
  ];

  const turnCases = [
    // 8 realistic body-turn traces around all compass quadrants with 10–20 dB body attenuation
    makeTurnTrace({ id: 'turn_north_16db', seed: 301, trueBearingDeg: 0, shadowDb: 16, noiseSigmaDb: 2.5 }),
    makeTurnTrace({ id: 'turn_east_14db', seed: 302, trueBearingDeg: 90, shadowDb: 14, noiseSigmaDb: 2.5 }),
    makeTurnTrace({ id: 'turn_south_18db', seed: 303, trueBearingDeg: 180, shadowDb: 18, noiseSigmaDb: 3.0 }),
    makeTurnTrace({ id: 'turn_west_12db', seed: 304, trueBearingDeg: 270, shadowDb: 12, noiseSigmaDb: 2.5 }),
    makeTurnTrace({ id: 'turn_ne_35deg_noisy', seed: 305, trueBearingDeg: 35, shadowDb: 14, noiseSigmaDb: 4.0 }),
    makeTurnTrace({ id: 'turn_sw_225deg_270span', seed: 306, trueBearingDeg: 225, shadowDb: 15, noiseSigmaDb: 2.5, startDeg: 100, spanDeg: 270, count: 18 }),
    makeTurnTrace({ id: 'turn_nw_315deg_10db', seed: 307, trueBearingDeg: 315, shadowDb: 10, noiseSigmaDb: 2.0 }),
    makeTurnTrace({ id: 'turn_se_142deg_20db', seed: 308, trueBearingDeg: 142, shadowDb: 20, noiseSigmaDb: 3.5 }),
    // Negative controls -> must return null
    makeTurnTrace({ id: 'turn_null_partial_120deg', seed: 401, trueBearingDeg: 90, shadowDb: 16, noiseSigmaDb: 2.0, startDeg: 0, spanDeg: 120, count: 16 }),
    makeTurnTrace({ id: 'turn_null_flat_rssi', seed: 402, trueBearingDeg: 90, shadowDb: 0, noiseSigmaDb: 0.5, count: 24 }),
    makeTurnTrace({ id: 'turn_null_too_few_samples', seed: 403, trueBearingDeg: 90, shadowDb: 16, noiseSigmaDb: 2.0, count: 5 }),
  ];

  // RADAR-PRECISION F4 (5151407c): the same 12 s turn at 10 adverts/s, fed RAW vs through CAL-2 (p75 2 s +
  // Kalman). The filter lag biases the bearing by tens of degrees in the turn direction; raw is unbiased.
  // Ports replay `samples` through estimateBearingFromTurn; the generator alone runs CAL-2.
  // RADAR-PRECISION F4 (5151407c) contract gap: `turn_lag` pins the MAGNITUDE (raw <= 15 deg,
  // filtered >= 30 deg) but its `errorDeg` is unsigned, so a port that mirrors the bias still passes.
  // `turn360_bias` pins the SIGN on the same samples: filtering lags the truth along the direction of
  // rotation (+cw, -ccw) — the RC6 finding — while the raw path stays inside +/-15 deg both ways.
  const turnLag = [];
  const turn360Bias = [];
  for (const [dir, sign] of [['cw', 1], ['ccw', -1]]) {
    const rng = mulberry32(dir === 'cw' ? 501 : 502);
    const trueBearingDeg = 90;
    const raw = [];
    const filtered = [];
    const tracker = new Cal2RssiTracker();
    const count = 120;
    for (let i = 0; i < count; i += 1) {
      const t = 2000 + i * 0.1;
      const h = normalizeDegrees(sign * (360 * i) / count);
      const deltaRad = (h - trueBearingDeg) * DEG_TO_RAD;
      const rssi = -62 - 0.5 * 14 * (1 - Math.cos(deltaRad)) + gaussian(rng, 4.0);
      raw.push({ headingDeg: round(h, 2), rssi: round(rssi, 2) });
      const f = tracker.update(rssi, t).filteredRssiDbm;
      filtered.push({ headingDeg: round(h, 2), rssi: round(f, 2) });
    }
    for (const [kind, samples] of [['raw', raw], ['filtered', filtered]]) {
      const est = estimateBearingFromTurn(samples);
      turnLag.push({
        id: `turn_lag_${kind}_${dir}_10hz_12s`,
        input: kind,
        trueBearingDeg,
        samples,
        expected: est && {
          bearingDeg: round(est.bearingDeg, 4),
          spreadDeg: round(est.spreadDeg, 4),
          samplesUsed: est.samplesUsed,
          errorDeg: round(angleDiffDeg(est.bearingDeg, trueBearingDeg), 3),
        },
      });
      turn360Bias.push({
        id: `turn360_bias_${kind}_${dir}`,
        input: kind,
        rotation: dir,
        trueBearingDeg,
        advertsHz: 10,
        turnSec: 12,
        samples,
        expected: est && {
          bearingDeg: round(est.bearingDeg, 4),
          biasDeg: round(signedDiffDeg(est.bearingDeg, trueBearingDeg), 3),
          absBiasDeg: round(angleDiffDeg(est.bearingDeg, trueBearingDeg), 3),
          spreadDeg: round(est.spreadDeg, 4),
          samplesUsed: est.samplesUsed,
        },
      });
    }
  }

  return {
    schema: 'linkup-loc-rssi-est-vectors-v1',
    float_tolerance: 1e-4,
    constants: RSSI_EST,
    walk: walkCases,
    turn: turnCases,
    turn_lag: turnLag,
    turn360_bias: turn360Bias,
  };
}

const payload = `${JSON.stringify(buildVectors(), null, 2)}\n`;
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== payload) {
    console.error(`rssi_est_vectors.json is out of date; run: node core/radar/gen_rssi_est.mjs`);
    process.exit(1);
  }
  console.log('rssi_est_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, payload, 'utf8');
  console.log(`Wrote ${OUT_PATH}`);
}
