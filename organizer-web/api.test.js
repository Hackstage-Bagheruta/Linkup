import test from "node:test";
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { fileURLToPath } from "node:url";

import { ApiError, createOrgApi, fetchDeskSnapshot, snapshotError } from "./api.js";
import { createPoller } from "./poll.js";

const NOW = 1_797_100_000_000;

/** Minimal fetch double: records every call and answers from a route table. */
function fakeFetch(responder) {
  const calls = [];
  const impl = async (url, init = {}) => {
    const call = { url, method: init.method ?? "GET", headers: init.headers ?? {}, body: init.body };
    calls.push(call);
    const answer = await responder(call);
    if (answer instanceof Error) throw answer;
    const { status = 200, json = null, text = null, headers = {} } = answer;
    return {
      ok: status >= 200 && status < 300,
      status,
      headers: { get: (name) => headers[name] ?? headers[name.toLowerCase()] ?? null },
      async text() {
        if (text !== null) return text;
        return json === null ? "" : JSON.stringify(json);
      },
      async json() {
        return json;
      },
    };
  };
  impl.calls = calls;
  return impl;
}

const okJson = (json) => ({ status: 200, json });

function apiWith(responder, overrides = {}) {
  const fetchImpl = fakeFetch(responder);
  const api = createOrgApi({ fetchImpl, now: () => NOW, ...overrides });
  return { api, fetchImpl };
}

const session = { token: "tk_live_abc", role: "organizer", expires_ts: NOW / 1000 + 3600 };

test("sign-in posts credentials once, keeps the token in memory and never in a URL", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/org/v1/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/org/v1/reports")) return okJson([]);
    return okJson(null);
  });

  const started = await api.login({ user: "ops", password: "hunter2" });
  assert.equal(started.token, session.token);
  assert.equal(started.role, "organizer");
  assert.equal(api.hasSession(), true);

  const [loginCall] = fetchImpl.calls;
  assert.equal(loginCall.url, "/org/v1/session");
  assert.equal(loginCall.headers.Authorization, undefined, "the session call carries no bearer");
  assert.deepEqual(JSON.parse(loginCall.body), { user: "ops", pass: "hunter2" });

  await api.reports();
  const reportsCall = fetchImpl.calls.at(-1);
  assert.equal(reportsCall.headers.Authorization, `Bearer ${session.token}`);
  assert.ok(!reportsCall.url.includes(session.token), "the token never rides in a query string");
  const passwordCalls = fetchImpl.calls.filter((c) => String(c.body ?? "").includes("hunter2"));
  assert.deepEqual(passwordCalls.map((c) => c.url), ["/org/v1/session"], "the password only ever reaches /session");
});

test("reports map the DTO list and only send active filters", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/org/v1/session") && call.method === "POST") return okJson(session);
    return okJson([
      { id: "R-1", created_ts: NOW / 1000 - 30, category: "crowd", severity: 2, zone_id: 0, note: "crowd", status: "new", source: "phone" },
      { id: "R-2", created_ts: NOW / 1000 - 300, category: "medical", severity: 3, zone_id: 3, note: "aid", status: "escalated", source: "phone" },
    ]);
  });
  await api.login({ user: "ops", password: "x" });
  const reports = await api.reports({ status: "new", category: "all", zone: 0, since: null });
  assert.deepEqual(reports.map((r) => r.id), ["R-1", "R-2"]);
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.url, "/org/v1/reports?status=new&zone=0");
  assert.equal(reports[0].ageLabel, "30 s ago");
});

test("the server's aggregate counts ride on the array and into the desk snapshot", async () => {
  const rows = [{ id: "R-1", category: 1, state: "escalated", status: "new", created_at: NOW / 1000 - 30 }];
  const counts = { total: 1, active: 0, escalated: 1, resolved: 0, expired: 0 };
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/reports")) return okJson({ reports: rows, counts, generated_at: NOW / 1000 });
    if (call.url.includes("/heat")) return okJson({ zones: [] });
    if (call.url.includes("/venues")) return okJson({ pois: [], features: [] });
    if (call.url.includes("/announcements")) return okJson({ announcements: [] });
    return okJson(null);
  });
  await api.login({ user: "ops", password: "x" });
  const reports = await api.reports();
  assert.equal(reports.length, 1, "the caller still gets the plain report array");
  assert.equal(reports.serverCounts.escalated, 1, "the server's own escalated count is available");
  assert.deepEqual(Object.keys(reports), ["0"], "the counts are not an array element");
  const snapshot = await fetchDeskSnapshot(api);
  assert.equal(snapshot.reportCounts.escalated, 1, "the desk snapshot carries counts.escalated");
});

