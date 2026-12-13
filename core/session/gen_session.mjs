#!/usr/bin/env node
/**
 * TE-2 session vectors (task 055fdf99). Writes core/session/traces/session_vectors.json;
 * `--check` verifies the committed file is current.
 *
 * Everything in the vectors is produced by the reference module, never hand-typed. The
 * "measured" blocks are actual measurements taken here: a filter is built, then queried with
 * fresh random non-member ids, and the observed false-positive rate and byte size are recorded.
 * That is what makes the spec's arithmetic (§2.4) checkable instead of asserted.
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import crypto from 'node:crypto';

import {
  ADVERT_FLAGS,
  SESSION,
  advertPayload,
  androidScanResponse,
  buildSummary,
  bytesToHex,
  epochOf,
  exactMembership,
  inflightBudget,
  iosLocalName,
  linkArbiter,
  outboxPlan,
  parseAdvertPayload,
  parseLocalName,
  parseSummary,
  rotationDecision,
  sessionMode,
  summaryContains,
  summaryDigest,
  summaryMatchesDigest,
  summaryParams,
  tokenFor,
  tokenKey,
} from './session.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const VECTORS_PATH = path.resolve(__dirname, './traces/session_vectors.json');

const enc = (obj, space = 2) => JSON.stringify(obj, null, space);
const h = (label) => crypto.createHash('sha256').update(`linkup-te2-vector-${label}`).digest('hex');

/** Deterministic msg_id from a label, so every vector id is derivable by a reviewer. */
const vectorId = (label) => h(`msg-${label}`).slice(0, 16);
const randomId = (index) => crypto.createHash('sha256').update(`linkup-te2-nonmember-${index}`).digest('hex').slice(0, 16);

/* ------------------------------------------------------------------------------------------------
 * §1 advert token
 * ---------------------------------------------------------------------------------------------- */

