import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { LOC_ASSIST, assistOwnPosition, ownFixUsable, usableAnchors, haversineMeters } from './assist.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'assist_vectors.json'), 'utf8'));
const byId = Object.fromEntries(V.cases.map((c) => [c.id, c]));

test('vectors replay (assist_vectors.json)', () => {
  assert.deepEqual(V.constants, { ...LOC_ASSIST });
  for (const c of V.cases) {
    const got = assistOwnPosition(c.input);
    if (c.expected == null) {
      assert.equal(got, null, c.id);
      continue;
    }
    assert.ok(got, c.id);
    for (const k of ['lat', 'lon', 'accuracyM']) assert.ok(Math.abs(got[k] - c.expected[k]) <= V.float_tolerance, `${c.id} ${k}`);
    assert.equal(got.method, c.expected.method, c.id);
    assert.deepEqual(got.anchorIds, c.expected.anchorIds, c.id);
  }
});

test('task examples: 1 friend at -55 dBm -> its position, r = acc + RSSI distance', () => {
  const e = byId.no_fix_one_friend_minus55.expected;
  const a = byId.no_fix_one_friend_minus55.input.anchors[0];
  assert.equal(e.method, 'single');
  assert.equal(e.accuracyM, a.accuracyM + a.rssiDistanceM);
  assert.ok(Math.abs(e.lat - a.lat) < 1e-6 && Math.abs(e.lon - a.lon) < 1e-6);
});

test('3 friends trilaterate to the truth; the truth is always inside the circle', () => {
  assert.ok(byId.no_fix_three_friends_exact.expected.errorToTruthM < 0.01);
  for (const c of V.cases) {
    if (c.expected) assert.ok(c.expected.errorToTruthM <= c.expected.accuracyM, `${c.id}: truth outside circle`);
  }
});

test('stale / weak / imprecise anchors ignored, good GPS -> no assist', () => {
  for (const id of ['gps_good_no_assist', 'own_age_10s_no_assist', 'own_acc_50m_no_assist', 'anchor_fix_stale_61s_ignored',
    'anchor_rssi_weak_ignored', 'anchor_rssi_stale_ignored', 'anchor_poor_accuracy_ignored', 'no_anchors']) {
    assert.equal(byId[id].expected, null, id);
  }
  assert.deepEqual(byId.mixed_one_good_two_bad.expected.anchorIds, ['good']);
  assert.equal(byId.ten_anchors_capped_at_8.expected.anchorIds.length, LOC_ASSIST.maxAnchors);
});

test('ownFixUsable / usableAnchors edges', () => {
  assert.equal(ownFixUsable(null), false);
  assert.equal(ownFixUsable({ lat: 1, lon: 1, accuracyM: 5, age: 1 }), true);
  assert.equal(ownFixUsable({ lat: 1, lon: 1, accuracyM: 5, age: 1, indoorWrong: true }), false);
  assert.equal(ownFixUsable({ lat: 1, lon: 1, accuracyM: 0, age: 1 }), false);
  assert.deepEqual(usableAnchors(null, 0), []);
  assert.ok(haversineMeters(0, 0, 0, 0) === 0);
});
