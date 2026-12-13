import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  BEARING_SOURCES,
  EDGE_FAMILIES,
  EDGE_SOURCES,
  FUSION_REASONS,
  HANDEDNESS_DATUMS,
  NODE_KINDS,
  RANGING,
  ROTATION_DATUMS,
  bearingSigmaDeg,
  branchBearings,
  canRange,
  components,
  fuseCrowd,
  gaugeAmbiguity,
  gramConsistency,
  identifyBadPair,
  mirrorCheck,
  normalizeDatum,
  normalizeEdge,
  redundancy,
  solvePeer,
  staleSigmaM,
  triangleAdmissible,
} from './fusion.mjs';
import { mirrorInvariance, tables } from './fusion_sim.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.resolve(__dirname, './traces/ranging_vectors.json'), 'utf8'));

const triangle = (side) => ({ ab: side, ac: side, bc: side });
const fullDatum = { rotation: 'bearing', handedness: 'signed_motion', handBranch: 1 };

// ---------------------------------------------------------------------------------------------------
// The constants, pinned. Every one is inherited from UWB-FINDING §1.3 except the two named here, and a
// change to any of them must move this test rather than silently move the product.
// ---------------------------------------------------------------------------------------------------

test('constants are the frozen block, and the two new ones are named', () => {
  assert.equal(vectors.constants.nan_rtt_sigma_m, 2.0);
  assert.equal(vectors.constants.ble_cs_sigma_m, 0.15);
  assert.equal(vectors.constants.uwb_sigma_m, 0.3);
  assert.equal(vectors.constants.walk_min_leg_m, 4.0);
  assert.equal(vectors.constants.walk_min_turn_deg, 60);
  assert.equal(vectors.constants.arrow_max_bearing_sigma_deg, 10);
  assert.equal(vectors.constants.compass_max_accuracy_deg, 45);
  assert.equal(RANGING.contradictionSigmas, 3);
  assert.equal(RANGING.minAltitudeSigmas, 3);
});

test('the enums are frozen and exhaustive, and no reason is an empty slot', () => {
  assert.deepEqual(vectors.enums.reasons, [...FUSION_REASONS]);
  assert.deepEqual(vectors.enums.edge_sources, [...EDGE_SOURCES]);
  assert.deepEqual(vectors.enums.node_kinds, [...NODE_KINDS]);
  assert.deepEqual(vectors.enums.rotation_datums, [...ROTATION_DATUMS]);
  assert.deepEqual(vectors.enums.handedness_datums, [...HANDEDNESS_DATUMS]);
  assert.equal(new Set(FUSION_REASONS).size, FUSION_REASONS.length, 'duplicate reason in the enum');
  // The enum is the contract. A reason nothing can ever emit is a promise the code does not keep — the
  // culprit-naming half of this module was removed because the measurement refused it, and its reason went
  // with it. This assertion is what stops an unused value creeping back in.
  assert.equal(FUSION_REASONS.includes('pair_contradicts_resolved'), false);
});

// ---------------------------------------------------------------------------------------------------
// R1 — no drawn triangle when the ranges cannot be the sides of any triangle.
// ---------------------------------------------------------------------------------------------------

test('R1: ranges that cannot be the sides of any triangle are refused, at any sigma', () => {
  for (const sigmaM of [0, 0.15, 2.0, 10]) {
    const r = triangleAdmissible({ ab: 1, ac: 1, bc: 5 }, sigmaM);
    assert.equal(r.reason, 'ranges_contradict', `sigma ${sigmaM} must still refuse`);
    assert.equal(r.admissible, false);
    assert.equal(r.areaM2, null, 'an impossible triangle has no area');
    // The product sentence: no triangle is drawn, so no bearing exists to draw one from.
    const peer = solvePeer({ ab: 1, ac: 1, bc: 5, sigmaM, datum: fullDatum });
    assert.equal(peer.bearingDeg, null);
    assert.equal(peer.directionKnown, false);
    assert.equal(peer.reason, 'ranges_contradict');
  }
});