function advertVectors() {
  const sharedSecret = h('tok-shared-secret'); // 32 B, stands in for the LOC X25519 shared secret
  const key = tokenKey(Buffer.from(sharedSecret, 'hex'));
  // The epoch sequence is DERIVED from the rotation period, never typed: `tokenEpochSec` divides the
  // unix times, the epoch counter and therefore every token, payload hex and epoch_lo in this file.
  // (tools/vector_dependency.test.mjs probes exactly that by moving `tokenEpochSec`.)
  const baseUnix = 1996752;
  const startEpoch = epochOf(baseUnix);
  const rotation = [];
  let cached = null;
  for (let step = 0; step < 5; step += 1) {
    const unixTime = baseUnix + step * SESSION.tokenEpochSec;
    const epoch = epochOf(unixTime);
    const epochLo = epoch & 0xff;
    const token = tokenFor(key, epoch);
    const payload = advertPayload({ token, epoch, digest: 0xbeef, flags: ADVERT_FLAGS.hasWork | ADVERT_FLAGS.wantsPull });
    const parsed = parseAdvertPayload(payload);
    // The stranger path (no K_tok): recognition comes from the cached binding, which is what a
    // peer that has read IDENTITY once has. `friend_path_no_identity_connect` covers the K_tok case.
    const decision = rotationDecision({ cached, observed: parsed });
    rotation.push({
      step,
      unix_time: unixTime,
      epoch,
      epoch_lo: epochLo,
      token_hex: bytesToHex(token),
      advert_payload_hex: bytesToHex(payload),
      cached_before: cached === null ? null : { token_hex: cached.tokenHex, epoch_lo: cached.epochLo },
      expected: { decision: decision.decision, read_identity: decision.readIdentity, rebind: decision.rebind },
    });
    // A stranger that just read IDENTITY also caches the token; that is the state the next advert
    // is compared against.
    cached = decision.rebind || decision.decision === 'new_peer' ? { token, tokenHex: bytesToHex(token), epochLo } : cached;
  }

  const token = tokenFor(key, startEpoch);
  const payload = advertPayload({ token, epoch: startEpoch, digest: 0xbeef, flags: ADVERT_FLAGS.hasWork });
  const parsed = parseAdvertPayload(payload);

  // Stranger path: a peer that has cached this device, then sees it rotate.
  const strangerCases = [
    {
      id: 'stranger_new_peer',
      cached: null,
      observed_hex: bytesToHex(payload),
      expected: { decision: 'new_peer', read_identity: true, rebind: false },
    },
    {
      id: 'stranger_same_epoch',
      cached: { token_hex: bytesToHex(token), epoch_lo: startEpoch & 0xff },
      observed_hex: bytesToHex(payload),
      expected: { decision: 'same_epoch', read_identity: false, rebind: false },
    },
    {
      id: 'stranger_rotated',
      cached: { token_hex: bytesToHex(tokenFor(key, startEpoch - 1)), epoch_lo: (startEpoch - 1) & 0xff },
      observed_hex: bytesToHex(payload),
      expected: { decision: 'rotated', read_identity: false, rebind: true },
    },
    {
      id: 'stranger_stale_epoch_byte',
      cached: { token_hex: bytesToHex(token), epoch_lo: (startEpoch + 5) & 0xff },
      observed_hex: bytesToHex(payload),
      expected: { decision: 'unreadable', read_identity: false, rebind: false },
    },
    {
      id: 'friend_path_no_identity_connect',
      cached: null,
      observed_hex: bytesToHex(payload),
      expect_token_hex: bytesToHex(token),
      expected: { decision: 'friend', read_identity: false, rebind: true },
    },
    {
      id: 'wrong_version_nibble',
      cached: null,
      observed_hex: bytesToHex(Buffer.concat([Buffer.from([0x20]), payload.subarray(1)])),
      expected: { decision: 'unreadable', read_identity: false, rebind: false },
    },
    {
      id: 'short_payload',
      cached: null,
      observed_hex: bytesToHex(payload.subarray(0, 12)),
      expected: { decision: 'unreadable', read_identity: false, rebind: false },
    },
  ].map((c) => {
    const observed = parseAdvertPayload(Buffer.from(c.observed_hex, 'hex'));
    const cachedState = c.cached ? { token: Buffer.from(c.cached.token_hex, 'hex'), epochLo: c.cached.epoch_lo } : null;
    const expect = c.expect_token_hex ? Buffer.from(c.expect_token_hex, 'hex') : null;
    const got = rotationDecision({ cached: cachedState, observed, expect });
    return {
      ...c,
      got: { decision: got.decision, read_identity: got.readIdentity, rebind: got.rebind },
    };
  });

  const serviceData = androidScanResponse(payload);
  const nameFull = iosLocalName(payload, 'full');
  const nameShort = iosLocalName(payload, 'short');
  const parsedFull = parseLocalName(nameFull);
  const parsedShort = parseLocalName(nameShort);

  return {
    token_derivation: {
      token_key_ikm_hex: sharedSecret,
      token_key_hex: bytesToHex(key),
      formula: 'K_tok = HKDF-SHA256(ikm=LOC shared secret, salt=32x00, info="linkup-tok-v1", L=32); tok = HMAC-SHA256(K_tok, be32(epoch))[0..6)',
    },
    rotation_sequence: rotation,
    payload_hex: bytesToHex(payload),
    payload_parse: {
      ok: parsed.ok,
      ver: parsed.ver,
      flags: parsed.flags,
      token_hex: bytesToHex(parsed.token),
      epoch_lo: parsed.epochLo,
      digest: parsed.digest,
    },
    rotation_cases: strangerCases,
    android_scan_response: {
      ad_type: serviceData.adType,
      ad_length: serviceData.adLength,
      total_bytes: serviceData.bytes.length,
      scan_response_budget_bytes: 31,
      primary_advertisement_unchanged: 'flags(3) + 128-bit LINKUP UUID(18) = 21 of 31 bytes (SPEC §3.1)',
      service_data_hex: bytesToHex(serviceData.bytes),
    },
    ios_local_name: {
      full: nameFull,
      full_chars: nameFull.length,
      full_parse: { ok: parsedFull.ok, form: parsedFull.form, token_hex: parsedFull.ok ? bytesToHex(parsedFull.token) : null, digest: parsedFull.ok ? parsedFull.digest : null },
      short: nameShort,
      short_chars: nameShort.length,
      short_parse: { ok: parsedShort.ok, form: parsedShort.form, token_hex: parsedShort.ok ? bytesToHex(parsedShort.token) : null },
      fits_is_a_measurement: 'device spike §5 row IOS-NAME: which form actually survives Android discovery',
    },
    rotation_period_sec: SESSION.tokenEpochSec,
    token_bytes: SESSION.tokenBytes,
    token_bits: SESSION.tokenBytes * 8,
    token_space: `2^${SESSION.tokenBytes * 8}`,
    token_collision_probability: '552 ids (all phones in radio range at the densest venue) give 552*551/2 / 2^48 = 5.4e-10 per epoch pair',
  };
}