test("a 401 clears the session, notifies the desk and blocks further calls", async () => {
  let notified = null;
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return { status: 401, json: { error: "unauthorized" } };
  }, { onUnauthorized: (mapped) => { notified = mapped; } });

  await api.login({ user: "ops", password: "x" });
  const error = await api.reports().then(() => null, (err) => err);
  assert.ok(error instanceof ApiError);
  assert.equal(error.status, 401);
  assert.equal(error.authExpired, true);
  assert.match(error.message, /Sign in again/);
  assert.equal(notified.code, "unauthorized");
  assert.equal(api.session(), null);

  const callsBefore = fetchImpl.calls.length;
  const blocked = await api.reports().then(() => null, (err) => err);
  assert.equal(blocked.code, "unauthorized");
  assert.equal(fetchImpl.calls.length, callsBefore, "no request leaves the browser without a token");
});

test("server error codes become retryable or terminal desk messages", async () => {
  const responder = (status, json) => (call) => (call.url.endsWith("/session") && call.method === "POST" ? okJson(session) : { status, json });

  const { api: invalid } = apiWith(responder(400, { error: "invalid_title" }));
  await invalid.login({ user: "ops", password: "x" });
  const invalidError = await invalid.sendAnnouncement({ title: "x" }).then(() => null, (err) => err);
  assert.equal(invalidError.code, "invalid_title");
  assert.equal(invalidError.retryable, false);
  assert.match(invalidError.message, /invalid_title/);

  const { api: forbidden } = apiWith(responder(403, { error: "forbidden" }));
  await forbidden.login({ user: "ops", password: "x" });
  const forbiddenError = await forbidden.reports().then(() => null, (err) => err);
  assert.match(forbiddenError.message, /role/);

  const { api: limited } = apiWith(responder(429, { error: "rate_limited" }));
  await limited.login({ user: "ops", password: "x" });
  const limitedError = await limited.reports().then(() => null, (err) => err);
  assert.equal(limitedError.retryable, true);
  assert.match(limitedError.message, /Rate limit/);

  const { api: offline } = apiWith(() => new TypeError("fetch failed"));
  const offlineError = await offline.login({ user: "ops", password: "x" }).then(() => null, (err) => err);
  assert.equal(offlineError.status, 0);
  assert.equal(offlineError.code, "network");
  assert.equal(offlineError.retryable, true);
  assert.match(offlineError.message, /No connection/);
});

test("report status updates validate the transition before touching the network", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return okJson({ ok: true });
  });
  await api.login({ user: "ops", password: "x" });
  const reports = [
    { id: "R-1", status: "new", createdTs: NOW, category: "crowd", categoryLabel: "Crowd", statusLabel: "New" },
  ];

  const callsBefore = fetchImpl.calls.length;
  // ack was never a wire status: the server answered {status:"ack"} with 400 invalid_status, so
  // the desk must refuse to send it at all (this is the regression that blocked every resolve).
  await assert.rejects(() => api.setReportStatus(reports, "R-1", "ack"), /Unsupported report status/);
  await assert.rejects(() => api.setReportStatus(reports, "R-1", "new"), /Cannot move report R-1/);
  assert.equal(fetchImpl.calls.length, callsBefore, "an impossible transition never leaves the browser");

  const next = await api.setReportStatus(reports, "R-1", "resolved");
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.method, "PATCH");
  assert.equal(call.url, "/org/v1/reports/R-1");
  assert.deepEqual(JSON.parse(call.body), { status: "resolved" });
  assert.equal(next[0].status, "resolved");
  assert.equal(reports[0].status, "new");

  // the same for an escalated report: resolve and dismiss are both offered and both accepted
  const escalated = [{ id: "R-2", status: "escalated", createdTs: NOW }];
  const dismissed = await api.setReportStatus(escalated, "R-2", "dismissed");
  assert.deepEqual(JSON.parse(fetchImpl.calls.at(-1).body), { status: "dismissed" });
  assert.equal(dismissed[0].status, "dismissed");
});

