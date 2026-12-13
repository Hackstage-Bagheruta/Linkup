/**
 * LOW-6 (02a258ce): map issue reports. Reference implementation of docs/spec/LOW-6.md.
 * Pure, zero-dependency (node:crypto only), deterministic.
 *
 * Wire: BCAST (0x03) kinds REPORT 0x03 / VOTE 0x04 (self-signed, key_id 0x00, anonymous reporter key)
 * and RESOLVE 0x05 (organizer-signed, existing key table). Old clients drop unknown kinds (SPEC v1 §5.3).
 */

import crypto from 'node:crypto';
import {
  DEFAULT_VENUE_ID,
  VENUE_BOUNDS,
  defaultVenueBounds,
  inAnyVenueBounds,
  resolveVenueId,
  venueBounds,
} from './venue_bounds.mjs';

// MARK: - Constants

/**
 * SPEC §5.3/§7.1 announcement wire constants (ALERT 0x01, STAGE_UPDATE 0x02).
 *
 * Kept separate from `REPORT_CONSTANTS` on purpose: `core/reports/gen_reports.mjs` serialises `REPORT_CONSTANTS`
 * verbatim into `core/reports/traces/report_vectors.json`, so adding a field there rewrites the LOW-6 vectors
 * file for a reason that has nothing to do with the LOW-6 wire.
 */
export const ANNOUNCE_CONSTANTS = Object.freeze({
  /** `payload[1]`: ALERT carries UTF-8 text, STAGE_UPDATE carries the SPEC §5.4 JSON. */
  kindAlert: 0x01,
  kindStageUpdate: 0x02,
  /** SPEC §7.2 key table: key_id 1..8 (0 is the self-signed reporter slot, never an announcement). */
  maxOrgKeyId: 0x08,
  /** SPEC §5.1: an ALERT body is 1..200 UTF-8 bytes, a STAGE_UPDATE body 1..392. */
  alertBodyMax: 200,
  stageBodyMax: 392,
});

export const CATEGORIES = Object.freeze([
  // [code, id, threshold (Yes confirmations), ttl_sec]
  { code: 0, id: 'overcrowding', threshold: 10, ttlSec: 1800 },
  { code: 1, id: 'medical', threshold: 3, ttlSec: 1800 },
  { code: 2, id: 'fight', threshold: 3, ttlSec: 1200 },
  { code: 3, id: 'lost_person', threshold: 3, ttlSec: 3600 },
  { code: 4, id: 'fire_smoke', threshold: 3, ttlSec: 1800 },
  { code: 5, id: 'blocked_exit', threshold: 10, ttlSec: 3600 },
  { code: 6, id: 'toilets_unusable', threshold: 25, ttlSec: 10800 },
  { code: 7, id: 'no_water', threshold: 25, ttlSec: 10800 },
  { code: 8, id: 'spill_flooding', threshold: 25, ttlSec: 7200 },
  { code: 9, id: 'long_queue', threshold: 25, ttlSec: 1800 },
].map(Object.freeze));

export const REPORT_CONSTANTS = Object.freeze({
  frameVersion: 0x01,
  typeBcast: 0x03,
  kindReport: 0x03,
  kindVote: 0x04,
  kindResolve: 0x05,
  selfSignedKeyId: 0x00,
  payloadVersion: 0x01,
  reportPayloadLen: 44,
  votePayloadLen: 44,
  resolvePayloadLen: 11,
  signatureLen: 64,
  maxHops: 2,
  resolveTtlSec: 21600,
  /** Votes travel at most until the report expires, and never longer than 1 h. */
  maxVoteTtlSec: 3600,
  /**
   * Default venue bounds (task 850023c5): the `selection_bbox` of `venues.json`'s `default_venue_id`, not a
   * literal. Kept for the vectors and for callers that mean "the original Nibiru festival"; a report is
   * accepted inside ANY venue by `inBounds` below.
   */
  bbox: Object.freeze({
    minLat: defaultVenueBounds().minLat,
    maxLat: defaultVenueBounds().maxLat,
    minLon: defaultVenueBounds().minLon,
    maxLon: defaultVenueBounds().maxLon,
  }),
  rateLimitReports: 3,
  rateLimitWindowSec: 600,
  promptRadiusM: 50,
  earthRadiusM: 6371008.8,
  maxPendingVotes: 1024,
  broadcastId: 'ffffffffffffffff',
});

