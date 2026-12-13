/**
 * LinkUp organizer desk - real API client for /org/v1 (CONTRACT v0).
 *
 * Replaces the fictional `mock-service.js` prototype adapter. No framework, no bundler, no
 * CDN: the browser loads this module directly and `node --test` exercises it with an
 * injected `fetch`.
 *
 * Session handling: the bearer token lives in memory only. It is never written to
 * localStorage; the login screen may opt in to sessionStorage for a single tab (app.js),
 * and a 401 clears it and returns the desk to the login screen.
 */

import {
  API_PREFIX,
  applyPoiStatus,
  applyStatusTransition,
  buildQuery,
  mapAnnouncement,
  mapError,
  mapHeat,
  mapReports,
  mapVenues,
  toMillis,
} from "./domain.js";

export class ApiError extends Error {
  constructor({
    status = 0,
    code = "network",
    message,
    retryable = false,
    authExpired = false,
    frameFault = false,
    allow = null,
    details = null,
  } = {}) {
    super(message ?? `Request failed (${code})`);
    this.name = "ApiError";
    this.status = status;
    this.code = code;
    this.retryable = retryable;
    this.authExpired = authExpired;
    // Carried through from mapError so callers can tell a signed-frame fault apart from a
    // generic rejection, and can show which methods a 405 does allow.
    this.frameFault = frameFault;
    this.allow = allow;
    this.details = details;
  }
}

async function readJson(response) {
  if (!response || typeof response.text !== "function") return null;
  const text = await response.text();
  if (!text) return null;
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
}

/**
 * @param {object} options
 * @param {string} [options.baseUrl] origin of the desk API ("" = same origin)
 * @param {string} [options.prefix] API prefix, default /org/v1
 * @param {Function} [options.fetchImpl] fetch implementation (tests inject a fake)
 * @param {Function} [options.onUnauthorized] called when the server answers 401
 * @param {Function} [options.now] clock, tests inject a deterministic one
 */
export function createOrgApi({
  baseUrl = "",
  prefix = API_PREFIX,
  fetchImpl = globalThis.fetch?.bind(globalThis),
  onUnauthorized = () => {},
  now = Date.now,
} = {}) {
  if (typeof fetchImpl !== "function") throw new Error("createOrgApi needs a fetch implementation");
  let session = null;

  const url = (path, query) => `${String(baseUrl).replace(/\/+$/, "")}${prefix}${path}${query ? buildQuery(query) : ""}`;

  async function request(path, { method = "GET", body = null, query = null, auth = true } = {}) {
    const headers = { Accept: "application/json" };
    if (body !== null && body !== undefined) headers["Content-Type"] = "application/json";
    if (auth) {
      if (!session?.token) {
        throw new ApiError(mapError(401, { error: "unauthorized" }));
      }
      headers.Authorization = `Bearer ${session.token}`;
    }
    let response;
    try {
      response = await fetchImpl(url(path, query), {
        method,
        headers,
        body: body === null || body === undefined ? undefined : JSON.stringify(body),
        cache: "no-store",
        credentials: "omit",
        mode: "cors",
      });
    } catch (error) {
      throw new ApiError({ ...mapError(0), details: String(error?.message ?? error) });
    }
    const payload = await readJson(response);
    if (response.ok === false) {
      // 405 carries `Allow`, so a frozen-route mismatch is reported with the methods the
      // server does accept (part of the v1 error frame).
      const allow = typeof response.headers?.get === "function" ? response.headers.get("Allow") ?? response.headers.get("allow") : null;
      const mapped = mapError(response.status, payload, { allow });
      if (mapped.authExpired) {
        session = null;
        onUnauthorized(mapped);
      }
      throw new ApiError({ ...mapped, details: payload });
    }
    return payload;
  }

  return {
    get apiBase() {
      return `${String(baseUrl).replace(/\/+$/, "")}${prefix}`;
    },

    session() {
      return session ? { ...session } : null;
    },

    hasSession() {
      const expiresTs = toMillis(session?.expiresTs);
      return Boolean(session?.token) && (expiresTs === null || expiresTs > now());
    },

    /** POST /org/v1/session {user, pass} -> {token, role, expires_ts}. */
    async login({ user, password }) {
      const payload = await request("/session", { method: "POST", auth: false, body: { user, pass: password } });
      if (!payload || typeof payload.token !== "string" || !payload.token) {
        throw new ApiError({ status: 500, code: "bad_session_response", message: "The server did not return a session token." });
      }
      const role = ["organizer", "lead"].includes(payload.role) ? payload.role : "organizer";
      session = { token: payload.token, role, expiresTs: payload.expires_ts ?? null, user };
      return this.session();
    },

    /** Restore a token kept by the login screen in sessionStorage. */
    restore({ token, role, expiresTs = null, user = null } = {}) {
      if (typeof token !== "string" || !token) return null;
      if (expiresTs !== null && toMillis(expiresTs) !== null && toMillis(expiresTs) <= now()) {
        session = null;
        return null;
      }
      session = { token, role: ["organizer", "lead"].includes(role) ? role : "organizer", expiresTs, user };
      return this.session();
    },

    /** DELETE /org/v1/session - revokes server side, then drops memory state either way. */
    async logout() {
      const hadSession = Boolean(session?.token);
      try {
        if (hadSession) await request("/session", { method: "DELETE" });
      } catch (error) {
        // A revocation failure must never trap the operator in a signed-in UI.
        if (error?.authExpired) session = null;
      } finally {
        session = null;
      }
      return { revoked: hadSession };
    },

    /** GET /org/v1/reports?since&status&category&zone
     *
     * §6.3 the server also returns its own aggregate `counts` next to the rows. The desk shows the
     * server's Escalated number instead of re-tallying the (client-filtered) rows, so the two can
     * never disagree. The counts ride on the array as a non-enumerable property: every existing
     * caller still gets exactly the array it expects, and `Object.keys`/deepEqual are unaffected.
     */
    async reports({ since = null, status = "all", category = "all", zone = "all" } = {}) {
      const payload = await request("/reports", { query: { since, status, category, zone } });
      const reports = mapReports(Array.isArray(payload) ? payload : payload?.reports, now());
      const counts = !Array.isArray(payload) && payload && typeof payload.counts === "object" && payload.counts !== null
        ? payload.counts
        : null;
      if (counts) Object.defineProperty(reports, "serverCounts", { value: counts, enumerable: false });
      return reports;
    },

    /** PATCH /org/v1/reports/{id} {status}. Keeps the optimistic list consistent. */
    async setReportStatus(reports, reportId, status) {
      const next = applyStatusTransition(reports, reportId, status, now());
      await request(`/reports/${encodeURIComponent(reportId)}`, { method: "PATCH", body: { status } });
      return next;
    },

    /** GET /org/v1/heat -> {snapshot_at, ttl_sec, zones[], frame_hex} */
    async heat() {
      return mapHeat(await request("/heat"));
    },

    /** GET /org/v1/venues -> bundled MAP-v1 POIs with live status. */
    async venues() {
      return mapVenues(await request("/venues"));
    },

    /** PATCH /org/v1/pois/{id} {status}. Throws on an unsupported transition before sending. */
    async setPoiStatus(pois, poiId, status) {
      const next = applyPoiStatus(pois, poiId, status);
      await request(`/pois/${encodeURIComponent(poiId)}`, { method: "PATCH", body: { status } });
      return next;
    },

    /** GET /org/v1/announcements?since - published history, with the signed frame of each one. */
    async announcements({ since = null } = {}) {
      const payload = await request("/announcements", { query: { since } });
      const rows = Array.isArray(payload) ? payload : payload?.announcements;
      if (!Array.isArray(rows)) return [];
      return rows.map((dto) => mapAnnouncement(dto, now())).filter(Boolean);
    },

    /** POST /org/v1/announcements -> {id, signed_frame_b64|frame_hex, sig}. */
    async sendAnnouncement(payload) {
      const response = await request("/announcements", { method: "POST", body: payload });
      if (!response || (response.id === undefined && response.msg_id === undefined && !response.signed_frame_b64 && !response.frame_hex)) {
        throw new ApiError({ status: 500, code: "bad_announcement_response", message: "The server did not confirm the announcement." });
      }
      return response;
    },
  };
}

