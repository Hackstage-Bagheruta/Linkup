#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/radar3_vectors.json,
 * the shared RADAR-3 vectors for iOS and Android (docs/spec/RADAR-3.md).
 *
 *   node core/radar/gen_radar3.mjs          # write
 *   node core/radar/gen_radar3.mjs --check  # verify, exit 1 on drift
 *
 * Crypto keys are the SPEC v1.3 test keys from fixtures/ble-v1.3.json (read, never modified).
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  RADAR3,
  quantizeE7,
  accuracyDm,
  encodePlaintext,
  decodePlaintext,
  x25519Shared,
  deriveLocKey,
  locHeader,
  sealLoc,
  openLoc,
  senderDecision,
  stopTargets,
  applyReceived,
  cachedFix,
  radarPlot,
  gpsPrecision,
  RADAR6,
  smoothFixes,
  pickRangeM,
  plotR6,
  RADAR_PLOT_LOG,
  meterBucket,
  rssiBucket,
  radarPlotLogDetail,
  radarPlotLogTrigger,
  bearingBucket,
  rangeBucket,
  plottedRadiusBucket,
  turnRssiBucket,
  turnCaptureLogDetail,
  rssiUpperBoundM,
  rssiContradictsGps,
  newRssiContradictionState,
  rssiContradictionStep,
} from './radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'radar3_vectors.json');
const OUT6_PATH = path.join(__dirname, 'traces', 'radar6_vectors.json');
const v13 = JSON.parse(fs.readFileSync(path.join(ROOT, 'fixtures', 'ble-v1.3.json'), 'utf8'));
const K = v13.test_keys;

const A = 'a1a1a1a1a1a1a1a1';
const B = 'b2b2b2b2b2b2b2b2';
const T0 = 1797064800; // 2026-12-12T08:40:00Z, same as SPEC §9

// Nibiru main stage and a point ~60 m NE of it (fixtures/map/nibiru.geojson area).
const STAGE = { lat: 43.96585, lon: 28.64305 };
const NE60 = { lat: 43.96623, lon: 28.64358 };

// ---------------------------------------------------------------------------------------------

const quantize = [
  { deg: 43.96585, accM: 4.25 },
  { deg: 28.64305, accM: 0.04 },
  { deg: -33.85678449, accM: 12.35 },
  { deg: 43.000005, accM: 6553.6 }, // half step rounds away from zero, accuracy clamps
  { deg: -43.000005, accM: 0 },
  { deg: 0.000004, accM: -1 },
].map((c) => ({ input: c, expected: { e7: quantizeE7(c.deg), accuracy_dm: accuracyDm(c.accM) } }));

function ptCase(id, fields) {
  return { id, fields, plaintext_hex: encodePlaintext(fields).toString('hex') };
}

const P_COORDS = { latE7: quantizeE7(STAGE.lat), lonE7: quantizeE7(STAGE.lon), accuracyDm: 42, seq: 7, flags: 0 };
const plaintext = [
  ptCase('coords_answer', P_COORDS),
  ptCase('coords_with_req', { ...P_COORDS, seq: 8, flags: RADAR3.flagReq }),
  ptCase('req_nofix', { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 9, flags: RADAR3.flagReq | RADAR3.flagNoFix }),
  ptCase('stop', { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 10, flags: RADAR3.flagStop }),
  ptCase('negative_coords', { latE7: -338567800, lonE7: -1512152900, accuracyDm: 65535, seq: 0xffffffff, flags: 0 }),
];

function badPt(id, hex) {
  const r = decodePlaintext(Buffer.from(hex, 'hex'));
  if (r.ok) throw new Error(`${id} should be rejected`);
  return { id, plaintext_hex: hex, expected_error: r.error };
}
const base = Buffer.from(plaintext[0].plaintext_hex, 'hex');
const mut = (f) => {
  const b = Buffer.from(base);
  f(b);
  return b.toString('hex');
};
const plaintext_errors = [
  badPt('unknown_flag_bit3', mut((b) => b.writeUInt8(0x08, 14))),
  badPt('stop_with_req', '00000000000000000000000000010300'),
  badPt('nofix_with_coords', mut((b) => b.writeUInt8(RADAR3.flagNoFix, 14))),
  badPt('stop_with_coords', mut((b) => b.writeUInt8(RADAR3.flagStop, 14))),
  badPt('coords_accuracy_zero', mut((b) => b.writeUInt16BE(0, 8))),
  badPt('seq_zero', mut((b) => b.writeUInt32BE(0, 10))),
  badPt('lat_out_of_range', mut((b) => b.writeInt32BE(900000100, 0))),
  badPt('lon_out_of_range', mut((b) => b.writeInt32BE(-1800000100, 4))),
];
// reserved byte 15 is ignored on receive
{
  const r = decodePlaintext(Buffer.from(mut((b) => b.writeUInt8(0xff, 15)), 'hex'));
  if (!r.ok) throw new Error('reserved byte must be ignored');
}

// ---------------------------------------------------------------------------------------------

function aeadCase(id, src, dst, msgIdHex, createdAt, fields, nonceHex) {
  const [mine, peer] = src === A ? [K.x25519_a.private_hex, K.x25519_b.public_hex] : [K.x25519_b.private_hex, K.x25519_a.public_hex];
  const shared = x25519Shared(mine, peer);
  const { key, fp } = deriveLocKey(shared, src, dst);
  const header = locHeader({ msgIdHex, createdAt, srcIdHex: src, dstIdHex: dst });
  const pt = encodePlaintext(fields);
  const s = sealLoc({ key, header, plaintext: pt, nonce: Buffer.from(nonceHex, 'hex') });
  const back = openLoc({ key, frame: s.frame });
  if (!back.ok || !back.plaintext.equals(pt)) throw new Error(`${id} round trip`);
  return {
    id,
    src_id: src,
    dst_id: dst,
    derived_key_hex: key.toString('hex'),
    key_fingerprint_hex: fp.toString('hex'),
    nonce_hex: nonceHex,
    plaintext_hex: pt.toString('hex'),
    frame_hex: s.frame.toString('hex'),
    fields: { msg_id: msgIdHex, created_at: createdAt, ttl_sec: RADAR3.ttlSec, ...fields },
  };
}

