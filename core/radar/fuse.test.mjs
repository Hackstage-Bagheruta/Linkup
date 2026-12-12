import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { FUSE, fuseLocations, fusedPeerFix, plotR6Fused } from './fuse.mjs';
import { RADAR3, RADAR6, haversineMeters } from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'fuse_vectors.json'), 'utf8'));
const TOL = V.float_tolerance;
const byId = Object.fromEntries(V.fuse.map((c) => [c.id, c]));

function near(actual, expected, tol, msg) {
  assert.ok(Number.isFinite(actual), `${msg}: actual ${actual} not finite`);
  assert.ok(Math.abs(actual - expected) <= tol, `${msg}: ${actual} != ${expected} (tol ${tol})`);
}

test('fuse constants match the shared contract (r6 TTLs, k = 2.5)', () => {
  assert.equal(FUSE.k, V.constants.k);
  assert.deepEqual({ ...FUSE.ttlSec }, V.constants.ttlSec);
  assert.equal(FUSE.ttlSec.ble, RADAR6.peerFixTtlSec);
  assert.equal(FUSE.ttlSec.net, RADAR3.netFixMaxAgeSec);
});

test('fuse vectors replay exactly', () => {
  for (const c of V.fuse) {
    const got = fuseLocations(c.input.sources, c.input.now, c.input.k == null ? {} : { k: c.input.k });
    if (c.expected == null) {
      assert.equal(got, null, c.id);
      continue;
    }
    assert.ok(got, `${c.id}: expected a fused fix`);
    near(got.lat, c.expected.lat, TOL, `${c.id} lat`);
    near(got.lon, c.expected.lon, TOL, `${c.id} lon`);
    near(got.accM, c.expected.accM, TOL, `${c.id} accM`);
    assert.deepEqual(got.used, c.expected.used, `${c.id} used`);
    assert.deepEqual(got.rejected, c.expected.rejected, `${c.id} rejected`);
    assert.equal(got.conflict, c.expected.conflict, `${c.id} conflict`);
  }
});

test('the human lead example: A and B agree, C is eliminated from the average', () => {
  const c = byId.human_lead_abc_rejects_c;
  const got = fuseLocations(c.input.sources, c.input.now);
  assert.deepEqual(got.used, ['ble', 'net']);
  assert.deepEqual(got.rejected, ['rssi']);
  assert.equal(got.conflict, false);
  near(got.lat, 1, TOL, 'lat');
  near(got.lon, 2, TOL, 'lon');
});

test('an RSSI estimate with a huge accuracy cannot move the fused fix', () => {
  const c = byId.rssi_huge_acc_does_not_shift_centre;
  const ble = c.input.sources.find((s) => s.source === 'ble');
  const got = fuseLocations(c.input.sources, c.input.now);
  const shiftM = haversineMeters(ble.lat, ble.lon, got.lat, got.lon);
  assert.ok(shiftM < 0.5, `shift ${shiftM} m should stay under 0.5 m`);
  assert.deepEqual(got.used, ['ble', 'rssi']);
  near(got.accM, 8, TOL, 'accuracy floored at the best single method');
});

test('no usable method returns null instead of a stale fix', () => {
  assert.equal(fuseLocations(byId.all_expired_returns_null.input.sources, 1000), null);
  assert.equal(fuseLocations([], 1000), null);
  assert.equal(fuseLocations(null, 1000), null);
  assert.equal(fuseLocations(byId.invalid_and_unknown_dropped.input.sources, 1000), null);
});

test('per-method TTL boundaries (ble 45 s, net 60 s, rssi 10 s)', () => {
  const at = (source, ageSec) => [{ source, lat: 43.96585, lon: 28.64305, accM: 8, at: 1000 - ageSec }];
  for (const [source, ttl] of Object.entries(FUSE.ttlSec)) {
    assert.ok(fuseLocations(at(source, ttl), 1000), `${source} at exactly ${ttl} s must survive`);
    assert.equal(fuseLocations(at(source, ttl + 1), 1000), null, `${source} at ${ttl + 1} s must expire`);
  }
  // A clock a few seconds ahead is skew, not a bad source; a fix from the far future is not a fix.
  assert.ok(fuseLocations(at('ble', -FUSE.futureToleranceSec), 1000), 'skew inside the tolerance is kept');
  assert.equal(fuseLocations(at('ble', -(FUSE.futureToleranceSec + 1)), 1000), null, 'far-future fix dropped');
});

