/**
 * LinkUp organizer desk - pure domain logic.
 *
 * Everything in this module is browser-free and DOM-free so it can be verified with
 * `node --test organizer-web/*.test.js`. It implements CONTRACT v0 for the desk API
 * (docs/ops/ORGANIZER-PLATFORM.md, task f27a7b4e): DTO mapping, status transitions,
 * announcement payload/audience building, heat staleness, POI mapping, polling backoff,
 * connection state and error mapping.
 *
 * Privacy invariants the desk must never weaken: no precise coordinates (only the
 * reporter's opt-in `coarse_latlon`), no reporter identity in reports, announcements are
 * signed server-side and the desk only ever displays what the server returned.
 */

/** Desk API prefix (CONTRACT v0). */
export const API_PREFIX = "/org/v1";

/** Desk polls the live endpoints every 5 s (CONTRACT v0 / task f27a7b4e). */
export const POLL_INTERVAL_MS = 5000;

/** Exponential backoff used after a failed poll. */
export const BACKOFF = Object.freeze({ baseMs: 5000, factor: 2, maxMs: 60000, jitterRatio: 0.25 });

/** A snapshot older than this many poll intervals is flagged stale even without an error. */
export const STALE_AFTER_INTERVALS = 2.5;

/**
 * LOW-6 §3 categories. The wire value is the integer `category` code 0..9 and the codes are
 * never reordered; the server drops 10..255, and the desk never invents a bucket of its own.
 * Thresholds and TTLs are mirrored from core/reports/report.mjs so the desk can say how far a
 * report is from confirmation without guessing.
 */
export const CATEGORIES = Object.freeze([
  { code: 0, id: "overcrowding", label: "Overcrowding or dangerous crowd", threshold: 10, ttlSec: 1800 },
  { code: 1, id: "medical", label: "Medical emergency nearby", threshold: 3, ttlSec: 1800 },
  { code: 2, id: "fight", label: "Fight or aggressive behavior", threshold: 3, ttlSec: 1200 },
  { code: 3, id: "lost_person", label: "Lost child or lost person", threshold: 3, ttlSec: 3600 },
  { code: 4, id: "fire_smoke", label: "Fire or smoke", threshold: 3, ttlSec: 1800 },
  { code: 5, id: "blocked_exit", label: "Blocked exit or path", threshold: 10, ttlSec: 3600 },
  { code: 6, id: "toilets_unusable", label: "Toilets unusable or out of service", threshold: 25, ttlSec: 10800 },
  { code: 7, id: "no_water", label: "Out of water", threshold: 25, ttlSec: 10800 },
  { code: 8, id: "spill_flooding", label: "Spill, flooding or slippery ground", threshold: 25, ttlSec: 7200 },
  { code: 9, id: "long_queue", label: "Long queue (bar, food or entrance)", threshold: 25, ttlSec: 1800 },
]);

export const CATEGORY_CODES = Object.freeze(CATEGORIES.map((category) => category.code));

/**
 * One code -> one entry. A code outside 0..9 is reported as `Unknown (<n>)` instead of being
 * coerced into a real category, and a missing/non-numeric category says so.
 */
export function categoryOf(code) {
  const numeric = code === null || code === undefined || code === "" ? NaN : Number(code);
  if (!Number.isInteger(numeric)) {
    return Object.freeze({ code: null, id: null, label: "Category not reported", threshold: null, ttlSec: null, known: false });
  }
  const known = CATEGORIES.find((category) => category.code === numeric);
  if (!known) {
    return Object.freeze({ code: numeric, id: null, label: `Unknown (${numeric})`, threshold: null, ttlSec: null, known: false });
  }
  return Object.freeze({ ...known, known: true });
}

/**
 * LOW-6 wire states, and the reason this file refuses to invent a third action.
 *
 * The organizer service owns report status: `PATCH /org/v1/reports/{id}` accepts exactly
 * `{status: "resolved"}` or `{status: "dismissed"}` (server/org/server.mjs, "Frozen spellings
 * (msg 7313 + ORGANIZER-PLATFORM section 6)") and answers anything else with 400
 * `invalid_status`. A desk that emits a status the server does not accept is therefore a wire
 * bug, not a UX nicety: the request fails, the optimistic state is a lie, and the affordance it
 * was gating never unlocks.
 *
 * That is exactly what happened here. The desk used to invent a local `ack` state, offer
 * Acknowledge on open reports and hide Resolve behind it. `{status:"ack"}` came back 400, the
 * ack never happened, and an organizer could not resolve a report from the desk at all (the
 * platform rehearsal caught it: UI-4/UI-5 FAIL). So:
 *
 *   - there is no `ack` status and no Acknowledge action anymore; `escalated` is its own state
 *     instead of being flattened into `new`, so an escalated report keeps its tone and its
 *     Resolve button;
 *   - Resolve and Dismiss are offered from every non-terminal state (`new`, `escalated`);
 *   - terminal states (`expired`, `resolved`, `dismissed`) offer nothing, because the server has
 *     no un-resolve: reopening would itself be an unsupported status. `expired` is its own
 *     terminal label and tone, not a synonym for a desk dismissal;
 *   - every status the desk can emit is in SERVER_ACCEPTED_STATUSES, and domain.test.mjs
 *     asserts that inclusion so a future action cannot reintroduce `invalid_status`.
 *
 * Nothing local outlives a poll: the desk renders the wire status on every refresh, so a report
 * the server calls resolved is resolved here too and stays that way.
 */
export const WIRE_STATUSES = Object.freeze(["active", "escalated", "resolved", "expired"]);

const WIRE_TO_DESK = Object.freeze({ active: "new", escalated: "escalated", resolved: "resolved", expired: "expired" });

/** The only statuses the organizer service accepts on PATCH /org/v1/reports/{id}. */
export const SERVER_ACCEPTED_STATUSES = Object.freeze(["resolved", "dismissed"]);

export const STATUSES = Object.freeze(["new", "escalated", "expired", "resolved", "dismissed"]);

/** States with no further wire action: the server has no un-resolve, so the desk offers none. */
export const TERMINAL_STATUSES = Object.freeze(["expired", "resolved", "dismissed"]);

export const STATUS_LABELS = Object.freeze({
  new: "New",
  escalated: "Escalated",
  expired: "Expired",
  resolved: "Resolved",
  dismissed: "Dismissed",
});

/**
 * Allowed desk transitions. For every non-terminal state this is deliberately identical to
 * SERVER_ACCEPTED_STATUSES, so `reportActions()` can only ever render buttons whose request the
 * server accepts. The table still decides what the desk shows and still catches impossible
 * requests before they leave the browser.
 */
export const TRANSITIONS = Object.freeze({
  new: Object.freeze(["resolved", "dismissed"]),
  escalated: Object.freeze(["resolved", "dismissed"]),
  expired: Object.freeze([]),
  resolved: Object.freeze([]),
  dismissed: Object.freeze([]),
});