test("heat, venues and POI writes use the contract paths", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.endsWith("/org/v1/heat")) return okJson({ snapshot_at: NOW / 1000 - 20, ttl_sec: 90, zones: [{ zone_id: 0, level: 4, reporters: 9 }], frame_hex: "beef" });
    if (call.url.endsWith("/org/v1/venues")) return okJson({ pois: [{ id: "water", name: "Water North", kind: "water", status: "open" }] });
    return okJson({ ok: true });
  });
  await api.login({ user: "ops", password: "x" });

  const heat = await api.heat();
  assert.equal(heat.zones[0].levelLabel, undefined, "level labels belong to the view layer");
  assert.equal(heat.zones[0].level, 4);

  const venues = await api.venues();
  assert.equal(venues.pois[0].id, "water");

  const pois = await api.setPoiStatus(venues.pois, "water", "closed");
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.method, "PATCH");
  assert.equal(call.url, "/org/v1/pois/water");
  assert.deepEqual(JSON.parse(call.body), { status: "closed" });
  assert.equal(pois[0].status, "closed");
  assert.equal(venues.pois[0].status, "open");
  await assert.rejects(() => api.setPoiStatus(venues.pois, "water", "nope"), /Unsupported POI status/);
});

test("announcements send the exact contract payload and require a confirmation", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.endsWith("/org/v1/announcements")) return okJson({ id: "A-1", signed_frame_b64: "AAAA", sig: "ab".repeat(64) });
    return okJson({});
  });
  await api.login({ user: "ops", password: "x" });
  const payload = { title: "Gate update", body: "Use the north gate", priority: 1, audience: { kind: "zones", zone_ids: [0, 4] }, expires_ts: NOW / 1000 + 600 };
  const response = await api.sendAnnouncement(payload);
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.method, "POST");
  assert.equal(call.url, "/org/v1/announcements");
  assert.deepEqual(JSON.parse(call.body), payload);
  assert.equal(response.id, "A-1");

  const { api: silent } = apiWith((callB) => (callB.url.endsWith("/session") ? okJson(session) : okJson({ ok: true })));
  await silent.login({ user: "ops", password: "x" });
  const unconfirmed = await silent.sendAnnouncement(payload).then(() => null, (err) => err);
  assert.equal(unconfirmed.code, "bad_announcement_response");
});

/**
 * ORG-DESK-ANNOUNCE-TEXT: GET /org/v1/announcements rows must survive the trip from HTTP into the desk
 * list. A legacy row carries `title`/`body` NULL and the words in the frame text the server verified;
 * the desk must render that text instead of "alert announcement".
 */
test("announcement history keeps the text and the server's verification verdict", async () => {
  const frameHex = "01030000000000112233445566778899" + "00000000" + "0708" + "ffffffffffffffff" + "0003" + "0101" + "00".repeat(64);
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session")) return okJson(session);
    if (call.url.includes("/announcements")) {
      return okJson({
        announcements: [
          {
            id: "2ade93b8bb642440", msg_id: "2ade93b8bb642440", kind: "alert", key_id: 1,
            created_at: NOW / 1000 - 600, ttl_sec: 1800, expires_ts: NOW / 1000 + 1200,
            title: null, body: null, priority: 0, audience: { kind: "all", zone_ids: [] },
            text: "Water point at the Nibiru main gate is out of order - use the Garden Stage bar.",
            text_source: "frame", frame_hex: frameHex, verify: { ok: true, key_id: 1, checked: "org_pk" },
          },
        ],
      });
    }
    return okJson(null);
  });
  await api.login({ user: "ops", password: "x" });
  const rows = await api.announcements();
  assert.equal(rows.length, 1);
  assert.match(rows[0].title, /Water point at the Nibiru main gate/,
    "the published list must show the announcement, not the word \"alert\"");
  assert.equal(rows[0].textSource, "frame");
  assert.equal(rows[0].keyId, 1);
  assert.match(rows[0].signatureDetail, /server verified the frame against org_keys.json/);
});

test("sign-out revokes the server session and always drops the local token", async () => {
  const { api, fetchImpl } = apiWith((call) => (call.url.endsWith("/session") && call.method === "POST" ? okJson(session) : okJson({ ok: true })));
  await api.login({ user: "ops", password: "x" });
  const result = await api.logout();
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.method, "DELETE");
  assert.equal(call.url, "/org/v1/session");
  assert.equal(call.headers.Authorization, `Bearer ${session.token}`);
  assert.deepEqual(result, { revoked: true });
  assert.equal(api.hasSession(), false);
});

test("a failed revocation still signs the operator out locally", async () => {
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return { status: 500, json: { error: "internal" } };
  });
  await api.login({ user: "ops", password: "x" });
  await api.logout();
  assert.equal(api.session(), null);
});

