/**
 * ORG-BACKEND / ORG-REPORTS-SYNC (d2fa3447, 4bbac11d): LOW-6 frame store for the server.
 *
 * CONTRACT (teodor-mistral ruling, task 4bbac11d): reports are NOT a DTO designed here. LOW-6 §6 is
 * authoritative and FRAME-based — phones already build REPORT/VOTE BCASTs (LOW-6b/c), the server
 * accepts that exact frame hex, decodes it with `core/reports/report.mjs` (never a second decoder)
 * and returns the same aggregates everybody counts: exact yes/no, thresholds, TTL, auto-expire.
 *
 * Reports carry the phone's own GPS fix at 1e-6 inside the festival bbox (LOW-6 §2). There is no
 * free text, no map picking, and no coarse rounding on this path.
 *
 * SINGLE SOURCE OF TRUTH for categories, thresholds, TTLs and the anti-abuse window:
 * core/reports/report.mjs (LOW-6, tasks 20231198 / 02a258ce).
 */

import {
  CATEGORIES,
  REPORT_CONSTANTS,
  category as categoryOf,
  decodeFrame,
} from '../../core/reports/report.mjs';
// ONE geometry implementation for the whole project: the zone polygons the heat path already
// uses (fixtures/map/heat_zones.json, HEAT §2). A desk row must never carry a second, drifting
// point-in-polygon.
import { pointInPolygon } from '../../core/heatmap/heatmap.mjs';

export { CATEGORIES, REPORT_CONSTANTS, decodeFrame };

export const ORG_REPORT_CONSTANTS = Object.freeze({
  /** Seconds a report's created_at may be ahead of the server (clock skew), per LOW-6 §6.1. */
  maxFutureSkewSec: 60,
  /** The desk list window: reports older than this are noise on the desk. */
  deskWindowSec: 24 * 3600,
  /** Pending votes waiting for a report to arrive (same cap as the phone-side ReportStore). */
  maxPendingVotes: REPORT_CONSTANTS.maxPendingVotes,
});

const HEX16 = /^[0-9a-f]{16}$/;
export const isReportId = (v) => typeof v === 'string' && HEX16.test(v);

/** latE6/lonE6 -> 6-decimal strings (the wire is already 1e-6; never re-round further). */
export const e6ToDegString = (e6) => (e6 / 1e6).toFixed(6);

/**
 * The LOW-6 decode vocabulary, ONE shared constant [RULED, msg 31c6f284 D3].
 *
 * These strings are core/reports `decodeFrame`'s own words. They are NOT ours to rename: they are
 * pinned in fixtures/reports/report_vectors.json and replayed by five suites, so this list only
 * restates the closed set. server.mjs answers a rejected frame with one of them verbatim and is
 * forbidden to keep a translation table (`bad_signature` -> `signature`, `bad_src_id` -> `src_id`,
 * `outside_bounds` -> `out_of_bounds`, `bad_payload_len` -> `payload_len`, `bad_ttl` -> `ttl`,
 * `bad_version` -> `payload_version`, `bad_kind` -> `unknown_kind` were all doc-only spellings).
 *
 * `frame_hex` is the one addition: the string is not lowercase hex at all, and §4 documents that as
 * `frame_hex_invalid` — together with `length`, which is "not a frame of the right length".
 */
export const FRAME_DECODE_REASONS = Object.freeze([
  'category',
  'dst_id',
  'key_id',
  'length',
  'not_bcast',
  'out_of_bounds',
  'payload_len',
  'payload_version',
  'signature',
  'src_id',
  'src_id_reserved',
  'ttl',
  'unknown_key',
  'unknown_kind',
  'vote_value',
]);

/** §4: `frame_hex_invalid` is exactly "not lowercase hex of the right length". */
export const isFrameHexInvalidReason = (reason) => reason === 'frame_hex' || reason === 'length';

/**
 * The 400 code for a rejected frame: the validator's own word, or `frame_hex_invalid` for a string
 * that is not hex of the right length. Anything unrecognised also lands on `frame_hex_invalid`,
 * because §4's error set is closed — a server may not invent a new public code at runtime.
 */
export function frameRejectionCode(reason) {
  const word = typeof reason === 'string' ? reason : '';
  if (isFrameHexInvalidReason(word)) return 'frame_hex_invalid';
  return FRAME_DECODE_REASONS.includes(word) ? word : 'frame_hex_invalid';
}

