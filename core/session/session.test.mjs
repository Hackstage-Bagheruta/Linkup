import test from 'node:test';
import assert from 'node:assert/strict';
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
  SummaryAssembler,
  summaryContains,
  summaryFragments,
  summaryHash,
  summaryTagFor,
  testMsgId,
} from './session.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.resolve(__dirname, './traces/session_vectors.json'), 'utf8'));

test('constants match the shared vectors and the 512-byte ATT cap', () => {
  const c = vectors.constants;
  assert.equal(c.token_epoch_sec, SESSION_CONSTANTS.tokenEpochSec);
  assert.equal(c.token_bytes, SESSION_CONSTANTS.tokenBytes);
  assert.equal(c.summary_domain, SESSION_CONSTANTS.summaryDomain);
  assert.equal(c.summary_default_bits_per_id, SESSION_CONSTANTS.summaryDefaultBitsPerId);
  assert.equal(c.summary_default_hash_count, SESSION_CONSTANTS.summaryDefaultHashCount);
  assert.equal(c.summary_max_ids, SESSION_CONSTANTS.summaryMaxIds);
  assert.equal(c.summary_max_value_bytes, 512);
  assert.equal(c.summary_max_filter_bytes, 492);
  assert.equal(c.summary_fragment_magic, 0xf1);
  assert.equal(c.summary_fragment_header_bytes, 6);
  assert.equal(c.summary_fragment_timeout_ms, 5000);
  assert.equal(c.ad_reserved_mask, SESSION_CONSTANTS.adReservedMask);
  assert.equal(c.local_name_prefix, SESSION_CONSTANTS.localNamePrefix);
  assert.equal(SESSION_CONSTANTS.summaryHeaderBytes + SESSION_CONSTANTS.summaryMaxFilterBytes, 512);
});

test('token ring rotates per 15-min epoch and is CSPRNG-backed, not user_id-derived', () => {
  const rings = new Map();
  for (const v of vectors.token_vectors) {
    if (!rings.has(v.user_id)) {
      const index = vectors.token_vectors.findIndex((x) => x.user_id === v.user_id) / 4;
      let n = 0;
      const seed = 0x11 + index;
      rings.set(v.user_id, new TokenRing(v.user_id, { rng: () => Buffer.from([seed, seed, seed, seed, seed, n++ & 0xff]) }));
    }
    const token = rings.get(v.user_id).tokenFor(v.unix_sec);
    assert.equal(token, v.token, v.id);
    assert.match(token, /^[0-9a-f]{12}$/);
    assert.equal(epochFor(v.unix_sec), v.epoch, v.id);
  }
  const [first, second] = vectors.token_vectors;
  assert.equal(first.token, second.token, 'same epoch must reuse the token');
  assert.notEqual(second.token, vectors.token_vectors[2].token, 'next epoch must rotate');
  // Two phones with independent CSPRNGs must not produce the same token sequence.
  const a = new TokenRing('a1a1a1a1a1a1a1a1', { rng: () => Buffer.from('000000000001', 'hex') });
  const b = new TokenRing('a1a1a1a1a1a1a1a1', { rng: () => Buffer.from('000000000002', 'hex') });
  assert.notEqual(a.tokenFor(1797075000), b.tokenFor(1797075000));
  assert.throws(() => new TokenRing('nope'), RangeError);
});

test('learned token cache accepts current/previous/next epoch and rejects others', () => {
  for (const v of vectors.token_acceptance) {
    assert.equal(v.learned.length, 3, v.id);
    for (const c of v.cases) {
      const expected = c.case.startsWith('epoch-offset-');
      assert.equal(c.accepted, expected, `${v.id}:${c.case}`);
    }
    for (const lookup of v.reverse_lookups) {
      assert.equal(lookup.user_id, v.user_id, `${v.id}:${lookup.token}`);
    }
    const cache = new TokenCache();
    const userId = v.user_id;
    for (const entry of v.learned) cache.learn(userId, entry.token, entry.epoch * SESSION_CONSTANTS.tokenEpochSec);
    for (const c of v.cases) {
      assert.equal(cache.accepts(userId, c.token, v.unix_sec), c.accepted, `${v.id}:${c.case}`);
    }
    assert.equal(cache.accepts('ffffffffffffffff', v.learned[0].token, v.unix_sec), false);
    assert.equal(cache.userForToken('ffffffffffff', v.unix_sec), null);
  }
});

