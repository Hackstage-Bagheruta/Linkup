#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/ranging/traces/ranging_vectors.json — DRAFT RANGE
 * (0x08) vectors for task d57b47c1 (docs/SPEC.md Appendix R).
 *
 *   node core/ranging/gen_ranging.mjs          # write
 *   node core/ranging/gen_ranging.mjs --check  # verify, exit 1 on drift
 *
 * Tokens are placeholder bytes, NOT real NIDiscoveryTokens: the codec treats the token as opaque.
 */

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { RADAR3, x25519Shared, deriveLocKey, locHeader, sealLoc, openLoc } from '../radar/radar.mjs';
import { NETLOC } from '../netloc/netloc.mjs';
import { RANGE, deriveRangeKey, encodeRangePlaintext, sealRange, openRange, initiatorOnMessage, responderOnReq, responderStop } from './ranging.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'ranging_vectors.json');
const K = JSON.parse(fs.readFileSync(path.join(ROOT, 'fixtures', 'ble-v1.3.json'), 'utf8')).test_keys;

const A = 'a1a1a1a1a1a1a1a1';
const B = 'b2b2b2b2b2b2b2b2';
const NOW = 1797065100;
const SID = '5e55105e55105e55105e55105e551001';
const shared = (src) => (src === A ? x25519Shared(K.x25519_a.private_hex, K.x25519_b.public_hex) : x25519Shared(K.x25519_b.private_hex, K.x25519_a.public_hex));
const key = (src, dst) => deriveRangeKey(shared(src), src, dst).key;
const tokenOf = (label, n) =>
  Buffer.concat(Array.from({ length: Math.ceil(n / 64) }, (_, i) => crypto.createHash('sha512').update(`${label}:${i}`).digest())).subarray(0, n);
const nonceOf = (label) => crypto.createHash('sha256').update(`nonce:${label}`).digest().subarray(0, 12);
const msgIdOf = (label) => crypto.createHash('sha256').update(`msg:${label}`).digest().subarray(0, 8).toString('hex');

const keys = [[A, B], [B, A]].map(([src, dst]) => {
  const r = deriveRangeKey(shared(src), src, dst);
  const loc = deriveLocKey(shared(src), src, dst);
  if (r.key.equals(loc.key)) throw new Error('RANGE key must differ from LOC key');
  return { src_id: src, dst_id: dst, range_key_hex: r.key.toString('hex'), range_fp_hex: r.fp.toString('hex'), loc_key_hex: loc.key.toString('hex') };
});

/** Raw plaintext writer that skips the sender rules (for reject vectors only). */
function rawPlain({ kind, mode = 1, flags = 0, reserved = 0, seq, sid = SID, token = Buffer.alloc(0), tokenLenField }) {
  const p = Buffer.alloc(RANGE.fixedPlainLen + token.length);
  p.writeUInt8(kind, 0); p.writeUInt8(mode, 1); p.writeUInt8(flags, 2); p.writeUInt8(reserved, 3);
  p.writeUInt32BE(seq, 4); Buffer.from(sid, 'hex').copy(p, 8);
  p.writeUInt16BE(tokenLenField ?? token.length, 24); token.copy(p, 26);
  return p;
}