/**
 * Decode a frame the phone built. Thin wrapper that keeps ONE decoder in the project.
 * @returns {{ok:true, frame:object}|{ok:false, reason:string}}
 */
export function decodeReportFrame(frameHex, orgKeys) {
  if (typeof frameHex !== 'string' || !/^[0-9a-f]+$/.test(frameHex)) return { ok: false, reason: 'frame_hex' };
  const decoded = decodeFrame(frameHex, orgKeys);
  if (!decoded.ok) return { ok: false, reason: decoded.reason };
  return { ok: true, frame: decoded };
}

/** Cheap pre-checks the decoder leaves to the caller (LOW-6 §6.1: created_at window). */
/**
 * The 8-byte relay identities in a BCAST frame's hop trace (SPEC §6.1), in order, hex. Reads fixed
 * header offsets only — decodeFrame has already validated length/bounds/signature, and the trace is
 * NOT covered by the signature (signedBytes forces hop_count = 0), so it is evidence of carriage,
 * never of authorship.
 */
export function frameHopTrace(frameHex) {
  if (typeof frameHex !== 'string' || !/^[0-9a-f]+$/.test(frameHex)) return [];
  const buf = Buffer.from(frameHex, 'hex');
  if (buf.length < 38) return [];
  const hopCount = buf[3];
  const ids = [];
  for (let i = 0; i < hopCount; i += 1) {
    const off = 38 + 8 * i;
    if (off + 8 > buf.length) break;
    ids.push(buf.subarray(off, off + 8).toString('hex'));
  }
  return ids;
}

/**
 * Zone attribution for a STORED report fix: the id of the first bundled zone polygon that contains
 * it, or `null` when the fix is outside every zone.
 *
 * The desk draws `zoneLabel(report.zoneId)` on every card and its zone filter compares
 * `report.zoneId`, so a row without a zone is a row the operator cannot place and a filter that
 * matches nothing (that was REPORTS-VISIBILITY Z1/Z3: 19/19 live rows rendered "No zone" and
 * `zone=<n>` showed 0 rows because the wire never carried the field at all).
 *
 * `null` is the honest answer for a fix outside the polygon catalogue — never fold it into a
 * nearest zone, exactly like the heat path refuses `outside_zones` (HEAT §3). Zones are scanned in
 * ascending id order so a shared edge resolves deterministically to the lowest zone_id.
 *
 * @param {{id:number, polygon:number[][][]}[]} zones bundled zone rings, vertices as [lon, lat]
 * @param {number} latE6 the row's stored 1e-6 latitude (LOW-6 §2 — the phone's own fix)
 * @param {number} lonE6 the row's stored 1e-6 longitude
 * @returns {number|null}
 */
export function zoneForFix(zones, latE6, lonE6) {
  if (!Array.isArray(zones) || !Number.isFinite(latE6) || !Number.isFinite(lonE6)) return null;
  const lat = latE6 / 1e6;
  const lon = lonE6 / 1e6;
  for (const zone of zones) {
    if (Number.isInteger(zone?.id) && pointInPolygon(lon, lat, zone.polygon)) return zone.id;
  }
  return null;
}

export function frameTimeError(frame, nowSec) {
  if (frame.createdAt > nowSec + ORG_REPORT_CONSTANTS.maxFutureSkewSec) return 'future_timestamp';
  if (frame.createdAt + frame.ttlSec < nowSec) return 'expired';
  return null;
}

/** Count votes for one report: {yes, no}. */
export function countVotes(voteRows) {
  let yes = 0;
  let no = 0;
  for (const v of voteRows) (v.yes ? yes++ : no++);
  return { yes, no };
}

/**
 * LOW-6 §3 state machine, byte-for-byte the semantics of core/reports `ReportStore.state`:
 *   resolved > expired (TTL, or No > Yes + 1) > escalated (yes >= threshold) > active.
 */
export function reportState({ resolvedAt, resolvedStatus, expiresAt, categoryCode, votes, nowSec }) {
  const { yes, no } = votes;
  const cat = categoryOf(categoryCode);
  if (!cat) return { yes, no, status: 'unknown' };
  // A desk closure keeps its own word: 'resolved' (confirmed) or 'dismissed' (organizer-only).
  if (resolvedAt) return { yes, no, status: resolvedStatus === 'dismissed' ? 'dismissed' : 'resolved' };
  if (nowSec >= expiresAt || no > yes + 1) return { yes, no, status: 'expired' };
  if (yes >= cat.threshold) return { yes, no, status: 'escalated' };
  return { yes, no, status: 'active' };
}

