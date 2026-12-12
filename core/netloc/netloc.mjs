/**
 * NET-LOC reference implementation (docs/spec/RADAR-3.md §NET): the RADAR-3 `LOC` (0x04) ciphertext carried
 * through an internet "blind mailbox". The server only ever sees an opaque rotating mailbox id plus
 * nonce || ciphertext || tag, a random msg_id and a timestamp. No user_id, no name, no coordinates.
 *
 * Pure functions only; zero dependencies. iOS and Android must reproduce core/netloc/traces/netloc_vectors.json.
 */

import crypto from 'node:crypto';
import { RADAR3, locHeader, sealLoc, openLoc, decodePlaintext } from '../radar/radar.mjs';

export const NETLOC = Object.freeze({
  version: 1,
  hkdfInfoPrefix: 'linkup-netloc-v1',
  mailboxLabel: 'mbox',
  epochSec: 900, // mailbox id rotates every 15 min
  epochGraceSec: 120, // reader also polls the previous epoch during the first 120 s of a new one
  headerTtlSec: 60, // ttl_sec written into the reconstructed AAD header for NET frames
  putIntervalSec: 15, // at most one PUT per mailbox per 15 s
  getIntervalSec: 15, // at most one GET per friend mailbox per 15 s while the radar is open
  reqPollIntervalSec: 60, // radar closed + sharing ON: poll for a friend's FLAG_REQ at most every 60 s
  reqWindowSec: 60, // a FLAG_REQ received through the mailbox is answered for 60 s
  serverTtlSec: 120, // server keeps the latest blob per mailbox for 120 s, RAM only
  skewSec: 300, // ts accepted in [now - headerTtlSec - 300, now + 300] (SPEC §6.1 LOC rule)
  nonceLen: 12,
  ctLen: 32, // 16 B ciphertext || 16 B GCM tag
});

const b64u = (buf) => Buffer.from(buf).toString('base64url');
const unb64u = (s) => (typeof s === 'string' && /^[A-Za-z0-9_-]*$/.test(s) ? Buffer.from(s, 'base64url') : null);

/** Directional mailbox key for frames src → dst (independent of the AEAD key K_send). */
export function deriveMailboxKey(shared, srcIdHex, dstIdHex) {
  const src = Buffer.from(srcIdHex, 'hex');
  const dst = Buffer.from(dstIdHex, 'hex');
  const [lo, hi] = Buffer.compare(src, dst) <= 0 ? [src, dst] : [dst, src];
  const salt = Buffer.concat([lo, hi]);
  const info = Buffer.concat([Buffer.from(NETLOC.hkdfInfoPrefix, 'ascii'), src, dst]);
  return Buffer.from(crypto.hkdfSync('sha256', shared, salt, info, 32));
}

export function epochOf(unixSec) {
  return Math.floor(unixSec / NETLOC.epochSec);
}

/** Mailbox id (32 lowercase hex = 16 bytes) for one direction and one epoch. */
export function mailboxId(mailboxKey, epoch) {
  const msg = Buffer.alloc(NETLOC.mailboxLabel.length + 4);
  msg.write(NETLOC.mailboxLabel, 0, 'ascii');
  msg.writeUInt32BE(epoch, NETLOC.mailboxLabel.length);
  return crypto.createHmac('sha256', mailboxKey).update(msg).digest().subarray(0, 16).toString('hex');
}

/** Epochs a reader polls at `now`: the current one, plus the previous one during the grace period. */
export function readerEpochs(now) {
  const e = epochOf(now);
  return now - e * NETLOC.epochSec < NETLOC.epochGraceSec ? [e, e - 1] : [e];
}

/** Writer: PUT path + body for one sealed LOC. The epoch comes from the frame's created_at. */
export function buildPut({ mailboxKey, msgIdHex, createdAt, nonce, ciphertext, tag }) {
  return {
    path: `/loc/${mailboxId(mailboxKey, epochOf(createdAt))}`,
    body: { v: NETLOC.version, mid: msgIdHex, ts: createdAt, n: b64u(nonce), c: b64u(Buffer.concat([ciphertext, tag])) },
  };
}

/** Shape check shared by server and clients. @returns {string|null} error */
export function validateBody(body) {
  if (body === null || typeof body !== 'object' || Array.isArray(body)) return 'body_type';
  const keys = Object.keys(body).sort().join(',');
  if (keys !== 'c,mid,n,ts,v') return 'body_keys';
  if (body.v !== NETLOC.version) return 'version';
  if (typeof body.mid !== 'string' || !/^[0-9a-f]{16}$/.test(body.mid)) return 'mid';
  if (!Number.isInteger(body.ts) || body.ts < 0 || body.ts > 0xffffffff) return 'ts';
  const n = unb64u(body.n);
  if (!n || n.length !== NETLOC.nonceLen || b64u(n) !== body.n) return 'nonce';
  const c = unb64u(body.c);
  if (!c || c.length !== NETLOC.ctLen || b64u(c) !== body.c) return 'ciphertext';
  return null;
}

export function isMailboxPath(p) {
  return typeof p === 'string' && /^\/loc\/[0-9a-f]{32}$/.test(p);
}

/**
 * Reader: GET body → decrypted plaintext. `srcIdHex` = the friend (writer), `dstIdHex` = me.
 * Rebuilds the 38-byte LOC header (ttl_sec = 60) as AAD; then applies the SPEC §6.1 LOC time window.
 * Replay (seq ≤ last_rx_seq[fp_recv], shared with BLE) is checked by the caller after this.
 * @returns {{ok:true, value:object}|{ok:false, error:string}}
 */