test('one fix per method: the first entry of a method wins', () => {
  const sources = [
    { source: 'ble', lat: 43.96585, lon: 28.64305, accM: 8, at: 998 },
    { source: 'ble', lat: 43.99, lon: 28.7, accM: 2, at: 999 },
  ];
  const got = fuseLocations(sources, 1000);
  near(got.lat, sources[0].lat, TOL, 'first ble fix');
  assert.deepEqual(got.used, ['ble']);
});

test('two contradictory methods keep the more precise one and flag conflict', () => {
  const c = byId.two_conflict_keeps_more_precise;
  const got = fuseLocations(c.input.sources, c.input.now);
  assert.equal(got.conflict, true);
  assert.deepEqual(got.used, ['rssi']);
  assert.deepEqual(got.rejected, ['ble']);
  near(got.accM, 5, TOL, 'accuracy of the winner, not of the mean');
});

test('the gate is a parameter: k=50 keeps the same pair on the radar', () => {
  const c = byId.k_param_widens_gate;
  const strict = fuseLocations(c.input.sources, c.input.now);
  const wide = fuseLocations(c.input.sources, c.input.now, { k: 50 });
  assert.equal(strict.conflict, true);
  assert.equal(wide.conflict, false);
  assert.deepEqual(wide.used, ['ble', 'rssi']);
});

test('a redundant system degrades instead of failing: drop one method, the rest carry the fix', () => {
  const all = [
    { source: 'ble', lat: 43.96585, lon: 28.64305, accM: 6, at: 998 },
    { source: 'net', lat: 43.96587, lon: 28.64307, accM: 10, at: 990 },
    { source: 'rssi', lat: 43.96586, lon: 28.64308, accM: 15, at: 996 },
  ];
  const fusedAll = fuseLocations(all, 1000);
  for (const alive of ['ble', 'net', 'rssi']) {
    const got = fuseLocations(all.filter((s) => s.source !== alive), 1000);
    assert.ok(got, `two remaining methods (${alive} missing) must still produce a fix`);
    assert.equal(got.conflict, false);
    assert.ok(haversineMeters(fusedAll.lat, fusedAll.lon, got.lat, got.lon) < 5, `${alive} missing: fix moves < 5 m`);
  }
});

test('r6 integration: plotR6 receives the fused fix as the peer fix', () => {
  const c = V.integration[0];
  const { fused, plot } = plotR6Fused(c.input);
  assert.ok(fused);
  const peer = fusedPeerFix(fused, c.input.now);
  near(peer.lat, fused.lat, TOL, 'peer lat');
  near(peer.accuracyM, fused.accM, TOL, 'peer accuracy');
  assert.equal(peer.rxAt, c.input.now);
  assert.equal(plot.kind, 'point');
  assert.equal(fusedPeerFix(null, 1000), null);
});

test('integration vectors replay exactly', () => {
  for (const c of V.integration) {
    const { fused, plot } = plotR6Fused(c.input);
    if (c.expected.fused == null) {
      assert.equal(fused, null, c.id);
    } else {
      assert.ok(fused, `${c.id}: expected a fused fix`);
      near(fused.lat, c.expected.fused.lat, TOL, `${c.id} fused lat`);
      near(fused.lon, c.expected.fused.lon, TOL, `${c.id} fused lon`);
      near(fused.accM, c.expected.fused.accM, TOL, `${c.id} fused accM`);
    }
    const exp = c.expected.plot;
    assert.equal(plot.kind, exp.kind, `${c.id} plot kind`);
    if (exp.kind !== 'point') {
      assert.equal(plot.label, exp.label, `${c.id} plot label`);
      continue;
    }
    assert.equal(plot.label, exp.label, `${c.id} plot label`);
    assert.equal(plot.labelKind, exp.labelKind, `${c.id} plot labelKind`);
    assert.equal(plot.clamped, exp.clamped, `${c.id} plot clamped`);
    near(plot.bearingDeg, exp.bearingDeg, TOL, `${c.id} bearingDeg`);
    near(plot.distanceM, exp.distanceM, TOL, `${c.id} distanceM`);
    near(plot.trueDistanceM, exp.trueDistanceM, TOL, `${c.id} trueDistanceM`);
    near(plot.haloM, exp.haloM, TOL, `${c.id} haloM`);
  }
});
