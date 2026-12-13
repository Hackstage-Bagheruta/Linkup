#!/usr/bin/env node
/**
 * TE-2 fixture generator (BLE-SPEC v1.5, review r2). Writes core/session/traces/session_vectors.json.
 * `node core/session/gen_session.mjs --check` verifies the committed file is current.
 *
 * Review r2 changes: 512-byte ATT cap (B1), content-derived summary_tag (B2), CSPRNG token + learned
 * cache instead of a user_id-derived token (B3), and an unsigned-high-h2 hash vector (m4).
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  SESSION_CONSTANTS,
  TokenCache,
  TokenRing,
  advertisementPayload,
  buildSummary,
  decodeAdvertisementPayload,
  decodeLocalName,
  epochFor,
  filterBytesFor,
  localNameFor,
  parseSummary,
  summaryContains,
  summaryHash,
  summaryTagFor,
  testMsgId,
} from './session.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const VECTORS_PATH = path.resolve(__dirname, './traces/session_vectors.json');

const USER_IDS = [
  'a1a1a1a1a1a1a1a1',
  'b2b2b2b2b2b2b2b2',
  'c3c3c3c3c3c3c3c3',
  'd4d4d4d4d4d4d4d4',
  'e5e5e5e5e5e5e5e5',
];
const BASE_SEC = 1797075000; // exactly epoch 1996750

function ringFor(index) {
  let n = 0;
  const seed = 0x11 + index;
  const rng = () => Buffer.from([seed, seed, seed, seed, seed, n++ & 0xff]);
  return new TokenRing(USER_IDS[index], { rng });
}

function tokenVectors() {
  const out = [];
  const seconds = [BASE_SEC, BASE_SEC + 899, BASE_SEC + 900, BASE_SEC + 1799];
  for (const [i, userId] of USER_IDS.entries()) {
    const ring = ringFor(i);
    for (const unixSec of seconds) {
      out.push({
        id: `token-${i + 1}-${unixSec}`,
        user_id: userId,
        unix_sec: unixSec,
        epoch: epochFor(unixSec),
        token: ring.tokenFor(unixSec),
      });
    }
  }
  return out;
}

function tokenAcceptanceVectors() {
  const out = [];
  for (const i of [0, 1]) {
    const ring = ringFor(i);
    const nowSec = BASE_SEC + 1800; // epoch e0 + 2
    const epochs = [-1, 0, 1, 2].map((delta) => ({ delta, unixSec: nowSec + delta * SESSION_CONSTANTS.tokenEpochSec }));
    const learned = epochs
      .filter((e) => e.delta >= -1 && e.delta <= 1)
      .map((e) => ({
        epoch: epochFor(e.unixSec),
        token: ring.tokenFor(e.unixSec),
      }));
    const cache = new TokenCache();
    for (const entry of learned) cache.learn(USER_IDS[i], entry.token, entry.epoch * SESSION_CONSTANTS.tokenEpochSec);
    const future = epochs.find((e) => e.delta === 2);
    const cases = [
      ...learned.map((entry, index) => ({
        case: `epoch-offset-${index - 1}`,
        token: entry.token,
        accepted: cache.accepts(USER_IDS[i], entry.token, nowSec),
      })),
      { case: 'epoch+2', token: ring.tokenFor(future.unixSec), accepted: cache.accepts(USER_IDS[i], ring.tokenFor(future.unixSec), nowSec) },
      { case: 'unknown', token: 'ffffffffffff', accepted: cache.accepts(USER_IDS[i], 'ffffffffffff', nowSec) },
    ];
    out.push({
      id: `accept-${i + 1}`,
      user_id: USER_IDS[i],
      unix_sec: nowSec,
      learned,
      cases,
      reverse_lookups: learned.map((entry) => ({
        token: entry.token,
        unix_sec: nowSec,
        user_id: cache.userForToken(entry.token, nowSec),
      })),
    });
  }
  return out;
}

function adVectors() {
  const out = [];
  const token = ringFor(0).tokenFor(BASE_SEC);
  const emptySummary = buildSummary(USER_IDS[0], [], { salt: '00000000' });
  const fiveIds = Array.from({ length: 5 }, (_, i) => testMsgId(i + 1));
  const fiveSummary = buildSummary(USER_IDS[0], fiveIds, { salt: 'deadbeef' });
  const flagsList = [
    { flags: {}, summary: null },
    { flags: { hasWork: true }, summary: emptySummary },
    { flags: { wantsPull: true }, summary: fiveSummary },
    { flags: { hasWork: true, wantsPull: true }, summary: fiveSummary },
    { flags: { isPost: true }, summary: emptySummary },
    { flags: { hasWork: true, wantsPull: true, isPost: true }, summary: null },
  ];
  for (const [i, entry] of flagsList.entries()) {
    const payload = advertisementPayload(token, entry.flags, entry.summary);
    out.push({
      id: `ad-${i + 1}`,
      unix_sec: BASE_SEC + i * 17,
      token,
      flags: entry.flags,
      summary_hex: entry.summary ? entry.summary.toString('hex') : null,
      summary_tag: summaryTagFor(entry.summary).toString('hex'),
      payload_hex: payload.toString('hex'),
      decoded: decodeAdvertisementPayload(payload),
      local_name: localNameFor(token, entry.flags),
      local_decoded: decodeLocalName(localNameFor(token, entry.flags)),
    });
  }
  // Tags must change when the SUMMARY content changes, even with the same token and flags (B2).
  out.push({
    id: 'tag-changes-with-content',
    token,
    flags: { hasWork: true },
    tags: [emptySummary, fiveSummary].map((value) => summaryTagFor(value).toString('hex')),
  });
  return out;
}

function hashVectors() {
  const salt = 'cafebabe';
  const found = [];
  for (let index = 1; index <= 5000 && found.length < 2; index += 1) {
    const id = testMsgId(index);
    const { h1, h2 } = summaryHash(Buffer.from(salt, 'hex'), Buffer.from(id, 'hex'));
    if (h2 >= 0x80000000) found.push({ msg_id: id, h1, h2 });
  }
  return found.map((entry, i) => ({
    id: `hash-high-h2-${i + 1}`,
    salt,
    msg_id: entry.msg_id,
    h1: entry.h1,
    h2: entry.h2,
    h2_unsigned: entry.h2,
    bits: [0, 1, 2, 3].map((k) => {
      const m = SESSION_CONSTANTS.summaryMaxFilterBytes * 8;
      return Number((BigInt(entry.h1) + BigInt(k) * BigInt(entry.h2)) % BigInt(m));
    }),
  }));
}

function summaryVectors() {
  const specs = [
    { id: 'summary-empty', owner: USER_IDS[0], salt: '00000000', bits: 10, k: 4, count: 0 },
    { id: 'summary-one', owner: USER_IDS[1], salt: '01020304', bits: 10, k: 4, count: 1 },
    { id: 'summary-five', owner: USER_IDS[2], salt: 'deadbeef', bits: 10, k: 4, count: 5 },
    { id: 'summary-100', owner: USER_IDS[3], salt: 'cafebabe', bits: 10, k: 4, count: 100 },
    { id: 'summary-cap-10bit', owner: USER_IDS[4], salt: '12345678', bits: 10, k: 4, count: 393 },
    { id: 'summary-490-8bit', owner: USER_IDS[0], salt: '89abcdef', bits: 8, k: 3, count: 490 },
  ];
  return specs.map((spec) => {
    const msgIds = Array.from({ length: spec.count }, (_, i) => testMsgId(i + 1));
    const value = buildSummary(spec.owner, msgIds, {
      bitsPerId: spec.bits,
      hashCount: spec.k,
      salt: spec.salt,
    });
    const parsed = parseSummary(value);
    return {
      id: spec.id,
      owner_id: spec.owner,
      salt: spec.salt,
      bits_per_id: spec.bits,
      hash_count: spec.k,
      msg_ids: msgIds,
      filter_len: parsed.filterLen,
      value_len: value.length,
      value_hex: value.toString('hex'),
      membership: msgIds.map((id) => ({ msg_id: id, member: summaryContains(parsed, id) })),
    };
  });
}

function membershipVectors(summaries) {
  const five = summaries.find((s) => s.id === 'summary-five');
  const value = Buffer.from(five.value_hex, 'hex');
  const parsed = parseSummary(value);
  const out = [];
  for (const index of [1000, 1001, 1002, 2000]) {
    const id = testMsgId(index);
    out.push({
      id: `non-member-${index}`,
      summary_id: five.id,
      msg_id: id,
      member: summaryContains(parsed, id),
    });
  }
  return out;
}

function parseErrorVectors() {
  const tooLong = Buffer.alloc(SESSION_CONSTANTS.summaryHeaderBytes + 493);
  tooLong[0] = SESSION_CONSTANTS.summaryVersion;
  tooLong[1] = 0x01;
  tooLong[2] = 10;
  tooLong[3] = 4;
  tooLong.writeUInt16BE(1, 4);
  tooLong.writeUInt16BE(493, 6);
  return [
    { id: 'too-short', value_hex: '00' },
    { id: 'bad-version', value_hex: '02' + '01'.repeat(19) },
    { id: 'bad-owner-flag', value_hex: '0102' + '00'.repeat(18) },
    { id: 'filter-len-mismatch', value_hex: '01010a04000000000000000000000000000000' + '0000' },
    { id: 'filter-over-492', value_hex: tooLong.toString('hex') },
  ];
}

export function buildVectors() {
  const tokens = tokenVectors();
  const summaries = summaryVectors();
  return {
    spec: 'TE-2 / BLE-SPEC v1.5 (review r2)',
    constants: {
      token_epoch_sec: SESSION_CONSTANTS.tokenEpochSec,
      token_bytes: SESSION_CONSTANTS.tokenBytes,
      summary_domain: SESSION_CONSTANTS.summaryDomain,
      summary_version: SESSION_CONSTANTS.summaryVersion,
      summary_default_bits_per_id: SESSION_CONSTANTS.summaryDefaultBitsPerId,
      summary_default_hash_count: SESSION_CONSTANTS.summaryDefaultHashCount,
      summary_max_ids: SESSION_CONSTANTS.summaryMaxIds,
      summary_max_value_bytes: SESSION_CONSTANTS.summaryMaxValueBytes,
      summary_max_filter_bytes: SESSION_CONSTANTS.summaryMaxFilterBytes,
      summary_chunk_header_bytes: SESSION_CONSTANTS.summaryChunkHeaderBytes,
      summary_chunk_timeout_ms: SESSION_CONSTANTS.summaryChunkTimeoutMs,
      ad_flags: SESSION_CONSTANTS.adFlags,
      ad_reserved_mask: SESSION_CONSTANTS.adReservedMask,
      local_name_prefix: SESSION_CONSTANTS.localNamePrefix,
    },
    token_vectors: tokens,
    token_acceptance: tokenAcceptanceVectors(),
    advertisement_vectors: adVectors(),
    hash_vectors: hashVectors(),
    summary_vectors: summaries,
    summary_membership: membershipVectors(summaries),
    summary_parse_errors: parseErrorVectors(),
    fallback: [
      {
        id: 'old-peer-no-summary',
        condition: 'SUMMARY characteristic absent',
        behavior: 'central pushes eligible frames through INBOX; no OUTBOX notifications; v1.3 behaviour.',
      },
      {
        id: 'old-peer-no-outbox',
        condition: 'OUTBOX characteristic or CCCD absent',
        behavior: 'SUMMARY read/write may be ignored; central never waits for notifications.',
      },
      {
        id: 'unknown-token',
        condition: 'token malformed, unknown, reserved flag bits set, or learned for an epoch > 1 away',
        behavior: 'ignore the hint and read IDENTITY; never drop a peer because a token is missing or unknown.',
      },
      {
        id: 'false-positive-summary',
        condition: 'peer SUMMARY claims a relayed msg_id it does not hold',
        behavior: 'only non-dst relay copies may be skipped; dst-direct MSG/RECEIPT are still pushed. Retry on a later connection with a fresh SUMMARY.',
      },
    ],
  };
}

function main() {
  const args = process.argv.slice(2);
  const doc = buildVectors();
  const text = `${JSON.stringify(doc, null, 2)}\n`;
  if (args.includes('--check')) {
    if (!fs.existsSync(VECTORS_PATH)) {
      console.error(`${VECTORS_PATH} missing; run node core/session/gen_session.mjs`);
      process.exit(1);
    }
    const current = fs.readFileSync(VECTORS_PATH, 'utf8');
    if (current !== text) {
      console.error('session_vectors.json is stale; run node core/session/gen_session.mjs');
      process.exit(1);
    }
    console.log('session_vectors.json up to date');
    return;
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, text);
  console.log(`wrote ${VECTORS_PATH}`);
}

// fileURLToPath, not a `file://` string compare: a checkout path with spaces is %20-encoded in import.meta.url,
// so the compare never matched and main() never ran — the generator neither wrote nor checked anything on such
// a path, and a stale session_vectors.json passed `--check` silently (same defect as core/uwb/gen_uwb.mjs, b834e90).
if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) main();
