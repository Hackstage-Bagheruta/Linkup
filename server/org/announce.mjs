/**
 * ORG-BACKEND (d2fa3447): announcement + resolution signing, SPEC-correct.
 *
 * Frame layouts (docs/SPEC.md §5.1-§5.4, §7.1; LOW-6 §3 for RESOLVE):
 *   BCAST 0x03, dst = ff..ff, payload_len = 2 + body.length:
 *     payload[0] = key_id (organizer key 1..8, never 0)
 *     payload[1] = kind   0x01 ALERT (UTF-8 text, 1..200 bytes)
 *                         0x02 STAGE_UPDATE (UTF-8 JSON per §5.4, 1..392 bytes)
 *     payload[2..] = body  — there is NO version byte
 *   signed bytes = header(hop_count forced 0) || payload, Ed25519, pure, no prehash.
 *   RESOLVE is BCAST kind 0x05 built by core/reports `buildResolveFrame` (11-byte payload).
 *
 * The conformance harness (test/org-conformance) verified this layout against SPEC §7.1/§7.2; the
 * earlier `ver|kind` payload was wrong and is gone.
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

export const ALERT_KIND = 0x01;
export const STAGE_UPDATE_KIND = 0x02;
/** SPEC §5.2 header is 38 bytes; core/reports does not export a headerLen constant for it. */
const HEADER_LEN = 38;

export const ANNOUNCE_LIMITS = Object.freeze({
  alertBytes: 200,
  stageBytes: 392,
  titleChars: 80,
  bodyChars: 500,
  priorityMax: 2,
});

/**
 * Desk history columns for the spec v2 shapes (ANNOUNCE-DESK-TEXT). An ALERT carries ONE signed
 * string and a STAGE_UPDATE a JSON payload, so the columns the desk renders are derived from exactly
 * what the frame carries instead of a second copy that can drift. The frame bytes are never touched.
 */
export function alertTitleFromText(text) {
  const firstLine = String(text ?? '').split('\n')[0].trim();
  return firstLine.length > ANNOUNCE_LIMITS.titleChars
    ? firstLine.slice(0, ANNOUNCE_LIMITS.titleChars).trimEnd()
    : firstLine;
}

/** Everything after the first line, or null for a single-line alert. */
export function alertBodyFromText(text) {
  const rest = String(text ?? '').split('\n').slice(1).join('\n').trim();
  return rest === '' ? null : rest;
}

/** `Main - Signal Coast`, or just the stage when the act is not known yet. */
export function stageTitleFromPayload(payload) {
  const stage = String(payload?.stage ?? '').trim();
  const act = String(payload?.act ?? '').trim();
  return act === '' ? stage : `${stage} - ${act}`;
}

/**
 * `priority` [RULED, spec v2 §6.1]: integer 0..2, default 0. Desk ordering only — it never enters the
 * frame, so a phone cannot see it and the signature does not cover it.
 */
function validatePriority(raw) {
  if (raw === undefined || raw === null) return { ok: true, value: 0 };
  if (!Number.isInteger(raw) || raw < 0 || raw > ANNOUNCE_LIMITS.priorityMax) {
    return { ok: false, reason: 'invalid_priority' };
  }
  return { ok: true, value: raw };
}

/**
 * spec v2 §4 pins `400 unknown_field:<name>` for "a field the frozen body does not define", and §6.1
 * names the superseded ones (`title`, `body`, `severity`, …): those are rejected by NAME so a v0 desk
 * client learns immediately that it is sending a shape the platform dropped. Any OTHER key is simply
 * ignored — a desk may attach its own `desk_note`/`trace_id` and the announcement still publishes
 * (a strict whitelist would make a harmless client annotation a 400).
 */
const SUPERSEDED_FIELDS = Object.freeze(['title', 'body', 'severity', 'photo_b64', 'coarse_lat', 'coarse_lon', 'note']);