const aead = [
  aeadCase('a_radar_open_coords_req', A, B, '5201020304050607', T0, { ...P_COORDS, seq: 2, flags: RADAR3.flagReq }, '101112131415161718191a1b'),
  aeadCase('b_answers_coords', B, A, '5301020304050607', T0 + 1, { latE7: quantizeE7(NE60.lat), lonE7: quantizeE7(NE60.lon), accuracyDm: 61, seq: 2, flags: 0 }, '202122232425262728292a2b'),
  aeadCase('a_radar_open_nofix', A, B, '5401020304050607', T0 + 5, { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 3, flags: RADAR3.flagReq | RADAR3.flagNoFix }, '303132333435363738393a3b'),
  aeadCase('b_toggle_off_stop', B, A, '5501020304050607', T0 + 9, { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 3, flags: RADAR3.flagStop }, '404142434445464748494a4b'),
];

// A LOC that is AEAD-valid but carries unknown flag bit 3: decrypts, then MUST be dropped (plaintext check),
// and the receiver MUST NOT advance last_rx_seq.
const aead_drop = [
  (() => {
    const c = aeadCase('unknown_flag_after_decrypt', A, B, '5601020304050607', T0 + 10, { ...P_COORDS, seq: 4, flags: RADAR3.flagReq }, '505152535455565758595a5b');
    // re-seal with flag byte 0x08 (bypassing the encoder)
    const shared = x25519Shared(K.x25519_a.private_hex, K.x25519_b.public_hex);
    const { key } = deriveLocKey(shared, A, B);
    const pt = Buffer.from(c.plaintext_hex, 'hex');
    pt.writeUInt8(0x08, 14);
    const header = locHeader({ msgIdHex: '5601020304050607', createdAt: T0 + 10, srcIdHex: A, dstIdHex: B });
    const s = sealLoc({ key, header, plaintext: pt, nonce: Buffer.from(c.nonce_hex, 'hex') });
    const err = decodePlaintext(pt);
    if (err.ok) throw new Error('must fail');
    return { id: c.id, src_id: A, dst_id: B, frame_hex: s.frame.toString('hex'), expected_error: err.error, advance_seq: false };
  })(),
];

// ---------------------------------------------------------------------------------------------

const S = {
  now: 1000,
  sharingEnabled: true,
  radarOpen: true,
  appForeground: true,
  backgroundLocation: false,
  friendHasKey: true,
  friendSeenAgo: 2,
  lastTxAt: null,
  reqUntil: null,
  ownFix: { age: 2, accuracyM: 5 },
};
const sender = [
  ['radar_open_sharing_fix', {}],
  ['no_key_legacy_friend', { friendHasKey: false }],
  ['never_seen', { friendSeenAgo: null }],
  ['proximity_seen_60s_ago_still_on', { radarOpen: false, friendSeenAgo: 60 }],
  ['proximity_stops_61s_after_last_sighting', { radarOpen: false, friendSeenAgo: 61 }],
  ['proximity_radar_closed_first_send', { radarOpen: false }],
  ['proximity_rate_29s', { radarOpen: false, lastTxAt: 971 }],
  ['proximity_rate_30s', { radarOpen: false, lastTxAt: 970 }],
  ['radar_open_rate_4s', { lastTxAt: 996 }],
  ['radar_open_rate_5s', { lastTxAt: 995 }],
  ['answer_req_radar_closed_fast', { radarOpen: false, reqUntil: 1010, lastTxAt: 995 }],
  ['req_window_expired_back_to_30s', { radarOpen: false, reqUntil: 1000, lastTxAt: 995 }],
  ['radar_open_sharing_off_sends_req_only', { sharingEnabled: false }],
  ['radar_closed_sharing_off_nothing', { radarOpen: false, sharingEnabled: false }],
  ['radar_open_stale_fix_sends_req_only', { ownFix: { age: 11, accuracyM: 5 } }],
  ['radar_closed_no_fix', { radarOpen: false, ownFix: null }],
  ['ios_background_without_always', { radarOpen: false, appForeground: false }],
  ['clock_went_back_29s_is_rate', { radarOpen: false, lastTxAt: 1029 }],
  ['clock_went_back_30s_sends', { radarOpen: false, lastTxAt: 1030 }],
  ['ios_background_with_always', { radarOpen: false, appForeground: false, backgroundLocation: true }],
].map(([id, o]) => {
  const input = { ...S, ...o };
  return { id, input, expected: senderDecision(input) };
});

// RADAR-6 §Find (no wire change): lastReqAt age 0/2/3/4/6 s → 2 s floor only while <= 3 s.
const find_cadence = [
  { id: 'find_req_age_0_radar_open', reqAge: 0, radarOpen: true },
  { id: 'find_req_age_2_radar_open', reqAge: 2, radarOpen: true },
  { id: 'find_req_age_3_radar_open', reqAge: 3, radarOpen: true },
  { id: 'find_req_age_4_radar_open', reqAge: 4, radarOpen: true },
  { id: 'find_req_age_6_radar_open', reqAge: 6, radarOpen: true },
  { id: 'find_req_age_2_radar_closed', reqAge: 2, radarOpen: false },
  { id: 'find_req_age_2_radar_closed_rate_1s', reqAge: 2, radarOpen: false, lastTxAt: 999 }, // rate under 2 s floor
  { id: 'find_req_age_2_radar_closed_send_2s', reqAge: 2, radarOpen: false, lastTxAt: 998 }, // sends at exactly 2 s
].map((o) => {
  const raw = { ...S, radarOpen: o.radarOpen, lastReqAt: 1000 - o.reqAge };
  if ('lastTxAt' in o) raw.lastTxAt = o.lastTxAt;
  const input = roundInputs(raw);
  return { id: o.id, input, expected: senderDecision(input) };
});

const stop = [
  {
    id: 'toggle_off',
    input: {
      now: 2000,
      friends: [
        { id: B, hasKey: true, seenAgo: 3, lastCoordsTxAt: 1990 },
        { id: 'c3c3c3c3c3c3c3c3', hasKey: true, seenAgo: 3, lastCoordsTxAt: 1954 },
        { id: 'd4d4d4d4d4d4d4d4', hasKey: true, seenAgo: 61, lastCoordsTxAt: 1999 },
        { id: 'e5e5e5e5e5e5e5e5', hasKey: true, seenAgo: 3, lastCoordsTxAt: null },
        { id: 'f6f6f6f6f6f6f6f6', hasKey: true, seenAgo: 60, lastCoordsTxAt: 1955 },
      ],
    },
  },
].map((c) => ({ ...c, expected: stopTargets(c.input) }));

