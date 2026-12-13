/**
 * LinkUp organizer desk - browser wiring for /org/v1.
 *
 * No framework, no bundler, no CDN. Every value that reaches the DOM goes through `esc` or
 * textContent. All logic that can be tested lives in domain.js / api.js / poll.js, so this
 * file is only translation between those modules and the markup.
 */

import {
  CATEGORIES,
  LIMITS,
  POI_STATUSES,
  POI_STATUS_LABELS,
  STATUS_LABELS,
  POLL_INTERVAL_MS,
  announcementPreviewRows,
  audienceLabel,
  connectionState,
  describeSendResult,
  emptyListMessage,
  featurePoints,
  formatAge,
  formatClock,
  heatBadge,
  heatRows,
  mapProjection,
  mergeAnnouncements,
  resolveApiBase,
  reportActions,
  reportCounts,
  utf8Length,
  validateAnnouncement,
  visibleReports,
  zoneLabel,
  zoneNamesFromCatalogue,
  zoneOptions,
} from "./domain.js";
import { createOrgApi, fetchDeskSnapshot, snapshotError, ApiError } from "./api.js";
import { createPoller } from "./poll.js";

const SESSION_KEY = "linkup-org-desk-session";

const $ = (selector) => document.querySelector(selector);
const esc = (value) => String(value ?? "").replace(/[&<>"']/g, (c) => ({
  "&": "&amp;",
  "<": "&lt;",
  ">": "&gt;",
  '"': "&quot;",
  "'": "&#39;",
}[c]));

const state = {
  session: null,
  reports: [],
  reportCounts: null,
  heat: null,
  /**
   * Why the last heat read failed, if it did: 503 heatmap_unavailable (uplink deployed, not answering)
   * or 503 heat_not_deployed (no heat service on this origin). The panel says which one instead of
   * "waiting for data", and never puts the whole desk Offline over it.
   */
  heatError: null,
  venues: { pois: [], features: [] },
  fallbackFeatures: null,
  zoneNames: new Map(),
  selectedId: null,
  filters: { query: "", status: "all", category: "all", zone: "all" },
  connection: connectionState({}),
  sentLocal: [],
  announcementsRemote: [],
  announcementsOk: false,
  feedSignature: null,
  feedIds: [],
  /** Last detail-panel confirmation, kept until interaction or DETAIL_CONFIRM_MS. */
  detailConfirm: null,
  pendingPayload: null,
  lastSyncTs: null,
  zoom: 1,
};

const apiBase = resolveApiBase({ search: globalThis.location?.search ?? "", origin: globalThis.location?.origin ?? "" });

const api = createOrgApi({
  baseUrl: apiBase.baseUrl,
  onUnauthorized: () => {
    showSessionEnded("Your session expired. Sign in again.");
  },
});

// MARK: - small UI helpers

function setStatus(element, message, tone = "info") {
  if (!element) return;
  element.textContent = message;
  element.dataset.tone = tone;
  element.hidden = !message;
}

/**
 * One polite live region for confirmations (resolve, dismiss, POI change, announcement sent).
 * Screen readers announce it once, and it stays on screen so a sighted reviewer can read it.
 */
function announce(message, tone = "info") {
  const toast = $("#desk-toast");
  if (!toast) return;
  toast.dataset.tone = tone;
  toast.textContent = message;
}

/** Focus a region programmatically (headings and detail panels are tabindex="-1"). */
function moveFocus(selector) {
  const target = typeof selector === "string" ? $(selector) : selector;
  if (target && typeof target.focus === "function") target.focus();
}

function show(element, visible) {
  if (element) element.hidden = !visible;
}

function ageOf(report) {
  return report.createdTs === null ? "age unknown" : formatAge((Date.now() - report.createdTs) / 1000);
}

// MARK: - login / session

function readStoredSession() {
  try {
    const raw = globalThis.sessionStorage?.getItem(SESSION_KEY);
    return raw ? JSON.parse(raw) : null;
  } catch {
    return null;
  }
}

function storeSession() {
  try {
    if (state.session && $("#remember-tab")?.checked) {
      globalThis.sessionStorage?.setItem(SESSION_KEY, JSON.stringify(state.session));
    } else {
      globalThis.sessionStorage?.removeItem(SESSION_KEY);
    }
  } catch {
    // sessionStorage may be blocked; the in-memory token still works.
  }
}

function clearStoredSession() {
  try {
    globalThis.sessionStorage?.removeItem(SESSION_KEY);
  } catch {
    // ignore
  }
}

function showDesk() {
  show($("#login-view"), false);
  show($("#desk-view"), true);
  $("#role-chip").textContent = state.session?.role ?? "organizer";
  $("#role-chip").hidden = !state.session?.role;
  renderAll();
  // Keyboard and screen-reader users land on the desk heading, not back at the top of the page.
  moveFocus("#desk-title");
}

function showLogin(message = "", tone = "info") {
  show($("#desk-view"), false);
  show($("#login-view"), true);
  $("#login-pass").value = "";
  setStatus($("#login-status"), message, tone);
  $("#login-user").focus();
}

