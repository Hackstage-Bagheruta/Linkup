import test from 'node:test';
import assert from 'node:assert/strict';
import { bearingErrorDeg, collectSamples, solvePosition, makeRng } from './motion_bearing_sim.mjs';

test('zero noise: the fit is exact, so the estimator is not the source of the error', () => {
  const rng = makeRng(1);
  const samples = collectSamples({ walkM: 4, sigma: 0, rng });
  const peer = solvePosition(samples);
  assert.ok(Math.abs(peer.x - 2) < 0.05, `peer x ${peer.x}`);
  assert.ok(Math.abs(peer.y - 4) < 0.05, `peer y ${peer.y}`);
});

test('a 2 m walk at 1 m ranging noise is not an arrow: p90 worse than 20 deg', () => {
  const r = bearingErrorDeg({ walkM: 2, sigma: 1.0 });
  assert.ok(r.p90 > 20, `expected p90 over 20 deg, got ${r.p90}`);
});

test('5 m at 0.5 m ranging noise: p90 inside 20 deg for most runs', () => {
  const r = bearingErrorDeg({ walkM: 5, sigma: 0.5 });
  assert.ok(r.p90 <= 20, `p90 ${r.p90} deg is worse than the 20 deg we would draw an arrow for`);
});

test('more noise never improves the estimate', () => {
  const good = bearingErrorDeg({ walkM: 5, sigma: 0.5 });
  const bad = bearingErrorDeg({ walkM: 5, sigma: 2.0 });
  assert.ok(bad.median > good.median, `median did not degrade: ${good.median} -> ${bad.median}`);
});

test('a longer walk never hurts (more information, same geometry)', () => {
  const short = bearingErrorDeg({ walkM: 2, sigma: 1.0 });
  const long = bearingErrorDeg({ walkM: 6, sigma: 1.0 });
  assert.ok(long.p90 <= short.p90, `p90 did not improve: ${short.p90} -> ${long.p90}`);
});

test('deterministic: the same seed gives the same numbers', () => {
  const a = bearingErrorDeg({ walkM: 4, sigma: 1.0, trials: 50, seed: 42 });
  const b = bearingErrorDeg({ walkM: 4, sigma: 1.0, trials: 50, seed: 42 });
  assert.deepEqual(a, b);
});