export const STATUS_ACTION_LABELS = Object.freeze({
  resolved: "Resolve",
  dismissed: "Dismiss",
});

export const PRIORITIES = Object.freeze([
  { value: 0, label: "Routine" },
  { value: 1, label: "Important" },
  { value: 2, label: "Emergency" },
]);

export const POI_STATUSES = Object.freeze(["open", "busy", "closed", "moved"]);

export const POI_STATUS_LABELS = Object.freeze({
  open: "Open",
  busy: "Busy",
  closed: "Closed",
  moved: "Moved",
});

/** Heat CrowdScale, docs/spec/HEAT.md §2 (`level` 0..4). 0x0F means unknown. */
export const CROWD_LEVELS = Object.freeze(["Quiet", "Easy", "Busy", "Crowded", "Packed"]);
export const HEAT_LEVEL_UNKNOWN = 0x0f;

/** CONTRACT v0 field limits, in UTF-8 bytes. */
export const LIMITS = Object.freeze({ titleBytes: 80, bodyBytes: 500, noteBytes: 280 });

/** zone_id range per CONTRACT v0 and fixtures/map/heat_zones.json (zone_count 32). */
export const MAX_ZONE_ID = 31;

/** Announcement frame constants, docs/SPEC.md §5.1/§5.3. */
export const FRAME = Object.freeze({
  headerBytes: 38,
  signatureBytes: 64,
  version: 0x01,
  typeBcast: 0x03,
  broadcastDst: "ffffffffffffffff",
  minPayload: 3,
  maxPayload: 394,
  minTtlSec: 1,
  maxTtlSec: 21600,
  kindLabels: Object.freeze({ 0x01: "alert text", 0x02: "stage update", 0x06: "heatmap" }),
});

// MARK: - small helpers

/** UTF-8 byte length of a string, without relying on TextEncoder. */
export function utf8Length(text) {
  let bytes = 0;
  for (const ch of String(text ?? "")) {
    const cp = ch.codePointAt(0);
    bytes += cp <= 0x7f ? 1 : cp <= 0x7ff ? 2 : cp <= 0xffff ? 3 : 4;
  }
  return bytes;
}

/** Accepts epoch seconds, epoch milliseconds or an ISO string; returns epoch ms or null. */
export function toMillis(value) {
  if (value === null || value === undefined || value === "") return null;
  if (typeof value === "number") {
    if (!Number.isFinite(value) || value <= 0) return null;
    return value < 1e12 ? Math.round(value * 1000) : Math.round(value);
  }
  const asNumber = Number(value);
  if (Number.isFinite(asNumber)) return toMillis(asNumber);
  const parsed = Date.parse(String(value));
  return Number.isFinite(parsed) ? parsed : null;
}

/** Epoch seconds, the unit CONTRACT v0 uses for `created_ts` and `expires_ts`. */
export function toEpochSeconds(value) {
  const ms = toMillis(value);
  return ms === null ? null : Math.floor(ms / 1000);
}

export function formatAge(ageSec) {
  if (ageSec === null || ageSec === undefined || !Number.isFinite(ageSec)) return "age unknown";
  const s = Math.max(0, Math.round(ageSec));
  if (s < 5) return "just now";
  if (s < 60) return `${s} s ago`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min ago`;
  const h = Math.floor(m / 60);
  if (h < 24) return m % 60 && h < 6 ? `${h} hr ${m % 60} min ago` : `${h} hr ago`;
  return `${Math.floor(h / 24)} d ago`;
}

/** "35 s" / "1 min" - a duration, not a point in the past (used in freshness sentences). */
export function ageSpan(ageSec) {
  if (ageSec === null || ageSec === undefined || !Number.isFinite(ageSec)) return "an unknown time";
  const s = Math.max(0, Math.round(ageSec));
  if (s < 1) return "0 s";
  if (s < 60) return `${s} s`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min`;
  const h = Math.floor(m / 60);
  return h < 24 ? `${h} hr` : `${Math.floor(h / 24)} d`;
}

/** UTC clock label; the desk never guesses the venue timezone. */
export function formatClock(value) {
  const ms = toMillis(value);
  if (ms === null) return "no timestamp";
  const d = new Date(ms);
  const pad = (n) => String(n).padStart(2, "0");
  return `${pad(d.getUTCHours())}:${pad(d.getUTCMinutes())}:${pad(d.getUTCSeconds())} UTC`;
}

/** `Zone 4 - Main Stage` when the bundled zone catalogue knows the id. */
export function zoneLabel(zoneId, zoneNames = null) {
  if (!Number.isInteger(zoneId)) return "No zone";
  const name = zoneNames instanceof Map ? zoneNames.get(zoneId) : zoneNames?.[zoneId];
  return name ? `Zone ${zoneId} - ${name}` : `Zone ${zoneId}`;
}

/** `[43.9659, 28.6423]` or `{lat, lon}` or `"43.9659,28.6423"` -> {lat, lon} or null. */
export function parseCoarseLatLon(value) {
  if (value === null || value === undefined) return null;
  let lat;
  let lon;
  if (Array.isArray(value) && value.length >= 2) [lat, lon] = value;
  else if (typeof value === "object") [lat, lon] = [value.lat, value.lon];
  else if (typeof value === "string" && value.includes(",")) [lat, lon] = value.split(",", 2).map(Number);
  else return null;
  // `null`, `""` and `undefined` mean "no location"; Number() would silently turn them into 0.
  if (lat === null || lat === undefined || lat === "" || lon === null || lon === undefined || lon === "") return null;
  lat = Number(lat);
  lon = Number(lon);
  if (!Number.isFinite(lat) || !Number.isFinite(lon)) return null;
  if (Math.abs(lat) > 90 || Math.abs(lon) > 180) return null;
  const round4 = (n) => Math.round(n * 1e4) / 1e4;
  return { lat: round4(lat), lon: round4(lon) };
}

export function coarsLatLonLabel(coarse) {
  const parsed = parseCoarseLatLon(coarse);
  if (!parsed) return "No location shared";
  return `${parsed.lat.toFixed(4)}, ${parsed.lon.toFixed(4)} (coarse, about 11 m)`;
}

// MARK: - report DTO mapping

const countOf = (value) => {
  const numeric = Number(value);
  return Number.isInteger(numeric) && numeric >= 0 ? numeric : null;
};

/** A phone fix is 6 decimals (LOW-6 §2); a coarse location is 4. Keep the distinction visible. */
function readLocation(dto) {
  const coarse = parseCoarseLatLon(dto?.coarse_latlon);
  if (coarse) return { location: coarse, locationKind: "coarse", locationLabel: coarsLatLonLabel(dto.coarse_latlon) };
  if (dto?.lat !== undefined && dto?.lat !== null && dto?.lon !== undefined && dto?.lon !== null) {
    const fix = parseCoarseLatLon([dto.lat, dto.lon]);
    if (fix) {
      return {
        location: fix,
        locationKind: "fix",
        locationLabel: `${Number(dto.lat).toFixed(6)}, ${Number(dto.lon).toFixed(6)} (reported fix, 6 decimals)`,
      };
    }
  }
  return { location: null, locationKind: "none", locationLabel: "No location in this report" };
}

