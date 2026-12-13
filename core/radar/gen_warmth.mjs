#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/warmth_vectors.json, the shared
 * FIND-WARMTH vectors (d4b9c76f) for iOS and Android. Every expected value is produced by warmth.mjs.
 *
 *   node core/radar/gen_warmth.mjs          # write
 *   node core/radar/gen_warmth.mjs --check  # verify, exit 1 on drift
 *
 * Ports replay: `level` (warmthLevel), `median`, `trend`, `best_distance` (findDistanceM) and `sequences`
 * (findWarmthStep step by step, inputs = distance + Kalman RSSI, outputs = level / median / trend / changed /
 * startedAt). A step with `input.restart: true` is a new Find session: the port re-creates its tracker
 * (newWarmthState / FindWarmth.Tracker()) BEFORE applying that step. `restart` is absent on other steps.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  FIND_WARMTH,
  warmthLevel,
  medianDistanceM,
  warmthTrend,
  findDistanceM,
  newWarmthState,
  findWarmthStep,
} from './warmth.mjs';
import { Cal2RssiTracker, CAL2_CONSTANTS } from '../signal/cal2_rssi.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'warmth_vectors.json');

/** Deterministic Mulberry32 PRNG. */
function mulberry32(seed) {
  let a = seed >>> 0;
  return function next() {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const r9 = (x) => (x == null || !Number.isFinite(x) ? x ?? null : Math.round(x * 1e9) / 1e9);

/** The pre-fix iOS/Android Radar6.rssiTrend (±1 dB over 3 s), kept only to document the field bug. */
function oldRssiTrend(samples) {
  const last = samples[samples.length - 1];
  let past = null;
  for (let i = samples.length - 1; i >= 0; i -= 1) {
    if (last.t - samples[i].t >= 3) { past = samples[i]; break; }
  }
  if (!past) return 'steady';
  const delta = last.rssi - past.rssi;
  if (delta > 1) return 'warmer';
  if (delta < -1) return 'colder';
  return 'steady';
}

/** Runs findWarmthStep over [{t, d, rssi, restart?}] and records every output. */
function runSequence(id, description, inputs, extra = {}) {
  let state = newWarmthState();
  const steps = inputs.map((raw) => {
    // Inputs are rounded to 9 dp BEFORE the step, so a port replaying the JSON sees exactly these values.
    const inp = { t: r9(raw.t), d: r9(raw.d), rssi: r9(raw.rssi) };
    if (raw.restart) state = newWarmthState(); // new Find session: fresh tracker, warm-up starts again
    const out = findWarmthStep(state, { now: inp.t, distanceM: inp.d, rssi: inp.rssi });
    state = out.state;
    const input = { now: inp.t, distanceM: inp.d, rssi: inp.rssi };
    if (raw.restart) input.restart = true;
    return {
      input,
      expected: {
        level: out.level,
        levelName: out.levelName,
        medianM: r9(out.medianM),
        trend: out.trend,
        changed: out.changed,
        startedAt: r9(out.state.startedAt),
      },
    };
  });
  return { id, description, ...extra, steps };
}

/** RSSI at `distanceM` for the CAL-2 short-range model (txPower at 1 m, n = 2). */
function rssiAt(distanceM, txPowerDbm = CAL2_CONSTANTS.txPowerAndroidDbm) {
  return txPowerDbm - 10 * CAL2_CONSTANTS.pathLossShortN * Math.log10(distanceM);
}

/** Field bug replay: phone at 1.5 m, raw RSSI ±4 dB uniform noise at 4 Hz for 30 s through CAL-2. */
function noiseAt1p5m() {
  const rnd = mulberry32(1501);
  const tracker = new Cal2RssiTracker();
  const nominal = rssiAt(1.5);
  const inputs = [];
  const kalman = [];
  let oldColder = 0;
  for (let i = 0; i <= 120; i += 1) {
    const t = 1000 + i * 0.25;
    const raw = nominal + (rnd() * 8 - 4);
    const reading = tracker.update(raw, t);
    inputs.push({ t, d: reading.distanceM, rssi: reading.filteredRssiDbm });
    kalman.push({ t, rssi: reading.filteredRssiDbm });
    if (oldRssiTrend(kalman) === 'colder') oldColder += 1;
  }
  return runSequence(
    'noise_pm4db_at_1p5m',
    'Phone at 1.5 m, raw RSSI ±4 dB at 4 Hz through CAL-2 (tx -56 dBm): the first 10 steps read Hot (the Kalman is still at -62.6..-62.1 dBm, i.e. past the 2 m breakpoint at -62.0206 dBm, so the two-slope far branch gives 2.09..2.00 m), then Very hot for the remaining 111 steps once it crosses the breakpoint (-62.0 -> -58 dBm); no trend arrow at any step (the 6 s warm-up hides the Kalman convergence), and no colder step ever, so the field bug stays fixed; the old ±1 dB/3 s model said "Colder" on the steps counted in regression.',
    inputs,
    { regression: { old_rssiTrend_colder_steps: oldColder, steps: inputs.length } },
  );
}

/** Same 1.5 m phone with NO Kalman: stateless path loss (n = 2) on the raw ±4 dB samples. */
function rawNoiseAt1p5m() {
  const rnd = mulberry32(1502);
  const nominal = rssiAt(1.5);
  const inputs = [];
  for (let i = 0; i <= 80; i += 1) {
    const t = 2000 + i * 0.25;
    const raw = nominal + (rnd() * 8 - 4);
    const d = 10 ** ((CAL2_CONSTANTS.txPowerAndroidDbm - raw) / (10 * CAL2_CONSTANTS.pathLossShortN));
    inputs.push({ t, d, rssi: null });
  }
  return runSequence(
    'raw_noise_pm4db_at_1p5m_unfiltered',
    'Unfiltered ±4 dB distances at 1.5 m (up to 2.4 m): the first sample may read Hot; once Very hot (2 s median), the 1 m hysteresis keeps it.',
    inputs,
  );
}

/** Walks from 1 m to 70 m at 1 m/s (2 Hz), ±0.5 m jitter; then back to 0.5 m. */
function walkAwayAndBack() {
  const rnd = mulberry32(7001);
  const inputs = [];
  let t = 3000;
  for (let d = 1; d <= 70; d += 0.5) {
    inputs.push({ t, d: d + (rnd() - 0.5), rssi: null });
    t += 0.5;
  }
  for (let d = 70; d >= 0.5; d -= 0.5) {
    inputs.push({ t, d: Math.max(0, d + (rnd() - 0.5)), rssi: null });
    t += 0.5;
  }
  return runSequence('walk_away_and_back', 'Away 1→70 m then back at 1 m/s: one change per boundary each way.', inputs);
}

/** Distance alternating just around a boundary every 0.5 s for 10 s; starts on the hot side. */
function flicker(boundary, below, above) {
  const inputs = [];
  for (let i = 0; i < 20; i += 1) {
    inputs.push({ t: 4000 + i * 0.5, d: i % 2 === 0 ? below : above, rssi: null });
  }
  return runSequence(
    `flicker_${boundary}m`,
    `Distance alternating ${below} / ${above} m around the ${boundary} m boundary: no level flicker.`,
    inputs,
  );
}

/** Missing distance samples keep the previous level; the median window empties after 2 s. */
function gaps() {
  const inputs = [
    { t: 5000, d: 15, rssi: null },
    { t: 5001, d: null, rssi: null },
    { t: 5002, d: null, rssi: null },
    { t: 5003, d: null, rssi: null },
    { t: 5004, d: 60, rssi: null },
    { t: 5005, d: 1, rssi: null },
  ];
  return runSequence('gaps_hold_level', 'No distance for 3 s keeps Warm; then 60 m → Cold, 1 m (median 30.5) → Cool.', inputs);
}

/** Approaching from 30 m: Kalman RSSI rises ≥ 3 dB over ≥ 4 s → 'closer' arrow only. */
function trendApproach() {
  const inputs = [];
  for (let i = 0; i <= 40; i += 1) {
    const t = 6000 + i * 0.5;
    const d = 30 - i * 0.675;
    inputs.push({ t, d, rssi: rssiAt(d) });
  }
  return runSequence(
    'trend_closer_secondary',
    'Walking 30→3 m over 20 s (1.35 m/s): Cool, Warm, Hot; no arrow during the 6 s warm-up, then "closer" while Δ ≥ 3 dB over ≥ 4 s.',
    inputs,
  );
}

/**
 * Find closed and reopened (teodor-mistral review F1/F5): session 1 approaches until the "closer" arrow shows;
 * at t = 7020 Find restarts with the same RSSI history still rising, and the arrow is null again for 6 s
 * (inclusive; steps at +5.9, +6.0 and +6.1 s pin the boundary), the level restarts with changed = false.
 */
function restartWarmup() {
  const inputs = [];
  const at = (t) => {
    const d = Math.max(1, 40 - (t - 7000) * 1.5); // 1.5 m/s approach, steady RSSI rise
    return { t, d, rssi: rssiAt(d) };
  };
  for (let t = 7000; t <= 7019.5; t += 0.5) inputs.push(at(t));
  const restartTimes = [7020, 7020.5, 7021, 7022, 7023, 7024, 7025, 7025.9, 7026, 7026.1, 7026.5, 7027, 7028];
  restartTimes.forEach((t, i) => inputs.push({ ...at(t), restart: i === 0 }));
  return runSequence(
    'restart_resets_warmup',
    'Find closed and reopened at t=7020 while still approaching: fresh tracker, no arrow until > 6 s after the restart (7025.9 and 7026.0 null, 7026.1 closer), startedAt = 7020.',
    inputs,
  );
}

function buildVectors() {
  const levelCases = [];
  const addLevel = (distanceM, prevLevel) => {
    levelCases.push({ input: { distanceM, prevLevel }, expected: warmthLevel(distanceM, prevLevel) });
  };
  for (const d of [0, 1.5, 2, 2.000001, 5, 10, 10.000001, 15, 20, 20.000001, 35, 50, 50.000001, 120]) addLevel(d, null);
  // Hysteresis: going colder needs b + h; going hotter at b.
  for (const [d, p] of [
    [3, 0], [3.000001, 0], [2.5, 1], [2, 1], [1, 1],
    [11, 1], [11.000001, 1], [10, 2], [10.5, 2],
    [23, 2], [23.000001, 2], [20, 3], [21, 3],
    [53, 3], [53.000001, 3], [50, 4], [52, 4],
    [60, 0], [1, 4], [12, 0], [25, 1],
  ]) addLevel(d, p);
  levelCases.push({ input: { distanceM: null, prevLevel: 2 }, expected: warmthLevel(NaN, 2) });
  levelCases.push({ input: { distanceM: null, prevLevel: null }, expected: warmthLevel(NaN, null) });
  levelCases.push({ input: { distanceM: -1, prevLevel: null }, expected: warmthLevel(-1, null) });

  const medianCases = [
    { id: 'empty', samples: [], now: 10 },
    { id: 'single', samples: [{ t: 10, d: 3 }], now: 10 },
    { id: 'odd', samples: [{ t: 9, d: 5 }, { t: 9.5, d: 1 }, { t: 10, d: 3 }], now: 10 },
    { id: 'even', samples: [{ t: 9, d: 5 }, { t: 9.5, d: 1 }, { t: 9.8, d: 3 }, { t: 10, d: 4 }], now: 10 },
    { id: 'window_edge_2s_kept', samples: [{ t: 8, d: 100 }, { t: 10, d: 2 }], now: 10 },
    { id: 'older_than_2s_dropped', samples: [{ t: 7.99, d: 100 }, { t: 10, d: 2 }], now: 10 },
    { id: 'future_dropped', samples: [{ t: 10.5, d: 100 }, { t: 10, d: 2 }], now: 10 },
    { id: 'negative_dropped', samples: [{ t: 10, d: -1 }, { t: 10, d: 2 }], now: 10 },
  ].map((c) => ({ id: c.id, input: { samples: c.samples, now: c.now }, expected: r9(medianDistanceM(c.samples, c.now)) }));

  const trendCases = [
    { id: 'closer_3db_4s', samples: [{ t: 0, rssi: -80 }, { t: 2, rssi: -79 }, { t: 4, rssi: -77 }] },
    { id: 'farther_3db_4s', samples: [{ t: 0, rssi: -60 }, { t: 4, rssi: -63 }] },
    { id: 'under_3db', samples: [{ t: 0, rssi: -60 }, { t: 4, rssi: -62.9 }] },
    { id: 'under_4s', samples: [{ t: 0, rssi: -80 }, { t: 3.9, rssi: -70 }] },
    { id: 'old_bug_1db_3s_now_none', samples: [{ t: 0, rssi: -60 }, { t: 3, rssi: -61.5 }] },
    { id: 'newest_4s_older_used', samples: [{ t: 0, rssi: -90 }, { t: 1, rssi: -70 }, { t: 5, rssi: -71 }] },
    { id: 'single', samples: [{ t: 0, rssi: -60 }] },
  ].map((c) => ({ id: c.id, input: { samples: c.samples }, expected: warmthTrend(c.samples) }));

  const bestCases = [
    { id: 'uwb_wins', input: { uwbM: 1.2, gpsDistanceM: 40, gpsHaloM: 10, rssiDistanceM: 3 } },
    { id: 'gps_outside_halo', input: { uwbM: null, gpsDistanceM: 40, gpsHaloM: 10, rssiDistanceM: 3 } },
    { id: 'gps_inside_halo_rssi', input: { uwbM: null, gpsDistanceM: 30, gpsHaloM: 60, rssiDistanceM: 1.5 } },
    { id: 'gps_inside_halo_no_rssi', input: { uwbM: null, gpsDistanceM: 30, gpsHaloM: 60, rssiDistanceM: null } },
    { id: 'rssi_only', input: { uwbM: null, gpsDistanceM: null, gpsHaloM: null, rssiDistanceM: 7 } },
    { id: 'nothing', input: { uwbM: null, gpsDistanceM: null, gpsHaloM: null, rssiDistanceM: null } },
  ].map((c) => ({ ...c, expected: findDistanceM(c.input) }));

  return {
    schema: 'linkup-find-warmth-vectors-v1',
    float_tolerance: 1e-6,
    constants: FIND_WARMTH,
    level: levelCases,
    median: medianCases,
    trend: trendCases,
    best_distance: bestCases,
    sequences: [
      noiseAt1p5m(),
      rawNoiseAt1p5m(),
      walkAwayAndBack(),
      flicker(2, 1.8, 2.6),
      flicker(10, 9.6, 10.8),
      flicker(20, 19, 22.5),
      flicker(50, 48, 52.5),
      gaps(),
      trendApproach(),
      restartWarmup(),
    ],
  };
}

const payload = `${JSON.stringify(buildVectors(), null, 2)}\n`;
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== payload) {
    console.error('warmth_vectors.json is out of date; run: node core/radar/gen_warmth.mjs');
    process.exit(1);
  }
  console.log('warmth_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, payload, 'utf8');
  console.log(`Wrote ${OUT_PATH}`);
}
