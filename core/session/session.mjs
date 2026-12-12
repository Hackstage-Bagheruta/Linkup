/**
 * TE-2 (BLE-SPEC v1.5): rotating advertisement token + bidirectional SUMMARY/OUTBOX session.
 *
 * Reference implementation of docs/spec/TE-2-session.md. Pure, zero-dependency beyond node:crypto.
 * No app code and no wire-frame change: these are optional GATT characteristics and an
 * advertisement hint. Older peers keep the v1.3 push-only path.
 *
 * This module is the shared reference for the fixtures and for the iOS/Android ports. It is NOT
 * imported by the apps until the human lead approves the spec.
 */

import crypto from 'node:crypto';

export const SESSION_CONSTANTS = Object.freeze({
  tokenEpochSec: 900,
  tokenBytes: 6,
  summaryDomain: 'linkup-summary-v1',
  summaryVersion: 1,
  summaryDefaultBitsPerId: 10,
  summaryDefaultHashCount: 4,
  summaryMinBitsPerId: 8,
  summaryMaxBitsPerId: 16,
  summaryMinHashCount: 1,
  summaryMaxHashCount: 8,
  summaryMaxIds: 4096,
  // ATT caps one attribute value at 512 bytes (Core Spec Vol 3 Part F 3.2.9): 20-byte header + 492.
  summaryMaxValueBytes: 512,
  summaryHeaderBytes: 20,
  summaryMaxFilterBytes: 492,
  summarySaltBytes: 4,
  summaryChunkHeaderBytes: 4,
  summaryChunkTimeoutMs: 2000,
  adFlags: Object.freeze({ hasWork: 0x01, wantsPull: 0x02, isPost: 0x04 }),
  adReservedMask: 0xf8,
  localNamePrefix: 'LU',
});

const HEX16 = /^[0-9a-f]{16}$/;
const HEX8 = /^[0-9a-f]{8}$/;

export function isUserIdHex(value) {
  return typeof value === 'string' && HEX16.test(value);
}

export function epochFor(unixSec) {
  if (!Number.isFinite(unixSec) || unixSec < 0) throw new RangeError('unixSec must be a non-negative number');
  return Math.floor(unixSec / SESSION_CONSTANTS.tokenEpochSec);
}

const TOKEN_HEX12 = /^[0-9a-f]{12}$/;

/**
 * Token for one epoch: 6 CSPRNG bytes, generated locally and stored on the phone. It is NOT derivable
 * from the public user_id, so a passive sniffer cannot recompute it from a src_id/dst_id seen in a
 * relayed frame (review B3).
 */
export function tokenForEpoch(epoch, rng = crypto.randomBytes) {
  if (!Number.isInteger(epoch) || epoch < 0) throw new RangeError('epoch must be a non-negative integer');
  const bytes = rng(SESSION_CONSTANTS.tokenBytes);
  if (!Buffer.isBuffer(bytes) || bytes.length !== SESSION_CONSTANTS.tokenBytes) {
    throw new RangeError('rng must return 6 bytes');
  }
  return Buffer.from(bytes).toString('hex');
}

/**
 * Local per-identity token ring. `tokenFor(unixSec)` returns the token for that 15-min epoch, creating
 * it with the injected RNG on first use. The phone persists the ring; rotate the advertising address
 * when the ring advances to a new epoch.
 */
export class TokenRing {
  constructor(userIdHex, { rng = crypto.randomBytes } = {}) {
    if (!isUserIdHex(userIdHex)) throw new RangeError('user_id must be 16 lowercase hex chars');
    this.userId = userIdHex;
    this.rng = rng;
    this.tokens = new Map();
  }

  tokenFor(unixSec) {
    const epoch = epochFor(unixSec);
    if (!this.tokens.has(epoch)) this.tokens.set(epoch, tokenForEpoch(epoch, this.rng));
    return this.tokens.get(epoch);
  }
}

/**
 * Receiver cache learned from IDENTITY reads: (user_id, epoch) -> token, plus the reverse lookup so a
 * token in an advertisement can be resolved without connecting. Current/previous/next epoch accepted
 * (<= 15 min clock skew); an unknown token means "connect and read IDENTITY", never "drop the peer".
 */
export class TokenCache {
  constructor() {
    this.byUser = new Map();
    this.byToken = new Map();
  }

