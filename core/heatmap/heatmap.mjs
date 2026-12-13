/**
 * HEAT-0 (ca5ccdb7): crowd heatmap per zone (uplink -> server aggregation -> signed BLE broadcast).
 * Reference implementation of docs/spec/HEAT.md (BLE-SPEC v1.6 proposal).
 * Pure, zero-dependency (node:crypto only), deterministic.
 *
 * Wire: BCAST (0x03) kind HEATMAP 0x06, signed by a server/organizer key from org_keys.json
 * (key_id 1..8, NEVER 0x00). Old clients drop unknown BCAST kinds (SPEC v1 §5.3).
 *
 * Designed to be imported directly by HEAT-1 (server/heatmap/) without duplicating logic.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';

// MARK: - Constants

export const HEAT_CONSTANTS = Object.freeze({
  frameVersion: 0x01,
  typeBcast: 0x03,
  /** Next free BCAST kind after ALERT (0x01), STAGE_UPDATE (0x02), LOW-6 (0x03..0x05). */
  kindHeatmap: 0x06,
  payloadVersion: 0x01,
  signatureLen: 64,
  headerLen: 38,
  payloadHeaderLen: 8,
  maxHops: 2,
  /** Default HEATMAP broadcast TTL: 5 minutes. */
  ttlSec: 300,
  /** Server re-emission cadence: 90 seconds. */
  reemitSec: 90,
  /** Aggregation rolling window for crowdsourced uplinks: 3 minutes. */
  windowSec: 180,
  /** Future clock-skew tolerance on uplink window_end and organizer updated_at. */
  maxClockSkewSec: 60,
  /** Minimum distinct reporters (and post-outlier inliers) required to publish a crowd level. */
  minReporters: 3,
  /** R1 Sybil mitigation: minimum distinct IP prefixes (/24 IPv4 or /48 IPv6) per zone. */
  minDistinctPrefixes: 2,
  /** R1 Sybil mitigation: max active reporters counted per IP prefix per zone per window. */
  maxReportersPerPrefixPerZone: 2,
  /** Organizer level wins when strictly fresher than 15 minutes (SPEC §6.3). */
  organizerFreshSec: 900,
  /** Per-install uplink rate limit: at most 1 accepted report per 60 s. */
  rateLimitSec: 60,
  /** Client GPS gating: fix must be <= 2 min old and accuracy <= 30 m. */
  maxFixAgeSec: 120,
  maxAccuracyM: 30,
  /** 4-bit nibble encoding: 0..4 = CrowdScale level, 0x0F = unknown. */
  minLevel: 0,
  maxLevel: 4,
  unknownNibble: 0x0f,
  minZones: 1,
  maxZones: 64,
  /** Optional people_range_bucket sentinel when omitted. */
  bucketUnknown: 255,
  /** Domain separation prefix for canonical uplink Ed25519 signature (17 ASCII bytes). */
  uplinkDomain: 'linkup-heat-up-v1',
  broadcastId: 'ffffffffffffffff',
  /** Same festival bounds as MEET-1 / LOW-6 (inclusive). */
  bbox: Object.freeze({ minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665 }),
});

/**
 * Coarse privacy-preserving people-range buckets aligned with CrowdScale 0..4.
 * Exact people counts are never transmitted; only the bucket code 0..4 (or 255 if unavailable).
 */
export const PEOPLE_RANGE_BUCKETS = Object.freeze([
  { code: 0, level: 0, label: '<25' },
  { code: 1, level: 1, label: '25-99' },
  { code: 2, level: 2, label: '100-299' },
  { code: 3, level: 3, label: '300-999' },
  { code: 4, level: 4, label: '1000+' },
].map(Object.freeze));

export function levelForPeople(peopleMid) {
  if (!Number.isFinite(peopleMid) || peopleMid < 0) return null;
  if (peopleMid < 25) return 0;
  if (peopleMid < 100) return 1;
  if (peopleMid < 300) return 2;
  if (peopleMid < 1000) return 3;
  return 4;
}

export function bucketForPeople(peopleMid) {
  const lvl = levelForPeople(peopleMid);
  return lvl === null ? HEAT_CONSTANTS.bucketUnknown : lvl;
}

// MARK: - Bytes & Crypto Helpers

const hex = (buf) => Buffer.from(buf).toString('hex');
const fromHex = (s) => Buffer.from(s, 'hex');
const HEX_64_RE = /^[0-9a-f]{64}$/;
const HEX_128_RE = /^[0-9a-f]{128}$/;

export function sha256(buf) {
  return crypto.createHash('sha256').update(buf).digest();
}

export function isReservedSrcId(srcIdBuf) {
  if (!srcIdBuf || srcIdBuf.length !== 8) return true;
  let allZero = true;
  let allFF = true;
  for (let i = 0; i < 8; i++) {
    if (srcIdBuf[i] !== 0x00) allZero = false;
    if (srcIdBuf[i] !== 0xff) allFF = false;
  }
  return allZero || allFF;
}

