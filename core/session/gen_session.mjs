#!/usr/bin/env node
/**
 * TE-2 fixture generator (BLE-SPEC v1.5). Writes core/session/traces/session_vectors.json.
 * `node core/session/gen_session.mjs --check` verifies the committed file is current.
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  SESSION_CONSTANTS,
  advertisementPayload,
  buildSummary,
  decodeAdvertisementPayload,
  decodeLocalName,
  epochFor,
  localNameFor,
  parseSummary,
  summaryContains,
  testMsgId,
  tokenFor,
  tokenAcceptsEpoch,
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

function tokenVectors() {
  const out = [];
  const epochs = [
    1797075000, // current epoch
    1797075899, // last second of the epoch
    1797075900, // next boundary
    1797076799,
  ];
  for (const [i, userId] of USER_IDS.entries()) {
    for (const unixSec of epochs) {
      out.push({
        id: `token-${i + 1}-${unixSec}`,
        user_id: userId,
        unix_sec: unixSec,
        epoch: epochFor(unixSec),
        token: tokenFor(userId, unixSec),
      });
    }
  }
  return out;
}

function adVectors() {
  const out = [];
  const flagsList = [
    {},
    { hasWork: true },
    { wantsPull: true },
    { hasWork: true, wantsPull: true },
    { isPost: true },
    { hasWork: true, wantsPull: true, isPost: true },
  ];
  for (const [i, flags] of flagsList.entries()) {
    const userId = USER_IDS[i % USER_IDS.length];
    const unixSec = 1797076000 + i * 17;
    const payload = advertisementPayload(userId, unixSec, flags);
    out.push({
      id: `ad-${i + 1}`,
      user_id: userId,
      unix_sec: unixSec,
      flags,
      payload_hex: payload.toString('hex'),
      decoded: decodeAdvertisementPayload(payload),
      local_name: localNameFor(userId, unixSec, flags),
      local_decoded: decodeLocalName(localNameFor(userId, unixSec, flags)),
    });
  }
  return out;
}

function summaryVectors() {
  const specs = [
    { id: 'summary-empty', owner: USER_IDS[0], salt: '00000000', bits: 10, k: 4, count: 0 },
    { id: 'summary-one', owner: USER_IDS[1], salt: '01020304', bits: 10, k: 4, count: 1 },
    { id: 'summary-five', owner: USER_IDS[2], salt: 'deadbeef', bits: 10, k: 4, count: 5 },
    { id: 'summary-100', owner: USER_IDS[3], salt: 'cafebabe', bits: 10, k: 4, count: 100 },
    { id: 'summary-500-8bit', owner: USER_IDS[4], salt: '12345678', bits: 8, k: 3, count: 500 },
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

export function buildVectors() {
  const tokens = tokenVectors();
  const summaries = summaryVectors();
  return {
    spec: 'TE-2 / BLE-SPEC v1.5',
    constants: {
      token_epoch_sec: SESSION_CONSTANTS.tokenEpochSec,
      token_bytes: SESSION_CONSTANTS.tokenBytes,
      token_domain: SESSION_CONSTANTS.tokenDomain,
      summary_domain: SESSION_CONSTANTS.summaryDomain,
      summary_version: SESSION_CONSTANTS.summaryVersion,
      summary_default_bits_per_id: SESSION_CONSTANTS.summaryDefaultBitsPerId,
      summary_default_hash_count: SESSION_CONSTANTS.summaryDefaultHashCount,
      summary_max_ids: SESSION_CONSTANTS.summaryMaxIds,
      summary_max_filter_bytes: SESSION_CONSTANTS.summaryMaxFilterBytes,
      ad_flags: SESSION_CONSTANTS.adFlags,
      ad_reserved_mask: SESSION_CONSTANTS.adReservedMask,
      local_name_prefix: SESSION_CONSTANTS.localNamePrefix,
    },
    token_vectors: tokens,
    token_acceptance: tokens.slice(0, 2).map((v) => ({
      id: `accept-${v.id}`,
      user_id: v.user_id,
      unix_sec: v.unix_sec,
      current: tokenAcceptsEpoch(v.token, v.user_id, v.unix_sec),
      previous: tokenAcceptsEpoch(v.token, v.user_id, v.unix_sec + SESSION_CONSTANTS.tokenEpochSec),
      next: tokenAcceptsEpoch(v.token, v.user_id, v.unix_sec - SESSION_CONSTANTS.tokenEpochSec),
      two_epochs_away: tokenAcceptsEpoch(
        v.token,
        v.user_id,
        v.unix_sec + 2 * SESSION_CONSTANTS.tokenEpochSec,
      ),
    })),
    advertisement_vectors: adVectors(),
    summary_vectors: summaries,
    summary_membership: membershipVectors(summaries),
    summary_parse_errors: [
      { id: 'too-short', value_hex: '00' },
      { id: 'bad-version', value_hex: '02' + '01'.repeat(19) },
      { id: 'bad-owner-flag', value_hex: '0102' + '00'.repeat(18) },
      { id: 'filter-len-mismatch', value_hex: '01010a04000000000000000000000000000000' + '0000' },
    ],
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
        id: 'invalid-token',
        condition: 'token malformed, unknown mapping, or reserved flag bits set',
        behavior: 'ignore the hint and read IDENTITY; never drop a peer because a token is missing.',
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

if (import.meta.url === `file://${process.argv[1]}`) main();