test('R1b: the boundary is not a triangle — a + b = c is collinear, and collinear is unusable', () => {
  const r = triangleAdmissible({ ab: 3, ac: 4, bc: 7 }, 0.15);
  assert.equal(r.reason, 'ranges_contradict');
  assert.ok(r.slackMinM <= 0, `slack should be exactly 0, got ${r.slackMinM}`);
});

test('R1c: an impossible triple is refused even when every datum is present', () => {
  const peer = solvePeer({ ab: 1, ac: 1, bc: 5, sigmaM: 0.15, datum: { rotation: 'bearing', handedness: 'absolute_anchors' } });
  assert.equal(peer.reason, 'ranges_contradict', 'a datum cannot conjure a triangle into existence');
  assert.equal(peer.bearingDeg, null);
});

// ---------------------------------------------------------------------------------------------------
// R2 — a real triangle thinner than its own noise has no determined shape.
// ---------------------------------------------------------------------------------------------------

test('R2: a triangle thinner than its noise is degenerate, not solved', () => {
  const thin = triangleAdmissible(triangle(3), 2.0);
  assert.equal(thin.admissible, false);
  assert.equal(thin.reason, 'degenerate_geometry');
  assert.ok(thin.altitudeSigmas < RANGING.minAltitudeSigmas);
  // The same geometry with a radio that can actually resolve it is admitted: this is a sigma rule, not a
  // size rule, and the pair of assertions is what proves it.
  const same = triangleAdmissible(triangle(3), 0.15);
  assert.equal(same.reason, 'ok');
  assert.ok(same.altitudeSigmas > RANGING.minAltitudeSigmas);
});

test('R2b: the sliver refusal is the altitude, not the perimeter', () => {
  const sliver = triangleAdmissible({ ab: 20, ac: 20, bc: 0.5 }, 2.0);
  assert.equal(sliver.reason, 'degenerate_geometry');
  assert.ok(sliver.slackMinM > 0, 'a sliver still satisfies the triangle inequality — that is why R1 cannot catch it');
});

// ---------------------------------------------------------------------------------------------------
// R3 — no rotation datum, no bearing. Anywhere in the crowd, at any N.
// ---------------------------------------------------------------------------------------------------

test('R3: without a rotation datum no phone in the crowd gets an arrow, and all of them say why', () => {
  const nodes = ['F', 'P', 'Q'].map((id) => ({ id, kind: 'android_nan' }));
  const edges = [
    { a: 'F', b: 'P', rangeM: 10, source: 'nan_rtt' },
    { a: 'F', b: 'Q', rangeM: 10, source: 'nan_rtt' },
    { a: 'P', b: 'Q', rangeM: 10, source: 'nan_rtt' },
  ];
  const crowd = fuseCrowd({ nodes, edges, finder: 'F', datum: {} });
  assert.equal(crowd.drawableArrows, 0);
  for (const n of crowd.nodes) {
    assert.equal(n.directionKnown, false, `${n.id} must not have an arrow without a datum`);
    assert.equal(n.bearingDeg, null);
    assert.ok(n.reason, 'REQ-D: a refusal with no reason is silent degradation');
  }
  // Distance survives: the crowd still knows how far, it just cannot say which way.
  assert.equal(crowd.nodes.find((n) => n.id === 'P').distanceM, 10);
});

// ---------------------------------------------------------------------------------------------------
// R4 — handedness is a separate datum from rotation, and it is refused separately.
// ---------------------------------------------------------------------------------------------------

test('R4: rotation pinned but handedness free refuses the arrow, and the mirror is what refuses it', () => {
  const solved = solvePeer({ ...triangle(10), sigmaM: 2.0, datum: { rotation: 'bearing' } });
  assert.equal(solved.reason, 'handedness_missing');
  assert.equal(solved.bearingDeg, null);
  // 120 degrees of mirror separation on an equilateral: the two branches are not the same answer.
  assert.ok(solved.mirrorSeparationDeg > 90, `separation ${solved.mirrorSeparationDeg}`);
  assert.equal(solved.mirrorSeparated, true);
});

