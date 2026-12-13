#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/assist_vectors.json, the shared
 * LOC-ASSIST phase 1 vectors (0fff0301) for iOS and Android. Every expected value comes from assist.mjs.
 *
 *   node core/radar/gen_assist.mjs          # write
 *   node core/radar/gen_assist.mjs --check  # verify, exit 1 on drift
 *
 * Ports replay `cases`: input {now, own|null, anchors[]} -> expected null or {lat, lon, accuracyM, method,
 * anchorIds}. Inputs are rounded to 9 dp, outputs to 7 dp (float_tolerance 1e-6) so libm drift stays out.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { LOC_ASSIST, assistOwnPosition, haversineMeters } from './assist.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'assist_vectors.json');

const R_EARTH = 6371000;
const toRad = (d) => (d * Math.PI) / 180;
function dest(lat, lon, meters, bearingDeg) {
  const br = toRad(bearingDeg);
  const p1 = toRad(lat);
  const dl = meters / R_EARTH;
  const p2 = Math.asin(Math.sin(p1) * Math.cos(dl) + Math.cos(p1) * Math.sin(dl) * Math.cos(br));
  const l2 = toRad(lon) + Math.atan2(Math.sin(br) * Math.sin(dl) * Math.cos(p1), Math.cos(dl) - Math.sin(p1) * Math.sin(p2));
  return { lat: (p2 * 180) / Math.PI, lon: ((((l2 * 180) / Math.PI + 540) % 360) - 180) };
}

const r9 = (v) => (Number.isFinite(v) && !Number.isInteger(v) ? Number(v.toFixed(9)) : v);
const r7 = (v) => (Number.isFinite(v) && !Number.isInteger(v) ? Number(v.toFixed(7)) : v);

// Sala Halo centre: the field case. The true position of "me" is HALO — read from the ONE truth,
// `fixtures/map/venues.json`, never written down here.
//
// It used to be `const HALO = { lat: 44.4752, lon: 26.069 };` under a comment claiming that *was*
// venues.json's value. That comment went false the moment the venue moved to the real HALO Events Center
// (44.476798, 26.062843, P0 field bug), which is worse than a stale constant: a stale claim. Reading the
// fixture means the vectors follow the venue, and `--check` below says so in words when they do not.
const VENUES_PATH = path.join(ROOT, 'fixtures', 'map', 'venues.json');

function haloCentreFromFixtures() {
  const where = path.relative(ROOT, VENUES_PATH);
  let doc;
  try {
    doc = JSON.parse(fs.readFileSync(VENUES_PATH, 'utf8'));
  } catch (e) {
    throw new Error(`${where}: cannot be read (${e.message}); this generator has no truth point without it`);
  }
  const halo = (Array.isArray(doc.venues) ? doc.venues : []).find((v) => v && v.id === 'halo');
  if (!halo) throw new Error(`${where}: no venue with id "halo" — the assist vectors are pinned to it`);
  const [lon, lat] = Array.isArray(halo.center) ? halo.center : [];
  if (!Number.isFinite(lat) || !Number.isFinite(lon) || Math.abs(lat) > 90 || Math.abs(lon) > 180) {
    throw new Error(`${where}: halo.center is not a [lon, lat] pair (got ${JSON.stringify(halo.center)})`);
  }
  return { lat, lon };
}

const HALO = haloCentreFromFixtures();
const NOW = 1000;
let n = 0;
/** Friend `meters` from me on `bearingDeg`; by default its RSSI distance is the true distance. */
function friend(meters, bearingDeg, o = {}) {
  n += 1;
  const p = dest(HALO.lat, HALO.lon, meters, bearingDeg);
  return {
    id: o.id ?? `f${n}`,
    lat: r9(p.lat),
    lon: r9(p.lon),
    accuracyM: o.accuracyM ?? 5,
    rxAt: o.rxAt ?? NOW - 2,
    rssiDbm: o.rssiDbm ?? -60,
    rssiAgeSec: o.rssiAgeSec ?? 1,
    rssiDistanceM: o.rssiDistanceM ?? meters,
  };
}
const ownAt = (o = {}) => ({ lat: HALO.lat, lon: HALO.lon, accuracyM: 8, age: 1, ...o });

