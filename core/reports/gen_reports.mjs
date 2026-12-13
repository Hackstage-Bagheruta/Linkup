#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/reports/traces/report_vectors.json,
 * the shared LOW-6 vectors for iOS, Android and the server mock (docs/spec/LOW-6.md).
 *
 *   node core/reports/gen_reports.mjs          # write
 *   node core/reports/gen_reports.mjs --check  # verify, exit 1 on drift
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  CATEGORIES,
  REPORT_CONSTANTS,
  ReportStore,
  buildReportFrame,
  buildResolveFrame,
  buildVoteFrame,
  canSendReport,
  decodeFrame,
  distanceM,
  encodeHeader,
  inBounds,
  keyFromSeed,
  resolveVenueId,
  sha256,
  shouldPrompt,
  signedBytes,
  srcIdFor,
  toMicro,
  voteTtlSec,
} from './report.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const OUT_PATH = path.join(__dirname, 'traces', 'report_vectors.json');

const hex = (b) => Buffer.from(b).toString('hex');
const seedFor = (label) => hex(sha256(Buffer.from(`linkup-low6-test-${label}`)));
const msgIdFor = (label) => hex(sha256(Buffer.from(`msg-${label}`)).subarray(0, 8));

// SPEC §7.2 TEST key 1 (public RFC 8032 vector, never production).
const ORG = { keyId: 1, seed: '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60' };
const orgPk = hex(keyFromSeed(ORG.seed).publicKey);
const ORG_KEYS = { 1: orgPk };

const T0 = 1797100000; // 2026-12-12T...Z, fixed
const MAIN = { lat: 43.96585, lon: 28.64305 };
const R = seedFor('reporter-a');

function key(label) {
  const k = keyFromSeed(seedFor(label));
  return { seed: seedFor(label), pk: hex(k.publicKey), srcId: hex(srcIdFor(k.publicKey)) };
}

/** Inserts a relay user_id into the trace (SPEC §6.1 step 7); the signature must stay valid. */
function relayed(frameHex, relayIdHex) {
  const f = Buffer.from(frameHex, 'hex');
  const hop = f[3];
  const at = 38 + 8 * hop;
  const out = Buffer.concat([f.subarray(0, at), Buffer.from(relayIdHex, 'hex'), f.subarray(at)]);
  out[3] = hop + 1;
  return hex(out);
}

function setSrc(frameHex, byte) {
  const f = Buffer.from(frameHex, 'hex');
  f.fill(byte, 20, 28);
  return hex(f);
}

function mutate(frameHex, offset, value) {
  const f = Buffer.from(frameHex, 'hex');
  f[offset] = value;
  return hex(f);
}

// MARK: frames

const reportFrame = hex(buildReportFrame({ seedHex: R, msgIdHex: msgIdFor('r1'), createdAt: T0, category: 1, lat: MAIN.lat, lon: MAIN.lon }));
const reportId = msgIdFor('r1');
const voter = key('voter-1');
const voteYes = hex(buildVoteFrame({ seedHex: voter.seed, msgIdHex: msgIdFor('v1'), createdAt: T0 + 60, ttlSec: voteTtlSec(T0 + 1800, T0 + 60), reportIdHex: reportId, yes: true }));
const voteNo = hex(buildVoteFrame({ seedHex: key('voter-2').seed, msgIdHex: msgIdFor('v2'), createdAt: T0 + 90, ttlSec: 1710, reportIdHex: reportId, yes: false }));
const resolve = hex(buildResolveFrame({ orgSeedHex: ORG.seed, keyId: ORG.keyId, msgIdHex: msgIdFor('res1'), createdAt: T0 + 300, reportIdHex: reportId }));

const frames = [
  { id: 'report_medical_main_stage', frame: reportFrame },
  { id: 'report_relayed_hop1', frame: relayed(reportFrame, 'b2b2b2b2b2b2b2b2') },
  { id: 'report_relayed_hop2', frame: relayed(relayed(reportFrame, 'b2b2b2b2b2b2b2b2'), 'c3c3c3c3c3c3c3c3') },
  { id: 'vote_yes', frame: voteYes },
  { id: 'vote_no', frame: voteNo },
  { id: 'resolve_by_test_org_key_1', frame: resolve },
].map((v) => {
  const d = decodeFrame(v.frame, ORG_KEYS);
  if (!d.ok) throw new Error(`${v.id}: ${d.reason}`);
  return { ...v, bytes: v.frame.length / 2, expected: d };
});