test('R4b: the measured datum peer keeps its arrow while every other phone refuses', () => {
  // The reflection that hides the others fixes every point on the measured line, so exactly one arrow is
  // legitimate here. A port that refuses the whole crowd when handedness is unknown fails this.
  const nodes = ['F', 'P', 'Q'].map((id) => ({ id, kind: 'android_nan' }));
  const edges = [
    { a: 'F', b: 'P', rangeM: 10, source: 'nan_rtt' },
    { a: 'F', b: 'Q', rangeM: 10, source: 'nan_rtt' },
    { a: 'P', b: 'Q', rangeM: 10, source: 'nan_rtt' },
  ];
  const crowd = fuseCrowd({ nodes, edges, finder: 'F', datum: { rotation: 'bearing', peerId: 'P', bearingDeg: 37, bearingSigmaDeg: 8 } });
  const p = crowd.nodes.find((n) => n.id === 'P');
  const q = crowd.nodes.find((n) => n.id === 'Q');
  assert.equal(p.directionKnown, true);
  assert.equal(p.bearingDeg, 37, 'the measured bearing is passed through untouched');
  assert.equal(q.directionKnown, false);
  assert.equal(q.reason, 'handedness_missing');
  assert.equal(crowd.drawableArrows, 1);
});

test('R4c: the two branches are both returned, and neither is "the" answer', () => {
  const b = branchBearings(triangle(10));
  assert.equal(b.branches.length, 2);
  assert.equal(b.handedness, 'unknown');
  assert.notEqual(b.bearingPlusDeg, b.bearingMinusDeg, 'the branches must differ, or the mirror is imaginary');
  // Reflecting the frame must map one branch onto the other, not onto itself.
  assert.equal((b.bearingPlusDeg + b.bearingMinusDeg) % 360, 0);
});

// ---------------------------------------------------------------------------------------------------
// R5 — a contradiction is detected exactly, and never blamed on a pair.
// ---------------------------------------------------------------------------------------------------

test('R5: one pair contradicting the other two is detected, and no pair is named — at 3 and at 5 phones', () => {
  const three = identifyBadPair({
    nodes: ['F', 'P', 'Q'],
    edges: [
      { a: 'F', b: 'P', rangeM: 10, source: 'nan_rtt' },
      { a: 'F', b: 'Q', rangeM: 10, source: 'nan_rtt' },
      { a: 'P', b: 'Q', rangeM: 25, source: 'nan_rtt' },
    ],
    sigmaM: 2.0,
  });
  assert.equal(three.consistent, false);
  assert.equal(three.resolved, false, 'naming a culprit at three phones is not possible and must not be faked');
  assert.equal(three.culprits.length, 3, 'all three pairs are equally good suspects');
  assert.equal(three.reason, 'pair_contradicts_unresolved');

  // Five phones: the redundancy exists (4 constraints) and it still blames nobody.
  const ids = Array.from({ length: 5 }, (_, i) => `p${i}`);
  const radius = 10 / (2 * Math.sin(Math.PI / 5));
  const pos = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / 5), y: radius * Math.sin((2 * Math.PI * i) / 5) }]));
  const edges = [];
  for (let i = 0; i < 5; i += 1) {
    for (let j = i + 1; j < 5; j += 1) {
      const a = pos.get(ids[i]);
      const b = pos.get(ids[j]);
      edges.push({ a: ids[i], b: ids[j], rangeM: Math.hypot(a.x - b.x, a.y - b.y) + (i === 0 && j === 1 ? 30 : 0), source: 'nan_rtt' });
    }
  }
  const five = identifyBadPair({ nodes: ids, edges, sigmaM: 2.0 });
  assert.equal(five.consistent, false);
  assert.equal(five.resolved, false, 'a named culprit at five phones was measured to be wrong as often as right');
  assert.ok(five.culprits.length > 1, 'more than one pair must remain suspect');
});

