/**
 * TE-2 (BLE-SPEC v1.5): rotating advertisement token + bidirectional SUMMARY/OUTBOX session.
 *
 * Reference implementation of docs/spec/v1.5-session.md. Pure, zero-dependency beyond node:crypto,
 * deterministic. No app code and no wire-frame change: these are optional GATT characteristics and
 * an advertisement hint. Older peers keep the v1.3 push-only path.
 *
 * This module is the shared reference for the fixtures and for the iOS/Android ports. It is NOT
 * imported by the apps until the human lead approves the spec.
 */

import crypto from 'node:crypto';

export const SESSION_CONSTANTS = Object.freeze({
  tokenEpochSec: 900,
  tokenBytes: 6,
  tokenDomain: 'linkup-token-v1',
  summaryDomain: 'linkup-summary-v1',
  summaryVersion: 1,
  summaryDefaultBitsPerId: 10,
  summaryDefaultHashCount: 4,
  summaryMinBitsPerId: 8,
  summaryMaxBitsPerId: 16,
  summaryMinHashCount: 1,
  summaryMaxHashCount: 8,
  summaryMaxIds: 4096,
  summaryMaxFilterBytes: 5120,
  summarySaltBytes: 4,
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

/** Rotating 6-byte advertiser token, derived from the public user_id and the 15-minute epoch. */
export function tokenFor(userIdHex, unixSec) {
  if (!isUserIdHex(userIdHex)) throw new RangeError('user_id must be 16 lowercase hex chars');
  const epoch = epochFor(unixSec);
  const preimage = Buffer.alloc(4);
  preimage.writeUInt32BE(epoch >>> 0, 0);
  const hash = crypto
    .createHash('sha256')
    .update(SESSION_CONSTANTS.tokenDomain, 'utf8')
    .update(Buffer.from(userIdHex, 'hex'))
    .update(preimage)
    .digest();
  return hash.subarray(0, SESSION_CONSTANTS.tokenBytes).toString('hex');
}

/** Accepted token epochs: current, previous and next (<= 15 min clock skew). */
export function tokenAcceptsEpoch(tokenHex, userIdHex, unixSec) {
  if (typeof tokenHex !== 'string' || !/^[0-9a-f]{12}$/.test(tokenHex)) return false;
  const epoch = epochFor(unixSec);
  for (const delta of [-1, 0, 1]) {
    const t = epoch + delta;
    if (t < 0) continue;
    const candidate = tokenFor(userIdHex, t * SESSION_CONSTANTS.tokenEpochSec);
    if (candidate === tokenHex) return true;
  }
  return false;
}

function normalizeFlags(flags = {}) {
  let byte = 0;
  if (flags.hasWork) byte |= SESSION_CONSTANTS.adFlags.hasWork;
  if (flags.wantsPull) byte |= SESSION_CONSTANTS.adFlags.wantsPull;
  if (flags.isPost) byte |= SESSION_CONSTANTS.adFlags.isPost;
  return byte & 0xff;
}

/** Android scan-response service data: token(6) || flags(1) || summaryTag(2) = 9 bytes. */
export function advertisementPayload(userIdHex, unixSec, flags = {}) {
  const token = Buffer.from(tokenFor(userIdHex, unixSec), 'hex');
  const flagByte = normalizeFlags(flags);
  const tag = crypto
    .createHash('sha256')
    .update(token)
    .update(Buffer.from([flagByte]))
    .digest()
    .subarray(0, 2);
  return Buffer.concat([token, Buffer.from([flagByte]), tag]);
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
export function localNameFor(userIdHex, unixSec, flags = {}) {
  const token = Buffer.from(tokenFor(userIdHex, unixSec), 'hex');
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

/** Bloom filter length in bytes for n ids, rounded up. */
export function filterBytesFor(idCount, bitsPerId = SESSION_CONSTANTS.summaryDefaultBitsPerId) {
  if (!Number.isInteger(idCount) || idCount < 0 || idCount > SESSION_CONSTANTS.summaryMaxIds) {
    throw new RangeError('id_count out of range');
  }
  return Math.ceil((idCount * bitsPerId) / 8);
}

function summaryHash(salt, msgId) {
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

/** Fixed test ids: "0000000000000001", ... (8-byte big-endian counter). */
export function testMsgId(index) {
  const buf = Buffer.alloc(8);
  buf.writeBigUInt64BE(BigInt(index), 0);
  return buf.toString('hex');
}
