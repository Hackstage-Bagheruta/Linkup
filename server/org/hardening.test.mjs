/**
 * BUGHUNT-4 regression tests: the hostile-client findings on the organizer backend.
 *
 * Every test here failed on the pre-fix build (the exact request/response pair is quoted in
 * docs/audit/BUGHUNT-4-server-web.md). They use the real server on port 0, a temp DB and the
 * published SPEC demo key - no network beyond 127.0.0.1.
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import {
  HEAT_CONSTANTS,
  buildHeatmapFrame,
  keyFromSeed as heatKeyFromSeed,
} from '../../core/heatmap/heatmap.mjs';
import { buildReportFrame, buildVoteFrame } from '../../core/reports/report.mjs';
import { createOrgServer, enrollSignedBytes, ORG_CONSTANTS } from './server.mjs';

const DEMO_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const T0 = 1_797_100_000;
const ZONES_DOC = JSON.parse(fs.readFileSync(new URL('../../fixtures/map/heat_zones.json', import.meta.url), 'utf8'));
const ZONE_COUNT = ZONES_DOC.zone_count ?? (ZONES_DOC.zones ?? []).length;

const hex = (buf) => Buffer.from(buf).toString('hex');

/** A fresh install keypair: enrollment only asks for proof of possession. */
function makeDevice() {
  const { privateKey, publicKey } = crypto.generateKeyPairSync('ed25519');
  const pk = hex(publicKey.export({ format: 'der', type: 'spki' }).subarray(-32));
  return {
    pk,
    signEnroll(ts) {
      return hex(crypto.sign(null, enrollSignedBytes(ts, pk), privateKey));
    },
  };
}

function heatFrameHex(levels, { seedHex = DEMO_SEED, keyId = 1, snapshotAt = T0 } = {}) {
  const { privateKey, publicKey } = heatKeyFromSeed(seedHex);
  return hex(buildHeatmapFrame({
    keyId, privateKey, publicKey, msgId: crypto.randomBytes(8), snapshotAt, levels,
  }));
}

function reportFrame(seedHex, { category = 2, lat = 43.967, lon = 28.642, createdAt, msgIdHex }) {
  return hex(buildReportFrame({ seedHex, msgIdHex, createdAt, category, lat, lon }));
}

function voteFrame(seedHex, { reportIdHex, yes = true, createdAt, msgIdHex }) {
  return hex(buildVoteFrame({ seedHex, msgIdHex, createdAt, ttlSec: 600, reportIdHex, yes }));
}

