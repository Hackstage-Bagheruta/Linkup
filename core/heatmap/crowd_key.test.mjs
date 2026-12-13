import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { keyFromSeed, uplinkSignedBytes } from './heatmap.mjs';
import { CROWD_KEY, deriveCrowdSeed, crowdKeyFromReportSeed } from './crowd_key.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'crowd_key_vectors.json'), 'utf8'));
const hex = (b) => Buffer.from(b).toString('hex');

test('constants match the vectors', () => {
  assert.equal(vectors.constants.hkdf_info_ascii, CROWD_KEY.hkdfInfo);
  assert.equal(vectors.constants.hkdf_salt, CROWD_KEY.hkdfSaltHex);
});

test('derive: crowd seed/pubkey reproduce, differ from the report key, uplink signature is byte-identical', () => {
  assert.ok(vectors.derive.length >= 9);
  for (const v of vectors.derive) {
    const report = keyFromSeed(v.input.report_seed);
    assert.equal(hex(report.publicKey), v.expected.report_pubkey, v.id);
    const crowd = crowdKeyFromReportSeed(v.input.report_seed);
    assert.equal(crowd.seedHex, v.expected.crowd_seed, v.id);
    assert.equal(hex(crowd.publicKey), v.expected.crowd_pubkey, v.id);
    assert.notEqual(v.expected.crowd_pubkey, v.expected.report_pubkey, v.id);
    assert.notEqual(v.expected.crowd_seed, v.input.report_seed, v.id);
    const body = v.expected.crowd_uplink.body;
    assert.equal(body.install_pubkey, v.expected.crowd_pubkey, v.id);
    const pre = uplinkSignedBytes(body);
    assert.equal(hex(pre), v.expected.crowd_uplink.preimage, v.id);
    assert.equal(hex(crypto.sign(null, pre, crowd.privateKey)), body.sig, v.id); // Ed25519 is deterministic
  }
});

test('derive is plain RFC 5869 HKDF (independent implementation)', () => {
  const hmac = (k, d) => crypto.createHmac('sha256', k).update(d).digest();
  for (const v of vectors.derive) {
    const prk = hmac(Buffer.alloc(32), Buffer.from(v.input.report_seed, 'hex'));
    const okm = hmac(prk, Buffer.concat([Buffer.from('linkup-crowd-key-v1', 'ascii'), Buffer.from([1])]));
    assert.equal(hex(okm), v.expected.crowd_seed, v.id);
  }
});

test('errors', () => {
  for (const e of vectors.errors) assert.throws(() => deriveCrowdSeed(e.input.report_seed), RangeError, e.id);
});