export function openNetBody({ key, body, srcIdHex, dstIdHex, now }) {
  const shapeErr = validateBody(body);
  if (shapeErr) return { ok: false, error: shapeErr };
  if (body.ts < now - NETLOC.headerTtlSec - NETLOC.skewSec || body.ts > now + NETLOC.skewSec) return { ok: false, error: 'stale' };
  const header = locHeader({ msgIdHex: body.mid, createdAt: body.ts, ttlSec: NETLOC.headerTtlSec, srcIdHex, dstIdHex });
  const frame = Buffer.concat([header, unb64u(body.n), unb64u(body.c)]);
  const o = openLoc({ key, frame });
  if (!o.ok) return o;
  return decodePlaintext(o.plaintext);
}

/** Writer helper: seal a plaintext for NET (header ttl_sec = 60). */
export function sealNet({ key, mailboxKey, msgIdHex, createdAt, srcIdHex, dstIdHex, plaintext, nonce }) {
  const header = locHeader({ msgIdHex, createdAt, ttlSec: NETLOC.headerTtlSec, srcIdHex, dstIdHex });
  const s = sealLoc({ key, header, plaintext, nonce });
  return buildPut({ mailboxKey, msgIdHex, createdAt, nonce, ciphertext: s.ciphertext, tag: s.tag });
}

// ---------------------------------------------------------------------------------------------
// Client policy (§NET.4). One decision per friend per tick.

/**
 * @param {object} s
 * @param {number} s.now
 * @param {boolean} s.netEnabled        build/server switch (false until the human lead picks a host)
 * @param {boolean} s.online
 * @param {boolean} s.appForeground     NET traffic only while the app is in the foreground (#4193)
 * @param {boolean} s.friendHasKey
 * @param {boolean} s.friendInBle       friend nearby over BLE (seen <= 60 s ago, RADAR-3 §4 rule 2) → BLE only, no NET
 * @param {boolean} s.sharingEnabled
 * @param {boolean} s.radarOpen
 * @param {number|null} s.netReqUntil   friend's FLAG_REQ via mailbox, answer window end
 * @param {{age:number, accuracyM:number}|null} s.ownFix
 * @param {number|null} s.lastPutAt
 * @param {number|null} s.lastGetAt
 * @returns {{put:null|{flags:number, coords:boolean}, get:boolean, reason:string}}
 */
export function netDecision(s) {
  const none = (reason) => ({ put: null, get: false, reason });
  if (!s.netEnabled) return none('net_disabled');
  if (!s.online) return none('offline');
  if (!s.appForeground) return none('background');
  if (!s.friendHasKey) return none('no_key');
  if (s.friendInBle) return none('ble_in_range');
  const requested = s.netReqUntil != null && s.now < s.netReqUntil;
  const fixOk =
    s.ownFix != null && s.ownFix.age >= 0 && s.ownFix.age <= RADAR3.ownFixMaxAgeSec && Number.isFinite(s.ownFix.accuracyM) && s.ownFix.accuracyM > 0;
  const putDue = s.lastPutAt == null || s.now - s.lastPutAt >= NETLOC.putIntervalSec;
  let put = null;
  if (putDue && (s.radarOpen || requested)) {
    const reqFlag = s.radarOpen ? RADAR3.flagReq : 0;
    if (s.sharingEnabled && fixOk) put = { flags: reqFlag, coords: true };
    else if (s.radarOpen) put = { flags: RADAR3.flagReq | RADAR3.flagNoFix, coords: false };
  }
  let get = false;
  if (s.radarOpen) get = s.lastGetAt == null || s.now - s.lastGetAt >= NETLOC.getIntervalSec;
  else if (s.sharingEnabled) get = s.lastGetAt == null || s.now - s.lastGetAt >= NETLOC.reqPollIntervalSec;
  const reason = put || get ? 'ok' : s.radarOpen || requested || s.sharingEnabled ? 'not_due' : 'idle';
  return { put, get, reason };
}

/**
 * On sharing toggle ON → OFF: friends whose mailbox may still hold our coordinates (PUT with coordinates
 * within the server TTL, 120 s) get one NET FLAG_STOP, which overwrites the blob at once.
 */
export function netStopTargets({ now, friends }) {
  return friends
    .filter((f) => f.hasKey && f.lastCoordsPutAt != null && now - f.lastCoordsPutAt <= NETLOC.serverTtlSec)
    .map((f) => f.id);
}

/** Receiver side of a NET plaintext: returns {netFix, netReqUntil} for this friend (RAM only). */
export function applyNet(prev, p, createdAt, now) {
  const out = { netFix: prev?.netFix ?? null, netReqUntil: prev?.netReqUntil ?? null };
  if (p.flags === RADAR3.flagStop) return { netFix: null, netReqUntil: null };
  if ((p.flags & RADAR3.flagReq) !== 0) out.netReqUntil = now + NETLOC.reqWindowSec;
  if ((p.flags & RADAR3.flagNoFix) === 0) {
    out.netFix = { lat: p.latE7 / 1e7, lon: p.lonE7 / 1e7, accuracyM: p.accuracyDm / 10, createdAt, rxAt: now };
  }
  return out;
}
