// DRAFT RANGE (0x08) codec replay — task d57b47c1, docs/SPEC.md Appendix R.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { RANGE, deriveRangeKey, openRange, sealRange, encodeRangePlaintext, initiatorOnMessage, responderOnReq, responderStop } from './ranging.mjs';
import { RADAR3, x25519Shared, deriveLocKey, openLoc } from '../radar/radar.mjs';
import { NETLOC } from '../netloc/netloc.mjs';

const V = JSON.parse(fs.readFileSync(new URL('./traces/ranging_vectors.json', import.meta.url)));
const K = JSON.parse(fs.readFileSync(new URL('../../fixtures/ble-v1.3.json', import.meta.url))).test_keys;
const keyHex = (src, dst) => V.keys.find((k) => k.src_id === src && k.dst_id === dst)?.range_key_hex;

test('keys: directional, distinct from LOC, reproducible from the fixture X25519 keys', () => {
  for (const k of V.keys) {
    assert.notEqual(k.range_key_hex, k.loc_key_hex);
    const priv = k.src_id === 'a1a1a1a1a1a1a1a1' ? K.x25519_a.private_hex : K.x25519_b.private_hex;
    const pub = k.src_id === 'a1a1a1a1a1a1a1a1' ? K.x25519_b.public_hex : K.x25519_a.public_hex;
    assert.equal(deriveRangeKey(x25519Shared(priv, pub), k.src_id, k.dst_id).key.toString('hex'), k.range_key_hex);
  }
  assert.notEqual(V.keys[0].range_key_hex, V.keys[1].range_key_hex);
});

test('frames: every accept/reject vector replays', () => {
  for (const f of V.frames) {
    const frame = Buffer.from(f.frame_hex, 'hex');
    const k = f.open_key_hex == null ? null : Buffer.from(f.open_key_hex, 'hex');
    // The key must be looked up by the FRAME's src_id (review F2): the stub checks the argument.
    const r = openRange({ keyForSrc: (src) => { assert.equal(src, f.src_id, f.id); return k; }, frame, now: f.now, myIdHex: f.dst_id, lastRxSeq: f.last_rx_seq });
    if (f.expected.ok) {
      assert.equal(f.open_key_hex, keyHex(f.src_id, f.dst_id), f.id);
      assert.ok(r.ok, f.id);
      assert.equal(r.msg.kind, f.expected.kind, f.id);
      assert.equal(r.msg.seq, f.expected.seq, f.id);
      assert.equal(r.msg.token.length, f.expected.token_len, f.id);
      assert.equal(r.nextLastRxSeq, f.expected.next_last_rx_seq, f.id);
      assert.ok(frame.length <= 512, f.id);
    } else {
      assert.equal(r.ok, false, f.id);
      assert.equal(r.error, f.expected.error, f.id);
    }
  }
});

test('sender refuses invalid plaintexts; max token fills the 512-byte frame exactly', () => {
  assert.equal(RANGE.headerLen + RANGE.nonceLen + RANGE.fixedPlainLen + RANGE.maxTokenLen + RANGE.tagLen, 512);
  for (const c of V.sender_refuses) assert.ok(c.error);
  assert.throws(() => encodeRangePlaintext({ kind: 3, seq: 1, sessionIdHex: '00'.repeat(16), flags: 1 }), /stop_shape/);
  assert.equal(V.frames.find((f) => f.id === 'req_max_token_512_bytes').frame_len, 512);
});

test('initiator matches replies to its session and window', () => {
  for (const c of V.initiator) {
    const p = c.pending && { sessionIdHex: c.pending.session_id, firstReqAt: c.pending.first_req_at };
    assert.equal(initiatorOnMessage(p, { kind: c.msg.kind, flags: c.msg.flags, sessionIdHex: c.msg.session_id }, c.now), c.expected, c.id);
  }
});

test('responder: foreground only, 1 REQ/s per friend, retry -> resend, cap 3 sessions, STOP/lock', () => {
  let st = { sessions: {}, lastReqAt: {} };
  for (const c of V.responder.sequence) {
    const r = responderOnReq(st, c.req);
    assert.equal(r.action, c.expected.action, c.id);
    st = r.state;
    assert.deepEqual(Object.fromEntries(Object.entries(st.sessions).map(([k, v]) => [k, v.sessionIdHex])), c.expected.sessions, c.id);
  }
  const lastSid = st.sessions.a1a1a1a1a1a1a1a1.sessionIdHex;
  const afterStop = responderStop(st, 'a1a1a1a1a1a1a1a1', lastSid);
  assert.deepEqual(Object.keys(afterStop.sessions).sort(), V.responder.stop_a);
  assert.deepEqual(Object.keys(responderStop(afterStop).sessions), V.responder.lock_all);
  assert.equal(RANGE.maxSessions, 3);
});

test('separation: K_rng cannot open LOC, labels distinct, all-zero shared secret rejected', () => {
  for (const c of V.cross_type) {
    const r = openLoc({ key: Buffer.from(c.open_key_hex, 'hex'), frame: Buffer.from(c.loc_frame_hex, 'hex') });
    assert.equal(r.ok, false, c.id);
    assert.equal(r.error, c.expected.error, c.id);
  }
  assert.deepEqual(V.hkdf_labels, [RANGE.hkdfInfoPrefix, RADAR3.hkdfInfoPrefix, NETLOC.hkdfInfoPrefix]);
  assert.equal(new Set(V.hkdf_labels).size, 3);
  for (const z of V.zero_shared) {
    const fn = z.fn === 'deriveRangeKey' ? deriveRangeKey : deriveLocKey;
    assert.throws(() => fn(Buffer.from(z.shared_hex, 'hex'), 'a1a1a1a1a1a1a1a1', 'b2b2b2b2b2b2b2b2'), new RegExp(z.expected_error));
  }
  assert.equal(RANGE.skewSec, 30);
});

// Review F8: the producer side. Re-sealing each accepted vector's plaintext with its nonce must give the
// exact frame bytes, which pins the AAD composition (header only, nonce NOT in the AAD) in node --test.
test('sealRange reproduces every accepted frame byte-for-byte', () => {
  for (const f of V.frames.filter((x) => x.expected.ok)) {
    const frame = Buffer.from(f.frame_hex, 'hex');
    const again = sealRange({
      key: Buffer.from(f.open_key_hex, 'hex'), msgIdHex: f.msg_id, createdAt: f.created_at, ttlSec: f.ttl_sec,
      srcIdHex: f.src_id, dstIdHex: f.dst_id, plaintext: Buffer.from(f.plaintext_hex, 'hex'), nonce: frame.subarray(38, 50),
    });
    assert.equal(again.toString('hex'), f.frame_hex, f.id);
  }
});
