/**
 * TE-2 session layer: rotating advert token + bidirectional SUMMARY/OUTBOX session
 * (docs/spec/v1.4-session.md). Task `055fdf99`.
 *
 * This is the platform-neutral contract for an ADDITIVE BLE-SPEC change:
 *  - a rotating short token in the Android scan response / iOS foreground local name, so a peer
 *    that already knows the device can skip the `IDENTITY` connection (research rec. 3);
 *  - a `SUMMARY` characteristic (golomb-coded set of held `msg_id`s) + an `OUTBOX` notify path,
 *    so one connection exchanges what each side lacks, in both directions (research rec. 4).
 *
 * Nothing here renumbers an existing characteristic, frame, type or field: the two new
 * characteristics get new UUIDs, and the advert token is a hint that no field depends on
 * (SPEC §3.1 stays true).
 *
 * Pure functions, zero dependencies beyond node:crypto. iOS/Android adapters MUST reproduce
 * core/session/traces/session_vectors.json exactly before either native phase can be accepted.
 *
 * Numbers quoted in the spec are recomputed by `node core/session/gen_session.mjs` and by
 * node --test core/session/session.test.mjs; the "measured" figures there come from actually
 * building and querying filters, not from the formulas.
 */

import crypto from 'node:crypto';

/* ------------------------------------------------------------------------------------------------
 * Constants (spec §1, §2, §3)
 * ---------------------------------------------------------------------------------------------- */

export const SESSION = Object.freeze({
  /** Service + existing characteristics (SPEC §3, unchanged). */
  serviceUuid: '6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a00',
  /** v1.4 characteristic UUIDs. `…1a01` IDENTITY and `…1a02` INBOX keep their bytes. */
  summaryUuid: '6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a03',
  outboxUuid: '6c6e6b75-0000-4a1e-8b3a-0f3e5d2c1a04',
  /** Client Characteristic Configuration Descriptor (Bluetooth SIG 0x2902), for OUTBOX notify. */
  cccdUuid: '00002902-0000-1000-8000-00805f9b34fb',

  /** Token rotation. 900 s = today's Android RPA window, so the token never outlives the address. */
  tokenEpochSec: 900,
  tokenBytes: 6,
  /** Advert payload sizes. */
  advertPayloadBytes: 13,
  advertPrefixBytes: 10,
  iosLocalNameFullBytes: 10,
  iosLocalNameShortBytes: 4,
  iosLocalNamePrefix: 'lu1',
  /** Grace epochs in which the previous token still resolves (a peer that missed one rotation). */
  tokenGraceEpochs: 1,
  /** How long a learned (token -> user_id) binding stays usable without re-reading IDENTITY. */
  tokenCacheSec: 3600,

  /** SUMMARY value header (spec §2.2). */
  summaryHeaderBytes: 8,
  summaryMaxValueBytes: 512,
  summaryMaxItems: 255,
  summaryTargetEps: 1 / 512,
  /** Items per filter: the 256-slot queue plus the short-horizon dedup tail, capped. */
  summaryItemBudget: 255,
  summaryFamily: 'queue + recent dedup window',
  summaryRebuildSec: 30,
  summaryReadRetries: 2,
  summaryDigestRetries: 1,
  summaryPinMaxSec: 30,

  /** OUTBOX session limits (spec §3). */
  outboxMaxFramesPerGrant: 16,
  outboxDefaultCredit: 8,
  outboxMaxInflightPerMtu: 4,
  outboxRetryPerSession: 1,
  /** Negotiation is service discovery; no handshake bytes exist in v1.3 or v1.4. */
  modes: Object.freeze(['v14', 'v13']),
});

const VER = 1;
const ENC_GCS = 0x1;
const ENC_BLOOM = 0x2;

/** Flag bits in the advert payload byte 0 low nibble (spec §1.3). */
export const ADVERT_FLAGS = Object.freeze({
  hasWork: 0x1, // has at least one frame it may still offer to someone
  wantsPull: 0x2, // wants frames it lacks (i.e. its INBOX is not saturated / user is not paused)
  isPost: 0x4, // organizer relay post (TE-0 §6.1); never set by a phone
});

const MASK6 = 0x3f;