/** Ed25519 key pair from a 32-byte lowercase hex seed (RFC 8032). */
export function keyFromSeed(seedHex) {
  const der = Buffer.concat([fromHex('302e020100300506032b657004220420'), fromHex(seedHex)]);
  const privateKey = crypto.createPrivateKey({ key: der, format: 'der', type: 'pkcs8' });
  const pub = crypto.createPublicKey(privateKey).export({ format: 'der', type: 'spki' });
  return { privateKey, publicKey: pub.subarray(pub.length - 32) };
}

function verifyEd25519(pk32, message, sig64) {
  try {
    const spki = Buffer.concat([fromHex('302a300506032b6570032100'), pk32]);
    const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
    return crypto.verify(null, message, key, sig64);
  } catch {
    return false;
  }
}

/** src_id rule (SPEC §7.1): first 8 bytes of SHA-256(public key). */
export function srcIdFor(pk32) {
  return sha256(pk32).subarray(0, 8);
}

// MARK: - Zones & GPS Attribution

export function loadHeatZones(filePath) {
  const doc = JSON.parse(fs.readFileSync(filePath, 'utf8'));
  validateHeatZonesDoc(doc);
  return doc;
}

export function validateHeatZonesDoc(doc) {
  if (!doc || doc.heat_zones_v !== 1) throw new Error('heat_zones_v must be 1');
  if (!Array.isArray(doc.zones) || doc.zones.length < HEAT_CONSTANTS.minZones || doc.zones.length > HEAT_CONSTANTS.maxZones) {
    throw new Error(`zones length must be in ${HEAT_CONSTANTS.minZones}..${HEAT_CONSTANTS.maxZones}`);
  }
  if (doc.zone_count !== doc.zones.length) {
    throw new Error(`zone_count (${doc.zone_count}) != zones.length (${doc.zones.length})`);
  }
  const slugs = new Set();
  for (let i = 0; i < doc.zones.length; i++) {
    const z = doc.zones[i];
    if (z.id !== i) throw new Error(`zone[${i}].id must be ${i}, got ${z.id}`);
    if (typeof z.slug !== 'string' || !z.slug || slugs.has(z.slug)) {
      throw new Error(`duplicate or empty zone slug at id ${i}`);
    }
    slugs.add(z.slug);
    if (!Array.isArray(z.polygon) || z.polygon.length === 0) {
      throw new Error(`zone ${i} missing polygon rings`);
    }
    const ring = z.polygon[0];
    if (!Array.isArray(ring) || ring.length < 4) {
      throw new Error(`zone ${i} outer ring must have >= 4 vertices`);
    }
    const first = ring[0];
    const last = ring[ring.length - 1];
    if (Math.abs(first[0] - last[0]) > 1e-9 || Math.abs(first[1] - last[1]) > 1e-9) {
      throw new Error(`zone ${i} polygon ring is not closed`);
    }
    for (const [lon, lat] of ring) {
      if (
        !Number.isFinite(lon) ||
        !Number.isFinite(lat) ||
        lat < HEAT_CONSTANTS.bbox.minLat ||
        lat > HEAT_CONSTANTS.bbox.maxLat ||
        lon < HEAT_CONSTANTS.bbox.minLon ||
        lon > HEAT_CONSTANTS.bbox.maxLon
      ) {
        throw new Error(`zone ${i} vertex [${lon}, ${lat}] outside festival bbox`);
      }
    }
  }
  return true;
}

function pointOnSegment(px, py, ax, ay, bx, by, eps = 1e-12) {
  const dx = bx - ax;
  const dy = by - ay;
  const lenSq = dx * dx + dy * dy;
  if (lenSq <= eps * eps) {
    return Math.abs(px - ax) <= eps && Math.abs(py - ay) <= eps;
  }
  const cross = (py - ay) * dx - (px - ax) * dy;
  if (Math.abs(cross) > eps * Math.sqrt(lenSq)) return false;
  const dot = (px - ax) * dx + (py - ay) * dy;
  if (dot < -eps) return false;
  return dot <= lenSq + eps;
}

/** Standard ray-casting point-in-ring with inclusive boundary check. Ring vertices are [lon, lat]. */
export function pointInRing(lon, lat, ring) {
  let inside = false;
  for (let i = 0, j = ring.length - 1; i < ring.length; j = i++) {
    const xi = ring[i][0];
    const yi = ring[i][1];
    const xj = ring[j][0];
    const yj = ring[j][1];
    if (pointOnSegment(lon, lat, xi, yi, xj, yj)) return true;
    const intersects = (yi > lat) !== (yj > lat) && lon < ((xj - xi) * (lat - yi)) / (yj - yi) + xi;
    if (intersects) inside = !inside;
  }
  return inside;
}

export function pointInPolygon(lon, lat, polygon) {
  if (!polygon || polygon.length === 0) return false;
  if (!pointInRing(lon, lat, polygon[0])) return false;
  for (let h = 1; h < polygon.length; h++) {
    if (pointInRing(lon, lat, polygon[h])) return false;
  }
  return true;
}

