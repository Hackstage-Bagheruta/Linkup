/**
 * RANGE (0x08) reference codec — DRAFT for task d57b47c1 (docs/SPEC.md Appendix R). NOT normative until
 * alex-claude and the human lead approve the wire change; no app ships it before that.
 *
 * Carries an Apple Nearby Interaction discovery token (opaque bytes) between two paired iPhones, sealed with
 * a pairwise AES-256-GCM key derived like LOC but with its own HKDF label, so a RANGE frame can never be
 * opened as LOC (different key, and `type` is in the AAD). Direct 1-hop only. Pure functions, zero deps.
 * iOS must reproduce core/ranging/traces/ranging_vectors.json; Android only needs "drop type 0x08".
 */

import crypto from 'node:crypto';

export const RANGE = Object.freeze({
  frameType: 0x08,
  headerLen: 38,
  hkdfInfoPrefix: 'linkup-rng-v1',
  nonceLen: 12,
  tagLen: 16,
  fixedPlainLen: 26, // kind, mode, rng_flags, reserved, seq(4), session_id(16), token_len(2)
  maxTokenLen: 420, // 38 + 12 + 26 + 420 + 16 = 512 = max frame (SPEC §5.1)
  ttlMinSec: 1,
  ttlMaxSec: 30,
  ttlDefaultSec: 15,
  // created_at accepted in [now - ttl - 30, now + 30]. Deliberately NOT LOC's ±300 s: RANGE is direct-only
  // (never stored or relayed), so a wide window would only widen the replay surface (security review R1).
  skewSec: 30,
  kind: Object.freeze({ REQ: 0x01, RSP: 0x02, STOP: 0x03 }),
  mode: Object.freeze({ APPLE_NI_PEER: 0x01 }),
  flag: Object.freeze({ ACCEPT: 0x01, DIRECTION: 0x02 }), // ACCEPT: RSP only. DIRECTION: informative.
  reqRetrySec: 2, // initiator re-sends REQ (new msg_id + seq, same session_id + token) every 2 s
  replyWindowSec: 15, // ... until a RSP arrives or 15 s after the first REQ
  rxMinIntervalSec: 1, // receiver handles at most one REQ per friend per second; the rest are ignored
  maxSessions: 3, // responder runs at most 3 NI sessions at once (one per friend); more → decline (R8c)
});

const isAllZero = (b) => b.length === 0 || b.every((v) => v === 0);

/** Directional RANGE key for frames src → dst: HKDF-SHA256(shared, salt = min||max, info = label||src||dst). */
export function deriveRangeKey(shared, srcIdHex, dstIdHex) {
  // SPEC §7.3: an all-zero X25519 output (low-order peer key) is rejected before HKDF (review R3).
  if (isAllZero(shared)) throw new RangeError('all-zero shared secret');
  const src = Buffer.from(srcIdHex, 'hex');
  const dst = Buffer.from(dstIdHex, 'hex');
  const [lo, hi] = Buffer.compare(src, dst) <= 0 ? [src, dst] : [dst, src];
  const salt = Buffer.concat([lo, hi]);
  const info = Buffer.concat([Buffer.from(RANGE.hkdfInfoPrefix, 'ascii'), src, dst]);
  const key = Buffer.from(crypto.hkdfSync('sha256', shared, salt, info, 32));
  const fp = crypto.createHash('sha256').update(key).digest().subarray(0, 8);
  return { key, fp };
}

/** Plaintext → bytes. Throws on anything a sender must never emit. */
export function encodeRangePlaintext({ kind, mode = RANGE.mode.APPLE_NI_PEER, flags = 0, seq, sessionIdHex, token = Buffer.alloc(0) }) {
  const tok = Buffer.from(token);
  const err = plaintextError({ kind, mode, flags, reserved: 0, seq, tokenLen: tok.length });
  if (err) throw new RangeError(err);
  const sid = Buffer.from(sessionIdHex, 'hex');
  if (sid.length !== 16) throw new RangeError('session_id');
  const p = Buffer.alloc(RANGE.fixedPlainLen + tok.length);
  p.writeUInt8(kind, 0);
  p.writeUInt8(mode, 1);
  p.writeUInt8(flags, 2);
  p.writeUInt8(0, 3);
  p.writeUInt32BE(seq, 4);
  sid.copy(p, 8);
  p.writeUInt16BE(tok.length, 24);
  tok.copy(p, 26);
  return p;
}

function plaintextError({ kind, mode, flags, reserved, seq, tokenLen }) {
  if (!Object.values(RANGE.kind).includes(kind)) return 'kind';
  if (mode !== RANGE.mode.APPLE_NI_PEER) return 'mode';
  if (reserved !== 0) return 'reserved';
  if ((flags & ~(RANGE.flag.ACCEPT | RANGE.flag.DIRECTION)) !== 0) return 'flags';
  if (!Number.isInteger(seq) || seq < 1 || seq > 0xffffffff) return 'seq';
  if (tokenLen > RANGE.maxTokenLen) return 'token_len';
  const accept = (flags & RANGE.flag.ACCEPT) !== 0;
  if (kind === RANGE.kind.REQ && (accept || tokenLen === 0)) return 'req_shape';
  if (kind === RANGE.kind.RSP && accept !== tokenLen > 0) return 'rsp_shape';
  if (kind === RANGE.kind.STOP && (flags !== 0 || tokenLen !== 0)) return 'stop_shape';
  return null;
}