// Receiver timeline for one friend: events at local time, then cache / req state checks.
function receiverTimeline(id, steps) {
  let entry = null;
  const out = [];
  for (const s of steps) {
    if (s.rx) entry = applyReceived(entry, s.rx, s.now);
    const fix = cachedFix(entry, s.now);
    out.push({
      ...s,
      expected: {
        has_fix: fix != null,
        fix: fix ? { lat: fix.lat, lon: fix.lon, accuracy_m: fix.accuracyM, rx_at: fix.rxAt } : null,
        answer_req: entry?.reqUntil != null && s.now < entry.reqUntil,
      },
    });
  }
  return { id, steps: out };
}
const pc = (o) => ({ latE7: quantizeE7(NE60.lat), lonE7: quantizeE7(NE60.lon), accuracyDm: 61, seq: 1, flags: 0, ...o });
const receiver = [
  receiverTimeline('ttl_45s_local_clock_req_30s', [
    { now: 100, rx: pc({ seq: 1, flags: RADAR3.flagReq }) },
    { now: 129 },
    { now: 130 },
    { now: 145 },
    { now: 146 },
  ]),
  receiverTimeline('nofix_keeps_previous_fix_sets_req', [
    { now: 100, rx: pc({ seq: 1 }) },
    { now: 110, rx: { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 2, flags: RADAR3.flagReq | RADAR3.flagNoFix } },
    { now: 139 },
    { now: 140 },
    { now: 145 },
    { now: 146 },
  ]),
  receiverTimeline('stop_erases_now', [
    { now: 100, rx: pc({ seq: 1, flags: RADAR3.flagReq }) },
    { now: 101, rx: { latE7: 0, lonE7: 0, accuracyDm: 0, seq: 2, flags: RADAR3.flagStop } },
    { now: 102, rx: pc({ seq: 3 }) },
  ]),
];

// ---------------------------------------------------------------------------------------------

const own = (o = {}) => ({ lat: STAGE.lat, lon: STAGE.lon, accuracyM: 5, age: 1, ...o });
const peerEntry = (o = {}) => ({ fix: { lat: quantizeE7(NE60.lat) / 1e7, lon: quantizeE7(NE60.lon) / 1e7, accuracyM: 6.1, rxAt: 100, ...o }, reqUntil: null });
const plot = [
  ['gps_reliable_heading_up', { now: 105, headingDeg: 90, ownFix: own(), entry: peerEntry(), rssiDistanceM: 12 }],
  ['gps_approx_own_accuracy', { now: 105, headingDeg: 0, ownFix: own({ accuracyM: 31 }), entry: peerEntry(), rssiDistanceM: 12 }],
  ['gps_approx_peer_accuracy', { now: 105, headingDeg: 0, ownFix: own(), entry: peerEntry({ accuracyM: 40 }), rssiDistanceM: 12 }],
  ['gps_ring_combined_ge_distance', { now: 105, headingDeg: 0, ownFix: own({ accuracyM: 54 }), entry: peerEntry(), rssiDistanceM: 12 }],
  ['gps_ring_peer_accuracy_huge', { now: 105, headingDeg: 0, ownFix: own(), entry: peerEntry({ accuracyM: 60 }), rssiDistanceM: 12 }],
  ['gps_ble_range_typical_precise', { now: 105, headingDeg: 30, ownFix: own({ accuracyM: 12 }), entry: peerEntry({ accuracyM: 15 }), rssiDistanceM: 12 }],
  ['peer_fix_expired_rssi_ring', { now: 146, headingDeg: 0, ownFix: own(), entry: peerEntry(), rssiDistanceM: 12 }],
  ['own_fix_stale_rssi_ring', { now: 105, headingDeg: 0, ownFix: own({ age: 11 }), entry: peerEntry(), rssiDistanceM: 12 }],
  ['uwb_wins_over_gps', { now: 105, headingDeg: 350, uwb: { bearingDeg: 10, distanceM: 3.5 }, ownFix: own(), entry: peerEntry(), rssiDistanceM: 12 }],
  ['no_gps_no_uwb', { now: 105, headingDeg: 0, ownFix: null, entry: null, rssiDistanceM: 7.25 }],
  ['ble_gps_wins_over_net', { now: 105, headingDeg: 0, ownFix: own(), entry: peerEntry(), netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 104 }, rssiDistanceM: 12 }],
  ['net_fix_when_no_ble_fix', { now: 105, headingDeg: 0, ownFix: own(), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 80 }, rssiDistanceM: null }],
  ['net_fix_age_60_shown', { now: 140, headingDeg: 0, ownFix: own(), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 80 }, rssiDistanceM: null }],
  ['net_fix_age_61_dropped', { now: 141, headingDeg: 0, ownFix: own(), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 80 }, rssiDistanceM: null }],
  ['net_fix_approx', { now: 105, headingDeg: 0, ownFix: own({ accuracyM: 120 }), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 100 }, rssiDistanceM: null }],
  ['net_fix_unreliable_ring', { now: 105, headingDeg: 0, ownFix: own({ accuracyM: 200 }), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 100 }, rssiDistanceM: null }],
  ['net_fix_future_skew_local_rx_61s', { now: 162, headingDeg: 0, ownFix: own(), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 340, rxAt: 101 }, rssiDistanceM: null }],
  ['net_fix_future_skew_local_rx_60s', { now: 161, headingDeg: 0, ownFix: own(), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 340, rxAt: 101 }, rssiDistanceM: null }],
  ['net_fix_needs_own_fix', { now: 105, headingDeg: 0, ownFix: own({ age: 12 }), entry: null, netFix: { lat: 43.9670, lon: 28.6450, accuracyM: 8, createdAt: 100 }, rssiDistanceM: null }],
].map(([id, input]) => ({ id, input, expected: radarPlot(input) }));