/**
 * Attribute a phone's GPS fix to a zone_id (0..N-1) or reject with a reason.
 * Requires: fix age 0..120 s (inclusive), accuracy > 0 and <= 30 m.
 * Scans zones in ascending id order so shared edges resolve deterministically to lowest zone_id.
 */
export function attributeZone(zones, fix, nowSec) {
  if (!fix || !Number.isFinite(fix.lat) || !Number.isFinite(fix.lon)) {
    return { ok: false, zoneId: null, reason: 'missing_fix' };
  }
  if (!Number.isFinite(fix.fixTimestampSec) || !Number.isFinite(nowSec)) {
    return { ok: false, zoneId: null, reason: 'invalid_timestamp' };
  }
  const ageSec = nowSec - fix.fixTimestampSec;
  if (ageSec < 0 || ageSec > HEAT_CONSTANTS.maxFixAgeSec) {
    return { ok: false, zoneId: null, reason: 'stale_fix' };
  }
  if (!Number.isFinite(fix.accuracyM) || fix.accuracyM <= 0 || fix.accuracyM > HEAT_CONSTANTS.maxAccuracyM) {
    return { ok: false, zoneId: null, reason: 'low_accuracy' };
  }
  for (const z of zones) {
    if (pointInPolygon(fix.lon, fix.lat, z.polygon)) {
      return { ok: true, zoneId: z.id, reason: null };
    }
  }
  return { ok: false, zoneId: null, reason: 'outside_zones' };
}

// MARK: - Uplink HTTPS JSON Signing & Verification

/**
 * Canonical 56-byte preimage for POST /crowd Ed25519 signature:
 *   "linkup-heat-up-v1" (17 B) || zone_id (u8) || level (u8) || people_range_bucket (u8)
 *   || window_end (u32 BE) || install_pubkey (32 B)
 */
export function uplinkSignedBytes({ zone_id, level, people_range_bucket, window_end, install_pubkey }) {
  const domain = Buffer.from(HEAT_CONSTANTS.uplinkDomain, 'ascii');
  const pk = Buffer.isBuffer(install_pubkey) ? install_pubkey : fromHex(install_pubkey);
  if (pk.length !== 32) throw new RangeError('install_pubkey must be 32 bytes');
  const buf = Buffer.alloc(17 + 1 + 1 + 1 + 4 + 32);
  domain.copy(buf, 0);
  buf[17] = zone_id & 0xff;
  buf[18] = level & 0xff;
  buf[19] = people_range_bucket & 0xff;
  buf.writeUInt32BE(window_end >>> 0, 20);
  pk.copy(buf, 24);
  return buf;
}

export function signUplink({ zone_id, level, people_range_bucket = HEAT_CONSTANTS.bucketUnknown, window_end, privateKey, publicKey }) {
  const pkHex = Buffer.isBuffer(publicKey) ? hex(publicKey) : String(publicKey).toLowerCase();
  const payload = {
    zone_id,
    level,
    people_range_bucket,
    window_end,
    install_pubkey: pkHex,
  };
  const preimage = uplinkSignedBytes(payload);
  const sig = crypto.sign(null, preimage, privateKey);
  return { ...payload, sig: hex(sig) };
}

export function verifyUplink(uplink, { zoneCount, nowSec }) {
  if (!uplink || typeof uplink !== 'object') return { ok: false, reason: 'invalid_json' };
  const { zone_id, level, people_range_bucket, window_end, install_pubkey, sig } = uplink;

  if (!Number.isInteger(zone_id) || zone_id < 0 || zone_id >= zoneCount) {
    return { ok: false, reason: 'invalid_zone' };
  }
  if (!Number.isInteger(level) || level < HEAT_CONSTANTS.minLevel || level > HEAT_CONSTANTS.maxLevel) {
    return { ok: false, reason: 'invalid_level' };
  }
  const bucketValid =
    Number.isInteger(people_range_bucket) &&
    ((people_range_bucket >= 0 && people_range_bucket <= 4) || people_range_bucket === HEAT_CONSTANTS.bucketUnknown);
  if (!bucketValid) {
    return { ok: false, reason: 'invalid_bucket' };
  }
  if (!Number.isInteger(window_end) || window_end < 0 || window_end > 0xffffffff) {
    return { ok: false, reason: 'invalid_window_end' };
  }
  if (window_end < nowSec - HEAT_CONSTANTS.windowSec || window_end > nowSec + HEAT_CONSTANTS.maxClockSkewSec) {
    return { ok: false, reason: 'window_out_of_range' };
  }
  if (typeof install_pubkey !== 'string' || !HEX_64_RE.test(install_pubkey)) {
    return { ok: false, reason: 'invalid_pubkey' };
  }
  if (typeof sig !== 'string' || !HEX_128_RE.test(sig)) {
    return { ok: false, reason: 'invalid_signature' };
  }

  const pkBuf = fromHex(install_pubkey);
  if (isReservedSrcId(srcIdFor(pkBuf))) {
    return { ok: false, reason: 'src_id_reserved' };
  }

  const preimage = uplinkSignedBytes({ zone_id, level, people_range_bucket, window_end, install_pubkey: pkBuf });
  if (!verifyEd25519(pkBuf, preimage, fromHex(sig))) {
    return { ok: false, reason: 'bad_signature' };
  }
  return { ok: true, reason: null };
}