const frames = [];
function accept(id, { src, dst, plain, createdAt = NOW, ttlSec = RANGE.ttlDefaultSec, lastRxSeq = 0, now = NOW, note }) {
  const frame = sealRange({ key: key(src, dst), msgIdHex: msgIdOf(id), createdAt, ttlSec, srcIdHex: src, dstIdHex: dst, plaintext: plain, nonce: nonceOf(id) });
  const r = openRange({ keyForSrc: (s) => (s === src ? key(src, dst) : null), frame, now, myIdHex: dst, lastRxSeq });
  if (!r.ok) throw new Error(`${id}: ${r.error}`);
  if (r.nextLastRxSeq !== r.msg.seq) throw new Error(`${id}: nextLastRxSeq`);
  frames.push({ id, note, src_id: src, dst_id: dst, now, last_rx_seq: lastRxSeq, open_key_hex: key(src, dst).toString('hex'), plaintext_hex: plain.toString('hex'), frame_hex: frame.toString('hex'), frame_len: frame.length,
    msg_id: msgIdOf(id), created_at: createdAt, ttl_sec: ttlSec,
    expected: { ok: true, kind: r.msg.kind, mode: r.msg.mode, flags: r.msg.flags, seq: r.msg.seq, session_id: r.msg.sessionIdHex, token_len: r.msg.token.length, next_last_rx_seq: r.nextLastRxSeq } });
  return frame;
}
function reject(id, error, { frame, src = A, dst = B, now = NOW, lastRxSeq = 0, useKey, note }) {
  const k = useKey === undefined ? key(src, dst) : useKey;
  const r = openRange({ keyForSrc: () => k, frame, now, myIdHex: dst, lastRxSeq });
  if (r.ok || r.error !== error) throw new Error(`${id}: expected ${error}, got ${r.ok ? 'ok' : r.error}`);
  frames.push({ id, note, src_id: src, dst_id: dst, now, last_rx_seq: lastRxSeq, open_key_hex: k ? k.toString('hex') : null, frame_hex: frame.toString('hex'), frame_len: frame.length, expected: { ok: false, error } });
}
const sealRaw = (id, plain, o = {}) => sealRange({ key: key(o.src ?? A, o.dst ?? B), msgIdHex: msgIdOf(id), createdAt: o.createdAt ?? NOW, ttlSec: o.ttlSec ?? 15, srcIdHex: o.src ?? A, dstIdHex: o.dst ?? B, plaintext: plain, nonce: nonceOf(id) });

const TA = tokenOf('token-A', 300);
const TB = tokenOf('token-B', 300);
const req = accept('req_a_to_b', { src: A, dst: B, plain: encodeRangePlaintext({ kind: RANGE.kind.REQ, flags: RANGE.flag.DIRECTION, seq: 1, sessionIdHex: SID, token: TA }), note: 'A opened Find for B; 300-byte placeholder token' });
accept('rsp_accept_b_to_a', { src: B, dst: A, plain: encodeRangePlaintext({ kind: RANGE.kind.RSP, flags: RANGE.flag.ACCEPT, seq: 1, sessionIdHex: SID, token: TB }), note: 'B accepts, distance-only device (no DIRECTION bit)' });
accept('rsp_decline_b_to_a', { src: B, dst: A, plain: encodeRangePlaintext({ kind: RANGE.kind.RSP, flags: 0, seq: 2, sessionIdHex: SID }), lastRxSeq: 1, note: 'B declines: no token' });
accept('stop_a_to_b', { src: A, dst: B, plain: encodeRangePlaintext({ kind: RANGE.kind.STOP, seq: 2, sessionIdHex: SID }), lastRxSeq: 1, note: 'A closed Find' });
accept('req_max_token_512_bytes', { src: A, dst: B, plain: encodeRangePlaintext({ kind: RANGE.kind.REQ, seq: 3, sessionIdHex: SID, token: tokenOf('token-max', RANGE.maxTokenLen) }), lastRxSeq: 2, note: 'token_len 420 -> frame exactly 512 bytes' });
accept('clock_future_edge', { src: A, dst: B, plain: encodeRangePlaintext({ kind: RANGE.kind.REQ, seq: 5, sessionIdHex: SID, token: TA }), createdAt: NOW + 30, lastRxSeq: 4, note: 'newest accepted: now + 30' });
accept('clock_edge_past', { src: A, dst: B, plain: encodeRangePlaintext({ kind: RANGE.kind.REQ, seq: 4, sessionIdHex: SID, token: TA }), createdAt: NOW - 15 - 30, lastRxSeq: 3, note: 'oldest accepted: now - ttl - 30' });