// r5 (#4682) precision rule boundaries: combined = self + peer accuracy.
const gps_precision = [
  [10, 10, 20],
  [10, 10, 20.000001],
  [10, 10, 40],
  [10, 10, 40.000001],
  [5, 15, 25],
  [3, 3, 100],
  [0, 5, 100],
  [5, -1, 100],
  [5, 5, 0],
].map(([selfAcc, peerAcc, dist]) => ({ input: { selfAcc, peerAcc, dist }, expected: gpsPrecision(selfAcc, peerAcc, dist) }));

// ---------------------------------------------------------------------------------------------
// RADAR-6 r6 vectors (the P0 "friend is always a point" rule).

const R_EARTH = 6371000;
const toRad = (d) => (d * Math.PI) / 180;

/** Point at `meters` from (lat, lon) on `bearingDeg` (great-circle destination). */
function dest(lat, lon, meters, bearingDeg) {
  const br = toRad(bearingDeg);
  const p1 = toRad(lat);
  const dl = meters / R_EARTH;
  const p2 = Math.asin(Math.sin(p1) * Math.cos(dl) + Math.cos(p1) * Math.sin(dl) * Math.cos(br));
  const l2 = toRad(lon) + Math.atan2(Math.sin(br) * Math.sin(dl) * Math.cos(p1), Math.cos(dl) - Math.sin(p1) * Math.sin(p2));
  return { lat: (p2 * 180) / Math.PI, lon: ((((l2 * 180) / Math.PI + 540) % 360) - 180) };
}

const ownR6 = (o = {}) => ({ lat: STAGE.lat, lon: STAGE.lon, accuracyM: 5, age: 1, ...o });
/** Halo for own accuracy 10 + peer accuracy 10: u = sqrt(10^2 + 10^2). */
const U = Math.sqrt(200);
const peerR6 = (meters, bearingDeg, accuracyM, o = {}) => ({
  ...dest(STAGE.lat, STAGE.lon, meters, bearingDeg),
  accuracyM,
  rxAt: 104,
  ...o,
});

// LOC-FAR: Sala Halo (fixtures/map/venues.json `halo` centre), a venue outside the Nibiru bbox.
const HALO = { lat: 44.4752, lon: 26.069 };
const haloOwn = (o = {}) => ({ lat: HALO.lat, lon: HALO.lon, accuracyM: 5, age: 1, ...o });
const haloPeer = (meters, bearingDeg, accuracyM, o = {}) => ({
  ...dest(HALO.lat, HALO.lon, meters, bearingDeg),
  accuracyM,
  rxAt: 104,
  ...o,
});

const smooth = [
  ['single_fix', { now: 105, fixes: [{ ...peerR6(60, 45, 6.1) , at: 100 }] }],
  ['weighted_two', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 10, 0), accuracyM: 10, at: 100 }, { ...dest(STAGE.lat, STAGE.lon, 40, 0), accuracyM: 5, at: 102 }] }],
  ['reset_moving', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 5, 0), accuracyM: 10, at: 100 }, { ...dest(STAGE.lat, STAGE.lon, 205, 0), accuracyM: 10, at: 103 }] }],
  ['keep_small_move', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 100, 0), accuracyM: 10, at: 100 }, { ...dest(STAGE.lat, STAGE.lon, 115, 0), accuracyM: 10, at: 103 }] }],
  ['drop_out_of_window', { now: 120, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 50, 0), accuracyM: 5, at: 100 }, { ...dest(STAGE.lat, STAGE.lon, 60, 0), accuracyM: 10, at: 118 }] }],
  ['unsorted_history', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 30, 0), accuracyM: 20, at: 103 }, { ...dest(STAGE.lat, STAGE.lon, 10, 0), accuracyM: 5, at: 101 }] }],
  ['invalid_accuracy', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 10, 0), accuracyM: 0, at: 103 }] }],
  ['empty', { now: 105, fixes: [] }],
  ['newest_30s_old_within_ttl', { now: 130, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 20, 0), accuracyM: 8, at: 100 }] }],
  ['newest_46s_old_outside_ttl', { now: 146, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 20, 0), accuracyM: 8, at: 100 }] }],
  ['correlated_floor_five_10m', {
    now: 105,
    fixes: [100, 101, 102, 103, 104].map((at) => ({ ...dest(STAGE.lat, STAGE.lon, 10, 0), accuracyM: 10, at })),
  }],
  // Steady motion 0 -> 25 -> 50 m, each step < 3 * acc: the reset compares against the PREVIOUS
  // ACCEPTED fix, so a moving friend is not reset by the lagging weighted mean.
  ['steady_motion_no_reset', {
    now: 104,
    fixes: [0, 25, 50].map((m, i) => ({ ...dest(STAGE.lat, STAGE.lon, m, 0), accuracyM: 10, at: 100 + i })),
  }],
  // Fixes discarded by a reset must not count towards `samples`.
  ['reset_drops_discarded_samples', {
    now: 104,
    fixes: [0, 5, 100, 102].map((m, i) => ({ ...dest(STAGE.lat, STAGE.lon, m, 0), accuracyM: 10, at: 100 + i })),
  }],
  // Negative / future `at` outside the ±window floor is dropped, not averaged in.
  ['negative_at_dropped', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 20, 0), accuracyM: 10, at: -5 }] }],
  ['future_at_dropped', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 20, 0), accuracyM: 10, at: 200 }] }],
  ['future_at_minor_skew_kept', { now: 105, fixes: [{ ...dest(STAGE.lat, STAGE.lon, 20, 0), accuracyM: 10, at: 106 }] }],
].map(([id, raw]) => {
  const input = roundInputs(raw);
  return { id, input, expected: smoothFixes(input.fixes, input.now) };
});

const range = [0, 5, 24.9, 25, 25.1, 40, 50, 50.1, 99, 100, 100.1, 240, 250, 250.1, 999, Number.NaN]
  .map((d) => ({ input: d, expected: pickRangeM(d) }));