test('R5b: no vector anywhere claims a resolved culprit', () => {
  for (const entry of vectors.contradictions) {
    assert.equal(entry.actual.resolved, false, `${entry.id} claims to have named a culprit`);
  }
});

test('R5c: a crowd with a contradiction refuses every arrow but keeps its distances', () => {
  const nodes = ['F', 'P', 'Q'].map((id) => ({ id, kind: 'android_nan' }));
  const edges = [
    { a: 'F', b: 'P', rangeM: 10, source: 'nan_rtt' },
    { a: 'F', b: 'Q', rangeM: 10, source: 'nan_rtt' },
    { a: 'P', b: 'Q', rangeM: 25, source: 'nan_rtt' },
  ];
  const crowd = fuseCrowd({ nodes, edges, finder: 'F', datum: fullDatum });
  assert.equal(crowd.drawableArrows, 0, 'a full datum does not override a contradiction');
  assert.equal(crowd.contradiction.consistent, false);
  for (const n of crowd.nodes) {
    assert.equal(n.directionKnown, false);
    assert.equal(n.distanceM, 10, 'the measured distance is still reported');
    assert.match(n.reason, /pair_contradicts|degenerate/);
  }
});

// ---------------------------------------------------------------------------------------------------
// R6 — no number of ranges buys handedness. This is the fourth answer, as a vector.
// ---------------------------------------------------------------------------------------------------

test('R6: twenty phones and 190 ranges still cannot choose a side', () => {
  const m = mirrorInvariance({ phones: 20, spacingM: 10, sigmaM: 0 });
  assert.equal(m.edges, 190);
  assert.equal(m.handednessResolvedByRanges, false);
  assert.ok(m.mirrorWorstResidualDeltaM <= 1e-5, `the reflected constellation fits equally well: delta ${m.mirrorWorstResidualDeltaM}`);
  // The redundancy is genuinely there — this is not a "too few phones" result.
  assert.equal(m.redundancy, 154);
});

test('R6b: the mirror of a solved crowd fits every edge exactly, at every N', () => {
  for (const phones of [3, 4, 5, 8, 12]) {
    const m = mirrorInvariance({ phones, spacingM: 10, sigmaM: 0 });
    assert.equal(m.handednessResolvedByRanges, false, `N=${phones}`);
    assert.ok(Math.abs(m.mirrorWorstResidualDeltaM) < 1e-6, `N=${phones} delta ${m.mirrorWorstResidualDeltaM}`);
  }
});

test('R6c: a fourth phone is not useless — it adds a redundant constraint and sharpens detection', () => {
  // What the fourth range DOES buy, measured: the same bad pair produces a larger planarity residual.
  const three = tables().sensitivity.filter((r) => r.phones === 3 && r.deltaM === 4)[0];
  const five = tables().sensitivity.filter((r) => r.phones === 5 && r.deltaM === 4)[0];
  assert.ok(five.planarityResidualM > three.planarityResidualM, 'more phones must make the same error louder');
  assert.equal(redundancy({ phones: 3 }).redundancy, 1);
  assert.equal(redundancy({ phones: 4 }).redundancy, 2);
  assert.equal(redundancy({ phones: 5 }).redundancy, 4);
});

// ---------------------------------------------------------------------------------------------------
// R7 — an RSSI bound is not a range, structurally.
// ---------------------------------------------------------------------------------------------------

test('R7: an RSSI edge is rejected by the type system, not by a comment', () => {
  assert.equal(EDGE_SOURCES.includes('rssi'), false, 'rssi must not be an edge source');
  assert.throws(() => normalizeEdge({ a: 'F', b: 'P', rangeM: 3, source: 'rssi' }), /upper bound/);
  assert.throws(() => normalizeEdge({ a: 'F', b: 'P', rangeM: 3, source: 'wifi_rtt' }), /unknown edge source/);
  // And a bound cannot smuggle itself in as a range with a made-up sigma.
  assert.throws(() => normalizeEdge({ a: 'F', b: 'P', rangeM: -1, source: 'nan_rtt' }), /rangeM/);
});