test('advertisement payload carries the token, flags and a content-derived summary_tag', () => {
  for (const v of vectors.advertisement_vectors) {
    if (!v.payload_hex) continue;
    const summary = v.summary_hex ? Buffer.from(v.summary_hex, 'hex') : null;
    const payload = advertisementPayload(v.token, v.flags, summary);
    assert.equal(payload.length, 9, v.id);
    assert.equal(payload.toString('hex'), v.payload_hex, v.id);
    assert.deepEqual(decodeAdvertisementPayload(payload), v.decoded, v.id);
    assert.equal(summaryTagFor(summary).toString('hex'), v.summary_tag, v.id);
    assert.equal(localNameFor(v.token, v.flags), v.local_name, v.id);
    assert.deepEqual(decodeLocalName(v.local_name), v.local_decoded, v.id);
  }
  const tagVector = vectors.advertisement_vectors.find((v) => v.id === 'tag-changes-with-content');
  assert.equal(tagVector.tags[0], summaryTagFor(buildSummary('a1a1a1a1a1a1a1a1', [], { salt: '00000000' })).toString('hex'));
  assert.equal(tagVector.tags[1], summaryTagFor(buildSummary('a1a1a1a1a1a1a1a1', [testMsgId(1), testMsgId(2), testMsgId(3), testMsgId(4), testMsgId(5)], { salt: 'deadbeef' })).toString('hex'));
  assert.notEqual(tagVector.tags[0], tagVector.tags[1], 'same token+flags, changed SUMMARY -> changed tag');
  assert.equal(summaryTagFor(null).toString('hex'), '0000');

  const reserved = advertisementPayload(vectors.advertisement_vectors[0].token, { hasWork: true }, null);
  reserved[6] |= 0x80;
  assert.equal(decodeAdvertisementPayload(reserved), null);
});

test('Bloom hash vectors use unsigned h2, including h2 >= 2^31', () => {
  assert.ok(vectors.hash_vectors.length >= 1);
  for (const v of vectors.hash_vectors) {
    const { h1, h2 } = summaryHash(Buffer.from(v.salt, 'hex'), Buffer.from(v.msg_id, 'hex'));
    assert.equal(h1, v.h1, v.id);
    assert.equal(h2, v.h2, v.id);
    assert.ok(h2 >= 0x80000000, `${v.id} should exercise the unsigned-high-h2 path`);
    assert.ok(h2 <= 0xffffffff, v.id);
    const m = SESSION_CONSTANTS.summaryMaxFilterBytes * 8;
    for (const [k, bit] of v.bits.entries()) {
      const expected = Number((BigInt(v.h1) + BigInt(k) * BigInt(v.h2)) % BigInt(m));
      assert.equal(bit, expected, `${v.id}:k${k}`);
      assert.ok(bit >= 0 && bit < m, `${v.id}:k${k}`);
    }
  }
});

test('summary vectors are byte-exact and contain every advertised msg_id', () => {
  for (const v of vectors.summary_vectors) {
    const value = buildSummary(v.owner_id, v.msg_ids, {
      bitsPerId: v.bits_per_id,
      hashCount: v.hash_count,
      salt: v.salt,
    });
    assert.equal(value.toString('hex'), v.value_hex, v.id);
    assert.ok(value.length <= 512, `${v.id} exceeds the ATT value cap`);
    const parsed = parseSummary(value);
    assert.ok(parsed, v.id);
    assert.equal(parsed.ownerId, v.owner_id, v.id);
    assert.equal(parsed.filterLen, v.filter_len, v.id);
    assert.equal(value.length, 20 + v.filter_len, v.id);
    assert.equal(parsed.idCount, v.msg_ids.length, v.id);
    for (const id of v.msg_ids) assert.equal(summaryContains(parsed, id), true, `${v.id}:${id}`);
  }
  const cap = vectors.summary_vectors.find((v) => v.id === 'summary-cap-10bit');
  assert.equal(cap.filter_len, 492);
  assert.equal(cap.value_len, 512);
});

