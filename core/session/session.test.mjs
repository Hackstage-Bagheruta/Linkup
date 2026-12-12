import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  SESSION_CONSTANTS,
  advertisementPayload,
  buildSummary,
  decodeAdvertisementPayload,
  decodeLocalName,
  filterBytesFor,
  localNameFor,
  parseSummary,
  summaryContains,
  testMsgId,
  tokenAcceptsEpoch,
  tokenFor,
} from './session.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(
  fs.readFileSync(path.resolve(__dirname, './traces/session_vectors.json'), 'utf8'),
);

test('constants match the shared vectors', () => {
  const c = vectors.constants;
  assert.equal(c.token_epoch_sec, SESSION_CONSTANTS.tokenEpochSec);
  assert.equal(c.token_bytes, SESSION_CONSTANTS.tokenBytes);
  assert.equal(c.token_domain, SESSION_CONSTANTS.tokenDomain);
  assert.equal(c.summary_domain, SESSION_CONSTANTS.summaryDomain);
  assert.equal(c.summary_default_bits_per_id, SESSION_CONSTANTS.summaryDefaultBitsPerId);
  assert.equal(c.summary_default_hash_count, SESSION_CONSTANTS.summaryDefaultHashCount);
  assert.equal(c.summary_max_ids, SESSION_CONSTANTS.summaryMaxIds);
  assert.equal(c.summary_max_filter_bytes, SESSION_CONSTANTS.summaryMaxFilterBytes);
  assert.equal(c.local_name_prefix, SESSION_CONSTANTS.localNamePrefix);
});

test('rotating token vectors and ±1 epoch acceptance', () => {
  for (const v of vectors.token_vectors) {
    assert.equal(tokenFor(v.user_id, v.unix_sec), v.token, v.id);
  }
  for (const v of vectors.token_acceptance) {
    assert.equal(v.current, true, v.id);
    assert.equal(v.previous, true, v.id);
    assert.equal(v.next, true, v.id);
    assert.equal(v.two_epochs_away, false, v.id);
  }
  assert.equal(tokenAcceptsEpoch('000000000000', vectors.token_vectors[0].user_id, vectors.token_vectors[0].unix_sec), false);
});

test('Android advertisement payload and iOS local name round-trip', () => {
  for (const v of vectors.advertisement_vectors) {
    const payload = advertisementPayload(v.user_id, v.unix_sec, v.flags);
    assert.equal(payload.toString('hex'), v.payload_hex, v.id);
    assert.deepEqual(decodeAdvertisementPayload(payload), v.decoded, v.id);
    assert.equal(localNameFor(v.user_id, v.unix_sec, v.flags), v.local_name, v.id);
    assert.deepEqual(decodeLocalName(v.local_name), v.local_decoded, v.id);
  }
  // Reserved flag bits must make the hint unusable, never silently accepted.
  const bad = advertisementPayload(vectors.advertisement_vectors[0].user_id, 1797076000, { hasWork: true });
  bad[6] |= 0x80;
  assert.equal(decodeAdvertisementPayload(bad), null);
});

test('summary vectors are byte-exact and contain every advertised msg_id', () => {
  for (const v of vectors.summary_vectors) {
    const msgIds = v.msg_ids;
    const value = buildSummary(v.owner_id, msgIds, {
      bitsPerId: v.bits_per_id,
      hashCount: v.hash_count,
      salt: v.salt,
    });
    assert.equal(value.toString('hex'), v.value_hex, v.id);
    const parsed = parseSummary(value);
    assert.ok(parsed, v.id);
    assert.equal(parsed.ownerId, v.owner_id, v.id);
    assert.equal(parsed.filterLen, v.filter_len, v.id);
    assert.equal(parsed.idCount, msgIds.length, v.id);
    for (const id of msgIds) assert.equal(summaryContains(parsed, id), true, `${v.id}:${id}`);
  }
});

test('summary membership vectors match the generator', () => {
  const byId = new Map(vectors.summary_vectors.map((v) => [v.id, parseSummary(Buffer.from(v.value_hex, 'hex'))]));
  for (const v of vectors.summary_membership) {
    assert.equal(summaryContains(byId.get(v.summary_id), v.msg_id), v.member, v.id);
  }
});

test('empty summary contains nothing and malformed summaries are rejected', () => {
  const empty = parseSummary(buildSummary('a1a1a1a1a1a1a1a1', [], { salt: '00000000' }));
  assert.ok(empty);
  assert.equal(empty.idCount, 0);
  assert.equal(summaryContains(empty, testMsgId(1)), false);
  for (const v of vectors.summary_parse_errors) {
    assert.equal(parseSummary(Buffer.from(v.value_hex, 'hex')), null, v.id);
  }
});

test('false-positive rate stays low and missing ids are never false negatives', () => {
  const ids = Array.from({ length: 100 }, (_, i) => testMsgId(i + 1));
  const value = buildSummary('b2b2b2b2b2b2b2b2', ids, {
    bitsPerId: 10,
    hashCount: 4,
    salt: 'cafebabe',
  });
  const parsed = parseSummary(value);
  for (const id of ids) assert.equal(summaryContains(parsed, id), true, id);
  let positives = 0;
  const probes = 5000;
  for (let i = 0; i < probes; i += 1) {
    if (summaryContains(parsed, testMsgId(100000 + i))) positives += 1;
  }
  assert.ok(positives / probes < 0.05, `false-positive rate ${positives}/${probes}`);
  assert.ok(value.length <= SESSION_CONSTANTS.summaryMaxFilterBytes + 20);
});

test('maximum summary size stays within the documented bound', () => {
  const bytes = filterBytesFor(SESSION_CONSTANTS.summaryMaxIds, 10);
  assert.equal(bytes, 5120);
  const ids = Array.from({ length: SESSION_CONSTANTS.summaryMaxIds }, (_, i) => testMsgId(i + 1));
  const value = buildSummary('c3c3c3c3c3c3c3c3', ids, { salt: '12345678' });
  assert.ok(value.length <= SESSION_CONSTANTS.summaryMaxFilterBytes + 20);
  const parsed = parseSummary(value);
  assert.equal(parsed.idCount, SESSION_CONSTANTS.summaryMaxIds);
  assert.equal(summaryContains(parsed, testMsgId(1)), true);
});

test('buildSummary validates inputs instead of emitting an ambiguous filter', () => {
  assert.throws(() => buildSummary('not-hex', []), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', [], { bitsPerId: 7 }), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', [], { hashCount: 0 }), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', ['00']), RangeError);
});