async function boot(t, { heatBody = null, heatAllowUnverified = false, heatStatus = null, dbPath = ':memory:' } = {}) {
  let clock = T0;
  const app = createOrgServer({
    port: 0,
    dbPath,
    signingSeedHex: DEMO_SEED,
    deskToken: 'hardening-bootstrap-lead-token-0123456789',
    heatAllowUnverified,
    now: () => clock,
    log: () => {},
    heatProxy: {
      get: async () => ({
        ok: true,
        body: heatBody ?? {
          ok: true,
          frame_hex: heatFrameHex(Array.from({ length: ZONE_COUNT }, (_, i) => (i % 4) + 1)),
          snapshot_at: clock,
          ttl_sec: HEAT_CONSTANTS.ttlSec,
          zone_count: ZONE_COUNT,
        },
        cached: true,
      }),
      status: () => heatStatus ?? { baseUrl: 'http://10.0.0.9:8787', timeoutMs: 1500, ttlMs: 3000, hasCache: true, lastError: null },
      invalidate: () => {},
    },
  });
  const { port } = await app.start();
  t.after(() => {
    app.server.close();
    app.close();
  });
  const base = `http://127.0.0.1:${port}`;
  const call = async (method, path, { body, token } = {}) => {
    const res = await fetch(base + path, {
      method,
      headers: {
        ...(body === undefined ? {} : { 'content-type': 'application/json' }),
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await res.text();
    let json = null;
    try { json = text ? JSON.parse(text) : null; } catch { json = text; }
    return { status: res.status, json, headers: res.headers };
  };
  const enroll = async (device = makeDevice()) => {
    const res = await call('POST', '/device/v1/enroll', {
      body: { install_pubkey: device.pk, ts: clock, sig: device.signEnroll(clock) },
    });
    return { token: res.json?.token ?? null, status: res.status, json: res.json, device };
  };
  const loginAs = async (user, password) => call('POST', '/org/v1/session', { body: { user, pass: password } });
  const createUser = async (user, password, role = 'organizer') => call('POST', '/org/v1/users', {
    token: 'hardening-bootstrap-lead-token-0123456789',
    body: { username: user, password, role },
  });
  const advance = (sec) => { clock += sec; };
  return { app, base, call, enroll, loginAs, createUser, advance, nowSec: () => clock, leadToken: 'hardening-bootstrap-lead-token-0123456789' };
}

test('BUGHUNT-4: the organizer budget is per token, so one desk cannot 429 another', async (t) => {
  const ctx = await boot(t);
  for (const user of ['desk-a', 'desk-b']) {
    assert.equal((await ctx.createUser(user, 'organizer-password-1')).status, 204);
  }
  const a = (await ctx.loginAs('desk-a', 'organizer-password-1')).json.token;
  const b = (await ctx.loginAs('desk-b', 'organizer-password-1')).json.token;

  let aLimited = 0;
  for (let i = 0; i < ORG_CONSTANTS.orgRateLimitPerMin + 5; i += 1) {
    const res = await ctx.call('GET', '/org/v1/whoami', { token: a });
    if (res.status === 429) { aLimited += 1; }
  }
  assert.ok(aLimited > 0, 'the noisy token is rate limited at some point');
  // PRE-FIX: this answered 429 too, because the bucket was keyed by the constant 'org'.
  const untouched = await ctx.call('GET', '/org/v1/whoami', { token: b });
  assert.equal(untouched.status, 200, 'the quiet organizer token is unaffected');
  assert.equal(untouched.json.user, 'desk-b');
});

test('BUGHUNT-4: failed logins lock only the targeted account, never the whole staff', async (t) => {
  const ctx = await boot(t);
  assert.equal((await ctx.createUser('desk-a', 'organizer-password-1')).status, 204);
  assert.equal((await ctx.createUser('desk-b', 'organizer-password-1')).status, 204);

  for (let i = 0; i < 10; i += 1) {
    assert.equal((await ctx.loginAs('desk-a', `wrong-${i}`)).status, 401);
  }
  // PRE-FIX: both of these were 429 (one shared 'login' bucket incremented before the lookup).
  assert.equal((await ctx.loginAs('desk-a', 'organizer-password-1')).status, 429, 'the hammered account is locked');
  const other = await ctx.loginAs('desk-b', 'organizer-password-1');
  assert.equal(other.status, 200, 'a different account can still sign in');
  assert.match(other.json.token, /^[0-9a-f]{64}$/);
});

test('BUGHUNT-4: one device token cannot stuff votes with throwaway voter keys', async (t) => {
  const ctx = await boot(t);
  const reporter = await ctx.enroll();
  const msgId = crypto.randomBytes(8).toString('hex');
  const posted = await ctx.call('POST', '/device/v1/frames', {
    token: reporter.token,
    body: { frame: reportFrame(crypto.randomBytes(32).toString('hex'), { createdAt: ctx.nowSec(), msgIdHex: msgId }) },
  });
  assert.equal(posted.status, 200);

  const voter = await ctx.enroll();
  const first = await ctx.call('POST', '/device/v1/frames', {
    token: voter.token,
    body: { frame: voteFrame(crypto.randomBytes(32).toString('hex'), { reportIdHex: msgId, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
  });
  assert.equal(first.json.counted, true);
  assert.equal(first.json.yes, 1);

  // PRE-FIX: four more frames from DIFFERENT anonymous keys on the SAME install counted, and
  // category 2 (threshold 3) went 'escalated' after the third one.
  for (let i = 0; i < 4; i += 1) {
    const res = await ctx.call('POST', '/device/v1/frames', {
      token: voter.token,
      body: { frame: voteFrame(crypto.randomBytes(32).toString('hex'), { reportIdHex: msgId, createdAt: ctx.nowSec(), msgIdHex: crypto.randomBytes(8).toString('hex') }) },
    });
    assert.equal(res.status, 200, 'accepted over HTTP so phones stop retrying');
    assert.equal(res.json.counted, false, 'never counted twice from one device');
    assert.equal(res.json.yes, 1);
    assert.notEqual(res.json.status, 'escalated');
  }
});

test('BUGHUNT-4: new devices are budgeted, and one install keeps one live token', async (t) => {
  const ctx = await boot(t);
  const first = await ctx.enroll();
  assert.equal(first.status, 201);
  // Re-enrolling the same key rotates the token instead of stacking rows.
  const second = await ctx.enroll(first.device);
  assert.equal(second.status, 201);
  assert.notEqual(second.token, first.token);
  assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: first.token })).status, 401, 'the old token is gone');
  assert.equal((await ctx.call('GET', '/device/v1/reports/active', { token: second.token })).status, 200);

  // PRE-FIX: unlimited distinct keys were accepted (60k in 12 s), each leaving RAM state behind.
  // One new device (the first enroll) is already on the books, so the budget allows
  // maxNewDevicesPerHour - 1 more and then refuses.
  let rejectedAt = null;
  for (let i = 0; i < ORG_CONSTANTS.maxNewDevicesPerHour; i += 1) {
    const res = await ctx.enroll();
    if (res.status !== 201) { rejectedAt = i; break; }
  }
  assert.equal(rejectedAt, ORG_CONSTANTS.maxNewDevicesPerHour - 1, 'the budget is exact, not early');
  const over = await ctx.enroll();
  assert.equal(over.status, 429);
  assert.equal(over.json.error, 'enroll_budget_exhausted');
  // The window rolls.
  ctx.advance(3601);
  assert.equal((await ctx.enroll()).status, 201);
});

test('BUGHUNT-4: an unverifiable heat snapshot is refused, not re-signed as organizer data', async (t) => {
  const foreignSeed = crypto.randomBytes(32).toString('hex');
  const hostileBody = {
    ok: true,
    frame_hex: heatFrameHex(Array.from({ length: ZONE_COUNT }, () => 4), { seedHex: foreignSeed, keyId: 7 }),
    snapshot_at: T0,
    ttl_sec: 300,
    // A hostile uplink can add anything: this used to be spread into the desk response.
    injected_field: '<img src=x onerror=alert(1)>',
    verified: true,
  };
  const strict = await boot(t, { heatBody: hostileBody });
  const refused = await strict.call('GET', '/org/v1/heat', { token: strict.leadToken });
  assert.equal(refused.status, 503);
  assert.equal(refused.json.error, 'heat_upstream_unverified');
  assert.equal(refused.json.upstream_frame_verified, false);

  const allowed = await boot(t, { heatBody: hostileBody, heatAllowUnverified: true });
  const res = await allowed.call('GET', '/org/v1/heat', { token: allowed.leadToken });
  assert.equal(res.status, 200);
  assert.equal(res.json.resigned, true);
  assert.equal(res.json.upstream_frame_verified, false);
  assert.equal(res.json.injected_field, undefined, 'unknown upstream fields never reach the browser');

  // A genuinely signed snapshot (the normal case) still works and keeps its frame.
  const good = await boot(t);
  const ok = await good.call('GET', '/org/v1/heat', { token: good.leadToken });
  assert.equal(ok.status, 200);
  assert.equal(ok.json.upstream_frame_verified, true);
  assert.equal(ok.json.resigned, false);
  assert.equal(ok.json.zones.length, ZONE_COUNT);
});

test('BUGHUNT-4: /org/v1/health no longer publishes the upstream heat URL', async (t) => {
  const ctx = await boot(t);
  const health = await ctx.call('GET', '/org/v1/health');
  assert.equal(health.status, 200);
  assert.equal(health.json.heat.baseUrl, undefined);
  assert.equal(JSON.stringify(health.json).includes('10.0.0.9'), false, 'no internal host in an unauthenticated body');
  assert.equal(typeof health.json.heat.cached, 'boolean');
});

test('BUGHUNT-4: announcements refuse control characters and zones outside the venue', async (t) => {
  const ctx = await boot(t);
  const bell = await ctx.call('POST', '/org/v1/announcements', {
    token: ctx.leadToken,
    body: { kind: 'alert', text: 'bell\u0007nul\u0000text' },
  });
  assert.equal(bell.status, 400);
  assert.equal(bell.json.error, 'invalid_text');

  const stage = await ctx.call('POST', '/org/v1/announcements', {
    token: ctx.leadToken,
    body: { stage: 'Main\u001b[2J', act: 'Set' },
  });
  assert.equal(stage.status, 400);
  assert.equal(stage.json.error, 'invalid_stage');

  // PRE-FIX: zone_ids up to 63 were signed into a frame for a 32-zone venue.
  const zones = await ctx.call('POST', '/org/v1/announcements', {
    token: ctx.leadToken,
    body: { kind: 'alert', text: 'north gate', audience: { kind: 'zones', zone_ids: [0, 40] } },
  });
  assert.equal(zones.status, 400);
  assert.equal(zones.json.error, 'invalid_audience');

  const ok = await ctx.call('POST', '/org/v1/announcements', {
    token: ctx.leadToken,
    body: { kind: 'alert', text: 'north gate open', audience: { kind: 'zones', zone_ids: [0, ZONE_COUNT - 1] } },
  });
  assert.equal(ok.status, 201);
  assert.equal(typeof ok.json.frame_hex, 'string');
});

test('BUGHUNT-4: signing out needs a real organizer session', async (t) => {
  const ctx = await boot(t);
  const device = await ctx.enroll();
  // PRE-FIX: 204 for any string, which told a broken client it had ended a session.
  assert.equal((await ctx.call('DELETE', '/org/v1/session', { token: device.token })).status, 401);
  assert.equal((await ctx.call('DELETE', '/org/v1/session', { token: 'x'.repeat(40) })).status, 401);
  assert.equal((await ctx.call('DELETE', '/org/v1/session')).status, 401);

  assert.equal((await ctx.createUser('desk-a', 'organizer-password-1')).status, 204);
  const token = (await ctx.loginAs('desk-a', 'organizer-password-1')).json.token;
  assert.equal((await ctx.call('DELETE', '/org/v1/session', { token })).status, 204);
  assert.equal((await ctx.call('GET', '/org/v1/whoami', { token })).status, 401, 'the token is revoked');
});

test('BUGHUNT-4: an existing database from the previous build is migrated, not a crash loop', async (t) => {
  // A pre-fix `votes` table has no install_pk; CREATE TABLE IF NOT EXISTS will not add it, so the
  // schema/index alone makes the server fail to start ("no such column: install_pk").
  const { DatabaseSync } = await import('node:sqlite');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'bughunt4-db-'));
  const dbPath = path.join(dir, 'org.db');
  const old = new DatabaseSync(dbPath);
  old.exec(`CREATE TABLE votes (
    report_id TEXT NOT NULL, voter TEXT NOT NULL, yes INTEGER NOT NULL CHECK (yes IN (0,1)),
    created_at INTEGER NOT NULL, pending INTEGER NOT NULL DEFAULT 0, PRIMARY KEY (report_id, voter))`);
  old.exec('CREATE INDEX votes_report ON votes(report_id)');
  old.exec("INSERT INTO votes (report_id, voter, yes, created_at, pending) VALUES ('aa','bb',1,1,0)");
  old.close();

  const ctx = await boot(t, { dbPath });
  const health = await ctx.call('GET', '/org/v1/health');
  assert.equal(health.status, 200, JSON.stringify(health.json));
  const columns = ctx.app.db.prepare('PRAGMA table_info(votes)').all().map((c) => c.name);
  assert.ok(columns.includes('install_pk'), 'the migration added the column');
  // the existing row survived
  assert.equal(ctx.app.db.prepare('SELECT COUNT(*) AS n FROM votes').get().n, 1);
});

test("BUGHUNT-4: http timeouts are explicit, not Node's 300 s default", () => {
  const server = createOrgServer({
    port: 0,
    dbPath: ':memory:',
    signingSeedHex: DEMO_SEED,
    log: () => {},
    heatProxy: { get: async () => ({ ok: false, error: 'timeout' }), status: () => ({}) },
  });
  try {
    assert.equal(server.server.requestTimeout, ORG_CONSTANTS.requestTimeoutMs);
    assert.equal(server.server.headersTimeout, ORG_CONSTANTS.headersTimeoutMs);
    assert.equal(server.server.maxRequestsPerSocket, ORG_CONSTANTS.maxRequestsPerSocket);
  } finally {
    server.close();
  }
});