test("session restore respects expiry and survives a reload", () => {
  const { api } = apiWith(() => okJson(null));
  assert.equal(api.restore({ token: "", role: "lead" }), null);
  assert.equal(api.restore({ token: "tk", role: "lead", expiresTs: (NOW - 1000) / 1000 }), null);
  const restored = api.restore({ token: "tk", role: "lead", expiresTs: (NOW + 60000) / 1000, user: "ops" });
  assert.equal(restored.role, "lead");
  assert.equal(api.hasSession(), true);
});

test("an API base override is prefixed once and keeps the /org/v1 path", async () => {
  const { api, fetchImpl } = apiWith(() => okJson([]), { baseUrl: "https://desk.example.test/" });
  api.restore({ token: "tk" });
  await api.reports();
  assert.equal(fetchImpl.calls.at(-1).url, "https://desk.example.test/org/v1/reports");
  assert.equal(api.apiBase, "https://desk.example.test/org/v1");
});

test("one desk snapshot keeps the endpoints that answered and reports the ones that did not", async () => {
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/reports")) return okJson([{ id: "R-1", created_ts: NOW / 1000, category: "crowd", status: "new" }]);
    if (call.url.includes("/heat")) return { status: 500, json: { error: "internal" } };
    return okJson({ pois: [] });
  });
  await api.login({ user: "ops", password: "x" });
  const snapshot = await fetchDeskSnapshot(api);
  // A panel that failed is reported, not fatal: reports answered, so the refresh counts (ORG-DESK-OFFLINE).
  assert.equal(snapshot.ok, true);
  assert.equal(snapshot.degraded, true);
  assert.deepEqual(snapshot.failedFeeds, ["heat"]);
  assert.equal(snapshot.reports.length, 1, "a partial failure keeps what did arrive");
  assert.equal(snapshot.heat, null);
  assert.equal(snapshot.errors.length, 1);
  assert.equal(snapshot.errors[0].status, 500);
  // The same failure, addressable on its own: the heat panel reads this field, and it is the same
  // error the generic lists carry (one failure, not two).
  assert.equal(snapshot.heatError, snapshot.errors[0], "heatError is the same object, not a copy");

  const { api: healthy } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/reports")) return okJson([]);
    if (call.url.includes("/heat")) return okJson({ snapshot_at: NOW / 1000, ttl_sec: 90, zones: [] });
    return okJson({ pois: [] });
  });
  await healthy.login({ user: "ops", password: "x" });
  assert.equal((await fetchDeskSnapshot(healthy)).ok, true);
});

test("a heat 503 is a deployment fact, not a desk-wide outage", async () => {
  // The shipped org stack has no heat service behind ORG_HEAT_URL (HEAT_GRID stays off until an
  // operator deploys it). That must not put the whole desk into a failing state, and it must not be
  // swallowed either: it is reported as heatError and the heat panel names it.
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/reports")) return okJson([{ id: "R-1", created_ts: NOW / 1000, category: "crowd", status: "new" }]);
    if (call.url.includes("/heat")) {
      return {
        status: 503,
        json: {
          error: "heat_not_deployed",
          deployed: false,
          reason: "not_deployed:ECONNREFUSED",
          base_url: "http://127.0.0.1:8787",
        },
      };
    }
    return okJson({ pois: [], announcements: [] });
  });
  await api.login({ user: "ops", password: "x" });
  const snapshot = await fetchDeskSnapshot(api);
  assert.equal(snapshot.ok, true, "reports and venues answer: the desk is syncing");
  assert.equal(snapshot.errors.length, 1, "heat is a degraded panel, listed like any other failing feed");
  assert.deepEqual(snapshot.failedFeeds, ["heat"]);
  assert.equal(snapshot.degraded, true);
  assert.equal(snapshot.heat, null);
  assert.equal(snapshotError(snapshot), null, "a degraded panel is not a failed refresh");
  // The distinction that is heat-specific, and the one the desk wording depends on: this 503 says
  // "no heat service on this origin", which is a deployment fact, not "deployed and unwell".
  assert.equal(snapshot.heatError.code, "heat_not_deployed");
  assert.equal(snapshot.heatError.status, 503);
  assert.equal(snapshot.reports.length, 1);
});