/**
 * VENUE_BOUNDS (task 850023c5, extended for REPORT-3VENUES): re-exported so the report path has one named
 * source of venue bounds and one named venue-attribution rule (`resolveVenueId`).
 */
export {
  VENUE_BOUNDS,
  DEFAULT_VENUE_ID,
  venueBounds,
  defaultVenueBounds,
  inAnyVenueBounds,
  resolveVenueId,
};

export function category(code) {
  return CATEGORIES.find((c) => c.code === code) ?? null;
}

// MARK: - Bytes helpers

const hex = (buf) => Buffer.from(buf).toString('hex');
const fromHex = (s) => Buffer.from(s, 'hex');

export function sha256(buf) {
  return crypto.createHash('sha256').update(buf).digest();
}

/** Ed25519 key pair from a 32-byte seed (RFC 8032). */
export function keyFromSeed(seedHex) {
  const der = Buffer.concat([fromHex('302e020100300506032b657004220420'), fromHex(seedHex)]);
  const privateKey = crypto.createPrivateKey({ key: der, format: 'der', type: 'pkcs8' });
  const pub = crypto.createPublicKey(privateKey).export({ format: 'der', type: 'spki' });
  return { privateKey, publicKey: pub.subarray(pub.length - 32) };
}

function verifyEd25519(pk32, message, sig64) {
  const spki = Buffer.concat([fromHex('302a300506032b6570032100'), pk32]);
  const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
  return crypto.verify(null, message, key, sig64);
}

/** src_id rule (SPEC §7.1): first 8 bytes of SHA-256(public key). */
export function srcIdFor(pk32) {
  return sha256(pk32).subarray(0, 8);
}

/** Integer microdegrees, half away from zero (same as MEET-1). */
export function toMicro(deg) {
  if (!Number.isFinite(deg)) throw new RangeError('non-finite coordinate');
  const m = Math.floor(Math.abs(deg) * 1e6 + 0.5);
  return deg < 0 ? -m : m;
}

/**
 * True when the fix is inside a venue we accept reports/meet links for (task 850023c5, multi-venue).
 * Pass `bbox` to pin one venue's degrees box (the original Nibiru-only behaviour).
 */
export function inBounds(latE6, lonE6, bbox = null) {
  if (bbox) {
    const lat = latE6 / 1e6;
    const lon = lonE6 / 1e6;
    return lat >= bbox.minLat && lat <= bbox.maxLat && lon >= bbox.minLon && lon <= bbox.maxLon;
  }
  return inAnyVenueBounds(latE6, lonE6);
}

// MARK: - Payloads

export function encodeReportPayload({ category: cat, latE6, lonE6, reporterPk }) {
  const p = Buffer.alloc(REPORT_CONSTANTS.reportPayloadLen);
  p[0] = REPORT_CONSTANTS.selfSignedKeyId;
  p[1] = REPORT_CONSTANTS.kindReport;
  p[2] = REPORT_CONSTANTS.payloadVersion;
  p[3] = cat;
  p.writeInt32BE(latE6, 4);
  p.writeInt32BE(lonE6, 8);
  Buffer.from(reporterPk).copy(p, 12);
  return p;
}

