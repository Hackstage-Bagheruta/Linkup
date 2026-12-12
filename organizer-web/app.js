import { CATEGORIES, visibleReports, setReportStatus, prepareAnnouncement, createMockGateway } from "./domain.js";
import { createLocalReportService } from "./mock-service.js";

const service = createLocalReportService();
const gateway = createMockGateway();
let reports = await service.list();
let selectedId = null;
let zoom = 1;
let mapData;
const $ = (selector) => document.querySelector(selector);
const esc = (value) => String(value).replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));

const categoryFilter = $("#category-filter");
CATEGORIES.forEach((category) => categoryFilter.add(new Option(category, category)));

function currentFilters() { return { query: $("#search").value, status: $("#status-filter").value, category: categoryFilter.value }; }
function timeLabel(minutes) { return minutes < 60 ? `${minutes} min ago` : `${Math.floor(minutes / 60)} hr ago`; }
function renderSummary() {
  const open = reports.filter((r) => r.status === "open");
  const affected = open.reduce((sum, r) => sum + r.count, 0);
  $("#summary").innerHTML = `<div class="metric"><b>${open.length}</b><span>OPEN REPORTS</span></div><div class="metric"><b>${affected}</b><span>REPORT SUBMISSIONS</span></div><div class="metric"><b class="urgent">${open.filter((r) => r.category === "Medical help" || r.category === "Fire or smoke").length}</b><span>URGENT CATEGORIES</span></div>`;
}
function renderList() {
  const items = visibleReports(reports, currentFilters());
  $("#mapped-count").textContent = items.length;
  $("#report-list").innerHTML = items.length ? items.map((r) => `<button class="report-card ${r.status} ${selectedId === r.id ? "selected" : ""}" data-id="${esc(r.id)}"><div class="report-top"><span class="report-title">${esc(r.category)}</span><span class="report-count">${r.count} <small>reports</small></span></div><div class="report-meta"><span class="status-pill ${r.status}">${r.status}</span><span>${esc(r.area)}</span><span>· ${timeLabel(r.minutesAgo)}</span></div><div class="report-context">${esc(r.summary)}</div></button>`).join("") : `<div class="empty">No reports match these filters.</div>`;
  document.querySelectorAll(".report-card").forEach((el) => el.addEventListener("click", () => { selectedId = el.dataset.id; renderList(); renderDetail(); renderMap(); }));
}
function renderDetail() {
  const report = reports.find((r) => r.id === selectedId);
  const box = $("#report-detail");
  if (!report) { box.hidden = true; box.innerHTML = ""; return; }
  box.hidden = false;
  box.innerHTML = `<h3>${esc(report.category)}</h3><div class="report-meta"><span class="status-pill ${report.status}">${report.status}</span><span>${esc(report.area)}</span><span>· ${timeLabel(report.minutesAgo)}</span></div><p>${esc(report.summary)}</p><div class="detail-stats"><div><b>${report.count}</b><span>Submissions</span></div><div><b>~${report.radiusM} m</b><span>Approx. area</span></div></div><p class="detail-coarse">Approximate location from sample map data. This does not identify a reporter or an exact position.</p><div class="detail-actions"><button class="primary-button" id="toggle-status">${report.status === "open" ? "MARK RESOLVED" : "REOPEN REPORT"}</button><button class="secondary-button" id="close-detail">CLOSE</button></div>`;
  $("#toggle-status").addEventListener("click", async () => { reports = setReportStatus(reports, report.id, report.status === "open" ? "resolved" : "open"); await service.save(reports); renderAll(); });
  $("#close-detail").addEventListener("click", () => { selectedId = null; renderAll(); });
}
function coordsOf(geometry) {
  if (geometry.type === "Point") return [geometry.coordinates];
  if (geometry.type === "LineString") return geometry.coordinates;
  if (geometry.type === "Polygon") return geometry.coordinates.flat();
  return [];
}
const bounds = { minX: 28.616575, maxX: 28.65606, minY: 43.951519, maxY: 43.976042 };
function project([lon, lat]) { const pad = 36; const x = pad + ((lon - bounds.minX) / (bounds.maxX - bounds.minX)) * (900 - pad * 2); const y = 30 + ((bounds.maxY - lat) / (bounds.maxY - bounds.minY)) * 540; return [x, y]; }
function renderFeature(feature) {
  const kind = feature.properties?.kind ?? "";
  const g = feature.geometry;
  const points = coordsOf(g).map(project);
  if (!points.length) return "";
  const center = points.reduce((a, p) => [a[0] + p[0] / points.length, a[1] + p[1] / points.length], [0, 0]);
  let shape = "";
  if (g.type === "Polygon") shape = `<polygon class="${kind === "stage" ? "map-stage" : "map-area"}" points="${points.map((p) => p.join(",")).join(" ")}"/>`;
  if (g.type === "LineString") shape = `<polyline class="${kind === "path" ? "map-path" : "map-road"}" points="${points.map((p) => p.join(",")).join(" ")}"/>`;
  if (g.type === "Point") shape = `<circle class="map-water" cx="${center[0]}" cy="${center[1]}" r="3"/>`;
  const name = feature.properties?.name;
  const label = name && ["stage", "water", "wc", "food", "medical"].includes(kind) ? `<text class="${kind === "stage" ? "map-label" : "map-label-small"}" x="${center[0] + 5}" y="${center[1] - 4}">${esc(name)}</text>` : "";
  return `${shape}${label}`;
}
function renderMap() {
  const svg = $("#festival-map");
  const items = visibleReports(reports, currentFilters());
  if (!mapData) { svg.innerHTML = `<text class="no-map" x="50%" y="50%" text-anchor="middle">Loading local map…</text>`; return; }
  const features = mapData.features.filter((f) => ["Polygon", "LineString", "Point"].includes(f.geometry?.type));
  if (!features.length) { svg.innerHTML = `<text class="no-map" x="50%" y="50%" text-anchor="middle">Map fixture unavailable · report list remains available</text>`; return; }
  const base = features.map(renderFeature).join("");
  const pins = items.map((r) => {
    const [x, y] = project(r.coordinates);
    const cls = `report-pin ${r.status} ${selectedId === r.id ? "selected" : ""}`;
    return `<g class="${cls}" data-id="${esc(r.id)}" transform="translate(${x} ${y})" tabindex="0" role="button" aria-label="${esc(r.category)}, ${r.count} reports"><circle class="pin-halo" r="${selectedId === r.id ? 20 : 16}"/><circle class="pin-core" r="10"/><text class="pin-count" y=".5">${r.count}</text></g>`;
  }).join("");
  svg.innerHTML = `<g transform="translate(450 300) scale(${zoom}) translate(-450 -300)">${base}${pins}</g>`;
  svg.querySelectorAll(".report-pin").forEach((pin) => {
    const select = () => { selectedId = pin.dataset.id; renderList(); renderDetail(); renderMap(); };
    pin.addEventListener("click", select); pin.addEventListener("keydown", (event) => { if (event.key === "Enter" || event.key === " ") { event.preventDefault(); select(); } });
  });
}
function renderAll() { renderSummary(); renderList(); renderDetail(); renderMap(); }