/* ------------------------------------------------------------------------------------------------
 * Small helpers
 * ---------------------------------------------------------------------------------------------- */

function fail(message) {
  throw new RangeError(message);
}

function sha256(...parts) {
  const h = crypto.createHash('sha256');
  for (const part of parts) h.update(part);
  return h.digest();
}

function hmac(key, ...parts) {
  const h = crypto.createHmac('sha256', key);
  for (const part of parts) h.update(part);
  return h.digest();
}

export function hexToBytes(hex, name = 'hex') {
  if (typeof hex !== 'string') fail(`${name} must be a hex string`);
  const clean = hex.startsWith('0x') ? hex.slice(2) : hex;
  if (clean.length % 2 !== 0 || /[^0-9a-fA-F]/.test(clean)) fail(`${name} is not valid hex`);
  return Buffer.from(clean, 'hex');
}

export function bytesToHex(buf) {
  return Buffer.from(buf).toString('hex');
}

function u8(n) {
  return Buffer.from([n & 0xff]);
}

function u16be(n) {
  const b = Buffer.alloc(2);
  b.writeUInt16BE(n, 0);
  return b;
}

function readU16be(buf, off) {
  return (buf[off] << 8) | buf[off + 1];
}

/* ------------------------------------------------------------------------------------------------
 * §1 Rotating short token (research rec. 3)
 * ---------------------------------------------------------------------------------------------- */

/** `epoch = floor(unix_seconds / 900)`, the rotation counter. */
export function epochOf(unixSeconds) {
  if (!Number.isFinite(unixSeconds)) fail('epochOf needs a finite unix time');
  return Math.floor(unixSeconds / SESSION.tokenEpochSec);
}

/**
 * Derive the token key for one peer relationship.
 *
 * `ikm` is an already-established shared secret:
 *  - paired friends: the LOC shared secret (X25519(y_priv, x_peer_pub), SPEC §7.3). Both sides can
 *    compute it without any new exchange or storage, so a friend resolves the token with no
 *    connection at all.
 *  - strangers: nothing. They learn the token by reading `IDENTITY` (unchanged v1.3 behaviour) and
 *    cache `token -> user_id`, which is what a v1.4 peer does anyway.
 *
 * Because the key never leaves the device, a passive observer that has never read `IDENTITY`
 * cannot test candidate tokens offline: unlike a token derived from `user_id` alone, capture plus
 * one later `IDENTITY` read does not unlock the past.
 */
export function tokenKey(ikm) {
  if (!ikm || ikm.length === 0) fail('tokenKey needs a non-empty shared secret');
  return crypto.hkdfSync('sha256', ikm, Buffer.alloc(32, 0), Buffer.from('linkup-tok-v1', 'ascii'), 32);
}

/** `tok = HMAC-SHA256(K_tok, be32(epoch))[0..6)` — 48 bits. */
export function tokenFor(key, epoch) {
  if (!Number.isInteger(epoch) || epoch < 0 || epoch > 0xffffffff) fail('epoch must be a u32 integer');
  return hmac(key, u32be(epoch)).subarray(0, SESSION.tokenBytes);
}

function u32be(n) {
  const b = Buffer.alloc(4);
  b.writeUInt32BE(n >>> 0, 0);
  return b;
}

/**
 * The 13-byte advert payload. Android carries it in the scan response as service data (AD type
 * 0x21) for the LINKUP UUID; iOS carries the first 10 bytes in its foreground local name.
 *
 * | off | size | field                                                        |
 * |     |      | ver_flags: hi nibble ver=0x1, lo nibble ADVERT_FLAGS         |
 * |  1  |  6   | token                                                        |
 * |  7  |  1   | epoch_lo = epoch & 0xFF (rotation hint, not a clock)          |
 * |  8  |  2   | summary_digest (u16) — the SUMMARY digest currently served    |
 * | 10  |  3   | reserved 0x00 (MUST be 0 on send, ignored on receive)         |
 */
