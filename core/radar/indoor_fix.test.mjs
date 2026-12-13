import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  INDOOR_FIX,
  INDOOR_FIX_REASONS,
  initialIndoorFixState,
  normalizeFix,
  isPoorFix,
  indoorFixStep,
  indoorFixEffects,
  classifyIndoorFix,
} from './indoor_fix.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const MODULE_PATH = path.join(__dirname, 'indoor_fix.mjs');
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'indoor_fix_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;

function near(actual, expected, tol, msg) {
  assert.ok(Number.isFinite(actual), `${msg}: actual ${actual} not finite`);
  assert.ok(Math.abs(actual - expected) <= tol, `${msg}: ${actual} != ${expected} (tol ${tol})`);
}

/** Compares one classification, allowing float tolerance on the second fields. */
function assertClassification(got, expected, msg) {
  assert.equal(got.approximate, expected.approximate, `${msg} approximate`);
  if (expected.approximateSinceSec == null) {
    assert.equal(got.approximateSinceSec, null, `${msg} approximateSinceSec`);
  } else {
    near(got.approximateSinceSec, expected.approximateSinceSec, TOL, `${msg} approximateSinceSec`);
  }
  assert.equal(got.bearingKnown, expected.bearingKnown, `${msg} bearingKnown`);
  assert.equal(got.distanceSource, expected.distanceSource, `${msg} distanceSource`);
}

test('INDOOR_FIX constants match the golden vector contract', () => {
  for (const [k, v] of Object.entries(V.constants)) {
    assert.deepEqual(INDOOR_FIX[k], v, `constant ${k}`);
  }
  assert.deepEqual(Object.keys(V.constants).sort(), Object.keys(INDOOR_FIX).sort());
});

test('vector list covers the F6 contract case names verbatim', () => {
  const required = [
    'indoor_wifi_fix_detected',
    'outdoor_gnss_ok',
    'transient_bad_fix_under_20s_ignored',
    'android_fused_no_gnss_detected',
    'boundary_exactly_20s',
  ];
  const names = V.cases.map((c) => c.name);
  for (const name of required) assert.ok(names.includes(name), `missing vector case ${name}`);
  assert.equal(new Set(names).size, names.length, 'vector case names must be unique');
});

for (const c of V.cases) {
  test(`vector replay: ${c.name}`, () => {
    assert.ok(Array.isArray(c.fixes) && c.fixes.length > 0, `${c.name}: fixes must be a non-empty list`);
    for (const f of c.fixes) assert.ok(Number.isFinite(f.at), `${c.name}: every fix needs an explicit 'at' in seconds`);
    assertClassification(classifyIndoorFix(c.fixes), c.expected, c.name);
  });
}

test('the boundary is >= sustainedSec: exactly 20 s is approximate, one sample less is not', () => {
  const boundary = V.cases.find((c) => c.name === 'boundary_exactly_20s');
  const short = V.cases.find((c) => c.name === 'boundary_19s_not_sustained');
  assert.ok(boundary && short, 'both boundary cases must be in the vectors');
  assert.equal(classifyIndoorFix(boundary.fixes).approximate, true);
  assert.equal(classifyIndoorFix(short.fixes).approximate, false);
  assert.equal(classifyIndoorFix(short.fixes).approximateSinceSec, null);
});

test('classifyIndoorFix folds through indoorFixStep one sample at a time (same verdict)', () => {
  for (const c of V.cases) {
    let state = initialIndoorFixState();
    for (const fix of c.fixes) state = indoorFixStep(state, fix);
    const folded = classifyIndoorFix(c.fixes);
    assert.equal(state.approximate, folded.approximate, `${c.name}: step vs classify`);
    assert.equal(
      folded.approximate ? state.poorSinceSec : null,
      folded.approximateSinceSec,
      `${c.name}: approximateSinceSec is the first poor fix of the run`,
    );
  }
});