/* ------------------------------------------------------------------------------------------------
 * §2 SUMMARY: the size/false-positive arithmetic, measured
 * ---------------------------------------------------------------------------------------------- */

function measureSummary(n, encName) {
  const ids = Array.from({ length: n }, (_, i) => vectorId(`${encName}-${n}-${i}`));
  const value = buildSummary(ids, { enc: encName === 'gcs' ? 1 : 2 });
  const parsed = parseSummary(value);
  const probes = 20000;
  let fp = 0;
  let misses = 0;
  for (let i = 0; i < probes; i += 1) {
    const probe = randomId(`${encName}-${n}-probe-${i}`);
    if (exactMembership(ids, probe)) continue;
    const got = summaryContains(value, probe);
    if (got === true) fp += 1;
    else if (got === null) misses += 1;
  }
  let membersOk = 0;
  for (const id of ids) if (summaryContains(value, id) === true) membersOk += 1;
  return {
    n,
    enc: encName,
    value_bytes: value.length,
    payload_bytes: parsed.payloadLen,
    bits_per_item: Number(((parsed.payloadLen * 8) / n).toFixed(2)),
    param_F: parsed.paramA,
    param_second: parsed.paramB,
    digest: parsed.digest,
    analytic_eps:
      encName === 'gcs'
        ? Number(((parsed.n || n) / 2 ** parsed.paramA).toFixed(6))
        : Number((1 - Math.exp((-parsed.paramB * n) / (parsed.paramA * 8))) ** parsed.paramB, 6) && Number(((1 - Math.exp((-parsed.paramB * n) / (parsed.paramA * 8))) ** parsed.paramB).toFixed(6)),
    probes,
    measured_fp: fp,
    measured_fp_rate: Number((fp / probes).toFixed(5)),
    members_found: membersOk,
    decode_errors: misses,
    value_hex_head: bytesToHex(value.subarray(0, 24)),
    reads_at_mtu_185: Math.max(1, Math.ceil(value.length / 184)),
    reads_at_mtu_23: Math.max(1, Math.ceil(value.length / 22)),
  };
}