function showSessionEnded(message) {
  stopPolling();
  state.session = null;
  state.reports = [];
  state.heat = null;
  state.venues = { pois: [], features: [] };
  state.sentLocal = [];
  state.announcementsRemote = [];
  state.announcementsOk = false;
  state.selectedId = null;
  clearStoredSession();
  showLogin(message, "error");
}

$("#api-base").textContent = `${apiBase.baseUrl || globalThis.location?.origin || "this origin"}/org/v1`;
if (apiBase.rejected) {
  setStatus($("#login-status"), `Ignored an invalid api override (${apiBase.rejected}); using this origin.`, "error");
}

$("#login-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const user = $("#login-user").value.trim();
  const password = $("#login-pass").value;
  if (!user || !password) {
    setStatus($("#login-status"), "Enter your user name and password.", "error");
    return;
  }
  const submit = $("#login-submit");
  submit.disabled = true;
  setStatus($("#login-status"), "Signing in...", "info");
  try {
    state.session = await api.login({ user, password });
    storeSession();
    setStatus($("#login-status"), "", "info");
    showDesk();
    startPolling();
  } catch (error) {
    setStatus($("#login-status"), error?.message ?? "Sign-in failed.", "error");
  } finally {
    submit.disabled = false;
  }
});

$("#logout-button").addEventListener("click", async () => {
  const button = $("#logout-button");
  button.disabled = true;
  try {
    await api.logout();
  } finally {
    button.disabled = false;
    showSessionEnded("Signed out. The session token was revoked on the server.");
  }
});

// MARK: - polling

let poller = null;

function updateConnection(connection) {
  state.connection = connection;
  const chip = $("#connection-chip");
  chip.dataset.state = connection.state;
  chip.textContent = connection.state === "live"
    ? "Live"
    : connection.state === "connecting"
      ? "Connecting"
      : connection.state === "stale" || connection.state === "silent"
        ? "Stale data"
        : "Offline";
  const dot = $("#live-dot");
  if (dot) dot.dataset.state = connection.state;

  const banner = $("#connection-banner");
  const bannerText = $("#banner-text");
  if (!connection.stale) {
    show(banner, false);
  } else {
    show(banner, true);
    banner.dataset.state = connection.state;
    const retry = poller?.nextDelayMs ? ` Retrying in ${Math.round(poller.nextDelayMs / 1000)} s.` : "";
    const last = state.lastSyncTs ? ` Showing data from ${formatClock(state.lastSyncTs)}.` : " No data received yet.";
    bannerText.textContent = `${connection.label}.${last}${retry}`;
  }
  renderVenueBadge();
  renderHeatMeta();
  const footer = $("#footer-sync");
  if (footer) {
    footer.textContent = state.lastSyncTs
      ? `Last sync ${formatClock(state.lastSyncTs)} · poll every ${Math.round(POLL_INTERVAL_MS / 1000)} s`
      : "Waiting for the first sync";
  }
}

async function pollOnce() {
  const feed = $("#report-list");
  if (feed) feed.setAttribute("aria-busy", "true");
  const snapshot = await fetchDeskSnapshot(api);
  if (snapshot.reports) state.reports = snapshot.reports;
  state.reportCounts = snapshot.reportCounts ?? null;
  // A dead or absent heat uplink is a fact about the deployment, not a reason to call the whole desk
  // Offline (ORG-DESK-OFFLINE). Both fields say the same thing; heatError is the one the panel reads.
  if (snapshot.heat) state.heat = snapshot.heat;
  state.heatError = snapshot.heatError ?? snapshot.feedErrors?.heat ?? null;
  if (snapshot.venues) state.venues = snapshot.venues;
  state.announcementsOk = snapshot.announcements !== null;
  if (snapshot.announcements) state.announcementsRemote = snapshot.announcements;
  if (snapshot.ok) state.lastSyncTs = Date.now();
  renderAll();
  if (feed) feed.setAttribute("aria-busy", "false");
  const failure = snapshotError(snapshot);
  if (failure) throw failure;
}

function startPolling() {
  if (!state.session) return;
  if (!poller) {
    poller = createPoller({
      run: pollOnce,
      intervalMs: POLL_INTERVAL_MS,
      onStatus: (connection) => {
        updateConnection(connection);
        if (connection.state !== "live" && connection.failures > 0) {
          renderAll();
        }
      },
    });
  }
  poller.start();
}

function stopPolling() {
  if (poller) poller.stop();
}

$("#retry-button").addEventListener("click", () => {
  if (poller?.running) poller.poke();
  else startPolling();
});

document.addEventListener("visibilitychange", () => {
  if (!state.session) return;
  if (document.hidden) stopPolling();
  else startPolling();
});

// MARK: - filters

for (const category of CATEGORIES) {
  const option = document.createElement("option");
  option.value = String(category.code);
  option.textContent = `${category.code} - ${category.label}`;
  $("#category-filter").append(option);
}

