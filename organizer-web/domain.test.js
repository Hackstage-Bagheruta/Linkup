import test from "node:test";
import assert from "node:assert/strict";

import {
  CATEGORIES,
  applyPoiStatus,
  byVotesThenAge,
  categoryOf,
  emptyListMessage,
  applyStatusTransition,
  audienceLabel,
  buildQuery,
  canTransition,
  connectionState,
  decodeBase64,
  describeSendResult,
  decodeFrame,
  formatAge,
  formatClock,
  heatBadge,
  heatFreshness,
  heatRows,
  inspectSignedFrame,
  mapAnnouncement,
  mapError,
  mapHeat,
  mapProjection,
  mapReport,
  mapReports,
  mapVenues,
  MAX_EXPIRY_MINUTES,
  mergeAnnouncements,
  nextBackoffDelay,
  parseCoarseLatLon,
  reportActions,
  reportCounts,
  resolveApiBase,
  toMillis,
  utf8Length,
  validateAnnouncement,
  TERMINAL_STATUSES,
  STATUSES,
  SERVER_ACCEPTED_STATUSES,
  STATUS_LABELS,
  STATUS_ACTION_LABELS,
  TRANSITIONS,
  visibleReports,
  zoneLabel,
  zoneNamesFromCatalogue,
} from "./domain.js";

const NOW = 1_797_100_000_000; // fixed clock, epoch ms

/**
 * Test fixtures only: desk reports as GET /org/v1/reports returns them, in the LOW-6 shape
 * (integer category 0..9, yes/no votes, created_at, the phone's own fix). No severity anywhere.
 */
const reportDtos = [
  { id: "R-1", created_at: NOW / 1000 - 60, category: 0, yes: 12, no: 1, threshold: 10, zone_id: 0, lat: "43.965850", lon: "28.643050", note: "Dense crowd at the west gate", status: "escalated" },
  { id: "R-2", created_at: NOW / 1000 - 600, category: 7, yes: 1, no: 0, threshold: 25, zone_id: 11, coarse_latlon: null, note: "Water point empty", status: "active" },
  { id: "R-3", created_at: NOW / 1000 - 1200, category: 1, yes: 4, no: 0, threshold: 3, zone_id: 0, coarse_latlon: { lat: 43.96621, lon: 28.6431 }, note: "First aid needed", status: "active" },
  { id: "R-4", created_at: NOW / 1000 - 2400, category: 8, yes: 26, no: 2, threshold: 25, zone_id: 11, coarse_latlon: "43.9622,28.6441", note: "Slippery floor at the south facilities", status: "resolved" },
];

const reports = mapReports(reportDtos, NOW);
const zoneNames = new Map([[0, "Main Stage"], [11, "Water North"]]);