const r6Cases = [
  ['exact_60m', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1), rangeM: 100 }],
  ['exact_200m', { now: 105, own: ownR6({ accuracyM: 8 }), peer: peerR6(200, 135, 8), rangeM: 250 }],
  ['approx_30m', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(30, 90, 20), rangeM: 50 }],
  ['close_10m', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(10, 0, 10), rangeM: 25 }],
  ['close_halo_dominant', { now: 105, own: ownR6({ accuracyM: 30 }), peer: peerR6(20, 180, 40), rangeM: 25 }],
  // 0.01 m inside the boundary: exactly 2u is under the ~5e-5 m dest()/haversine round-trip noise.
  ['approx_boundary_2u', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(2 * Math.sqrt(200) - 0.01, 0, 10), rangeM: 100 }],
  ['exact_just_over_2u', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(2 * Math.sqrt(200) + 0.01, 0, 10), rangeM: 100 }],
  ['no_peer_list', { now: 105, own: ownR6(), peer: null, rssiDistanceM: 12, rangeM: 25 }],
  ['no_peer_no_rssi_list', { now: 105, own: ownR6(), peer: null, rangeM: 25 }],
  ['own_stale_list', { now: 105, own: ownR6({ age: 11 }), peer: peerR6(60, 45, 6.1), rssiDistanceM: 12, rangeM: 100 }],
  ['own_null_list', { now: 105, own: null, peer: peerR6(60, 45, 6.1), rssiDistanceM: null, rangeM: 100 }],
  ['edge_clamp_25', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1), rangeM: 25 }],
  ['edge_clamp_50', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1), rangeM: 50 }],
  ['range_100_no_clamp', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1), rangeM: 100 }],
  ['edge_clamp_250', { now: 105, own: ownR6(), peer: peerR6(300, 45, 10), rangeM: 250 }],
  ['no_range_no_clamp', { now: 105, own: ownR6(), peer: peerR6(200, 45, 8), rangeM: null }],
  ['smoothing_tightens_halo', {
    now: 105,
    own: ownR6({ accuracyM: 10 }),
    ownHistory: [
      { ...STAGE, accuracyM: 10, at: 102 },
      { ...STAGE, accuracyM: 10, at: 103 },
    ],
    peer: peerR6(30, 90, 10),
    peerHistory: [
      { ...dest(STAGE.lat, STAGE.lon, 30, 90), accuracyM: 10, at: 102 },
      { ...dest(STAGE.lat, STAGE.lon, 30, 90), accuracyM: 10, at: 103 },
    ],
    rangeM: 50,
  }],
  ['smoothing_reset_moving', {
    now: 105,
    own: ownR6(),
    peer: peerR6(200, 0, 10),
    peerHistory: [
      { ...dest(STAGE.lat, STAGE.lon, 5, 0), accuracyM: 10, at: 101 },
      { ...dest(STAGE.lat, STAGE.lon, 6, 0), accuracyM: 10, at: 103 },
    ],
    rangeM: 250,
  }],
  ['history_out_of_window', {
    now: 120,
    own: ownR6({ age: 1 }),
    ownHistory: [{ ...dest(STAGE.lat, STAGE.lon, 50, 0), accuracyM: 5, at: 100 }],
    peer: peerR6(60, 45, 6.1),
    rangeM: 100,
  }],
  ['bearing_north', { now: 105, own: ownR6(), peer: peerR6(50, 0, 5), rangeM: 100 }],
  ['bearing_east', { now: 105, own: ownR6(), peer: peerR6(50, 90, 5), rangeM: 100 }],
  ['bearing_south', { now: 105, own: ownR6(), peer: peerR6(50, 180, 5), rangeM: 100 }],
  ['bearing_west', { now: 105, own: ownR6(), peer: peerR6(50, 270, 5), rangeM: 100 }],
  ['net_style_peer', { now: 105, own: ownR6(), peer: peerR6(180, 30, 8, { rxAt: 104 }), rangeM: 250 }],
  ['exact_small_halo', { now: 105, own: ownR6({ accuracyM: 5 }), peer: peerR6(200, 10, 5), rangeM: 250 }],
  ['approx_12m', { now: 105, own: ownR6({ accuracyM: 5 }), peer: peerR6(12, 315, 5), rangeM: 25 }],
  ['clamped_with_smoothing', {
    now: 105,
    own: ownR6({ accuracyM: 6 }),
    peer: peerR6(90, 200, 12),
    peerHistory: [{ ...dest(STAGE.lat, STAGE.lon, 88, 200), accuracyM: 12, at: 102 }],
    rangeM: 50,
  }],
  ['far_with_range_25', { now: 105, own: ownR6(), peer: peerR6(400, 270, 20), rangeM: 25 }],
  ['peer_30s_old_single_fix_point', { now: 130, own: ownR6({ age: 1 }), peer: peerR6(30, 45, 8, { rxAt: 100 }), rangeM: 50 }],
  ['peer_46s_old_list', { now: 146, own: ownR6({ age: 1 }), peer: peerR6(30, 45, 8, { rxAt: 100 }), rssiDistanceM: 12, rangeM: 50 }],
  ['net_peer_50s_peer_ttl_60_point', { now: 150, own: ownR6({ age: 1 }), peer: peerR6(60, 45, 8, { rxAt: 100 }), peerMaxAgeSec: 60, rangeM: 100 }],
  ['correlated_accuracy_floor', {
    now: 105,
    own: ownR6({ accuracyM: 10 }),
    ownHistory: [
      { ...STAGE, accuracyM: 10, at: 100 },
      { ...STAGE, accuracyM: 10, at: 101 },
      { ...STAGE, accuracyM: 10, at: 102 },
      { ...STAGE, accuracyM: 10, at: 103 },
    ],
    peer: peerR6(60, 45, 10),
    peerHistory: [
      { ...dest(STAGE.lat, STAGE.lon, 60, 45), accuracyM: 10, at: 102 },
      { ...dest(STAGE.lat, STAGE.lon, 60, 45), accuracyM: 10, at: 103 },
    ],
    rangeM: 100,
  }],
  // Label boundaries around the halo u = sqrt(acc_own^2 + acc_peer^2) = sqrt(200) here:
  // d <= u -> close, u < d <= 2u -> approx, d > 2u -> exact. Every id sits 0.01 m off the true boundary
  // on the safe side: the dest()-to-haversine round trip carries ~5e-5 m of noise, which would flip the
  // strict `>` comparison if a vector sat exactly on it. 2u itself is `approx_boundary_2u` below.
  ['label_boundary_close_at_u', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(U - 0.01, 0, 10), rangeM: 25 }],
  ['label_boundary_approx_just_over_u', { now: 105, own: ownR6({ accuracyM: 10 }), peer: peerR6(U + 0.01, 0, 10), rangeM: 25 }],
  // A peer fix without rxAt ages on the newest peerHistory.at instead of falling back to `now`.
  ['peer_no_rxat_history_age_30_point', {
    now: 130,
    own: ownR6({ age: 1 }),
    peer: peerR6(30, 45, 8, { rxAt: undefined }),
    peerHistory: [{ ...dest(STAGE.lat, STAGE.lon, 30, 45), accuracyM: 8, at: 100 }],
    rangeM: 50,
  }],
  ['peer_no_rxat_history_age_46_list', {
    now: 146,
    own: ownR6({ age: 1 }),
    peer: peerR6(30, 45, 8, { rxAt: undefined }),
    peerHistory: [{ ...dest(STAGE.lat, STAGE.lon, 30, 45), accuracyM: 8, at: 100 }],
    rssiDistanceM: 12,
    rangeM: 50,
  }],
  ['peer_no_rxat_no_history_list', {
    now: 105,
    own: ownR6(),
    peer: peerR6(60, 45, 6.1, { rxAt: undefined }),
    rssiDistanceM: 12,
    rangeM: 100,
  }],
  // Timestamp bounds: a negative or far-future stamp is stale/garbage, a small future skew is allowed.
  ['peer_negative_rxat_list', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1, { rxAt: -5 }), rssiDistanceM: 12, rangeM: 100 }],
  ['peer_future_rxat_outside_window_list', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1, { rxAt: 200 }), rssiDistanceM: 12, rangeM: 100 }],
  ['peer_future_rxat_minor_skew_point', { now: 105, own: ownR6(), peer: peerR6(60, 45, 6.1, { rxAt: 106 }), rangeM: 100 }],
  // LOC-FAR (6db53ab1, field bug at Sala Halo): phones ~2 m apart, indoor GPS confidently 180 m off
  // (acc 40 / 50 m, so d > halo 64 m and r6 alone says "~180 m"). RADAR-PRECISION F1 (5151407c): the RSSI is
  // an upper bound on the distance (-52 dBm -> < 1 m), so the GPS is contradicted: "close by", no bearing.
  ['indoor_poor_gps_close_rssi', {
    now: 105, own: haloOwn({ accuracyM: 40 }), peer: haloPeer(180, 120, 50), rssiDbm: -52, rssiAgeSec: 1, rssiDistanceM: 1.8, rangeM: 250,
  }],
  ['indoor_poor_gps_rssi_unknown_distance', {
    now: 105, own: haloOwn({ accuracyM: 40 }), peer: haloPeer(180, 120, 50), rssiDbm: -52, rssiAgeSec: 1, rangeM: 250,
  }],
  ['rssi_m65_gps_180_contradicted', {
    now: 105, own: haloOwn({ accuracyM: 40 }), peer: haloPeer(180, 120, 50), rssiDbm: -65, rssiAgeSec: 1, rssiDistanceM: 3, rangeM: 250,
  }],
  ['indoor_poor_gps_rssi_stale_11s_no_override', {
    now: 105, own: haloOwn({ accuracyM: 40 }), peer: haloPeer(180, 120, 50), rssiDbm: -52, rssiAgeSec: 11, rssiDistanceM: 1.8, rangeM: 250,
  }],
  ['indoor_poor_gps_rssi_age_10s_override', {
    now: 105, own: haloOwn({ accuracyM: 40 }), peer: haloPeer(180, 120, 50), rssiDbm: -52, rssiAgeSec: 10, rssiDistanceM: 1.8, rangeM: 250,
  }],
  ['near_gps_8m_strong_rssi_contradicted', {
    now: 105, own: haloOwn({ accuracyM: 3 }), peer: haloPeer(8, 90, 3), rssiDbm: -50, rssiAgeSec: 1, rssiDistanceM: 1.5, rangeM: 25,
  }],
  ['rssi_m80_gps_120_contradicted', {
    now: 105, own: haloOwn({ accuracyM: 10 }), peer: haloPeer(120, 300, 10), rssiDbm: -80, rssiAgeSec: 1, rssiDistanceM: 20, rangeM: 250,
  }],
  // F1 bound: -75 dBm -> 23.7 m, -85 dBm -> 100 m.
  ['rssi_bound_m75_gps_150_contradicted', {
    now: 105, own: haloOwn({ accuracyM: 8 }), peer: haloPeer(150, 60, 8), rssiDbm: -75, rssiAgeSec: 2, rssiDistanceM: 5.05, rangeM: 250,
  }],
  ['rssi_bound_m75_gps_20_kept', {
    now: 105, own: haloOwn({ accuracyM: 4 }), peer: haloPeer(20, 60, 4), rssiDbm: -75, rssiAgeSec: 2, rssiDistanceM: 5.05, rangeM: 25,
  }],
  ['rssi_m85_gps_80_kept', {
    now: 105, own: haloOwn({ accuracyM: 5 }), peer: haloPeer(80, 200, 5), rssiDbm: -85, rssiAgeSec: 1, rssiDistanceM: 12, rangeM: 100,
  }],
  // F3: an RSSI distance >= 5 m is a number, below 5 m it is "close by".
  ['contradicted_rssi_12m_number', {
    now: 105, own: haloOwn({ accuracyM: 30 }), peer: haloPeer(200, 10, 30), rssiDbm: -70, rssiAgeSec: 1, rssiDistanceM: 12.4, rangeM: 250,
  }],
  ['contradicted_rssi_4_9m_close_by', {
    now: 105, own: haloOwn({ accuracyM: 30 }), peer: haloPeer(200, 10, 30), rssiDbm: -70, rssiAgeSec: 1, rssiDistanceM: 4.9, rangeM: 250,
  }],
  // F1 hysteresis: the caller's held state wins over the instantaneous rule, both ways.
  ['contradiction_held_rssi_m90', {
    now: 105, own: haloOwn({ accuracyM: 10 }), peer: haloPeer(150, 45, 10), rssiDbm: -90, rssiAgeSec: 1, rssiDistanceM: 18, rssiContradicted: true, rangeM: 250,
  }],
  ['contradiction_not_yet_active', {
    now: 105, own: haloOwn({ accuracyM: 10 }), peer: haloPeer(150, 45, 10), rssiDbm: -50, rssiAgeSec: 1, rssiDistanceM: 0.5, rssiContradicted: false, rangeM: 250,
  }],
  ['both_acc_bigger_than_distance_close_by', {
    now: 105, own: haloOwn({ accuracyM: 65 }), peer: haloPeer(40, 200, 80), rangeM: 50,
  }],
  // F2: a bearing only when it can be known.
  ['bearing_hidden_d_le_u', { now: 105, own: haloOwn({ accuracyM: 10 }), peer: haloPeer(10, 30, 10), rangeM: 25 }],
  ['bearing_hidden_approx_u_lt_d_le_2u', { now: 105, own: haloOwn({ accuracyM: 10 }), peer: haloPeer(20, 30, 10), rangeM: 25 }],
  ['bearing_hidden_acc_gt_20', { now: 105, own: haloOwn({ accuracyM: 25 }), peer: haloPeer(200, 30, 5), rangeM: 250 }],
  ['bearing_hidden_compass_60', { now: 105, own: haloOwn({ accuracyM: 5 }), peer: haloPeer(40, 30, 5), headingAccuracyDeg: 60, rangeM: 50 }],
  // A negative heading accuracy is an INVALID compass reading on a device (CLHeading): no bearing.
  ['bearing_hidden_compass_invalid_negative', { now: 105, own: haloOwn({ accuracyM: 5 }), peer: haloPeer(40, 30, 5), headingAccuracyDeg: -1, rangeM: 50 }],
  ['bearing_shown_precise_outdoor', { now: 105, own: haloOwn({ accuracyM: 5 }), peer: haloPeer(40, 30, 5), headingAccuracyDeg: 10, rssiDbm: -88, rssiAgeSec: 1, rssiDistanceM: 30, rangeM: 50 }],
  ['bearing_shown_acc_20_compass_45', { now: 105, own: haloOwn({ accuracyM: 20 }), peer: haloPeer(100, 30, 5), headingAccuracyDeg: 45, rangeM: 100 }],
  // A far stale peer fix (60 s old) is never drawn: list with the RSSI distance instead.
  ['stale_fix_far', {
    now: 160, own: haloOwn({ age: 1 }), peer: haloPeer(300, 45, 10, { rxAt: 100 }), rssiDistanceM: 2, rssiDbm: -55, rssiAgeSec: 1, rangeM: 250,
  }],
  ['list_rssi_7m_number', { now: 105, own: null, peer: null, rssiDistanceM: 7.4 }],
];
const r6plot = r6Cases.map(([id, raw]) => {
  const input = roundInputs(raw);
  return { id, input, expected: plotR6(input) };
});

