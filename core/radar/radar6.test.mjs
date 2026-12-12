import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RADAR6,
  smoothFixes,
  pickRangeM,
  plotR6,
  senderDecision,
  haversineMeters,
} from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'radar6_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;

function near(actual, expected, tol, msg) {
  assert.ok(Number.isFinite(actual), `${msg}: actual ${actual} not finite`);
  assert.ok(Math.abs(actual - expected) <= tol, `${msg}: ${actual} != ${expected} (tol ${tol})`);
}

test('r6 constants match the shared contract', () => {
  for (const [k, v] of Object.entries(V.constants)) {
    assert.deepEqual(RADAR6[k], v, `constant ${k}`);
  }
});

test('smoothFixes vectors replay exactly', () => {
  for (const c of V.smooth) {
    const got = smoothFixes(c.input.fixes, c.input.now);
    if (c.expected == null) {
      assert.equal(got, null, c.id);
      continue;
    }
    assert.ok(got, `${c.id}: expected a fix`);
    near(got.lat, c.expected.lat, TOL, `${c.id} lat`);
    near(got.lon, c.expected.lon, TOL, `${c.id} lon`);
    near(got.accuracyM, c.expected.accuracyM, TOL, `${c.id} accuracy`);
    assert.equal(got.samples, c.expected.samples, `${c.id} samples`);
    assert.equal(got.reset, c.expected.reset, `${c.id} reset`);
  }
});

test('smoothing keeps the newest fix while it is within TTL (10 s window is history-only)', () => {
  const byId = Object.fromEntries(V.smooth.map((c) => [c.id, c]));
  assert.ok(smoothFixes(byId.newest_30s_old_within_ttl.input.fixes, byId.newest_30s_old_within_ttl.input.now));
  assert.equal(smoothFixes(byId.newest_46s_old_outside_ttl.input.fixes, byId.newest_46s_old_outside_ttl.input.now), null);
  const p30 = V.plot.find((c) => c.id === 'peer_30s_old_single_fix_point');
  const p46 = V.plot.find((c) => c.id === 'peer_46s_old_list');
  assert.equal(plotR6(p30.input).kind, 'point');
  assert.equal(plotR6(p46.input).kind, 'list');
  assert.equal(plotR6(V.plot.find((c) => c.id === 'net_peer_50s_peer_ttl_60_point').input).kind, 'point');
});

test('smoothing accuracy never beats the newest fix (correlated-error floor)', () => {
  const floor = V.smooth.find((c) => c.id === 'correlated_floor_five_10m');
  assert.equal(floor.expected.accuracyM, 10);
  const corr = V.plot.find((c) => c.id === 'correlated_accuracy_floor');
  assert.ok(corr.expected.own.accuracyM >= 10 - TOL);
  assert.ok(corr.expected.peer.accuracyM >= 10 - TOL);
});

test('pickRangeM vectors replay exactly', () => {
  for (const c of V.range) {
    assert.equal(pickRangeM(c.input), c.expected, `range for ${c.input}`);
  }
});

test('plotR6 vectors replay exactly (point + halo, list, clamp)', () => {
  for (const c of V.plot) {
    const got = plotR6(c.input);
    const exp = c.expected;
    assert.equal(got.kind, exp.kind, `${c.id} kind`);
    assert.equal(got.source, exp.source, `${c.id} source`);
    assert.equal(got.label, exp.label, `${c.id} label`);
    if (exp.kind === 'point') {
      assert.equal(got.labelKind, exp.labelKind, `${c.id} labelKind`);
      assert.equal(got.clamped, exp.clamped, `${c.id} clamped`);
      near(got.bearingDeg, exp.bearingDeg, TOL, `${c.id} bearing`);
      near(got.distanceM, exp.distanceM, TOL, `${c.id} distance`);
      near(got.trueDistanceM, exp.trueDistanceM, TOL, `${c.id} trueDistance`);
      near(got.haloM, exp.haloM, TOL, `${c.id} halo`);
      if (exp.clamped) assert.ok(got.distanceM <= got.rangeM, `${c.id}: clamped inside range`);
      near(got.own.lat, exp.own.lat, TOL, `${c.id} own lat`);
      near(got.peer.lat, exp.peer.lat, TOL, `${c.id} peer lat`);
    } else {
      assert.equal(got.distanceM, exp.distanceM, `${c.id} list distance`);
    }
  }
});

test('r6 never returns a ring: GPS is a point, no GPS is a list', () => {
  for (const c of V.plot) {
    const got = plotR6(c.input);
    assert.ok(got.kind === 'point' || got.kind === 'list', `${c.id}: kind ${got.kind}`);
    assert.notEqual(got.kind, 'ring');
  }
});

test('halo is the RSS combination, not the sum', () => {
  for (const c of V.plot) {
    if (c.expected.kind !== 'point') continue;
    const sum = c.expected.own.accuracyM + c.expected.peer.accuracyM;
    assert.ok(c.expected.haloM < sum - 1e-9, `${c.id}: halo ${c.expected.haloM} must be < sum ${sum}`);
  }
});

test('Find cadence: FLAG_REQ age <= 3 s answers every 2 s, else 5 s', () => {
  for (const c of V.find_cadence) {
    const got = senderDecision(c.input);
    assert.equal(got.send, c.expected.send, `${c.id} send`);
    assert.equal(got.intervalSec, c.expected.intervalSec, `${c.id} interval`);
  }
  const ages = V.find_cadence.filter((c) => c.input.lastReqAt != null)
    .map((c) => c.input.now - c.input.lastReqAt);
  for (const a of [0, 2, 3, 4, 6]) assert.ok(ages.includes(a), `vector for REQ age ${a}`);
});

test('clamped point distance equals the range and keeps the true distance', () => {
  const clamped = V.plot.filter((c) => c.expected.kind === 'point' && c.expected.clamped);
  assert.ok(clamped.length >= 3, 'expected clamped vectors');
  for (const c of clamped) {
    assert.equal(c.expected.distanceM, c.expected.rangeM, c.id);
    assert.ok(c.expected.trueDistanceM > c.expected.rangeM, c.id);
    assert.ok(haversineMeters(c.expected.own.lat, c.expected.own.lon, c.expected.peer.lat, c.expected.peer.lon) > 0);
  }
});