function supersededField(body) {
  for (const key of SUPERSEDED_FIELDS) {
    if (Object.prototype.hasOwnProperty.call(body, key)) return { ok: false, reason: `unknown_field:${key}` };
  }
  return null;
}

const AUDIENCES = new Set(['all', 'zones']);

/**
 * Validate an audience object (msg 7313): {kind:"all"|"zones", zone_ids?:number[]}.
 * Absent audience means "all".
 */
export function validateAudience(audience) {
  if (audience === undefined || audience === null) return { ok: true, value: { kind: 'all', zone_ids: [] } };
  if (typeof audience !== 'object' || Array.isArray(audience)) return { ok: false, reason: 'invalid_audience' };
  const kind = audience.kind ?? 'all';
  if (!AUDIENCES.has(kind)) return { ok: false, reason: 'invalid_audience' };
  const ids = audience.zone_ids ?? [];
  if (!Array.isArray(ids) || ids.some((id) => !Number.isInteger(id) || id < 0 || id > 63)) {
    return { ok: false, reason: 'invalid_audience' };
  }
  return { ok: true, value: { kind, zone_ids: [...ids] } };
}

/**
 * Validate a stage-update JSON body (docs/SPEC.md §5.4). Unknown keys are rejected so the signed
 * bytes are predictable; `audience` / `expires_ts` are envelope fields, not payload fields.
 */
export function validateStageUpdate(body) {
  if (body === null || typeof body !== 'object' || Array.isArray(body)) return { ok: false, reason: 'body_type' };
  const allowed = new Set(['stage', 'act', 'next', 'queue_min', 'crowd', 'type', 'audience', 'expires_ts']);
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
  if (Buffer.byteLength(JSON.stringify(payload), 'utf8') > ANNOUNCE_LIMITS.stageBytes) {
    return { ok: false, reason: 'stage_too_long' };
  }
  return { ok: true, value: payload };
}

/**
 * Validate the three announcement bodies the desk may send (msg 7313 + ORGANIZER-PLATFORM §6 #6):
 *   {kind:"alert", text, audience?, expires_ts?}                       -> ALERT 0x01
 *   {type:"stage_update", stage, act, ..., audience?, expires_ts?}     -> STAGE_UPDATE 0x02
 *   {title, body, priority, audience, expires_ts}                      -> v0 alert (title||body text)
 */
export function validateAnnouncement(body) {
  if (body === null || typeof body !== 'object' || Array.isArray(body)) return { ok: false, reason: 'body_type' };
  const audience = validateAudience(body.audience);
  if (!audience.ok) return audience;
  const expiresTs = body.expires_ts;
  if (expiresTs !== undefined && (!Number.isInteger(expiresTs) || expiresTs < 0)) {
    return { ok: false, reason: 'invalid_expires_ts' };
  }

  if (body.kind === 'alert' || body.kind === 1
      || (body.kind === undefined && typeof body.text === 'string' && body.title === undefined && body.stage === undefined)) {
    if (typeof body.text !== 'string' || body.text.trim() === '') return { ok: false, reason: 'invalid_text' };
    if (Buffer.byteLength(body.text, 'utf8') > ANNOUNCE_LIMITS.alertBytes) return { ok: false, reason: 'text_too_long' };
    // spec v2 §6.1 [RULED]: {kind, text, audience, priority} — `priority` (0..2) is desk-side
    // ordering only; it is not in the signed frame and cannot be pushed to phones.
    const priority = validatePriority(body.priority);
    if (!priority.ok) return priority;
    const unknown = supersededField(body);
    if (unknown) return unknown;
    return {
      ok: true,
      value: {
        kind: 'alert',
        frameKind: ALERT_KIND,
        text: body.text,
        priority: priority.value,
        audience: audience.value,
        expiresTs: expiresTs ?? null,
        ttlSec: Number.isInteger(body.ttl_sec) ? body.ttl_sec : null,
      },
    };
  }

  if (body.type === 'stage_update' || body.stage !== undefined) {
    const stage = validateStageUpdate(body);
    if (!stage.ok) return stage;
    return { ok: true, value: { kind: 'stage_update', frameKind: STAGE_UPDATE_KIND, payload: stage.value, audience: audience.value, expiresTs: expiresTs ?? null } };
  }

  if (typeof body.title === 'string' || typeof body.body === 'string') {
    if (typeof body.title !== 'string' || body.title.trim() === '') return { ok: false, reason: 'invalid_title' };
    if (body.title.length > ANNOUNCE_LIMITS.titleChars) return { ok: false, reason: 'title_too_long' };
    if (typeof body.body !== 'string' || body.body.trim() === '') return { ok: false, reason: 'invalid_body' };
    if (body.body.length > ANNOUNCE_LIMITS.bodyChars) return { ok: false, reason: 'body_too_long' };
    const priority = body.priority ?? 0;
    if (!Number.isInteger(priority) || priority < 0 || priority > ANNOUNCE_LIMITS.priorityMax) {
      return { ok: false, reason: 'invalid_priority' };
    }
    const text = `${body.title}\n${body.body}`;
    if (Buffer.byteLength(text, 'utf8') > ANNOUNCE_LIMITS.alertBytes) return { ok: false, reason: 'text_too_long' };
    return { ok: true, value: { kind: 'alert', frameKind: ALERT_KIND, text, title: body.title, body: body.body, priority, audience: audience.value, expiresTs: expiresTs ?? null } };
  }

  return { ok: false, reason: 'unknown_announcement' };
}