reject('replay_same_seq', 'replay', { frame: req, lastRxSeq: 1, note: 'seq <= last_rx_seq[fp_recv]' });
reject('wrong_direction_key', 'aead', { frame: req, useKey: key(B, A), note: 'B->A key cannot open A->B' });
reject('loc_key_cannot_open', 'aead', { frame: req, useKey: deriveLocKey(shared(A), A, B).key, note: 'LOC key never opens RANGE' });
{ const f = Buffer.from(req); f[1] = 0x04; reject('type_changed_to_loc', 'type', { frame: f }); }
{ const f = Buffer.from(req); f[3] = 1; f[4] = 1; reject('relayed_hop1', 'direct_only', { frame: f }); }
{ const f = Buffer.from(req); f.writeUInt16BE(60, 18); reject('ttl_60', 'ttl', { frame: f }); }
{ const f = Buffer.from(req); f[2] = 0x01; reject('header_flags_nonzero', 'header_flags', { frame: f }); }
{ const f = Buffer.from(req); f.writeUInt32BE(NOW - 1, 14); reject('header_tampered_created_at', 'aead', { frame: f, note: 'AAD covers the whole header' }); }
reject('unknown_src', 'unknown_src', { frame: req, useKey: null, note: 'src_id is not a paired friend with an authenticated pk' });
{
  const f = sealRange({ key: key(A, B), msgIdHex: msgIdOf('self'), createdAt: NOW, ttlSec: 15, srcIdHex: B, dstIdHex: B, plaintext: encodeRangePlaintext({ kind: 1, seq: 9, sessionIdHex: SID, token: TA }), nonce: nonceOf('self') });
  reject('self_addressed', 'self', { frame: f, src: B, dst: B, note: 'src_id == dst_id is dropped before the cipher' });
}
reject('not_for_me', 'dst', { frame: req, dst: 'c3c3c3c3c3c3c3c3', useKey: key(A, B) });
reject('clock_too_old', 'clock', { frame: sealRaw('clock_too_old', rawPlain({ kind: 1, seq: 9, token: TA }), { createdAt: NOW - 15 - 31 }) });
reject('clock_future', 'clock', { frame: sealRaw('clock_future', rawPlain({ kind: 1, seq: 9, token: TA }), { createdAt: NOW + 31 }) });
reject('unknown_kind', 'kind', { frame: sealRaw('unknown_kind', rawPlain({ kind: 4, seq: 9 })) });
reject('unknown_mode', 'mode', { frame: sealRaw('unknown_mode', rawPlain({ kind: 1, mode: 2, seq: 9, token: TA })) });
reject('unknown_flag_bit', 'flags', { frame: sealRaw('unknown_flag_bit', rawPlain({ kind: 1, flags: 0x04, seq: 9, token: TA })) });
reject('reserved_nonzero', 'reserved', { frame: sealRaw('reserved_nonzero', rawPlain({ kind: 1, reserved: 1, seq: 9, token: TA })) });
reject('seq_zero', 'seq', { frame: sealRaw('seq_zero', rawPlain({ kind: 1, seq: 0, token: TA })) });
reject('req_without_token', 'req_shape', { frame: sealRaw('req_without_token', rawPlain({ kind: 1, seq: 9 })) });
reject('req_with_accept', 'req_shape', { frame: sealRaw('req_with_accept', rawPlain({ kind: 1, flags: 1, seq: 9, token: TA })) });
reject('rsp_accept_without_token', 'rsp_shape', { frame: sealRaw('rsp_accept_without_token', rawPlain({ kind: 2, flags: 1, seq: 9 })) });
reject('rsp_decline_with_token', 'rsp_shape', { frame: sealRaw('rsp_decline_with_token', rawPlain({ kind: 2, seq: 9, token: TB })) });
reject('stop_with_token', 'stop_shape', { frame: sealRaw('stop_with_token', rawPlain({ kind: 3, seq: 9, token: TB })) });
reject('token_len_field_mismatch', 'plain_len', { frame: sealRaw('token_len_field_mismatch', rawPlain({ kind: 1, seq: 9, token: TA, tokenLenField: 299 })) });