test('R7b: every accepted edge carries a sigma, so no edge can be weightless', () => {
  const e = normalizeEdge({ a: 'F', b: 'P', rangeM: 4, source: 'ble_cs' });
  assert.equal(e.sigmaM, RANGING.bleCsSigmaM);
  assert.equal(normalizeEdge({ a: 'F', b: 'P', rangeM: 4, source: 'uwb' }).sigmaM, RANGING.uwbSigmaM);
});

// ---------------------------------------------------------------------------------------------------
// R8 — the iPhone in the Android crowd: a separate island, not a node with a missing edge.
// ---------------------------------------------------------------------------------------------------

test('R8: no public API ranges an iPhone against an Android phone, and the table says so', () => {
  assert.equal(canRange('iphone_uwb', 'android_nan'), false);
  assert.equal(canRange('iphone_ble', 'android_nan'), false);
  assert.equal(canRange('iphone_ble', 'iphone_ble'), false);
  assert.equal(canRange('iphone_uwb', 'iphone_uwb'), true);
  assert.deepEqual(EDGE_FAMILIES.iphone_ble, []);
});

test('R8b: the iPhone is reported as a separate island with no distance and no arrow', () => {
  const nodes = [
    { id: 'F', kind: 'android_nan' },
    { id: 'P', kind: 'android_nan' },
    { id: 'Q', kind: 'android_nan' },
    { id: 'I', kind: 'iphone_ble' },
  ];
  const edges = [
    // UWB sigmas: a 10 m Android triangle at 2 m ranging is NOT arrow-grade (that is the Q1 headline), so the
    // island question has to be asked on a crowd that can actually draw, or it proves nothing.
    { a: 'F', b: 'P', rangeM: 10, source: 'uwb' },
    { a: 'F', b: 'Q', rangeM: 10, source: 'uwb' },
    { a: 'P', b: 'Q', rangeM: 10, source: 'uwb' },
  ];
  const crowd = fuseCrowd({ nodes, edges, finder: 'F', datum: fullDatum });
  const island = crowd.nodes.find((n) => n.id === 'I');
  assert.equal(island.distanceM, null, 'no range exists, so no distance may be invented');
  assert.equal(island.directionKnown, false);
  assert.ok(['no_edge', 'disconnected_island'].includes(island.reason));
  assert.equal(crowd.connectivity.connected, false);
  assert.equal(crowd.connectivity.components.length, 2);
  // The Android island is unaffected: the iPhone's presence neither helps nor blocks it.
  assert.equal(crowd.drawableArrows, 2);
});

test('R8c: an iPhone finder sees the crowd as an island it is not part of', () => {
  const nodes = [
    { id: 'I', kind: 'iphone_ble' },
    { id: 'P', kind: 'android_nan' },
    { id: 'Q', kind: 'android_nan' },
  ];
  const edges = [{ a: 'P', b: 'Q', rangeM: 10, source: 'nan_rtt' }];
  const crowd = fuseCrowd({ nodes, edges, finder: 'I', datum: fullDatum });
  for (const n of crowd.nodes) {
    assert.equal(n.directionKnown, false);
    assert.equal(n.distanceM, null, 'an iPhone cannot range an Android peer by any means');
  }
});

// ---------------------------------------------------------------------------------------------------
// R9 — staleness inflates sigma, it never freezes it.
// ---------------------------------------------------------------------------------------------------

test('R9: a stale range is a wider source, and past the gate it stops being an arrow', () => {
  assert.equal(staleSigmaM(1.0, 0), 1.0);
  assert.ok(staleSigmaM(1.0, 5) > staleSigmaM(1.0, 0));
  assert.equal(staleSigmaM(2.0, 5), Math.round(Math.sqrt(4 + 49) * 1e6) / 1e6);
  const fresh = solvePeer({ ...triangle(10), sigmaM: 1.0, datum: fullDatum });
  const stale = solvePeer({ ...triangle(10), sigmaM: 1.0, ageSec: 20, datum: fullDatum });
  assert.equal(fresh.directionKnown, true);
  assert.equal(stale.directionKnown, false, 'a 20 s old range is a 28 m source and must not point anywhere');
  assert.equal(stale.reason, 'degenerate_geometry', 'a range that wide cannot establish a shape at all');
});