  learn(userIdHex, tokenHex, unixSec) {
    if (!isUserIdHex(userIdHex)) throw new RangeError('user_id must be 16 lowercase hex chars');
    if (typeof tokenHex !== 'string' || !TOKEN_HEX12.test(tokenHex)) throw new RangeError('token must be 12 lowercase hex chars');
    const epoch = epochFor(unixSec);
    if (!this.byUser.has(userIdHex)) this.byUser.set(userIdHex, new Map());
    this.byUser.get(userIdHex).set(epoch, tokenHex);
    this.byToken.set(`${tokenHex}:${epoch}`, userIdHex);
  }

  accepts(userIdHex, tokenHex, unixSec) {
    if (typeof tokenHex !== 'string' || !TOKEN_HEX12.test(tokenHex)) return false;
    const epochs = this.byUser.get(userIdHex);
    if (!epochs) return false;
    const now = epochFor(unixSec);
    for (const delta of [-1, 0, 1]) {
      const epoch = now + delta;
      if (epoch >= 0 && epochs.get(epoch) === tokenHex) return true;
    }
    return false;
  }

  /** Resolve an advertised token to a known user_id at the current/previous/next epoch. */
  userForToken(tokenHex, unixSec) {
    if (typeof tokenHex !== 'string' || !TOKEN_HEX12.test(tokenHex)) return null;
    const now = epochFor(unixSec);
    for (const delta of [-1, 0, 1]) {
      const epoch = now + delta;
      if (epoch < 0) continue;
      const userId = this.byToken.get(`${tokenHex}:${epoch}`);
      if (userId) return userId;
    }
    return null;
  }
}

function normalizeFlags(flags = {}) {
  let byte = 0;
  if (flags.hasWork) byte |= SESSION_CONSTANTS.adFlags.hasWork;
  if (flags.wantsPull) byte |= SESSION_CONSTANTS.adFlags.wantsPull;
  if (flags.isPost) byte |= SESSION_CONSTANTS.adFlags.isPost;
  return byte & 0xff;
}

/** summary_tag = SHA-256(summary_value)[0..2]; 0x0000 means "no SUMMARY / unknown" (review B2). */
export function summaryTagFor(summaryValue) {
  if (summaryValue == null) return Buffer.alloc(2);
  const hash = crypto.createHash('sha256').update(Buffer.from(summaryValue)).digest();
  return normalizeSummaryTag(hash.subarray(0, 2));
}

/** A real tag of 0x0000 is mapped to 0x0001 so it never looks like "no SUMMARY" (review nit #4264). */
export function normalizeSummaryTag(tag) {
  const buf = Buffer.from(tag);
  if (buf.length !== 2) throw new RangeError('summary_tag must be 2 bytes');
  return buf[0] === 0 && buf[1] === 0 ? Buffer.from([0x00, 0x01]) : buf;
}

/** Android scan-response service data: token(6) || flags(1) || summary_tag(2) = 9 bytes. */
export function advertisementPayload(tokenHex, flags = {}, summaryValue = null) {
  if (typeof tokenHex !== 'string' || !TOKEN_HEX12.test(tokenHex)) throw new RangeError('token must be 12 lowercase hex chars');
  const token = Buffer.from(tokenHex, 'hex');
  const flagByte = normalizeFlags(flags);
  return Buffer.concat([token, Buffer.from([flagByte]), summaryTagFor(summaryValue)]);
}

export function decodeAdvertisementPayload(payload) {
  const buf = Buffer.from(payload);
  if (buf.length !== 9) return null;
  const flags = buf[6];
  if ((flags & SESSION_CONSTANTS.adReservedMask) !== 0) return null;
  return {
    token: buf.subarray(0, 6).toString('hex'),
    flags: {
      hasWork: (flags & SESSION_CONSTANTS.adFlags.hasWork) !== 0,
      wantsPull: (flags & SESSION_CONSTANTS.adFlags.wantsPull) !== 0,
      isPost: (flags & SESSION_CONSTANTS.adFlags.isPost) !== 0,
    },
    summaryTag: buf.subarray(7, 9).toString('hex'),
  };
}

// Crockford base32, no padding. 7 bytes -> 12 chars; local name = "LU" + 12 = 14 chars.
const B32 = '0123456789ABCDEFGHJKMNPQRSTVWXYZ';

export function base32Encode(bytes) {
  const buf = Buffer.from(bytes);
  let bits = 0;
  let value = 0;
  let out = '';
  for (const byte of buf) {
    value = (value << 8) | byte;
    bits += 8;
    while (bits >= 5) {
      out += B32[(value >>> (bits - 5)) & 31];
      bits -= 5;
    }
  }
  if (bits > 0) out += B32[(value << (5 - bits)) & 31];
  return out;
}