function renderZoneSelectors() {
  const options = zoneOptions(state.zoneNames);
  const filter = $("#zone-filter");
  if (filter.dataset.filled !== "true") {
    for (const zone of options) {
      const option = document.createElement("option");
      option.value = String(zone.id);
      option.textContent = zone.label;
      filter.append(option);
    }
    filter.dataset.filled = "true";
  }
  const picker = $("#zone-options");
  if (picker.dataset.filled !== "true" && state.zoneNames.size) {
    picker.innerHTML = "";
    for (const zone of options) {
      const id = `zone-check-${zone.id}`;
      const row = document.createElement("label");
      row.className = "check-row";
      row.setAttribute("for", id);
      const input = document.createElement("input");
      input.type = "checkbox";
      input.id = id;
      input.value = String(zone.id);
      input.name = "zone-check";
      const text = document.createElement("span");
      text.textContent = zone.label;
      row.append(input, text);
      picker.append(row);
    }
    picker.dataset.filled = "true";
  }
}

function syncFilters() {
  state.filters = {
    query: $("#search").value,
    status: $("#status-filter").value,
    category: $("#category-filter").value,
    zone: $("#zone-filter").value,
  };
}

for (const control of [$("#search"), $("#status-filter"), $("#category-filter"), $("#zone-filter")]) {
  control.addEventListener("input", () => {
    syncFilters();
    renderFilterChips();
    renderList();
    renderMap();
  });
}

/**
 * Active filters as removable chips. Each chip carries aria-current="true", so a screen-reader
 * user hears which filter is applied, and the chip itself clears it.
 */
function renderFilterChips() {
  const host = $("#filter-status");
  if (!host) return;
  const chips = [];
  if (state.filters.query.trim()) chips.push({ key: "query", label: `Search: ${state.filters.query.trim()}` });
  if (state.filters.status !== "all") chips.push({ key: "status", label: `Status: ${STATUS_LABELS[state.filters.status] ?? state.filters.status}` });
  if (state.filters.category !== "all") {
    const category = CATEGORIES.find((entry) => String(entry.code) === String(state.filters.category));
    chips.push({ key: "category", label: `Category: ${category ? `${category.code} - ${category.label}` : state.filters.category}` });
  }
  if (state.filters.zone !== "all") chips.push({ key: "zone", label: `Zone: ${zoneLabel(Number(state.filters.zone), state.zoneNames)}` });

  if (!chips.length) {
    host.textContent = "No filters applied.";
    return;
  }
  host.innerHTML = `<span class="visually-hidden">Active filters:</span>${chips.map((chip) => `
    <button type="button" class="filter-chip" data-clear="${esc(chip.key)}" aria-current="true">
      ${esc(chip.label)}<span class="chip-x" aria-hidden="true">×</span>
      <span class="visually-hidden">(remove this filter)</span>
    </button>`).join("")}`;
  for (const button of host.querySelectorAll("[data-clear]")) {
    button.addEventListener("click", () => {
      const key = button.dataset.clear;
      if (key === "query") $("#search").value = "";
      if (key === "status") $("#status-filter").value = "all";
      if (key === "category") $("#category-filter").value = "all";
      if (key === "zone") $("#zone-filter").value = "all";
      syncFilters();
      renderFilterChips();
      renderList();
      renderMap();
      const control = { query: "#search", status: "#status-filter", category: "#category-filter", zone: "#zone-filter" }[key];
      moveFocus(control);
    });
  }
}

$("#clear-filters").addEventListener("click", () => {
  $("#search").value = "";
  $("#status-filter").value = "all";
  $("#category-filter").value = "all";
  $("#zone-filter").value = "all";
  syncFilters();
  renderFilterChips();
  renderList();
  renderMap();
  moveFocus("#search");
});

// MARK: - reports

function filteredReports() {
  syncFilters();
  return visibleReports(state.reports, { ...state.filters, zoneNames: state.zoneNames });
}

function renderSummary() {
  const counts = reportCounts(state.reports);
  // §6.3 the server sends its own counts; prefer counts.escalated so the strip and the rows can
  // never disagree (the client tally is only a fallback for an older server).
  const serverEscalated = Number(state.reportCounts?.escalated);
  const escalated = Number.isFinite(serverEscalated) ? serverEscalated : counts.escalated;
  // "Open" is every report the desk can still act on: new and escalated. There is no local
  // acknowledged bucket, because the server has no acknowledged state (see domain.js header).
  const open = counts.new + counts.escalated;
  $("#summary").innerHTML = [
    `<div class="metric" title="New and escalated reports"><b>${open}</b><span>Open</span></div>`,
    `<div class="metric" title="Open reports the service has escalated"><b>${escalated}</b><span>Escalated</span></div>`,
    `<div class="metric" title="Reports whose yes votes reached the category threshold"><b class="urgent">${counts.confirmed}</b><span>At threshold</span></div>`,
    `<div class="metric"><b>${state.lastSyncTs ? formatClock(state.lastSyncTs).slice(0, 8) : "-"}</b><span>Last sync (UTC)</span></div>`,
  ].join("");
}