export function encodeVotePayload({ yes, reportId, voterPk }) {
  const p = Buffer.alloc(REPORT_CONSTANTS.votePayloadLen);
  p[0] = REPORT_CONSTANTS.selfSignedKeyId;
  p[1] = REPORT_CONSTANTS.kindVote;
  p[2] = REPORT_CONSTANTS.payloadVersion;
  p[3] = yes ? 1 : 0;
  Buffer.from(reportId).copy(p, 4);
  Buffer.from(voterPk).copy(p, 12);
  return p;
}

export function encodeResolvePayload({ keyId, reportId }) {
  const p = Buffer.alloc(REPORT_CONSTANTS.resolvePayloadLen);
  p[0] = keyId;
  p[1] = REPORT_CONSTANTS.kindResolve;
  p[2] = REPORT_CONSTANTS.payloadVersion;
  Buffer.from(reportId).copy(p, 3);
  return p;
}

// MARK: - Frames (SPEC v1 §5, signed per §7.1)

export function encodeHeader({ hopCount = 0, maxHops = REPORT_CONSTANTS.maxHops, msgId, createdAt, ttlSec, srcId, payloadLen }) {
  const h = Buffer.alloc(38);
  h[0] = REPORT_CONSTANTS.frameVersion;
  h[1] = REPORT_CONSTANTS.typeBcast;
  h[2] = 0x00;
  h[3] = hopCount;
  h[4] = maxHops;
  h[5] = 0x00;
  Buffer.from(msgId).copy(h, 6);
  h.writeUInt32BE(createdAt, 14);
  h.writeUInt16BE(ttlSec, 18);
  Buffer.from(srcId).copy(h, 20);
  fromHex(REPORT_CONSTANTS.broadcastId).copy(h, 28);
  h.writeUInt16BE(payloadLen, 36);
  return h;
}

/** Signed bytes (SPEC §7.1): header with hop_count = 0, then the payload. */
export function signedBytes(header, payload) {
  const h = Buffer.from(header);
  h[3] = 0;
  return Buffer.concat([h, payload]);
}

function buildFrame({ privateKey, srcId, msgId, createdAt, ttlSec, payload }) {
  const header = encodeHeader({ msgId, createdAt, ttlSec, srcId, payloadLen: payload.length });
  const sig = crypto.sign(null, signedBytes(header, payload), privateKey);
  return Buffer.concat([header, payload, sig]);
}

/** REPORT frame, signed by the anonymous reporter key. ttl = the category TTL. */
export function buildReportFrame({ seedHex, msgIdHex, createdAt, category: cat, lat, lon }) {
  const c = category(cat);
  if (!c) throw new RangeError('unknown category');
  const latE6 = toMicro(lat);
  const lonE6 = toMicro(lon);
  if (!inBounds(latE6, lonE6)) throw new RangeError('outside festival bbox');
  const key = keyFromSeed(seedHex);
  const payload = encodeReportPayload({ category: cat, latE6, lonE6, reporterPk: key.publicKey });
  return buildFrame({ privateKey: key.privateKey, srcId: srcIdFor(key.publicKey), msgId: fromHex(msgIdHex), createdAt, ttlSec: c.ttlSec, payload });
}

/** Vote TTL: until the report expires, capped at maxVoteTtlSec; at least 1 s. */
export function voteTtlSec(reportExpiresAt, now) {
  return Math.max(1, Math.min(REPORT_CONSTANTS.maxVoteTtlSec, reportExpiresAt - now));
}

export function buildVoteFrame({ seedHex, msgIdHex, createdAt, ttlSec, reportIdHex, yes }) {
  const key = keyFromSeed(seedHex);
  const payload = encodeVotePayload({ yes, reportId: fromHex(reportIdHex), voterPk: key.publicKey });
  return buildFrame({ privateKey: key.privateKey, srcId: srcIdFor(key.publicKey), msgId: fromHex(msgIdHex), createdAt, ttlSec, payload });
}