const doc = {
  spec: 'docs/spec/RADAR-3.md (SPEC v1.3.1 LOC flags)',
  generator: 'node core/radar/gen_radar3.mjs',
  keys: 'x25519_a / x25519_b from fixtures/ble-v1.3.json test_keys; src/dst ids a1.. / b2..',
  float_tolerance: 1e-6,
  constants: RADAR3,
  quantize,
  plaintext,
  plaintext_errors,
  aead,
  aead_drop,
  sender,
  stop,
  receiver,
  plot,
  gps_precision,
};

// RADAR-PRECISION F1: RSSI upper bound table + hysteresis sequence (GPS distance 30 m, one tick per second).
const rssi_bound = [-40, -50, -52, -59, -65, -70, -75, -80, -85, -90].map((rssiDbm) => ({ rssiDbm, boundM: rssiUpperBoundM(rssiDbm) }));
const contradiction_seq = (() => {
  const ticks = [
    [0, -64, 1], [1, -64, 1], [2, -85, 1], [5, -85, 1], [11, -85, 1], [12, -85, 1],
    [13, -60, 1], [14, -82, 1], [15, -60, 1], [16, -60, 1], [17, -60, 12], [27, -60, 20], [28, -60, 21],
  ];
  let st = newRssiContradictionState();
  return ticks.map(([t, rssiDbm, rssiAgeSec]) => {
    const now = 1000 + t;
    const contradicted = rssiContradictsGps(30, rssiDbm, rssiAgeSec);
    st = rssiContradictionStep(st, { now, contradicted });
    return { input: { now, gpsDistanceM: 30, rssiDbm, rssiAgeSec }, expected: { contradicted, ...st } };
  });
})();