export function advertPayload({ token, epoch, digest, flags = 0 }) {
  const tok = Buffer.from(token);
  if (tok.length !== SESSION.tokenBytes) fail(`token must be ${SESSION.tokenBytes} bytes`);
  if (!Number.isInteger(flags) || flags < 0 || flags > 0x0f) fail('flags must be a 4-bit value');
  // `epoch` is the rotation COUNTER (floor(unix_seconds / 900)), not a unix time: the caller derives
  // it with epochOf() once and uses the same counter for the token, so the two cannot disagree.
  if (!Number.isInteger(epoch) || epoch < 0) fail('epoch must be the rotation counter (use epochOf(unix_seconds))');
  const out = Buffer.alloc(SESSION.advertPayloadBytes, 0);
  out[0] = ((VER & 0x0f) << 4) | flags;
  tok.copy(out, 1);
  out[7] = epoch & 0xff;
  out.writeUInt16BE(digest & 0xffff, 8);
  return out;
}

export function parseAdvertPayload(buf) {
  const b = Buffer.from(buf);
  if (b.length !== SESSION.advertPayloadBytes) {
    return { ok: false, reason: 'length', ver: null, flags: 0, token: null, epochLo: null, digest: null };
  }
  const ver = (b[0] >> 4) & 0x0f;
  if (ver !== VER) return { ok: false, reason: 'version', ver, flags: 0, token: null, epochLo: null, digest: null };
  return {
    ok: true,
    reason: 'ok',
    ver,
    flags: {
      hasWork: (b[0] & ADVERT_FLAGS.hasWork) !== 0,
      wantsPull: (b[0] & ADVERT_FLAGS.wantsPull) !== 0,
      isPost: (b[0] & ADVERT_FLAGS.isPost) !== 0,
    },
    token: b.subarray(1, 7),
    epochLo: b[7],
    digest: readU16be(b, 8),
  };
}

/**
 * Android scan response: one AD structure, `len | 0x21 | 128-bit UUID | 13 bytes` = 31 bytes.
 * This is the whole legacy scan-response budget; the primary advertisement (flags + UUID) is
 * untouched, so an old scanner sees exactly what it sees today.
 */
export function androidScanResponse(payload) {
  const data = Buffer.from(payload);
  if (data.length !== SESSION.advertPayloadBytes) fail('scan-response payload must be 13 bytes');
  const uuid = hexToBytes(SESSION.serviceUuid.replace(/-/g, ''));
  // 1 len + 1 type + 16 uuid + 13 data = 31
  return {
    adType: 0x21,
    adLength: 1 + 1 + 16 + data.length,
    bytes: Buffer.concat([Buffer.from([1 + 1 + 16 + data.length, 0x21]), uuid, data]),
  };
}

/** Crockford base32, no padding, uppercase. 5 bits per character, MSB first. */
const CROCKFORD = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

function base32Encode(bytes) {
  let out = '';
  let acc = 0;
  let bits = 0;
  for (const byte of bytes) {
    acc = (acc << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      out += CROCKFORD[(acc >>> (bits - 5)) & 0x1f];
      bits -= 5;
    }
  }
  if (bits > 0) out += CROCKFORD[(acc << (5 - bits)) & 0x1f];
  return out;
}

function base32Decode(text) {
  const out = [];
  let acc = 0;
  let bits = 0;
  for (const ch of text.toUpperCase()) {
    const value = CROCKFORD.indexOf(ch);
    if (value < 0) return null;
    acc = (acc << 5) | value;
    bits += 5;
    if (bits >= 8) {
      out.push((acc >>> (bits - 8)) & 0xff);
      bits -= 8;
    }
  }
  return Buffer.from(out);
}

/**
 * iOS foreground local name. iOS apps cannot put service or manufacturer data in the
 * advertisement (SPEC §3.1), so the only carrier is `CBAdvertisementDataLocalNameKey`.
 *
 *   full  form: "lu1" + base32(payload[0..10))            = 3 + 16 = 19 chars
 *   short form: "lu1" + base32(ver_flags || token[0..4))  = 3 +  8 = 11 chars
 *
 * The full form loses `reserved`; the short form loses the token tail and the digest, so a peer
 * using it falls back to a token-prefix match plus one `IDENTITY` read for strangers. Which form
 * a device may use is a device-spike measurement (§5), not an assumption.
 */