/** @returns {{ok:true, kind, mode, flags, seq, sessionIdHex, token:Buffer}|{ok:false, error:string}} */
export function decodeRangePlaintext(p) {
  if (p.length < RANGE.fixedPlainLen) return { ok: false, error: 'plain_len' };
  const tokenLen = p.readUInt16BE(24);
  if (p.length !== RANGE.fixedPlainLen + tokenLen) return { ok: false, error: 'plain_len' };
  const f = { kind: p[0], mode: p[1], flags: p[2], reserved: p[3], seq: p.readUInt32BE(4), tokenLen };
  const err = plaintextError(f);
  if (err) return { ok: false, error: err };
  return { ok: true, kind: f.kind, mode: f.mode, flags: f.flags, seq: f.seq, sessionIdHex: p.subarray(8, 24).toString('hex'), token: Buffer.from(p.subarray(26)) };
}

/** 38-byte RANGE header (the AAD). */
export function rangeHeader({ msgIdHex, createdAt, ttlSec = RANGE.ttlDefaultSec, srcIdHex, dstIdHex, payloadLen, hopCount = 0, maxHops = 0, flags = 0 }) {
  const h = Buffer.alloc(RANGE.headerLen);
  h.writeUInt8(1, 0);
  h.writeUInt8(RANGE.frameType, 1);
  h.writeUInt8(flags, 2);
  h.writeUInt8(hopCount, 3);
  h.writeUInt8(maxHops, 4);
  h.writeUInt8(0, 5);
  Buffer.from(msgIdHex, 'hex').copy(h, 6);
  h.writeUInt32BE(createdAt, 14);
  h.writeUInt16BE(ttlSec, 18);
  Buffer.from(srcIdHex, 'hex').copy(h, 20);
  Buffer.from(dstIdHex, 'hex').copy(h, 28);
  h.writeUInt16BE(payloadLen, 36);
  return h;
}

export function sealRange({ key, msgIdHex, createdAt, ttlSec, srcIdHex, dstIdHex, plaintext, nonce }) {
  const payloadLen = RANGE.nonceLen + plaintext.length + RANGE.tagLen;
  const header = rangeHeader({ msgIdHex, createdAt, ttlSec, srcIdHex, dstIdHex, payloadLen });
  const c = crypto.createCipheriv('aes-256-gcm', key, nonce);
  c.setAAD(header);
  const ct = Buffer.concat([c.update(plaintext), c.final()]);
  return Buffer.concat([header, nonce, ct, c.getAuthTag()]);
}

/**
 * Receiver: header rules, AEAD, plaintext rules, clock window and replay — in that order (cheap header rules
 * before the cipher, so a relayed or misaddressed frame never reaches it).
 *
 * The key MUST be K_rng derived for direction (frame src_id → me), from the X25519 key of the PAIRED friend
 * whose user_id equals the frame's `src_id` (review R4). `keyForSrc(srcIdHex)` is that lookup: it returns the
 * key, or null when `src_id` is not a paired friend with an authenticated `pk` (→ 'unknown_src'). The AEAD
 * then also authenticates the claimed `src_id` (it is in the AAD), which is why RANGE carries no signature.
 * `lastRxSeq` is `last_rx_seq[fp_rng]` for that key, 0 on a cold start (§R.3). On success the caller MUST
 * persist the returned `nextLastRxSeq` (= msg.seq) before acting on the frame; on failure it stays unchanged.
 * @param {{keyForSrc:(srcIdHex:string)=>Buffer|null, frame:Buffer, now:number, myIdHex:string, lastRxSeq:number}} a
 * @returns {{ok:true, msg:object, header:object, nextLastRxSeq:number}|{ok:false, error:string}}
 */