// MARK: - Wire Codec (BCAST kind 0x06 HEATMAP, BLE-SPEC v1.6)

export function packedLevelBytes(zoneCount) {
  return Math.ceil(zoneCount / 2);
}

/**
 * Pack an array of `zoneCount` crowd levels (each 0..4, or null/0x0F for unknown)
 * into 4 bits/zone: high nibble = even zone_id, low nibble = odd zone_id.
 * Unused trailing low nibble (when zoneCount is odd) is set to 0x0F.
 */
export function packLevels(levels) {
  if (!Array.isArray(levels) || levels.length < HEAT_CONSTANTS.minZones || levels.length > HEAT_CONSTANTS.maxZones) {
    throw new RangeError(`levels length must be in ${HEAT_CONSTANTS.minZones}..${HEAT_CONSTANTS.maxZones}`);
  }
  const out = Buffer.alloc(packedLevelBytes(levels.length));
  for (let i = 0; i < out.length; i++) {
    const hiRaw = levels[2 * i];
    const loRaw = 2 * i + 1 < levels.length ? levels[2 * i + 1] : null;
    const hi = hiRaw === null || hiRaw === undefined ? HEAT_CONSTANTS.unknownNibble : hiRaw;
    const lo = loRaw === null || loRaw === undefined ? HEAT_CONSTANTS.unknownNibble : loRaw;
    for (const v of [hi, lo]) {
      if (!Number.isInteger(v) || !((v >= 0 && v <= 4) || v === HEAT_CONSTANTS.unknownNibble)) {
        throw new RangeError(`invalid crowd nibble ${v} (must be 0..4 or 0x0F)`);
      }
    }
    out[i] = ((hi & 0x0f) << 4) | (lo & 0x0f);
  }
  return out;
}

export function unpackLevels(packed, zoneCount) {
  if (!Number.isInteger(zoneCount) || zoneCount < HEAT_CONSTANTS.minZones || zoneCount > HEAT_CONSTANTS.maxZones) {
    return { ok: false, reason: 'invalid_zone_count' };
  }
  const expectedLen = packedLevelBytes(zoneCount);
  if (packed.length !== expectedLen) {
    return { ok: false, reason: 'payload_length_mismatch' };
  }
  const levels = new Array(zoneCount);
  for (let i = 0; i < expectedLen; i++) {
    const byte = packed[i];
    const hi = (byte >> 4) & 0x0f;
    const lo = byte & 0x0f;

    if (!((hi >= 0 && hi <= 4) || hi === HEAT_CONSTANTS.unknownNibble)) {
      return { ok: false, reason: 'invalid_level_nibble' };
    }
    levels[2 * i] = hi === HEAT_CONSTANTS.unknownNibble ? null : hi;

    if (2 * i + 1 < zoneCount) {
      if (!((lo >= 0 && lo <= 4) || lo === HEAT_CONSTANTS.unknownNibble)) {
        return { ok: false, reason: 'invalid_level_nibble' };
      }
      levels[2 * i + 1] = lo === HEAT_CONSTANTS.unknownNibble ? null : lo;
    } else if (lo !== HEAT_CONSTANTS.unknownNibble) {
      return { ok: false, reason: 'invalid_padding_nibble' };
    }
  }
  return { ok: true, levels };
}

export function encodeHeatmapPayload({ keyId, snapshotAt, levels }) {
  if (!Number.isInteger(keyId) || keyId < 1 || keyId > 8) {
    throw new RangeError('HEATMAP keyId must be an organizer/server key in 1..8 (never 0)');
  }
  const packed = packLevels(levels);
  const p = Buffer.alloc(HEAT_CONSTANTS.payloadHeaderLen + packed.length);
  p[0] = keyId;
  p[1] = HEAT_CONSTANTS.kindHeatmap;
  p[2] = HEAT_CONSTANTS.payloadVersion;
  p.writeUInt32BE(snapshotAt >>> 0, 3);
  p[7] = levels.length;
  packed.copy(p, 8);
  return p;
}

export function encodeHeader({ hopCount = 0, maxHops = HEAT_CONSTANTS.maxHops, msgId, createdAt, ttlSec = HEAT_CONSTANTS.ttlSec, srcId, payloadLen }) {
  const h = Buffer.alloc(HEAT_CONSTANTS.headerLen);
  h[0] = HEAT_CONSTANTS.frameVersion;
  h[1] = HEAT_CONSTANTS.typeBcast;
  h[2] = 0x00;
  h[3] = hopCount;
  h[4] = maxHops;
  h[5] = 0x00;
  Buffer.from(msgId).copy(h, 6);
  h.writeUInt32BE(createdAt >>> 0, 14);
  h.writeUInt16BE(ttlSec, 18);
  Buffer.from(srcId).copy(h, 20);
  fromHex(HEAT_CONSTANTS.broadcastId).copy(h, 28);
  h.writeUInt16BE(payloadLen, 36);
  return h;
}