/**
 * GET /org/v1/reports item -> view model.
 *
 * Categories are LOW-6 §3 integer codes: a code outside 0..9 becomes `Unknown (<n>)` and is
 * never folded into a real category. There is no severity on the wire (LOW-6 §5), so none is
 * modelled here; ordering uses the yes/no vote counts and age instead.
 */
export function mapReport(dto, now = Date.now()) {
  const createdTs = toMillis(dto?.created_ts ?? dto?.created_at);
  const category = categoryOf(dto?.category);
  // v1.1 GET /org/v1/reports carries BOTH: `state` is the LOW-6 lifecycle off the network and
  // `status` is the organizer workflow. Render the lifecycle; fall back to `status` for an older
  // server that has not been upgraded yet. Reading `status` alone is what showed escalated as New.
  const wireStatus = typeof dto?.state === "string"
    ? dto.state
    : typeof dto?.status === "string" ? dto.status : null;
  const status = STATUSES.includes(wireStatus) ? wireStatus : (WIRE_TO_DESK[wireStatus] ?? "new");
  const rawZone = Number(dto?.zone_id);
  const zoneId = Number.isInteger(rawZone) && rawZone >= 0 && rawZone <= MAX_ZONE_ID ? rawZone : null;
  const note = typeof dto?.note === "string" ? dto.note.trim() : "";
  const votesYes = countOf(dto?.yes ?? dto?.votes_yes);
  const votesNo = countOf(dto?.no ?? dto?.votes_no);
  const threshold = Number.isInteger(Number(dto?.threshold)) && Number(dto?.threshold) > 0
    ? Number(dto.threshold)
    : category.threshold;
  const votesToThreshold = countOf(dto?.votes_to_threshold)
    ?? (threshold !== null && votesYes !== null ? Math.max(0, threshold - votesYes) : null);
  const ageSec = Number.isInteger(Number(dto?.age_sec)) && Number(dto?.age_sec) >= 0
    ? Number(dto.age_sec)
    : createdTs === null ? null : Math.max(0, Math.round((now - createdTs) / 1000));
  const location = readLocation(dto);
  return Object.freeze({
    id: String(dto?.id ?? dto?.report_id ?? ""),
    createdTs,
    createdLabel: formatClock(createdTs),
    ageSec,
    ageLabel: formatAge(ageSec),
    categoryCode: category.code,
    categoryId: category.id,
    categoryLabel: category.label,
    categoryKnown: category.known,
    votesYes,
    votesNo,
    threshold,
    votesToThreshold,
    confirmed: threshold !== null && votesYes !== null ? votesYes >= threshold : null,
    zoneId,
    location: location.location,
    locationKind: location.locationKind,
    locationLabel: location.locationLabel,
    note,
    noteTruncated: utf8Length(note) > LIMITS.noteBytes,
    photoUrl: typeof dto?.photo_url === "string" && dto.photo_url ? dto.photo_url : null,
    status,
    statusLabel: STATUS_LABELS[status],
    wireStatus,
    wireStatusDiffers: wireStatus !== null && !STATUSES.includes(wireStatus) && WIRE_TO_DESK[wireStatus] !== wireStatus,
    source: typeof dto?.source === "string" && dto.source ? dto.source : "unknown",
  });
}

/** Highest vote count first, then newest. Non-array payloads map to an empty list. */
export function mapReports(dtos, now = Date.now()) {
  if (!Array.isArray(dtos)) return [];
  return dtos
    .filter((dto) => dto && (dto.id ?? dto.report_id) !== undefined && (dto.id ?? dto.report_id) !== null)
    .map((dto) => mapReport(dto, now))
    .sort(byVotesThenAge);
}

/** Desk ordering: most confirmed crowd signal first, newest first on a tie. */
export function byVotesThenAge(a, b) {
  const votes = (b.votesYes ?? -1) - (a.votesYes ?? -1);
  if (votes !== 0) return votes;
  return (b.createdTs ?? 0) - (a.createdTs ?? 0);
}

/** Free text, status, category code and zone. `all` (or "") disables a filter. */
export function visibleReports(reports, { query = "", status = "all", category = "all", zone = "all", zoneNames = null } = {}) {
  const q = String(query ?? "").trim().toLocaleLowerCase();
  const zoneFilter = zone === "all" || zone === "" || zone === null || zone === undefined ? null : Number(zone);
  const categoryFilter = category === "all" || category === "" || category === null || category === undefined ? null : Number(category);
  return reports
    .filter((report) => {
      if (status !== "all" && report.status !== status) return false;
      if (categoryFilter !== null && report.categoryCode !== categoryFilter) return false;
      if (zoneFilter !== null && report.zoneId !== zoneFilter) return false;
      if (!q) return true;
      const haystack = [
        report.categoryLabel,
        report.categoryCode === null ? "" : String(report.categoryCode),
        report.statusLabel,
        report.wireStatus ?? "",
        report.note,
        report.source,
        zoneLabel(report.zoneId, zoneNames),
      ]
        .join(" ")
        .toLocaleLowerCase();
      return haystack.includes(q);
    })
    .sort(byVotesThenAge);
}

/**
 * What an empty report list means. Kept pure so the wording cannot drift from the polling
 * state: "no matches" is a filter result, "no connection" is a sync failure, and anything
 * else is simply a desk that has not received a report yet.
 */
export function emptyListMessage({ loaded = 0, filtered = false, connection = { state: "connecting" } } = {}) {
  if (filtered && loaded > 0) {
    return `No reports match these filters. ${loaded} report${loaded === 1 ? " is" : "s are"} loaded; clear the filters to see them.`;
  }
  if (connection?.state === "offline") {
    return "No reports stored in this tab and the organizer service did not answer. The desk keeps retrying with backoff and fills this list as soon as it does.";
  }
  return "No reports yet. Reports from phones appear here on the next 5 s poll.";
}

/** Counts for the summary strip; derived from fetched reports only, nothing invented. */
export function reportCounts(reports) {
  const counts = { total: reports.length, new: 0, escalated: 0, expired: 0, resolved: 0, dismissed: 0, confirmed: 0, unknownCategory: 0 };
  for (const report of reports) {
    counts[report.status] += 1;
    if (report.confirmed === true && !TERMINAL_STATUSES.includes(report.status)) counts.confirmed += 1;
    if (!report.categoryKnown) counts.unknownCategory += 1;
  }
  return counts;
}

export function canTransition(from, to) {
  return Boolean(TRANSITIONS[from]?.includes(to));
}