/** iOS foreground local name: "LU" + base32(token(6) || flags(1)) = 14 bytes. */
export function localNameFor(tokenHex, flags = {}) {
  if (typeof tokenHex !== 'string' || !TOKEN_HEX12.test(tokenHex)) throw new RangeError('token must be 12 lowercase hex chars');
  const token = Buffer.from(tokenHex, 'hex');
  const flagByte = normalizeFlags(flags);
  return SESSION_CONSTANTS.localNamePrefix + base32Encode(Buffer.concat([token, Buffer.from([flagByte])]));
}

export function decodeLocalName(name) {
  if (typeof name !== 'string' || !name.startsWith(SESSION_CONSTANTS.localNamePrefix)) return null;
  const body = name.slice(SESSION_CONSTANTS.localNamePrefix.length);
  if (body.length !== 12) return null;
  let bits = 0;
  let value = 0;
  const bytes = [];
  for (const ch of body) {
    const idx = B32.indexOf(ch);
    if (idx < 0) return null;
    value = (value << 5) | idx;
    bits += 5;
    if (bits >= 8) {
      bytes.push((value >>> (bits - 8)) & 0xff);
      bits -= 8;
    }
  }
  if (bytes.length !== 7) return null;
  const buf = Buffer.from(bytes);
  const flags = buf[6];
  if ((flags & SESSION_CONSTANTS.adReservedMask) !== 0) return null;
  return {
    token: buf.subarray(0, 6).toString('hex'),
    flags: {
      hasWork: (flags & SESSION_CONSTANTS.adFlags.hasWork) !== 0,
      wantsPull: (flags & SESSION_CONSTANTS.adFlags.wantsPull) !== 0,
      isPost: (flags & SESSION_CONSTANTS.adFlags.isPost) !== 0,
    },
  };
}

function validateSummaryOptions(bitsPerId, hashCount, idCount) {
  if (!Number.isInteger(bitsPerId) || bitsPerId < SESSION_CONSTANTS.summaryMinBitsPerId || bitsPerId > SESSION_CONSTANTS.summaryMaxBitsPerId) {
    throw new RangeError('bits_per_id out of range');
  }
  if (!Number.isInteger(hashCount) || hashCount < SESSION_CONSTANTS.summaryMinHashCount || hashCount > SESSION_CONSTANTS.summaryMaxHashCount) {
    throw new RangeError('hash_count out of range');
  }
  if (!Number.isInteger(idCount) || idCount < 0 || idCount > SESSION_CONSTANTS.summaryMaxIds) {
    throw new RangeError('id_count out of range');
  }
}

/** Bloom filter length in bytes for n ids, rounded up. Rejects values above the 492-byte ATT cap. */
export function filterBytesFor(idCount, bitsPerId = SESSION_CONSTANTS.summaryDefaultBitsPerId) {
  if (!Number.isInteger(idCount) || idCount < 0 || idCount > SESSION_CONSTANTS.summaryMaxIds) {
    throw new RangeError('id_count out of range');
  }
  if (!Number.isInteger(bitsPerId) || bitsPerId < SESSION_CONSTANTS.summaryMinBitsPerId || bitsPerId > SESSION_CONSTANTS.summaryMaxBitsPerId) {
    throw new RangeError('bits_per_id out of range');
  }
  const bytes = Math.ceil((idCount * bitsPerId) / 8);
  if (bytes > SESSION_CONSTANTS.summaryMaxFilterBytes) throw new RangeError('filter too large');
  return bytes;
}

/** Bloom hash pair for one msg_id: h1 = BE_u32(H[0..3]), h2 = (BE_u32(H[4..7]) | 1) as unsigned. */
export function summaryHash(salt, msgId) {
  const hash = crypto
    .createHash('sha256')
    .update(SESSION_CONSTANTS.summaryDomain, 'utf8')
    .update(salt)
    .update(msgId)
    .digest();
  return { h1: hash.readUInt32BE(0), h2: (hash.readUInt32BE(4) | 1) >>> 0 };
}

/**
 * Build a SUMMARY value:
 *   ver(1) flags(1) bits(1) k(1) id_count(2 BE) filter_len(2 BE) owner_id(8) salt(4) filter
 * `msgIds` are 8-byte Buffers (or 16-char hex strings).
 */