/** Public report DTO: the shape the ruling fixes for GET /device/v1/reports/active. */
export function activeReportDto(row, voteRows, nowSec) {
  const cat = categoryOf(row.category);
  const votes = countVotes(voteRows);
  const state = reportState({
    resolvedAt: row.resolved_at,
    resolvedStatus: row.resolution_status,
    expiresAt: row.expires_at,
    categoryCode: row.category,
    votes,
    nowSec,
  });
  return {
    report_id: row.id,
    category: row.category,
    lat: e6ToDegString(row.lat_e6),
    lon: e6ToDegString(row.lon_e6),
    created_at: row.created_at,
    expires_at: row.expires_at,
    yes: state.yes,
    no: state.no,
    status: state.status,
  };
}

/** Workflow values the desk may set (§6.3). `ack` is presentation-only over the wire (§6.3.1). */
export const WORKFLOW_STATUSES = Object.freeze(['new', 'ack', 'resolved', 'dismissed']);

/**
 * The organizer WORKFLOW status — the only mutable field on a desk row, and the only thing
 * PATCH /org/v1/reports/{id} writes. Storage: `reports.resolution_status` (NULL until the desk acts).
 */
export function workflowStatusOf(row) {
  const value = row?.resolution_status;
  if (value === 'ack' || value === 'resolved' || value === 'dismissed') return value;
  if (row?.resolved_at) return 'resolved';
  return 'new';
}

/**
 * Desk DTO: the public fields plus the organizer extras (threshold, age, TTL, resolution).
 *
 * TWO independent fields, per spec v1.3 §6.3 (ORG-BACKEND-STATE-STATUS, msg 31c6f284):
 *   state  — the LOW-6 LIFECYCLE off the network: active | escalated | resolved | expired. READ-ONLY:
 *            recomputed from the vote counts, the category TTL and the RESOLVE frames on every read.
 *   status — the organizer WORKFLOW: new | ack | resolved | dismissed. Written by the desk alone.
 * The desk card must show BOTH (workflow chip + lifecycle badge); mapping `escalated` onto "New" is
 * the bug this split exists to kill. The DEVICE route keeps its single `status` key = lifecycle
 * (§5.2 is frozen wire: phones already read it there), which is why `activeReportDto` is untouched.
 *
 * `zone_id` (REPORTS-VISIBILITY Z1) is the bundled zone the stored fix falls in, or `null`. The desk
 * already renders and filters on it (§5.2 keeps the fix, §6 #10 keeps the zone catalogue); the wire
 * simply never carried it, so every card said "No zone" and the zone filter matched nothing.
 * It is ADDITIVE: no field of the frozen row shape moves, and an out-of-zone fix stays `null`.
 */
export function deskReportDto(row, voteRows, nowSec, { zoneId = null } = {}) {
  const cat = categoryOf(row.category);
  const base = activeReportDto(row, voteRows, nowSec);
  const state = base.status; // LOW-6 lifecycle, exactly as the device route reports it
  return {
    ...base,
    state,
    status: workflowStatusOf(row),
    id: base.report_id,
    category_name: cat?.id ?? 'unknown',
    threshold: cat?.threshold ?? null,
    ttl_sec: cat?.ttlSec ?? 0,
    votes_to_threshold: state === 'active'
      ? Math.max(0, (cat?.threshold ?? 0) - base.yes)
      : 0,
    age_sec: Math.max(0, nowSec - row.created_at),
    expires_in_sec: Math.max(0, row.expires_at - nowSec),
    resolved: state === 'resolved',
    resolution_status: row.resolution_status ?? null,
    resolved_at: row.resolved_at ?? null,
    resolved_by: row.resolved_by ?? null,
    resolution_frame_hex: row.resolution_frame ?? null,
    zone_id: Number.isInteger(zoneId) ? zoneId : null,
  };
}

/**
 * Anti-abuse ceilings the server enforces on top of LOW-6's per-device rules:
 *  - REPORT: REPORT_CONSTANTS.rateLimitReports per REPORT_CONSTANTS.rateLimitWindowSec (3 / 10 min);
 *  - VOTE: one vote per report per device (enforced by the votes primary key), 60 votes/hour/device.
 */
export function reportRateExceeded(recentTimestamps, nowSec) {
  const window = REPORT_CONSTANTS.rateLimitWindowSec;
  const recent = recentTimestamps.filter((t) => Math.abs(nowSec - t) < window);
  return recent.length >= REPORT_CONSTANTS.rateLimitReports;
}