export function buildResolveFrame({ orgSeedHex, keyId, msgIdHex, createdAt, reportIdHex }) {
  const key = keyFromSeed(orgSeedHex);
  const payload = encodeResolvePayload({ keyId, reportId: fromHex(reportIdHex) });
  return buildFrame({
    privateKey: key.privateKey,
    srcId: srcIdFor(key.publicKey),
    msgId: fromHex(msgIdHex),
    createdAt,
    ttlSec: REPORT_CONSTANTS.resolveTtlSec,
    payload,
  });
}

/**
 * Decodes and verifies a REPORT / VOTE / RESOLVE frame at any hop count. `orgKeys` maps key_id -> pk hex.
 * Returns {ok:true, kind, ...fields} or {ok:false, reason}. Header-level rules of SPEC v1 §5/§6.1 that are
 * not specific to LOW-6 (expiry, dedup, max_hops range) are the caller's, as for every frame.
 */
export function decodeFrame(frameHex, orgKeys = {}) {
  const f = fromHex(frameHex);
  if (f.length < 38) return { ok: false, reason: 'length' };
  if (f[0] !== REPORT_CONSTANTS.frameVersion || f[1] !== REPORT_CONSTANTS.typeBcast) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = 38 + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  if (hex(f.subarray(28, 36)) !== REPORT_CONSTANTS.broadcastId) return { ok: false, reason: 'dst_id' };
  // SPEC §5.1: all-00 / all-ff src_id is never valid (rares nit b; checked before any key lookup).
  const srcHex = hex(f.subarray(20, 28));
  if (srcHex === '0000000000000000' || srcHex === 'ffffffffffffffff') return { ok: false, reason: 'src_id_reserved' };
  const header = f.subarray(0, 38);
  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  if (payload.length < 3) return { ok: false, reason: 'payload_len' };
  const keyId = payload[0];
  const kind = payload[1];
  const srcId = f.subarray(20, 28);
  const common = {
    msgId: hex(f.subarray(6, 14)),
    createdAt: f.readUInt32BE(14),
    ttlSec: f.readUInt16BE(18),
    srcId: hex(srcId),
    hopCount,
  };
  if (kind !== REPORT_CONSTANTS.kindReport && kind !== REPORT_CONSTANTS.kindVote && kind !== REPORT_CONSTANTS.kindResolve) {
    // SPEC §5.3 §7.1 announcements: organizer-signed BCAST, payload = key_id || kind || UTF-8 body (no version
    // byte at payload[2], unlike the LOW-6 kinds). Decoded here so the phone-side reference has ONE frame
    // parser for every BCAST kind: the header rules above (length, dst_id == BROADCAST_ID, reserved src_id)
    // and the §7.1 order below (key_id table -> src_id binding -> Ed25519) are not restated anywhere else.
    if (kind !== ANNOUNCE_CONSTANTS.kindAlert && kind !== ANNOUNCE_CONSTANTS.kindStageUpdate) {
      return { ok: false, reason: 'unknown_kind' };
    }
    if (keyId === REPORT_CONSTANTS.selfSignedKeyId || keyId > ANNOUNCE_CONSTANTS.maxOrgKeyId) {
      return { ok: false, reason: 'key_id' };
    }
    const maxBody = kind === ANNOUNCE_CONSTANTS.kindAlert
      ? ANNOUNCE_CONSTANTS.alertBodyMax
      : ANNOUNCE_CONSTANTS.stageBodyMax;
    const bodyLen = payloadLen - 2;
    if (bodyLen < 1 || bodyLen > maxBody) return { ok: false, reason: 'payload_len' };
    const announcePkHex = orgKeys[keyId];
    if (!announcePkHex) return { ok: false, reason: 'unknown_key' };
    const announcePk = fromHex(announcePkHex);
    if (!srcIdFor(announcePk).equals(srcId)) return { ok: false, reason: 'src_id' };
    if (!verifyEd25519(announcePk, signedBytes(header, payload), sig)) return { ok: false, reason: 'signature' };
    const body = payload.subarray(2);
    return {
      ok: true,
      kind: kind === ANNOUNCE_CONSTANTS.kindAlert ? 'alert' : 'stage',
      ...common,
      keyId,
      maxHops: f[4],
      bodyHex: hex(body),
      text: body.toString('utf8'),
    };
  }
  if (payload[2] !== REPORT_CONSTANTS.payloadVersion) return { ok: false, reason: 'payload_version' };

  if (kind === REPORT_CONSTANTS.kindResolve) {
    if (payloadLen !== REPORT_CONSTANTS.resolvePayloadLen) return { ok: false, reason: 'payload_len' };
    const pkHex = orgKeys[keyId];
    if (keyId === REPORT_CONSTANTS.selfSignedKeyId || !pkHex) return { ok: false, reason: 'unknown_key' };
    const pk = fromHex(pkHex);
    if (!srcIdFor(pk).equals(srcId)) return { ok: false, reason: 'src_id' };
    if (!verifyEd25519(pk, signedBytes(header, payload), sig)) return { ok: false, reason: 'signature' };
    return { ok: true, kind: 'resolve', ...common, keyId, reportId: hex(payload.subarray(3, 11)) };
  }

  // REPORT / VOTE: self-signed by the key in the payload.
  if (keyId !== REPORT_CONSTANTS.selfSignedKeyId) return { ok: false, reason: 'key_id' };
  const expectedLen = kind === REPORT_CONSTANTS.kindReport ? REPORT_CONSTANTS.reportPayloadLen : REPORT_CONSTANTS.votePayloadLen;
  if (payloadLen !== expectedLen) return { ok: false, reason: 'payload_len' };
  const pk = payload.subarray(12, 44);
  if (!srcIdFor(pk).equals(srcId)) return { ok: false, reason: 'src_id' };
  if (!verifyEd25519(pk, signedBytes(header, payload), sig)) return { ok: false, reason: 'signature' };

  if (kind === REPORT_CONSTANTS.kindReport) {
    const c = category(payload[3]);
    if (!c) return { ok: false, reason: 'category' };
    const latE6 = payload.readInt32BE(4);
    const lonE6 = payload.readInt32BE(8);
    if (!inBounds(latE6, lonE6)) return { ok: false, reason: 'out_of_bounds' };
    if (common.ttlSec !== c.ttlSec) return { ok: false, reason: 'ttl' };
    return { ok: true, kind: 'report', ...common, category: c.code, latE6, lonE6 };
  }
  if (payload[3] > 1) return { ok: false, reason: 'vote_value' };
  if (common.ttlSec > REPORT_CONSTANTS.maxVoteTtlSec) return { ok: false, reason: 'ttl' };
  return { ok: true, kind: 'vote', ...common, yes: payload[3] === 1, reportId: hex(payload.subarray(4, 12)) };
}