test("DTO mapping maps LOW-6 category codes and never invents a bucket", () => {
  const report = mapReport({
    id: 42,
    created_at: NOW / 1000 - 30,
    category: 3,
    yes: 2,
    no: 0,
    threshold: 3,
    zone_id: 99,
    coarse_latlon: null,
    note: "  spaced note  ",
    status: "active",
    source: "phone",
  }, NOW);
  assert.equal(report.id, "42");
  assert.equal(report.categoryCode, 3);
  assert.equal(report.categoryId, "lost_person");
  assert.equal(report.categoryLabel, "Lost child or lost person");
  assert.equal(report.categoryKnown, true);
  assert.equal(report.zoneId, null, "an out-of-range zone is dropped, not clamped");
  assert.equal(report.note, "spaced note");
  assert.equal(report.ageLabel, "30 s ago");
  assert.equal(report.location, null);
  assert.match(report.locationLabel, /No location/);
  assert.equal(report.votesYes, 2);
  assert.equal(report.confirmed, false);
  assert.equal("severity" in report, false, "LOW-6 has no severity on the wire");

  // An out-of-range or missing code is stated, never folded into a real category.
  const outOfRange = mapReport({ id: "x", category: 42 }, NOW);
  assert.equal(outOfRange.categoryLabel, "Unknown (42)");
  assert.equal(outOfRange.categoryKnown, false);
  assert.equal(outOfRange.categoryCode, 42);
  const missing = mapReport({ id: "y" }, NOW);
  assert.equal(missing.categoryLabel, "Category not reported");
  assert.equal(missing.categoryCode, null);

  assert.equal(mapReports(null, NOW).length, 0);
  assert.equal(mapReports([{ no_id: true }], NOW).length, 0);
  // Every LOW-6 code maps to exactly one distinct label.
  const labels = CATEGORIES.map((category) => categoryOf(category.code).label);
  assert.equal(new Set(labels).size, 10);
  assert.deepEqual(CATEGORIES.map((c) => c.code), [0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
});

test("a v2 DTO renders the LOW-6 state, never the workflow status", () => {
  const base = { id: "V-1", created_at: NOW / 1000 - 30, category: 0, yes: 3, no: 0, threshold: 3 };
  const escalated = mapReport({ ...base, state: "escalated", status: "new" }, NOW);
  assert.equal(escalated.wireStatus, "escalated", "state is the lifecycle the card must render");
  assert.equal(escalated.status, "escalated");
  assert.equal(escalated.statusLabel, "Escalated");
  assert.deepEqual(reportActions(escalated).map((a) => a.status), ["resolved", "dismissed"],
    "an escalated report is actionable; it must not be flattened into New");

  const expired = mapReport({ ...base, state: "expired", status: "new" }, NOW);
  assert.equal(expired.status, "expired", "an expired report keeps its own terminal word");
  assert.equal(expired.statusLabel, "Expired");
  assert.deepEqual(reportActions(expired), [], "the desk offers no action on a terminal report");

  const resolved = mapReport({ ...base, state: "resolved", status: "resolved" }, NOW);
  assert.equal(resolved.status, "resolved");

  // Older server (58f8ba2 and before): no `state`, the lifecycle is in `status`.
  const legacy = mapReport({ ...base, state: undefined, status: "expired" }, NOW);
  assert.equal(legacy.status, "expired", "the state ?? status fallback keeps an old server working");
});

test("zone_id: null stays \"No zone\" and is never read as zone 0 (REPORTS-VISIBILITY Z2)", () => {
  const base = { id: "Z-1", created_at: NOW / 1000 - 30, category: 1, state: "active" };

  // The server sends zone_id:null for a fix outside every bundled polygon. Number(null) is 0, so a
  // bare Number() read put those reports in "Zone 0 - Main Stage" and matched the zone-0 filter.
  const outside = mapReport({ ...base, zone_id: null }, NOW);
  assert.equal(outside.zoneId, null, "an out-of-zone report must not be attributed to zone 0");
  assert.equal(zoneLabel(outside.zoneId), "No zone");
  assert.deepEqual(visibleReports([outside], { zone: "0" }), [], "the zone-0 filter must not claim it");

  assert.equal(mapReport({ ...base, zone_id: 0 }, NOW).zoneId, 0, "zone 0 is a real zone and must survive");
  assert.equal(mapReport({ ...base, zone_id: "12" }, NOW).zoneId, 12, "a numeric string still maps");
  assert.equal(mapReport({ ...base, zone_id: "" }, NOW).zoneId, null, "an empty string is missing, not zone 0");
  assert.equal(mapReport({ ...base, zone_id: 99 }, NOW).zoneId, null, "outside 0..31 is not a zone");
  assert.equal(mapReport({ ...base }, NOW).zoneId, null, "an absent field is not zone 0 either");

  const zones = [outside, mapReport({ ...base, id: "Z-2", zone_id: 0 }, NOW)];
  assert.deepEqual(visibleReports(zones, { zone: "0" }).map((r) => r.id), ["Z-2"],
    "the zone filter keeps only the report that is really in that zone");
});

test("age_sec:null falls back to the age derived from created_at, never \"0 s ago\"", () => {
  const row = mapReport({ id: "A-1", created_at: NOW / 1000 - 7200, category: 1, age_sec: null }, NOW);
  assert.equal(row.ageSec, 7200, "a null age_sec must not read as zero seconds");
  assert.equal(row.ageLabel, "2 hr ago");
  const sent = mapReport({ id: "A-2", created_at: NOW / 1000 - 7200, category: 1, age_sec: 90 }, NOW);
  assert.equal(sent.ageSec, 90, "a server-supplied age still wins");
});

test("reportCounts buckets expired separately and never counts it as confirmed", () => {
  const rows = [
    mapReport({ id: "e-1", category: 0, yes: 10, threshold: 10, state: "expired", status: "new" }, NOW),
    mapReport({ id: "e-2", category: 0, yes: 1, threshold: 10, state: "active", status: "new" }, NOW),
  ];
  const counts = reportCounts(rows);
  assert.equal(counts.expired, 1);
  assert.equal(counts.new, 1);
  assert.equal(counts.escalated, 0);
  assert.equal(counts.confirmed, 0, "a terminal report is not a live threshold signal");
});

test("locations stay distinct: opt-in coarse areas versus the phone's own fix", () => {
  assert.deepEqual(parseCoarseLatLon([43.96591234, 28.64231234]), { lat: 43.9659, lon: 28.6423 });
  assert.deepEqual(parseCoarseLatLon({ lat: "43.9659", lon: "28.6423" }), { lat: 43.9659, lon: 28.6423 });
  assert.deepEqual(parseCoarseLatLon("43.9659, 28.6423"), { lat: 43.9659, lon: 28.6423 });
  assert.equal(parseCoarseLatLon([999, 1]), null);
  assert.equal(parseCoarseLatLon("nonsense"), null);
  assert.equal(parseCoarseLatLon(null), null);

  const coarse = mapReport({ id: "c", coarse_latlon: [43.96591, 28.64231] }, NOW);
  assert.deepEqual(coarse.location, { lat: 43.9659, lon: 28.6423 });
  assert.equal(coarse.locationKind, "coarse");
  assert.match(coarse.locationLabel, /coarse, about 11 m/);

  const fix = mapReport({ id: "f", lat: "43.965850", lon: "28.643050" }, NOW);
  assert.equal(fix.locationKind, "fix");
  assert.equal(fix.locationLabel, "43.965850, 28.643050 (reported fix, 6 decimals)");

  const none = mapReport({ id: "n" }, NOW);
  assert.equal(none.location, null);
  assert.equal(none.locationKind, "none");

  // Explicit nulls are "no location", never a point at 0,0.
  assert.equal(parseCoarseLatLon([null, null]), null);
  assert.equal(parseCoarseLatLon({ lat: null, lon: null }), null);
  assert.equal(parseCoarseLatLon(["", ""]), null);
  const nullFix = mapReport({ id: "z", lat: null, lon: null }, NOW);
  assert.equal(nullFix.location, null);
  assert.equal(nullFix.locationKind, "none");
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

test("review filters combine search, status, category code and zone", () => {
  assert.deepEqual(visibleReports(reports, { query: "water" }).map((r) => r.id), ["R-2"]);
  assert.deepEqual(visibleReports(reports, { category: "7" }).map((r) => r.id), ["R-2"], "the category filter takes the LOW-6 code");
  assert.deepEqual(visibleReports(reports, { category: 1 }).map((r) => r.id), ["R-3"]);
  assert.deepEqual(visibleReports(reports, { zone: "0", zoneNames }).map((r) => r.id), ["R-1", "R-3"]);
  assert.deepEqual(visibleReports(reports, { query: "main stage", zoneNames }).map((r) => r.id), ["R-1", "R-3"]);
  assert.deepEqual(visibleReports(reports, { query: "medical emergency" }).map((r) => r.id), ["R-3"], "search matches the LOW-6 label");
  assert.deepEqual(visibleReports(reports, { status: "new" }).map((r) => r.id), ["R-3", "R-2"],
    "new is the desk state for a wire-active report");
  assert.deepEqual(visibleReports(reports, { status: "escalated" }).map((r) => r.id), ["R-1"],
    "escalated filters on its own state instead of hiding inside new");
  assert.equal(visibleReports(reports, { status: "all" }).length, 4);
});

test("the list is ordered by yes votes and then age, not by any severity", () => {
  const order = visibleReports(reports, {}).map((r) => r.id);
  assert.deepEqual(order, ["R-4", "R-1", "R-3", "R-2"], "26, 12, 4, 1 yes votes");
  const tie = [
    mapReport({ id: "old", created_at: NOW / 1000 - 900, category: 0, yes: 5 }, NOW),
    mapReport({ id: "new", created_at: NOW / 1000 - 60, category: 0, yes: 5 }, NOW),
  ].sort(byVotesThenAge);
  assert.deepEqual(tie.map((r) => r.id), ["new", "old"], "equal votes fall back to newest first");
  assert.equal(reports.find((r) => r.id === "R-1").wireStatus, "escalated");
  assert.equal(reports.find((r) => r.id === "R-1").status, "escalated", "escalated keeps its own desk state");
  assert.equal(reports.find((r) => r.id === "R-1").statusLabel, "Escalated");
  assert.equal(reports.find((r) => r.id === "R-4").status, "resolved");
});

test("status transitions are enumerated and never mutate the source list", () => {
  // Resolve and Dismiss are the only wire actions, and they are offered from every non-terminal
  // state - including escalated, which used to be flattened into `new` and lost its affordances.
  assert.equal(canTransition("new", "resolved"), true);
  assert.equal(canTransition("new", "dismissed"), true);
  assert.equal(canTransition("escalated", "resolved"), true);
  assert.equal(canTransition("escalated", "dismissed"), true);
  assert.equal(canTransition("resolved", "resolved"), false);
  assert.equal(canTransition("dismissed", "dismissed"), false);
  assert.equal(canTransition("new", "ack"), false, "ack is not a wire status any more");
  assert.deepEqual(reportActions(reports.find((r) => r.id === "R-1")).map((a) => a.status), ["resolved", "dismissed"]);
  assert.deepEqual(reportActions(reports.find((r) => r.id === "R-1")).map((a) => a.label), ["Resolve", "Dismiss"]);
  assert.deepEqual(reportActions(reports.find((r) => r.id === "R-2")).map((a) => a.status), ["resolved", "dismissed"]);
  assert.deepEqual(reportActions(reports.find((r) => r.id === "R-4")), [], "resolved is terminal: no un-resolve exists");

  const resolved = applyStatusTransition(reports, "R-1", "resolved", NOW);
  assert.equal(resolved.find((r) => r.id === "R-1").status, "resolved");
  assert.equal(resolved.find((r) => r.id === "R-1").statusLabel, "Resolved");
  assert.equal(reports.find((r) => r.id === "R-1").status, "escalated", "source list untouched");

  const dismissed = applyStatusTransition(reports, "R-2", "dismissed", NOW);
  assert.equal(dismissed.find((r) => r.id === "R-2").status, "dismissed");

  assert.throws(() => applyStatusTransition(reports, "R-1", "new", NOW), /Cannot move report R-1/);
  assert.throws(() => applyStatusTransition(reports, "R-1", "ack", NOW), /Unsupported report status|Cannot move/);
  assert.throws(() => applyStatusTransition(reports, "missing", "resolved", NOW), /not found/);
  assert.throws(() => applyStatusTransition(reports, "R-1", "archived", NOW), /Unsupported report status/);
});

test("every status the desk can emit is one the server accepts (no more invalid_status)", () => {
  // The organizer service answers PATCH /org/v1/reports/{id} with 400 invalid_status for anything
  // outside {resolved, dismissed} (server/org/server.mjs, frozen spellings). The desk used to send
  // {status:"ack"}, which 400'd, so Resolve - gated behind that ack - never unlocked and no
  // organizer could resolve a report at all (platform rehearsal, test/platform-e2e, UI-4/UI-5).
  // This test is the tripwire: a future action cannot reintroduce a status the server rejects.
  assert.deepEqual([...SERVER_ACCEPTED_STATUSES], ["resolved", "dismissed"], "the server's accepted set");

  const emitted = new Set();
  for (const from of STATUSES) {
    for (const to of TRANSITIONS[from] ?? []) emitted.add(to);
    for (const action of reportActions({ status: from, id: "R-x" })) emitted.add(action.status);
  }
  assert.deepEqual([...emitted].sort(), [...SERVER_ACCEPTED_STATUSES].sort(),
    "the desk can only emit statuses the server accepts, and it can emit all of them");

  for (const to of emitted) {
    assert.ok(SERVER_ACCEPTED_STATUSES.includes(to), `${to} must be inside the server's accepted set`);
    assert.ok(!STATUSES.includes("ack"), "ack is not a desk state");
    assert.equal(TRANSITIONS.ack, undefined, "there is no ack row to transition from");
    assert.equal(STATUS_LABELS.ack, undefined, "there is no Acknowledged label to render");
    assert.equal(STATUS_ACTION_LABELS.ack, undefined, "there is no Acknowledge button");
  }

  // Terminal states expose no action, so nothing can be sent for them at all.
  for (const terminal of TERMINAL_STATUSES) {
    assert.deepEqual(reportActions({ status: terminal, id: "R-x" }), [], `${terminal} is terminal`);
  }
  // Every non-terminal state offers exactly the accepted set, escalated included.
  for (const open of STATUSES.filter((status) => !TERMINAL_STATUSES.includes(status))) {
    assert.deepEqual(reportActions({ status: open, id: "R-x" }).map((a) => a.status), [...SERVER_ACCEPTED_STATUSES],
      `${open} offers Resolve and Dismiss`);
  }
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

  /**
   * [ANNOUNCE-COMPOSE-EXPIRY] REGRESSION: the composer used to accept up to 1440 minutes, but the
   * organizer service signs at most 21600 s (6 h) and used to shorten anything longer behind the
   * organizer's back — while the phone rejects a row whose TTL disagrees with its frame. The field is
   * capped at the ruled ceiling, so the choice the organizer sees is the one that gets signed.
   */
  assert.equal(MAX_EXPIRY_MINUTES, 360);
  const atCeiling = validateAnnouncement({ title: "ok", body: "x", expiresInMin: MAX_EXPIRY_MINUTES }, { now: NOW });
  assert.equal(atCeiling.ok, true, "the ruled ceiling itself must be publishable");
  assert.equal(atCeiling.payload.expires_ts, NOW / 1000 + MAX_EXPIRY_MINUTES * 60);
  const overCeiling = validateAnnouncement({ title: "ok", body: "x", expiresInMin: MAX_EXPIRY_MINUTES + 1 }, { now: NOW });
  assert.equal(overCeiling.ok, false, "an expiry past the 6 h ceiling must be refused before the POST");
  assert.match(overCeiling.errors.join(" "), /360 minutes or fewer/);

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
  // [ANNOUNCE-COMPOSE-EXPIRY] the row this tab just sent carries the message itself, so the
  // published list shows the body before the next poll replaces the row with the server copy.
  assert.equal(signed.body, "Use the north gate");
  assert.equal(signed.kind, "alert");
  assert.equal(signed.signatureLabel, "Signed");
  assert.equal(signed.priorityLabel, "Emergency");
  assert.match(signed.sigPreview, /^sig abababababababab\.\.\. \(128 hex chars\)$/);

  // The signature is the last 64 bytes of the frame, so a well-formed frame with no separate
  // `sig` field is still signed - and the detail says the browser did not re-verify it.
  const inFrame = describeSendResult({ id: "A-2", signed_frame_b64: signedFrameBase64() }, { now: NOW, request: { payload } });
  assert.equal(inFrame.signatureState, "signed");
  assert.match(inFrame.signatureDetail, /signature not re-verified in the browser/);

  const noFrame = describeSendResult({ id: "A-4" }, { now: NOW, request: { payload } });
  assert.equal(noFrame.signatureState, "unverified");
  assert.equal(noFrame.signatureLabel, "Signature unverified");

  const broken = describeSendResult({ id: "A-3", signed_frame_b64: "AAAA", sig: "zz" }, { now: NOW, request: { payload } });
  assert.equal(broken.signatureState, "malformed");
  assert.equal(broken.signatureLabel, "Signature invalid");
});

test("a POST response in the frozen frame_hex form is reported as signed", () => {
  const payload = { title: "Gate open", body: "Use the north gate", priority: 1, audience: { kind: "all" }, expires_ts: NOW / 1000 + 600 };
  const hexOnly = describeSendResult({
    id: "ann_9",
    kind: "alert",
    created_at: NOW / 1000,
    ttl_sec: 300,
    frame_hex: signedFrameHex(),
    verify: { ok: true, key_id: 1 },
  }, { now: NOW, request: { payload } });
  assert.equal(hexOnly.id, "ann_9");
  assert.equal(hexOnly.signatureState, "signed");
  assert.match(hexOnly.signatureDetail, /server verified the frame against org_keys.json/);
  assert.ok(hexOnly.frameBytes > 100);

  const unverifiedHex = describeSendResult({ id: "ann_10", frame_hex: signedFrameHex() }, { now: NOW, request: { payload } });
  assert.equal(unverifiedHex.signatureState, "signed", "the signature lives inside the frame");
  assert.match(unverifiedHex.signatureDetail, /signature not re-verified in the browser/);

  const malformedHex = describeSendResult({ id: "ann_11", frame_hex: "00ff" }, { now: NOW, request: { payload } });
  assert.equal(malformedHex.signatureState, "malformed");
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

test("an absent heat service is named as such, never dressed up as 'No data'", () => {
  // The shipped org stack answers GET /org/v1/heat with 503 heat_not_deployed: there is no HEAT
  // service behind ORG_HEAT_URL (enabling HEAT_GRID is the lead's call). The panel must say that,
  // rather than implying a snapshot is merely late or that the desk is offline.
  const notDeployed = { code: "heat_not_deployed", status: 503, message: "heat is not deployed" };
  const freshness = heatFreshness(null, NOW, notDeployed);
  assert.equal(freshness.available, false);
  assert.equal(freshness.reason, "not_deployed");
  assert.equal(freshness.error, notDeployed);
  assert.match(freshness.label, /not deployed/i);
  const badgeState = heatBadge(freshness, { state: "live" });
  assert.deepEqual([badgeState.tone, badgeState.label], ["unknown", "Not deployed"]);
  assert.match(badgeState.note, /estimated/, "it says nothing is estimated");

  // A deployed-but-silent uplink keeps a different word, so the operator can tell them apart.
  const timedOut = heatFreshness(null, NOW, { code: "heatmap_unavailable", status: 503 });
  assert.equal(timedOut.reason, "unavailable");
  assert.equal(heatBadge(timedOut, { state: "live" }).label, "Unavailable");

  // heatRows threads the error through, so the chip and the rows cannot disagree.
  const rows = heatRows(null, null, NOW, notDeployed);
  assert.equal(rows.freshness.reason, "not_deployed");
  assert.equal(rows.rows.length, 0, "no zone row is invented for a service that is not there");

  // Without an error the older wording stays: absent data is still absent data.
  assert.equal(heatFreshness(null, NOW).reason, "no_snapshot");
});

/** Same frame as the base64 helper, as the frozen `frame_hex` string. */
function signedFrameHex(options = {}) {
  return [...decodeFrame(signedFrameBase64(options))].map((b) => b.toString(16).padStart(2, "0")).join("");
}

test("a frame is accepted in the frozen hex form and in base64", () => {
  const hex = signedFrameHex();
  assert.match(hex, /^[0-9a-f]+$/);
  assert.equal(inspectSignedFrame(hex).state, "structure_ok");
  assert.equal(inspectSignedFrame(signedFrameBase64()).state, "structure_ok");
  assert.equal(inspectSignedFrame("zz-not-a-frame").state, "malformed");
});

test("announcement history rows show the signed artifact, never an invented state", () => {
  const hex = signedFrameHex();
  const row = mapAnnouncement({
    id: "ann_0001",
    kind: "alert",
    key_id: 1,
    created_at: NOW / 1000 - 120,
    ttl_sec: 300,
    frame_hex: hex,
    text: "Water point closed at Main Stage",
    priority: 1,
    audience: { kind: "zones", zone_ids: [0] },
  }, NOW);
  assert.equal(row.id, "ann_0001");
  assert.equal(row.origin, "server");
  assert.equal(row.title, "Water point closed at Main Stage");
  assert.equal(row.signatureState, "signed");
  assert.equal(row.keyId, 1);
  assert.equal(row.sentLabel, formatClock(NOW - 120000));
  assert.equal(row.expiresTs, (NOW / 1000 - 120 + 300) * 1000);

  const serverVerified = mapAnnouncement({ msg_id: "ab12", created_at: NOW / 1000, frame_hex: hex, verify: { ok: true } }, NOW);
  assert.equal(serverVerified.id, "ab12");
  assert.match(serverVerified.signatureDetail, /server verified the frame against org_keys.json/);

  const broken = mapAnnouncement({ id: "ann_bad", created_at: NOW / 1000, frame_hex: "00ff" }, NOW);
  assert.equal(broken.signatureState, "malformed");
  assert.equal(mapAnnouncement({}, NOW), null);

  const stage = mapAnnouncement({ id: "ann_stage", kind: "stage_update", created_at: NOW / 1000, frame_hex: hex, stage: { stage: "Main", act: "Signal Coast" } }, NOW);
  assert.equal(stage.title, "Main - Signal Coast");
  assert.equal(stage.priorityLabel, "Priority not reported");
  assert.equal(stage.audienceLabel, "Audience not reported");
});

test("the desk shows the text the service signed, and the badge follows the server's own check", () => {
  const hex = signedFrameHex();
  const row = mapAnnouncement({
    id: "ann_text",
    kind: "alert",
    key_id: 1,
    created_at: NOW / 1000,
    ttl_sec: 1800,
    frame_hex: hex,
    title: "Water point moved",
    body: "Zone 7, behind the bar",
    text: "Water point moved\nZone 7, behind the bar",
    verify: { ok: true, key_id: 1 },
  }, NOW);
  assert.equal(row.title, "Water point moved");
  assert.equal(row.body, "Water point moved\nZone 7, behind the bar");
  assert.equal(row.signatureState, "signed");
  assert.match(row.signatureDetail, /the server verified the frame against org_keys.json/);

  // no server verdict: a structurally valid frame is still "signed", as before
  const structural = mapAnnouncement({ id: "ann_structural", kind: "alert", created_at: NOW / 1000, frame_hex: hex, title: "structural" }, NOW);
  assert.equal(structural.signatureState, "signed");
  assert.doesNotMatch(structural.signatureDetail, /the server/);

  // a frame the server could NOT verify is never presented as Signed
  const rejected = mapAnnouncement({
    id: "ann_rejected", kind: "alert", created_at: NOW / 1000, frame_hex: hex,
    title: "Legacy row", text: null, verify: { ok: false, reason: "signature" },
  }, NOW);
  assert.equal(rejected.title, "Legacy row");
  assert.equal(rejected.signatureState, "unverified");
  assert.equal(rejected.signatureLabel, "Signature unverified");
  assert.match(rejected.signatureDetail, /the server could not verify it \(signature\)/);

  // the same rule applies to the POST response
  const request = { payload: { title: "t", body: "b", priority: 0 } };
  assert.equal(describeSendResult({ id: "ann_sent", frame_hex: hex, verify: { ok: false, reason: "signature" } }, { now: NOW, request }).signatureState, "unverified");
  assert.equal(describeSendResult({ id: "ann_sent2", frame_hex: hex, verify: { ok: true, key_id: 1 } }, { now: NOW, request }).signatureState, "signed");
  assert.equal(describeSendResult({ id: "ann_sent3", frame_hex: hex }, { now: NOW, request }).signatureState, "signed");
});

test("the history list merges the server copy with what this tab just sent", () => {
  const remote = [
    { id: "ann_1", origin: "server", sentTs: NOW - 5000, title: "older", signatureState: "signed" },
    { id: "ann_2", origin: "server", sentTs: NOW - 1000, title: "newer from server", signatureState: "signed" },
  ];
  const local = [
    { id: "ann_2", origin: "local", sentTs: NOW - 2000, title: "same id, local copy", signatureState: "signed" },
    { id: "ann_3", origin: "local", sentTs: NOW, title: "just sent", signatureState: "signed" },
  ];
  const merged = mergeAnnouncements(remote, local);
  assert.deepEqual(merged.map((r) => r.id), ["ann_3", "ann_2", "ann_1"]);
  assert.equal(merged[1].origin, "server", "the server copy wins on id collisions");
  assert.equal(mergeAnnouncements(remote, local, { limit: 1 }).length, 1);
  assert.deepEqual(mergeAnnouncements(null, null), []);
});

test("frame_hex_invalid and 405 Allow are reported precisely", () => {
  const frameFault = mapError(400, { error: "frame_hex_invalid" });
  assert.equal(frameFault.frameFault, true);
  assert.equal(frameFault.retryable, false);
  assert.match(frameFault.message, /lowercase hex|wrong length/);
  assert.equal(mapError(400, { error: "invalid_title" }).frameFault, false);

  const wrongMethod = mapError(405, { error: "method_not_allowed" }, { allow: "GET, POST, OPTIONS" });
  assert.equal(wrongMethod.status, 405);
  assert.equal(wrongMethod.allow, "GET, POST, OPTIONS");
  assert.match(wrongMethod.message, /It allows: GET, POST, OPTIONS/);
  assert.match(mapError(405, { error: "method_not_allowed" }).message, /does not allow that method/);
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