/** Buttons for the report detail panel, in protocol order. */
export function reportActions(report) {
  if (!report) return [];
  return (TRANSITIONS[report.status] ?? []).map((to) => ({ status: to, label: STATUS_ACTION_LABELS[to] }));
}

/** Immutable status update; throws on unknown report or unsupported transition. */
export function applyStatusTransition(reports, reportId, to, now = Date.now()) {
  if (!STATUSES.includes(to)) throw new Error(`Unsupported report status: ${to}`);
  const current = reports.find((report) => report.id === reportId);
  if (!current) throw new Error(`Report not found: ${reportId}`);
  if (!canTransition(current.status, to)) {
    throw new Error(`Cannot move report ${reportId} from ${current.status} to ${to}`);
  }
  return reports.map((report) => (report.id === reportId
    ? Object.freeze({ ...report, status: to, statusLabel: STATUS_LABELS[to], updatedTs: now })
    : report));
}

// MARK: - announcements

/** Audience builder: everyone, or a sorted unique zone list. */
export function buildAudience({ kind = "all", zoneIds = [] } = {}) {
  if (kind === "all") return { ok: true, audience: { kind: "all" } };
  if (kind !== "zones") return { ok: false, error: "Choose an audience of everyone or selected zones." };
  const ids = [...new Set((zoneIds ?? []).map(Number))]
    .filter((id) => Number.isInteger(id) && id >= 0 && id <= MAX_ZONE_ID)
    .sort((a, b) => a - b);
  if (!ids.length) return { ok: false, error: "Select at least one zone before previewing a zone announcement." };
  return { ok: true, audience: { kind: "zones", zone_ids: ids } };
}

/**
 * Validate and build the POST /org/v1/announcements payload.
 * `expiresInMin` is a desk convenience that becomes `expires_ts` (epoch seconds).
 */
export function validateAnnouncement(
  { title = "", body = "", priority = 0, audienceKind = "all", zoneIds = [], expiresInMin = 60 } = {},
  { now = Date.now() } = {},
) {
  const errors = [];
  const cleanTitle = String(title ?? "").trim();
  const cleanBody = String(body ?? "").trim();
  if (!cleanTitle) errors.push("Add a title.");
  else if (utf8Length(cleanTitle) > LIMITS.titleBytes) errors.push(`Title must be ${LIMITS.titleBytes} UTF-8 bytes or fewer.`);
  if (!cleanBody) errors.push("Add a message body.");
  else if (utf8Length(cleanBody) > LIMITS.bodyBytes) errors.push(`Body must be ${LIMITS.bodyBytes} UTF-8 bytes or fewer.`);
  const priorityValue = Number(priority);
  if (!Number.isInteger(priorityValue) || !PRIORITIES.some((p) => p.value === priorityValue)) {
    errors.push("Choose a priority of routine, important or emergency.");
  }
  const audienceResult = buildAudience({ kind: audienceKind, zoneIds });
  if (!audienceResult.ok) errors.push(audienceResult.error);
  const minutes = Number(expiresInMin);
  if (!Number.isFinite(minutes) || minutes <= 0) errors.push("Expiry must be a positive number of minutes.");
  if (errors.length) return { ok: false, errors, payload: null };
  const expiresTs = toEpochSeconds(now) + Math.round(minutes * 60);
  return {
    ok: true,
    errors: [],
    payload: Object.freeze({
      title: cleanTitle,
      body: cleanBody,
      priority: priorityValue,
      audience: audienceResult.audience,
      expires_ts: expiresTs,
    }),
  };
}

export function priorityLabel(priority) {
  return PRIORITIES.find((p) => p.value === Number(priority))?.label ?? `Priority ${priority}`;
}

export function audienceLabel(audience, zoneNames = null) {
  if (!audience || audience.kind === "all") return "Everyone at the venue";
  const ids = audience.zone_ids ?? [];
  if (!ids.length) return "No zones selected";
  return `Zones: ${ids.map((id) => zoneLabel(id, zoneNames)).join(", ")}`;
}

/** Rows for the composer preview panel (label/value pairs). */
export function announcementPreviewRows(payload, { zoneNames = null, now = Date.now() } = {}) {
  if (!payload) return [];
  const expiresMs = toMillis(payload.expires_ts);
  const minutesLeft = expiresMs === null ? null : Math.round((expiresMs - now) / 60000);
  return [
    { key: "title", label: "Title", value: payload.title },
    { key: "body", label: "Body", value: payload.body },
    { key: "priority", label: "Priority", value: priorityLabel(payload.priority) },
    { key: "audience", label: "Audience", value: audienceLabel(payload.audience, zoneNames) },
    { key: "expires", label: "Expires", value: expiresMs === null ? "Unknown" : `${formatClock(expiresMs)} (${minutesLeft} min)` },
    { key: "size", label: "Payload size", value: `${utf8Length(payload.body)} / ${LIMITS.bodyBytes} body bytes` },
  ];
}

/**
 * What to say about the signature. `inspectSignedFrame` can only ever say "the structure matches the
 * spec, and the browser did not re-verify the signature"; when the server reports `verify.ok` we add
 * what the SERVER checked, and we drop the browser clause so the sentence does not contradict itself.
 */
function signatureDetailOf(frame, serverVerified) {
  if (!serverVerified) return frame.detail;
  const structural = String(frame.detail ?? "").replace(/;?\s*signature not re-verified in the browser\.?$/, "");
  return `${structural}. The server verified the frame against org_keys.json (Ed25519, over the same signed bytes a phone checks).`;
}

const BASE64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

/** Minimal base64 decoder (no Buffer/atob dependency so browser and node agree). */
export function decodeBase64(input) {
  const clean = String(input ?? "").replace(/=+$/, "").replace(/[^A-Za-z0-9+/]/g, "");
  const bytes = [];
  let buffer = 0;
  let bits = 0;
  for (const ch of clean) {
    const value = BASE64_ALPHABET.indexOf(ch);
    if (value < 0) continue;
    buffer = (buffer << 6) | value;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      bytes.push((buffer >> bits) & 0xff);
    }
  }
  return Uint8Array.from(bytes);
}

const hexOf = (bytes) => Array.from(bytes, (b) => b.toString(16).padStart(2, "0")).join("");

/**
 * Frames arrive as `frame_hex` (SPEC v1 §5.3/§7: lowercase hex of the signed BCAST) or as
 * `signed_frame_b64`. A pure-hex string of even length is hex, anything else is base64.
 */
export function decodeFrame(frame) {
  const text = String(frame ?? "").trim();
  if (/^[0-9a-fA-F]+$/.test(text) && text.length % 2 === 0) {
    const bytes = [];
    for (let i = 0; i < text.length; i += 2) bytes.push(parseInt(text.slice(i, i + 2), 16));
    return Uint8Array.from(bytes);
  }
  return decodeBase64(text);
}
const allSame = (bytes, value) => bytes.every((b) => b === value);