// MARK: - Report store (per phone; the server runs the same rules with exact counts)

/**
 * Applies decoded REPORT / VOTE / RESOLVE events in arrival order. Deterministic.
 * - REPORT: rate limit 3 per reporter src_id within |Δcreated_at| < 600 s; duplicates ignored.
 * - VOTE: 1 per (report, voter src_id), first wins; the reporter's own vote is ignored; a vote for an
 *   unknown report waits in a pending buffer (cap 1024, oldest dropped) until the report arrives.
 * - RESOLVE: marks the report resolved (also when it arrives before the report).
 */
export class ReportStore {
  constructor() {
    this.reports = new Map();
    this.acceptedByReporter = new Map();
    this.pendingVotes = [];
    this.resolvedIds = new Set();
  }

  apply(event) {
    switch (event.kind) {
      case 'report': return this.#applyReport(event);
      case 'vote': return this.#applyVote(event);
      case 'resolve': return this.#applyResolve(event);
      default: return 'ignored';
    }
  }

  #applyReport(e) {
    if (this.reports.has(e.msgId)) return 'duplicate';
    // Symmetric window |t − created_at| < 600 s (rares nit a): order of arrival doesn't matter.
    const times = (this.acceptedByReporter.get(e.srcId) ?? []).filter(
      (t) => Math.abs(e.createdAt - t) < REPORT_CONSTANTS.rateLimitWindowSec,
    );
    if (times.length >= REPORT_CONSTANTS.rateLimitReports) return 'rate_limited';
    this.acceptedByReporter.set(e.srcId, [...(this.acceptedByReporter.get(e.srcId) ?? []), e.createdAt]);
    const c = category(e.category);
    this.reports.set(e.msgId, {
      id: e.msgId,
      category: e.category,
      latE6: e.latE6,
      lonE6: e.lonE6,
      createdAt: e.createdAt,
      expiresAt: e.createdAt + c.ttlSec,
      reporter: e.srcId,
      votes: new Map(),
      resolved: this.resolvedIds.has(e.msgId),
    });
    const waiting = this.pendingVotes.filter((v) => v.reportId === e.msgId);
    this.pendingVotes = this.pendingVotes.filter((v) => v.reportId !== e.msgId);
    for (const v of waiting) this.#applyVote(v);
    return 'accepted';
  }

  #applyVote(e) {
    const r = this.reports.get(e.reportId);
    if (!r) {
      if (this.pendingVotes.length >= REPORT_CONSTANTS.maxPendingVotes) this.pendingVotes.shift();
      this.pendingVotes.push(e);
      return 'pending';
    }
    if (e.srcId === r.reporter) return 'own_report';
    if (r.votes.has(e.srcId)) return 'duplicate_voter';
    r.votes.set(e.srcId, e.yes);
    return 'counted';
  }

  #applyResolve(e) {
    this.resolvedIds.add(e.reportId);
    const r = this.reports.get(e.reportId);
    if (r) r.resolved = true;
    return r ? 'resolved' : 'resolved_unknown';
  }

  /** {yes, no, status}: resolved > expired (TTL, or No > Yes + 1 for the reporter) > escalated > active. */
  state(id, now) {
    const r = this.reports.get(id);
    if (!r) return null;
    let yes = 0;
    let no = 0;
    for (const v of r.votes.values()) (v ? yes++ : no++);
    let status;
    if (r.resolved) status = 'resolved';
    else if (now >= r.expiresAt || no > yes + 1) status = 'expired';
    else if (yes >= category(r.category).threshold) status = 'escalated';
    else status = 'active';
    return { yes, no, status };
  }
}