// ---------------------------------------------------------------------------------------------------
// R11 — the surviving isometry is computed from the datums, and a peer's MOTION does not pin handedness.
// ---------------------------------------------------------------------------------------------------

test('R11: one peer\'s compass-tracked step pins the rotation and leaves the handedness exactly as free', () => {
  // A known displacement is a VECTOR. The reflection across the line through that vector fixes it perfectly, so
  // the mirror survives. This is a correction to an earlier draft of the document and of the module header, and
  // it is the kind of plausible-sounding shortcut a future "optimisation" would reintroduce.
  assert.deepEqual(gaugeAmbiguity({ knownDirectionsDeg: [63.4] }), {
    rotation: 'pinned',
    handedness: 'free',
    reason: 'handedness_missing',
    mirrorAxisDeg: 63.4,
    note: 'exactly one reflection survives: the line that hosts every datum',
  });
  // Two parallel steps are still one line.
  assert.equal(gaugeAmbiguity({ knownDirectionsDeg: [63.4, 63.4] }).handedness, 'free');
  // Two non-parallel steps are not, and then nothing survives.
  assert.equal(gaugeAmbiguity({ knownDirectionsDeg: [63.4, 120] }).handedness, 'pinned');
});

test('R11b: a peer\'s known POSITION is what breaks the mirror, and only off the mirror line', () => {
  assert.equal(gaugeAmbiguity({ knownPoints: [{ x: 10, y: 6 }] }).handedness, 'free', 'one point pins the rotation, not the side');
  assert.equal(gaugeAmbiguity({ knownPoints: [{ x: 10, y: 6 }, { x: 20, y: 12 }] }).handedness, 'free', 'collinear anchors share a line');
  assert.equal(gaugeAmbiguity({ knownPoints: [{ x: 10, y: 6 }, { x: 4, y: 9 }] }).handedness, 'pinned', 'non-collinear anchors kill the reflection');
  assert.equal(gaugeAmbiguity({}).rotation, 'free');
  assert.throws(() => gaugeAmbiguity({ knownPoints: [{ x: 'a', y: 1 }] }), RangeError);
});

test('R11c: the reflected world is a second full explanation of the same measurements', () => {
  // The numeric heart of the correction: build the truth, mirror the whole world through the line along the known
  // displacement, and check that EVERY range and the displacement itself are reproduced — while a bearing moves.
  const truth = { A: [0, 0], B: [10, 6], C: [4, 9] };
  const dB = [1, 2];
  const dist = (p, q) => Math.hypot(p[0] - q[0], p[1] - q[1]);
  const B2 = [truth.B[0] + dB[0], truth.B[1] + dB[1]];
  const ranges = [dist(truth.A, truth.B), dist(truth.A, truth.C), dist(truth.B, truth.C), dist(truth.A, B2), dist(B2, truth.C), dist(truth.B, B2)];
  const th = Math.atan2(dB[1], dB[0]);
  const refl = ([x, y]) => [Math.cos(2 * th) * x + Math.sin(2 * th) * y, Math.sin(2 * th) * x - Math.cos(2 * th) * y];
  const mirrored = { A: refl(truth.A), B: refl(truth.B), C: refl(truth.C) };
  const mirroredB2 = [mirrored.B[0] + dB[0], mirrored.B[1] + dB[1]]; // the displacement is fixed by this reflection
  const mirroredRanges = [dist(mirrored.A, mirrored.B), dist(mirrored.A, mirrored.C), dist(mirrored.B, mirrored.C), dist(mirrored.A, mirroredB2), dist(mirroredB2, mirrored.C), dist(mirrored.B, mirroredB2)];
  for (let i = 0; i < ranges.length; i += 1) {
    assert.ok(Math.abs(mirroredRanges[i] - ranges[i]) < 1e-9, `range ${i} moved: ${ranges[i]} vs ${mirroredRanges[i]}`);
  }
  const bearing = (w) => (Math.atan2(w.C[1], w.C[0]) * 180) / Math.PI;
  assert.ok(Math.abs(bearing(truth) - bearing(mirrored)) > 5, `the two worlds must disagree about the bearing, got ${bearing(truth)} vs ${bearing(mirrored)}`);
});