test('summary membership vectors match the generator', () => {
  const byId = new Map(vectors.summary_vectors.map((v) => [v.id, parseSummary(Buffer.from(v.value_hex, 'hex'))]));
  for (const v of vectors.summary_membership) {
    assert.equal(summaryContains(byId.get(v.summary_id), v.msg_id), v.member, v.id);
  }
});

test('empty summary contains nothing and malformed or oversized summaries are rejected', () => {
  const empty = parseSummary(buildSummary('a1a1a1a1a1a1a1a1', [], { salt: '00000000' }));
  assert.ok(empty);
  assert.equal(empty.idCount, 0);
  assert.equal(empty.filterLen, 0);
  assert.equal(summaryContains(empty, testMsgId(1)), false);
  for (const v of vectors.summary_parse_errors) {
    assert.equal(parseSummary(Buffer.from(v.value_hex, 'hex')), null, v.id);
  }
  assert.throws(() => filterBytesFor(394, 10), RangeError);
  assert.throws(() => filterBytesFor(493, 8), RangeError);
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
});

test('maximum summary is exactly 512 bytes and round-trips', () => {
  assert.equal(filterBytesFor(393, 10), 492);
  const ids = Array.from({ length: 393 }, (_, i) => testMsgId(i + 1));
  const value = buildSummary('c3c3c3c3c3c3c3c3', ids, { salt: '12345678' });
  assert.equal(value.length, 512);
  const parsed = parseSummary(value);
  assert.equal(parsed.idCount, 393);
  assert.equal(parsed.filterLen, 492);
  assert.equal(summaryContains(parsed, testMsgId(1)), true);
  assert.equal(summaryContains(parsed, testMsgId(393)), true);
});

test('SUMMARY fragments reassemble atomically at MTU 23', () => {
  const ids = Array.from({ length: 393 }, (_, i) => testMsgId(i + 1));
  const value = buildSummary('d4d4d4d4d4d4d4d4', ids, { salt: '12345678' });
  assert.equal(value.length, 512);
  const frags = summaryFragments(value, 20); // ATT Write Request budget at MTU 23
  assert.equal(frags.length, Math.ceil(512 / 14));
  assert.ok(frags.every((f) => f.length <= 20));
  const assembler = new SummaryAssembler();
  let result = null;
  for (const [i, frag] of frags.entries()) {
    result = assembler.push(frag, 1000 + i * 10);
    assert.equal(result.status, i === frags.length - 1 ? 'complete' : 'fragment', `fragment ${i}`);
  }
  assert.deepEqual(result.value, value);

  // Timeout, out-of-order, wrong total and a non-fragment first write are all rejected atomically.
  const timeout = new SummaryAssembler();
  assert.equal(timeout.push(frags[0], 0).status, 'fragment');
  assert.equal(timeout.push(frags[1], 6001).status, 'invalid');
  const order = new SummaryAssembler();
  assert.equal(order.push(frags[1], 0).status, 'invalid');
  const total = new SummaryAssembler();
  assert.equal(total.push(frags[0], 0).status, 'fragment');
  const tampered = Buffer.from(frags[1]);
  tampered.writeUInt16BE(500, 4);
  assert.equal(total.push(tampered, 10).status, 'invalid');
  const raw = new SummaryAssembler();
  assert.equal(raw.push(value.subarray(0, 20), 0).status, 'invalid');
  assert.throws(() => summaryFragments(value, 6), RangeError);
  assert.throws(() => summaryFragments(Buffer.alloc(19), 20), RangeError);
});

test('buildSummary validates inputs instead of emitting an ambiguous filter', () => {
  assert.throws(() => buildSummary('not-hex', []), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', [], { bitsPerId: 7 }), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', [], { hashCount: 0 }), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', ['00']), RangeError);
  assert.throws(() => buildSummary('a1a1a1a1a1a1a1a1', Array.from({ length: 494 }, (_, i) => testMsgId(i + 1)), { bitsPerId: 8 }), RangeError);
});