const sender_refuses = [
  ['token_421', { kind: 1, seq: 1, sessionIdHex: SID, token: tokenOf('x', 421) }, 'token_len'],
  ['req_empty_token', { kind: 1, seq: 1, sessionIdHex: SID }, 'req_shape'],
  ['seq_zero', { kind: 1, seq: 0, sessionIdHex: SID, token: TA }, 'seq'],
].map(([id, args, error]) => {
  try { encodeRangePlaintext(args); } catch (e) { if (e.message === error) return { id, error }; throw e; }
  throw new Error(`${id} not refused`);
});

// Responder (review R2): foreground only, <= 1 REQ per friend per second, retry -> resend, cap 3 sessions.
const C = 'c3c3c3c3c3c3c3c3';
const D = 'd4d4d4d4d4d4d4d4';
const E = 'e5e5e5e5e5e5e5e5';
const SID2 = '5e55105e55105e55105e55105e551002';
const ok = { foreground: true, niSupported: true, consent: true };
const responder = (() => {
  const steps = [
    ['req_backgrounded_ignored', { now: NOW, fromIdHex: A, sessionIdHex: SID, ...ok, foreground: false }],
    ['req_no_consent_declined', { now: NOW, fromIdHex: A, sessionIdHex: SID, ...ok, consent: false }],
    ['req_within_1s_ignored', { now: NOW + 0.5, fromIdHex: A, sessionIdHex: SID, ...ok }],
    ['req_accepted', { now: NOW + 1, fromIdHex: A, sessionIdHex: SID, ...ok }],
    ['retry_same_session_resend', { now: NOW + 3, fromIdHex: A, sessionIdHex: SID, ...ok }],
    ['retry_after_consent_withdrawn_declined_and_cleared', { now: NOW + 4, fromIdHex: A, sessionIdHex: SID, ...ok, consent: false }],
    ['new_session_same_friend_replaces', { now: NOW + 5, fromIdHex: A, sessionIdHex: SID2, ...ok }],
    ['second_friend_accepted', { now: NOW + 5, fromIdHex: C, sessionIdHex: SID, ...ok }],
    ['third_friend_accepted', { now: NOW + 5, fromIdHex: D, sessionIdHex: SID, ...ok }],
    ['fourth_friend_cap_declined', { now: NOW + 5, fromIdHex: E, sessionIdHex: SID, ...ok }],
    ['no_ni_support_declined_and_cleared', { now: NOW + 7, fromIdHex: D, sessionIdHex: SID2, ...ok, niSupported: false }],
    ['fourth_friend_after_slot_frees_accepted', { now: NOW + 7, fromIdHex: E, sessionIdHex: SID, ...ok }],
  ];
  const expected = {
    req_backgrounded_ignored: 'ignore', req_no_consent_declined: 'decline', req_within_1s_ignored: 'ignore',
    req_accepted: 'accept', retry_same_session_resend: 'resend', retry_after_consent_withdrawn_declined_and_cleared: 'decline', new_session_same_friend_replaces: 'accept',
    second_friend_accepted: 'accept', third_friend_accepted: 'accept', fourth_friend_cap_declined: 'decline',
    no_ni_support_declined_and_cleared: 'decline', fourth_friend_after_slot_frees_accepted: 'accept',
  };
  let st = { sessions: {}, lastReqAt: {} };
  const seq = steps.map(([id, req]) => {
    const r = responderOnReq(st, req);
    if (r.action !== expected[id]) throw new Error(`${id}: ${r.action}`);
    st = r.state;
    return { id, req, expected: { action: r.action, sessions: Object.fromEntries(Object.entries(st.sessions).map(([k, v]) => [k, v.sessionIdHex])) } };
  });
  const afterStop = responderStop(st, A, SID2);
  const afterLock = responderStop(afterStop);
  if (afterStop.sessions[A] || Object.keys(afterLock.sessions).length !== 0) throw new Error('stop');
  return { sequence: seq, stop_a: Object.keys(afterStop.sessions).sort(), lock_all: Object.keys(afterLock.sessions) };
})();