function summaryVectors() {
  const table = [16, 64, 128, 255].map((n) => measureSummary(n, 'gcs'));
  const bloomTable = [16, 64, 128, 255].map((n) => measureSummary(n, 'bloom'));

  const ids = ['alpha', 'bravo', 'charlie', 'delta'].map((label) => vectorId(`layout-${label}`));
  const value = buildSummary(ids, { enc: 1 });
  const parsed = parseSummary(value);
  const layout = {
    ids,
    value_hex: bytesToHex(value),
    header: {
      ver_enc: value[0],
      n: value[1],
      param_a_F: value[2],
      param_b_P: value[3],
      payload_len: value.readUInt16BE(4),
      digest: value.readUInt16BE(6),
    },
    total_bytes: parsed.totalBytes,
    digest_recomputed: summaryDigest(value),
    digest_matches: summaryMatchesDigest(value),
  };

  const membership = [];
  for (const label of ['alpha', 'bravo', 'charlie', 'delta']) {
    membership.push({ id_hex: vectorId(`layout-${label}`), label, expected: true });
  }
  // Two ids that the reference filter genuinely does not hold: recorded as the reference says,
  // so a port that disagrees on a false positive is still a port that disagrees.
  for (const label of ['not-present-1', 'not-present-2']) {
    const id = vectorId(label);
    membership.push({ id_hex: id, label, expected: summaryContains(value, id) });
  }

  // Torn read: a value whose digest no longer matches its payload.
  const torn = Buffer.from(value);
  torn[torn.length - 1] ^= 0xff;
  const tornParsed = parseSummary(torn);

  const bloomValue = buildSummary(ids, { enc: 2 });
  const bloomParsed = parseSummary(bloomValue);

  return {
    params_rule: 'F = clamp(ceil(log2(n / (1/512))), 8, 32); P = clamp(round(log2((2^F / n) * ln2)), 1, 24)',
    gcs_table: table,
    bloom_table: bloomTable,
    gcs_layout: layout,
    bloom_layout: {
      ids,
      value_hex: bytesToHex(bloomValue),
      header: { ver_enc: bloomValue[0], n: bloomValue[1], filter_bytes: bloomValue[2], k: bloomValue[3], payload_len: bloomValue.readUInt16BE(4), digest: bloomValue.readUInt16BE(6) },
      total_bytes: bloomParsed.totalBytes,
      membership: ids.map((id) => ({ id_hex: id, expected: summaryContains(bloomValue, id) })),
    },
    membership,
    empty: {
      value_hex: bytesToHex(buildSummary([], { enc: 1 })),
      contains: summaryContains(buildSummary([], { enc: 1 }), vectorId('alpha')),
    },
    parse_errors: [
      { id: 'short_header', hex: '10aabbcc', expected: parseSummary(Buffer.from('10aabbcc', 'hex')).reason },
      { id: 'unknown_version', hex: '20' + bytesToHex(value.subarray(1)), expected: parseSummary(Buffer.concat([Buffer.from([0x20]), value.subarray(1)])).reason },
      { id: 'bad_encoding', hex: '13' + bytesToHex(value.subarray(1)), expected: parseSummary(Buffer.concat([Buffer.from([0x13]), value.subarray(1)])).reason },
      { id: 'oversize', hex: bytesToHex(Buffer.concat([Buffer.from([0x11, 0x01, 0x11, 0x08]), Buffer.from([0x02, 0x00]), value.subarray(6, 8), Buffer.alloc(8)])), expected: 'oversize' },
      { id: 'n_without_payload', hex: bytesToHex(Buffer.concat([Buffer.from([0x11, 0x04, 0x11, 0x05]), Buffer.from([0x00, 0x00, 0x00, 0x00])])), expected: 'missing_payload' },
      { id: 'torn_digest', hex: bytesToHex(torn), expected_parse: tornParsed.ok, expected_digest_matches: summaryMatchesDigest(torn) },
    ],
    digest_rule: 'digest = first 2 bytes of SHA-256(value with bytes 6..7 zeroed); a mismatch means a torn read',
    item_budget: SESSION.summaryItemBudget,
    rebuild_sec: SESSION.summaryRebuildSec,
  };
}

/* ------------------------------------------------------------------------------------------------
 * §3 OUTBOX plan
 * ---------------------------------------------------------------------------------------------- */