/**
 * Structural check of the signed BCAST frame the server returns from
 * POST /org/v1/announcements, per docs/SPEC.md §5.1/§5.3 and docs/spec/HEAT.md §5.
 * The Ed25519 signature itself is NOT verified here: the org public key lives server-side
 * (org_keys.json), so the desk reports "structure matches the spec" and never claims more.
 */
export function inspectSignedFrame(signedFrame) {
  if (!signedFrame) {
    return { state: "missing", label: "No frame returned", detail: "The server response carried no signed frame.", problems: ["no_frame"] };
  }
  const bytes = decodeFrame(signedFrame);
  const problems = [];
  if (bytes.length < FRAME.headerBytes + FRAME.signatureBytes) problems.push("too_short");
  if (bytes.length > 512) problems.push("over_512_bytes");
  if (bytes[0] !== FRAME.version) problems.push("bad_version");
  if (bytes[1] !== FRAME.typeBcast) problems.push("not_a_bcast");
  const hopCount = bytes[3] ?? 0;
  const maxHops = bytes[4] ?? 0;
  const payloadLen = ((bytes[36] ?? 0) << 8) | (bytes[37] ?? 0);
  const dstHex = hexOf(bytes.slice(28, 36));
  if (dstHex !== FRAME.broadcastDst) problems.push("dst_not_broadcast");
  if (hopCount > maxHops) problems.push("hop_count_over_max");
  if (payloadLen < FRAME.minPayload || payloadLen > FRAME.maxPayload) problems.push("payload_len_out_of_range");
  const expectedLen = FRAME.headerBytes + 8 * hopCount + payloadLen + FRAME.signatureBytes;
  if (bytes.length !== expectedLen) problems.push("length_mismatch");
  const ttlSec = ((bytes[18] ?? 0) << 8) | (bytes[19] ?? 0);
  if (ttlSec < FRAME.minTtlSec || ttlSec > FRAME.maxTtlSec) problems.push("ttl_out_of_range");
  const srcHex = hexOf(bytes.slice(20, 28));
  if (allSame(bytes.slice(20, 28), 0x00) || allSame(bytes.slice(20, 28), 0xff)) problems.push("src_id_invalid");
  const payloadStart = FRAME.headerBytes + 8 * hopCount;
  const keyId = bytes[payloadStart];
  const kind = bytes[payloadStart + 1];
  if (!(keyId >= 1 && keyId <= 8)) problems.push("key_id_out_of_range");
  if (!(kind in FRAME.kindLabels)) problems.push("unknown_kind");
  const createdAt = bytes.length >= 18
    ? ((bytes[14] << 24) >>> 0) + (bytes[15] << 16) + (bytes[16] << 8) + bytes[17]
    : null;
  const ok = problems.length === 0;
  return {
    state: ok ? "structure_ok" : "malformed",
    label: ok ? "Signed frame matches spec structure" : "Frame structure rejected",
    detail: ok
      ? `${FRAME.kindLabels[kind]} frame, ${bytes.length} B, key ${keyId}, hop ${hopCount}, ${ttlSec} s TTL; signature not re-verified in the browser`
      : `Frame failed checks: ${problems.join(", ")}`,
    problems,
    frameBytes: bytes.length,
    payloadLen,
    keyId,
    kind,
    kindLabel: FRAME.kindLabels[kind] ?? "unknown kind",
    hopCount,
    ttlSec,
    createdTs: createdAt === null ? null : createdAt * 1000,
    srcHex,
    sigHexLength: 128,
  };
}

/**
 * One rule for both the POST response and the history rows: a structurally valid frame is
 * "signed" (the 64-byte signature is part of the frame; the browser does not re-verify it),
 * a malformed frame is "malformed", and anything else says it could not be confirmed.
 */
export function signatureStateOf(frame, sig = null, serverVerified = false) {
  if (frame?.state === "malformed") return "malformed";
  if (serverVerified) return "signed";
  if (frame?.state === "structure_ok" && (!sig || /^[0-9a-fA-F]{128}$/.test(String(sig)))) return "signed";
  return "unverified";
}

export const SIGNATURE_STATE_LABELS = Object.freeze({
  signed: "Signed",
  unverified: "Signature unverified",
  malformed: "Signature invalid",
});

/** POST /org/v1/announcements response -> a row for the "sent" list. */
export function describeSendResult(response, { now = Date.now(), request = null } = {}) {
  const sig = typeof response?.sig === "string" ? response.sig : "";
  // The frozen artifact is `frame_hex`; `signed_frame_b64` is accepted for older builds.
  const frame = inspectSignedFrame(response?.signed_frame_b64 ?? response?.frame_hex ?? null);
  const serverVerified = response?.verify?.ok === true || response?.verify === true;
  const state = signatureStateOf(frame, sig, serverVerified);
  return Object.freeze({
    id: String(response?.id ?? response?.msg_id ?? request?.id ?? ""),
    origin: "local",
    sentTs: now,
    sentLabel: formatClock(now),
    title: request?.payload?.title ?? "",
    body: request?.payload?.body ?? null,
    textSource: "stored",
    priority: request?.payload?.priority ?? null,
    priorityLabel: priorityLabel(request?.payload?.priority ?? 0),
    audienceLabel: request?.audienceLabel ?? audienceLabel(request?.payload?.audience),
    signatureState: state,
    signatureLabel: SIGNATURE_STATE_LABELS[state],
    signatureDetail: signatureDetailOf(frame, serverVerified),
    frameProblems: frame.problems,
    frameBytes: frame.frameBytes ?? 0,
    sigPreview: sig ? `sig ${sig.slice(0, 16)}... (${sig.length} hex chars)` : "signature carried inside the frame",
    expiresTs: toMillis(request?.payload?.expires_ts),
  });
}

/**
 * The desk's own layout of a published text: first line, then the rest. Display only — it says
 * nothing about what the operator typed, it just stops a 200-byte alert from being one unreadable line.
 */
function splitAnnouncementText(text) {
  const lines = String(text ?? "").split("\n");
  return { first: (lines[0] ?? "").trim(), rest: lines.slice(1).join("\n").trim() };
}

/** A stage update's text is SPEC §5.4 JSON; its heading is "Main - Band Name". */
function stageHeadingFromText(kind, text) {
  if (kind !== "stage_update" && kind !== "stage") return "";
  try {
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== "object" || typeof parsed.stage !== "string") return "";
    return `${parsed.stage}${typeof parsed.act === "string" && parsed.act ? ` - ${parsed.act}` : ""}`;
  } catch {
    return "";
  }
}