/** Only speak when the feed actually changed, so a 5 s poll does not re-announce the list. */
function announceFeed(items) {
  const host = $("#feed-status");
  if (!host) return;
  const signature = items.map((report) => `${report.id}:${report.status}:${report.votesYes}`).join("|");
  if (signature === state.feedSignature) return;
  const previous = state.feedIds ?? [];
  const currentIds = items.map((report) => report.id);
  const added = currentIds.filter((id) => !previous.includes(id)).length;
  state.feedSignature = signature;
  state.feedIds = currentIds;
  const total = items.length;
  const parts = [`${total} report${total === 1 ? "" : "s"} shown`];
  if (added) parts.push(`${added} new since the last sync`);
  host.textContent = `${parts.join(", ")}.`;
}

function renderList() {
  const items = filteredReports();
  announceFeed(items);
  const list = $("#report-list");
  if (!items.length) {
    const message = emptyListMessage({
      loaded: state.reports.length,
      filtered: items.length !== state.reports.length,
      connection: state.connection,
    });
    // DESK-UI-REFINE: say which kind of "nothing here" this is. A dead feed and a healthy empty
    // list used to render as the same dashed grey box; the tone is presentation only and the
    // message text (and therefore every existing assertion) is unchanged.
    const tone = state.connection?.state === "offline"
      ? "error"
      : (items.length !== state.reports.length ? "filtered" : "idle");
    list.innerHTML = `<div class="empty" data-tone="${tone}">${esc(message)}</div>`;
    return;
  }
  list.innerHTML = items.map((report) => `
    <button type="button" class="report-card${state.selectedId === report.id ? " selected" : ""}" data-id="${esc(report.id)}" data-status="${esc(report.status)}" aria-pressed="${state.selectedId === report.id}">
      <span class="report-top">
        <span class="report-title">${esc(report.categoryLabel)}</span>
        <span class="report-meta">
          ${votesPill(report)}
          <span class="status-pill" data-status="${esc(report.status)}">${esc(report.statusLabel)}</span>
        </span>
      </span>
      <span class="report-meta">
        <span>category ${esc(report.categoryCode ?? "not reported")}</span>
        <span class="report-zone">· ${esc(zoneLabel(report.zoneId, state.zoneNames))}</span>
        <span>· ${esc(ageOf(report))}</span>
        <span>· ${esc(report.source)}</span>
      </span>
      <span class="report-context">${esc(report.note || "No note supplied.")}</span>
    </button>`).join("");
  for (const card of list.querySelectorAll(".report-card")) {
    card.addEventListener("click", () => selectReport(card.dataset.id));
  }
}

/** Votes as the wire reports them; a missing count stays missing instead of becoming zero. */
function votesPill(report) {
  if (report.votesYes === null && report.votesNo === null) {
    return `<span class="votes-pill" title="The server did not report votes">votes not reported</span>`;
  }
  const yes = report.votesYes ?? "?";
  const no = report.votesNo ?? "?";
  const tone = report.confirmed ? "confirmed" : "open";
  return `<span class="votes-pill" data-tone="${tone}" title="Yes / no votes, threshold ${report.threshold ?? "?"}">${yes} yes / ${no} no</span>`;
}

function selectReport(id) {
  const closing = state.selectedId === id;
  const previousId = state.selectedId;
  state.selectedId = closing ? null : id;
  renderList();
  renderDetail();
  renderMap();
  if (closing) {
    // Return the keyboard user to the card they came from instead of the top of the page.
    moveFocus(`[data-id="${previousId}"]`);
  } else {
    moveFocus("#report-detail");
  }
}

function renderDetail() {
  const box = $("#report-detail");
  const report = state.reports.find((item) => item.id === state.selectedId);
  if (!report) {
    box.hidden = true;
    box.innerHTML = "";
    return;
  }
  box.hidden = false;
  const actions = reportActions(report);
  // A confirmation ("Saved as Resolved.") used to vanish on the next 5 s poll, because this panel
  // re-renders from scratch and the text lived only in the detached node. Keep it until the
  // operator does something else or DETAIL_CONFIRM_MS passes - the toast already carries the same
  // words for screen readers, so this is purely for people who look away for two seconds.
  const kept = state.detailConfirm && state.detailConfirm.reportId === report.id
    && Date.now() < state.detailConfirm.until
    ? state.detailConfirm
    : null;
  if (!kept) state.detailConfirm = null;
  box.innerHTML = `
    <h3 id="detail-heading">${esc(report.categoryLabel)} <span class="visually-hidden">report detail</span></h3>
    <div class="report-meta">
      <span class="status-pill" data-status="${esc(report.status)}">${esc(report.statusLabel)}</span>
      ${votesPill(report)}
      <span>category ${esc(report.categoryCode ?? "not reported")}</span>
      <span>· ${esc(zoneLabel(report.zoneId, state.zoneNames))}</span>
      <span>· ${esc(ageOf(report))}</span>
    </div>
    ${report.wireStatusDiffers ? `<p class="detail-coarse">The server calls this report "${esc(report.wireStatus)}".</p>` : ""}
    <p>${esc(report.note || "No free-text note on this report.")}</p>
    <div class="detail-stats">
      <div><b>${esc(report.votesYes ?? "-")}</b><span>Yes votes</span></div>
      <div><b>${esc(report.votesNo ?? "-")}</b><span>No votes</span></div>
      <div><b>${esc(report.threshold ?? "-")}</b><span>Threshold</span></div>
      <div><b>${esc(report.votesToThreshold ?? "-")}</b><span>To threshold</span></div>
    </div>
    <p class="detail-coarse">${esc(report.createdLabel)} · ${esc(report.source)} · ${esc(report.locationLabel)}. Report ids carry no reporter identity.</p>
    ${report.photoUrl ? `<p><a class="detail-photo" href="${esc(report.photoUrl)}" rel="noreferrer noopener" target="_blank">Open the attached photo</a></p>` : ""}
    <div class="detail-actions">
      ${actions.map((action) => `<button type="button" class="${action.status === "dismissed" ? "secondary-button" : "primary-button"}" data-action="${esc(action.status)}">${esc(action.label)}</button>`).join("")}
      <button type="button" class="secondary-button" id="close-detail" aria-keyshortcuts="Escape">Close</button>
    </div>
    <p class="form-status" id="detail-status"${kept ? ` data-tone="${esc(kept.tone)}"` : " hidden"}>${esc(kept ? kept.message : "")}</p>`;
  const openedFrom = report.id;
  const closeDetail = () => {
    state.selectedId = null;
    renderList();
    renderDetail();
    renderMap();
    moveFocus(`[data-id="${openedFrom}"]`);
  };
  $("#close-detail").addEventListener("click", closeDetail);
  // Escape closes the detail and puts focus back on the card that opened it, so the detail
  // region can never become a keyboard trap.
  if (box.__escapeHandler) box.removeEventListener("keydown", box.__escapeHandler);
  box.__escapeHandler = (event) => {
    if (event.key !== "Escape") return;
    event.preventDefault();
    closeDetail();
  };
  box.addEventListener("keydown", box.__escapeHandler);
  for (const button of box.querySelectorAll("[data-action]")) {
    button.addEventListener("click", () => updateReportStatus(report.id, button.dataset.action, button));
  }
}

