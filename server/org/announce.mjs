/**
 * ORG-BACKEND (d2fa3447): announcement + resolution signing.
 *
 * Two frames are produced here, both with the organiser Ed25519 key and both verifiable with the
 * SAME decoder a phone uses over BLE (`decodeFrame` from core/reports/report.mjs):
 *
 *  1. STAGE_UPDATE — BCAST kind 0x02, payload is the JSON of docs/SPEC.md §5.4:
 *       {"stage":"Main","act":"Band Name","next":"Other Band","queue_min":12,"crowd":3}
 *     Header fields come from core/reports `encodeHeader` (38 B, max_hops 2, BCAST 0x03), signed
 *     bytes = header(hop_count 0) || payload (SPEC §5.5).
 *
 *  2. RESOLVE — LOW-6 kind 0x05, built by core/reports `buildResolveFrame` (11-byte payload,
 *     `key_id` in 1..8), so a resolution the desk triggers over HTTPS is byte-identical to the one
 *     phones relay over BLE.
 *
 * ALERT text announcements (kind 0x01) are deliberately NOT built here: LOW-6/SPEC define the
 * STAGE_UPDATE payload byte layout but the free-text ALERT body only as a phone-side screen, and
 * inventing a wire layout would break the "one decoder" promise. Documented as a gap in the DONE.
 */

import crypto from 'node:crypto';
import {
  REPORT_CONSTANTS,
  buildResolveFrame,
  decodeFrame,
  keyFromSeed,
  signedBytes,
  encodeHeader,
  srcIdFor,
} from '../../core/reports/report.mjs';

export const STAGE_UPDATE_KIND = 0x02;
/** SPEC §5.2 header is 38 bytes; core/reports does not export a headerLen constant for it. */
const HEADER_LEN = 38;
/** Kind registry seat for STAGE_UPDATE is 0x02 (docs/SPEC.md §5.1); key ids 1..8 are organiser keys. */
const STAGE_PAYLOAD_VERSION = 0x01;

/**
 * Validate the organizer's stage-update JSON (docs/SPEC.md §5.4).
 * Unknown keys are ignored by the spec; we reject them instead so the signed bytes are predictable.
 */
export function validateStageUpdate(body) {
  if (body === null || typeof body !== 'object' || Array.isArray(body)) return { ok: false, reason: 'body_type' };
  const allowed = new Set(['stage', 'act', 'next', 'queue_min', 'crowd', 'type']);
  for (const key of Object.keys(body)) {
    if (!allowed.has(key)) return { ok: false, reason: `unknown_field:${key}` };
  }
  if (typeof body.stage !== 'string' || body.stage.trim() === '' || body.stage.length > 32) {
    return { ok: false, reason: 'invalid_stage' };
  }
  if (typeof body.act !== 'string' || body.act.trim() === '' || body.act.length > 48) {
    return { ok: false, reason: 'invalid_act' };
  }
  if (body.next !== undefined && (typeof body.next !== 'string' || body.next.length > 48)) {
    return { ok: false, reason: 'invalid_next' };
  }
  if (body.queue_min !== undefined && (!Number.isInteger(body.queue_min) || body.queue_min < 0)) {
    return { ok: false, reason: 'invalid_queue_min' };
  }
  if (body.crowd !== undefined && (!Number.isInteger(body.crowd) || body.crowd < 0 || body.crowd > 4)) {
    return { ok: false, reason: 'invalid_crowd' };
  }
  const payload = { stage: body.stage };
  if (body.act !== undefined) payload.act = body.act;
  if (body.next !== undefined) payload.next = body.next;
  if (body.queue_min !== undefined) payload.queue_min = body.queue_min;
  if (body.crowd !== undefined) payload.crowd = body.crowd;
  return { ok: true, value: payload };
}

/**
 * Build a signed STAGE_UPDATE BCAST frame.
 * @returns {{frameHex: string, msgIdHex: string, createdAt: number, ttlSec: number}}
 */
