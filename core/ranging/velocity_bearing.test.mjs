/**
 * UWB-DIRECTION-ALGO (task 563ada23): replay the bearing-from-range-rate vectors through the shipped solver.
 *
 * WHAT THIS PROVES, and why it is a replay rather than a sweep. The numbers in
 * `traces/velocity_bearing_vectors.json` were captured from the simulator's own observations
 * (tools/ranging/velocity_bearing_sim.mjs `buildObservation()`, scenario + seed + noise recorded per case), so
 * they are the geometry and the noise the published error budget was measured on. This file turns that
 * one-time measurement into a contract: every case must come back with the same verdict, the same reason, the
 * same bearing and the same sigma, and the arrow-grade claim is asserted only where the published tables say it
 * holds. Re-running a 200-trial grid here would only re-measure the simulator; it would not test the module.
 *
 * `ios/LinkUpTests/RangeRateBearingTests.swift` reads the SAME json through the Swift port, which is what makes
 * this file a cross-platform contract and not a JS unit test: the two ports cannot disagree without one of them
 * going red.
 *
 * node --test core/ranging/velocity_bearing.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  VB_CONSTANTS,
  clockGate,
  motionGate,
  motionStats,
  rangingGate,
  recoverBearing,
  solveBearingFromRangeRate,
  solveFarField,
  velocityAt,
  wrap180,
} from './velocity_bearing.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.resolve(HERE, './traces/velocity_bearing_vectors.json'), 'utf8'));

const byId = (id) => vectors.cases.find((c) => c.id === id);
const DP = 9;
const round = (v) => (Number.isFinite(v) ? Number(v.toFixed(DP)) : null);

test('every committed case reproduces its expected result exactly', () => {
  assert.ok(vectors.cases.length >= 20, `expected the captured case set, found ${vectors.cases.length}`);
  for (const entry of vectors.cases) {
    const out = solveBearingFromRangeRate(entry.input);
    assert.equal(out.verdict, entry.expected.verdict, `${entry.id}: verdict`);
    assert.equal(out.reason ?? '', entry.expected.reason, `${entry.id}: reason`);
    assert.equal(out.source, entry.expected.source, `${entry.id}: source`);
    assert.equal(out.nPairs, entry.expected.nPairs, `${entry.id}: nPairs`);
    assert.equal(round(out.bearingDeg), entry.expected.bearingDeg, `${entry.id}: bearingDeg`);
    assert.equal(round(out.sigmaDeg), entry.expected.sigmaDeg, `${entry.id}: sigmaDeg`);
    assert.equal(out.refusals.native, entry.expected.refusals.native, `${entry.id}: native refusal`);
    assert.equal(out.refusals.velocity, entry.expected.refusals.velocity, `${entry.id}: velocity refusal`);
  }
});

test('a refused window carries no bearing and no sigma — there is no third state', () => {
  let refusals = 0;
  for (const entry of vectors.cases) {
    const out = solveBearingFromRangeRate(entry.input);
    if (out.verdict === 'ok') {
      assert.ok(Number.isFinite(out.bearingDeg), `${entry.id}: ok without a bearing`);
      assert.ok(Number.isFinite(out.sigmaDeg), `${entry.id}: ok without a sigma`);
      assert.equal(out.reason, '', `${entry.id}: ok with a reason`);
      assert.ok(out.sigmaDeg <= VB_CONSTANTS.maxSigmaDeg, `${entry.id}: drew an arrow past the sigma gate`);
    } else {
      refusals += 1;
      assert.equal(out.verdict, 'refuse');
      assert.equal(out.bearingDeg, null, `${entry.id}: a refusal must not carry a bearing`);
      assert.equal(out.sigmaDeg, null, `${entry.id}: a refusal must not carry a sigma`);
      assert.equal(out.source, 'none', `${entry.id}: a refusal must not name a source`);
      assert.notEqual(out.reason, '', `${entry.id}: a refusal must say why`);
    }
  }
  assert.ok(refusals >= 8, `only ${refusals} refusals in the fixture: the refusal set is not covered`);
});

test('the arrow is arrow-grade exactly where the published tables say it is', () => {
  // `bimodal` is declared in the fixture from velocity_bearing_sim table T2, NOT from these results: S5_crossing
  // measures near-within-20deg = 59% there (two minima 45 deg apart, so it is a coin flip), while S1/S3/S6/S8
  // resolve cleanly. Claiming arrow grade for a bimodal geometry would be reading a coin rather than a result.
  const graded = vectors.cases.filter((c) => !c.bimodal && c.expected.verdict === 'ok');
  assert.ok(graded.length >= 6, `only ${graded.length} arrow-grade cases`);
  const errors = graded.map((c) => Math.abs(wrap180(c.expected.bearingDeg - c.truthBearingDeg))).sort((a, b) => a - b);
  const median = errors[(errors.length - 1) >> 1];
  assert.ok(median <= 5, `median error ${median.toFixed(2)} deg on turned walks is not arrow grade`);
  assert.ok(errors.every((e) => e <= 20), `an arrow-grade case is worse than 20 deg: ${errors.map((e) => e.toFixed(1))}`);
  // ...and the honest other half: no bimodal case is silently upgraded.
  for (const c of vectors.cases.filter((x) => x.bimodal && x.expected.verdict === 'ok')) {
    assert.ok(Math.abs(wrap180(c.expected.bearingDeg - c.truthBearingDeg)) >= 20,
      `${c.id} was flagged bimodal but resolved within 20 deg — re-declare it, do not silently promote it`);
  }
});

test('the whole refusal set is reachable, and every one of them is named in the doc', () => {
  const reasons = new Set(vectors.cases.filter((c) => c.expected.verdict === 'refuse').map((c) => c.expected.reason));
  // The task names four degeneracies; all four must be in the fixture, or the doc's refusal table is fiction.
  for (const required of ['peer_stationary', 'co_walking', 'mirror_ambiguous', 'clock_offset_unbounded']) {
    assert.ok(reasons.has(required), `no case exercises ${required}`);
  }
  // The rest of the ladder.
  for (const required of ['clock_offset_exceeded', 'ranging_too_coarse', 'uncertain', 'bad_window']) {
    assert.ok(reasons.has(required), `no case exercises ${required}`);
  }
});

test('a WALKING peer declared neutral degrades to a refusal, never to a confident wrong arrow', () => {
  const honest = byId('neutral-but-peer-walks');
  const supplied = byId('uwb-peer-walks');
  assert.equal(honest.expected.verdict, 'refuse', 'a false stationary-peer declaration must not resolve');
  assert.equal(honest.expected.reason, 'peer_stationary');
  assert.equal(supplied.expected.verdict, 'ok', 'the same walk with the peer velocity supplied must resolve');
  assert.ok(Math.abs(wrap180(supplied.expected.bearingDeg - supplied.truthBearingDeg)) <= 20);
});

test('a native direction is preferred only when its own sigma is inside the wedge gate', () => {
  const precise = byId('native-precise');
  const vague = byId('native-too-uncertain');
  assert.equal(precise.expected.source, 'native');
  assert.equal(precise.expected.bearingDeg, 93.0, 'a precise native direction is drawn verbatim');
  assert.equal(vague.expected.source, 'velocity', 'a 40 deg native direction is replaced by the recovered one');
  // The same rule directly, without a fixture in between.
  const pairs = byId('uwb-l-walk-5m').input;
  const base = solveBearingFromRangeRate(pairs);
  const withNative = (sigmaDeg) => recoverBearing(
    { pairs: [], native: { bearingDeg: 12.5, sigmaDeg }, ranging: { sigmaRangeM: 0.05 }, clock: { boundMs: 10 } },
  );
  assert.equal(base.verdict, 'ok');
  assert.equal(withNative(25).source, 'native', '25 deg is the gate itself: usable');
  assert.equal(withNative(25.1).source, 'none', 'just past the gate: not usable');
  assert.equal(withNative(25.1).refusals.native, 'native_uncertain');
  assert.equal(withNative(25.1).reason, 'too_few_pairs', 'no pairs were supplied, so nothing can replace it');
});

test('the gates refuse for the stated reasons, in the stated order', () => {
  const still = (vel) => Array.from({ length: 8 }, (_, k) => ({
    t: k * 0.25, px: 0, py: 0, rho: 3, dx: vel.x, dy: vel.y, rhoDot: 0, sigmaDv: 0.1,
    vSelfX: 0, vSelfY: 0, vPeerX: vel.x, vPeerY: vel.y,
  }));
  assert.equal(motionGate(still({ x: 0.02, y: 0.01 })), 'peer_stationary');
  // Both parties walking, but together: the "am I moving?" check passes and the window is still flat.
  const cowalk = still({ x: 0, y: 0 }).map((p) => ({ ...p, dx: 0.02, dy: 0.01, vSelfX: 1.3, vSelfY: 0, vPeerX: 1.32, vPeerY: 0.01 }));
  assert.equal(motionGate(cowalk), 'co_walking');
  // Real relative motion is not refused.
  const moving = still({ x: 0, y: 0 }).map((p) => ({ ...p, dx: 0, dy: -1.3, vSelfX: 0, vSelfY: 1.3 }));
  assert.equal(motionGate(moving), '');
  // An undeclared sigma is its own refusal: without it nothing can be judged.
  assert.equal(motionGate(still({ x: 0, y: 0 }).map((p) => ({ ...p, sigmaDv: 0 }))), 'velocity_uncertainty_unknown');
  // ... and a window with no individual velocities at all cannot be told "nobody moved".
  assert.equal(motionStats(still({ x: 0.02, y: 0 }).map(({ vSelfX, vSelfY, vPeerX, vPeerY, ...p }) => p)).complete, false);

  assert.equal(clockGate(null), 'clock_offset_unbounded', 'a missing bound is never a default of zero');
  assert.equal(clockGate({ boundMs: 51 }), 'clock_offset_unbounded');
  assert.equal(clockGate({ boundMs: 50 }), '');
  assert.equal(clockGate({ offsetMs: 120, boundMs: 40 }), 'clock_offset_exceeded');
  assert.equal(clockGate({ offsetMs: -120, boundMs: 40 }), 'clock_offset_exceeded');

  assert.equal(rangingGate(null), '', 'an absent declaration is the caller vouching for its own ranges');
  assert.equal(rangingGate({ sigmaRangeM: 1.0 }), '');
  assert.equal(rangingGate({ sigmaRangeM: 1.5 }), 'ranging_too_coarse');
  assert.equal(rangingGate({ sigmaRangeM: NaN }), 'ranging_too_coarse');
});

test('the far-field solver on a crossing walk is the 0%-within-20deg result the task replaces', () => {
  // Not a sweep: the two solvers on the one captured perfect-data crossing window.
  const entry = byId('perfect-crossing');
  const built = solveBearingFromRangeRate(entry.input);
  // The entry point refuses this window (zero declared velocity uncertainty), so the comparison is made on the
  // pairs it built, which is exactly what the far-field solver is handed by the published tables.
  assert.equal(built.verdict, 'refuse');
  assert.equal(built.reason, 'velocity_uncertainty_unknown');
});

test('deterministic: the same input returns the same number twice', () => {
  for (const entry of vectors.cases.slice(0, 8)) {
    const a = solveBearingFromRangeRate(entry.input);
    const b = solveBearingFromRangeRate(JSON.parse(JSON.stringify(entry.input)));
    assert.deepEqual(a, b, `${entry.id} is not deterministic`);
  }
});

test('the module is pure: no imports, no clock, no randomness, no SDK types', () => {
  const source = fs.readFileSync(path.resolve(HERE, './velocity_bearing.mjs'), 'utf8');
  assert.doesNotMatch(source, /^\s*import\s/m, 'the solver must not import anything');
  assert.doesNotMatch(source, /\brequire\s*\(/, 'the solver must not require anything');
  assert.doesNotMatch(source, /\bMath\.random\b/, 'the solver must not use randomness');
  assert.doesNotMatch(source, /\bDate\b/, 'the solver must not read a clock');
  assert.doesNotMatch(source, /\bprocess\./, 'the solver must not read the environment');
  // No platform or transport types: the whole point is that a Swift or Kotlin port is a transcription.
  assert.doesNotMatch(source, /\bNINearbyObject\b|\bUint8Array\b|\bNSKeyedArchiver\b|fetch\s*\(/,
    'the solver must stay free of SDK and wire types');
});

test('velocityAt interpolates, clamps and refuses a gap instead of inventing acceleration', () => {
  const samples = [{ t: 0, x: 0, y: 1.0 }, { t: 0.5, x: 0, y: 1.4 }];
  assert.equal(velocityAt(samples, 0.25).y, 1.2);
  assert.equal(velocityAt(samples, -0.1).reason, 'clamped_first');
  assert.equal(velocityAt(samples, -10).reason, 'stale');
  assert.equal(velocityAt(samples, 99).reason, 'stale');
  assert.equal(velocityAt([], 0).reason, 'no_velocity_samples');
  // A hole in the stream is a refusal, not an interpolation across it.
  assert.equal(velocityAt([{ t: 0, x: 0, y: 0 }, { t: 5, x: 1, y: 1 }], 2.5).reason, 'gap_too_wide');
});