// MARK: - Sender rate limit, prompt rule, distance

/** Sender side: may this device originate another REPORT at `now`, given its own past report times? */
export function canSendReport(ownReportTimes, now) {
  const recent = ownReportTimes.filter((t) => Math.abs(now - t) < REPORT_CONSTANTS.rateLimitWindowSec);
  return recent.length < REPORT_CONSTANTS.rateLimitReports;
}

/** Haversine distance in metres (spherical Earth, mean radius 6371008.8 m). */
export function distanceM(lat1, lon1, lat2, lon2) {
  const rad = Math.PI / 180;
  const dLat = (lat2 - lat1) * rad;
  const dLon = (lon2 - lon1) * rad;
  const a = Math.sin(dLat / 2) ** 2 + Math.cos(lat1 * rad) * Math.cos(lat2 * rad) * Math.sin(dLon / 2) ** 2;
  return 2 * REPORT_CONSTANTS.earthRadiusM * Math.asin(Math.min(1, Math.sqrt(a)));
}

/** "Is this still valid?" once per report, within 50 m, never for own reports or after voting. */
export function shouldPrompt({ status, distance, isOwnReport, alreadyVoted, alreadyPrompted }) {
  return (status === 'active' || status === 'escalated')
    && distance <= REPORT_CONSTANTS.promptRadiusM
    && !isOwnReport && !alreadyVoted && !alreadyPrompted;
}