test("the desk speaks only the frozen route set", async () => {
  const FROZEN = [
    "POST /org/v1/session",
    "DELETE /org/v1/session",
    "GET /org/v1/reports",
    "PATCH /org/v1/reports/{id}",
    "GET /org/v1/announcements",
    "POST /org/v1/announcements",
    "GET /org/v1/heat",
    "GET /org/v1/venues",
    "PATCH /org/v1/pois/{id}",
  ];
  const seen = new Set();
  const { api } = apiWith((call) => {
    const path = call.url.replace(/^.*\/org\/v1/, "/org/v1").split("?")[0].replace(/\/(reports|pois)\/[^/]+$/, "/$1/{id}");
    seen.add(`${call.method} ${path}`);
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    if (call.url.includes("/reports")) return okJson([]);
    if (call.url.includes("/heat")) return okJson({ snapshot_at: NOW / 1000, ttl_sec: 90, zones: [] });
    if (call.url.includes("/venues")) return okJson({ pois: [] });
    if (call.url.includes("/announcements")) return call.method === "POST" ? okJson({ id: "ann_new", signed_frame_b64: "AAAA", sig: "ab".repeat(64) }) : okJson([]);
    return okJson({ ok: true });
  });
  await api.login({ user: "ops", password: "x" });
  await api.reports();
  await api.heat();
  await api.venues();
  await api.announcements();
  await api.setReportStatus([{ id: "R-1", status: "new" }], "R-1", "resolved");
  await api.setPoiStatus([{ id: "water-north", status: "open" }], "water-north", "busy");
  await api.sendAnnouncement({ title: "t", body: "b", priority: 0, audience: { kind: "all" }, expires_ts: NOW / 1000 + 60 });
  await api.logout();

  assert.deepEqual([...seen].sort(), [...FROZEN].sort(), "every call maps to a frozen route and none is missing");

  // Nothing the old, unfrozen backend used may appear anywhere in the browser modules.
  for (const file of ["api.js", "domain.js", "poll.js", "app.js"]) {
    const source = await readFile(new URL(`./${file}`, import.meta.url), "utf8");
    for (const banned of ["/org/v1/login", "/org/v1/logout", "/org/v1/heatmap", "/org/v1/health", "/org/v1/users"]) {
      assert.ok(!source.includes(banned), `${file} must not call the unfrozen route ${banned}`);
    }
    assert.ok(!/\baction:\s*["'](resolve|dismiss)/.test(source), `${file} must use {status}, not the old {action}`);
  }
});

test("announcement history is fetched from the frozen GET and mapped to desk rows", async () => {
  const { api, fetchImpl } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return okJson({
      announcements: [
        { id: "ann_1", kind: "alert", key_id: 1, created_at: NOW / 1000 - 60, ttl_sec: 300, frame_hex: "0103", text: "Gate open" },
      ],
    });
  });
  await api.login({ user: "ops", password: "x" });
  const history = await api.announcements({ since: NOW / 1000 - 3600 });
  const call = fetchImpl.calls.at(-1);
  assert.equal(call.method, "GET");
  assert.equal(call.url, `/org/v1/announcements?since=${NOW / 1000 - 3600}`);
  assert.equal(history.length, 1);
  assert.equal(history[0].id, "ann_1");
  assert.equal(history[0].title, "Gate open");
  assert.equal(history[0].signatureState, "malformed", "a 4-hex-digit stub frame is not silently called signed");

  const { api: list } = apiWith((call) => (call.url.endsWith("/session") ? okJson(session) : okJson([{ id: "ann_2", created_at: NOW / 1000, text: "bare array" }])));
  await list.login({ user: "ops", password: "x" });
  assert.equal((await list.announcements())[0].id, "ann_2");
});

test("a 405 keeps the Allow header so a route mismatch is visible", async () => {
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return { status: 405, json: { error: "method_not_allowed" }, headers: { Allow: "GET, POST, OPTIONS" } };
  });
  await api.login({ user: "ops", password: "x" });
  const error = await api.announcements().then(() => null, (err) => err);
  assert.equal(error.status, 405);
  assert.equal(error.allow, "GET, POST, OPTIONS");
  assert.match(error.message, /It allows: GET, POST, OPTIONS/);
});

test("a rejected frame is reported as a frame fault, not a generic failure", async () => {
  const { api } = apiWith((call) => {
    if (call.url.endsWith("/session") && call.method === "POST") return okJson(session);
    return { status: 400, json: { error: "frame_hex_invalid" } };
  });
  await api.login({ user: "ops", password: "x" });
  const error = await api.sendAnnouncement({ title: "t", body: "b" }).then(() => null, (err) => err);
  assert.equal(error.frameFault, true);
  assert.match(error.message, /frame_hex_invalid/);
});