test('indoorFixStep returns a new state and never mutates the previous one', () => {
  const start = initialIndoorFixState();
  const snapshot = JSON.stringify(start);
  const poor = { at: 0, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 };
  const next = indoorFixStep(start, poor);
  assert.equal(JSON.stringify(start), snapshot, 'previous state must be untouched');
  assert.notEqual(next, start, 'a new state object is returned');
  assert.equal(next.poorSinceSec, 0);
  assert.equal(next.approximate, false, 'a single poor fix is not yet sustained');
  assert.equal(next.reason, INDOOR_FIX_REASONS.poorPending);
  // A frozen start state must not make the step throw either (no in-place writes anywhere).
  assert.ok(Object.isFrozen(start));
});

test('reason codes follow the F6 run lifecycle', () => {
  const poor = (at) => ({ at, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 });
  const good = (at) => ({ at, horizontalAccuracy: 5, speedAccuracy: 0.4, courseAccuracy: 12 });

  let s = indoorFixStep(initialIndoorFixState(), poor(0));
  assert.equal(s.reason, INDOOR_FIX_REASONS.poorPending);
  for (let at = 1; at <= 19; at += 1) s = indoorFixStep(s, poor(at));
  assert.equal(s.reason, INDOOR_FIX_REASONS.poorPending);
  assert.equal(s.approximate, false);
  s = indoorFixStep(s, poor(20));
  assert.equal(s.reason, INDOOR_FIX_REASONS.poorSustained);
  assert.equal(s.approximate, true);
  s = indoorFixStep(s, good(21));
  assert.equal(s.reason, INDOOR_FIX_REASONS.goodFix);
  assert.equal(s.approximate, false);
  assert.equal(s.poorSinceSec, null);

  // Garbage and out-of-order samples leave the state alone.
  const held = indoorFixStep(indoorFixStep(initialIndoorFixState(), poor(10)), null);
  assert.equal(held.reason, INDOOR_FIX_REASONS.invalidFix);
  assert.equal(held.lastAtSec, 10);
  const backwards = indoorFixStep(held, poor(5));
  assert.equal(backwards.reason, INDOOR_FIX_REASONS.outOfOrder);
  assert.equal(backwards.poorSinceSec, 10);

  // A gap longer than maxGapSec restarts the run.
  const afterGap = indoorFixStep(indoorFixStep(initialIndoorFixState(), poor(0)), poor(30));
  assert.equal(afterGap.reason, INDOOR_FIX_REASONS.gapResetPoorFix);
  assert.equal(afterGap.poorSinceSec, 30);
  assert.equal(afterGap.approximate, false);
  const gapThenGood = indoorFixStep(indoorFixStep(initialIndoorFixState(), poor(0)), good(30));
  assert.equal(gapThenGood.reason, INDOOR_FIX_REASONS.gapResetGoodFix);
});

test('isPoorFix separates the iOS and the Android shapes', () => {
  // iOS: accuracy >= minAccuracyM AND both motion accuracies unknown (negative).
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 27, speedAccuracy: -1, courseAccuracy: -1 }), true);
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 26.9, speedAccuracy: -1, courseAccuracy: -1 }), false);
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 35, speedAccuracy: 0.5, courseAccuracy: -1 }), false);
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: 10 }), false);
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 35 }), false, 'unknown motion fields do not count as unknown-to-platform');

  // Android: provider network/fused with hasGnss false. Accuracy is not part of that shape.
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'fused', hasGnss: false }), true);
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'network', hasGnss: false }), true);
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'FUSED', hasGnss: false }), true, 'provider is case-insensitive');
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'network', hasGnss: true }), false);
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'gps', hasGnss: false }), false);
  assert.equal(isPoorFix({ at: 0, accuracyM: 30, provider: 'network' }), false, 'hasGnss must be explicitly false');

  // Garbage never counts as poor.
  assert.equal(isPoorFix(null), false);
  assert.equal(isPoorFix({}), false);
  assert.equal(isPoorFix({ at: 0 }), false, 'no accuracy -> no verdict');

  // A threshold override moves the iOS gate.
  assert.equal(isPoorFix({ at: 0, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 }, { minAccuracyM: 50 }), false);
});