for (const control of [$("#search"), $("#status-filter"), categoryFilter]) control.addEventListener("input", () => { renderList(); renderMap(); });
$("#clear-filters").addEventListener("click", () => { $("#search").value = ""; $("#status-filter").value = "all"; categoryFilter.value = "all"; renderAll(); });
$("#zoom-in").addEventListener("click", () => { zoom = Math.min(zoom * 1.2, 2.2); renderMap(); });
$("#zoom-out").addEventListener("click", () => { zoom = Math.max(zoom / 1.2, 0.7); renderMap(); });
$("#reset-demo").addEventListener("click", async () => { reports = await service.reset(); selectedId = null; renderAll(); });

const kind = $("#announcement-kind");
kind.addEventListener("change", () => { const stage = kind.value === "stage"; $("#stage-fields").hidden = !stage; $("#alert-fields").hidden = stage; $("#announce-status").textContent = ""; $("#announcement-preview").hidden = true; });
$("#announcement-text").addEventListener("input", (event) => { $("#char-count").textContent = `${new TextEncoder().encode(event.target.value).length} / 200 bytes`; });
$("#announcement-form").addEventListener("submit", async (event) => {
  event.preventDefault();
  const prepared = prepareAnnouncement(kind.value === "alert" ? { kind: "alert", text: $("#announcement-text").value } : { kind: "stage", stage: $("#stage-name").value, act: $("#stage-act").value, crowd: $("#stage-crowd").value });
  const preview = $("#announcement-preview");
  if (!prepared.ok) { preview.hidden = true; $("#announce-status").textContent = prepared.error; return; }
  const receipt = await gateway.preview(prepared.payload);
  preview.hidden = false;
  preview.innerHTML = `<b>PREVIEW · NOT SENT</b>${esc(prepared.preview)}<div class="report-meta">Mock gateway · ${new Date(receipt.createdAt).toLocaleTimeString()}</div>`;
  $("#announce-status").textContent = "Ready for organizer review";
});

// Render the list immediately; loading the offline map fixture should not delay report access.
renderAll();
try { const response = await fetch("../fixtures/map/nibiru.geojson"); if (!response.ok) throw new Error("map fixture unavailable"); mapData = await response.json(); }
catch { mapData = { features: [] }; $("#festival-map").innerHTML = `<text class="no-map" x="50%" y="50%" text-anchor="middle">Map fixture unavailable · report list remains available</text>`; }
renderMap();