// LOC-FAR LOG-v1 radar_plot buckets (inclusive upper bounds for metres, strict lower bounds for RSSI).
const log_buckets = {
  meters: [-1, 0, 2, 2.01, 5, 9.99, 10, 20, 50, 64.03, 100, 180, 250, 250.5, 1000, null].map((m) => ({ m, bucket: meterBucket(m) })),
  rssi: [-40, -55, -54.9, -59, -65, -64.9, -70, -75, -75.1, -90, null].map((dbm) => ({ dbm, bucket: rssiBucket(dbm) })),
  plots: r6plot.filter((c) => c.expected.kind === 'point' && c.input.rssiDbm !== undefined).map((c) => ({
    id: c.id,
    detail: radarPlotLogDetail(c.expected, c.input.rssiAgeSec <= RADAR6.closeRssiMaxAgeSec ? c.input.rssiDbm : null),
  })),
};

// LOG-RADAR-FIELDS (7364ffd4): field-check keys. Angles and buckets only, never coordinates.
const log_fields = (() => {
  const halo = r6plot.find((c) => c.id === 'bearing_shown_precise_outdoor');
  if (!halo || halo.expected.kind !== 'point') throw new Error('bearing_shown_precise_outdoor missing');
  const truth = { id: 'bearing_shown_precise_outdoor', truthBearingDeg: 47, detail: radarPlotLogDetail(halo.expected, null, { truthBearingDeg: 47 }) };
  if (truth.detail.truth_bearing_b !== 'b50') throw new Error('truth bucket');
  // Turn 360: 36 headings, raw = cardioid toward 90 deg, filtered = 2 dB lower and lagging; samples stay
  // deterministic (no RNG) because the detail is a pure summary of what the phone captured.
  const samples = Array.from({ length: 36 }, (_, i) => {
    const h = i * 10;
    const raw = -62 - 7 * (1 - Math.cos(((h - 90) * Math.PI) / 180));
    return { headingDeg: h, rssiRaw: Math.round(raw * 100) / 100, rssiFiltered: Math.round((raw - 2) * 100) / 100 };
  });
  const turn_capture = [
    { id: 'turn_estimate_with_truth', input: { samples, estimate: { bearingDeg: 92.3, spreadDeg: 34.6 }, truthBearingDeg: 90 } },
    { id: 'turn_no_estimate_no_truth', input: { samples: samples.slice(0, 12), estimate: null, truthBearingDeg: null } },
    { id: 'turn_garbage_samples_skipped', input: { samples: [{ headingDeg: 370, rssiRaw: -70 }, { headingDeg: null, rssiRaw: -60 }, { headingDeg: 15, rssiRaw: NaN }, { headingDeg: -15, rssiRaw: -71.9, rssiFiltered: null }], estimate: null } },
  ].map((c) => ({ ...c, input: JSON.parse(JSON.stringify(c.input, (k, v) => (typeof v === 'number' && !Number.isFinite(v) ? null : v))), expected: turnCaptureLogDetail(c.input) }));
  if ('truth_bearing_b' in turn_capture[1].expected) throw new Error('absent truth must be absent');
  return {
    bearing: [-4, 0, 4.9, 5, 124.9, 355, 359.9, 720, null].map((deg) => ({ deg, bucket: bearingBucket(deg ?? NaN) })),
    range: [25, 50, 100, 250, 30, 0, null].map((m) => ({ m, bucket: rangeBucket(m) })),
    plotted: [
      { plot: { bearingKnown: true, distanceM: 12, rangeM: 25 } },
      { plot: { bearingKnown: true, distanceM: 50, rangeM: 50 } },
      { plot: { bearingKnown: true, distanceM: 0.4, rangeM: 25 } },
      { plot: { bearingKnown: false, distanceM: 12, rangeM: 25 } },
      { plot: { bearingKnown: true, distanceM: 12, rangeM: null } },
    ].map((c) => ({ ...c, bucket: plottedRadiusBucket(c.plot) })),
    turn_rssi: [-67.4, -68, -60.1, -90, 1, null].map((dbm) => ({ dbm, bucket: turnRssiBucket(dbm ?? NaN) })),
    truth,
    trigger: (() => {
      const a = radarPlotLogDetail(halo.expected, null);
      const moved = { ...a, plotted_r_b: 'f0.9', bearing_b: 'b60', own_acc_b: 'le10' };
      const relabelled = { ...a, label: 'close' };
      return {
        base: radarPlotLogTrigger(a),
        field_keys_changed_same_trigger: radarPlotLogTrigger(moved) === radarPlotLogTrigger(a),
        label_changed_new_trigger: radarPlotLogTrigger(relabelled) !== radarPlotLogTrigger(a),
      };
    })(),
    turn_capture,
  };
})();