/** Low-level signer: payload = key_id | kind | UTF-8 body. */
function signBcast({ signingSeedHex, keyId, kind, bodyBytes, createdAt, ttlSec, msgIdHex }) {
  if (!Number.isInteger(keyId) || keyId < 1 || keyId > 8) {
    throw new RangeError('announcement key_id must be an organizer key in 1..8 (never 0)');
  }
  const { privateKey, publicKey } = keyFromSeed(signingSeedHex);
  const payload = Buffer.concat([Buffer.from([keyId, kind]), bodyBytes]);
  const header = encodeHeader({
    hopCount: 0,
    maxHops: REPORT_CONSTANTS.maxHops,
    msgId: Buffer.from(msgIdHex, 'hex'),
    createdAt,
    ttlSec,
    srcId: srcIdFor(publicKey),
    payloadLen: payload.length,
  });
  const sig = crypto.sign(null, signedBytes(header, payload), privateKey);
  return { frameHex: Buffer.concat([header, payload, sig]).toString('hex'), msgIdHex, createdAt, ttlSec, keyId, kind };
}

/** ALERT (0x01) frame carrying UTF-8 text. */
export function buildAlertFrame({ signingSeedHex, keyId = 1, text, createdAt, ttlSec = 600, msgIdHex = crypto.randomBytes(8).toString('hex') }) {
  const bodyBytes = Buffer.from(text, 'utf8');
  if (bodyBytes.length < 1 || bodyBytes.length > ANNOUNCE_LIMITS.alertBytes) {
    throw new RangeError(`alert body must be 1..${ANNOUNCE_LIMITS.alertBytes} UTF-8 bytes`);
  }
  return signBcast({ signingSeedHex, keyId, kind: ALERT_KIND, bodyBytes, createdAt, ttlSec, msgIdHex });
}

/** STAGE_UPDATE (0x02) frame carrying the SPEC §5.4 JSON. */
export function buildStageUpdateFrame({ signingSeedHex, keyId = 1, payload, createdAt, ttlSec = 600, msgIdHex = crypto.randomBytes(8).toString('hex') }) {
  const bodyBytes = Buffer.from(JSON.stringify(payload), 'utf8');
  if (bodyBytes.length < 1 || bodyBytes.length > ANNOUNCE_LIMITS.stageBytes) {
    throw new RangeError(`stage body must be 1..${ANNOUNCE_LIMITS.stageBytes} bytes`);
  }
  return signBcast({ signingSeedHex, keyId, kind: STAGE_UPDATE_KIND, bodyBytes, createdAt, ttlSec, msgIdHex });
}

