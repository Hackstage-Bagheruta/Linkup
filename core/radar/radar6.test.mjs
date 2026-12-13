import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RADAR6,
  rssiUpperBoundM,
  rssiContradictsGps,
  newRssiContradictionState,
  rssiContradictionStep,
  r6ListLabel,
  meterBucket,
  rssiBucket,
  radarPlotLogDetail,
  radarPlotLogTrigger,
  bearingBucket,
  rangeBucket,
  plottedRadiusBucket,
  turnRssiBucket,
  turnCaptureLogDetail,
  RADAR_PLOT_LOG,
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

test('a peer fix without rxAt ages on the newest history stamp and is rejected without one', () => {
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  assert.equal(plotR6(byId.peer_no_rxat_history_age_30_point.input).kind, 'point');
  assert.equal(plotR6(byId.peer_no_rxat_history_age_46_list.input).kind, 'list');
  assert.equal(plotR6(byId.peer_no_rxat_no_history_list.input).kind, 'list');
  // A timestamp-less fix must never be treated as "just received", even with a fresh own fix.
  const noStamp = { now: 1000, own: { lat: 43.96585, lon: 28.64305, accuracyM: 5, age: 1 }, peer: { lat: 43.96623, lon: 28.64358, accuracyM: 6 } };
  assert.equal(plotR6(noStamp).kind, 'list');
});

test('negative or far-future peer stamps are stale, a small future skew is tolerated', () => {
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  assert.equal(plotR6(byId.peer_negative_rxat_list.input).kind, 'list');
  assert.equal(plotR6(byId.peer_future_rxat_outside_window_list.input).kind, 'list');
  assert.equal(plotR6(byId.peer_future_rxat_minor_skew_point.input).kind, 'point');
});

test('reset compares against the previous accepted fix, so steady motion keeps its samples', () => {
  const byId = Object.fromEntries(V.smooth.map((c) => [c.id, c]));
  const steady = smoothFixes(byId.steady_motion_no_reset.input.fixes, byId.steady_motion_no_reset.input.now);
  assert.equal(steady.reset, false);
  assert.equal(steady.samples, 3);
  const dropped = smoothFixes(byId.reset_drops_discarded_samples.input.fixes, byId.reset_drops_discarded_samples.input.now);
  assert.equal(dropped.reset, true);
  assert.equal(dropped.samples, 2); // 4 fixes offered, 2 survive the reset
});