/** Signed bytes (SPEC §7.1): 38-byte header with hop_count = 0, followed by payload. */
export function signedBytes(header, payload) {
  const h = Buffer.from(header);
  h[3] = 0;
  return Buffer.concat([h, payload]);
}

export function buildHeatmapFrame({ keyId, privateKey, publicKey, msgId, snapshotAt, ttlSec = HEAT_CONSTANTS.ttlSec, levels }) {
  const payload = encodeHeatmapPayload({ keyId, snapshotAt, levels });
  const srcId = srcIdFor(publicKey);
  if (isReservedSrcId(srcId)) throw new Error('server key produces reserved src_id');
  const header = encodeHeader({
    hopCount: 0,
    maxHops: HEAT_CONSTANTS.maxHops,
    msgId,
    createdAt: snapshotAt,
    ttlSec,
    srcId,
    payloadLen: payload.length,
  });
  const sig = crypto.sign(null, signedBytes(header, payload), privateKey);
  return Buffer.concat([header, payload, sig]);
}

/** Append one relay user_id (8 bytes) into Hop Trace without re-signing (SPEC §6.1 step 7). */
export function relayHeatmapFrame(frame, relayUserId) {
  const buf = Buffer.from(frame);
  const hopCount = buf[3];
  const maxHops = buf[4];
  if (hopCount >= maxHops) throw new Error('cannot relay: hop_count >= max_hops');
  const relay = Buffer.isBuffer(relayUserId) ? relayUserId : fromHex(relayUserId);
  if (relay.length !== 8 || isReservedSrcId(relay)) throw new Error('invalid relay user_id');
  const traceEnd = HEAT_CONSTANTS.headerLen + 8 * hopCount;
  const head = Buffer.from(buf.subarray(0, HEAT_CONSTANTS.headerLen));
  head[3] = hopCount + 1;
  const oldTrace = buf.subarray(HEAT_CONSTANTS.headerLen, traceEnd);
  const tail = buf.subarray(traceEnd); // payload + 64-byte sig
  return Buffer.concat([head, oldTrace, relay, tail]);
}

/**
 * Decode and cryptographically verify a HEATMAP (BCAST kind 0x06) frame.
 * `orgKeys`: Map<number, Buffer> or plain object { [keyId]: pkBufOrHex }.
 * If `nowSec` is provided, also enforces expiry (nowSec <= createdAt + ttlSec).
 */
export function decodeHeatmapFrame(frameBytes, orgKeys, { nowSec = null } = {}) {
  const buf = Buffer.isBuffer(frameBytes) ? frameBytes : fromHex(frameBytes);
  if (buf.length < HEAT_CONSTANTS.headerLen + HEAT_CONSTANTS.payloadHeaderLen + 1 + HEAT_CONSTANTS.signatureLen) {
    return { ok: false, reason: 'frame_too_short' };
  }
  if (buf.length > 512) {
    return { ok: false, reason: 'frame_too_large' };
  }

  const version = buf[0];
  const type = buf[1];
  const flags = buf[2];
  const hopCount = buf[3];
  const maxHops = buf[4];
  const reserved = buf[5];
  const msgId = buf.subarray(6, 14);
  const createdAt = buf.readUInt32BE(14);
  const ttlSec = buf.readUInt16BE(18);
  const srcId = buf.subarray(20, 28);
  const dstId = buf.subarray(28, 36);
  const payloadLen = buf.readUInt16BE(36);

  if (version !== HEAT_CONSTANTS.frameVersion) return { ok: false, reason: 'bad_version' };
  if (type !== HEAT_CONSTANTS.typeBcast) return { ok: false, reason: 'bad_type' };
  if (flags !== 0x00 || reserved !== 0x00) return { ok: false, reason: 'bad_flags' };
  if (maxHops > HEAT_CONSTANTS.maxHops || hopCount > maxHops) return { ok: false, reason: 'bad_hops' };
  if (ttlSec < 1 || ttlSec > HEAT_CONSTANTS.ttlSec) return { ok: false, reason: 'bad_ttl' };
  if (isReservedSrcId(srcId)) return { ok: false, reason: 'src_id_reserved' };
  if (hex(dstId) !== HEAT_CONSTANTS.broadcastId) return { ok: false, reason: 'bad_dst_id' };

  const traceLen = 8 * hopCount;
  const expectedTotal = HEAT_CONSTANTS.headerLen + traceLen + payloadLen + HEAT_CONSTANTS.signatureLen;
  if (buf.length !== expectedTotal) return { ok: false, reason: 'length_mismatch' };
  if (payloadLen < HEAT_CONSTANTS.payloadHeaderLen + 1 || payloadLen > 394) {
    return { ok: false, reason: 'bad_payload_len' };
  }

  const header = buf.subarray(0, HEAT_CONSTANTS.headerLen);
  const trace = [];
  for (let i = 0; i < hopCount; i++) {
    const off = HEAT_CONSTANTS.headerLen + 8 * i;
    trace.push(hex(buf.subarray(off, off + 8)));
  }
  const payloadStart = HEAT_CONSTANTS.headerLen + traceLen;
  const payload = buf.subarray(payloadStart, payloadStart + payloadLen);
  const sig = buf.subarray(payloadStart + payloadLen);

  const keyId = payload[0];
  const kind = payload[1];
  const payloadVer = payload[2];
  const snapshotAt = payload.readUInt32BE(3);
  const zoneCount = payload[7];

  if (keyId < 1 || keyId > 8) return { ok: false, reason: 'bad_key_id' };
  if (kind !== HEAT_CONSTANTS.kindHeatmap) return { ok: false, reason: 'bad_kind' };
  if (payloadVer !== HEAT_CONSTANTS.payloadVersion) return { ok: false, reason: 'bad_payload_ver' };
  if (snapshotAt !== createdAt) return { ok: false, reason: 'timestamp_mismatch' };

  const unpacked = unpackLevels(payload.subarray(8), zoneCount);
  if (!unpacked.ok) return { ok: false, reason: unpacked.reason };

  // Key lookup & SPEC §7.1 binding check
  let orgPk = orgKeys instanceof Map ? orgKeys.get(keyId) : orgKeys?.[keyId];
  if (!orgPk) return { ok: false, reason: 'unknown_key_id' };
  if (typeof orgPk === 'string') orgPk = fromHex(orgPk);
  if (!Buffer.isBuffer(orgPk) || orgPk.length !== 32) return { ok: false, reason: 'unknown_key_id' };

  if (!srcId.equals(srcIdFor(orgPk))) {
    return { ok: false, reason: 'src_id_mismatch' };
  }
  if (!verifyEd25519(orgPk, signedBytes(header, payload), sig)) {
    return { ok: false, reason: 'bad_signature' };
  }

  if (nowSec !== null) {
    // R2: reject future-dated frames beyond clock skew so one future frame cannot block later snapshots.
    if (createdAt > nowSec + HEAT_CONSTANTS.maxClockSkewSec) {
      return { ok: false, reason: 'future_timestamp' };
    }
    if (nowSec > createdAt + ttlSec) {
      return { ok: false, reason: 'expired' };
    }
  }

  return {
    ok: true,
    frame: {
      keyId,
      kind,
      payloadVer,
      msgId: hex(msgId),
      srcId: hex(srcId),
      hopCount,
      maxHops,
      trace,
      createdAt,
      snapshotAt,
      ttlSec,
      zoneCount,
      levels: unpacked.levels,
    },
  };
}