// Review R6: both directions of the type separation. A LOC (0x04) frame cannot be opened with K_rng.
const cross_type = (() => {
  const { key: kLoc } = deriveLocKey(shared(A), A, B);
  const header = locHeader({ msgIdHex: msgIdOf('loc'), createdAt: NOW, srcIdHex: A, dstIdHex: B });
  const plain = Buffer.alloc(16);
  plain.writeUInt32BE(1, 10);
  const loc = sealLoc({ key: kLoc, header, plaintext: plain, nonce: nonceOf('loc') }).frame;
  const r = openLoc({ key: key(A, B), frame: loc });
  if (r.ok || r.error !== 'aead') throw new Error('rng key opened LOC');
  if (!openLoc({ key: kLoc, frame: loc }).ok) throw new Error('loc self-check');
  return [{ id: 'rng_key_cannot_open_loc', loc_frame_hex: loc.toString('hex'), open_key_hex: key(A, B).toString('hex'), expected: { ok: false, error: 'aead' } }];
})();

// Review R3: all-zero X25519 output is rejected before HKDF by both reference derivations.
const zero_shared = ['deriveRangeKey', 'deriveLocKey'].map((fn) => {
  try {
    (fn === 'deriveRangeKey' ? deriveRangeKey : deriveLocKey)(Buffer.alloc(32), A, B);
  } catch (e) {
    return { fn, shared_hex: '00'.repeat(32), expected_error: e.message };
  }
  throw new Error(`${fn} accepted an all-zero shared secret`);
});

const labels = [RANGE.hkdfInfoPrefix, RADAR3.hkdfInfoPrefix, NETLOC.hkdfInfoPrefix];
if (new Set(labels).size !== labels.length) throw new Error('HKDF labels must be distinct');

const pending = { sessionIdHex: SID, firstReqAt: NOW };
const dec = (kind, flags, sid = SID) => ({ kind, flags, sessionIdHex: sid });
const initiator = [
  ['accept_in_window', pending, dec(2, 1), NOW + 3, 'run'],
  ['decline', pending, dec(2, 0), NOW + 3, 'declined'],
  ['accept_after_15s', pending, dec(2, 1), NOW + 16, 'ignore'],
  ['other_session', pending, dec(2, 1, '00'.repeat(16)), NOW + 1, 'ignore'],
  ['no_pending', null, dec(2, 1), NOW + 1, 'ignore'],
  ['peer_stop', pending, dec(3, 0), NOW + 40, 'stop'],
  ['req_from_peer_is_not_a_reply', pending, dec(1, 0), NOW + 1, 'ignore'],
].map(([id, p, msg, now, expected]) => {
  const got = initiatorOnMessage(p, msg, now);
  if (got !== expected) throw new Error(`${id}: ${got}`);
  return { id, pending: p && { session_id: p.sessionIdHex, first_req_at: p.firstReqAt }, msg: { kind: msg.kind, flags: msg.flags, session_id: msg.sessionIdHex }, now, expected };
});

const out = {
  spec: 'docs/SPEC.md Appendix R (DRAFT, task d57b47c1)',
  status: 'DRAFT — not normative until approved by alex-claude + human lead',
  constants: RANGE,
  keys,
  frames,
  sender_refuses,
  initiator,
  responder,
  cross_type,
  zero_shared,
  hkdf_labels: labels,
};
const text = `${JSON.stringify(out, null, 2)}\n`;
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) { console.error('ranging_vectors.json drift'); process.exit(1); }
  console.log('ranging_vectors.json OK');
} else {
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)} (${frames.length} frames)`);
}