function outboxVectors() {
  const local = 'a1a1a1a1a1a1a1a1';
  const peer = 'b2b2b2b2b2b2b2b2';
  const frames = [
    { msgId: vectorId('relayed-old'), type: 'MSG', srcId: 'c3c3c3c3c3c3c3c3', dstId: 'd4d4d4d4d4d4d4d4', hopCount: 1, maxHops: 2, hopTrace: [], sentTo: [], createdAt: 1000, origin: 'own' },
    { msgId: vectorId('direct-new'), type: 'MSG', srcId: local, dstId: peer, hopCount: 0, maxHops: 2, hopTrace: [], sentTo: [], createdAt: 2000, origin: 'own' },
    { msgId: vectorId('peer-sent-it'), type: 'MSG', srcId: peer, dstId: local, hopCount: 1, maxHops: 2, hopTrace: [], sentTo: [], createdAt: 1500, origin: 'relay' },
    { msgId: vectorId('broadcast'), type: 'BCAST', srcId: 'e5e5e5e5e5e5e5e5', dstId: 'ffffffffffffffff', hopCount: 1, maxHops: 2, hopTrace: [], sentTo: [], createdAt: 1200, origin: 'relay' },
    { msgId: vectorId('already-sent'), type: 'MSG', srcId: local, dstId: peer, hopCount: 0, maxHops: 2, hopTrace: [], sentTo: [peer], createdAt: 900, origin: 'own' },
    { msgId: vectorId('in-trace'), type: 'MSG', srcId: 'f6f6f6f6f6f6f6f6', dstId: 'd4d4d4d4d4d4d4d4', hopCount: 1, maxHops: 2, hopTrace: [peer], sentTo: [], createdAt: 800, origin: 'relay' },
    { msgId: vectorId('hop2-not-dst'), type: 'MSG', srcId: 'a7a7a7a7a7a7a7a7', dstId: 'd4d4d4d4d4d4d4d4', hopCount: 2, maxHops: 2, hopTrace: ['b8b8b8b8b8b8b8b8'], sentTo: [], createdAt: 700, origin: 'relay' },
    { msgId: vectorId('peer-has-it'), type: 'MSG', srcId: 'c9c9c9c9c9c9c9c9', dstId: 'd0d0d0d0d0d0d0d0', hopCount: 1, maxHops: 2, hopTrace: [], sentTo: [], createdAt: 1100, origin: 'relay' },
  ];
  const peerSummaryIds = [vectorId('peer-has-it')];
  const peerSummaryValue = buildSummary(peerSummaryIds, { enc: 1 });

  const cases = [];
  const run = (id, credit, summary) => {
    const plan = outboxPlan({ frames, peerUserId: peer, peerSummary: summary, credit });
    cases.push({
      id,
      credit,
      peer_summary_hex: summary === null ? null : bytesToHex(summary),
      expected: {
        mode: plan.mode,
        summary_used: plan.summaryUsed,
        send: plan.send,
        held: plan.held,
        credit_used: plan.creditUsed,
        credit_left: plan.creditLeft,
      },
    });
  };
  run('with_summary_credit_8', 8, peerSummaryValue);
  run('with_summary_credit_2_backpressure', 2, peerSummaryValue);
  run('no_summary_push_all', 8, null);
  run('torn_summary_falls_back_to_push_all', 8, (() => {
    const t = Buffer.from(peerSummaryValue);
    t[t.length - 1] ^= 0xff;
    return t;
  })());
  run('zero_credit_sends_nothing', 0, peerSummaryValue);

  const credit = [
    { granted: 0, may_send: 0, note: 'central asked for nothing this round' },
    { granted: 2, may_send: 2, note: 'backpressure window' },
    { granted: 16, may_send: 16, note: 'ceiling' },
    { granted: 250, may_send: SESSION.outboxMaxFramesPerGrant, note: 'clamped to outboxMaxFramesPerGrant' },
  ];

  return {
    frames,
    peer_user_id: peer,
    local_user_id: local,
    ordering_rule: 'dst first, then own before relayed, then newest created_at, then msg_id ascending',
    cases,
    credit_table: credit,
    inflight: [23, 185, 517].map((mtu) => ({ mtu, ...inflightBudget(mtu) })),
    arbiter: [
      { local: '1111111111111111', peer: '2222222222222222', expected: linkArbiter('1111111111111111', '2222222222222222') },
      { local: '3333333333333333', peer: '2222222222222222', expected: linkArbiter('3333333333333333', '2222222222222222') },
      { local: '2020202020202020', peer: '2020202020202021', expected: linkArbiter('2020202020202020', '2020202020202021') },
    ],
    max_frames_per_grant: SESSION.outboxMaxFramesPerGrant,
  };
}

/* ------------------------------------------------------------------------------------------------
 * §4 old-peer fallback
 * ---------------------------------------------------------------------------------------------- */

function fallbackVectors() {
  const cases = [
    {
      id: 'v13_peer_no_new_chars',
      characteristics: [SESSION.serviceUuid, SESSION.serviceUuid.replace('1a00', '1a01'), SESSION.serviceUuid.replace('1a00', '1a02')],
      expected: { mode: sessionMode([SESSION.serviceUuid.replace('1a00', '1a01'), SESSION.serviceUuid.replace('1a00', '1a02')]), writes: 'INBOX chunks only', reads: 'IDENTITY only', notify: 'none', new_bytes: 0 },
    },
    {
      id: 'v14_peer_both_chars',
      characteristics: [SESSION.summaryUuid, SESSION.outboxUuid],
      expected: { mode: sessionMode([SESSION.summaryUuid, SESSION.outboxUuid]), writes: 'INBOX + SUMMARY + CCCD', reads: 'IDENTITY + SUMMARY', notify: 'OUTBOX', new_bytes: 'SUMMARY value + OUTBOX frames' },
    },
    {
      id: 'half_v14_summary_only',
      characteristics: [SESSION.summaryUuid],
      expected: { mode: sessionMode([SESSION.summaryUuid]), reason: 'both characteristics are required; a lone SUMMARY is ignored' },
    },
    {
      id: 'half_v14_outbox_only',
      characteristics: [SESSION.outboxUuid],
      expected: { mode: sessionMode([SESSION.outboxUuid]), reason: 'a lone OUTBOX is ignored' },
    },
    {
      id: 'uppercase_uuids_from_a_platform_api',
      characteristics: [SESSION.summaryUuid.toUpperCase(), SESSION.outboxUuid.toUpperCase()],
      expected: { mode: sessionMode([SESSION.summaryUuid.toUpperCase(), SESSION.outboxUuid.toUpperCase()]), reason: 'UUID compare is case-insensitive' },
    },
  ];
  return {
    rule: 'mode is decided by service discovery alone; there is no handshake byte in v1.3 and none is added',
    cases,
    v13_wire_bytes_changed: 0,
  };
}