/**
 * GET /org/v1/announcements row -> a desk row. The frozen shape mirrors the signed artifact
 * (`id`/`msg_id`, `kind`, `key_id`, `created_at`, `ttl_sec`, `frame_hex`, `sig`, `verify`),
 * so the desk shows exactly what the server signed and never invents a status.
 *
 * ORG-DESK-ANNOUNCE-TEXT: `title`/`body` are the composer's columns and are NULL on rows published by
 * an older build. The published words are inside the signed frame, and the server now verifies that
 * frame and returns its text as `text` (with `verify` saying it really checked the signature), so the
 * row reads as what was announced instead of "alert announcement". The desk never decodes the frame
 * itself and never claims a verification it did not get: no `verify.ok` means no such claim.
 */
export function mapAnnouncement(dto, now = Date.now()) {
  if (!dto || typeof dto !== "object") return null;
  const id = dto.id ?? dto.msg_id;
  if (id === undefined || id === null || id === "") return null;
  const frameHex = typeof dto.frame_hex === "string" ? dto.frame_hex : null;
  const frame = inspectSignedFrame(frameHex ?? dto.signed_frame_b64 ?? null);
  const sig = typeof dto.sig === "string" ? dto.sig : null;
  const serverVerified = dto.verify?.ok === true || dto.verify === true;
  const state = signatureStateOf(frame, sig, serverVerified);
  const createdTs = toMillis(dto.created_at ?? dto.created_ts);
  const kind = typeof dto.kind === "string" ? dto.kind : frame.kindLabel ?? "announcement";
  const rawText = typeof dto.text === "string" ? dto.text : "";
  const storedTitle = typeof dto.title === "string" && dto.title.trim() ? dto.title.trim() : "";
  const storedBody = typeof dto.body === "string" && dto.body.trim() ? dto.body.trim() : "";
  const stage = dto.stage && typeof dto.stage === "object" ? dto.stage : null;
  const { first, rest } = splitAnnouncementText(rawText);
  const heading = stage
    ? `${stage.stage ?? "Stage"}${stage.act ? ` - ${stage.act}` : ""}`
    : stageHeadingFromText(kind, rawText);
  const title = storedTitle || heading || first || `${kind} announcement`;
  // "title\nbody" is the composer's own join, so the remainder after the first line IS the body.
  const body = storedBody || rest || null;
  const textSource = typeof dto.text_source === "string" ? dto.text_source : rawText ? "server" : "none";
  // textSource: "frame" = the server verified the frame and returned its text; "stored" = the composer
  // columns; "server" = a server that sent text without saying where it came from; "none" = no text.
  const ttlSec = Number.isFinite(Number(dto.ttl_sec)) ? Number(dto.ttl_sec) : null;
  // The stored expiry window is what the desk chose; created_at + ttl_sec is the frame's own lifetime.
  const storedExpiry = toMillis(dto.expires_ts);
  return Object.freeze({
    id: String(id),
    origin: "server",
    sentTs: createdTs,
    sentLabel: formatClock(createdTs),
    title,
    body,
    textSource,
    kind,
    keyId: Number.isInteger(dto.key_id) ? dto.key_id : frame.keyId ?? null,
    priority: Number.isInteger(Number(dto.priority)) ? Number(dto.priority) : null,
    priorityLabel: Number.isInteger(Number(dto.priority)) ? priorityLabel(dto.priority) : "Priority not reported",
    audienceLabel: dto.audience ? audienceLabel(dto.audience) : "Audience not reported",
    signatureState: state,
    signatureLabel: SIGNATURE_STATE_LABELS[state],
    signatureDetail: signatureDetailOf(frame, serverVerified),
    frameProblems: frame.problems,
    frameBytes: frame.frameBytes ?? 0,
    sigPreview: sig ? `sig ${sig.slice(0, 16)}... (${sig.length} hex chars)` : "signature carried inside the frame",
    expiresTs: storedExpiry ?? (createdTs === null || ttlSec === null ? null : createdTs + ttlSec * 1000),
  });
}

/** Merge the server history with what this tab just sent; the server copy wins on id collisions. */
export function mergeAnnouncements(remote = [], local = [], { limit = 25 } = {}) {
  const byId = new Map();
  for (const row of local ?? []) if (row?.id) byId.set(row.id, row);
  for (const row of remote ?? []) if (row?.id) byId.set(row.id, row);
  return [...byId.values()]
    .sort((a, b) => (b.sentTs ?? 0) - (a.sentTs ?? 0))
    .slice(0, limit);
}

// MARK: - heat

/** GET /org/v1/heat -> snapshot. Levels outside 0..4 (including 0x0F) become null = no data. */
export function mapHeat(dto) {
  if (!dto || typeof dto !== "object") return null;
  const snapshotTs = toMillis(dto.snapshot_at);
  const ttlSec = Number.isFinite(Number(dto.ttl_sec)) ? Number(dto.ttl_sec) : null;
  const zones = Array.isArray(dto.zones)
    ? dto.zones
      .map((zone) => {
        const zoneId = Number(zone?.zone_id);
        const level = Number(zone?.level);
        const reporters = Number(zone?.reporters);
        return {
          zoneId: Number.isInteger(zoneId) && zoneId >= 0 && zoneId <= MAX_ZONE_ID ? zoneId : null,
          level: Number.isInteger(level) && level >= 0 && level < CROWD_LEVELS.length ? level : null,
          reporters: Number.isInteger(reporters) && reporters >= 0 ? reporters : null,
        };
      })
      .filter((zone) => zone.zoneId !== null)
      .sort((a, b) => a.zoneId - b.zoneId)
    : [];
  return Object.freeze({
    snapshotTs,
    ttlSec,
    zones: Object.freeze(zones),
    frameHex: typeof dto.frame_hex === "string" && dto.frame_hex ? dto.frame_hex : null,
    frameBytes: typeof dto.frame_hex === "string" ? Math.floor(dto.frame_hex.length / 2) : 0,
    fetchedTs: Date.now(),
  });
}

/**
 * Honest freshness for the heat panel: the snapshot is stale when it is older than its own
 * `ttl_sec`, and unavailable when there is no snapshot at all. Nothing is extrapolated.
 *
 * `heatError` (optional) is the reason GET /org/v1/heat did not answer. Without it an absent
 * snapshot reads as "not received yet", which is a lie on the shipped org stack: there is no heat
 * service behind ORG_HEAT_URL at all. With it the panel can say which of the two it is — never
 * deployed, or deployed and unwell — and neither wording invents a level.
 */
