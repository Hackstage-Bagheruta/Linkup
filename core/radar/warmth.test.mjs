import test from 'node:test';
import assert from 'node:assert/strict';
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
} from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'warmth_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;

function near(actual, expected, msg) {
  if (expected == null) { assert.equal(actual, null, msg); return; }
  assert.ok(Math.abs(actual - expected) <= TOL, `${msg}: ${actual} != ${expected}`);
}

test('constants match the shared contract', () => {
  assert.deepEqual(JSON.parse(JSON.stringify(FIND_WARMTH)), V.constants);
  assert.deepEqual(FIND_WARMTH.boundariesM, [2, 10, 20, 50]);
});

test('level vectors (boundaries + hysteresis)', () => {
  for (const c of V.level) {
    assert.equal(warmthLevel(c.input.distanceM ?? NaN, c.input.prevLevel), c.expected, JSON.stringify(c.input));
  }
});

test('spec levels: Very hot <= 2, Hot <= 10, Warm <= 20, Cool <= 50, Cold > 50', () => {
  assert.equal(warmthLevel(2, null), 0);
  assert.equal(warmthLevel(9.9, null), 1);
  assert.equal(warmthLevel(15, null), 2);
  assert.equal(warmthLevel(30, null), 3);
  assert.equal(warmthLevel(51, null), 4);
});

test('median vectors', () => {
  for (const c of V.median) near(medianDistanceM(c.input.samples, c.input.now), c.expected, c.id);
});

test('trend vectors: only |Δ| >= 3 dB over >= 4 s', () => {
  for (const c of V.trend) assert.equal(warmthTrend(c.input.samples), c.expected, c.id);
});

test('best distance vectors', () => {
  for (const c of V.best_distance) assert.deepEqual(findDistanceM(c.input), c.expected, c.id);
});

test('sequences replay step by step', () => {
  for (const seq of V.sequences) {
    let state = newWarmthState();
    seq.steps.forEach((s, i) => {
      if (s.input.restart) state = newWarmthState();
      const out = findWarmthStep(state, { now: s.input.now, distanceM: s.input.distanceM, rssi: s.input.rssi });
      state = out.state;
      const where = `${seq.id}[${i}]`;
      assert.equal(out.level, s.expected.level, `${where} level`);
      assert.equal(out.levelName, s.expected.levelName, `${where} levelName`);
      near(out.medianM, s.expected.medianM, `${where} median`);
      assert.equal(out.trend, s.expected.trend, `${where} trend`);
      assert.equal(out.changed, s.expected.changed, `${where} changed`);
      near(out.state.startedAt, s.expected.startedAt, `${where} startedAt`);
    });
  }
});

test('field bug: ±4 dB noise at 1.5 m never goes colder (old ±1 dB/3 s model said Colder)', () => {
  const seq = V.sequences.find((s) => s.id === 'noise_pm4db_at_1p5m');
  assert.ok(seq.steps.length > 100);

  // The invariant that fixes the field bug: the level may only move HOTTER, never colder, and never flickers.
  // WARMTH-VECTORS (a46e2254): after RADAR-CAL-1's two-slope distance (ede0a54) the first samples sit just past
  // the 2 m breakpoint (-62.0206 dBm) and read `hot` (2.09..2.00 m) until the CAL-2 Kalman crosses it; the old
  // single-slope-from-1 m curve read them as 1.75 m and called them `very_hot`. Both are "no colder step"; the
  // sequence now encodes the transition explicitly instead of asserting a name that the maths no longer implies.
  const levels = seq.steps.map((s) => s.expected.level);
  assert.ok(
    levels.every((l, i) => i === 0 || l <= levels[i - 1]),
    `level must never go colder (monotonically non-increasing index), got ${levels.join(',')}`,
  );
  const transitions = levels.filter((l, i) => i > 0 && l !== levels[i - 1]).length;
  assert.equal(transitions, 1, 'exactly one transition (hot -> very_hot): no flicker back to hot');
  assert.equal(levels[levels.length - 1], 0, 'ends at very_hot');
  assert.equal(new Set(levels).size, 2, 'only hot and very_hot appear');
  assert.ok(seq.steps.every((s) => s.expected.trend === null), 'no trend arrow at any step');
  assert.ok(seq.regression.old_rssiTrend_colder_steps > 0, 'the regression block still records the old bug');
});

test('no flicker around any boundary', () => {
  for (const id of ['flicker_2m', 'flicker_10m', 'flicker_20m', 'flicker_50m']) {
    const seq = V.sequences.find((s) => s.id === id);
    assert.equal(seq.steps.filter((s) => s.expected.changed).length, 0, id);
  }
});

test('walk away and back: exactly one change per boundary each way', () => {
  const seq = V.sequences.find((s) => s.id === 'walk_away_and_back');
  const changes = seq.steps.filter((s) => s.expected.changed).map((s) => s.expected.levelName);
  assert.deepEqual(changes, ['hot', 'warm', 'cool', 'cold', 'cool', 'warm', 'hot', 'very_hot']);
});

test('no trend arrow during the first 6 s of Find, then the 3 dB / 4 s rule', () => {
  let state = newWarmthState();
  const outs = [];
  for (let i = 0; i <= 16; i += 1) {
    const out = findWarmthStep(state, { now: 100 + i * 0.5, distanceM: 15, rssi: -80 + i });
    state = out.state;
    outs.push(out.trend);
  }
  assert.ok(outs.slice(0, 13).every((t) => t === null)); // t <= 106 (warm-up is inclusive)
  assert.ok(outs.slice(13).every((t) => t === 'closer'));
});

test('approach shows the closer arrow only after the warm-up, as a secondary output', () => {
  const seq = V.sequences.find((s) => s.id === 'trend_closer_secondary');
  const withArrow = seq.steps.filter((s) => s.expected.trend === 'closer');
  assert.ok(withArrow.length > 0);
  assert.ok(withArrow.every((s) => s.input.now - seq.steps[0].input.now > FIND_WARMTH.trendWarmupSec));
  assert.ok(seq.steps.every((s) => s.expected.levelName != null));
});

test('restarting Find resets the warm-up: no arrow until > 6 s after the restart, then closer', () => {
  const seq = V.sequences.find((s) => s.id === 'restart_resets_warmup');
  const r = seq.steps.findIndex((s) => s.input.restart);
  assert.ok(r > 0);
  assert.equal(seq.steps[r - 1].expected.trend, 'closer', 'session 1 had the arrow just before the restart');
  const t0 = seq.steps[r].input.now;
  const after = seq.steps.slice(r);
  assert.ok(after.every((s) => s.expected.startedAt === t0));
  assert.equal(after[0].expected.changed, false, 'the first level of a new session is not a change');
  for (const s of after) {
    const dt = Math.round((s.input.now - t0) * 10) / 10;
    if (dt <= FIND_WARMTH.trendWarmupSec) assert.equal(s.expected.trend, null, `dt ${dt}`);
  }
  const at = (dt) => after.find((s) => Math.abs(s.input.now - t0 - dt) < 1e-6).expected.trend;
  assert.equal(at(5.9), null);
  assert.equal(at(6.0), null);
  assert.equal(at(6.1), 'closer');
});