/**
 * Upper bound on how long a detail-panel confirmation stays without interaction.
 *
 * Bounded on purpose: the panel is not a log, and a line that outlives the operator's attention
 * is a line that lies about being news. The toast live region keeps the same words for anyone
 * using a screen reader, so nothing is announced only here.
 */
const DETAIL_CONFIRM_MS = 30_000;

let detailConfirmTimer = null;
let detailConfirmInteraction = null;

/** Keep a confirmation for this report for DETAIL_CONFIRM_MS or until the next interaction. */
function keepDetailConfirmation(reportId, message, tone = "ok") {
  state.detailConfirm = { reportId, message, tone, until: Date.now() + DETAIL_CONFIRM_MS };
  if (detailConfirmTimer) clearTimeout(detailConfirmTimer);
  if (detailConfirmInteraction) document.removeEventListener("pointerdown", detailConfirmInteraction, true);
  const clear = () => {
    state.detailConfirm = null;
    if (detailConfirmTimer) clearTimeout(detailConfirmTimer);
    detailConfirmTimer = null;
    if (detailConfirmInteraction) document.removeEventListener("pointerdown", detailConfirmInteraction, true);
    detailConfirmInteraction = null;
    if (state.selectedId) renderDetail();
  };
  detailConfirmInteraction = clear;
  // Capture phase, once, so it observes the next click without swallowing it.
  document.addEventListener("pointerdown", clear, { capture: true, once: true });
  detailConfirmTimer = setTimeout(clear, DETAIL_CONFIRM_MS);
}

async function updateReportStatus(reportId, status, button) {
  const previous = state.reports;
  if (button) button.disabled = true;
  setStatus($("#detail-status"), "Saving...", "info");
  try {
    state.reports = await api.setReportStatus(state.reports, reportId, status);
    keepDetailConfirmation(reportId, `Saved as ${STATUS_LABELS[status] ?? status}. The next poll confirms it with the server.`, "ok");
    renderAll();
    const label = STATUS_LABELS[status] ?? status;
    keepDetailConfirmation(reportId, `Saved as ${label}. The next poll confirms it with the server.`, "ok");
    renderAll();
    announce(`Report marked ${label}. The next poll confirms it with the server.`, "info");
    moveFocus("#report-detail");
  } catch (error) {
    if (error instanceof ApiError && error.status === 404) {
      state.reports = previous.filter((report) => report.id !== reportId);
      state.selectedId = null;
      renderAll();
    }
    if (state.selectedId) {
      keepDetailConfirmation(reportId, error?.message ?? "Status update failed.", "error");
      renderDetail();
    }
    announce(error?.message ?? "Status update failed.", "error");
  } finally {
    if (button) button.disabled = false;
  }
}

// MARK: - map

async function loadFallbackGeometry() {
  if (state.fallbackFeatures) return state.fallbackFeatures;
  try {
    const response = await fetch("../fixtures/map/nibiru.geojson");
    if (!response.ok) throw new Error(`fixture ${response.status}`);
    const data = await response.json();
    state.fallbackFeatures = Array.isArray(data?.features) ? data.features : [];
  } catch {
    state.fallbackFeatures = [];
  }
  return state.fallbackFeatures;
}

function geometryFeatures() {
  return state.venues.features?.length ? state.venues.features : (state.fallbackFeatures ?? []);
}