/**
 * One poll cycle over every desk endpoint the operator can see.
 *
 * Heat is the one endpoint that may legitimately not exist: deploy/org ships the org stack WITHOUT a
 * heat service behind ORG_HEAT_URL (enabling HEAT_GRID is an operator decision), so a 503 there is a
 * deployment fact, not "the desk is offline". A heat failure is therefore reported separately as
 * `heatError` and does not put the desk's connection badge into a failing state — that badge is about
 * the reports and the venue list actually syncing. The heat panel still says exactly what went wrong,
 * in its own words, and never shows an estimated level (see heatFreshness/heatBadge).
 */
export async function fetchDeskSnapshot(api) {
  const [reports, heat, venues, announcements] = await Promise.allSettled([
    api.reports(),
    api.heat(),
    api.venues(),
    api.announcements(),
  ]);
  const feeds = { reports, heat, venues, announcements };
  const feedErrors = {};
  for (const [name, result] of Object.entries(feeds)) {
    if (result.status === "rejected") feedErrors[name] = result.reason;
  }
  const errors = Object.values(feedErrors);
  // The heat failure is kept as its own field as well as in the generic lists: the desk panel has to
  // be able to say which failure it is (503 heatmap_unavailable = deployed and unwell,
  // 503 heat_not_deployed = no heat service on this origin at all), and neither wording may invent a
  // level. Both readings come from the same rejected feed, so nothing is counted twice.
  const heatError = feedErrors.heat ?? null;
  const authExpired = errors.some((error) => error?.authExpired);
  if (authExpired) throw errors.find((error) => error?.authExpired);
  /**
   * `reports` is the one feed the desk cannot work without; heat, venues and announcements are
   * panels that degrade on their own. ORG-DESK-OFFLINE: while the heat uplink is down the proxy
   * answers 503 heatmap_unavailable, and counting that as a failed refresh meant no poll ever
   * succeeded - the desk sat on "Offline - no successful sync yet" with 19 reports on screen.
   */
  return {
    reports: reports.status === "fulfilled" ? reports.value : null,
    reportCounts: reports.status === "fulfilled" ? (reports.value?.serverCounts ?? null) : null,
    heat: heat.status === "fulfilled" ? heat.value : null,
    heatError,
    venues: venues.status === "fulfilled" ? venues.value : null,
    announcements: announcements.status === "fulfilled" ? announcements.value : null,
    errors,
    feedErrors,
    failedFeeds: Object.keys(feedErrors),
    ok: reports.status === "fulfilled",
    degraded: errors.length > 0,
  };
}

/**
 * The error that makes a refresh a failure, or null when the desk's required feed answered.
 * Callers throw on this and record a successful sync otherwise, so a single degraded panel can
 * never flip the desk to "Offline".
 */
export function snapshotError(snapshot) {
  if (!snapshot || snapshot.ok) return null;
  const first = snapshot.errors?.[0];
  return first instanceof Error
    ? first
    : new ApiError({ status: 0, code: "partial", message: "Part of the desk did not answer." });
}
