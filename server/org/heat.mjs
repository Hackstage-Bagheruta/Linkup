/**
 * ORG-BACKEND (d2fa3447): the desk's read-only window onto the crowd heatmap.
 *
 * It PROXIES the existing HEAT-1 service (GET /heatmap, docs/spec/HEAT.md §6) instead of
 * recomputing anything: one aggregator, one signing key, one wire format. Hard timeout so a slow or
 * dead heatmap can never block the organizer desk; on failure the desk gets the last good snapshot
 * (bounded cache) or a 503 with a reason, never a hanging request.
 */

import { HEAT_CONSTANTS, unpackLevels } from '../../core/heatmap/heatmap.mjs';

const DEFAULT_TIMEOUT_MS = 1500;
const DEFAULT_TTL_MS = 3000;

/**
 * "Nobody is listening there" is not the same finding as "it answered badly", and the desk has to be
 * able to say which one it is. A connection-establishment failure means the heat service is NOT
 * DEPLOYED on this origin (deploy/org ships the org stack without HEAT_GRID); a slow or 5xx uplink
 * means it is deployed and unwell. Undici hides the syscall, so the message is the only signal when
 * `cause.code` is absent.
 */
const NOT_DEPLOYED_CODES = new Set([
  'ECONNREFUSED',
  'ENOTFOUND',
  'EAI_AGAIN',
  'EHOSTUNREACH',
  'ENETUNREACH',
]);

function classifyFailure(err) {
  if (err?.name === 'AbortError') return { kind: 'timeout', error: 'timeout' };
  const code = err?.cause?.code ?? err?.code ?? null;
  if (code && NOT_DEPLOYED_CODES.has(code)) return { kind: 'not_deployed', error: `not_deployed:${code}` };
  const message = String(err?.message || err);
  if (!code && /fetch failed/i.test(message)) return { kind: 'not_deployed', error: 'not_deployed:connect' };
  return { kind: 'unreachable', error: message };
}

/**
 * @param {object} opts
 * @param {string} opts.baseUrl        e.g. http://127.0.0.1:8787
 * @param {number} [opts.timeoutMs]
 * @param {number} [opts.ttlMs]        how long a fetched snapshot stays fresh
 * @param {Function} [opts.fetchImpl]  injectable for tests
 */
export function createHeatProxy({
  baseUrl = 'http://127.0.0.1:8787',
  timeoutMs = DEFAULT_TIMEOUT_MS,
  ttlMs = DEFAULT_TTL_MS,
  fetchImpl = globalThis.fetch,
} = {}) {
  let cache = null; // { at, body }
  // The last observation, kept so /org/v1/health can state what this deployment actually has without
  // making a request of its own (a health check must never depend on a dead upstream).
  let last = { ok: null, kind: 'unprobed', error: null, at: null };

  async function fetchSnapshot(nowMs) {
    const url = `${baseUrl.replace(/\/$/, '')}/heatmap`;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const res = await fetchImpl(url, { signal: controller.signal, headers: { accept: 'application/json' } });
      if (!res.ok) {
        const failure = res.status >= 500
          ? { kind: 'unreachable', error: `heatmap_status_${res.status}` }
          : { kind: 'not_deployed', error: `not_deployed:status_${res.status}` };
        throw Object.assign(new Error(failure.error), { heatFailure: failure });
      }
      const body = await res.json();
      if (!body || typeof body.frame_hex !== 'string') throw new Error('heatmap_invalid');
      cache = { at: nowMs, body };
      last = { ok: true, kind: 'ok', error: null, at: nowMs };
      return { ok: true, body, cached: false };
    } catch (err) {
      const failure = err?.heatFailure ?? classifyFailure(err);
      last = { ok: false, kind: failure.kind, error: failure.error, at: nowMs };
      return { ok: false, kind: failure.kind, error: failure.error, cached: cache !== null };
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    /** Drop the snapshot so the next get() re-reads the uplink (used after a desk override). */
    invalidate() {
      cache = null;
    },
    /** Never rejects: always resolves to a JSON-able result. */
    async get({ nowMs = Date.now() } = {}) {
      if (cache && nowMs - cache.at < ttlMs) return { ok: true, body: cache.body, cached: true };
      const fresh = await fetchSnapshot(nowMs);
      if (fresh.ok) return fresh;
      if (cache) return { ok: true, body: cache.body, cached: true, stale_reason: fresh.error };
      return { ok: false, kind: fresh.kind, error: fresh.error };
    },
    /**
     * What this deployment has, not what it wishes it had. `deployed:false` is the honest answer on
     * the shipped org stack (no HEAT service behind ORG_HEAT_URL); the desk says so instead of
     * painting an outage, and `HEAT_GRID` stays off until a human lead deploys heat.
     */
    status() {
      return {
        base_url: baseUrl,
        configured: Boolean(baseUrl),
        deployed: last.ok === true ? true : last.kind === 'not_deployed' ? false : null,
        state: last.ok === true ? 'ok' : last.kind,
        last_error: last.error,
        last_checked_at: last.at,
        timeoutMs,
        ttlMs,
        hasCache: cache !== null,
        // kept for readers of the older shape
        baseUrl,
        lastError: last.error,
      };
    },
  };
}

/**
 * STRUCTURAL parse of a HEATMAP frame (docs/spec/HEAT.md §5-§6): header fields + packed levels only.
 * It deliberately does NOT authenticate: it exists so the desk can still show levels from an uplink
 * that signs with a key this deployment does not carry in org_keys.json, and re-sign those levels
 * with the organizer key before handing the frame to a browser or phone. Anything that needs
 * authenticity uses core/heatmap decodeHeatmapFrame.
 */
export function parseHeatmapLevels(frameHexOrBytes) {
  let buf;
  try {
    buf = Buffer.isBuffer(frameHexOrBytes)
      ? frameHexOrBytes
      : Buffer.from(String(frameHexOrBytes), 'hex');
  } catch {
    return { ok: false, reason: 'not_hex' };
  }
  const headerLen = HEAT_CONSTANTS.headerLen;
  if (!buf || buf.length < headerLen + HEAT_CONSTANTS.payloadHeaderLen + 1 + HEAT_CONSTANTS.signatureLen) {
    return { ok: false, reason: 'frame_too_short' };
  }
  const hopCount = buf[3];
  const payloadLen = buf.readUInt16BE(36);
  const payloadStart = headerLen + 8 * hopCount;
  if (payloadStart + payloadLen > buf.length) return { ok: false, reason: 'length_mismatch' };
  const payload = buf.subarray(payloadStart, payloadStart + payloadLen);
  if (payload.length < HEAT_CONSTANTS.payloadHeaderLen + 1) return { ok: false, reason: 'bad_payload_len' };
  const keyId = payload[0];
  const kind = payload[1];
  const snapshotAt = payload.readUInt32BE(3);
  const zoneCount = payload[7];
  if (kind !== HEAT_CONSTANTS.kindHeatmap) return { ok: false, reason: 'bad_kind' };
  const unpacked = unpackLevels(payload.subarray(8), zoneCount);
  if (!unpacked.ok) return { ok: false, reason: unpacked.reason };
  return {
    ok: true,
    keyId,
    kind,
    snapshotAt,
    ttlSec: buf.readUInt16BE(18),
    hopCount,
    zoneCount,
    levels: unpacked.levels,
  };
}