test('normalizeFix maps both platform shapes and rejects garbage', () => {
  const ios = normalizeFix({ at: 12, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 });
  assert.deepEqual(ios, {
    at: 12,
    accM: 35,
    platform: 'ios',
    provider: null,
    hasGnss: null,
    speedAccuracy: -1,
    courseAccuracy: -1,
  });

  const android = normalizeFix({ at: 12, accuracyM: 30, provider: 'fused', hasGnss: false });
  assert.deepEqual(android, {
    at: 12,
    accM: 30,
    platform: 'android',
    provider: 'fused',
    hasGnss: false,
    speedAccuracy: null,
    courseAccuracy: null,
  });

  // Idempotent: an already normalized fix passes through.
  assert.deepEqual(normalizeFix(android), android);

  for (const bad of [null, undefined, 0, 'fix', [], {}, { at: 1 }, { at: NaN, accuracyM: 30 }]) {
    assert.equal(normalizeFix(bad), null, `expected null for ${JSON.stringify(bad)}`);
  }
  // iOS uses a negative horizontalAccuracy for "this fix is invalid"; it is not a poor fix.
  assert.equal(normalizeFix({ at: 1, horizontalAccuracy: -1 }), null);
});

test('indoorFixEffects is the single source of truth for the F6 mapping (F2 + RSSI bands)', () => {
  assert.deepEqual(indoorFixEffects(true), { bearingKnown: false, distanceSource: 'rssi' });
  assert.deepEqual(indoorFixEffects(false), { bearingKnown: null, distanceSource: null });
  for (const c of V.cases) {
    const got = classifyIndoorFix(c.fixes);
    const effects = indoorFixEffects(got.approximate);
    assert.equal(got.bearingKnown, effects.bearingKnown, `${c.name}: bearingKnown from the mapping`);
    assert.equal(got.distanceSource, effects.distanceSource, `${c.name}: distanceSource from the mapping`);
    if (got.approximate) {
      assert.equal(got.bearingKnown, false, `${c.name}: approximate implies no bearing`);
      assert.equal(got.distanceSource, 'rssi', `${c.name}: approximate implies RSSI distance bands`);
    } else {
      assert.equal(got.bearingKnown, null, `${c.name}: not approximate -> caller decides`);
      assert.equal(got.distanceSource, null, `${c.name}: not approximate -> caller decides`);
    }
  }
});

test('classifyIndoorFix tolerates empty and missing input', () => {
  const empty = classifyIndoorFix([]);
  assert.deepEqual(empty, { approximate: false, approximateSinceSec: null, bearingKnown: null, distanceSource: null });
  assert.deepEqual(classifyIndoorFix(null), empty);
  assert.deepEqual(classifyIndoorFix(undefined), empty);
  assert.deepEqual(classifyIndoorFix([null, {}, 'fix']), empty, 'garbage samples are ignored');
});

test('the helper never reads or returns coordinates', () => {
  // 1. The module source mentions no coordinate field at all.
  const src = fs.readFileSync(MODULE_PATH, 'utf8');
  assert.equal(/\blat(itude)?\b/i.test(src), false, 'indoor_fix.mjs must not mention lat/latitude');
  assert.equal(/\blon(gitude)?\b/i.test(src), false, 'indoor_fix.mjs must not mention lon/longitude');

  // 2. Coordinate keys that are present on a raw fix are never touched: touching them throws.
  const trap = (fix) => {
    for (const key of ['lat', 'lon', 'latitude', 'longitude']) {
      Object.defineProperty(fix, key, {
        enumerable: false,
        get() {
          throw new Error(`coordinate ${key} was read`);
        },
      });
    }
    return fix;
  };
  const raw = Array.from({ length: 21 }, (_, i) =>
    trap({ at: i, horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 }),
  );
  raw.push(trap({ at: 21, accuracyM: 30, provider: 'fused', hasGnss: false }));
  const got = classifyIndoorFix(raw);
  assert.equal(got.approximate, true);
  assert.deepEqual(Object.keys(got).sort(), ['approximate', 'approximateSinceSec', 'bearingKnown', 'distanceSource']);

  // 3. No return value carries coordinates either.
  const surfaces = [normalizeFix(raw[0]), initialIndoorFixState(), indoorFixStep(initialIndoorFixState(), raw[0]), got];
  for (const value of surfaces) {
    for (const key of Object.keys(value)) {
      assert.equal(/^(lat|lon|latitude|longitude)$/i.test(key), false, `returned key ${key} looks like a coordinate`);
    }
  }
});