export function openRange({ keyForSrc, frame, now, myIdHex, lastRxSeq }) {
  if (frame.length < RANGE.headerLen + RANGE.nonceLen + RANGE.fixedPlainLen + RANGE.tagLen || frame.length > 512) return { ok: false, error: 'frame_len' };
  const h = frame.subarray(0, RANGE.headerLen);
  const header = {
    version: h[0], type: h[1], flags: h[2], hopCount: h[3], maxHops: h[4],
    createdAt: h.readUInt32BE(14), ttlSec: h.readUInt16BE(18),
    srcIdHex: h.subarray(20, 28).toString('hex'), dstIdHex: h.subarray(28, 36).toString('hex'), payloadLen: h.readUInt16BE(36),
  };
  if (header.version !== 1 || header.type !== RANGE.frameType) return { ok: false, error: 'type' };
  if (frame.length !== RANGE.headerLen + header.payloadLen) return { ok: false, error: 'frame_len' };
  if (header.hopCount !== 0 || header.maxHops !== 0) return { ok: false, error: 'direct_only' };
  if (header.flags !== 0) return { ok: false, error: 'header_flags' };
  if (header.ttlSec < RANGE.ttlMinSec || header.ttlSec > RANGE.ttlMaxSec) return { ok: false, error: 'ttl' };
  if (header.dstIdHex !== myIdHex) return { ok: false, error: 'dst' };
  if (header.srcIdHex === header.dstIdHex) return { ok: false, error: 'self' };
  const key = keyForSrc(header.srcIdHex);
  if (!key) return { ok: false, error: 'unknown_src' };
  const nonce = frame.subarray(38, 50);
  const ct = frame.subarray(50, frame.length - RANGE.tagLen);
  const tag = frame.subarray(frame.length - RANGE.tagLen);
  let plain;
  try {
    const d = crypto.createDecipheriv('aes-256-gcm', key, nonce);
    d.setAAD(h);
    d.setAuthTag(tag);
    plain = Buffer.concat([d.update(ct), d.final()]);
  } catch {
    return { ok: false, error: 'aead' };
  }
  const msg = decodeRangePlaintext(plain);
  if (!msg.ok) return msg;
  if (header.createdAt < now - header.ttlSec - RANGE.skewSec || header.createdAt > now + RANGE.skewSec) return { ok: false, error: 'clock' };
  if (msg.seq <= lastRxSeq) return { ok: false, error: 'replay' };
  return { ok: true, msg, header, nextLastRxSeq: msg.seq };
}

/**
 * Initiator: does a decoded RSP/STOP belong to my outstanding session?
 * @param {{sessionIdHex:string, firstReqAt:number}|null} pending
 * @returns {'run'|'declined'|'stop'|'ignore'}
 */
export function initiatorOnMessage(pending, msg, now) {
  if (!pending || msg.sessionIdHex !== pending.sessionIdHex) return 'ignore';
  if (msg.kind === RANGE.kind.STOP) return 'stop';
  if (msg.kind !== RANGE.kind.RSP) return 'ignore';
  if (now - pending.firstReqAt > RANGE.replyWindowSec) return 'ignore';
  return (msg.flags & RANGE.flag.ACCEPT) !== 0 ? 'run' : 'declined';
}

/**
 * Responder B on a decoded REQ from paired friend `fromIdHex` (review R2: the rate limit and session cap are
 * vectors, not prose). Pure: returns the action and the next state.
 *   'ignore'  — app not in the foreground, or another REQ from this friend was handled < 1 s ago
 *   'decline' — no NI support or no responder consent (§R.5 / Q1), checked FIRST so a consent withdrawn
 *               during the initiator's retries is never re-accepted; ends any session with this friend.
 *               Also when the session cap is reached.
 *   'resend'  — a retry of the session already accepted for this friend: send the same RSP again (new
 *               msg_id + seq), do not create another NISession
 *   'accept'  — new NISession for this friend (replacing an older session of the same friend)
 * @param {{sessions: Object<string,{sessionIdHex:string}>, lastReqAt: Object<string,number>}} state
 * @param {{now:number, fromIdHex:string, sessionIdHex:string, foreground:boolean, niSupported:boolean, consent:boolean}} req
 * @returns {{action:'ignore'|'resend'|'accept'|'decline', state:object}}
 */
export function responderOnReq(state, req) {
  const sessions = { ...(state?.sessions ?? {}) };
  const lastReqAt = { ...(state?.lastReqAt ?? {}) };
  const out = (action) => ({ action, state: { sessions, lastReqAt } });
  if (!req.foreground) return out('ignore');
  const last = lastReqAt[req.fromIdHex];
  if (Number.isFinite(last) && req.now - last < RANGE.rxMinIntervalSec) return out('ignore');
  lastReqAt[req.fromIdHex] = req.now;
  if (!req.niSupported || !req.consent) {
    delete sessions[req.fromIdHex];
    return out('decline');
  }
  const current = sessions[req.fromIdHex];
  if (current && current.sessionIdHex === req.sessionIdHex) return out('resend');
  const others = Object.keys(sessions).filter((id) => id !== req.fromIdHex).length;
  if (others >= RANGE.maxSessions) return out('decline');
  sessions[req.fromIdHex] = { sessionIdHex: req.sessionIdHex };
  return out('accept');
}

/** Responder on STOP(S), app background or screen lock: ends that friend's session (or all of them). */
export function responderStop(state, fromIdHex = null, sessionIdHex = null) {
  const sessions = { ...(state?.sessions ?? {}) };
  if (fromIdHex == null) return { sessions: {}, lastReqAt: { ...(state?.lastReqAt ?? {}) } };
  if (sessions[fromIdHex] && (sessionIdHex == null || sessions[fromIdHex].sessionIdHex === sessionIdHex)) delete sessions[fromIdHex];
  return { sessions, lastReqAt: { ...(state?.lastReqAt ?? {}) } };
}
