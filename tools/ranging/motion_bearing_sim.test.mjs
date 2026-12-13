import test from 'node:test';
import assert from 'node:assert/strict';
import { bearingErrorDeg, collectSamples, solvePosition, makeRng } from './motion_bearing_sim.mjs';

test('zero noise, straight walk: the fit is exact AND correctly reported as mirror-ambiguous', () => {
  const rng = makeRng(1);
  const samples = collectSamples({ leg1M: 4, sigma: 0, rng });
  const peer = solvePosition(samples);
  // Geometry is mirror-symmetric about the walk line, so BOTH (2,4) and (-2,4) fit perfectly.
  assert.ok(Math.abs(peer.x) > 1.9 && Math.abs(peer.x) < 2.1, `|x| should be ~2, got ${peer.x}`);
  assert.ok(Math.abs(peer.y - 4) < 0.05, `peer y ${peer.y}`);
  assert.equal(peer.ambiguous, true, 'a straight walk must be reported ambiguous, never silently resolved');
});

test('the mirror-image failure is reachable: solving from the wrong side is not silently accepted', () => {
  const rng = makeRng(7);
  const samples = collectSamples({ leg1M: 4, sigma: 0.5, rng });
  const peer = solvePosition(samples);
  if (!peer.ambiguous) {
    // If it dares to resolve, it must have resolved to the true side (+x).
    assert.ok(peer.x > 0, `resolved to the mirror side (x=${peer.x}) without flagging ambiguity`);
  }
});

test('a turn breaks the symmetry: L-shaped walk at zero noise resolves exactly and is not ambiguous', () => {
  const rng = makeRng(3);
  const samples = collectSamples({ leg1M: 4, leg2M: 4, sigma: 0, rng });
  const peer = solvePosition(samples);
  assert.ok(Math.abs(peer.x - 2) < 0.05, `peer x ${peer.x}`);
  assert.ok(Math.abs(peer.y - 4) < 0.05, `peer y ${peer.y}`);
  assert.equal(peer.ambiguous, false, 'an L-shaped walk must resolve, not refuse');
});

test('L-shaped 5 m + 5 m at 0.5 m ranging noise gives an arrow-grade bearing', () => {
  const r = bearingErrorDeg({ leg1M: 5, leg2M: 5, sigma: 0.5 });
  assert.ok(r.p90 <= 10, `p90 ${r.p90} deg is not arrow-grade`);
  assert.ok(r.ambiguousRate < 0.05, `refusal rate ${r.ambiguousRate} too high for an L walk`);
});

test('a straight walk refuses often - that is the honest output, not a failure', () => {
  const r = bearingErrorDeg({ leg1M: 5, sigma: 0.5 });
  assert.ok(r.ambiguousRate > 0.05, `a straight walk should refuse sometimes; got ${r.ambiguousRate}`);
});

test('more noise never improves the estimate', () => {
  const good = bearingErrorDeg({ leg1M: 5, leg2M: 5, sigma: 0.5 });
  const bad = bearingErrorDeg({ leg1M: 5, leg2M: 5, sigma: 2.0 });
  assert.ok(bad.median > good.median, `median did not degrade: ${good.median} -> ${bad.median}`);
});

test('deterministic: the same seed gives the same numbers', () => {
  const a = bearingErrorDeg({ leg1M: 4, leg2M: 4, sigma: 1.0, trials: 50, seed: 42 });
  const b = bearingErrorDeg({ leg1M: 4, leg2M: 4, sigma: 1.0, trials: 50, seed: 42 });
  assert.deepEqual(a, b);
});

