import test from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import {
  CAL1_CONSTANTS,
  WindowedHll,
  crowdDisplay,
  roundPeople,
  formatThousands,
} from './windowed_hll.mjs';
import { WINDOWED_PATH, generateWindowedVectors, serialize, deviceId } from './gen_windowed.mjs';

const T0 = 1797064800;

test('committed windowed_hll_vectors.json matches the reference implementation byte for byte', () => {
  assert.equal(readFileSync(WINDOWED_PATH, 'utf8'), serialize(generateWindowedVectors()));
});

test('rotating addresses do not accumulate beyond the 2-minute window', () => {
  const w = new WindowedHll();
  for (let b = 0; b < 40; b++) { // 10 minutes, 100 new IDs every 15 s (address rotation)
    w.recordScanInterval(T0 + 15 * b, T0 + 15 * b + 15);
    for (let i = 0; i < 100; i++) w.add(deviceId(100 * b + i), T0 + 15 * b + 1);
  }
  const now = T0 + 40 * 15 - 1;
  const est = w.estimate(now);
  assert.ok(est > 760 && est < 840, `window holds ~800 IDs, got ${est}`); // a cumulative sketch would say ~4000
  assert.equal(w.foregroundSec(now), 120);
});

test('the window drops buckets older than 8 × 15 s and resets recycled slots', () => {
  const w = new WindowedHll();
  w.add('aa:bb:cc:dd:ee:01', T0);
  assert.equal(Math.round(w.estimate(T0 + 119)), 1); // epoch +7: still inside
  assert.equal(Math.round(w.estimate(T0 + 120)), 0); // epoch +8: outside
  w.add('aa:bb:cc:dd:ee:02', T0 + 120); // recycles the slot of epoch 0
  w.add('aa:bb:cc:dd:ee:03', T0 + 5); // late observation for the recycled epoch: ignored
  assert.equal(Math.round(w.estimate(T0 + 120)), 1);
});

test('scan intervals are split across bucket boundaries and age out', () => {
  const w = new WindowedHll();
  w.recordScanInterval(T0 + 10, T0 + 40); // 5 + 15 + 10
  assert.equal(w.foregroundSec(T0 + 40), 30);
  assert.equal(w.foregroundSec(T0 + 120), 25); // epoch 0 (5 s) left the window
  w.recordScanInterval(T0 + 50, T0 + 50); // empty interval: no-op
  assert.equal(w.foregroundSec(T0 + 120), 25);
});

test('min-sample rule: < 30 s of foreground scanning or < 5 devices shows "—"', () => {
  assert.equal(crowdDisplay(700, 29).state, 'insufficient');
  assert.equal(crowdDisplay(4, 120).state, 'insufficient');
  assert.equal(crowdDisplay(4.6, 30).state, 'range'); // rounds to 5 devices
  assert.equal(crowdDisplay(700, 30, { ...CAL1_CONSTANTS, nStatic: 700 }).state, 'insufficient');
});

test('people range matches the research report example and rounding rule', () => {
  assert.equal(crowdDisplay(700, 120).text, 'About 800–2,000 people around');
  assert.equal(roundPeople(777.8), 800);
  assert.equal(roundPeople(1460), 1500);
  assert.equal(roundPeople(9.5), 10);
  assert.equal(formatThousands(40000), '40,000');
  const { low, high } = crowdDisplay(1000, 120);
  assert.ok(low < 1000 / CAL1_CONSTANTS.pDet && high > 1000 / CAL1_CONSTANTS.pDet);
});