export function iosLocalName(payload, form = 'full') {
  const p = Buffer.from(payload);
  if (p.length !== SESSION.advertPayloadBytes) fail('local-name payload must be 13 bytes');
  if (form === 'full') return SESSION.iosLocalNamePrefix + base32Encode(p.subarray(0, 10));
  if (form === 'short') {
    return SESSION.iosLocalNamePrefix + base32Encode(Buffer.concat([p.subarray(0, 1), p.subarray(1, 5)]));
  }
  fail("form must be 'full' or 'short'");
}

export function parseLocalName(name) {
  const text = String(name ?? '');
  if (!text.startsWith(SESSION.iosLocalNamePrefix)) return { ok: false, reason: 'prefix' };
  const body = text.slice(SESSION.iosLocalNamePrefix.length);
  if (body.length === 16) {
    const bytes = base32Decode(body);
    if (!bytes || bytes.length < 10) return { ok: false, reason: 'encoding' };
    const ver = (bytes[0] >> 4) & 0x0f;
    if (ver !== VER) return { ok: false, reason: 'version' };
    return {
      ok: true,
      reason: 'ok',
      form: 'full',
      flags: {
        hasWork: (bytes[0] & ADVERT_FLAGS.hasWork) !== 0,
        wantsPull: (bytes[0] & ADVERT_FLAGS.wantsPull) !== 0,
        isPost: (bytes[0] & ADVERT_FLAGS.isPost) !== 0,
      },
      token: bytes.subarray(1, 7),
      epochLo: bytes[7],
      digest: readU16be(bytes, 8),
    };
  }
  if (body.length === 8) {
    const bytes = base32Decode(body);
    if (!bytes || bytes.length < 5) return { ok: false, reason: 'encoding' };
    const ver = (bytes[0] >> 4) & 0x0f;
    if (ver !== VER) return { ok: false, reason: 'version' };
    return {
      ok: true,
      reason: 'ok',
      form: 'short',
      flags: {
        hasWork: (bytes[0] & ADVERT_FLAGS.hasWork) !== 0,
        wantsPull: (bytes[0] & ADVERT_FLAGS.wantsPull) !== 0,
        isPost: (bytes[0] & ADVERT_FLAGS.isPost) !== 0,
      },
      token: bytes.subarray(1, 5),
      epochLo: null,
      digest: null,
    };
  }
  return { ok: false, reason: 'length' };
}

/**
 * Is this advert a rotation of the device we already know, or a new peer?
 *
 * `cached` is the local binding: `{ token, epochLo, user_id }` for the last advert of that
 * peripheral handle, or null. `expect` is the token computed from a paired friend's `K_tok` (null
 * for strangers). Returns a decision the caller must act on, never a guess:
 *
 *   friend      — the peer's token matches a pair-derived token: no IDENTITY read, no connection.
 *   same_epoch  — same token, same epoch_lo: same device, nothing changed.
 *   rotated     — epoch_lo advanced by 1..grace and (friend path) the new token verifies: same
 *                 device, rebind the cache; no IDENTITY read.
 *   new_peer    — different token, no friend match: treat as a device we have never seen; one
 *                 IDENTITY read (exactly today's cost) unless has_work is clear.
 *   stale       — epoch_lo went backwards: an old capture or a replayed advert; ignore.
 *   unreadable  — payload/name could not be parsed; behave as v1.3.
 */
export function rotationDecision({ cached = null, observed, expect = null }) {
  const obs = observed;
  if (!obs || !obs.ok) return { decision: 'unreadable', readIdentity: false, rebind: false };
  if (expect && Buffer.from(expect).equals(Buffer.from(obs.token))) {
    return { decision: 'friend', readIdentity: false, rebind: true };
  }
  if (!cached) return { decision: 'new_peer', readIdentity: obs.flags.hasWork || obs.flags.wantsPull, rebind: false };
  const sameToken = Buffer.from(cached.token).equals(Buffer.from(obs.token));
  if (sameToken) {
    const drift = ((obs.epochLo - cached.epochLo) & 0xff) + 0;
    if (drift === 0) return { decision: 'same_epoch', readIdentity: false, rebind: false };
    if (drift > 0 && drift <= SESSION.tokenGraceEpochs) return { decision: 'same_epoch', readIdentity: false, rebind: true };
    // A token that has not rotated while the epoch byte moved more than the grace window is
    // either a stale capture or two devices sharing a handle: refuse to guess.
    return { decision: 'unreadable', readIdentity: false, rebind: false };
  }
  const drift = ((obs.epochLo - cached.epochLo) & 0xff) + 0;
  if (drift !== 0 && drift <= SESSION.tokenGraceEpochs) {
    return { decision: 'rotated', readIdentity: false, rebind: true };
  }
  return { decision: 'new_peer', readIdentity: true, rebind: false };
}