test("the desk ships no mock data layer", async () => {
  const here = fileURLToPath(new URL(".", import.meta.url));
  const appSource = await readFile(new URL("./app.js", import.meta.url), "utf8");
  const htmlSource = await readFile(new URL("./index.html", import.meta.url), "utf8");
  assert.ok(!/mock-service\.js/.test(appSource), "app.js must not import the prototype mock service");
  assert.ok(!/mock-service\.js/.test(htmlSource));
  assert.ok(!here.includes("organizer-web/src"), "sanity: tests run from organizer-web/");
  assert.ok(/createOrgApi/.test(appSource), "app.js talks to the real client");
  assert.ok(!/localStorage/.test(appSource), "report state is never cached in localStorage");
});

// ORG-DESK-OFFLINE: a dead heat uplink used to fail the whole desk snapshot, so the poller never
// recorded a success and the chip sat on "Offline - no successful sync yet" with reports on screen.
const deskRoutes = ({ heat = () => okJson({ zones: [] }) } = {}) => (call) => {
  if (call.url.endsWith("/org/v1/session") && call.method === "POST") return okJson(session);
  if (call.url.includes("/heat")) return heat(call);
  if (call.url.includes("/reports")) return okJson({ reports: [{ id: "R-1", category: 1, status: "new", created_at: NOW / 1000 - 30 }], counts: { total: 1, active: 1 } });
  if (call.url.includes("/venues")) return okJson({ pois: [], features: [] });
  if (call.url.includes("/announcements")) return okJson({ announcements: [] });
  return okJson(null);
};

test("a 503 heatmap_unavailable degrades the heat panel and does NOT fail the desk refresh", async () => {
  const { api } = apiWith(deskRoutes({ heat: () => ({ status: 503, json: { error: "heatmap_unavailable", reason: "fetch failed" } }) }));
  await api.login({ user: "ops", password: "x" });

  const snapshot = await fetchDeskSnapshot(api);
  assert.equal(snapshot.ok, true, "reports answered, so the refresh succeeded");
  assert.equal(snapshot.degraded, true, "the desk still knows a panel is missing");
  assert.deepEqual(snapshot.failedFeeds, ["heat"]);
  assert.equal(snapshot.heat, null);
  assert.equal(snapshot.reports.length, 1, "the 19-row desk list still arrives");
  assert.equal(snapshot.feedErrors.heat.code, "heatmap_unavailable");
  assert.equal(snapshotError(snapshot), null, "nothing to throw: the desk is not offline");
});

test("reports failing is still a failed refresh, so the desk can say it is stale", async () => {
  const { api } = apiWith((call) => (call.url.includes("/reports") && !call.url.endsWith("/session")
    ? { status: 503, json: { error: "db_unavailable" } }
    : deskRoutes()(call)));
  await api.login({ user: "ops", password: "x" });

  const snapshot = await fetchDeskSnapshot(api);
  assert.equal(snapshot.ok, false);
  assert.deepEqual(snapshot.failedFeeds, ["reports"]);
  const error = snapshotError(snapshot);
  assert.ok(error instanceof ApiError, "the poller needs an Error to count a failure");
  assert.equal(error.code, "db_unavailable");
  assert.equal(snapshotError({ ok: true }), null);
});

test("the poller reaches live while only heat is down (banner no longer says 'no data received yet')", async () => {
  const { api } = apiWith(deskRoutes({ heat: () => ({ status: 503, json: { error: "heatmap_unavailable" } }) }));
  await api.login({ user: "ops", password: "x" });

  const statuses = [];
  let now = NOW;
  const poller = createPoller({
    run: async () => {
      const snapshot = await fetchDeskSnapshot(api);
      const failure = snapshotError(snapshot);
      if (failure) throw failure;
      return snapshot;
    },
    timers: { setTimeout: () => 1, clearTimeout: () => {} },
    now: () => now,
    random: () => 0.5,
    onStatus: (status) => statuses.push(status),
  });

  poller.start();
  for (let i = 0; i < 12; i += 1) await new Promise((resolve) => setImmediate(resolve));
  poller.stop();

  const live = statuses.find((status) => status.state === "live");
  assert.ok(live, `expected a live status, got ${statuses.map((s) => s.state).join(",")}`);
  assert.equal(live.stale, false, "no stale banner: the desk received its reports");
  assert.equal(live.lastSuccessTs, now);
  assert.equal(poller.failures, 0, "a degraded panel is not a failed poll");
});