// payload length offset 36..37; payload starts at 38 for hop 0.
const decodeErrors = [
  ['report_payload_byte_flipped', mutate(reportFrame, 42, Buffer.from(reportFrame, 'hex')[42] ^ 0x01), 'signature'],
  ['report_key_id_1', mutate(reportFrame, 38, 0x01), 'key_id'],
  ['report_src_id_altered', mutate(reportFrame, 20, 0x00), 'src_id'],
  ['report_src_id_all_00', setSrc(reportFrame, 0x00), 'src_id_reserved'],
  ['report_src_id_all_ff', setSrc(reportFrame, 0xff), 'src_id_reserved'],
  ['vote_src_id_all_ff', setSrc(voteYes, 0xff), 'src_id_reserved'],
  ['report_unknown_kind_7', mutate(reportFrame, 39, 0x07), 'unknown_kind'], // 0x06 = HEATMAP since BLE-SPEC v1.6 (HEAT-0)
  ['report_payload_version_2', mutate(reportFrame, 40, 0x02), 'payload_version'],
  ['report_category_10', hex(buildRaw({ category: 10 })), 'category'],
  ['report_category_255', hex(buildRaw({ category: 255 })), 'category'],
  ['report_outside_bbox', hex(buildRaw({ latE6: 44426800, lonE6: 26102500 })), 'out_of_bounds'],
  ['report_wrong_ttl', hex(buildRaw({ ttlSec: 3600 })), 'ttl'],
  ['vote_value_2', hex(buildSigned(voter.seed, msgIdFor('v2bad'), T0, 600, (pk) => {
    const p = Buffer.alloc(44);
    p[0] = 0; p[1] = REPORT_CONSTANTS.kindVote; p[2] = 1; p[3] = 2;
    Buffer.from(reportId, 'hex').copy(p, 4);
    pk.copy(p, 12);
    return p;
  })), 'vote_value'],
  ['vote_ttl_over_1h', hex(buildVoteFrame({ seedHex: voter.seed, msgIdHex: msgIdFor('v9'), createdAt: T0, ttlSec: 3601, reportIdHex: reportId, yes: true })), 'ttl'],
  ['resolve_unknown_key_2', mutate(resolve, 38, 0x02), 'unknown_key'],
  ['resolve_self_signed_key_0', mutate(resolve, 38, 0x00), 'unknown_key'],
].map(([id, frame, reason]) => {
  const d = decodeFrame(frame, ORG_KEYS);
  if (d.ok || d.reason !== reason) throw new Error(`${id}: expected ${reason}, got ${JSON.stringify(d)}`);
  return { id, frame, expected: { ok: false, reason } };
});

/** A correctly signed REPORT with otherwise invalid content (to test content checks after the signature). */
function buildRaw({ category: cat = 1, latE6 = 43965850, lonE6 = 28643050, ttlSec = 1800 }) {
  return buildSigned(R, msgIdFor('raw'), T0, ttlSec, (pk) => {
    const p = Buffer.alloc(44);
    p[0] = 0; p[1] = REPORT_CONSTANTS.kindReport; p[2] = 1; p[3] = cat;
    p.writeInt32BE(latE6, 4); p.writeInt32BE(lonE6, 8);
    pk.copy(p, 12);
    return p;
  });
}

function buildSigned(seedHex, msgIdHex, createdAt, ttlSec, payloadFor) {
  const k = keyFromSeed(seedHex);
  const payload = payloadFor(k.publicKey);
  const header = encodeHeader({ msgId: Buffer.from(msgIdHex, 'hex'), createdAt, ttlSec, srcId: srcIdFor(k.publicKey), payloadLen: payload.length });
  return Buffer.concat([header, payload, crypto.sign(null, signedBytes(header, payload), k.privateKey)]);
}

// MARK: store scenarios (events are frames; each step lists the apply result and the state after it)

function scenario(id, steps, reportIdHex) {
  const store = new ReportStore();
  return {
    id,
    report_id: reportIdHex,
    steps: steps.map(({ frame, now }) => {
      const d = decodeFrame(frame, ORG_KEYS);
      if (!d.ok) throw new Error(`${id}: ${d.reason}`);
      const result = store.apply(d);
      return { frame, now, expected: { result, state: store.state(reportIdHex, now) } };
    }),
  };
}

const vote = (label, yes, at, rid = reportId, ttl = 600) =>
  hex(buildVoteFrame({ seedHex: key(label).seed, msgIdHex: msgIdFor(`${label}-${rid}-${at}`), createdAt: at, ttlSec: ttl, reportIdHex: rid, yes }));
const report = (label, cat, at, seed = R) =>
  hex(buildReportFrame({ seedHex: seed, msgIdHex: msgIdFor(label), createdAt: at, category: cat, lat: MAIN.lat, lon: MAIN.lon }));

