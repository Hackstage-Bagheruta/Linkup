// DRAFT RANGE (0x08) codec replay — task d57b47c1, docs/SPEC.md Appendix R.
import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import { RANGE, deriveRangeKey, openRange, encodeRangePlaintext, initiatorOnMessage } from './ranging.mjs';
import { x25519Shared } from '../radar/radar.mjs';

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
    const r = openRange({ key: Buffer.from(f.open_key_hex, 'hex'), frame, now: f.now, myIdHex: f.dst_id, lastRxSeq: f.last_rx_seq });
    if (f.expected.ok) {
      assert.equal(f.open_key_hex, keyHex(f.src_id, f.dst_id), f.id);
      assert.ok(r.ok, f.id);
      assert.equal(r.msg.kind, f.expected.kind, f.id);
      assert.equal(r.msg.seq, f.expected.seq, f.id);
      assert.equal(r.msg.token.length, f.expected.token_len, f.id);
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