const doc6 = {
  spec: 'RADAR-6 r6 (human lead 2026-12-13): a GPS friend is always a POINT + halo; no-GPS friends go to the list',
  generator: 'node core/radar/gen_radar3.mjs',
  float_tolerance: 1e-6,
  constants: RADAR6,
  smooth,
  range,
  plot: r6plot,
  find_cadence,
  log_constants: RADAR_PLOT_LOG,
  log_buckets,
  log_fields,
  rssi_bound,
  contradiction_seq,
};

function emit(outPath, obj, label, round) {
  const payload = round ? roundVectors(obj) : obj;
  const text = JSON.stringify(payload, null, 2) + '\n';
  if (process.argv.includes('--check')) {
    const cur = fs.existsSync(outPath) ? fs.readFileSync(outPath, 'utf8') : '';
    if (cur !== text) {
      console.error(`${label} drift: run node core/radar/gen_radar3.mjs`);
      process.exit(1);
    }
    console.log(`${label} OK`);
    return;
  }
  fs.mkdirSync(path.dirname(outPath), { recursive: true });
  fs.writeFileSync(outPath, text);
  console.log(`wrote ${path.relative(ROOT, outPath)}`);
}

/** Platform trig (libm) differs in the last bits; round vector OUTPUTS so --check is stable across macOS/Linux. */
function roundNum(value, dp = 6) {
  return Number.isFinite(value) && !Number.isInteger(value) ? Number(value.toFixed(dp)) : value;
}

/**
 * Round every number in a vector INPUT: lat/lon at 9 dp (~0.1 mm) is far below the 1e-6 m test tolerance
 * but far above the ~1e-14 deg libm drift dest() picks up, so the JSON is identical on macOS and Linux.
 */
function roundInputs(value) {
  if (Array.isArray(value)) return value.map(roundInputs);
  if (value && typeof value === 'object') {
    const out = {};
    for (const [k, v] of Object.entries(value)) out[k] = roundInputs(v);
    return out;
  }
  return typeof value === 'number' ? roundNum(value, 9) : value;
}

function roundPlotExp(exp) {
  if (!exp || exp.kind !== 'point') return exp;
  return {
    ...exp,
    bearingDeg: roundNum(exp.bearingDeg),
    distanceM: roundNum(exp.distanceM),
    trueDistanceM: roundNum(exp.trueDistanceM),
    haloM: roundNum(exp.haloM),
    own: exp.own && {
      ...exp.own,
      lat: roundNum(exp.own.lat),
      lon: roundNum(exp.own.lon),
      accuracyM: roundNum(exp.own.accuracyM),
    },
    peer: exp.peer && {
      ...exp.peer,
      lat: roundNum(exp.peer.lat),
      lon: roundNum(exp.peer.lon),
      accuracyM: roundNum(exp.peer.accuracyM),
    },
  };
}

function roundVectors(obj) {
  return {
    ...obj,
    smooth: obj.smooth.map((c) => (c.expected == null ? c : {
      ...c,
      expected: {
        ...c.expected,
        lat: roundNum(c.expected.lat),
        lon: roundNum(c.expected.lon),
        accuracyM: roundNum(c.expected.accuracyM),
      },
    })),
    plot: obj.plot.map((c) => ({ ...c, expected: roundPlotExp(c.expected) })),
    ...(obj.rssi_bound ? { rssi_bound: obj.rssi_bound.map((c) => ({ ...c, boundM: roundNum(c.boundM) })) } : {}),
  };
}

emit(OUT_PATH, doc, 'radar3_vectors.json', false);
emit(OUT6_PATH, doc6, 'radar6_vectors.json', true);