const raw = [
  // The task's examples.
  ['no_fix_one_friend_minus55', { own: null, anchors: [friend(2, 45, { id: 'ana', rssiDbm: -55, accuracyM: 8 })] }],
  ['no_fix_three_friends_exact', { own: null, anchors: [friend(6, 0), friend(6, 120), friend(6, 240)] }],
  ['no_fix_three_friends_noisy', { own: null, anchors: [
    friend(5, 10, { rssiDistanceM: 6.5 }), friend(8, 135, { rssiDistanceM: 7 }), friend(4, 260, { rssiDistanceM: 3.2 }),
  ] }],
  ['no_fix_two_friends', { own: null, anchors: [friend(3, 90, { rssiDbm: -52 }), friend(9, 270, { rssiDbm: -66 })] }],
  ['gps_good_no_assist', { own: ownAt(), anchors: [friend(2, 45)] }],
  // Own fix not usable -> assist.
  ['own_stale_11s_assist', { own: ownAt({ age: 11 }), anchors: [friend(3, 200)] }],
  ['own_age_10s_no_assist', { own: ownAt({ age: 10 }), anchors: [friend(3, 200)] }],
  ['own_poor_60m_assist', { own: ownAt({ accuracyM: 60 }), anchors: [friend(3, 200)] }],
  ['own_acc_50m_no_assist', { own: ownAt({ accuracyM: 50 }), anchors: [friend(3, 200)] }],
  ['own_indoor_wrong_assist', { own: ownAt({ accuracyM: 40, indoorWrong: true }), anchors: [friend(3, 200)] }],
  // Anchors that must be ignored.
  ['anchor_fix_stale_61s_ignored', { own: null, anchors: [friend(3, 0, { rxAt: NOW - 61 })] }],
  ['anchor_fix_60s_used', { own: null, anchors: [friend(3, 0, { rxAt: NOW - 60 })] }],
  ['anchor_rssi_weak_ignored', { own: null, anchors: [friend(3, 0, { rssiDbm: -81 })] }],
  ['anchor_rssi_minus80_used', { own: null, anchors: [friend(3, 0, { rssiDbm: -80 })] }],
  ['anchor_rssi_stale_ignored', { own: null, anchors: [friend(3, 0, { rssiAgeSec: 11 })] }],
  ['anchor_poor_accuracy_ignored', { own: null, anchors: [friend(3, 0, { accuracyM: 31 })] }],
  ['mixed_one_good_two_bad', { own: null, anchors: [
    friend(4, 30, { id: 'good' }), friend(5, 150, { rssiDbm: -90 }), friend(6, 300, { rxAt: NOW - 120 }),
  ] }],
  ['no_anchors', { own: null, anchors: [] }],
  ['ten_anchors_capped_at_8', { own: null, anchors: Array.from({ length: 10 }, (_, i) => friend(3 + i, i * 36, { rssiDbm: -50 - i })) }],
  ['collinear_on_one_line', { own: null, anchors: [friend(4, 90), friend(8, 90), friend(12, 90)] }],
];

const cases = raw.map(([id, input]) => {
  const full = { now: NOW, ...input };
  const out = assistOwnPosition(full);
  const expected = out && {
    lat: r7(out.lat),
    lon: r7(out.lon),
    accuracyM: r7(out.accuracyM),
    method: out.method,
    anchorIds: out.anchorIds,
    errorToTruthM: r7(haversineMeters(HALO.lat, HALO.lon, out.lat, out.lon)),
  };
  return { id, input: full, expected };
});

const doc = {
  spec: 'docs/spec/LOC-ASSIST.md phase 1 (task 0fff0301): own position from friends, local only',
  generator: 'node core/radar/gen_assist.mjs',
  float_tolerance: 1e-6,
  constants: LOC_ASSIST,
  truth: HALO,
  cases,
};

const text = JSON.stringify(doc, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    // The commonest cause is the venue moving under these vectors: say which point moved and how to fix it,
    // instead of only "drift". A regeneration is one command, but only if you know what asked for it.
    let was = null;
    try {
      was = JSON.parse(cur).truth ?? null;
    } catch {
      was = null;
    }
    if (was && (was.lat !== HALO.lat || was.lon !== HALO.lon)) {
      console.error(
        `assist_vectors.json truth is the fixture's halo centre (${HALO.lat}, ${HALO.lon}), ` +
          `committed vectors say (${was.lat}, ${was.lon}): fixtures/map/venues.json moved.`,
      );
    }
    console.error('assist_vectors.json drift: run node core/radar/gen_assist.mjs');
    process.exit(1);
  }
  console.log('assist_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