function shapeFor(feature, project) {
  const kind = feature?.properties?.kind ?? "";
  const geometry = feature?.geometry;
  const points = featurePoints(geometry).map((point) => project(point));
  if (!points.length) return "";
  const xy = points.map(([x, y]) => `${x.toFixed(1)},${y.toFixed(1)}`).join(" ");
  if (geometry.type === "Polygon") {
    const cls = kind === "stage" ? "map-stage" : "map-area";
    return `<polygon class="${cls}" points="${xy}"/>`;
  }
  if (geometry.type === "LineString") {
    const cls = kind === "path" ? "map-path" : kind === "fence" || kind === "wall" ? "map-fence" : "map-road";
    return `<polyline class="${cls}" points="${xy}"/>`;
  }
  if (geometry.type === "Point") {
    const [x, y] = points[0];
    return `<circle class="map-water" cx="${x.toFixed(1)}" cy="${y.toFixed(1)}" r="3"/>`;
  }
  return "";
}

function renderMap() {
  const svg = $("#venue-map");
  const features = geometryFeatures().filter((feature) => feature?.geometry?.coordinates);
  if (!features.length) {
    svg.innerHTML = `<text class="no-map" x="450" y="300" text-anchor="middle">Venue geometry unavailable - the report list, heat and venue panels still work</text>`;
    $("#mapped-count").textContent = "0";
    return;
  }
  const projection = mapProjection(features, { width: 900, height: 600, padding: 44 });
  const base = features.map((feature) => shapeFor(feature, projection.project)).join("");
  const pins = filteredReports().filter((report) => report.location).map((report) => {
    const [x, y] = projection.project([report.location.lon, report.location.lat]);
    const cx = Math.max(14, Math.min(886, x));
    const cy = Math.max(14, Math.min(586, y));
    return `<g class="report-pin${state.selectedId === report.id ? " selected" : ""}" data-id="${esc(report.id)}" data-status="${esc(report.status)}" transform="translate(${cx.toFixed(1)} ${cy.toFixed(1)})">
      <circle class="pin-halo" r="${state.selectedId === report.id ? 19 : 15}"/>
      <circle class="pin-core" r="9"/>
      <text class="pin-count" y="4">${esc(report.categoryCode ?? "?")}</text>
    </g>`;
  }).join("");
  svg.innerHTML = `<g transform="translate(450 300) scale(${state.zoom.toFixed(2)}) translate(-450 -300)">${base}${pins}</g>`;
  // The map is decorative (aria-hidden on the svg): mouse users can click a pin, keyboard and
  // screen-reader users use the report list, which carries the same information and actions.
  for (const pin of svg.querySelectorAll(".report-pin")) {
    pin.addEventListener("click", () => selectReport(pin.dataset.id));
  }
  $("#mapped-count").textContent = String(filteredReports().filter((report) => report.location).length);
  $("#map-attribution").textContent = state.venues.features?.length
    ? "Venue geometry from the organizer service · © OpenStreetMap contributors"
    : "Bundled venue fixture (no tile requests) · © OpenStreetMap contributors";
}

$("#zoom-in").addEventListener("click", () => {
  state.zoom = Math.min(state.zoom * 1.2, 2.4);
  renderMap();
});

$("#zoom-out").addEventListener("click", () => {
  state.zoom = Math.max(state.zoom / 1.2, 0.7);
  renderMap();
});

// MARK: - heat

/** Badge, sentence and frame note: re-run on every poll-state change so they never disagree. */
function renderHeatMeta() {
  const { rows, freshness } = heatRows(state.heat, state.zoneNames, Date.now(), state.heatError);
  const badgeState = heatBadge(freshness, state.connection);
  const badge = $("#heat-stale");
  badge.dataset.state = badgeState.tone;
  badge.textContent = badgeState.label;
  // A heat-only failure is named here instead of turning the whole desk "Offline" (ORG-DESK-OFFLINE).
  const heatGap = state.heatError
    ? ` The organizer service has no heat uplink right now (${state.heatError.code ?? state.heatError.status ?? "error"}).`
    : "";
  $("#heat-summary").textContent = rows.length
    ? `${freshness.label}.${badgeState.note} Levels are exactly what the organizer service published; nothing here is estimated by the desk.${heatGap}`
    : `${freshness.label}.${badgeState.note}${heatGap}`;
  $("#heat-frame").textContent = state.heat?.frameHex
    ? `Signed heat frame: ${state.heat.frameBytes} B (${state.heat.frameHex.slice(0, 24)}...). Phones verify it as a broadcast.`
    : "No signed heat frame yet.";
}