export function heatFreshness(snapshot, now = Date.now(), heatError = null) {
  if (!snapshot || snapshot.snapshotTs === null) {
    const notDeployed = heatError?.code === "heat_not_deployed";
    return {
      available: false,
      stale: true,
      reason: heatError ? (notDeployed ? "not_deployed" : "unavailable") : "no_snapshot",
      error: heatError ?? null,
      ageSec: null,
      ttlSec: null,
      label: heatError
        ? (notDeployed
          ? "Heat is not deployed on this organizer origin"
          : "Heat is unavailable right now")
        : "No heat snapshot received yet",
    };
  }
  const ageSec = Math.max(0, Math.round((now - snapshot.snapshotTs) / 1000));
  const ttlSec = snapshot.ttlSec;
  const expired = Number.isFinite(ttlSec) ? ageSec > ttlSec : false;
  const future = (now - snapshot.snapshotTs) < -60000;
  const age = ageSpan(ageSec);
  if (future) {
    return { available: true, stale: true, reason: "snapshot_in_future", ageSec, ttlSec, label: `Snapshot timestamp is ${ageSpan(-ageSec)} ahead of the desk clock; treat as stale` };
  }
  if (expired) {
    return { available: true, stale: true, reason: "expired", ageSec, ttlSec, label: `Snapshot is ${age} old, past its ${ttlSec} s TTL` };
  }
  return {
    available: true,
    stale: false,
    reason: "fresh",
    ageSec,
    ttlSec,
    label: ttlSec ? `Snapshot is ${age} old, TTL ${ttlSec} s` : `Snapshot is ${age} old`,
  };
}

/**
 * Badge for the heat panel. A snapshot inside its TTL is only "fresh" while the desk is
 * actually syncing: when the poll is failing, the panel says stale rather than implying the
 * numbers are being updated, and the summary explains which part is uncertain.
 */
export function heatBadge(freshness, connection = { state: "connecting" }) {
  if (!freshness?.available) {
    if (freshness?.reason === "not_deployed") {
      // The honest chip: this is a deployment fact, not an outage, and not "No data".
      return {
        tone: "unknown",
        label: "Not deployed",
        note: " No heat service is running behind the organizer API on this host, so the crowd level per zone is not collected here. Nothing below is estimated; the panel fills in when an operator deploys heat.",
      };
    }
    if (freshness?.reason === "unavailable") {
      return {
        tone: "stale",
        label: "Unavailable",
        note: " The heat service did not answer the last request. No level is shown rather than a stale or estimated one.",
      };
    }
    return { tone: "unknown", label: "No data", note: "" };
  }
  if (freshness.stale) return { tone: "stale", label: "Stale", note: "" };
  if (connection?.state !== "live") {
    return {
      tone: "stale",
      label: "Stale",
      note: " The desk is not syncing right now, so this snapshot may already be out of date.",
    };
  }
  return { tone: "fresh", label: "Fresh", note: "" };
}

/** Heat rows with zone names from the bundled catalogue; unknown levels stay unknown. */
export function heatRows(snapshot, zoneNames = null, now = Date.now(), heatError = null) {
  const freshness = heatFreshness(snapshot, now, heatError);
  const zones = snapshot?.zones ?? [];
  const rows = zones.map((zone) => ({
    zoneId: zone.zoneId,
    name: zoneNames instanceof Map ? zoneNames.get(zone.zoneId) : zoneNames?.[zone.zoneId] ?? null,
    level: zone.level,
    levelLabel: zone.level === null ? "No data" : CROWD_LEVELS[zone.level],
    reporters: zone.reporters,
    rowStale: freshness.stale,
  }));
  return { rows, freshness };
}

// MARK: - venues and POIs

const poiStatusOf = (raw) => (POI_STATUSES.includes(raw) ? raw : "open");

/** Tolerant mapper for GET /org/v1/venues (GeoJSON FeatureCollection or a plain list). */
export function mapVenues(dto) {
  const features = [];
  let items = [];
  if (Array.isArray(dto)) items = dto;
  else if (dto && typeof dto === "object") {
    if (Array.isArray(dto.features)) {
      features.push(...dto.features.filter((f) => f && f.geometry));
      items = dto.features;
    } else if (Array.isArray(dto.pois)) items = dto.pois;
    else if (Array.isArray(dto.venues)) items = dto.venues;
  }
  // CONTRACT v0: GET /org/v1/venues returns the bundled map POIs *with live temp status*.
  // A source that also ships plain geometry keeps working: when some entries carry a status,
  // those are the points of interest and the rest is map background.
  const statusOf = (item) => (item?.properties ?? item ?? {}).status;
  const withStatus = items.filter((item) => POI_STATUSES.includes(statusOf(item)));
  const poiItems = withStatus.length ? withStatus : items;
  const pois = poiItems
    .map((item) => {
      const props = item?.properties ?? item ?? {};
      const id = item?.id ?? props.id ?? props.poi_id;
      if (id === undefined || id === null) return null;
      return Object.freeze({
        id: String(id),
        name: typeof props.name === "string" && props.name ? props.name : String(id),
        kind: typeof props.kind === "string" && props.kind ? props.kind : "poi",
        status: poiStatusOf(props.status),
        statusLabel: POI_STATUS_LABELS[poiStatusOf(props.status)],
        geometry: item?.geometry ?? null,
      });
    })
    .filter(Boolean)
    .sort((a, b) => a.name.localeCompare(b.name));
  return { pois, features, hasGeometry: features.length > 0, filteredByStatus: withStatus.length > 0 };
}

/** Immutable POI status update. */
export function applyPoiStatus(pois, poiId, status) {
  if (!POI_STATUSES.includes(status)) throw new Error(`Unsupported POI status: ${status}`);
  const target = pois.find((poi) => poi.id === poiId);
  if (!target) throw new Error(`POI not found: ${poiId}`);
  return pois.map((poi) => (poi.id === poiId
    ? Object.freeze({ ...poi, status, statusLabel: POI_STATUS_LABELS[status] })
    : poi));
}

// MARK: - map projection (pure geometry for the SVG venue map)

export function featurePoints(geometry) {
  if (!geometry || !Array.isArray(geometry.coordinates)) return [];
  const flatten = (value, out) => {
    if (!Array.isArray(value)) return out;
    if (typeof value[0] === "number" && typeof value[1] === "number") {
      out.push([value[0], value[1]]);
      return out;
    }
    for (const item of value) flatten(item, out);
    return out;
  };
  return flatten(geometry.coordinates, []);
}

/** Fit all feature coordinates into a width x height box; returns a lon/lat -> [x, y] projector. */
export function mapProjection(features, { width = 900, height = 600, padding = 36 } = {}) {
  const points = features.flatMap((feature) => featurePoints(feature?.geometry));
  if (!points.length) return { hasBounds: false, project: () => [width / 2, height / 2], bbox: null };
  const lons = points.map((point) => point[0]);
  const lats = points.map((point) => point[1]);
  const bbox = {
    minLon: Math.min(...lons),
    maxLon: Math.max(...lons),
    minLat: Math.min(...lats),
    maxLat: Math.max(...lats),
  };
  const spanLon = bbox.maxLon - bbox.minLon || 1e-6;
  const spanLat = bbox.maxLat - bbox.minLat || 1e-6;
  const scale = Math.min((width - padding * 2) / spanLon, (height - padding * 2) / spanLat);
  const offsetX = (width - spanLon * scale) / 2;
  const offsetY = (height - spanLat * scale) / 2;
  const project = ([lon, lat]) => [
    offsetX + (lon - bbox.minLon) * scale,
    offsetY + (bbox.maxLat - lat) * scale,
  ];
  return { hasBounds: true, project, bbox };
}