/* ------------------------------------------------------------------------------------------------
 * §2 SUMMARY: golomb-coded set (mandatory) and split-block-free Bloom (optional), over 32-bit
 * mapped msg_ids.
 * ---------------------------------------------------------------------------------------------- */

/** Where the filter parameters come from: n is the live set size, bounded by `summaryItemBudget`. */
export function summaryParams(n) {
  if (!Number.isInteger(n) || n < 0) fail('n must be a non-negative integer');
  if (n === 0) return { F: 8, P: 1 };
  const eps = SESSION.summaryTargetEps;
  const fRaw = Math.ceil(Math.log2(n / eps));
  const F = Math.min(32, Math.max(8, fRaw));
  const pRaw = Math.round(Math.log2(((1 << F) / n) * Math.LN2));
  const P = Math.min(24, Math.max(1, pRaw));
  return { F, P };
}

/** Map an 8-byte msg_id into [0, 2^F) — the only source of false positives (see spec §2.4). */
export function mapId(idHex, F) {
  const id = hexToBytes(idHex, 'msg_id');
  if (id.length !== 8) fail('msg_id must be 8 bytes');
  const h = sha256(Buffer.from('linkup-sum-v1', 'ascii'), id);
  const lo = h.readBigUInt64LE(0);
  const universe = 1n << BigInt(F);
  return Number((lo * universe) >> 64n);
}

function bitWriter() {
  const bytes = [];
  let acc = 0; // bits are packed LSB-first within each byte
  let nbits = 0;
  return {
    push(bit) {
      if (bit) acc |= 1 << nbits;
      nbits += 1;
      if (nbits === 8) {
        bytes.push(acc);
        acc = 0;
        nbits = 0;
      }
    },
    pushBits(value, count) {
      for (let i = count - 1; i >= 0; i -= 1) this.push((value >>> i) & 1);
    },
    finish() {
      if (nbits > 0) bytes.push(acc);
      return Buffer.from(bytes);
    },
    get bits() {
      return bytes.length * 8 + nbits;
    },
  };
}

function bitReader(buf) {
  let idx = 0; // bit index
  return {
    read() {
      if (idx >= buf.length * 8) return null;
      const bit = (buf[idx >> 3] >> (idx & 7)) & 1;
      idx += 1;
      return bit;
    },
    readBits(count) {
      let v = 0;
      for (let i = 0; i < count; i += 1) {
        const bit = this.read();
        if (bit === null) return null;
        v = (v << 1) | bit;
      }
      return v;
    },
    get consumedBits() {
      return idx;
    },
  };
}

/**
 * Encode a sorted, deduplicated list of mapped values with Golomb-Rice parameter P.
 * Code for each delta: `q` zero bits, one 1 bit, then the P-bit remainder MSB first.
 * Bits are packed into bytes least-significant-bit first.
 */
export function gcsEncode(values, P) {
  const w = bitWriter();
  let prev = 0;
  for (const value of values) {
    const delta = value - prev;
    if (delta < 0) fail('gcs values must be sorted ascending');
    const q = delta >>> P;
    for (let i = 0; i < q; i += 1) w.push(0);
    w.push(1);
    if (P > 0) w.pushBits(delta & ((1 << P) - 1), P);
    prev = value;
  }
  const bytes = w.finish();
  return { bytes, bits: w.bits, payloadBytes: bytes.length };
}