export function buildSummary(ownerIdHex, msgIds, options = {}) {
  if (!isUserIdHex(ownerIdHex)) throw new RangeError('owner_id must be 16 lowercase hex chars');
  const bitsPerId = options.bitsPerId ?? SESSION_CONSTANTS.summaryDefaultBitsPerId;
  const hashCount = options.hashCount ?? SESSION_CONSTANTS.summaryDefaultHashCount;
  const salt = options.salt ? Buffer.from(options.salt, 'hex') : crypto.randomBytes(SESSION_CONSTANTS.summarySaltBytes);
  if (salt.length !== SESSION_CONSTANTS.summarySaltBytes) throw new RangeError('salt must be 4 bytes');
  const ids = (msgIds ?? []).map((v) => {
    if (Buffer.isBuffer(v)) {
      if (v.length !== 8) throw new RangeError('msg_id must be 8 bytes');
      return v;
    }
    if (typeof v === 'string' && /^[0-9a-f]{16}$/.test(v)) return Buffer.from(v, 'hex');
    throw new RangeError('msg_id must be 8-byte Buffer or 16 hex chars');
  });
  validateSummaryOptions(bitsPerId, hashCount, ids.length);
  const filterLen = filterBytesFor(ids.length, bitsPerId);
  if (filterLen > SESSION_CONSTANTS.summaryMaxFilterBytes) throw new RangeError('filter too large');
  const filter = Buffer.alloc(filterLen);
  const m = filterLen * 8;
  for (const id of ids) {
    const { h1, h2 } = summaryHash(salt, id);
    for (let i = 0; i < hashCount; i += 1) {
      const bit = (h1 + i * h2) % m;
      filter[bit >> 3] |= 1 << (bit & 7);
    }
  }
  const header = Buffer.alloc(20);
  header[0] = SESSION_CONSTANTS.summaryVersion;
  header[1] = 0x01; // bit0: owner_id present
  header[2] = bitsPerId;
  header[3] = hashCount;
  header.writeUInt16BE(ids.length, 4);
  header.writeUInt16BE(filterLen, 6);
  Buffer.from(ownerIdHex, 'hex').copy(header, 8);
  salt.copy(header, 16);
  return Buffer.concat([header, filter]);
}

export function parseSummary(value) {
  const buf = Buffer.from(value);
  if (buf.length < 20) return null;
  if (buf[0] !== SESSION_CONSTANTS.summaryVersion) return null;
  if (buf[1] !== 0x01) return null;
  const bitsPerId = buf[2];
  const hashCount = buf[3];
  const idCount = buf.readUInt16BE(4);
  const filterLen = buf.readUInt16BE(6);
  if (buf.length !== 20 + filterLen) return null;
  if (filterLen > SESSION_CONSTANTS.summaryMaxFilterBytes) return null;
  try {
    validateSummaryOptions(bitsPerId, hashCount, idCount);
  } catch {
    return null;
  }
  if (idCount === 0 && filterLen !== 0) return null;
  if (idCount > 0 && filterLen === 0) return null;
  return {
    version: buf[0],
    bitsPerId,
    hashCount,
    idCount,
    filterLen,
    ownerId: buf.subarray(8, 16).toString('hex'),
    salt: buf.subarray(16, 20).toString('hex'),
    filter: buf.subarray(20),
  };
}

export function summaryContains(summary, msgId) {
  const parsed = summary?.filter ? summary : parseSummary(summary);
  if (!parsed || parsed.filterLen === 0) return false;
  const id = Buffer.isBuffer(msgId) ? msgId : Buffer.from(msgId, 'hex');
  if (id.length !== 8) throw new RangeError('msg_id must be 8 bytes');
  const salt = Buffer.from(parsed.salt, 'hex');
  const { h1, h2 } = summaryHash(salt, id);
  const m = parsed.filterLen * 8;
  for (let i = 0; i < parsed.hashCount; i += 1) {
    const bit = (h1 + i * h2) % m;
    if ((parsed.filter[bit >> 3] & (1 << (bit & 7))) === 0) return false;
  }
  return true;
}

/**
 * App-level SUMMARY write chunking (review r3/r3b). The envelope is exactly SPEC §4, the same one
 * INBOX/OUTBOX use: u16 seq | u8 chunk_idx | u8 chunk_count | payload. At MTU 23 a Write Request
 * carries at most MTU-3 = 20 bytes, so payload = 16 and a 512-byte SUMMARY is 32 chunks. The writer
 * picks a fresh `seq` (snapshot id) for every SUMMARY value; a retry uses a new seq.
 *
 * `maxChunkBytes` is the Write Request value budget: MTU - 3.
 */
