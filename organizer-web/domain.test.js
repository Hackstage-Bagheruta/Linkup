import test from "node:test";
import assert from "node:assert/strict";

import {
  applyPoiStatus,
  emptyListMessage,
  applyStatusTransition,
  audienceLabel,
  buildQuery,
  canTransition,
  connectionState,
  decodeBase64,
  describeSendResult,
  formatAge,
  heatBadge,
  heatFreshness,
  heatRows,
  inspectSignedFrame,
  mapError,
  mapHeat,
  mapProjection,
  mapReport,
  mapReports,
  mapVenues,
  nextBackoffDelay,
  parseCoarseLatLon,
  reportActions,
  reportCounts,
  resolveApiBase,
  toMillis,
  utf8Length,
  validateAnnouncement,
  visibleReports,
  zoneLabel,
  zoneNamesFromCatalogue,
} from "./domain.js";

const NOW = 1_797_100_000_000; // fixed clock, epoch ms

/** Test fixtures only: desk reports as GET /org/v1/reports returns them. */
const reportDtos = [
  { id: "R-1", created_ts: NOW / 1000 - 60, category: "crowd", severity: 2, zone_id: 0, coarse_latlon: [43.9659, 28.6423], note: "Dense crowd at the west gate", status: "new", source: "phone" },
  { id: "R-2", created_ts: NOW / 1000 - 600, category: "facilities", severity: 0, zone_id: 11, coarse_latlon: null, note: "Water point empty", status: "new", source: "phone" },
  { id: "R-3", created_ts: NOW / 1000 - 1200, category: "medical", severity: 3, zone_id: 0, coarse_latlon: { lat: 43.96621, lon: 28.6431 }, note: "First aid needed", status: "ack", source: "radio" },
  { id: "R-4", created_ts: NOW / 1000 - 2400, category: "facilities", severity: 1, zone_id: 11, coarse_latlon: "43.9622,28.6441", note: "Slippery floor at the south facilities", status: "resolved", source: "phone" },
];

const reports = mapReports(reportDtos, NOW);
const zoneNames = new Map([[0, "Main Stage"], [11, "Water North"]]);

test("DTO mapping keeps the contract fields and degrades unknown enums", () => {
  const report = mapReport({
    id: 42,
    created_ts: NOW / 1000 - 30,
    category: "not-a-category",
    severity: 9,
    zone_id: 99,
    coarse_latlon: null,
    note: "  spaced note  ",
    status: "weird",
    source: "phone",
  }, NOW);
  assert.equal(report.id, "42");
  assert.equal(report.category, "other");
  assert.equal(report.severity, 0);
  assert.equal(report.zoneId, null);
  assert.equal(report.status, "new");
  assert.equal(report.note, "spaced note");
  assert.equal(report.ageLabel, "30 s ago");
  assert.equal(report.coarse, null);
  assert.equal(report.coarseLabel, "No location shared");
  assert.equal(mapReports(null, NOW).length, 0);
  assert.equal(mapReports([{ no_id: true }], NOW).length, 0);
});