export function buildStageUpdateFrame({
  signingSeedHex,
  keyId = 1,
  payload,
  createdAt,
  ttlSec = 600,
  msgIdHex = crypto.randomBytes(8).toString('hex'),
}) {
  if (!Number.isInteger(keyId) || keyId < 1 || keyId > 8) {
    throw new RangeError('STAGE_UPDATE key_id must be an organizer key in 1..8 (never 0)');
  }
  const { privateKey, publicKey } = keyFromSeed(signingSeedHex);
  const body = Buffer.from(JSON.stringify(payload), 'utf8');
  // payload = ver(1) || kind(1) || json  (the kind/ver prefix keeps one decode path for BCASTs)
  const payloadBuf = Buffer.concat([Buffer.from([STAGE_PAYLOAD_VERSION, STAGE_UPDATE_KIND]), body]);
  const header = encodeHeader({
    hopCount: 0,
    maxHops: REPORT_CONSTANTS.maxHops,
    msgId: Buffer.from(msgIdHex, 'hex'),
    createdAt,
    ttlSec,
    srcId: srcIdFor(publicKey),
    payloadLen: payloadBuf.length,
  });
  const sig = crypto.sign(null, signedBytes(header, payloadBuf), privateKey);
  return {
    frameHex: Buffer.concat([header, payloadBuf, sig]).toString('hex'),
    msgIdHex,
    createdAt,
    ttlSec,
  };
}

/**
 * Build the LOW-6 RESOLVE frame for a report (kind 0x05, organizer key).
 * Straight through core/reports so the bytes match what phones verify.
 */
export function buildResolutionFrame({
  signingSeedHex,
  keyId = 1,
  reportIdHex,
  createdAt,
  msgIdHex = crypto.randomBytes(8).toString('hex'),
}) {
  const frameHex = buildResolveFrame({
    orgSeedHex: signingSeedHex,
    keyId,
    msgIdHex,
    createdAt,
    reportIdHex,
  });
  return {
    frameHex: typeof frameHex === 'string' ? frameHex : Buffer.from(frameHex).toString('hex'),
    msgIdHex,
    createdAt,
    kind: REPORT_CONSTANTS.kindResolve,
  };
}

/**
 * Verify a frame the way a phone does (LOW-6 §4 / SPEC §7.1): key table is {keyId: pkHex|Buffer}.
 * Returns {ok, reason, frame}.
 */
export function verifyFrame(frameHex, orgKeys) {
  return decodeFrame(frameHex, orgKeys);
}

/**
 * Verify a STAGE_UPDATE BCAST the way a phone does (SPEC §7.1): key_id in the org table, src_id matches
 * SHA-256(org_pk)[0..8], Ed25519 signature over header(hop 0) || payload. LOW-6's `decodeFrame` only
 * knows the LOW-6 kinds, so this re-uses the same primitives instead of inventing a decoder.
 */
export function verifyStageUpdateFrame(frameHex, orgKeys = {}) {
  if (typeof frameHex !== 'string' || !/^[0-9a-f]+$/.test(frameHex)) return { ok: false, reason: 'frame_hex' };
  const f = Buffer.from(frameHex, 'hex');
  if (f.length < HEADER_LEN + 2 + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  if (f[0] !== REPORT_CONSTANTS.frameVersion || f[1] !== REPORT_CONSTANTS.typeBcast) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const payloadStart = HEADER_LEN + 8 * hopCount;
  if (f.length !== payloadStart + payloadLen + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  const payload = f.subarray(payloadStart, payloadStart + payloadLen);
  if (payload.length < 2) return { ok: false, reason: 'payload_len' };
  if (payload[0] !== STAGE_PAYLOAD_VERSION || payload[1] !== STAGE_UPDATE_KIND) return { ok: false, reason: 'not_stage_update' };
  // src_id (SHA-256(org_pk)[0..8]) identifies the key, so match it against the org key table and
  // verify the Ed25519 signature over header(hop 0) || payload.
  const srcId = f.subarray(20, 28);
  const sig = f.subarray(payloadStart + payloadLen);
  const candidates = Object.entries(orgKeys);
  for (const [id, hexPk] of candidates) {
    const pk = Buffer.from(hexPk, 'hex');
    if (!srcIdFor(pk).equals(srcId)) continue;
    const header = f.subarray(0, HEADER_LEN);
    const signed = Buffer.concat([header, payload]);
    if (!crypto.verify(null, signed, crypto.createPublicKey({
      key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pk]),
      format: 'der',
      type: 'spki',
    }), sig)) {
      return { ok: false, reason: 'signature' };
    }
    let json = null;
    try { json = JSON.parse(payload.subarray(2).toString('utf8')); } catch { return { ok: false, reason: 'payload_json' }; }
    return { ok: true, kind: 'stage_update', keyId: Number(id), payload: json, createdAt: f.readUInt32BE(14), ttlSec: f.readUInt16BE(18) };
  }
  return { ok: false, reason: 'unknown_key' };
}