export function gcsDecode(bytes, P, n) {
  const r = bitReader(Buffer.from(bytes));
  const values = [];
  let prev = 0;
  for (let i = 0; i < n; i += 1) {
    let q = 0;
    for (;;) {
      const bit = r.read();
      if (bit === null) return { ok: false, reason: 'truncated', values };
      if (bit === 1) break;
      q += 1;
      if (q > (1 << 24)) return { ok: false, reason: 'unary_overflow', values };
    }
    const rem = P > 0 ? r.readBits(P) : 0;
    if (rem === null) return { ok: false, reason: 'truncated', values };
    prev += q * (1 << P) + rem;
    values.push(prev);
  }
  return { ok: true, reason: 'ok', values };
}

/** Build the SUMMARY characteristic value. `ids` are 8-byte lowercase hex msg_ids. */
export function buildSummary(ids, { enc = ENC_GCS, now = 0 } = {}) {
  const uniq = [...new Set(ids.map((id) => id.toLowerCase()))];
  if (uniq.length > SESSION.summaryMaxItems) fail(`SUMMARY holds at most ${SESSION.summaryMaxItems} ids`);
  const offered = uniq.length;
  const { F, P } = summaryParams(offered);
  const mapped = uniq.map((id) => mapId(id, F));
  const uniqueValues = [...new Set(mapped)].sort((a, b) => a - b);
  // `n` is the number of DISTINCT MAPPED VALUES actually encoded, not the number of ids offered:
  // two ids that map to the same F-bit value collapse into one code word. Storing the offered count
  // would make the decoder read past the end of the stream and every query would return "unknown".
  const n = uniqueValues.length > 0 ? offered : 0;
  const header = Buffer.alloc(SESSION.summaryHeaderBytes, 0);
  header[0] = ((VER & 0x0f) << 4) | enc;
  header[1] = n;
  let payload;
  if (enc === ENC_GCS) {
    header[2] = F;
    header[3] = P;
    header[1] = uniqueValues.length;
    payload = uniqueValues.length === 0 ? Buffer.alloc(0) : gcsEncode(uniqueValues, P).bytes;
  } else if (enc === ENC_BLOOM) {
    // The Bloom length lives in one header byte, so it cannot exceed 255 B: at 255 items that is
    // 8.0 bits/item, and the measured false-positive rate doubles as the reason GCS is the
    // mandatory encoding (spec §2.4 table).
    const filterBytes = Math.min(255, Math.max(8, Math.ceil((n * 10) / 8)));
    const k = Math.min(16, Math.max(1, Math.round((filterBytes * 8 * Math.LN2) / Math.max(1, n))));
    header[2] = filterBytes;
    header[3] = k;
    payload = bloomBits(uniq, filterBytes, k);
  } else {
    fail('enc must be 0x1 (GCS) or 0x2 (Bloom)');
  }
  header.writeUInt16BE(payload.length, 4);
  const withZeroDigest = Buffer.concat([header, payload]);
  const digest = readU16be(sha256(withZeroDigest), 0);
  withZeroDigest.writeUInt16BE(digest, 6);
  return withZeroDigest;
}

function bloomIndexes(idHex, filterBytes, k) {
  const id = hexToBytes(idHex, 'msg_id');
  const h = sha256(Buffer.from('linkup-bloom-v1', 'ascii'), id);
  const m = filterBytes * 8;
  // `| 1` makes the stride odd so the probe sequence visits distinct slots while it is shorter
  // than m (m is a power of two); `>>> 0` keeps it UNSIGNED — a signed stride produced negative
  // slot indexes, which silently wrote nothing and made half the members unreadable.
  const h1 = h.readUInt32BE(0);
  const h2 = (h.readUInt32BE(4) | 1) >>> 0;
  const out = [];
  for (let i = 0; i < k; i += 1) out.push((h1 + i * h2) % m);
  return out;
}

function bloomBits(ids, filterBytes, k) {
  const bits = Buffer.alloc(filterBytes, 0);
  for (const id of ids) {
    for (const idx of bloomIndexes(id, filterBytes, k)) bits[idx >> 3] |= 1 << (idx & 7);
  }
  return bits;
}