// MARK: - Aggregation (Server Reference, Shared by HEAT-1)

export function medianOfSorted(sorted) {
  const n = sorted.length;
  if (n === 0) return null;
  const mid = Math.floor(n / 2);
  return n % 2 === 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

/**
 * Deterministic discrete-level aggregation with MAD outlier rejection:
 *  - Requires >= minReporters (3) distinct reporters in window.
 *  - Initial median m0, MAD = median(|x_i - m0|), tolerance = max(1.0, 2.0 * MAD).
 *  - Rejects reports with |x_i - m0| > tolerance.
 *  - Requires >= minReporters (3) surviving inliers; otherwise returns null (unknown).
 *  - Final level = floor(median(inliers) + 0.5) clamped to 0..4.
 */
export function aggregateLevels(values) {
  if (values.length < HEAT_CONSTANTS.minReporters) {
    return { level: null, inlierCount: 0, rejectedCount: 0 };
  }
  const sorted = [...values].sort((a, b) => a - b);
  const m0 = medianOfSorted(sorted);
  const devs = sorted.map((v) => Math.abs(v - m0)).sort((a, b) => a - b);
  const mad = medianOfSorted(devs);
  const tol = Math.max(1.0, 2.0 * mad);

  const inliers = sorted.filter((v) => Math.abs(v - m0) <= tol);
  const rejectedCount = sorted.length - inliers.length;
  if (inliers.length < HEAT_CONSTANTS.minReporters) {
    return { level: null, inlierCount: inliers.length, rejectedCount };
  }
  const m1 = medianOfSorted(inliers);
  const rounded = Math.min(HEAT_CONSTANTS.maxLevel, Math.max(HEAT_CONSTANTS.minLevel, Math.floor(m1 + 0.5)));
  return { level: rounded, inlierCount: inliers.length, rejectedCount };
}

/**
 * R1 Sybil-hardened aggregation over `{ level, ipPrefix }` reporter records:
 *  - When `ipPrefix` metadata is supplied (server-side /24 IPv4 or /48 IPv6 hash):
 *    (a) cap each prefix to `maxReportersPerPrefixPerZone` (2) latest reporters;
 *    (b) require at least `minDistinctPrefixes` (2) distinct prefixes, otherwise return null (unknown).
 *  - Then apply `aggregateLevels` (min 3 reporters, MAD outlier rejection, >= 3 surviving inliers).
 */
export function aggregateReporterRecords(records) {
  const hasPrefixes = records.some((r) => r.ipPrefix !== null && r.ipPrefix !== undefined);
  let filtered = records;
  let distinctPrefixes = null;

  if (hasPrefixes) {
    // Keep at most maxReportersPerPrefixPerZone (2) most recent reports per IP prefix.
    const sortedByRecency = [...records].sort(
      (a, b) => (b.windowEnd ?? 0) - (a.windowEnd ?? 0) || (b.receivedAt ?? 0) - (a.receivedAt ?? 0),
    );
    const countByPrefix = new Map();
    const capped = [];
    for (const r of sortedByRecency) {
      const prefix = r.ipPrefix ?? '__unknown__';
      const used = countByPrefix.get(prefix) ?? 0;
      if (used >= HEAT_CONSTANTS.maxReportersPerPrefixPerZone) continue;
      countByPrefix.set(prefix, used + 1);
      capped.push(r);
    }
    distinctPrefixes = countByPrefix.size;
    if (distinctPrefixes < HEAT_CONSTANTS.minDistinctPrefixes) {
      return {
        level: null,
        inlierCount: 0,
        rejectedCount: 0,
        distinctPrefixes,
        sybilRejected: true,
      };
    }
    filtered = capped;
  }

  const agg = aggregateLevels(filtered.map((r) => r.level));
  return {
    ...agg,
    distinctPrefixes,
    sybilRejected: false,
  };
}

export class HeatmapAggregator {
  constructor({ zoneCount }) {
    if (!Number.isInteger(zoneCount) || zoneCount < HEAT_CONSTANTS.minZones || zoneCount > HEAT_CONSTANTS.maxZones) {
      throw new RangeError('invalid zoneCount');
    }
    this.zoneCount = zoneCount;
    /** @type {Map<string, number>} install_pubkey hex -> last accepted nowSec */
    this.lastAcceptedByInstall = new Map();
    /** @type {Array<{zoneId: number, level: number, bucket: number, windowEnd: number, pubkey: string, receivedAt: number, ipPrefix: string|null}>} */
    this.reports = [];
    /** @type {Map<number, {level: number, updatedAt: number}>} */
    this.organizerLevels = new Map();
  }

  submitUplink(uplink, nowSec, { ipPrefix = null } = {}) {
    const check = verifyUplink(uplink, { zoneCount: this.zoneCount, nowSec });
    if (!check.ok) return { ok: false, reason: check.reason };

    const lastAt = this.lastAcceptedByInstall.get(uplink.install_pubkey);
    if (lastAt !== undefined && Math.abs(nowSec - lastAt) < HEAT_CONSTANTS.rateLimitSec) {
      return { ok: false, reason: 'rate_limited' };
    }

    this.lastAcceptedByInstall.set(uplink.install_pubkey, nowSec);
    this.reports.push({
      zoneId: uplink.zone_id,
      level: uplink.level,
      bucket: uplink.people_range_bucket,
      windowEnd: uplink.window_end,
      pubkey: uplink.install_pubkey,
      receivedAt: nowSec,
      ipPrefix,
    });
    this.prune(nowSec);
    return { ok: true, reason: null };
  }

  setOrganizerLevel(zoneId, level, updatedAtSec) {
    if (!Number.isInteger(zoneId) || zoneId < 0 || zoneId >= this.zoneCount) {
      throw new RangeError('invalid zoneId');
    }
    if (level === null) {
      this.organizerLevels.delete(zoneId);
      return;
    }
    if (!Number.isInteger(level) || level < HEAT_CONSTANTS.minLevel || level > HEAT_CONSTANTS.maxLevel) {
      throw new RangeError('invalid organizer level');
    }
    const existing = this.organizerLevels.get(zoneId);
    if (!existing || updatedAtSec >= existing.updatedAt) {
      this.organizerLevels.set(zoneId, { level, updatedAt: updatedAtSec });
    }
  }

  prune(nowSec) {
    const cutoff = nowSec - HEAT_CONSTANTS.windowSec;
    this.reports = this.reports.filter((r) => r.windowEnd >= cutoff);
  }

  aggregateZone(zoneId, nowSec) {
    // 1. Fresh organizer override (< 15 min, SPEC §6.3) always wins.
    const org = this.organizerLevels.get(zoneId);
    if (
      org &&
      org.updatedAt <= nowSec + HEAT_CONSTANTS.maxClockSkewSec &&
      nowSec - org.updatedAt < HEAT_CONSTANTS.organizerFreshSec
    ) {
      return {
        zoneId,
        level: org.level,
        source: 'organizer',
        reporterCount: 0,
        inlierCount: 0,
      };
    }

    // 2. Crowdsourced reports in active 3-min window, deduplicated to latest per install_pubkey.
    const minWindow = nowSec - HEAT_CONSTANTS.windowSec;
    const maxWindow = nowSec + HEAT_CONSTANTS.maxClockSkewSec;
    const latestByReporter = new Map();
    for (const r of this.reports) {
      if (r.zoneId !== zoneId) continue;
      if (r.windowEnd < minWindow || r.windowEnd > maxWindow) continue;
      const prev = latestByReporter.get(r.pubkey);
      if (!prev || r.windowEnd > prev.windowEnd || (r.windowEnd === prev.windowEnd && r.receivedAt >= prev.receivedAt)) {
        latestByReporter.set(r.pubkey, r);
      }
    }

    const records = Array.from(latestByReporter.values());
    const agg = aggregateReporterRecords(records);
    return {
      zoneId,
      level: agg.level,
      source: agg.level === null ? 'unknown' : 'crowd',
      reporterCount: records.length,
      inlierCount: agg.inlierCount,
      distinctPrefixes: agg.distinctPrefixes,
      sybilRejected: agg.sybilRejected,
    };
  }

  aggregateAll(nowSec) {
    const zones = [];
    const levels = [];
    for (let z = 0; z < this.zoneCount; z++) {
      const res = this.aggregateZone(z, nowSec);
      zones.push(res);
      levels.push(res.level);
    }
    return { zones, levels };
  }

  /**
   * Build one signed frame plus its HTTP envelope (`GET /heatmap` body).
   *
   * `reemitSec` is the **effective** snapshot cache/re-emit interval of the caller (the server passes its
   * configured `HEAT_REEMIT_SEC`) and is reported verbatim as `httpResponse.reemit_sec`. It is envelope
   * metadata only: it is NOT part of the signed frame — the Ed25519 preimage is header + payload
   * (`ttl_sec` lives in the header, `reemit_sec` does not appear on the wire at all), so changing it does
   * not change `frame_hex`/`frame_b64` and phones decode the frame unchanged. Defaults to
   * `HEAT_CONSTANTS.reemitSec` so an unconfigured caller keeps the documented 90 s.
   */
  buildSignedSnapshot({
    keyId,
    privateKey,
    publicKey,
    msgId,
    nowSec,
    ttlSec = HEAT_CONSTANTS.ttlSec,
    reemitSec = HEAT_CONSTANTS.reemitSec,
  }) {
    const { zones, levels } = this.aggregateAll(nowSec);
    const frame = buildHeatmapFrame({
      keyId,
      privateKey,
      publicKey,
      msgId,
      snapshotAt: nowSec,
      ttlSec,
      levels,
    });
    return {
      frame,
      zones,
      levels,
      httpResponse: {
        version: HEAT_CONSTANTS.payloadVersion,
        snapshot_at: nowSec,
        ttl_sec: ttlSec,
        reemit_sec: reemitSec,
        zone_count: this.zoneCount,
        frame_hex: hex(frame),
        frame_b64: frame.toString('base64'),
      },
    };
  }
}

// MARK: - Client Store (BLE + GET /heatmap Convergence)

export class HeatmapClientStore {
  constructor({ orgKeys }) {
    this.orgKeys = orgKeys;
    this.latestSnapshot = null;
    /** @type {Map<number, {level: number, updatedAt: number}>} local BLE STAGE_UPDATE overrides */
    this.localOrganizerLevels = new Map();
  }

  applyFrame(frameBytes, nowSec) {
    const res = decodeHeatmapFrame(frameBytes, this.orgKeys, { nowSec });
    if (!res.ok) return res;
    if (this.latestSnapshot && res.frame.snapshotAt <= this.latestSnapshot.snapshotAt) {
      return { ok: true, applied: false, reason: 'not_newer', frame: res.frame };
    }
    this.latestSnapshot = res.frame;
    return { ok: true, applied: true, reason: null, frame: res.frame };
  }

  applyHttpResponse(httpJson, nowSec) {
    if (!httpJson || typeof httpJson.frame_hex !== 'string') {
      return { ok: false, reason: 'missing_frame_hex' };
    }
    return this.applyFrame(fromHex(httpJson.frame_hex), nowSec);
  }

  recordOrganizerStageLevel(zoneId, level, updatedAtSec) {
    const prev = this.localOrganizerLevels.get(zoneId);
    if (!prev || updatedAtSec >= prev.updatedAt) {
      this.localOrganizerLevels.set(zoneId, { level, updatedAt: updatedAtSec });
    }
  }

  effectiveLevel(zoneId, nowSec) {
    const org = this.localOrganizerLevels.get(zoneId);
    if (org && org.updatedAt <= nowSec + HEAT_CONSTANTS.maxClockSkewSec && nowSec - org.updatedAt < HEAT_CONSTANTS.organizerFreshSec) {
      return { level: org.level, source: 'organizer', updatedAt: org.updatedAt };
    }
    if (!this.latestSnapshot) return { level: null, source: 'unknown', updatedAt: null };
    if (nowSec > this.latestSnapshot.createdAt + this.latestSnapshot.ttlSec) {
      return { level: null, source: 'expired', updatedAt: this.latestSnapshot.snapshotAt };
    }
    if (zoneId < 0 || zoneId >= this.latestSnapshot.zoneCount) {
      return { level: null, source: 'unknown', updatedAt: null };
    }
    const level = this.latestSnapshot.levels[zoneId];
    return {
      level,
      source: level === null ? 'unknown' : 'heatmap',
      updatedAt: this.latestSnapshot.snapshotAt,
    };
  }
}