function renderHeat() {
  const grid = $("#heat-grid");
  const { rows, freshness } = heatRows(state.heat, state.zoneNames, Date.now(), state.heatError);
  renderHeatMeta();
  if (!rows.length) {
    const why = freshness.reason === "not_deployed"
      ? "Heat is not deployed here: this organizer origin runs no heat service, so no zone level exists to show."
      : freshness.reason === "unavailable"
        ? "The heat service did not answer. No level is shown rather than an estimate."
        : "Waiting for the first heat snapshot.";
    grid.innerHTML = `<li class="empty small">${esc(why)}</li>`;
    return;
  }
  grid.innerHTML = rows.map((row) => `
    <li class="heat-cell" data-level="${row.level === null ? "unknown" : row.level}">
      <span class="heat-zone">${esc(row.name ? `Zone ${row.zoneId} · ${row.name}` : `Zone ${row.zoneId}`)}</span>
      <span class="heat-level">${esc(row.levelLabel)}</span>
      <span class="heat-bar" aria-hidden="true"><span style="width:${row.level === null ? 0 : (row.level + 1) * 20}%"></span></span>
      <span class="heat-reporters">${row.reporters === null ? "reporters not reported" : `${row.reporters} reporter${row.reporters === 1 ? "" : "s"}`}</span>
    </li>`).join("");
}

// MARK: - venues and POIs

/** Venue freshness follows the last successful sync, so the badge cannot lag a poll behind. */
function renderVenueBadge() {
  const badge = $("#venues-stale");
  const pois = state.venues.pois ?? [];
  const tone = !pois.length
    ? "unknown"
    : state.connection.state === "live"
      ? "fresh"
      : state.connection.state === "connecting"
        ? "unknown"
        : "stale";
  badge.dataset.state = tone;
  badge.textContent = tone === "fresh" ? "Live" : tone === "stale" ? "Stale" : "No data";
}

function renderVenues() {
  const summary = $("#venues-summary");
  const list = $("#poi-list");
  const pois = state.venues.pois ?? [];
  renderVenueBadge();
  summary.textContent = pois.length
    ? `${pois.length} points of interest. Status changes are written with PATCH /org/v1/pois/{id}.`
    : "No venue data yet. The desk lists points of interest as soon as GET /org/v1/venues answers.";
  if (!pois.length) {
    list.innerHTML = `<tr><td colspan="3" class="empty small">Waiting for venue data.</td></tr>`;
    return;
  }
  list.innerHTML = pois.map((poi) => `
    <tr>
      <td>
        <span class="poi-name">${esc(poi.name)}</span>
        <span class="poi-kind">id ${esc(poi.id)}</span>
      </td>
      <td>${esc(poi.kind)}</td>
      <td>
        <label for="poi-status-${esc(poi.id)}">
          <span class="visually-hidden">Status for ${esc(poi.name)}</span>
          <select id="poi-status-${esc(poi.id)}" data-poi="${esc(poi.id)}">
            ${POI_STATUSES.map((status) => `<option value="${status}"${poi.status === status ? " selected" : ""}>${POI_STATUS_LABELS[status]}</option>`).join("")}
          </select>
        </label>
      </td>
    </tr>`).join("");
  for (const select of list.querySelectorAll("select[data-poi]")) {
    select.addEventListener("change", () => updatePoiStatus(select.dataset.poi, select.value, select));
  }
}

async function updatePoiStatus(poiId, status, select) {
  const statusEl = $("#poi-status");
  select.disabled = true;
  setStatus(statusEl, `Updating ${poiId}...`, "info");
  try {
    state.venues = { ...state.venues, pois: await api.setPoiStatus(state.venues.pois, poiId, status) };
    setStatus(statusEl, `${poiId} is now ${POI_STATUS_LABELS[status].toLocaleLowerCase()}.`, "ok");
    announce(`${poiId} is now ${POI_STATUS_LABELS[status].toLocaleLowerCase()}.`, "info");
    renderVenues();
  } catch (error) {
    setStatus(statusEl, error?.message ?? "Venue update failed.", "error");
    announce(error?.message ?? "Venue update failed.", "error");
    renderVenues();
  } finally {
    select.disabled = false;
  }
}

// MARK: - announcements

function selectedZoneIds() {
  return [...document.querySelectorAll("#zone-options input:checked")].map((input) => Number(input.value));
}

function composerInput() {
  return {
    title: $("#announcement-title").value,
    body: $("#announcement-body").value,
    priority: Number($("#announcement-priority").value),
    audienceKind: $("#audience-zones").checked ? "zones" : "all",
    zoneIds: selectedZoneIds(),
    expiresInMin: Number($("#announcement-expiry").value),
  };
}

function updateCounters() {
  const titleBytes = utf8Length($("#announcement-title").value);
  const bodyBytes = utf8Length($("#announcement-body").value);
  $("#title-count").textContent = `${titleBytes} / ${LIMITS.titleBytes} bytes`;
  $("#body-count").textContent = `${bodyBytes} / ${LIMITS.bodyBytes} bytes`;
  $("#title-count").style.color = titleBytes > LIMITS.titleBytes ? "var(--coral)" : "";
  $("#body-count").style.color = bodyBytes > LIMITS.bodyBytes ? "var(--coral)" : "";
}

$("#announcement-title").addEventListener("input", updateCounters);
$("#announcement-body").addEventListener("input", updateCounters);

for (const radio of [$("#audience-all"), $("#audience-zones")]) {
  radio.addEventListener("change", () => {
    show($("#zone-picker"), $("#audience-zones").checked);
  });
}

$("#zone-clear").addEventListener("click", () => {
  for (const input of document.querySelectorAll("#zone-options input:checked")) input.checked = false;
});