test("coarse locations are accepted in every shape the contract allows and stay 4 dp", () => {
  assert.deepEqual(parseCoarseLatLon([43.96591234, 28.64231234]), { lat: 43.9659, lon: 28.6423 });
  assert.deepEqual(parseCoarseLatLon({ lat: "43.9659", lon: "28.6423" }), { lat: 43.9659, lon: 28.6423 });
  assert.deepEqual(parseCoarseLatLon("43.9659, 28.6423"), { lat: 43.9659, lon: 28.6423 });
  assert.equal(parseCoarseLatLon([999, 1]), null);
  assert.equal(parseCoarseLatLon("nonsense"), null);
  assert.equal(parseCoarseLatLon(null), null);
  assert.match(mapReport({ id: "x", coarse_latlon: [43.96591, 28.64231] }, NOW).coarseLabel, /43\.9659, 28\.6423 \(coarse/);
});

test("timestamps accept epoch seconds, epoch milliseconds and ISO strings", () => {
  assert.equal(toMillis(1797100000), 1_797_100_000_000);
  assert.equal(toMillis(1_797_100_000_000), 1_797_100_000_000);
  assert.equal(toMillis("2026-12-13T00:00:00Z"), Date.parse("2026-12-13T00:00:00Z"));
  assert.equal(toMillis(null), null);
  assert.equal(toMillis(0), null);
  assert.equal(formatAge(4), "just now");
  assert.equal(formatAge(65), "1 min ago");
  assert.equal(formatAge(7200), "2 hr ago");
  assert.equal(formatAge(null), "age unknown");
});

test("review filters combine search, status, category and zone", () => {
  assert.deepEqual(visibleReports(reports, { query: "water" }).map((r) => r.id), ["R-2"]);
  assert.deepEqual(visibleReports(reports, { category: "facilities", status: "new" }).map((r) => r.id), ["R-2"]);
  assert.deepEqual(visibleReports(reports, { zone: "0", zoneNames }).map((r) => r.id), ["R-1", "R-3"]);
  assert.deepEqual(visibleReports(reports, { query: "main stage", zoneNames }).map((r) => r.id), ["R-1", "R-3"]);
  assert.equal(visibleReports(reports, { status: "all" }).length, 4);
  assert.equal(visibleReports(reports, { zone: "all" }).length, 4);
  assert.equal(visibleReports(reports, {}).length, 4);
  assert.equal(visibleReports(reports, { status: "resolved" }).length, 1);
});

test("an empty report list says exactly why it is empty", () => {
  assert.match(emptyListMessage({ loaded: 6, filtered: true }), /No reports match these filters\. 6 reports are loaded/);
  assert.match(emptyListMessage({ loaded: 1, filtered: true }), /1 report is loaded/);
  assert.match(emptyListMessage({ loaded: 0, filtered: false, connection: { state: "offline" } }), /did not answer/);
  assert.match(emptyListMessage({ loaded: 0, filtered: false, connection: { state: "live" } }), /on the next 5 s poll/);
  assert.match(emptyListMessage({}), /on the next 5 s poll/);
});

test("summary counts derive from fetched reports only", () => {
  const counts = reportCounts(reports);
  assert.deepEqual(counts, { total: 4, new: 2, ack: 1, resolved: 1, dismissed: 0, urgent: 2 });
});

test("status transitions are enumerated and never mutate the source list", () => {
  assert.equal(canTransition("new", "ack"), true);
  assert.equal(canTransition("new", "resolved"), false);
  assert.equal(canTransition("ack", "resolved"), true);
  assert.equal(canTransition("resolved", "new"), true);
  assert.deepEqual(reportActions(reports.find((r) => r.id === "R-1")).map((a) => a.status), ["ack", "dismissed"]);

  const acked = applyStatusTransition(reports, "R-1", "ack", NOW);
  assert.equal(acked.find((r) => r.id === "R-1").status, "ack");
  assert.equal(acked.find((r) => r.id === "R-1").statusLabel, "Acknowledged");
  assert.equal(reports.find((r) => r.id === "R-1").status, "new", "source list untouched");

  const resolved = applyStatusTransition(acked, "R-1", "resolved", NOW);
  assert.equal(resolved.find((r) => r.id === "R-1").status, "resolved");
  const reopened = applyStatusTransition(resolved, "R-1", "new", NOW);
  assert.equal(reopened.find((r) => r.id === "R-1").status, "new");

  assert.throws(() => applyStatusTransition(reports, "R-1", "resolved", NOW), /Cannot move report R-1/);
  assert.throws(() => applyStatusTransition(reports, "missing", "ack", NOW), /not found/);
  assert.throws(() => applyStatusTransition(reports, "R-1", "archived", NOW), /Unsupported report status/);
});

test("announcement composer enforces the contract field limits in UTF-8 bytes", () => {
  const ok = validateAnnouncement({ title: "Gate update", body: "Use the north gate", priority: 1, audienceKind: "all" }, { now: NOW });
  assert.equal(ok.ok, true);
  assert.deepEqual(ok.payload.audience, { kind: "all" });
  assert.equal(ok.payload.expires_ts, NOW / 1000 + 3600);
  assert.equal(ok.payload.priority, 1);

  assert.equal(validateAnnouncement({ title: "  ", body: "x" }, { now: NOW }).ok, false);
  assert.equal(validateAnnouncement({ title: "ok", body: " " }, { now: NOW }).ok, false);
  assert.equal(validateAnnouncement({ title: "A".repeat(81), body: "x" }, { now: NOW }).ok, false);
  assert.equal(validateAnnouncement({ title: "ok", body: "B".repeat(501) }, { now: NOW }).ok, false);
  assert.equal(validateAnnouncement({ title: "ok", body: "x", priority: 7 }, { now: NOW }).ok, false);
  assert.equal(validateAnnouncement({ title: "ok", body: "x", expiresInMin: 0 }, { now: NOW }).ok, false);

  // 4-byte emoji: 80 bytes is 20 characters, so the byte limit bites before the char limit.
  const emoji = "🎪".repeat(21);
  assert.equal(utf8Length(emoji), 84);
  const emojiResult = validateAnnouncement({ title: emoji, body: "x" }, { now: NOW });
  assert.equal(emojiResult.ok, false);
  assert.match(emojiResult.errors.join(" "), /Title must be 80 UTF-8 bytes or fewer/);
});

test("audience building picks everyone or a sorted unique zone list", () => {
  const all = validateAnnouncement({ title: "t", body: "b", audienceKind: "all" }, { now: NOW });
  assert.deepEqual(all.payload.audience, { kind: "all" });

  const zones = validateAnnouncement({ title: "t", body: "b", audienceKind: "zones", zoneIds: ["11", 0, 11, 99, -3] }, { now: NOW });
  assert.deepEqual(zones.payload.audience, { kind: "zones", zone_ids: [0, 11] });
  assert.match(audienceLabel(zones.payload.audience, zoneNames), /Zone 0 - Main Stage, Zone 11 - Water North/);

  const empty = validateAnnouncement({ title: "t", body: "b", audienceKind: "zones", zoneIds: [] }, { now: NOW });
  assert.equal(empty.ok, false);
  assert.match(empty.errors.join(" "), /at least one zone/);
  assert.equal(audienceLabel({ kind: "all" }), "Everyone at the venue");
});

/** Build a spec-shaped signed BCAST alert frame for the sent-list checks. */
function signedFrameBase64({ payload = Uint8Array.from([0x01, 0x01, 0x68, 0x69]) } = {}) {
  const bytes = new Uint8Array(38 + payload.length + 64);
  bytes[0] = 0x01; // version
  bytes[1] = 0x03; // BCAST
  bytes[3] = 0; // hop_count
  bytes[4] = 2; // max_hops
  bytes.set([1, 2, 3, 4, 5, 6, 7, 8], 6); // msg_id
  const created = 1_797_100_000;
  bytes[14] = (created >>> 24) & 0xff;
  bytes[15] = (created >>> 16) & 0xff;
  bytes[16] = (created >>> 8) & 0xff;
  bytes[17] = created & 0xff;
  bytes[18] = 0x01;
  bytes[19] = 0x2c; // 300 s TTL
  bytes.set([0xaa, 0xbb, 0xcc, 0xdd, 0xee, 0xff, 0x11, 0x22], 20); // org src_id
  bytes.set([0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff], 28); // broadcast dst
  bytes[36] = (payload.length >> 8) & 0xff;
  bytes[37] = payload.length & 0xff;
  bytes.set(payload, 38);
  const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
  let out = "";
  for (let i = 0; i < bytes.length; i += 3) {
    const chunk = [bytes[i], bytes[i + 1], bytes[i + 2]];
    const triple = (chunk[0] << 16) | ((chunk[1] ?? 0) << 8) | (chunk[2] ?? 0);
    out += alphabet[(triple >> 18) & 63] + alphabet[(triple >> 12) & 63];
    out += chunk[1] === undefined ? "=" : alphabet[(triple >> 6) & 63];
    out += chunk[2] === undefined ? "=" : alphabet[triple & 63];
  }
  return out;
}

test("signed frame inspection checks the broadcast structure, not the signature", () => {
  const frame = signedFrameBase64();
  assert.ok(decodeBase64(frame).length > 100);
  const good = inspectSignedFrame(frame);
  assert.equal(good.state, "structure_ok");
  assert.equal(good.kindLabel, "alert text");
  assert.equal(good.keyId, 1);
  assert.equal(good.ttlSec, 300);
  assert.match(good.detail, /signature not re-verified in the browser/);

  const truncated = inspectSignedFrame(frame.slice(0, 60));
  assert.equal(truncated.state, "malformed");
  assert.ok(truncated.problems.includes("length_mismatch"));

  assert.equal(inspectSignedFrame(null).state, "missing");
});

test("sent list rows report the honest signature state", () => {
  const payload = { title: "Gate update", body: "Use the north gate", priority: 2, audience: { kind: "all" }, expires_ts: NOW / 1000 + 600 };
  const signed = describeSendResult({ id: "A-1", signed_frame_b64: signedFrameBase64(), sig: "ab".repeat(64) }, { now: NOW, request: { payload } });
  assert.equal(signed.signatureState, "signed");
  assert.equal(signed.signatureLabel, "Signed");
  assert.equal(signed.priorityLabel, "Emergency");
  assert.match(signed.sigPreview, /^abababababababab\.\.\. \(128 hex chars\)$/);

  const unsigned = describeSendResult({ id: "A-2", signed_frame_b64: signedFrameBase64() }, { now: NOW, request: { payload } });
  assert.equal(unsigned.signatureState, "unverified");
  assert.equal(unsigned.signatureLabel, "Signature unverified");

  const broken = describeSendResult({ id: "A-3", signed_frame_b64: "AAAA", sig: "zz" }, { now: NOW, request: { payload } });
  assert.equal(broken.signatureState, "malformed");
  assert.equal(broken.signatureLabel, "Signature invalid");
});

test("heat mapping keeps published levels and marks unknown zones as no data", () => {
  const snapshot = mapHeat({
    snapshot_at: NOW / 1000 - 90,
    ttl_sec: 300,
    zones: [
      { zone_id: 0, level: 3, reporters: 12 },
      { zone_id: 1, level: 15, reporters: 0 },
      { zone_id: 2, level: 9, reporters: 4 },
      { zone_id: 40, level: 1, reporters: 1 },
    ],
    frame_hex: "0a0b0c",
  });
  assert.equal(snapshot.zones.length, 3);
  assert.deepEqual(snapshot.zones.map((z) => z.zoneId), [0, 1, 2]);
  assert.equal(snapshot.zones[0].level, 3);
  assert.equal(snapshot.zones[1].level, null, "0x0F unknown is not a level");
  assert.equal(snapshot.zones[2].level, null, "out of range levels are dropped, never clamped");
  assert.equal(snapshot.frameBytes, 3);
  assert.equal(mapHeat(null), null);
  assert.equal(mapHeat({ zones: "nope" }).zones.length, 0);

  const { rows, freshness } = heatRows(snapshot, zoneNames, NOW);
  assert.equal(freshness.stale, false);
  assert.equal(rows[0].levelLabel, "Crowded");
  assert.equal(rows[0].name, "Main Stage");
  assert.equal(rows[1].levelLabel, "No data");
  assert.equal(heatRows(null, zoneNames, NOW).freshness.available, false);
});

test("the heat badge never claims freshness while the desk is not syncing", () => {
  const fresh = heatFreshness(mapHeat({ snapshot_at: NOW / 1000 - 20, ttl_sec: 300, zones: [] }), NOW);
  assert.deepEqual(heatBadge(fresh, { state: "live" }), { tone: "fresh", label: "Fresh", note: "" });
  const degraded = heatBadge(fresh, { state: "stale" });
  assert.equal(degraded.tone, "stale");
  assert.equal(degraded.label, "Stale");
  assert.match(degraded.note, /not syncing right now/);
  assert.equal(heatBadge(fresh, { state: "connecting" }).tone, "stale");
  assert.deepEqual(heatBadge(heatFreshness(null, NOW), { state: "live" }), { tone: "unknown", label: "No data", note: "" });
  assert.equal(heatBadge(heatFreshness(mapHeat({ snapshot_at: NOW / 1000 - 400, ttl_sec: 300 }), NOW), { state: "live" }).tone, "stale");
});

test("heat staleness is honest about missing, expired and future snapshots", () => {
  const fresh = mapHeat({ snapshot_at: NOW / 1000 - 20, ttl_sec: 300, zones: [] });
  assert.deepEqual(
    [heatFreshness(fresh, NOW).stale, heatFreshness(fresh, NOW).reason],
    [false, "fresh"],
  );
  assert.equal(heatFreshness(fresh, NOW).label, "Snapshot is 20 s old, TTL 300 s");
  const expired = mapHeat({ snapshot_at: NOW / 1000 - 400, ttl_sec: 300, zones: [] });
  assert.equal(heatFreshness(expired, NOW).stale, true);
  assert.equal(heatFreshness(expired, NOW).reason, "expired");
  assert.match(heatFreshness(expired, NOW).label, /past its 300 s TTL/);

  const noTtl = mapHeat({ snapshot_at: NOW / 1000 - 10, zones: [] });
  assert.equal(heatFreshness(noTtl, NOW).stale, false);

  const future = mapHeat({ snapshot_at: NOW / 1000 + 600, ttl_sec: 300, zones: [] });
  assert.equal(heatFreshness(future, NOW).reason, "snapshot_in_future");

  const missing = heatFreshness(null, NOW);
  assert.equal(missing.available, false);
  assert.equal(missing.label, "No heat snapshot received yet");
});

test("polling backoff grows exponentially with jitter and caps out", () => {
  const noJitter = { random: () => 0.5 };
  assert.equal(nextBackoffDelay(1, noJitter), 5000);
  assert.equal(nextBackoffDelay(2, noJitter), 10000);
  assert.equal(nextBackoffDelay(3, noJitter), 20000);
  assert.equal(nextBackoffDelay(4, noJitter), 40000);
  assert.equal(nextBackoffDelay(5, noJitter), 60000);
  assert.equal(nextBackoffDelay(50, noJitter), 60000);
  assert.ok(nextBackoffDelay(1, { random: () => 0 }) < 5000);
  assert.ok(nextBackoffDelay(1, { random: () => 1 }) > 5000);
  assert.ok(nextBackoffDelay(1, { random: () => 0 }) >= 1000);
});

test("connection state separates live, stale, silent and never-synced", () => {
  assert.equal(connectionState({}).state, "connecting");
  assert.equal(connectionState({ failures: 2 }).state, "offline");
  assert.equal(connectionState({ lastSuccessTs: NOW - 1000, now: NOW }).state, "live");
  assert.equal(connectionState({ lastSuccessTs: NOW - 1000, now: NOW, failures: 1 }).state, "stale");
  assert.match(connectionState({ lastSuccessTs: NOW - 1000, now: NOW, failures: 2 }).label, /Sync failed 2 times/);
  assert.equal(connectionState({ lastSuccessTs: NOW - 20000, now: NOW }).state, "silent");
  assert.equal(connectionState({ lastSuccessTs: NOW - 20000, now: NOW }).stale, true);
  assert.equal(connectionState({ lastSuccessTs: NOW - 1000, now: NOW }).stale, false);
});

test("HTTP and network failures map to actionable desk messages", () => {
  assert.equal(mapError(400, { error: "invalid_title" }).message, "The server rejected the request: invalid_title.");
  assert.equal(mapError(400, { error: "invalid_zone" }).retryable, false);
  assert.equal(mapError(401, { error: "unauthorized" }).authExpired, true);
  assert.match(mapError(401, {}).message, /Sign in again/);
  assert.match(mapError(403, { error: "forbidden" }).message, /role/);
  assert.equal(mapError(404, { error: "not_found" }).code, "not_found");
  assert.match(mapError(409, {}).message, /Refresh/);
  assert.match(mapError(413, {}).message, /too large/);
  assert.equal(mapError(429, {}).retryable, true);
  assert.equal(mapError(500, {}).retryable, true);
  assert.equal(mapError(0, null).code, "network");
  assert.equal(mapError(0, null).retryable, true);
  assert.equal(mapError(418, null).code, "http_418");
});

test("venue mapping lists only status-bearing POIs and applies status changes immutably", () => {
  const geometry = { type: "Point", coordinates: [28.6421, 43.9655] };
  const fromFeatures = mapVenues({
    type: "FeatureCollection",
    features: [
      { type: "Feature", id: "water-north", properties: { name: "Water North", kind: "water", status: "busy" }, geometry },
      { type: "Feature", id: "wc-south", properties: { name: "WC South", kind: "wc", status: "weird" }, geometry },
      { type: "Feature", id: "osm-way-1", properties: { name: "Central aisle", kind: "path" }, geometry },
    ],
  });
  assert.equal(fromFeatures.hasGeometry, true);
  assert.equal(fromFeatures.filteredByStatus, true);
  assert.deepEqual(fromFeatures.pois.map((p) => [p.id, p.status]), [["water-north", "busy"]], "plain map geometry is not a point of interest");
  assert.equal(fromFeatures.features.length, 3, "all geometry still feeds the map");

  // A source that publishes no statuses at all keeps every entry, so nothing silently disappears.
  const plain = mapVenues({
    features: [
      { id: "a", properties: { name: "A", kind: "wc" }, geometry },
      { id: "b", properties: { name: "B", kind: "water" }, geometry },
    ],
  });
  assert.equal(plain.filteredByStatus, false);
  assert.equal(plain.pois.length, 2);
  assert.equal(plain.pois[0].status, "open");

  const fromList = mapVenues({ pois: [{ id: "stage-main", name: "Main Stage", kind: "stage", status: "closed" }] });
  assert.equal(fromList.hasGeometry, false);
  assert.equal(fromList.pois[0].statusLabel, "Closed");

  const updated = applyPoiStatus(fromFeatures.pois, "water-north", "moved");
  assert.equal(updated.find((p) => p.id === "water-north").status, "moved");
  assert.equal(fromFeatures.pois.find((p) => p.id === "water-north").status, "busy", "source list untouched");
  assert.throws(() => applyPoiStatus(fromFeatures.pois, "water-north", "on-fire"), /Unsupported POI status/);
  assert.throws(() => applyPoiStatus(fromFeatures.pois, "missing", "open"), /POI not found/);
});

test("map projection fits every feature point inside the view box", () => {
  const features = [
    { geometry: { type: "Polygon", coordinates: [[[28.61, 43.94], [28.67, 43.94], [28.67, 43.99], [28.61, 43.99], [28.61, 43.94]]] } },
    { geometry: { type: "Point", coordinates: [28.6421, 43.9655] } },
  ];
  const projection = mapProjection(features, { width: 900, height: 600, padding: 40 });
  assert.equal(projection.hasBounds, true);
  const [x, y] = projection.project([28.6421, 43.9655]);
  assert.ok(x >= 40 && x <= 860, `x inside padding: ${x}`);
  assert.ok(y >= 40 && y <= 560, `y inside padding: ${y}`);
  const empty = mapProjection([], {});
  assert.equal(empty.hasBounds, false);
  assert.deepEqual(empty.project([1, 2]), [450, 300]);
});

test("query strings skip disabled filters and the API base honours only http(s) overrides", () => {
  assert.equal(buildQuery({ status: "new", category: "all", zone: "", since: null }), "?status=new");
  assert.equal(buildQuery({}), "");
  assert.deepEqual(resolveApiBase({ search: "?api=https://desk.example.test/", origin: "https://linkup.zuik.us.to" }), {
    baseUrl: "https://desk.example.test",
    source: "query",
    rejected: null,
  });
  assert.deepEqual(resolveApiBase({ search: "?api=javascript:alert(1)", origin: "https://linkup.zuik.us.to/" }), {
    baseUrl: "https://linkup.zuik.us.to",
    source: "origin",
    rejected: "javascript:alert(1)",
  });
  assert.equal(resolveApiBase({ search: "", origin: "https://linkup.zuik.us.to" }).baseUrl, "https://linkup.zuik.us.to");
});

test("zone catalogue and labels come from the bundled map fixture", () => {
  const names = zoneNamesFromCatalogue({ zones: [{ id: 0, name: "Main Stage" }, { id: 1, name: "Garden Stage" }, { id: "x" }] });
  assert.equal(names.size, 2);
  assert.equal(zoneLabel(0, names), "Zone 0 - Main Stage");
  assert.equal(zoneLabel(1, names), "Zone 1 - Garden Stage");
  assert.equal(zoneLabel(7, names), "Zone 7");
  assert.equal(zoneLabel(null, names), "No zone");
});