/**
 * Verify an announcement frame exactly as a phone does over BLE (SPEC §5.3/§5.4 + §7.1).
 * @returns {{ok:true, keyId:number, kind:'alert'|'stage', text:string, msgId:string, createdAt:number, ttlSec:number}
 *          |{ok:false, reason:string}}
 */
export function verifyAnnouncementFrame(frameHex, orgKeys = {}) {
  if (typeof frameHex !== 'string' || !/^[0-9a-f]+$/.test(frameHex)) return { ok: false, reason: 'frame_hex' };
  const f = Buffer.from(frameHex, 'hex');
  if (f.length < HEADER_LEN + 3 + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  if (f[0] !== REPORT_CONSTANTS.frameVersion || f[1] !== REPORT_CONSTANTS.typeBcast) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = HEADER_LEN + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  // SPEC §5.1 header byte 28..36: `dst_id` MUST be BROADCAST_ID if and only if `type` is BCAST, else
  // drop (all-00 included). The signature covers this field, so a flipped dst_id also fails
  // `signature` — that is the accident this check removes: a frame an organizer key actually SIGNED
  // with a unicast dst_id must be dropped by name, exactly as core/reports `decodeFrame` does, and
  // the Kotlin/Swift ports must copy this check rather than lean on the signature.
  if (f.subarray(28, 36).toString('hex') !== REPORT_CONSTANTS.broadcastId) return { ok: false, reason: 'dst_id' };
  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  if (payloadLen < 3 || payloadLen > 394) return { ok: false, reason: 'payload_len' };
  const keyId = payload[0];
  const kindByte = payload[1];
  if (keyId === 0 || keyId > 8) return { ok: false, reason: 'key_id' };
  if (kindByte !== ALERT_KIND && kindByte !== STAGE_UPDATE_KIND) return { ok: false, reason: 'unknown_kind' };
  const bodyLen = payloadLen - 2;
  const maxBody = kindByte === ALERT_KIND ? ANNOUNCE_LIMITS.alertBytes : ANNOUNCE_LIMITS.stageBytes;
  if (bodyLen < 1 || bodyLen > maxBody) return { ok: false, reason: 'payload_len' };
  const pkHex = orgKeys[keyId];
  if (!pkHex) return { ok: false, reason: 'unknown_key' };
  const pk = Buffer.from(pkHex, 'hex');
  const srcId = f.subarray(20, 28);
  if (!srcIdFor(pk).equals(srcId)) return { ok: false, reason: 'src_id' };
  const header = f.subarray(0, HEADER_LEN);
  let verified = false;
  try {
    verified = crypto.verify(null, signedBytes(header, payload), crypto.createPublicKey({
      key: Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pk]),
      format: 'der',
      type: 'spki',
    }), sig);
  } catch {
    verified = false;
  }
  if (!verified) return { ok: false, reason: 'signature' };
  return {
    ok: true,
    keyId,
    kind: kindByte === ALERT_KIND ? 'alert' : 'stage',
    kindByte,
    text: payload.subarray(2).toString('utf8'),
    msgId: f.subarray(6, 14).toString('hex'),
    createdAt: f.readUInt32BE(14),
    ttlSec: f.readUInt16BE(18),
  };
}

/** Back-compat alias used by the unit tests. */
export const verifyStageUpdateFrame = verifyAnnouncementFrame;

/**
 * LOW-6 RESOLVE frame for a report (kind 0x05, organizer key) — straight through core/reports so the
 * bytes match what phones verify, including ttl_sec = REPORT_CONSTANTS.resolveTtlSec.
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

/** Verify a LOW-6 frame the way a phone does (RESOLVE included). */
export function verifyFrame(frameHex, orgKeys) {
  return decodeFrame(frameHex, orgKeys);
}