// ---------------------------------------------------------------------------------------------------
// R10 / REQ-D — the redundancy arithmetic, and the reason on every output.
// ---------------------------------------------------------------------------------------------------

test('R10: redundancy is the range count minus the shape degrees of freedom', () => {
  for (const entry of vectors.redundancy) {
    assert.deepEqual(redundancy({ phones: entry.phones }), entry.actual);
  }
  assert.deepEqual(redundancy({ phones: 3 }), { phones: 3, edges: 3, shapeDof: 2, redundancy: 1 });
  assert.throws(() => redundancy({ phones: 1 }), RangeError);
  assert.throws(() => redundancy({ phones: 2.5 }), RangeError);
});

test('REQ-D: every reason emitted anywhere is a frozen enum member, and every refusal names one', () => {
  const seen = new Set();
  const collect = (o) => {
    if (!o || typeof o !== 'object') return;
    if (typeof o.reason === 'string') seen.add(o.reason);
    for (const v of Object.values(o)) collect(v);
  };
  collect(vectors);
  assert.ok(seen.size > 3, 'the sweep must actually visit reasons');
  for (const r of seen) assert.ok(FUSION_REASONS.includes(r), `${r} is not in FUSION_REASONS`);
  // The positive half: nothing that refused may be missing its reason.
  for (const p of vectors.peers) {
    if (!p.actual.directionKnown) assert.ok(p.actual.reason, `${p.id} refused without a reason`);
  }
});

test('REQ-D2: a datum that is not in the frozen set is a hard failure, not a default', () => {
  assert.throws(() => normalizeDatum({ rotation: 'gps_guess' }), RangeError);
  assert.throws(() => normalizeDatum({ handedness: 'compass' }), RangeError);
  assert.throws(() => normalizeDatum({ source: 'rssi' }), /unknown bearing source/);
  assert.deepEqual(normalizeDatum({ handedness: 'absolute_anchors' }), { rotation: 'bearing', handedness: 'absolute_anchors' });
  assert.ok(BEARING_SOURCES.includes('rtt_walk'));
});

// ---------------------------------------------------------------------------------------------------
// The pinned vectors, replayed. If a port drifts, this is the file that says so.
// ---------------------------------------------------------------------------------------------------

test('every pinned geometry, branch, peer, contradiction and mirror vector reproduces', () => {
  for (const v of vectors.geometry) {
    assert.deepEqual(triangleAdmissible(v.sides, v.sigmaM), v.actual, v.id);
  }
  for (const v of vectors.branches) {
    assert.deepEqual(branchBearings(v.sides, v.bearingDeg), v.actual, v.id);
  }
  for (const v of vectors.peers) {
    const actual = solvePeer({ ...v.sides, sigmaM: v.sigmaM, ageSec: v.ageSec ?? 0, datum: v.datum });
    assert.deepEqual(actual, v.actual, v.id);
  }
  for (const v of vectors.contradictions) {
    assert.deepEqual(identifyBadPair(v), v.actual, v.id);
  }
  for (const v of vectors.mirrors) {
    assert.deepEqual(mirrorInvariance({ phones: v.phones, spacingM: 10, sigmaM: 0 }), v.actual, v.phones);
  }
  for (const v of vectors.sigma) {
    assert.equal(bearingSigmaDeg(triangle(v.sideM), { sigmaM: v.sigmaM }), v.actual);
  }
  for (const v of vectors.stale) {
    assert.equal(staleSigmaM(v.sigmaM, v.ageSec), v.actual);
  }
  for (const v of vectors.ambiguity) {
    assert.deepEqual(gaugeAmbiguity(v), v.actual, v.id);
  }
});