/* ------------------------------------------------------------------------------------------------
 * Numbers the spec quotes
 * ---------------------------------------------------------------------------------------------- */

function specNumbers(summary) {
  const gcs255 = summary.gcs_table.find((r) => r.n === 255);
  const gcs64 = summary.gcs_table.find((r) => r.n === 64);
  return {
    summary_value_bytes_n64: gcs64.value_bytes,
    summary_value_bytes_n255: gcs255.value_bytes,
    summary_reads_mtu185_n255: gcs255.reads_at_mtu_185,
    summary_bits_per_item_n255: gcs255.bits_per_item,
    measured_fp_n255: gcs255.measured_fp_rate,
    bloom_value_bytes_n255: summary.bloom_table.find((r) => r.n === 255).value_bytes,
    bloom_measured_fp_n255: summary.bloom_table.find((r) => r.n === 255).measured_fp_rate,
    token_epoch_sec: SESSION.tokenEpochSec,
    token_space: 2 ** (SESSION.tokenBytes * 8),
  };
}

/* ------------------------------------------------------------------------------------------------
 * Build
 * ---------------------------------------------------------------------------------------------- */

export function buildVectors() {
  const generatedAt = '2026-12-13T00:00:00Z'; // fixed: a timestamp must not churn the file
  const advert = advertVectors();
  const summary = summaryVectors();
  return {
    spec: 'TE-2 v1.4-session (docs/spec/v1.4-session.md)',
    task: '055fdf99',
    generated_at: generatedAt,
    generated_by: 'node core/session/gen_session.mjs',
    checked_by: 'node tools/check_vectors.mjs && node --test core/session/session.test.mjs',
    replayed_by: 'iOS SessionWire.swift and Android SessionWire.kt MUST reproduce every value below byte for byte',
    constants: {
      service_uuid: SESSION.serviceUuid,
      summary_uuid: SESSION.summaryUuid,
      outbox_uuid: SESSION.outboxUuid,
      cccd_uuid: SESSION.cccdUuid,
      token_epoch_sec: SESSION.tokenEpochSec,
      token_bytes: SESSION.tokenBytes,
      advert_payload_bytes: SESSION.advertPayloadBytes,
      advert_flags: ADVERT_FLAGS,
      summary_header_bytes: SESSION.summaryHeaderBytes,
      summary_max_items: SESSION.summaryMaxItems,
      summary_target_eps: SESSION.summaryTargetEps,
      outbox_max_frames_per_grant: SESSION.outboxMaxFramesPerGrant,
      outbox_default_credit: SESSION.outboxDefaultCredit,
      outbox_max_inflight_per_mtu: SESSION.outboxMaxInflightPerMtu,
      modes: SESSION.modes,
    },
    advert,
    summary,
    outbox: outboxVectors(),
    fallback: fallbackVectors(),
    spec_numbers: specNumbers(summary),
  };
}

function main() {
  const check = process.argv.includes('--check');
  const text = enc(buildVectors());
  if (check) {
    const current = fs.existsSync(VECTORS_PATH) ? fs.readFileSync(VECTORS_PATH, 'utf8') : '';
    if (current !== text) {
      console.error(`session_vectors.json is stale; run node core/session/gen_session.mjs`);
      process.exit(1);
    }
    console.log('session_vectors.json is current');
    return;
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, text);
  console.log(`wrote ${path.relative(process.cwd(), VECTORS_PATH)}`);
}

if (import.meta.url === `file://${process.argv[1]}`) main();