const queueId = msgIdFor('q1');
const queueReport = report('q1', 9, T0);

const scenarios = [
  scenario('medical_escalates_at_3_yes', [
    { frame: reportFrame, now: T0 },
    { frame: vote('a', true, T0 + 10), now: T0 + 10 },
    { frame: vote('b', true, T0 + 20), now: T0 + 20 },
    { frame: vote('c', true, T0 + 30), now: T0 + 30 },
  ], reportId),
  scenario('long_queue_needs_25_yes', [
    { frame: queueReport, now: T0 },
    ...Array.from({ length: 25 }, (_, i) => ({ frame: vote(`q${i}`, true, T0 + 10 + i, queueId), now: T0 + 10 + i })),
  ], queueId),
  scenario('duplicate_voter_and_own_vote_ignored', [
    { frame: reportFrame, now: T0 },
    { frame: vote('a', true, T0 + 10), now: T0 + 10 },
    { frame: vote('a', false, T0 + 20), now: T0 + 20 },
    { frame: hex(buildVoteFrame({ seedHex: R, msgIdHex: msgIdFor('self'), createdAt: T0 + 30, ttlSec: 600, reportIdHex: reportId, yes: true })), now: T0 + 30 },
  ], reportId),
  scenario('expires_when_no_exceeds_yes_plus_reporter', [
    { frame: reportFrame, now: T0 },
    { frame: vote('a', false, T0 + 10), now: T0 + 10 },
    { frame: vote('b', true, T0 + 20), now: T0 + 20 },
    { frame: vote('c', false, T0 + 30), now: T0 + 30 },
    { frame: vote('d', false, T0 + 40), now: T0 + 40 },
  ], reportId),
  scenario('expires_after_category_ttl', [
    { frame: reportFrame, now: T0 },
    { frame: vote('a', true, T0 + 1799, reportId, 1), now: T0 + 1799 },
    { frame: vote('b', true, T0 + 1799, reportId, 1), now: T0 + 1800 },
  ], reportId),
  scenario('vote_before_report_is_buffered', [
    { frame: vote('a', true, T0 + 5), now: T0 + 5 },
    { frame: reportFrame, now: T0 + 6 },
  ], reportId),
  scenario('resolved_by_organizer', [
    { frame: reportFrame, now: T0 },
    { frame: resolve, now: T0 + 300 },
    { frame: vote('a', true, T0 + 310), now: T0 + 310 },
  ], reportId),
  scenario('rate_limit_3_reports_per_10_min', [
    { frame: report('rl1', 8, T0), now: T0 },
    { frame: report('rl2', 8, T0 + 100), now: T0 + 100 },
    { frame: report('rl3', 8, T0 + 200), now: T0 + 200 },
    { frame: report('rl4', 8, T0 + 300), now: T0 + 300 },
    { frame: report('rl5', 8, T0 + 600), now: T0 + 600 },
  ], msgIdFor('rl4')),
  scenario('rate_limit_symmetric_out_of_order', [
    { frame: report('so1', 8, T0 + 300), now: T0 + 300 },
    { frame: report('so2', 8, T0 + 200), now: T0 + 300 },
    { frame: report('so3', 8, T0 + 100), now: T0 + 300 },
    { frame: report('so4', 8, T0), now: T0 + 300 },
  ], msgIdFor('so4')),
  scenario('duplicate_report_ignored', [
    { frame: reportFrame, now: T0 },
    { frame: relayed(reportFrame, 'b2b2b2b2b2b2b2b2'), now: T0 + 1 },
  ], reportId),
];

// MARK: small rules

const near = { lat: 43.96585, lon: 28.64305 };
const prompt = [
  ['within_49m', { lat: 43.96585 + 49 / 111195.08, lon: 28.64305 }, {}, true],
  ['at_51m', { lat: 43.96585 + 51 / 111195.08, lon: 28.64305 }, {}, false],
  ['own_report', near, { isOwnReport: true }, false],
  ['already_voted', near, { alreadyVoted: true }, false],
  ['already_prompted', near, { alreadyPrompted: true }, false],
  ['escalated_still_prompts', near, { status: 'escalated' }, true],
  ['resolved_never', near, { status: 'resolved' }, false],
  ['expired_never', near, { status: 'expired' }, false],
].map(([id, user, flags, expected]) => {
  const distance = Math.round(distanceM(user.lat, user.lon, near.lat, near.lon) * 1000) / 1000;
  const input = { status: 'active', distance, isOwnReport: false, alreadyVoted: false, alreadyPrompted: false, ...flags };
  const out = shouldPrompt(input);
  if (out !== expected) throw new Error(`prompt ${id}`);
  return { id, user, report: near, input, expected: out };
});