test('label boundaries: d <= u close, u < d <= 2u approx, d > 2u exact', () => {
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  const expect = {
    label_boundary_close_at_u: 'close',
    label_boundary_approx_just_over_u: 'approx',
    approx_boundary_2u: 'approx',
    exact_just_over_2u: 'exact',
  };
  for (const [id, kind] of Object.entries(expect)) {
    const got = plotR6(byId[id].input);
    assert.equal(got.kind, 'point', id);
    assert.equal(got.labelKind, kind, `${id}: d=${got.trueDistanceM} u=${got.haloM}`);
  }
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

test('LOC-FAR + RADAR-PRECISION F1: RSSI upper bound contradicts a far indoor GPS distance', () => {
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  const run = (id) => plotR6(byId[id].input);
  for (const id of ['indoor_poor_gps_close_rssi', 'rssi_m65_gps_180_contradicted', 'indoor_poor_gps_rssi_age_10s_override',
    'near_gps_8m_strong_rssi_contradicted', 'rssi_m80_gps_120_contradicted', 'rssi_bound_m75_gps_150_contradicted',
    'contradiction_held_rssi_m90']) {
    const p = run(id);
    assert.equal(p.kind, 'point', id);
    assert.equal(p.rssiOverride, true, id);
    assert.equal(p.bearingKnown, false, `${id}: no bearing on a contradicted GPS`);
    assert.equal(p.clamped, false, id);
    assert.equal(p.label, byId[id].expected.label, id);
  }
  assert.equal(run('indoor_poor_gps_rssi_unknown_distance').label, 'close by');
  for (const id of ['indoor_poor_gps_rssi_stale_11s_no_override', 'rssi_bound_m75_gps_20_kept', 'rssi_m85_gps_80_kept',
    'contradiction_not_yet_active']) {
    assert.equal(run(id).rssiOverride, false, id);
  }
  // Both accuracies bigger than the distance: never a far distance, and no halo number (F3).
  assert.equal(run('both_acc_bigger_than_distance_close_by').label, 'close by');
  assert.equal(run('stale_fix_far').kind, 'list');
  for (const c of V.plot) {
    if (c.expected.kind !== 'point') continue;
    const p = run(c.id);
    assert.equal(p.rssiOverride, c.expected.rssiOverride, c.id);
    assert.equal(p.bearingKnown, c.expected.bearingKnown, c.id);
    // F3: no point label ever prints the halo as a distance, and no RSSI number below 5 m.
    assert.ok(!/close by \(/.test(p.label), `${c.id}: ${p.label}`);
  }
});

test('RADAR-PRECISION F1: bound is monotonic, -75 dBm ~ 24 m; hysteresis sequence', () => {
  for (const c of V.rssi_bound) assert.ok(Math.abs(rssiUpperBoundM(c.rssiDbm) - c.boundM) < 1e-6, String(c.rssiDbm));
  for (let i = 1; i < V.rssi_bound.length; i++) assert.ok(V.rssi_bound[i].boundM > V.rssi_bound[i - 1].boundM);
  assert.ok(Math.abs(rssiUpperBoundM(-75) - 23.7) < 0.1);
  let st = newRssiContradictionState();
  for (const c of V.contradiction_seq) {
    const { now, gpsDistanceM, rssiDbm, rssiAgeSec } = c.input;
    const contradicted = rssiContradictsGps(gpsDistanceM, rssiDbm, rssiAgeSec);
    assert.equal(contradicted, c.expected.contradicted, String(now));
    st = rssiContradictionStep(st, { now, contradicted });
    assert.deepEqual(st, { active: c.expected.active, streak: c.expected.streak, lastAt: c.expected.lastAt }, String(now));
  }
});

test('RADAR-PRECISION F2: bearing only when knowable', () => {
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  for (const id of ['bearing_hidden_d_le_u', 'bearing_hidden_approx_u_lt_d_le_2u', 'bearing_hidden_acc_gt_20', 'bearing_hidden_compass_60', 'bearing_hidden_compass_invalid_negative']) {
    assert.equal(plotR6(byId[id].input).bearingKnown, false, id);
  }
  for (const id of ['bearing_shown_precise_outdoor', 'bearing_shown_acc_20_compass_45']) {
    assert.equal(plotR6(byId[id].input).bearingKnown, true, id);
  }
  assert.equal(r6ListLabel(3), 'Close by, no direction');
  assert.equal(r6ListLabel(7.4), 'Nearby, no direction (~7 m)');
  assert.equal(r6ListLabel(null), 'Nearby, no direction');
});

test('LOC-FAR: LOG-v1 radar_plot buckets (no coordinates)', () => {
  for (const c of V.log_buckets.meters) assert.equal(meterBucket(c.m ?? NaN), c.bucket, String(c.m));
  for (const c of V.log_buckets.rssi) assert.equal(rssiBucket(c.dbm ?? NaN), c.bucket, String(c.dbm));
  const byId = Object.fromEntries(V.plot.map((c) => [c.id, c]));
  assert.ok(V.log_buckets.plots.length >= 6);
  for (const c of V.log_buckets.plots) {
    const input = byId[c.id].input;
    const fresh = input.rssiAgeSec <= RADAR6.closeRssiMaxAgeSec ? input.rssiDbm : null;
    const d = radarPlotLogDetail(plotR6(input), fresh);
    assert.deepEqual(d, c.detail, c.id);
    assert.ok(!JSON.stringify(d).match(/lat|lon|\d{2}\.\d{3}/), 'no coordinates');
  }
});

test('LOG-RADAR-FIELDS: bucket helpers replay (angles and buckets only)', () => {
  const F = V.log_fields;
  for (const c of F.bearing) assert.equal(bearingBucket(c.deg ?? NaN), c.bucket, String(c.deg));
  for (const c of F.range) assert.equal(rangeBucket(c.m), c.bucket, String(c.m));
  for (const c of F.plotted) assert.equal(plottedRadiusBucket(c.plot), c.bucket, JSON.stringify(c.plot));
  for (const c of F.turn_rssi) assert.equal(turnRssiBucket(c.dbm ?? NaN), c.bucket, String(c.dbm));
  for (const c of F.turn_capture) {
    const d = turnCaptureLogDetail(c.input);
    assert.deepEqual(d, c.expected, c.id);
    assert.equal(d.sector_n.length, 360 / RADAR_PLOT_LOG.headingSectorDeg);
  }
  const byId = Object.fromEntries(V.plot.map((cc) => [cc.id, cc]));
  assert.deepEqual(radarPlotLogDetail(plotR6(byId[F.truth.id].input), null, { truthBearingDeg: F.truth.truthBearingDeg }), F.truth.detail);
  assert.equal(F.trigger.field_keys_changed_same_trigger, true);
  assert.equal(F.trigger.label_changed_new_trigger, true);
  assert.equal(radarPlotLogTrigger(radarPlotLogDetail(plotR6(byId[F.truth.id].input), null)), F.trigger.base);
});

// The four MANUAL rows of tools/radar/field_check.py (FC-2..FC-5) name the log gaps these keys close.
test('LOG-RADAR-FIELDS: radar_plot / turn_capture can answer field checks FC-2..FC-5', () => {
  const plots = V.log_buckets.plots.map((c) => c.detail);
  assert.ok(plots.length >= 6);
  for (const d of plots) {
    // FC-2 "no bearing shown indoors": a bool on every record.
    assert.equal(typeof d.bearing, 'boolean');
    // FC-3 "label equals the drawn ring": range + drawn radius (+ label / gps_dist_b already there).
    assert.match(d.range_b, /^(r25|r50|r100|r250|none)$/);
    assert.match(d.plotted_r_b, /^(f(0\.\d|1\.0)|unplaced|none)$/);
    if (!d.bearing) assert.equal(d.plotted_r_b, 'unplaced');
    // FC-5 "arrow within +/-30 deg with GPS acc <= 10 m": accuracy buckets + the drawn bearing.
    assert.ok(RADAR_PLOT_LOG.meterLabels.includes(d.own_acc_b) || d.own_acc_b === 'none');
    assert.ok(RADAR_PLOT_LOG.meterLabels.includes(d.peer_acc_b) || d.peer_acc_b === 'none');
    assert.equal(d.bearing ? /^b\d+$/.test(d.bearing_b) : d.bearing_b === 'none', true);
    // Truth is absent unless the field sheet gives it (absent != 0 deg).
    assert.equal('truth_bearing_b' in d, false);
    assert.ok(!JSON.stringify(d).match(/lat|lon|\d{2}\.\d{3}/), 'no coordinates');
  }
  assert.ok(plots.some((d) => d.bearing) && plots.some((d) => !d.bearing));
  // FC-4 "Turn 360 cone within +/-30 deg": per-sector raw + filtered RSSI, estimate, truth.
  const tc = V.log_fields.turn_capture[0].expected;
  for (const k of ['n', 'sector_n', 'raw_b', 'filt_b', 'est_bearing_b', 'spread_b', 'truth_bearing_b']) assert.ok(k in tc, k);
  assert.ok(!JSON.stringify(V.log_fields).match(/lat|lon/), 'no coordinates');
});