/** Parse the 8-byte header; returns the offsets the read procedure needs. */
export function parseSummary(buf) {
  const b = Buffer.from(buf ?? []);
  if (b.length < SESSION.summaryHeaderBytes) return { ok: false, reason: 'short_header' };
  const ver = (b[0] >> 4) & 0x0f;
  const enc = b[0] & 0x0f;
  if (ver !== VER) return { ok: false, reason: 'version' };
  if (enc !== ENC_GCS && enc !== ENC_BLOOM) return { ok: false, reason: 'encoding' };
  const n = b[1];
  const paramA = b[2];
  const paramB = b[3];
  const payloadLen = readU16be(b, 4);
  const digest = readU16be(b, 6);
  if (SESSION.summaryHeaderBytes + payloadLen > SESSION.summaryMaxValueBytes) return { ok: false, reason: 'oversize' };
  if (n > 0 && payloadLen === 0) return { ok: false, reason: 'missing_payload' };
  if (enc === ENC_BLOOM && (paramA < 8 || paramA > 255 || paramA !== payloadLen)) return { ok: false, reason: 'bad_bloom_len' };
  if (enc === ENC_BLOOM && (paramB < 1 || paramB > 16)) return { ok: false, reason: 'bad_k' };
  if (enc === ENC_GCS && (paramA < 8 || paramA > 32)) return { ok: false, reason: 'bad_F' };
  if (enc === ENC_GCS && (paramB < 1 || paramB > 24)) return { ok: false, reason: 'bad_P' };
  return {
    ok: true,
    reason: 'ok',
    ver,
    enc,
    encName: enc === ENC_GCS ? 'gcs' : 'bloom',
    n,
    paramA,
    paramB,
    payloadLen,
    digest,
    totalBytes: SESSION.summaryHeaderBytes + payloadLen,
    payloadOffset: SESSION.summaryHeaderBytes,
  };
}

/** Recompute the digest over an assembled value; a mismatch means a torn read. */
export function summaryDigest(buf) {
  const b = Buffer.from(buf);
  if (b.length < SESSION.summaryHeaderBytes) return null;
  const zeroed = Buffer.from(b);
  zeroed.writeUInt16BE(0, 6);
  return readU16be(sha256(zeroed), 0);
}

export function summaryMatchesDigest(buf) {
  const b = Buffer.from(buf);
  if (b.length < SESSION.summaryHeaderBytes) return false;
  return summaryDigest(b) === readU16be(b, 6);
}

function summaryPayload(buf) {
  const parsed = parseSummary(buf);
  if (!parsed.ok) return null;
  const b = Buffer.from(buf);
  if (b.length < parsed.totalBytes) return null;
  return { parsed, payload: b.subarray(parsed.payloadOffset, parsed.payloadOffset + parsed.payloadLen) };
}

/** Membership test. `true` means "may hold it"; a false positive costs one duplicate frame. */
export function summaryContains(buf, idHex) {
  const p = summaryPayload(buf);
  if (!p) return null;
  const { parsed, payload } = p;
  if (parsed.n === 0) return false;
  if (parsed.enc === ENC_GCS) {
    const F = parsed.paramA;
    const P = parsed.paramB;
    const target = mapId(idHex, F);
    const decoded = gcsDecode(payload, P, parsed.n);
    if (!decoded.ok) return null;
    return decoded.values.includes(target);
  }
  const filterBytes = parsed.paramA;
  const k = parsed.paramB;
  if (filterBytes === 0 || payload.length < filterBytes) return null;
  for (const idx of bloomIndexes(idHex, filterBytes, k)) {
    if ((payload[idx >> 3] & (1 << (idx & 7))) === 0) return false;
  }
  return true;
}

/** Exact-set membership, for tests and for the spec's measured false-positive table only. */
export function exactMembership(ids, idHex) {
  return ids.map((id) => id.toLowerCase()).includes(idHex.toLowerCase());
}

/* ------------------------------------------------------------------------------------------------
 * §3 OUTBOX: what the peripheral offers the central, in what order, under what credit.
 * ---------------------------------------------------------------------------------------------- */

/**
 * Session mode from service discovery alone. There is no handshake byte in v1.3 and none is added:
 * an old peer simply has no `SUMMARY`/`OUTBOX`, and except for service discovery nothing new is
 * ever put on the wire.
 */
export function sessionMode(characteristicUuids) {
  const set = new Set((characteristicUuids ?? []).map((u) => String(u).toLowerCase()));
  return set.has(SESSION.summaryUuid) && set.has(SESSION.outboxUuid) ? 'v14' : 'v13';
}