const rateLimit = [
  ['none_sent', [], T0, true],
  ['two_in_window', [T0 - 500, T0 - 100], T0, true],
  ['three_in_window', [T0 - 500, T0 - 300, T0 - 1], T0, false],
  ['oldest_left_window', [T0 - 600, T0 - 300, T0 - 1], T0, true],
  ['symmetric_future_times_count', [T0 + 10, T0 + 20, T0 + 599], T0, false],
].map(([id, times, now, expected]) => {
  if (canSendReport(times, now) !== expected) throw new Error(`rate ${id}`);
  return { id, own_report_times: times, now, expected };
});

// MARK: server sync JSON contract examples (interface only; no provider)

const finalStore = new ReportStore();
for (const f of [reportFrame, voteYes, voteNo]) finalStore.apply(decodeFrame(f, ORG_KEYS));
const st = finalStore.state(reportId, T0 + 120);
const server = {
  post_frame_request: { frame: reportFrame },
  post_frame_response: { accepted: true, msg_id: reportId },
  get_active_request: { since: T0 },
  get_active_response: {
    server_time: T0 + 120,
    reports: [{
      report_id: reportId,
      category: 1,
      lat: '43.965850',
      lon: '28.643050',
      created_at: T0,
      expires_at: T0 + 1800,
      yes: st.yes,
      no: st.no,
      status: st.status,
    }],
    frames: [reportFrame, voteYes, voteNo],
  },
};

// MARK: venue bounds vectors (REPORT-3VENUES, task 4a5e5911)

/**
 * The Report button must accept a fix at EACH venue and reject one outside all three. `venue_id` is the
 * attribution decision from core/reports/venue_bounds.mjs `resolveVenueId` (tightest containing
 * `selection_bbox`); `beach_please` nests inside nibiru, which is exactly why the tie-break is a vector and
 * not a comment. A port that reads the fixture gets all four lines for free; a port that hardcodes floats
 * fails `report_inside_beach_please_ok` instead of shipping a dead Report button at Costinesti.
 */
const boundsCases = [
  ['report_inside_nibiru_ok', 43.964269, 28.642998, 'nibiru', true],
  ['report_inside_halo_ok', 44.4752, 26.069, 'halo', true],
  ['report_inside_beach_please_ok', 43.961921, 28.647915, 'beach_please', true],
  // Between the venues (Bucharest city centre): inside no venue at all.
  ['report_outside_all_three_rejected', 44.4268, 26.1025, null, false],
].map(([id, lat, lon, venueId, expectedInBounds]) => {
  const latE6 = toMicro(lat);
  const lonE6 = toMicro(lon);
  const actualInBounds = inBounds(latE6, lonE6);
  const actualVenueId = resolveVenueId(latE6, lonE6);
  if (actualInBounds !== expectedInBounds) throw new Error(`bounds ${id}: inBounds ${actualInBounds}`);
  if (actualVenueId !== venueId) throw new Error(`bounds ${id}: venue ${actualVenueId}`);
  return { id, lat, lon, lat_e6: latE6, lon_e6: lonE6, expected: { in_bounds: actualInBounds, venue_id: actualVenueId } };
});

const vectors = {
  spec: 'docs/spec/LOW-6.md',
  constants: { ...REPORT_CONSTANTS, bbox: { ...REPORT_CONSTANTS.bbox } },
  categories: CATEGORIES,
  keys: {
    org_key_id_1_pk: orgPk,
    org_key_id_1_src_id: hex(srcIdFor(Buffer.from(orgPk, 'hex'))),
    reporter_a: { seed: R, pk: hex(keyFromSeed(R).publicKey), src_id: hex(srcIdFor(keyFromSeed(R).publicKey)) },
    seed_rule: 'seed = SHA-256("linkup-low6-test-" + label); msg_id = SHA-256("msg-" + label)[0..8]',
  },
  frames,
  decode_errors: decodeErrors,
  scenarios,
  prompt,
  rate_limit: rateLimit,
  server,
  // Appended last (REPORT-3VENUES) so every pre-existing entry above keeps its bytes.
  bounds: boundsCases,
};

const json = JSON.stringify(vectors, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== json) {
    console.error(`${OUT_PATH} is out of date; run node core/reports/gen_reports.mjs`);
    process.exit(1);
  }
  console.log('report_vectors.json up to date');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, json);
  console.log(`wrote ${OUT_PATH}`);
}