export function summaryChunks(value, maxChunkBytes, seq = 1) {
  const buf = Buffer.from(value);
  const header = SESSION_CONSTANTS.summaryChunkHeaderBytes;
  if (buf.length < SESSION_CONSTANTS.summaryHeaderBytes || buf.length > SESSION_CONSTANTS.summaryMaxValueBytes) {
    throw new RangeError('summary value must be 20..512 bytes');
  }
  if (!Number.isInteger(maxChunkBytes) || maxChunkBytes <= header || maxChunkBytes > SESSION_CONSTANTS.summaryMaxValueBytes) {
    throw new RangeError('maxChunkBytes out of range');
  }
  if (!Number.isInteger(seq) || seq < 0 || seq > 0xffff) throw new RangeError('seq must be a u16');
  const payloadMax = maxChunkBytes - header;
  const count = Math.ceil(buf.length / payloadMax);
  if (count > 255) throw new RangeError('too many chunks');
  const out = [];
  for (let index = 0; index < count; index += 1) {
    const start = index * payloadMax;
    const chunk = buf.subarray(start, Math.min(start + payloadMax, buf.length));
    const head = Buffer.alloc(header);
    head.writeUInt16BE(seq, 0);
    head[2] = index;
    head[3] = count;
    out.push(Buffer.concat([head, chunk]));
  }
  return out;
}

/**
 * Reassembles SUMMARY chunks without ever publishing a partial value. One snapshot (`seq`) at a time;
 * a different seq discards the old assembly. Commit only when all `chunk_count` chunks are present,
 * then return the exact concatenation. Timeout 2 s (SPEC §4 uses 10 s for frames; a SUMMARY write is
 * smaller and the connection is live). An invalid/missing chunk discards the snapshot.
 * The result is a central's filter: store it in the per-connection peerSummary slot and never publish
 * it as the peripheral's own SUMMARY (review r3c).
 */
export class SummaryAssembler {
  constructor({ timeoutMs = SESSION_CONSTANTS.summaryChunkTimeoutMs } = {}) {
    this.timeoutMs = timeoutMs;
    this.reset();
  }

  reset() {
    this.seq = null;
    this.count = null;
    this.parts = null;
    this.received = 0;
    this.length = 0;
    this.startedAt = null;
  }

  push(chunk, nowMs = Date.now()) {
    const c = Buffer.from(chunk);
    const header = SESSION_CONSTANTS.summaryChunkHeaderBytes;
    if (c.length <= header) return { status: 'invalid' };
    if (this.parts && nowMs - this.startedAt > this.timeoutMs) this.reset();
    const seq = c.readUInt16BE(0);
    const index = c[2];
    const count = c[3];
    const payload = c.subarray(header);
    if (count < 1 || index >= count) {
      this.reset();
      return { status: 'invalid' };
    }
    if (!this.parts) {
      if (index !== 0) return { status: 'invalid' };
      this.seq = seq;
      this.count = count;
      this.parts = new Array(count).fill(null);
      this.received = 0;
      this.length = 0;
      this.startedAt = nowMs;
    } else if (seq !== this.seq) {
      this.reset();
      if (index !== 0) return { status: 'invalid' };
      this.seq = seq;
      this.count = count;
      this.parts = new Array(count).fill(null);
      this.received = 0;
      this.length = 0;
      this.startedAt = nowMs;
    } else if (count !== this.count) {
      this.reset();
      return { status: 'invalid' };
    }
    if (this.parts[index]) {
      // A duplicate chunk is tolerated only if it is byte-identical; otherwise the snapshot is bad.
      if (this.parts[index].equals(payload)) return { status: 'chunk' };
      this.reset();
      return { status: 'invalid' };
    }
    this.parts[index] = Buffer.from(payload);
    this.received += 1;
    this.length += payload.length;
    if (this.length > SESSION_CONSTANTS.summaryMaxValueBytes) {
      this.reset();
      return { status: 'invalid' };
    }
    if (this.received !== this.count) return { status: 'chunk' };
    const value = Buffer.concat(this.parts, this.length);
    if (value.length < SESSION_CONSTANTS.summaryHeaderBytes) {
      this.reset();
      return { status: 'invalid' };
    }
    this.reset();
    return { status: 'complete', value };
  }
}


/** Fixed test ids: "0000000000000001", ... (8-byte big-endian counter). */
export function testMsgId(index) {
  const buf = Buffer.alloc(8);
  buf.writeBigUInt64BE(BigInt(index), 0);
  return buf.toString('hex');
}