/** SPEC §6.2 eligibility, unchanged. Kept here so the OUTBOX plan cannot drift from v1.3. */
export function isEligible(frame, peerUserId) {
  const peer = peerUserId.toLowerCase();
  if (frame.sentTo?.includes(peer)) return false;
  if (frame.srcId === peer) return false;
  if (frame.hopTrace?.includes(peer)) return false;
  if (frame.hopCount >= frame.maxHops && frame.type !== 'BCAST' && frame.dstId !== peer) return false;
  return true;
}

/**
 * Order and filter what the peripheral notifies.
 *
 * 1. v1.3 eligibility (§6.2) — never overridden: a `dst` frame is always offered, and an own frame
 *    is never withheld from a peer that lacks it.
 * 2. If the central's SUMMARY is usable, drop ids it says it holds ("peer_has_it").
 * 3. Order: `dst_id == P` first, then own-origin before relayed, then newest `created_at` first,
 *    then `msg_id` ascending as the deterministic tiebreak.
 * 4. Cut at `credit` (the central's granted window), never above `outboxMaxFramesPerGrant`.
 */
export function outboxPlan({ frames, peerUserId, peerSummary = null, credit = SESSION.outboxDefaultCredit }) {
  const usable = peerSummary === null ? null : parseSummary(peerSummary);
  const summaryOk = usable !== null && usable.ok && summaryMatchesDigest(peerSummary);
  const cap = Math.max(0, Math.min(credit, SESSION.outboxMaxFramesPerGrant));
  const ranked = [];
  const held = [];
  for (const frame of frames) {
    if (!isEligible(frame, peerUserId)) {
      held.push({ msgId: frame.msgId, reason: 'not_eligible' });
      continue;
    }
    if (summaryOk && summaryContains(peerSummary, frame.msgId) === true) {
      held.push({ msgId: frame.msgId, reason: 'peer_has_it' });
      continue;
    }
    ranked.push(frame);
  }
  const peer = peerUserId.toLowerCase();
  ranked.sort((a, b) => {
    const dst = (f) => (f.dstId === peer ? 0 : 1);
    if (dst(a) !== dst(b)) return dst(a) - dst(b);
    const own = (f) => (f.origin === 'own' ? 0 : 1);
    if (own(a) !== own(b)) return own(a) - own(b);
    if (a.createdAt !== b.createdAt) return b.createdAt - a.createdAt;
    return a.msgId < b.msgId ? -1 : a.msgId > b.msgId ? 1 : 0;
  });
  const send = ranked.slice(0, cap).map((f) => f.msgId);
  for (const f of ranked.slice(cap)) held.push({ msgId: f.msgId, reason: 'no_credit' });
  return {
    mode: summaryOk ? 'summary_filtered' : 'push_all',
    summaryUsed: summaryOk,
    send,
    held: held.sort((a, b) => (a.msgId < b.msgId ? -1 : a.msgId > b.msgId ? 1 : 0)),
    creditUsed: send.length,
    creditLeft: cap - send.length,
  };
}

/** How many frames/bytes may be in flight before the peripheral must wait. */
export function inflightBudget(mtu) {
  const w = Math.max(20, Math.min(512, mtu - 3));
  return { bytes: SESSION.outboxMaxInflightPerMtu * w, chunkBytes: w };
}

/**
 * Both phones reached for each other at the same time. One link carries both directions, so the
 * second link is pure waste: the lower `user_id` keeps being the central, the higher one drops its
 * own attempt and treats the peer as unreachable for the existing 10 s cooldown (SPEC §3.3).
 */
export function linkArbiter(localUserId, peerUserId) {
  const local = hexToBytes(localUserId, 'local user_id');
  const peer = hexToBytes(peerUserId, 'peer user_id');
  if (local.length !== 8 || peer.length !== 8) fail('user_id must be 8 bytes');
  return Buffer.compare(local, peer) < 0 ? 'keep_central' : 'abandon';
}

export const __internals = Object.freeze({ ENC_GCS, ENC_BLOOM, VER, base32Encode, base32Decode, bloomIndexes });
