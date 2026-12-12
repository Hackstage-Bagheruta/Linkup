/**
 * ORG-BACKEND (d2fa3447): the desk's read-only window onto the crowd heatmap.
 *
 * It PROXIES the existing HEAT-1 service (GET /heatmap, docs/spec/HEAT.md §6) instead of
 * recomputing anything: one aggregator, one signing key, one wire format. Hard timeout so a slow or
 * dead heatmap can never block the organizer desk; on failure the desk gets the last good snapshot
 * (bounded cache) or a 503 with a reason, never a hanging request.
 */

const DEFAULT_TIMEOUT_MS = 1500;
const DEFAULT_TTL_MS = 3000;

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
  let lastError = null;

  async function fetchSnapshot(nowMs) {
    const url = `${baseUrl.replace(/\/$/, '')}/heatmap`;
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    try {
      const res = await fetchImpl(url, { signal: controller.signal, headers: { accept: 'application/json' } });
      if (!res.ok) throw new Error(`heatmap_status_${res.status}`);
      const body = await res.json();
      if (!body || typeof body.frame_hex !== 'string') throw new Error('heatmap_invalid');
      cache = { at: nowMs, body };
      lastError = null;
      return { ok: true, body, cached: false };
    } catch (err) {
      lastError = err?.name === 'AbortError' ? 'timeout' : String(err?.message || err);
      return { ok: false, error: lastError, cached: cache !== null };
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    /** Never rejects: always resolves to a JSON-able result. */
    async get({ nowMs = Date.now() } = {}) {
      if (cache && nowMs - cache.at < ttlMs) return { ok: true, body: cache.body, cached: true };
      const fresh = await fetchSnapshot(nowMs);
      if (fresh.ok) return fresh;
      if (cache) return { ok: true, body: cache.body, cached: true, stale_reason: fresh.error };
      return { ok: false, error: fresh.error };
    },
    status() {
      return { baseUrl, timeoutMs, ttlMs, hasCache: cache !== null, lastError };
    },
  };
}