function previewAnnouncement() {
  const result = validateAnnouncement(composerInput(), { now: Date.now() });
  const box = $("#announcement-preview");
  const statusEl = $("#announce-status");
  if (!result.ok) {
    state.pendingPayload = null;
    show(box, false);
    setStatus(statusEl, result.errors.join(" "), "error");
    return null;
  }
  state.pendingPayload = result.payload;
  const rows = announcementPreviewRows(result.payload, { zoneNames: state.zoneNames });
  show(box, true);
  box.innerHTML = `<h3 id="preview-heading">Preview - not sent yet</h3><dl>${rows.map((row) => `<dt>${esc(row.label)}</dt><dd>${esc(row.value)}</dd>`).join("")}</dl>`;
  setStatus(statusEl, "Preview ready. Sending signs the frame on the server for phones to verify.", "ok");
  announce("Announcement preview ready. Nothing has been sent yet.", "info");
  moveFocus("#announcement-preview");
  return result.payload;
}

$("#preview-button").addEventListener("click", () => {
  previewAnnouncement();
});

$("#announcement-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const payload = state.pendingPayload && state.pendingPayload.title === $("#announcement-title").value.trim()
    ? state.pendingPayload
    : previewAnnouncement();
  const statusEl = $("#announce-status");
  if (!payload) return;
  const send = $("#send-button");
  send.disabled = true;
  setStatus(statusEl, "Sending announcement...", "info");
  try {
    const response = await api.sendAnnouncement(payload);
    const row = describeSendResult(response, {
      now: Date.now(),
      request: { payload, audienceLabel: audienceLabel(payload.audience, state.zoneNames) },
    });
    state.sentLocal.unshift(row);
    renderSent();
    const sentMessage = row.signatureState === "signed"
      ? `Announcement sent. The server signed the frame (${row.frameBytes} B); phones verify it like any broadcast.`
      : `Announcement sent, but the signature could not be confirmed in the browser (${row.signatureLabel}).`;
    setStatus(statusEl, sentMessage, row.signatureState === "signed" ? "ok" : "error");
    announce(sentMessage, row.signatureState === "signed" ? "info" : "error");
    state.pendingPayload = null;
    show($("#announcement-preview"), false);
    $("#announcement-title").value = "";
    $("#announcement-body").value = "";
    for (const input of document.querySelectorAll("#zone-options input:checked")) input.checked = false;
    updateCounters();
  } catch (error) {
    setStatus(statusEl, error?.message ?? "The announcement was not sent.", "error");
    announce(error?.message ?? "The announcement was not sent.", "error");
  } finally {
    send.disabled = false;
  }
});

function renderSent() {
  const rows = mergeAnnouncements(state.announcementsRemote, state.sentLocal);
  const list = $("#sent-list");
  const hint = $("#sent-hint");
  hint.hidden = rows.length > 0;
  if (!rows.length) {
    list.innerHTML = "";
    hint.textContent = state.announcementsOk
      ? "Nothing published yet. Every announcement the organizer service signs appears here with its frame."
      : "No history yet: GET /org/v1/announcements has not answered, so this list would only show what this tab published.";
    return;
  }
  list.innerHTML = rows.map((row) => `
    <li class="sent-row">
      <span class="sent-title">${esc(row.title)}</span>
      ${typeof row.body === "string" && row.body && row.kind !== "stage_update"
        ? `<span class="sent-body">${esc(row.body)}</span>`
        : ""}
      <span class="report-meta">
        <span class="sig-pill" data-state="${esc(row.signatureState)}">${esc(row.signatureLabel)}</span>
        <span>${esc(row.priorityLabel)}</span>
        <span>${esc(row.audienceLabel)}</span>
        <span>· ${esc(row.sentLabel)}</span>
      </span>
      <span class="sent-detail">${esc(row.signatureDetail)}</span>
      <span class="sent-detail">${esc(row.sigPreview)}${row.keyId ? ` · key ${esc(row.keyId)}` : ""}${row.origin === "local" ? " · sent from this tab" : ""}</span>
    </li>`).join("");
}

// MARK: - render everything

function renderAll() {
  renderZoneSelectors();
  renderFilterChips();
  renderSummary();
  renderList();
  renderDetail();
  renderMap();
  renderHeat();
  renderVenues();
  renderSent();
}

async function bootstrap() {
  try {
    const response = await fetch("../fixtures/map/heat_zones.json");
    if (response.ok) state.zoneNames = zoneNamesFromCatalogue(await response.json());
  } catch {
    state.zoneNames = new Map();
  }
  renderZoneSelectors();
  updateCounters();
  renderAll();

  const stored = readStoredSession();
  if (stored?.token) {
    const restored = api.restore(stored);
    if (restored) {
      state.session = restored;
      $("#remember-tab").checked = true;
      showDesk();
      startPolling();
      return;
    }
    clearStoredSession();
  }
  updateConnection(connectionState({}));
  showLogin();
}

// The desk renders its shell before the network is touched: with the API down the operator
// still sees the panels, the banner and an explanation for every empty region.
await bootstrap();
await loadFallbackGeometry();
renderMap();