// MARK: - polling, connection state, errors

/** Exponential backoff with jitter: 5 s, 10 s, 20 s, 40 s, then 60 s cap. */
export function nextBackoffDelay(failures, { baseMs = BACKOFF.baseMs, factor = BACKOFF.factor, maxMs = BACKOFF.maxMs, jitterRatio = BACKOFF.jitterRatio, random = Math.random } = {}) {
  const attempt = Math.max(1, Math.floor(Number(failures) || 1));
  const raw = Math.min(maxMs, baseMs * factor ** (attempt - 1));
  const jitter = raw * jitterRatio * (random() * 2 - 1);
  return Math.max(1000, Math.round(raw + jitter));
}

/**
 * Connection chip + stale banner state. `failures` counts consecutive failed polls and
 * `lastSuccessTs` is the last successful refresh; a silent socket (no answer for more than
 * STALE_AFTER_INTERVALS intervals) also counts as stale.
 */
export function connectionState({ lastSuccessTs = null, now = Date.now(), intervalMs = POLL_INTERVAL_MS, failures = 0, hasData = false } = {}) {
  const ageMs = lastSuccessTs === null ? null : Math.max(0, now - lastSuccessTs);
  const ageSec = ageMs === null ? null : Math.round(ageMs / 1000);
  if (lastSuccessTs === null) {
    if (failures > 0) {
      return { state: "offline", stale: true, ageSec: null, lastSuccessTs: null, failures, label: "Offline - no successful sync yet" };
    }
    return { state: "connecting", stale: true, ageSec: null, lastSuccessTs: null, failures, label: "Connecting to the organizer service" };
  }
  if (failures > 0) {
    return {
      state: "stale",
      stale: true,
      ageSec,
      lastSuccessTs,
      failures,
      label: `Sync failed ${failures} time${failures === 1 ? "" : "s"} - last success ${formatAge(ageSec)}`,
    };
  }
  if (ageMs > intervalMs * STALE_AFTER_INTERVALS) {
    return {
      state: "silent",
      stale: true,
      ageSec,
      lastSuccessTs,
      failures,
      label: `No answer for ${formatAge(ageSec)} - last success ${formatClock(lastSuccessTs)}`,
    };
  }
  return {
    state: "live",
    stale: false,
    ageSec,
    lastSuccessTs,
    failures,
    hasData,
    label: `Live - updated ${formatAge(ageSec)}`,
  };
}

const INVALID_HINT = "The server rejected the request";

/**
 * HTTP failure (or a network failure with status 0) -> actionable desk message.
 * `allow` is the 405 `Allow` header, so a frozen-route mismatch is reported with the methods
 * the server does accept instead of a bare "method not allowed".
 */
export function mapError(status, body, { allow = null } = {}) {
  const code = (typeof body === "string" ? body : body?.error) ?? (Number(status) === 0 ? "network" : `http_${status}`);
  const numeric = Number(status) || 0;
  if (numeric === 0) {
    return { code: "network", status: 0, retryable: true, authExpired: false, frameFault: false, message: "No connection to the organizer service. Retrying with backoff." };
  }
  const common = { code, status: numeric, frameFault: false };
  if (code === "frame_hex_invalid") {
    return {
      ...common,
      frameFault: true,
      retryable: false,
      authExpired: false,
      message: "The server rejected a signed frame (frame_hex_invalid): it is not lowercase hex or has the wrong length, so phones cannot verify it.",
    };
  }
  switch (numeric) {
    case 400:
      return { ...common, retryable: false, authExpired: false, message: String(code).startsWith("invalid_") ? `${INVALID_HINT}: ${code}.` : "The request was rejected as invalid." };
    case 401:
      return { ...common, retryable: false, authExpired: true, message: "Session expired or unauthorized. Sign in again." };
    case 403:
      return { ...common, retryable: false, authExpired: false, message: "Your role may not perform that action." };
    case 404:
      return {
        ...common,
        retryable: false,
        authExpired: false,
        message: "The server answered 404 not_found: that route or record does not exist on this build.",
      };
    case 405:
      return {
        ...common,
        retryable: false,
        authExpired: false,
        allow,
        message: allow
          ? `The server does not allow that method here. It allows: ${allow}.`
          : "The server does not allow that method here.",
      };
    case 409:
      return { ...common, retryable: false, authExpired: false, message: "Someone else changed this first. Refresh and try again." };
    case 413:
      return { ...common, retryable: false, authExpired: false, message: "The request body is too large for the server." };
    case 429:
      return { ...common, retryable: true, authExpired: false, message: "Rate limit reached. The desk will retry shortly." };
    default:
      if (numeric >= 500) {
        return { ...common, retryable: true, authExpired: false, message: "The organizer service reported an internal error." };
      }
      return { ...common, retryable: false, authExpired: false, message: `Unexpected response (${numeric || "unknown"}).` };
  }
}

/** Query string for the desk GETs, skipping empty filters. */
export function buildQuery(params = {}) {
  const search = new URLSearchParams();
  for (const [key, value] of Object.entries(params)) {
    if (value === null || value === undefined || value === "" || value === "all") continue;
    search.set(key, String(value));
  }
  const qs = search.toString();
  return qs ? `?${qs}` : "";
}

/**
 * API base resolution: an explicit `?api=` override wins (dev/staging), otherwise the desk
 * talks to its own origin, which nginx proxies to /org/v1 in production.
 */
export function resolveApiBase({ search = "", origin = "" } = {}) {
  const fallback = String(origin ?? "").replace(/\/+$/, "");
  const raw = new URLSearchParams(String(search).replace(/^\?/, "")).get("api");
  if (!raw) return { baseUrl: fallback, source: "origin", rejected: null };
  const candidate = raw.replace(/\/+$/, "");
  if (!/^https?:\/\/[^\s]+$/.test(candidate)) {
    return { baseUrl: fallback, source: "origin", rejected: candidate };
  }
  return { baseUrl: candidate, source: "query", rejected: null };
}

/** Zone catalogue from fixtures/map/heat_zones.json -> Map<id, name>. */
export function zoneNamesFromCatalogue(catalogue) {
  const names = new Map();
  const zones = Array.isArray(catalogue?.zones) ? catalogue.zones : [];
  for (const zone of zones) {
    const id = Number(zone?.id);
    if (Number.isInteger(id) && typeof zone?.name === "string" && zone.name) names.set(id, zone.name);
  }
  return names;
}

/** Autocomplete-free zone picker options: id/label pairs for all known zones. */
export function zoneOptions(zoneNames = new Map(), count = MAX_ZONE_ID + 1) {
  const options = [];
  for (let id = 0; id < count; id += 1) options.push({ id, label: zoneLabel(id, zoneNames) });
  return options;
}
