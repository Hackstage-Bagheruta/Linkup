import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { x25519Shared, deriveLocKey, encodePlaintext } from '../radar/radar.mjs';
import { deriveMailboxKey, epochOf, mailboxId, readerEpochs, sealNet, validateBody, isMailboxPath, openNetBody, netDecision, netStopTargets, applyNet } from './netloc.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const V = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'netloc_vectors.json'), 'utf8'));
const K = JSON.parse(fs.readFileSync(path.join(__dirname, '..', '..', 'fixtures', 'ble-v1.3.json'), 'utf8')).test_keys;
const shared = (src) =>
  src.startsWith('a1') ? x25519Shared(K.x25519_a.private_hex, K.x25519_b.public_hex) : x25519Shared(K.x25519_b.private_hex, K.x25519_a.public_hex);

test('mailbox ids', () => {
  for (const m of V.mailboxes) {
    const mk = deriveMailboxKey(shared(m.src_id), m.src_id, m.dst_id);
    assert.equal(mk.toString('hex'), m.mailbox_key_hex);
    assert.equal(epochOf(m.unix), m.epoch);
    assert.equal(mailboxId(mk, m.epoch), m.mailbox);
    // the mailbox key is not the AEAD key, and the id never contains a user_id
    assert.notEqual(mk.toString('hex'), deriveLocKey(shared(m.src_id), m.src_id, m.dst_id).key.toString('hex'));
    assert.ok(!m.mailbox.includes(m.src_id) && !m.mailbox.includes(m.dst_id));
  }
  for (const r of V.reader_epochs) assert.deepEqual(readerEpochs(r.now), r.expected, String(r.now));
});

test('PUT bodies', () => {
  for (const c of V.put) {
    const sh = shared(c.src_id);
    const { key } = deriveLocKey(sh, c.src_id, c.dst_id);
    const mailboxKey = deriveMailboxKey(sh, c.src_id, c.dst_id);
    const nonce = Buffer.from(c.expected.body.n, 'base64url');
    const got = sealNet({ key, mailboxKey, msgIdHex: c.expected.body.mid, createdAt: c.expected.body.ts, srcIdHex: c.src_id, dstIdHex: c.dst_id, plaintext: encodePlaintext(c.fields), nonce });
    assert.deepEqual(got, c.expected, c.id);
    assert.equal(validateBody(c.expected.body), null, c.id);
    // the body has no identity and no coordinates in the clear
    const json = JSON.stringify(c.expected);
    assert.ok(!json.includes(c.src_id) && !json.includes(c.dst_id), c.id);
  }
});

test('reader open / reject', () => {
  for (const c of V.open) {
    const { key } = deriveLocKey(shared('a1'), 'a1a1a1a1a1a1a1a1', 'b2b2b2b2b2b2b2b2');
    const r = openNetBody({ key, body: c.body, srcIdHex: c.src_id, dstIdHex: c.dst_id, now: c.now });
    assert.deepEqual(r.ok ? { ok: true, value: r.value } : { ok: false, error: r.error }, c.expected, c.id);
  }
  for (const p of V.paths) assert.equal(isMailboxPath(p.path), p.valid, p.path);
});

test('client decisions', () => {
  for (const c of V.decision) assert.deepEqual(netDecision(c.input), c.expected, c.id);
});

test('NET stop targets', () => {
  for (const c of V.stop) assert.deepEqual(netStopTargets(c.input), c.expected, c.id);
});

test('receiver timeline', () => {
  for (const t of V.receiver) {
    let st = null;
    for (const s of t.steps) {
      if (s.rx) st = applyNet(st, s.rx, s.created_at, s.now);
      assert.deepEqual({ net_fix: st?.netFix ?? null, answer_req: st?.netReqUntil != null && s.now < st.netReqUntil }, s.expected, `${t.id}@${s.now}`);
    }
  }
});