test('the connectivity block reproduces, iPhone island included', () => {
  for (const row of vectors.connectivity.canRange) {
    assert.equal(canRange(row.a, row.b), row.expected, `${row.a}-${row.b}`);
  }
  assert.deepEqual(components({ nodes: ['F', 'P', 'Q', 'I'], edges: vectors.connectivity.iphoneCrowdNoDatum.connectivity.components.length ? [
    { a: 'F', b: 'P' }, { a: 'F', b: 'Q' }, { a: 'P', b: 'Q' },
  ] : [] }), { components: [['F', 'P', 'Q'], ['I']], connected: false });
});

// ---------------------------------------------------------------------------------------------------
// The document's headline claims. These are the numbers a reviewer should be able to break by editing
// `fusion.mjs`, and they are the reason the doc and the code cannot drift apart politely.
// ---------------------------------------------------------------------------------------------------

test('the crowd is scale-invariant: what decides an arrow is sigma relative to the baseline', () => {
  // Same sigma/spacing ratio, same answer — this is why the doc reports a ratio, not a formula in metres.
  const a = bearingSigmaDeg(triangle(3), { sigmaM: 0.3 });
  const b = bearingSigmaDeg(triangle(10), { sigmaM: 1.0 });
  assert.ok(Math.abs(a - b) < 0.01, `expected scale invariance, got ${a} vs ${b}`);
});

test('at NAN-RTT sigma a crowd needs a long baseline to point, and BLE CS changes that', () => {
  const nan10 = bearingSigmaDeg(triangle(10), { sigmaM: RANGING.nanRttSigmaM });
  const nan20 = bearingSigmaDeg(triangle(20), { sigmaM: RANGING.nanRttSigmaM });
  assert.ok(nan10 > RANGING.arrowMaxBearingSigmaDeg, `10 m at 2 m ranging must not be arrow-grade (got ${nan10})`);
  assert.ok(nan20 <= RANGING.arrowMaxBearingSigmaDeg, `20 m at 2 m ranging should be arrow-grade (got ${nan20})`);
  const cs5 = bearingSigmaDeg(triangle(5), { sigmaM: RANGING.bleCsSigmaM });
  assert.ok(cs5 <= RANGING.arrowMaxBearingSigmaDeg, `BLE CS at 5 m must be arrow-grade (got ${cs5})`);
});

test('the planarity diagnostic is reported and is NOT the gate', () => {
  // Documented negative result: on a clean four-phone crowd at NAN-RTT sigma the planarity residual is
  // already near its threshold, so gating on it would refuse quiet crowds. The gate is the exact rule.
  const ids = ['p0', 'p1', 'p2', 'p3'];
  const radius = 10 / (2 * Math.sin(Math.PI / 4));
  const pos = new Map(ids.map((id, i) => [id, { x: radius * Math.cos((2 * Math.PI * i) / 4), y: radius * Math.sin((2 * Math.PI * i) / 4) }]));
  const edges = [];
  for (let i = 0; i < 4; i += 1) {
    for (let j = i + 1; j < 4; j += 1) {
      const a = pos.get(ids[i]);
      const b = pos.get(ids[j]);
      edges.push({ a: ids[i], b: ids[j], rangeM: Math.hypot(a.x - b.x, a.y - b.y), source: 'nan_rtt' });
    }
  }
  const exact = gramConsistency({ nodes: ids, edges, sigmaM: 2.0 });
  assert.equal(exact.residualM, 0, 'an exact crowd is exactly planar');
  assert.equal(exact.consistent, true);
  const verdict = identifyBadPair({ nodes: ids, edges, sigmaM: 2.0 });
  assert.equal(verdict.consistent, true);
  assert.ok(verdict.planarity, 'the diagnostic must be reported, not hidden');
});
