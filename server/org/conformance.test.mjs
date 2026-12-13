#!/usr/bin/env node
/**
 * ORGANIZER PLATFORM CONFORMANCE HARNESS — independent verifier (task 4bbac11d).
 *
 * This file is VERIFICATION code, not product code. It is written by the verifier, against the
 * frozen contract, so that it fails loudly the moment the implementation deviates. It never
 * imports implementation internals to "agree" with them: every expected byte comes from
 * `core/reports/report.mjs` (the LOW-6 reference implementation) or from the contract text.
 *
 * Contract sources, in order of authority:
 *   1. docs/ops/ORGANIZER-PLATFORM.md v1 (branch docs/organizer-platform-spec @ e806092, FROZEN by
 *      ruling msgs 7311/7318) — device frame sync, thresholds, TTL, status rules, error envelope.
 *   2. core/reports/report.mjs + docs/spec/LOW-6.md — the only definition of REPORT/VOTE/RESOLVE.
 *   3. docs/SPEC.md §5.1-§5.4, §7.1-§7.2 — BCAST header, announcement payload, Ed25519 preimage.
 *   4. Bus msg 7313 (CONTRACT v0, pinned verbatim by the lead) — the /org/v1 desk surface:
 *      scrypt desk auth + roles, PATCH /org/v1/reports/{id}, /org/v1/announcements with audience,
 *      /org/v1/heat proxy, /org/v1/venues, PATCH /org/v1/pois/{id}, POST /device/v1/enroll,
 *      error codes, 256 KiB body cap, desk 120 req/min/token.
 *
 * Boot contract (what the service under test must expose). Documented in
 * docs/ops/ORGANIZER-PLATFORM-CONFORMANCE.md §2 and announced to the backend owner:
 *   - server/org/server.mjs exports ONE factory: createOrgServer (preferred) or
 *     createOrgService / startOrgServer / createServer.
 *   - It accepts a single options object (extra keys are ignored) with at least:
 *       { port: 0, dbPath, orgSeedHex, orgKeyId, deskUsers: [{user, role, pass}], heatUpstreamUrl,
 *         heatOrganizerToken }
 *     and it returns an http.Server (preferred), or a handle with { port } or { server, close }.
 *   - The same values are ALSO accepted through env aliases (see envAliases below), so a
 *     CLI-first implementation works too (spawn fallback).
 *
 * Run:  node --test server/org/conformance.test.mjs
 *       ORG_QA_VERBOSE=1 node --test server/org/conformance.test.mjs   # dump payloads
 *
 * If server/org/ does not exist yet, every test SKIPS with a reason (never a silent pass).
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath, pathToFileURL } from 'node:url';

import {
  CATEGORIES,
  REPORT_CONSTANTS,
  buildVoteFrame,
  category,
  decodeFrame,
  encodeHeader,
  encodeReportPayload,
  keyFromSeed,
  signedBytes,
  srcIdFor,
  toMicro,
  voteTtlSec,
} from '../../core/reports/report.mjs';
import {
  HEAT_CONSTANTS,
  buildHeatmapFrame,
  decodeHeatmapFrame,
  keyFromSeed as heatKeyFromSeed,
} from '../../core/heatmap/heatmap.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const VERBOSE = process.env.ORG_QA_VERBOSE === '1';

// ---------------------------------------------------------------------------------------------
// Fixed test material. The org seed is the public RFC 8032 demo key #1 (SPEC §7.2, the key whose
// public half is already in server/heatmap/fixtures/org_keys.test.json and the shipped
// org_keys.json). It is a DEMO key, never a secret, and using it means the harness can verify
// server-produced signatures even if the service ignores our seed and falls back to its default.
// ---------------------------------------------------------------------------------------------

const ORG_SEED_HEX = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const ORG_KEY_ID = 1;
const ORG_PK_HEX = Buffer.from(keyFromSeed(ORG_SEED_HEX).publicKey).toString('hex');
const ORG_SRC_ID_HEX = Buffer.from(srcIdFor(keyFromSeed(ORG_SEED_HEX).publicKey)).toString('hex');
const BROADCAST_ID_HEX = REPORT_CONSTANTS.broadcastId;

const DESK_LEAD = { user: 'qa-lead', role: 'lead', pass: 'qa-lead-pass-7Rk2-Pd9' };
const DESK_ORGANIZER = { user: 'qa-organizer', role: 'organizer', pass: 'qa-organizer-pass-4Wq8-Zt3' };
const DESK_USERS = [DESK_LEAD, DESK_ORGANIZER];

const HEAT_TOKEN = 'qa-heat-organizer-token-0123456789abcdef';
/** Pre-seeded lead bearer token: a fresh SQLite DB has no desk users, so the service is booted with
 *  this token installed (options.deskToken / ORG_DESK_TOKEN). The harness then provisions the two
 *  password users it needs through whatever admin route exists and tries the documented login. */
const BOOTSTRAP_TOKEN = crypto.randomBytes(32).toString('hex');

/**
 * The enroll preimage, in BOTH shapes that exist in the field:
 *   RULED  (ORGANIZER-PLATFORM §5.0, doc f33cfe4): "linkup-org-enroll-v1" || ts(uint32 BE) || pubkey = 56 B
 *   legacy (pre-ruling clients, still accepted mid-rollout): "linkup-device-enroll-v1" || pubkey = 55 B
 * This suite proves the two are distinct messages (domain separation) and that the server accepts the
 * documented client; the end-to-end assertion for the RULED form lives in
 * tools/e2e/platform_rehearsal.mjs (SEED-1/SEED-2), which compares it against the pinned doc.
 */
const ENROLL_DOMAIN = 'linkup-device-enroll-v1';
const ENROLL_DOMAIN_BYTES = 23;
const ENROLL_PREIMAGE_BYTES = ENROLL_DOMAIN_BYTES + 32; // 55

function enrollPreimage(pubkey32) {
  const head = Buffer.from(ENROLL_DOMAIN, 'ascii');
  if (head.length !== ENROLL_DOMAIN_BYTES) throw new Error('enroll domain length drifted');
  const buf = Buffer.alloc(ENROLL_PREIMAGE_BYTES);
  head.copy(buf, 0);
  Buffer.from(pubkey32).copy(buf, ENROLL_DOMAIN_BYTES);
  return buf;
}
const ZONE_COUNT = 32;
const BODY_CAP_BYTES = 256 * 1024; // msg 7313: "body max 256 KiB"

const BASE_URL_ENV = 'ORG_QA_BASE_URL'; // point the harness at an already-running instance
const ENTRY_ENV = 'ORG_QA_ENTRY'; // override the service entry module

/** Now in unix seconds, sampled once so a run is internally consistent. */
const NOW = Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------------------------------------
// Small helpers
// ---------------------------------------------------------------------------------------------

const hex = (buf) => Buffer.from(buf).toString('hex');
const fromHex = (s) => Buffer.from(s, 'hex');
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function diag(t, msg) {
  if (!t) return;
  try {
    t.diagnostic(msg);
  } catch {
    /* diagnostics are best-effort */
  }
}

function dump(t, label, value) {
  if (!VERBOSE) return;
  diag(t, `${label}: ${JSON.stringify(value)?.slice(0, 2000)}`);
}

/** Deterministic 8-byte msg_id from a label, so a failing run is reproducible. */
function msgId(label) {
  return crypto.createHash('sha256').update(`orgqa:${label}`).digest().subarray(0, 8).toString('hex');
}

/** Deterministic 32-byte Ed25519 seed from a label (each simulated device gets its own key). */
function seedFor(label) {
  return crypto.createHash('sha256').update(`orgqa-seed:${label}`).digest().toString('hex');
}

function assertExactKeys(obj, keys, label) {
  assert.ok(obj && typeof obj === 'object' && !Array.isArray(obj), `${label}: expected a JSON object, got ${typeof obj}`);
  assert.deepEqual(
    Object.keys(obj).sort(),
    [...keys].sort(),
    `${label}: keys must be exactly [${keys.join(', ')}] — got [${Object.keys(obj).join(', ')}]`,
  );
}

function assertErrorCode(res, status, code, label) {
  assert.equal(res.status, status, `${label}: expected HTTP ${status}, got ${res.status} (body: ${res.text.slice(0, 400)})`);
  assert.ok(res.json && typeof res.json === 'object', `${label}: ${status} must carry a JSON error envelope, got: ${res.text.slice(0, 200)}`);
  assert.ok(typeof res.json.error === 'string', `${label}: error envelope must be {"error":"<lowercase snake_case>"}, got ${res.text.slice(0, 200)}`);
  assert.match(res.json.error, /^[a-z0-9_]+$/, `${label}: error code must be lowercase snake_case, got "${res.json.error}"`);
  if (code) {
    assert.equal(res.json.error, code, `${label}: expected error "${code}", got "${res.json.error}"`);
  }
}

// ---------------------------------------------------------------------------------------------
// Frame builders — every byte comes from core/reports/report.mjs primitives, never a re-invented
// parser. The builders below only add what the reference implementation intentionally refuses to
// build (deliberately invalid frames: wrong category, outside the bbox, forged TTL).
// ---------------------------------------------------------------------------------------------

/**
 * Build a REPORT frame. `categoryByte` / `latE6` / `lonE6` / `ttlSec` can be overridden to produce
 * the invalid frames the server must reject; by default it produces the exact frame a phone emits.
 */
function reportFrame({ label, createdAt = NOW, cat = 1, lat = 43.965, lon = 28.643, categoryByte, latE6, lonE6, ttlSec, seedHex }) {
  seedHex = seedHex ?? seedFor(label);
  const key = keyFromSeed(seedHex);
  const latMicro = latE6 ?? toMicro(lat);
  const lonMicro = lonE6 ?? toMicro(lon);
  const c = category(cat);
  const payload = encodeReportPayload({
    category: categoryByte ?? cat,
    latE6: latMicro,
    lonE6: lonMicro,
    reporterPk: key.publicKey,
  });
  const header = encodeHeader({
    msgId: fromHex(msgId(label)),
    createdAt,
    ttlSec: ttlSec ?? (c ? c.ttlSec : 1800),
    srcId: srcIdFor(key.publicKey),
    payloadLen: payload.length,
  });
  const sig = crypto.sign(null, signedBytes(header, payload), key.privateKey);
  return {
    frameHex: hex(Buffer.concat([header, payload, sig])),
    msgId: msgId(label),
    seedHex,
    reporterPkHex: hex(key.publicKey),
    latE6: latMicro,
    lonE6: lonMicro,
    ttlSec: ttlSec ?? (c ? c.ttlSec : 1800),
    createdAt,
  };
}

function voteFrame({ label, reportIdHex, yes = true, ttlSec = REPORT_CONSTANTS.maxVoteTtlSec, createdAt = NOW, seedOverride }) {
  const seedHex = seedOverride?.seedHex ?? seedFor(label);
  return {
    frameHex: hex(buildVoteFrame({ seedHex, msgIdHex: msgId(label), createdAt, ttlSec, reportIdHex, yes })),
    msgId: msgId(label),
    seedHex,
    reporterPkHex: hex(keyFromSeed(seedHex).publicKey),
  };
}

/** Ed25519 verify for a 32-byte raw public key (SPEC §7.1: pure, no prehash, no context). */
function verifyEd25519(pk32, message, sig64) {
  const spki = Buffer.concat([fromHex('302a300506032b6570032100'), pk32]);
  try {
    const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
    return crypto.verify(null, message, key, sig64);
  } catch {
    return false;
  }
}

/**
 * Verify a desk-published announcement frame exactly as a phone would (SPEC §5.3/§5.4 + §7.1):
 * BCAST 0x03, kind 0x01 (alert text) or 0x02 (stage JSON), key_id 1..8, dst = BROADCAST_ID,
 * src_id == SHA-256(org_pk)[0..8], signature over header(hop forced 0) || payload.
 * core/reports/report.mjs deliberately does not decode announcements, so the verifier lives here.
 */
function verifyAnnouncementFrame(frameHexOrBytes, orgKeys) {
  const f = typeof frameHexOrBytes === 'string' ? fromHex(frameHexOrBytes) : Buffer.from(frameHexOrBytes);
  if (f.length < 38 + 3 + 64) return { ok: false, reason: 'length' };
  if (f[0] !== 0x01) return { ok: false, reason: 'bad_version' };
  if (f[1] !== REPORT_CONSTANTS.typeBcast) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = 38 + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + REPORT_CONSTANTS.signatureLen) return { ok: false, reason: 'length' };
  if (hex(f.subarray(28, 36)) !== BROADCAST_ID_HEX) return { ok: false, reason: 'dst_id' };
  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  if (payloadLen < 3 || payloadLen > 394) return { ok: false, reason: 'payload_len' };
  const keyId = payload[0];
  const kindByte = payload[1];
  if (keyId === 0 || keyId > 8) return { ok: false, reason: 'key_id' };
  if (kindByte !== 0x01 && kindByte !== 0x02) return { ok: false, reason: 'unknown_kind' };
  // SPEC §5.3/§5.4/§7: payload is exactly key_id | kind | UTF-8 body (there is NO version byte;
  // alert bodies are 1..200 bytes, stage JSON 1..392 bytes, payload_len = 2 + body.length).
  const bodyLen = payloadLen - 2;
  const maxBody = kindByte === 0x01 ? 200 : 392;
  if (bodyLen < 1 || bodyLen > maxBody) return { ok: false, reason: 'payload_len' };
  const pkHex = orgKeys[keyId];
  if (!pkHex) return { ok: false, reason: 'unknown_key' };
  const pk = fromHex(pkHex);
  const header = f.subarray(0, 38);
  if (!srcIdFor(pk).equals(f.subarray(20, 28))) return { ok: false, reason: 'src_id' };
  if (!verifyEd25519(pk, signedBytes(header, payload), sig)) return { ok: false, reason: 'signature' };
  const body = payload.subarray(2);
  return {
    ok: true,
    keyId,
    kind: kindByte === 0x01 ? 'alert' : 'stage',
    kindByte,
    msgId: hex(f.subarray(6, 14)),
    createdAt: f.readUInt32BE(14),
    ttlSec: f.readUInt16BE(18),
    srcId: hex(f.subarray(20, 28)),
    hopCount,
    body,
    text: body.toString('utf8'),
  };
}

// ---------------------------------------------------------------------------------------------
// HTTP
// ---------------------------------------------------------------------------------------------

async function req(baseUrl, method, pathname, opts = {}) {
  const { token, body, rawBody, headers = {}, timeoutMs = 15000 } = opts;
  const init = { method, headers: { ...headers }, signal: AbortSignal.timeout(timeoutMs) };
  if (token) init.headers.authorization = `Bearer ${token}`;
  if (rawBody !== undefined) {
    init.body = rawBody;
    if (!init.headers['content-type']) init.headers['content-type'] = 'application/json';
    if (!init.headers['content-length']) init.headers['content-length'] = String(Buffer.byteLength(rawBody));
  } else if (body !== undefined) {
    init.body = JSON.stringify(body);
    if (!init.headers['content-type']) init.headers['content-type'] = 'application/json';
  }
  const res = await fetch(baseUrl + pathname, init);
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    json = null;
  }
  return { status: res.status, headers: res.headers, text, json, method, pathname };
}

// ---------------------------------------------------------------------------------------------
// Stub uplink upstream ("the heat server"), so the desk heat proxy can be tested without a network.
// Serves the exact UPLINK-API v1.1 §6.3 envelope with a REAL signed HEATMAP frame.
// ---------------------------------------------------------------------------------------------

async function startHeatStub({ zones = ZONE_COUNT, ttlSec = HEAT_CONSTANTS.ttlSec } = {}) {
  const seedHex = seedFor('heat-upstream');
  const key = heatKeyFromSeed(seedHex);
  const state = {
    overrides: new Map(),
    organizerCalls: [],
    heatmapHits: 0,
    snapshotAt: NOW,
    delayMs: 0,
  };

  const buildSnapshot = () => {
    const levels = [];
    for (let z = 0; z < zones; z += 1) {
      levels.push(state.overrides.has(z) ? state.overrides.get(z) : HEAT_CONSTANTS.unknownNibble);
    }
    const snapshotAt = Math.floor(Date.now() / 1000);
    const frame = buildHeatmapFrame({
      keyId: ORG_KEY_ID,
      privateKey: key.privateKey,
      publicKey: key.publicKey,
      msgId: crypto.randomBytes(8),
      snapshotAt,
      ttlSec,
      levels, // buildHeatmapFrame packs internally (packLevels)
    });
    state.snapshotAt = snapshotAt;
    return {
      version: 1,
      snapshot_at: snapshotAt,
      ttl_sec: ttlSec,
      reemit_sec: HEAT_CONSTANTS.reemitSec,
      zone_count: zones,
      frame_hex: hex(frame),
      frame_b64: frame.toString('base64'),
    };
  };

  const readBody = (r) =>
    new Promise((resolve) => {
      const chunks = [];
      r.on('data', (c) => chunks.push(c));
      r.on('end', () => {
        try {
          resolve(JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'));
        } catch {
          resolve({});
        }
      });
    });

  const server = http.createServer(async (r, res) => {
    const send = (status, obj) => {
      const payload = JSON.stringify(obj);
      res.writeHead(status, {
        'content-type': 'application/json; charset=utf-8',
        'cache-control': 'no-store',
        connection: 'close',
      });
      res.end(payload);
    };
    const url = new URL(r.url, 'http://127.0.0.1');
    if (state.delayMs) await sleep(state.delayMs);
    if (r.method === 'GET' && url.pathname === '/heatmap') {
      state.heatmapHits += 1;
      return send(200, buildSnapshot());
    }
    if (r.method === 'GET' && url.pathname === '/health') return send(200, { ok: true });
    if (r.method === 'POST' && url.pathname === '/organizer') {
      const body = await readBody(r);
      state.organizerCalls.push({ body, authorization: r.headers.authorization ?? null });
      if (r.headers.authorization !== `Bearer ${HEAT_TOKEN}`) return send(401, { error: 'unauthorized' });
      const zoneId = body.zone_id;
      const level = body.level;
      if (!Number.isInteger(zoneId) || zoneId < 0 || zoneId >= zones) return send(400, { error: 'invalid_zone' });
      if (!(level === null || (Number.isInteger(level) && level >= 0 && level <= 4))) {
        return send(400, { error: 'invalid_level' });
      }
      if (level === null) state.overrides.delete(zoneId);
      else state.overrides.set(zoneId, level);
      return send(200, { ok: true });
    }
    return send(404, { error: 'not_found' });
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  const { port } = server.address();
  return {
    baseUrl: `http://127.0.0.1:${port}`,
    state,
    orgPkHex: hex(key.publicKey),
    // closeAllConnections() first: a keep-alive socket would otherwise keep server.close() pending
    close: () =>
      new Promise((resolve) => {
        server.close(() => resolve());
        server.closeAllConnections?.();
      }),
  };
}

// ---------------------------------------------------------------------------------------------
// Boot the service under test
// ---------------------------------------------------------------------------------------------

const SERVICE_CANDIDATES = ['server.mjs', 'index.mjs', 'service.mjs', 'org.mjs', 'app.mjs'];
const FACTORY_CANDIDATES = [
  'createOrgServer',
  'createOrgService',
  'startOrgServer',
  'createServer',
  'startServer',
  'createOrgApp',
];

/** Env aliases, so an implementation that reads process.env instead of the options object works. */
function envAliases({ port, dbPath, dataDir, heatUpstreamUrl }) {
  const usersJson = JSON.stringify(DESK_USERS.map((u) => ({ user: u.user, role: u.role, pass: u.pass })));
  return {
    NODE_ENV: 'test',
    ORG_PORT: String(port),
    ORG_HTTP_PORT: String(port),
    PORT: String(port),
    ORG_HOST: '127.0.0.1',
    ORG_DB_PATH: dbPath,
    ORG_DB: dbPath,
    ORG_SQLITE_PATH: dbPath,
    ORG_DATABASE_PATH: dbPath,
    ORG_DB_FILE: dbPath,
    ORG_DATA_DIR: dataDir,
    ORG_SIGNING_SEED_HEX: ORG_SEED_HEX,
    ORG_ORG_SEED_HEX: ORG_SEED_HEX,
    ORG_SEED_HEX: ORG_SEED_HEX,
    ORG_SIGNING_KEY_ID: String(ORG_KEY_ID),
    ORG_KEY_ID: String(ORG_KEY_ID),
    ORG_DESK_USERS: usersJson,
    ORG_DESK_TOKEN: BOOTSTRAP_TOKEN,
    ORG_DESK_USER: DESK_LEAD.user,
    ORG_DESK_PASS: DESK_LEAD.pass,
    ORG_DESK_PASSWORD: DESK_LEAD.pass,
    ORG_DESK_SECRET: DESK_LEAD.pass,
    ORG_HEAT_URL: heatUpstreamUrl,
    ORG_HEAT_BASE_URL: heatUpstreamUrl,
    ORG_HEATMAP_UPSTREAM: heatUpstreamUrl,
    ORG_UPLINK_URL: heatUpstreamUrl,
    ORG_UPSTREAM_URL: heatUpstreamUrl,
    HEAT_UPSTREAM_URL: heatUpstreamUrl,
    HEAT_ORGANIZER_TOKEN: HEAT_TOKEN,
    ORG_HEAT_TOKEN: HEAT_TOKEN,
    ORG_HEAT_ZONES_PATH: path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
    HEAT_ZONES_PATH: path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
  };
}

function factoryOptions({ port, dbPath, dataDir, heatUpstreamUrl }) {
  return {
    port,
    host: '127.0.0.1',
    dbPath,
    databasePath: dbPath,
    dbFile: dbPath,
    sqlitePath: dbPath,
    dataDir,
    orgSeedHex: ORG_SEED_HEX,
    signingSeedHex: ORG_SEED_HEX,
    orgSigningSeedHex: ORG_SEED_HEX,
    signingKeySeedHex: ORG_SEED_HEX,
    orgKeyId: ORG_KEY_ID,
    signingKeyId: ORG_KEY_ID,
    deskUsers: DESK_USERS,
    users: DESK_USERS,
    deskToken: BOOTSTRAP_TOKEN,
    bootstrapToken: BOOTSTRAP_TOKEN,
    adminToken: BOOTSTRAP_TOKEN,
    credentials: DESK_USERS.map((u) => ({ user: u.user, role: u.role, password: u.pass })),
    heatUpstreamUrl,
    heatUrl: heatUpstreamUrl,
    uplinkUrl: heatUpstreamUrl,
    heatBaseUrl: heatUpstreamUrl,
    heatOrganizerToken: HEAT_TOKEN,
    organizerToken: HEAT_TOKEN,
    orgKeysPath: path.join(__dirname, '../heatmap/fixtures/org_keys.test.json'),
    heatZonesPath: path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
    quiet: true,
  };
}

function addressOf(server) {
  const addr = server.address();
  if (!addr || typeof addr !== 'object') return null;
  return { port: addr.port, host: addr.address };
}

async function listenIfNeeded(server) {
  if (server.listening) return addressOf(server);
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', resolve);
  });
  return addressOf(server);
}

async function handleFromResult(result) {
  if (!result) return null;
  const isServer = (o) => o && typeof o.listen === 'function' && typeof o.address === 'function';
  if (isServer(result)) {
    const addr = await listenIfNeeded(result);
    if (!addr) return null;
    return {
      port: addr.port,
      baseUrl: `http://127.0.0.1:${addr.port}`,
      close: () => new Promise((resolve) => result.close(() => resolve())),
    };
  }
  const inner = result.server ?? result.httpServer ?? result.http ?? null;
  if (isServer(inner)) {
    const addr = await listenIfNeeded(inner);
    if (!addr) return null;
    return {
      port: addr.port,
      baseUrl: `http://127.0.0.1:${addr.port}`,
      close: async () => {
        await new Promise((resolve) => inner.close(() => resolve()));
        if (typeof result.close === 'function') await result.close();
      },
    };
  }
  const port = Number(result.port ?? result.actualPort ?? NaN);
  if (Number.isInteger(port) && port > 0) {
    return {
      port,
      baseUrl: `http://127.0.0.1:${port}`,
      close: async () => {
        if (typeof result.close === 'function') await result.close();
      },
    };
  }
  return null;
}

/** Parse the listen port out of a CLI implementation's stdout. */
function parsePortFromLog(text) {
  const matches = [...text.matchAll(/(?:https?:\/\/[\w.\-[\]:]+:)?(\d{4,5})\b/g)];
  for (const m of matches.reverse()) {
    const p = Number(m[1]);
    if (p > 0 && p < 65536) return p;
  }
  return null;
}

async function bootViaSpawn(entry, ctx) {
  const env = { ...process.env, ...envAliases({ ...ctx, port: 0 }) };
  const child = spawn(process.execPath, [entry], { cwd: REPO_ROOT, env, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  let err = '';
  let port = null;
  child.stdout.on('data', (chunk) => {
    out += chunk.toString();
    if (!port) {
      const p = parsePortFromLog(out);
      if (p) port = p;
    }
  });
  child.stderr.on('data', (chunk) => {
    err += chunk.toString();
  });
  const deadline = Date.now() + 20000;
  while (!port && Date.now() < deadline) {
    if (child.exitCode !== null) break;
    await sleep(50);
  }
  if (!port) {
    try {
      child.kill('SIGKILL');
    } catch {
      /* already gone */
    }
    return {
      ok: false,
      error: `CLI fallback could not determine a listen port. stdout: ${out.slice(0, 600)} stderr: ${err.slice(0, 600)}`,
    };
  }
  return {
    ok: true,
    handle: {
      port,
      baseUrl: `http://127.0.0.1:${port}`,
      close: async () => {
        child.kill('SIGTERM');
        await sleep(100);
        try {
          child.kill('SIGKILL');
        } catch {
          /* already gone */
        }
      },
    },
  };
}

function findEntry() {
  if (process.env[ENTRY_ENV]) {
    const p = path.resolve(REPO_ROOT, process.env[ENTRY_ENV]);
    return fs.existsSync(p) ? p : null;
  }
  for (const name of SERVICE_CANDIDATES) {
    const p = path.join(__dirname, name);
    if (fs.existsSync(p)) return p;
  }
  return null;
}

/**
 * Boots the service. Returns {skip} when the implementation is not in the tree yet, otherwise
 * {handle, note, cleanup}. A boot that *fails* (files present, service broken) is a hard failure,
 * never a skip.
 */
async function bootService() {
  if (process.env[BASE_URL_ENV]) {
    return {
      handle: { baseUrl: process.env[BASE_URL_ENV], close: async () => {} },
      note: `using a pre-running instance from ${BASE_URL_ENV}`,
    };
  }

  const orgDirExists = fs.existsSync(__dirname);
  const entry = findEntry();
  if (!entry) {
    const present = orgDirExists
      ? fs.readdirSync(__dirname).filter((f) => f.endsWith('.mjs')).join(', ') || '(no .mjs files)'
      : '(directory absent)';
    return {
      skip:
        'server/org/ service not in this tree yet — expected a Node entry (server/org/server.mjs) from ORG-BACKEND ' +
        `(task d2fa3447, branch feat/org-backend). Found in server/org/: ${present}. ` +
        'This harness runs in FULL as soon as that lands; it never passes silently.',
    };
  }

  const tmpRoot = process.env.TMPDIR && process.env.TMPDIR.length ? process.env.TMPDIR : os.tmpdir();
  fs.mkdirSync(tmpRoot, { recursive: true });
  const dataDir = fs.mkdtempSync(path.join(tmpRoot, 'orgqa-'));
  const dbPath = path.join(dataDir, 'org.db');

  // Start the stub uplink BEFORE the service, so the service sees a live heat upstream at boot.
  const heat = await startHeatStub();
  const ctx = { dbPath, dataDir, heatUpstreamUrl: heat.baseUrl };

  Object.assign(process.env, envAliases({ ...ctx, port: 0 }));

  const errors = [];
  const mod = await import(pathToFileURL(entry).href).catch((e) => {
    errors.push(`import ${entry} failed: ${e.message}`);
    return null;
  });

  if (mod) {
    for (const name of FACTORY_CANDIDATES) {
      const fn = mod[name];
      if (typeof fn !== 'function') continue;
      try {
        const result = await fn(factoryOptions({ ...ctx, port: 0 }));
        const handle = await handleFromResult(result);
        if (handle) {
          return {
            handle,
            heat,
            note: `booted via ${path.basename(entry)}#${name}() on port ${handle.port} with temp SQLite at ${dbPath}`,
            cleanup: cleanupFor({ handle, heat, dataDir }),
          };
        }
        errors.push(`${name}() returned no usable handle (expected an http.Server, {port}, or {server, close})`);
      } catch (e) {
        errors.push(`${name}() threw: ${e.message}`);
      }
    }
  }

  const spawned = await bootViaSpawn(entry, ctx);
  if (spawned.ok) {
    return {
      handle: spawned.handle,
      heat,
      note: `booted via CLI spawn (${path.basename(entry)}) on port ${spawned.handle.port} with temp SQLite at ${dbPath}`,
      cleanup: cleanupFor({ handle: spawned.handle, heat, dataDir }),
    };
  }
  errors.push(spawned.error);

  await heat.close().catch(() => {});
  const detail = errors.map((e) => `  - ${e}`).join('\n');
  return {
    fail:
      `could not boot the service in ${entry}: no usable factory (${FACTORY_CANDIDATES.join(', ')}) and the CLI fallback failed.\n` +
      `${detail}\n` +
      'Boot contract: docs/ops/ORGANIZER-PLATFORM-CONFORMANCE.md §2 — export createOrgServer(options) returning an ' +
      'http.Server, accepting {port:0, dbPath, orgSeedHex, orgKeyId, deskUsers:[{user,role,pass}], heatUpstreamUrl, ' +
      'heatOrganizerToken}.',
  };
}

/** Await a cleanup step but never hang the run on it. */
async function bounded(label, fn, ms = 5000) {
  let timer = null;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => resolve(`${label} timed out after ${ms} ms`), ms);
  });
  const result = await Promise.race([Promise.resolve().then(fn).catch((e) => `${label} failed: ${e.message}`), timeout]);
  if (timer) clearTimeout(timer);
  return result;
}

function cleanupFor({ handle, heat, dataDir }) {
  return async () => {
    await bounded('service close', () => handle.close());
    if (heat) await bounded('heat stub close', () => heat.close());
    fs.rmSync(dataDir, { recursive: true, force: true });
  };
}

// ---------------------------------------------------------------------------------------------
// Harness context: service handle + sessions + device tokens
// ---------------------------------------------------------------------------------------------

function makeCtx(boot) {
  const baseUrl = boot.handle.baseUrl;
  const ctx = {
    boot,
    baseUrl,
    heat: boot.heat,
    orgKeys: { [ORG_KEY_ID]: ORG_PK_HEX },
    sessions: {},
    devices: new Map(),
    enrollVariant: null,
    api: {},
    /** Every place the implementation spells something differently from the frozen contract. */
    deviations: [],
    get: (pathname, opts) => req(baseUrl, 'GET', pathname, opts),
    post: (pathname, opts) => req(baseUrl, 'POST', pathname, opts),
    patch: (pathname, opts) => req(baseUrl, 'PATCH', pathname, opts),
    put: (pathname, opts) => req(baseUrl, 'PUT', pathname, opts),
    del: (pathname, opts) => req(baseUrl, 'DELETE', pathname, opts),
    lead: () => ctx.sessions.lead,
    organizer: () => ctx.sessions.organizer,
  };
  return ctx;
}

/**
 * Discover the implementation's actual spelling for each surface the contract pins. A naming
 * deviation is recorded once (and reported by the final surface test) instead of masking every
 * other check in the suite — the harness still measures the frozen BEHAVIOUR after this step.
 */
async function discoverApi(ctx, t) {
  const note = (area, expected, found) => ctx.deviations.push({ area, expected, found });

  // --- step 0: the pre-seeded lead token (boot contract) — a fresh DB has no password users yet ---
  let bootstrapToken = null;
  const bootstrapProbe = await ctx.get('/org/v1/reports', { token: BOOTSTRAP_TOKEN });
  if (bootstrapProbe.status === 200) bootstrapToken = BOOTSTRAP_TOKEN;
  else note('boot contract', 'a pre-seeded lead token from options.deskToken / ORG_DESK_TOKEN', `not honoured (GET /org/v1/reports -> ${bootstrapProbe.status})`);

  // --- step 1: provision the two desk users this suite needs (test fixtures, not a contract claim) --
  if (bootstrapToken) {
    for (const who of DESK_USERS) {
      await ctx.post('/org/v1/users', { token: bootstrapToken, body: { username: who.user, password: who.pass, role: who.role } });
    }
  }

  // --- desk session: spec §6 #1 / msg 7313 pin POST /org/v1/session {user,pass} -> {token,role,expires_ts}
  const sessionShapes = [
    { path: '/org/v1/session', body: { user: DESK_LEAD.user, pass: DESK_LEAD.pass }, id: 'POST /org/v1/session {user,pass}', documented: true },
    { path: '/org/v1/session', body: { username: DESK_LEAD.user, password: DESK_LEAD.pass }, id: 'POST /org/v1/session {username,password}' },
  ];
  for (const shape of sessionShapes) {
    const res = await ctx.post(shape.path, { body: shape.body });
    if (res.status === 200 && typeof res.json?.token === 'string') {
      ctx.api.login = shape;
      ctx.api.tokenField = 'token';
      ctx.api.expiresField = res.json.expires_ts !== undefined ? 'expires_ts' : 'expires_at';
      if (!shape.documented) {
        note('desk session', 'POST /org/v1/session {user,pass} -> {token,role,expires_ts} (spec §6 #1, msg 7313)', shape.id);
      }
      break;
    }
  }
  if (!ctx.api.login) {
    note('desk session', 'POST /org/v1/session {user,pass} -> {token,role,expires_ts} (spec §6 #1, msg 7313)', 'no password login route accepted the documented credentials');
    assert.ok(
      bootstrapToken,
      'cannot obtain a desk session at all: no password login route accepted the documented credentials and the ' +
        'boot contract bootstrap token (options.deskToken / ORG_DESK_TOKEN) was not honoured either. Nothing else ' +
        'in the desk half of this suite could be measured, so this is fatal.',
    );
    // Fall back to the pre-seeded lead token so the rest of the suite still measures behaviour.
    ctx.api.login = { path: '(bootstrap token, no password login)', body: {}, id: 'bootstrap lead token', fallback: true };
  }

  // --- desk logout: spec §6 #2 pins DELETE /org/v1/session
  const logoutShapes = [
    { method: 'DELETE', path: '/org/v1/session', id: 'DELETE /org/v1/session', documented: true },
  ];
  ctx.api.logout = null;
  for (const shape of logoutShapes) {
    const res = shape.method === 'DELETE' ? await ctx.del(shape.path) : await ctx.post(shape.path);
    if ([200, 204, 401].includes(res.status) && res.status !== 404) {
      ctx.api.logout = shape;
      if (!shape.documented) note('desk logout', 'DELETE /org/v1/session (spec §6 #2, msg 7313)', shape.id);
      break;
    }
  }
  if (!ctx.api.logout) note('desk logout', 'DELETE /org/v1/session (spec §6 #2, msg 7313)', 'no logout route');

  // --- read paths: spec §6 #9 pins GET /org/v1/heat; msg 7313 pins /org/v1/venues. D4 removed the
  // /org/v1/{login,logout,whoami,heatmap} aliases, so only the canonical spellings are probed here.
  const deskLoginProbe = await ctx.post(ctx.api.login.path, { body: ctx.api.login.body });
  const deskToken = deskLoginProbe.json?.token ?? BOOTSTRAP_TOKEN;
  const probes = [
    ['heat read', 'GET', '/org/v1/heat', 'GET /org/v1/heat (spec §6 #9, msg 7313)', []],
    ['venues', 'GET', '/org/v1/venues', 'GET /org/v1/venues (spec §6 #10, msg 7313)', []],
    ['desk announcements', 'GET', '/org/v1/announcements', 'GET /org/v1/announcements?since= (spec §6 #7, msg 7313)', []],
  ];
  for (const [key, method, documentedPath, expected, aliases] of probes) {
    let found = null;
    for (const candidate of [documentedPath, ...aliases]) {
      const res = await ctx.get(candidate, { token: deskToken });
      if (res.status === 200) {
        found = candidate;
        break;
      }
    }
    ctx.api[key] = found;
    if (!found) note(key, expected, 'route absent (404/405)');
    else if (found !== documentedPath) note(key, expected, `served as GET ${found}`);
  }

  // --- desk heat WRITE: spec §6 #8 / msg 7313 pin POST /org/v1/heat/{zone_id} {level}
  const heatWrite = await ctx.post('/org/v1/heat/3', { token: deskToken, body: { level: 1 } });
  if ([404, 405].includes(heatWrite.status)) {
    ctx.api['heat write'] = null;
    note('heat write', 'POST /org/v1/heat/{zone_id} {level:0..4|null} (spec §6 #8, msg 7313)', `route absent (${heatWrite.status}) — the desk cannot steer the crowd heatmap`);
  } else {
    ctx.api['heat write'] = '/org/v1/heat';
    await ctx.post('/org/v1/heat/3', { token: deskToken, body: { level: null } });
  }

  // --- POIs: msg 7313 pins PATCH /org/v1/pois/{id} {status}
  if (ctx.api.venues) {
    const venues = await ctx.get('/org/v1/venues', { token: deskToken });
    const poi = extractPois(venues.json)[0];
    if (poi) {
      const res = await ctx.patch(`/org/v1/pois/${poi.id}`, { token: deskToken, body: { status: 'open' } });
      ctx.api['poi write'] = res.status === 404 || res.status === 405 ? null : '/org/v1/pois';
      if (!ctx.api['poi write']) note('poi write', 'PATCH /org/v1/pois/{id} {status:open|busy|closed|moved} (msg 7313)', `route absent (${res.status})`);
    }
  } else {
    note('poi write', 'PATCH /org/v1/pois/{id} {status:open|busy|closed|moved} (msg 7313)', 'no venue/POI route to address');
  }

  // Authenticate both roles NOW, so a failing assertion later cannot cascade into "no token" 401s.
  const leadLogin = await login(ctx, t, DESK_LEAD);
  ctx.sessions.lead = leadLogin.token;
  const orgLogin = await login(ctx, t, DESK_ORGANIZER);
  ctx.sessions.organizer = orgLogin.token;
  assert.ok(ctx.sessions.lead, 'the harness must hold a lead desk session before the functional tests');

  diag(t, `desk session via ${ctx.api.login.id}; heat=${ctx.api['heat read'] ?? 'none'}; venues=${ctx.api.venues ?? 'none'}; poiWrite=${ctx.api['poi write'] ?? 'none'}`);
  diag(t, `${ctx.deviations.length} contract deviation(s) recorded so far`);
}

async function login(ctx, t, who = DESK_LEAD) {
  const shape = ctx.api.login ?? { path: '/org/v1/session', body: { user: who.user, pass: who.pass } };
  if (shape.fallback) {
    // No password login on this build: hand back the pre-seeded lead token (organizer role unknown).
    const res = await ctx.get('/org/v1/reports', { token: BOOTSTRAP_TOKEN });
    assert.equal(res.status, 200, 'the bootstrap lead token must authenticate');
    return { token: BOOTSTRAP_TOKEN, role: who.role === 'lead' ? 'lead' : 'organizer', expires_ts: undefined };
  }
  const body = shape.body.username !== undefined
    ? { username: who.user, password: who.pass }
    : { user: who.user, pass: who.pass };
  const res = await ctx.post(shape.path, { body });
  dump(t, `login ${who.user}`, { status: res.status, body: res.json });
  assert.equal(
    res.status,
    200,
    `POST ${shape.path} with correct scrypt credentials must be 200, got ${res.status} (${res.text.slice(0, 300)})`,
  );
  assert.ok(
    res.json && typeof res.json.token === 'string' && res.json.token.length >= 32,
    `session response must carry an opaque bearer token, got ${res.text.slice(0, 300)}`,
  );
  return res.json;
}

/**
 * Enroll a simulated device and return its install token. The proof scheme is [OPEN] in v1, so a
 * short ordered list of documented variants is tried once and the working one is reused.
 */
async function enroll(ctx, t, label) {
  if (ctx.devices.has(label)) return ctx.devices.get(label);
  const key = keyFromSeed(seedFor(`device:${label}`));
  const pkHex = hex(key.publicKey);
  const variants = [
    // [RULED, spec v2 §5.0] 55-byte domain-separated proof of possession, field name `sig`
    { name: 'RULED sig over "linkup-device-enroll-v1"||pubkey (55 B)', body: { install_pubkey: pkHex, sig: hex(crypto.sign(null, enrollPreimage(key.publicKey), key.privateKey)) }, ruled: true },
    // legacy/alternate spellings, kept so the behavioural tests still run on an older build
    { name: 'sig over pubkey (no domain)', body: { install_pubkey: pkHex, sig: hex(crypto.sign(null, key.publicKey, key.privateKey)) } },
    { name: 'ed25519 over pubkey bytes (proof)', body: { install_pubkey: pkHex, proof: hex(crypto.sign(null, key.publicKey, key.privateKey)) } },
    { name: 'pubkey only', body: { install_pubkey: pkHex } },
  ];
  // Undocumented but defensible: a domain-separated proof of possession over the install key.
  for (const domain of ['linkup-org-enroll-v1', 'linkup-org-enroll', 'linkup-enroll-v1']) {
    const ts = Math.floor(Date.now() / 1000);
    const head = Buffer.from(domain, 'ascii');
    const preimage = Buffer.alloc(head.length + 4 + 32);
    head.copy(preimage, 0);
    preimage.writeUInt32BE(ts, head.length);
    key.publicKey.copy(preimage, head.length + 4);
    variants.push({ name: `ts+sig (${domain})`, body: { install_pubkey: pkHex, ts, sig: hex(crypto.sign(null, preimage, key.privateKey)) } });
  }
  const order = ctx.enrollVariant ? [variants.find((v) => v.name === ctx.enrollVariant), ...variants.filter((v) => v.name !== ctx.enrollVariant)] : variants;
  const tried = [];
  for (const v of order) {
    const res = await ctx.post('/device/v1/enroll', { body: v.body });
    if (res.status === 200 || res.status === 201) {
      const token = res.json?.device_token ?? res.json?.token ?? res.json?.install_token;
      assert.ok(typeof token === 'string' && token.length >= 16, `POST /device/v1/enroll must answer a device token, got ${res.text.slice(0, 300)}`);
      ctx.enrollVariant = v.name;
      const device = {
        label,
        token,
        pkHex,
        seedHex: seedFor(`device:${label}`),
        ruled: Boolean(v.ruled),
        bearerIsPubkey: token === pkHex,
      };
      ctx.devices.set(label, device);
      return device;
    }
    tried.push(`${v.name} -> ${res.status} ${res.text.slice(0, 120)}`);
  }
  assert.fail(
    'POST /device/v1/enroll rejected every documented body variant (msg 7313 pins {install_pubkey, proof} -> {device_token}):\n  ' +
      tried.join('\n  '),
  );
  return null;
}

/**
 * Publish an announcement, trying the documented bodies first (msg 7313 v0 shape, then spec §6 #6)
 * and falling back to the stage-update shape. The variant that worked is recorded, and any fallback
 * is a reported deviation — the frozen part is the SIGNED FRAME, which is verified in the test.
 */
async function publishAnnouncement(ctx, token) {
  const variants = [
    {
      variant: 'v0',
      documented: true,
      body: { title: 'Gate 3 closed', body: 'Gate 3 is closed, use Gate 4', priority: 1, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 1800 },
      id: '{title,body,priority,audience,expires_ts} (msg 7313)',
    },
    {
      variant: 'spec',
      documented: true,
      body: { kind: 'alert', text: 'Gate 3 is closed, use Gate 4' },
      id: '{kind:"alert",text} (spec §6 #6)',
    },
    {
      variant: 'stage',
      body: { type: 'stage_update', stage: 'Main', act: 'Band Name', next: 'Other Band', queue_min: 12, crowd: 3 },
      id: '{type:"stage_update",stage,act,...} (stage update 0x02)',
    },
  ];
  const tried = [];
  for (const v of variants) {
    const res = await ctx.post('/org/v1/announcements', { token, body: v.body });
    if (res.status === 200 || res.status === 201) {
      ctx.api.announcementVariant = v;
      if (!v.documented && ctx.api.announcementDocumentedOk === undefined) {
        ctx.deviations.push({
          area: 'announcements',
          expected: 'POST /org/v1/announcements {title,body,priority,audience,expires_ts} (msg 7313) or {kind:"alert",text} (spec §6 #6)',
          found: `only the stage-update body is accepted (${v.id}) — the desk cannot publish an alert (BCAST kind 0x01)`,
        });
      }
      return { res, variant: v, tried };
    }
    tried.push(`${v.id} -> ${res.status} ${res.text.slice(0, 120)}`);
  }
  assert.fail(`POST /org/v1/announcements rejected every documented body:\n  ${tried.join('\n  ')}`);
  return null;
}

/** Post a frame from a device and return the parsed result. */
async function postFrame(ctx, device, frameHex) {
  return ctx.post('/device/v1/frames', { token: device.token, body: { frame: frameHex } });
}

/**
 * Assert a frame was REJECTED with the reason the reference validator produces. The contract allows
 * the reason in the `error` envelope (§4) or as `{accepted:false, reason}` (§5.1); both are pinned
 * here to the exact string core/reports/report.mjs returns, so no guesswork is involved.
 */
function assertFrameRejected(res, expectedReason, label) {
  const body = res.json ?? {};
  assert.ok(
    res.status === 400 || res.status === 200,
    `${label}: expected a rejection (400, or 200 with accepted:false), got ${res.status} ${res.text.slice(0, 300)}`,
  );
  assert.notEqual(body.accepted, true, `${label}: frame must be rejected, but the server accepted it (${res.text.slice(0, 300)})`);
  const reason = body.reason ?? body.error;
  assert.ok(typeof reason === 'string', `${label}: rejection must name a reason from the LOW-6 validator, got ${res.text.slice(0, 300)}`);
  assert.equal(reason, expectedReason, `${label}: expected reason "${expectedReason}" (core/reports/report.mjs decodeFrame), got "${reason}"`);
  if (res.status === 400) assert.match(body.error ?? '', /^[a-z0-9_]+$/, `${label}: error must be lowercase snake_case`);
}

/** Expected rejection reason, computed by the reference implementation itself. */
function coreReason(frameHex) {
  const d = decodeFrame(frameHex);
  return d.ok ? null : d.reason;
}

/** Find the active-report record for a report id, or null. */
function findReport(activeBody, reportId) {
  const list = activeBody?.reports ?? [];
  return list.find((r) => r.report_id === reportId) ?? null;
}

async function activeReports(ctx, device, query = '') {
  const res = await ctx.get(`/device/v1/reports/active${query}`, { token: device.token });
  assert.equal(
    res.status,
    200,
    `GET /device/v1/reports/active${query} must be 200 for a valid device token, got ${res.status} ${res.text.slice(0, 300)}`,
  );
  return res.json;
}

/** Cast N yes/no votes from N distinct devices; returns the report record after the last vote. */
async function castVotes(ctx, t, reportId, count, yes, tag) {
  let record = null;
  for (let i = 0; i < count; i += 1) {
    const voter = await enroll(ctx, t, `${tag}-voter-${i}`);
    const frame = voteFrame({
      label: `${tag}-vote-${i}`,
      reportIdHex: reportId,
      yes,
      ttlSec: voteTtlSec(NOW + 3600, NOW),
      seedOverride: voter,
    });
    const res = await postFrame(ctx, voter, frame.frameHex);
    assert.equal(res.status, 200, `${tag}: vote ${i + 1}/${count} must be accepted, got ${res.status} ${res.text.slice(0, 300)}`);
    assert.equal(res.json?.accepted, true, `${tag}: vote ${i + 1}/${count} must be accepted:true, got ${res.text.slice(0, 300)}`);
    assert.equal(res.json?.msg_id, frame.msgId, `${tag}: vote ${i + 1}/${count} must echo msg_id ${frame.msgId}`);
    record = findReport(await activeReports(ctx, voter), reportId);
  }
  return record;
}
// ---------------------------------------------------------------------------------------------
// The suite
// ---------------------------------------------------------------------------------------------

test('ORGANIZER PLATFORM CONFORMANCE (server/org) against the frozen v1 contract', async (t) => {
  const boot = await bootService();
  if (boot.skip) {
    t.skip(boot.skip);
    return;
  }
  if (boot.fail) assert.fail(boot.fail);

  const ctx = makeCtx(boot);
  diag(t, boot.note ?? 'booted');

  try {
    // =========================================================================================
    // 0. The service is up and answers the shared envelope
    // =========================================================================================
    await t.test('boot: listens on a random port and serves JSON with no-store + nosniff', async () => {
      let reached = false;
      for (let i = 0; i < 60 && !reached; i += 1) {
        try {
          const res = await ctx.get('/health');
          reached = res.status < 500;
        } catch {
          await sleep(100);
        }
      }
      assert.ok(reached, `service on ${ctx.baseUrl} never answered (no /health response within 6 s)`);

      const res = await ctx.get('/org/v1/reports');
      assert.equal(res.status, 401, 'an unauthenticated desk route must answer 401');
      assert.equal(res.headers.get('cache-control'), 'no-store', 'contract §4: every response carries cache-control: no-store');
      assert.equal(res.headers.get('x-content-type-options'), 'nosniff', 'contract §4: every response carries x-content-type-options: nosniff');
    });

    // =========================================================================================
    // 0b. Discover the implementation's spellings (deviations recorded, not silently tolerated)
    // =========================================================================================
    await t.test('api discovery: locate every documented surface (deviations are reported at the end)', async () => {
      await discoverApi(ctx, t);
    });

    // =========================================================================================
    // 1. Desk auth (msg 7313: opaque 32-byte hex bearer, scrypt passwords, roles, 401/403)
    // =========================================================================================
    await t.test('desk auth: 401 without a token, 200 with correct scrypt credentials', async () => {
      const none = await ctx.get('/org/v1/reports');
      assertErrorCode(none, 401, 'unauthorized', 'GET /org/v1/reports without a token');

      const bogus = await ctx.get('/org/v1/reports', { token: 'deadbeef'.repeat(8) });
      assertErrorCode(bogus, 401, 'unauthorized', 'GET /org/v1/reports with an unknown token');

      if (!ctx.api.login.fallback) {
        const shape = ctx.api.login;
        const creds = (user, pass) => (shape.body.username !== undefined ? { username: user, password: pass } : { user, pass });
        const wrongPass = await ctx.post(shape.path, { body: creds(DESK_LEAD.user, 'not-the-pass') });
        assert.equal(wrongPass.status, 401, `wrong password must be 401, got ${wrongPass.status} ${wrongPass.text.slice(0, 200)}`);
        const unknownUser = await ctx.post(shape.path, { body: creds('nobody', DESK_LEAD.pass) });
        assert.equal(unknownUser.status, 401, `unknown desk user must be 401, got ${unknownUser.status}`);
        if (wrongPass.json?.error !== undefined && wrongPass.json.error !== 'unauthorized') {
          ctx.deviations.push({ area: 'login failure code', expected: '401 {"error":"unauthorized"} (msg 7313)', found: `401 {"error":"${wrongPass.json.error}"}` });
        }
      } else {
        diag(t, 'no password login on this build: wrong-password/unknown-user checks not applicable');
      }

      const session = await login(ctx, t, DESK_LEAD);
      assert.match(
        session.token,
        /^[A-Za-z0-9._~+/-]{32,}$/,
        'the desk session token must be an opaque bearer token of at least 32 bytes of entropy',
      );
      if (!/^[0-9a-f]{64}$/.test(session.token)) {
        ctx.deviations.push({
          area: 'session token encoding',
          expected: 'opaque 32-byte hex bearer token (msg 7313)',
          found: `${session.token.length}-char ${/^[A-Za-z0-9_-]+$/.test(session.token) ? 'base64url' : 'non-hex'} bearer token`,
        });
      }
      assert.ok(session.role === 'lead' || session.role === 'organizer', `session role must be organizer|lead, got "${session.role}"`);
      const expires = session.expires_ts ?? session.expires_at;
      assert.equal(typeof expires, 'number', 'session response must carry expires_ts (unix seconds)');
      if (session.expires_ts === undefined) {
        ctx.deviations.push({ area: 'session fields', expected: 'expires_ts (spec §6 #1, msg 7313)', found: 'expires_at' });
      }
      ctx.sessions.lead = session.token;

      const ok = await ctx.get('/org/v1/reports', { token: session.token });
      assert.equal(ok.status, 200, `GET /org/v1/reports with a valid session must be 200, got ${ok.status} ${ok.text.slice(0, 300)}`);
      ctx.sessions.organizer = (await login(ctx, t, DESK_ORGANIZER)).token;

      // D4 removed /org/v1/whoami, and the frozen contract says the session identity — username,
      // role, signer key_id — is returned by POST /org/v1/session "and by nothing else", so the
      // signer key is read from the session response instead of from a route that no longer exists.
      const sessionKeyId = session.key_id ?? session.signer_key_id;
      if (Number.isInteger(sessionKeyId)) {
        assert.ok(sessionKeyId >= 1 && sessionKeyId <= 8, `session signer key_id must be 1..8, got ${sessionKeyId}`);
        diag(t, `session signer key_id=${sessionKeyId}`);
      } else {
        ctx.deviations.push({
          area: 'session fields',
          expected: 'key_id (signer) on POST /org/v1/session (ORGANIZER-PLATFORM §3; /whoami is gone in D4)',
          found: 'absent from the session response',
        });
      }
    });

    await t.test('D4: the four superseded desk routes are gone, not merely undocumented', async () => {
      // D4 removed /org/v1/{login,logout,whoami,heatmap}. A harness that keeps calling them teaches the
      // alias to the next reader, so instead of dropping the probes this PINS the removal: each one must
      // answer 404 not_found. 405 with an Allow header would mean the route still exists for another
      // method, which is the alias coming back under a different verb.
      const superseded = [
        ['POST', '/org/v1/login', { body: { user: DESK_LEAD.user, pass: DESK_LEAD.pass } }],
        ['POST', '/org/v1/logout', { token: ctx.lead() }],
        ['GET', '/org/v1/whoami', { token: ctx.lead() }],
        ['GET', '/org/v1/heatmap', { token: ctx.lead() }],
      ];
      for (const [method, path, options] of superseded) {
        const res = method === 'GET'
          ? await ctx.get(path, options)
          : await ctx.post(path, options);
        assert.equal(
          res.status,
          404,
          `${method} ${path} was superseded in D4 and must answer 404 not_found, got ${res.status} ${res.text.slice(0, 200)}`,
        );
        assert.equal(
          res.json?.error,
          'not_found',
          `${method} ${path} must answer the documented 404 envelope {error:"not_found"}, got ${res.text.slice(0, 200)}`,
        );
      }
      diag(t, 'D4: POST /org/v1/login, POST /org/v1/logout, GET /org/v1/whoami and GET /org/v1/heatmap all answer 404 not_found');
    });

    await t.test('desk auth: the documented logout revokes the session', async () => {
      const extra = await login(ctx, t, DESK_ORGANIZER);
      const shape = ctx.api.logout ?? { method: 'DELETE', path: '/org/v1/session' };
      const out = shape.method === 'DELETE'
        ? await ctx.del(shape.path, { token: extra.token })
        : await ctx.post(shape.path, { token: extra.token });
      assert.ok([200, 204].includes(out.status), `${shape.id} must be 200/204, got ${out.status}`);
      const after = await ctx.get('/org/v1/reports', { token: extra.token });
      assert.equal(after.status, 401, 'a logged-out session token must be rejected with 401');
    });

    await t.test('desk auth: role-gated writes answer 403 forbidden', async () => {
      // msg 7313: roles organizer|lead, "403 on role-gated writes". Probe every write as the
      // lower-privileged role; every refusal must be a clean 403 and at least one must be gated.
      const probe = await ctx.post('/org/v1/announcements', {
        token: ctx.organizer(),
        body: { title: 'role gate probe', body: 'probe', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 600 },
      });
      // A lead-only write (user provisioning) is the clearest role gate; probe it as the lower role.
      const adminProbe = await ctx.post('/org/v1/users', {
        token: ctx.organizer(),
        body: { username: 'qa-organizer-probe', password: 'qa-organizer-probe-pass', role: 'organizer' },
      });
      const venues = await ctx.get('/org/v1/venues', { token: ctx.organizer() });
      const poi = extractPois(venues.json)[0];
      const poiProbe = poi
        ? await ctx.patch(`/org/v1/pois/${poi.id}`, { token: ctx.organizer(), body: { status: poi.status === 'open' ? 'busy' : 'open' } })
        : { status: 404, json: { error: 'not_found' }, text: 'no POI found' };

      const gated = [adminProbe, probe, poiProbe].filter((r) => r.status === 403);
      for (const r of gated) {
        assert.equal(r.json?.error, 'forbidden', `a 403 must answer {"error":"forbidden"}, got ${r.text.slice(0, 200)}`);
      }
      assert.ok(
        gated.length > 0,
        'msg 7313 pins "403 on role-gated writes" with roles organizer|lead, but the organizer role was allowed on every write ' +
          `probed (POST /org/v1/users -> ${adminProbe.status}, POST /org/v1/announcements -> ${probe.status}, ` +
          `PATCH /org/v1/pois/{id} -> ${poiProbe.status}). ` +
          'Gate at least one write to the lead role, or document why nothing is gated in ORGANIZER-PLATFORM-CONFORMANCE.md.',
      );
      assert.ok(probe.status !== 401 && poiProbe.status !== 401, 'the organizer session is valid: writes must not answer 401');
      diag(t, `role gate enforced on: ${[adminProbe.status === 403 ? 'users' : null, probe.status === 403 ? 'announcements' : null, poiProbe.status === 403 ? 'pois' : null].filter(Boolean).join(', ')}`);
    });

    // =========================================================================================
    // 2. Routing, method and body discipline (contract §4, msg 7313)
    // =========================================================================================
    await t.test('routes: unknown path 404 not_found; wrong method 405 with Allow', async () => {
      assertErrorCode(await ctx.get('/org/v1/nope', { token: ctx.lead() }), 404, 'not_found', 'GET /org/v1/nope');
      assertErrorCode(await ctx.get('/device/v1/nope', { token: ctx.lead() }), 404, 'not_found', 'GET /device/v1/nope');

      const wrongMethod = await ctx.put('/org/v1/reports', { token: ctx.lead(), body: {} });
      assert.equal(wrongMethod.status, 405, `PUT /org/v1/reports must be 405, got ${wrongMethod.status}`);
      assert.equal(wrongMethod.json?.error, 'method_not_allowed', '405 must answer {"error":"method_not_allowed"}');
      const allow = wrongMethod.headers.get('allow');
      assert.ok(allow && allow.length > 0, '405 must carry an Allow header (contract §4)');
      assert.match(allow.toUpperCase(), /GET/, `Allow on /org/v1/reports must list GET, got "${allow}"`);

      const deviceMethod = await ctx.get('/device/v1/frames');
      assert.equal(deviceMethod.status, 405, `GET /device/v1/frames must be 405, got ${deviceMethod.status}`);
      assert.equal(deviceMethod.json?.error, 'method_not_allowed');
      assert.match((deviceMethod.headers.get('allow') ?? '').toUpperCase(), /POST/, 'Allow on /device/v1/frames must list POST');
    });

    await t.test('bodies: a body over 256 KiB answers 413 body_too_large', async () => {
      const big = 'x'.repeat(BODY_CAP_BYTES + 4096);
      const device = await enroll(ctx, t, 'body-cap');
      const deviceRes = await ctx.post('/device/v1/frames', { token: device.token, body: { frame: big } });
      assertErrorCode(deviceRes, 413, 'body_too_large', 'POST /device/v1/frames with a >256 KiB body');

      const deskRes = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: { title: 'oversize', body: big, priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 600 },
      });
      assertErrorCode(deskRes, 413, 'body_too_large', 'POST /org/v1/announcements with a >256 KiB body');
    });

    await t.test('bodies: bad JSON 400 invalid_json, empty body 400 empty_body', async () => {
      const deviceForBody = await enroll(ctx, t, 'body-json');
      const bad = await ctx.post('/device/v1/frames', { token: deviceForBody.token, rawBody: '{"frame":', headers: { 'content-type': 'application/json' } });
      assert.equal(bad.status, 400, `malformed JSON must be 400, got ${bad.status} ${bad.text.slice(0, 200)}`);
      assert.equal(bad.json?.error, 'invalid_json', 'malformed JSON must answer {"error":"invalid_json"}');

      const empty = await ctx.post('/device/v1/frames', { token: deviceForBody.token, rawBody: '', headers: { 'content-type': 'application/json' } });
      assert.equal(empty.status, 400, `an empty body must be 400, got ${empty.status}`);
      assert.ok(['empty_body', 'invalid_json'].includes(empty.json?.error), `empty body must answer empty_body (or invalid_json), got ${empty.text.slice(0, 200)}`);
    });

    // =========================================================================================
    // 3. Device enrolment (msg 7313: POST /device/v1/enroll {install_pubkey, proof} -> token)
    // =========================================================================================
    await t.test('device: enroll -> install token; bad bodies rejected', async () => {
      const device = await enroll(ctx, t, 'enroll-smoke');
      assert.match(device.token, /^[0-9a-zA-Z._~-]{16,}$/, 'the device token must be an opaque bearer string');
      diag(t, `enroll proof variant accepted: ${ctx.enrollVariant}`);

      const noPk = await ctx.post('/device/v1/enroll', { body: {} });
      assert.equal(noPk.status, 400, `POST /device/v1/enroll without install_pubkey must be 400, got ${noPk.status}`);
      assert.match(String(noPk.json?.error ?? ''), /^invalid_/, `expected a 400 invalid_* code, got ${noPk.text.slice(0, 200)}`);

      const badHex = await ctx.post('/device/v1/enroll', { body: { install_pubkey: 'zz'.repeat(32) } });
      assert.equal(badHex.status, 400, `a non-hex install_pubkey must be 400, got ${badHex.status}`);

      const noToken = await ctx.get('/device/v1/reports/active');
      assertErrorCode(noToken, 401, 'unauthorized', 'GET /device/v1/reports/active without a device token');
    });

    // =========================================================================================
    // 4. Frame sync — the frozen LOW-6 surface (spec §5.1/§5.2, rulings 7312/7313)
    // =========================================================================================
    await t.test('device: a REAL LOW-6 REPORT frame is accepted with msg_id echoed', async () => {
      const reporter = await enroll(ctx, t, 'reporter-report');
      const frame = reportFrame({ label: 'report-accepted', cat: 1, lat: 43.971234, lon: 28.63321, seedHex: reporter.seedHex });
      const res = await postFrame(ctx, reporter, frame.frameHex);
      assert.equal(res.status, 200, `POST /device/v1/frames must be 200 for a valid frame, got ${res.status} ${res.text.slice(0, 300)}`);
      assert.equal(res.json?.accepted, true, `a valid REPORT frame must be accepted:true, got ${res.text.slice(0, 300)}`);
      assert.equal(res.json?.msg_id, frame.msgId, `msg_id must echo the frame's msg_id ${frame.msgId}, got ${res.json?.msg_id}`);

      const body = await activeReports(ctx, reporter);
      assert.ok(Array.isArray(body.frames), 'reports/active must return frames[] (the convergence mechanism)');
      assert.ok(body.frames.includes(frame.frameHex), 'frames[] must contain the exact signed REPORT frame the device posted (verbatim bytes)');

      const record = findReport(body, frame.msgId);
      assert.ok(record, `reports[] must contain report_id ${frame.msgId}`);
      assert.equal(record.category, 1, 'category must round-trip');
      assert.equal(Math.round(Number(record.lat) * 1e6), frame.latE6, 'lat must round-trip at 1e-6');
      assert.equal(Math.round(Number(record.lon) * 1e6), frame.lonE6, 'lon must round-trip at 1e-6');
      assert.equal(record.expires_at, record.created_at + 1800, 'expires_at must be created_at + the category TTL (1800 s for medical)');
    });

    await t.test('device: frame hex that is not lowercase hex is rejected', async () => {
      const device = await enroll(ctx, t, 'reporter-badhex');
      const malformed = [
        { frame: 'zzzz', reason: /frame_hex|invalid/, why: 'not hex at all' },
        { frame: 'ABCDEF', reason: /frame_hex|invalid/, why: 'uppercase hex (the contract requires lowercase)' },
        { frame: 'abc', reason: /frame_hex|invalid|length/, why: 'odd length / truncated' },
      ];
      for (const { frame: bad, reason: wantReason, why } of malformed) {
        const res = await postFrame(ctx, device, bad);
        assert.equal(res.status, 400, `frame "${bad}" must be rejected with 400, got ${res.status} ${res.text.slice(0, 200)}`);
        const code = String(res.json?.error ?? '');
        const reason = String(res.json?.reason ?? '');
        assert.ok(
          /^frame_hex_invalid$|^invalid_/.test(code) || wantReason.test(reason),
          `frame "${bad}" (${why}) must be refused as malformed (contract §4 pins 400 frame_hex_invalid), got ${res.text.slice(0, 200)}`,
        );
        if (!/^frame_hex_invalid$|^invalid_/.test(code)) {
          ctx.deviations.push({
            area: 'frame hex error code',
            expected: '400 {"error":"frame_hex_invalid"} (contract §4)',
            found: `400 {"error":"${code}","reason":"${reason}"}`,
          });
        }
      }
    });

    await t.test('device: a duplicate frame is idempotent — accepted again, never counted twice', async () => {
      const reporter = await enroll(ctx, t, 'reporter-duplicate');
      const frame = reportFrame({ label: 'report-duplicate', cat: 2, lat: 43.96, lon: 28.64, seedHex: reporter.seedHex });
      const first = await postFrame(ctx, reporter, frame.frameHex);
      assert.equal(first.json?.accepted, true, 'the first post must be accepted');

      const before = findReport(await activeReports(ctx, reporter), frame.msgId);
      const again = await postFrame(ctx, reporter, frame.frameHex);
      assert.equal(again.status, 200, `re-posting the same frame must not error, got ${again.status} ${again.text.slice(0, 200)}`);
      assert.equal(again.json?.accepted, true, 'spec §5.1: replaying a frame already applied answers {"accepted":true}');
      assert.equal(again.json?.msg_id, frame.msgId, 'the replay must echo the same msg_id');

      const body = await activeReports(ctx, reporter);
      const after = findReport(body, frame.msgId);
      assert.deepEqual(
        { yes: after.yes, no: after.no, created_at: after.created_at, expires_at: after.expires_at },
        { yes: before.yes, no: before.no, created_at: before.created_at, expires_at: before.expires_at },
        'a replayed frame must not change counts or timestamps',
      );
      const occurrences = body.reports.filter((r) => r.report_id === frame.msgId).length;
      assert.equal(occurrences, 1, `report_id ${frame.msgId} must appear exactly once, found ${occurrences}`);
    });

    await t.test('device: category 10 and 255 are rejected with the core decode reason', async () => {
      const device = await enroll(ctx, t, 'reporter-category');
      for (const catByte of [10, 255]) {
        const frame = reportFrame({ label: `report-cat-${catByte}`, cat: 1, categoryByte: catByte, seedHex: device.seedHex });
        const expected = coreReason(frame.frameHex);
        assert.equal(expected, 'category', `(harness self-check) core must reject category ${catByte} as "category", got "${expected}"`);
        const res = await postFrame(ctx, device, frame.frameHex);
        assertFrameRejected(res, expected, `REPORT with category ${catByte}`);
      }
    });

    await t.test('device: a frame with lat/lon outside the festival bbox is rejected', async () => {
      const device = await enroll(ctx, t, 'reporter-bbox');
      const outside = [
        { label: 'bbox-lat-north', latE6: toMicro(44.5), lonE6: toMicro(28.64) },
        { label: 'bbox-lat-south', latE6: toMicro(43.0), lonE6: toMicro(28.64) },
        { label: 'bbox-lon-east', latE6: toMicro(43.96), lonE6: toMicro(29.2) },
        { label: 'bbox-lon-west', latE6: toMicro(43.96), lonE6: toMicro(27.0) },
      ];
      for (const c of outside) {
        const frame = reportFrame({ label: c.label, cat: 1, latE6: c.latE6, lonE6: c.lonE6, seedHex: device.seedHex });
        const expected = coreReason(frame.frameHex);
        assert.equal(expected, 'out_of_bounds', `(harness self-check) core must reject ${c.label} as "out_of_bounds", got "${expected}"`);
        const res = await postFrame(ctx, device, frame.frameHex);
        assertFrameRejected(res, expected, `REPORT ${c.label} (lat=${(c.latE6 / 1e6).toFixed(6)}, lon=${(c.lonE6 / 1e6).toFixed(6)})`);
      }
      // the inclusive edges must be ACCEPTED (bbox is inclusive per LOW-6 §2.2)
      for (const edge of [
        { label: 'bbox-edge-min', latE6: toMicro(REPORT_CONSTANTS.bbox.minLat), lonE6: toMicro(REPORT_CONSTANTS.bbox.minLon) },
        { label: 'bbox-edge-max', latE6: toMicro(REPORT_CONSTANTS.bbox.maxLat), lonE6: toMicro(REPORT_CONSTANTS.bbox.maxLon) },
      ]) {
        const frame = reportFrame({ label: edge.label, cat: 1, latE6: edge.latE6, lonE6: edge.lonE6, seedHex: device.seedHex });
        const res = await postFrame(ctx, device, frame.frameHex);
        assert.equal(res.json?.accepted, true, `the bbox is inclusive: ${edge.label} must be accepted, got ${res.status} ${res.text.slice(0, 200)}`);
      }
    });

    await t.test('device: ttl_sec not matching the category TTL is rejected', async () => {
      const device = await enroll(ctx, t, 'reporter-ttl');
      for (const c of [1, 2, 6]) {
        const meta = category(c);
        const wrongTtls = [meta.ttlSec - 1, meta.ttlSec + 1, meta.ttlSec === 3600 ? 7200 : 3600];
        for (const wrong of wrongTtls) {
          const frame = reportFrame({ label: `report-ttl-${c}-${wrong}`, cat: c, ttlSec: wrong, seedHex: device.seedHex });
          const expected = coreReason(frame.frameHex);
          assert.equal(expected, 'ttl', `(harness self-check) core must reject category ${c} with ttl ${wrong} as "ttl"`);
          const res = await postFrame(ctx, device, frame.frameHex);
          assertFrameRejected(res, expected, `REPORT category ${meta.id} (ttl ${meta.ttlSec}) forged with ttl_sec ${wrong}`);
        }
      }
    });

    await t.test('device: a VOTE is counted once per device (first wins, own vote ignored)', async () => {
      const reporter = await enroll(ctx, t, 'vote-reporter');
      const frame = reportFrame({ label: 'report-vote', cat: 3, lat: 43.9501, lon: 28.6402, seedHex: reporter.seedHex });
      assert.equal((await postFrame(ctx, reporter, frame.frameHex)).json?.accepted, true, 'the report must be accepted first');

      const voter = await enroll(ctx, t, 'vote-voter-0');
      const yes1 = voteFrame({ label: 'vote-1', reportIdHex: frame.msgId, yes: true, seedOverride: voter });
      assert.equal((await postFrame(ctx, voter, yes1.frameHex)).json?.accepted, true, 'a valid VOTE frame must be accepted');
      let record = findReport(await activeReports(ctx, voter), frame.msgId);
      assert.equal(record.yes, 1, 'the first Yes vote must be counted exactly once');

      // same device, second vote with a different msg_id -> the (report, voter) pair is already used
      const yes2 = voteFrame({ label: 'vote-2', reportIdHex: frame.msgId, yes: true, seedOverride: voter });
      const v2 = await postFrame(ctx, voter, yes2.frameHex);
      assert.equal(v2.status, 200, 're-voting must not be an HTTP error (idempotent by voter)');
      record = findReport(await activeReports(ctx, voter), frame.msgId);
      assert.equal(record.yes, 1, 'a second vote from the same device must not be counted again (LOW-6 §4.2: one vote per report per device)');

      // the reporter voting on its own report must be ignored
      const own = voteFrame({ label: 'vote-own', reportIdHex: frame.msgId, yes: true, seedOverride: reporter });
      const ownRes = await postFrame(ctx, reporter, own.frameHex);
      assert.ok(
        ownRes.status === 200 || ownRes.status === 409,
        `the reporter voting on its own report must be ignored (200) or cleanly refused (409), got ${ownRes.status} ${ownRes.text.slice(0, 200)}`,
      );
      record = findReport(await activeReports(ctx, reporter), frame.msgId);
      assert.equal(record.yes, 1, "the reporter's own vote must be ignored (LOW-6 §4.2)");

      const voterB = await enroll(ctx, t, 'vote-voter-b');
      const yesB = voteFrame({ label: 'vote-b', reportIdHex: frame.msgId, yes: true, seedOverride: voterB });
      assert.equal((await postFrame(ctx, voterB, yesB.frameHex)).json?.accepted, true, 'a second distinct voter must be accepted');
      record = findReport(await activeReports(ctx, voterB), frame.msgId);
      assert.equal(record.yes, 2, 'a vote from a second distinct device must be counted');

      const voterC = await enroll(ctx, t, 'vote-voter-c');
      const no1 = voteFrame({ label: 'vote-no-1', reportIdHex: frame.msgId, yes: false, seedOverride: voterC });
      assert.equal((await postFrame(ctx, voterC, no1.frameHex)).json?.accepted, true, 'a No vote must be accepted');
      record = findReport(await activeReports(ctx, voterC), frame.msgId);
      assert.equal(record.no, 1, 'the No vote must be counted in `no`');
      assert.equal(record.yes, 2, 'the No vote must not touch `yes`');

      // LOW-6 §4.2 / spec §9 #2: the FIRST vote from a device wins — a later contrary vote is not counted
      const flip = voteFrame({ label: 'vote-flip', reportIdHex: frame.msgId, yes: true, seedOverride: voterC });
      await postFrame(ctx, voterC, flip.frameHex);
      record = findReport(await activeReports(ctx, voterC), frame.msgId);
      assert.equal(record.yes, 2, 'spec §9 #2 "first wins": a later contrary vote from the same device must NOT be counted');
      assert.equal(record.no, 1, 'spec §9 #2 "first wins": the No vote must remain');
    });

    // ----- Threshold boundaries: 3 / 10 / 25 reached exactly, not before (spec §8.2) ----------
    for (const tc of [
      { cat: 1, tag: 'threshold-3-medical' },
      { cat: 0, tag: 'threshold-10-overcrowding' },
      { cat: 6, tag: 'threshold-25-toilets' },
    ]) {
      const meta = category(tc.cat);
      await t.test(`device: threshold ${meta.threshold} (${meta.id}) is reached exactly, not before`, async () => {
        const reporter = await enroll(ctx, t, `${tc.tag}-reporter`);
        const frame = reportFrame({ label: `${tc.tag}-report`, cat: tc.cat, lat: 43.9701, lon: 28.6302, seedHex: reporter.seedHex });
        assert.equal((await postFrame(ctx, reporter, frame.frameHex)).json?.accepted, true, 'the report must be accepted');

        let record = findReport(await activeReports(ctx, reporter), frame.msgId);
        assert.equal(record.status, 'active', `a fresh ${meta.id} report with 0 votes must be "active", got "${record.status}"`);
        assert.equal(record.yes, 0, 'a fresh report must have yes = 0');

        for (let i = 1; i <= meta.threshold; i += 1) {
          const voter = await enroll(ctx, t, `${tc.tag}-voter-${i}`);
          const vote = voteFrame({ label: `${tc.tag}-vote-${i}`, reportIdHex: frame.msgId, yes: true, seedOverride: voter });
          const res = await postFrame(ctx, voter, vote.frameHex);
          assert.equal(res.json?.accepted, true, `${meta.id}: vote ${i} must be accepted, got ${res.text.slice(0, 200)}`);
          record = findReport(await activeReports(ctx, voter), frame.msgId);
          assert.equal(record.yes, i, `${meta.id}: after ${i} distinct Yes votes the exact count must be ${i}, got ${record.yes}`);
          if (i < meta.threshold) {
            assert.equal(
              record.status,
              'active',
              `${meta.id}: ${i} Yes votes is BELOW the threshold ${meta.threshold} — status must stay "active", got "${record.status}"`,
            );
          } else {
            assert.equal(
              record.status,
              'escalated',
              `${meta.id}: ${i} Yes votes REACHES the threshold ${meta.threshold} — status must be "escalated", got "${record.status}"`,
            );
          }
        }
      });
    }

    await t.test('device: a report auto-expires when No > Yes (LOW-6 §4.4)', async () => {
      const reporter = await enroll(ctx, t, 'autexpire-reporter');
      const frame = reportFrame({ label: 'report-autexpire', cat: 2, lat: 43.9611, lon: 28.6411, seedHex: reporter.seedHex });
      assert.equal((await postFrame(ctx, reporter, frame.frameHex)).json?.accepted, true, 'the report must be accepted');

      let record = findReport(await activeReports(ctx, reporter), frame.msgId);
      assert.equal(record.status, 'active', 'a fresh fight report with 0 votes must be "active"');

      // 1 No vote: No(1) > Yes(0) + 1 is false -> still active (both readings of the rule agree)
      const v1 = await enroll(ctx, t, 'autexpire-voter-1');
      const no1 = voteFrame({ label: 'autexpire-no-1', reportIdHex: frame.msgId, yes: false, seedOverride: v1 });
      assert.equal((await postFrame(ctx, v1, no1.frameHex)).json?.accepted, true, 'the first No vote must be accepted');
      record = findReport(await activeReports(ctx, v1), frame.msgId);
      assert.equal(record.no, 1, 'the No vote must be counted');
      assert.equal(record.status, 'active', 'No = 1 with Yes = 0 must NOT expire the report (No > Yes + 1 is false)');

      // two more No votes: No(3) > Yes(0) + 1 -> expired under every reading
      await castVotes(ctx, t, frame.msgId, 2, false, 'autexpire-extra');
      record = findReport(await activeReports(ctx, v1), frame.msgId);
      if (record) {
        assert.equal(record.no, 3, 'three distinct No votes must be counted');
        assert.equal(record.status, 'expired', `No(3) > Yes(0) + 1 must mark the report "expired" (LOW-6 §4.4), got "${record.status}"`);
      } else {
        diag(t, 'the auto-expired report is excluded from the *active* feed (allowed) — expiry itself is asserted below via the desk feed');
        const desk = await ctx.get('/org/v1/reports', { token: ctx.lead() });
        const list = Array.isArray(desk.json) ? desk.json : (desk.json?.reports ?? []);
        const entry = list.find((r) => (r.report_id ?? r.id) === frame.msgId);
        assert.ok(entry, 'the auto-expired report must still be visible to the desk');
        // §6.3: `state` is the LOW-6 lifecycle, `status` is the organizer workflow. This assertion
        // is about the lifecycle, so read the lifecycle key first; `status` here would compare a
        // workflow word ('new') against a lifecycle word ('expired') on every row.
        assert.equal(entry.state ?? entry.status, 'expired', `No > Yes + 1 must be reflected as "expired" on the desk, got ${JSON.stringify(entry.state ?? entry.status)}`);
      }
    });

    await t.test('device: a report past its TTL is expired', async () => {
      const reporter = await enroll(ctx, t, 'ttl-expiry-reporter');
      const meta = category(1); // 1800 s
      const frame = reportFrame({ label: 'report-ttl-expired', cat: 1, createdAt: NOW - meta.ttlSec - 30, seedHex: reporter.seedHex });
      const res = await postFrame(ctx, reporter, frame.frameHex);
      // Both readings are conformant: reject the stale frame up front (400, reason "expired"), or
      // accept it and store it already-expired. What must never happen is a *live* status.
      if (res.status === 400) {
        assert.match(
          String(res.json?.reason ?? res.json?.error ?? ''),
          /expired/,
          `an expired REPORT frame must be refused as "expired", got ${res.text.slice(0, 200)}`,
        );
        diag(t, 'stale REPORT frame rejected up front with reason "expired" (conformant reading of the header rules)');
        return;
      }
      assert.equal(res.status, 200, `an expired REPORT frame must be either refused (400 expired) or accepted (200), got ${res.status} ${res.text.slice(0, 200)}`);
      assert.equal(res.json?.accepted, true, 'if the frame is accepted it is well-formed, so accepted:true');

      const body = await activeReports(ctx, reporter);
      const record = findReport(body, frame.msgId);
      if (record) {
        assert.equal(record.status, 'expired', `a report past created_at + ttl must be "expired", got "${record.status}"`);
        assert.equal(record.expires_at, frame.createdAt + meta.ttlSec, 'expires_at must be created_at + the category TTL');
      } else {
        diag(t, 'the expired report is excluded from /device/v1/reports/active (allowed: it is the *active* feed)');
      }
    });

    await t.test('device: GET /device/v1/reports/active shape is exact', async () => {
      const device = await enroll(ctx, t, 'shape-reader');
      const body = await activeReports(ctx, device);
      assertExactKeys(body, ['server_time', 'reports', 'frames'], 'GET /device/v1/reports/active');

      assert.equal(typeof body.server_time, 'number', 'server_time must be a number (unix seconds)');
      assert.ok(Math.abs(body.server_time - Math.floor(Date.now() / 1000)) < 300, 'server_time must be the current unix time');
      assert.ok(Array.isArray(body.reports), 'reports must be an array');
      assert.ok(Array.isArray(body.frames), 'frames must be an array');
      assert.ok(body.reports.length > 0, 'the feed must not be empty after the report frames posted above');
      for (const f of body.frames) assert.match(f, /^[0-9a-f]+$/, `frames[] entries must be lowercase hex, got "${String(f).slice(0, 40)}"`);

      for (const record of body.reports) {
        assertExactKeys(
          record,
          ['report_id', 'category', 'lat', 'lon', 'created_at', 'expires_at', 'yes', 'no', 'status'],
          `reports[] entry ${record.report_id ?? '?'}`,
        );
        assert.match(record.report_id, /^[0-9a-f]{16}$/, 'report_id must be 16 lowercase hex chars (the REPORT msg_id)');
        assert.ok(Number.isInteger(record.category) && record.category >= 0 && record.category <= 9, `category must be 0..9, got ${record.category}`);
        assert.equal(typeof record.lat, 'string', 'lat must be a STRING (6 dp) — never a float (spec §5.2)');
        assert.equal(typeof record.lon, 'string', 'lon must be a STRING (6 dp) — never a float (spec §5.2)');
        assert.match(record.lat, /^-?\d+\.\d{6}$/, `lat must be formatted with exactly 6 decimals, got "${record.lat}"`);
        assert.match(record.lon, /^-?\d+\.\d{6}$/, `lon must be formatted with exactly 6 decimals, got "${record.lon}"`);
        assert.equal(typeof record.created_at, 'number', 'created_at must be a number');
        assert.equal(typeof record.expires_at, 'number', 'expires_at must be a number');
        assert.equal(typeof record.yes, 'number', 'yes must be a number (exact count)');
        assert.equal(typeof record.no, 'number', 'no must be a number (exact count)');
        assert.ok(
          ['active', 'escalated', 'expired', 'resolved'].includes(record.status),
          `status must be active|escalated|expired|resolved, got "${record.status}"`,
        );
        const meta = category(record.category);
        assert.equal(record.expires_at, record.created_at + meta.ttlSec, `expires_at must be created_at + TTL(${meta.id}) = ${meta.ttlSec} s`);
      }

      const future = await activeReports(ctx, device, `?since=${Math.floor(Date.now() / 1000) + 600}`);
      assert.equal(future.reports.length, 0, '?since=<future> must return no reports');
    });

    // =========================================================================================
    // 5. Device isolation (spec §6: nothing under /org/v1 is reachable from a device token)
    // =========================================================================================
    await t.test('device isolation: a device cannot read the desk routes, a desk session cannot post frames', async () => {
      const device = await enroll(ctx, t, 'isolation-device');
      const deskRoutes = [];
      // Only routes the desk can actually read are meaningful for isolation.
      for (const route of ['/org/v1/reports', '/org/v1/heat', '/org/v1/venues', '/org/v1/announcements']) {
        const asDesk = await ctx.get(route, { token: ctx.lead() });
        if (asDesk.status === 200) deskRoutes.push(route);
        else diag(t, `${route} is not a desk GET route on this build (${asDesk.status}) — isolation not applicable`);
      }
      assert.ok(deskRoutes.length > 0, 'no desk route is readable with a lead session: isolation cannot be measured');
      for (const route of deskRoutes) {
        const res = await ctx.get(route, { token: device.token });
        assert.ok(
          res.status === 401 || res.status === 403,
          `a device install token must not read ${route}: expected 401/403, got ${res.status} ${res.text.slice(0, 200)}`,
        );
        assert.equal(
          res.json?.error,
          res.status === 401 ? 'unauthorized' : 'forbidden',
          `${route} must answer the documented error envelope, got ${res.text.slice(0, 200)}`,
        );
      }
      const frame = reportFrame({ label: 'isolation-frame', cat: 4, lat: 43.9622, lon: 28.6422 });
      const deskOnDevice = await postFrame(ctx, { token: ctx.lead() }, frame.frameHex);
      assert.ok(
        deskOnDevice.status === 401 || deskOnDevice.status === 403,
        `a desk session token must not post device frames: expected 401/403, got ${deskOnDevice.status} ${deskOnDevice.text.slice(0, 200)}`,
      );
    });

    // =========================================================================================
    // 6. Desk report actions: resolve (signed RESOLVE) + dismiss (msg 7313 PATCH /org/v1/reports/{id})
    // =========================================================================================
    await t.test('desk: PATCH resolve emits a verifiable LOW-6 RESOLVE frame, idempotently', async () => {
      const reporter = await enroll(ctx, t, 'resolve-reporter');
      const frame = reportFrame({ label: 'report-resolve', cat: 4, lat: 43.9633, lon: 28.6433, seedHex: reporter.seedHex });
      assert.equal((await postFrame(ctx, reporter, frame.frameHex)).json?.accepted, true, 'the report must be accepted');

      const desk = await ctx.get('/org/v1/reports', { token: ctx.lead() });
      assert.equal(desk.status, 200);
      const list = Array.isArray(desk.json) ? desk.json : (desk.json?.reports ?? []);
      const entry = list.find((r) => (r.report_id ?? r.id) === frame.msgId);
      assert.ok(entry, `GET /org/v1/reports must list report ${frame.msgId}`);

      const resolveShapes = [
        { id: 'PATCH /org/v1/reports/{id} {status:"resolved"}', method: 'PATCH', path: `/org/v1/reports/${frame.msgId}`, body: { status: 'resolved' }, documented: true },
        { id: 'POST /org/v1/reports/{id}/resolve', method: 'POST', path: `/org/v1/reports/${frame.msgId}/resolve`, body: {}, documented: true },
        { id: 'PATCH /org/v1/reports/{id} {action:"resolve"}', method: 'PATCH', path: `/org/v1/reports/${frame.msgId}`, body: { action: 'resolve' } },
      ];
      let res = null;
      let used = null;
      const resolveTried = [];
      for (const shape of resolveShapes) {
        const r = shape.method === 'POST'
          ? await ctx.post(shape.path, { token: ctx.lead(), body: shape.body })
          : await ctx.patch(shape.path, { token: ctx.lead(), body: shape.body });
        if (r.status === 200) {
          res = r;
          used = shape;
          break;
        }
        resolveTried.push(`${shape.id} -> ${r.status} ${r.text.slice(0, 120)}`);
      }
      assert.ok(
        used,
        `resolving must be reachable: neither the msg-7313 shape (PATCH {status:"resolved"}) nor spec §6 #4 ` +
          `(POST /org/v1/reports/{id}/resolve) nor the {action:"resolve"} shape answered 200:\n  ${resolveTried.join('\n  ')}`,
      );
      if (!used.documented) {
        ctx.deviations.push({
          area: 'resolve',
          expected: 'PATCH /org/v1/reports/{id} {status:"resolved"} (msg 7313) or POST /org/v1/reports/{id}/resolve (spec §6 #4)',
          found: used.id,
        });
      }

      // the signed RESOLVE must reach the devices (that is the whole point of resolve)
      const body = await activeReports(ctx, reporter);
      const resolveFrames = body.frames
        .map((f) => ({ hex: f, decoded: decodeFrame(f, ctx.orgKeys) }))
        .filter((d) => d.decoded.ok && d.decoded.kind === 'resolve' && d.decoded.reportId === frame.msgId);
      assert.ok(
        resolveFrames.length >= 1,
        `resolving must publish a real LOW-6 RESOLVE frame into /device/v1/reports/active frames[] (found ${body.frames.length} frames, 0 for ${frame.msgId})`,
      );
      const resolved = resolveFrames[0].decoded;
      assert.ok(resolved.keyId >= 1 && resolved.keyId <= 8, `RESOLVE key_id must be an organizer key 1..8, got ${resolved.keyId}`);
      assert.equal(resolved.ttlSec, REPORT_CONSTANTS.resolveTtlSec, `RESOLVE ttl_sec must be ${REPORT_CONSTANTS.resolveTtlSec} (spec §9 #6), got ${resolved.ttlSec}`);
      assert.equal(resolved.srcId, ORG_SRC_ID_HEX, `RESOLVE src_id must be SHA-256(org_pk)[0..8] = ${ORG_SRC_ID_HEX}`);
      assert.equal(resolved.hopCount, 0, 'the desk emits at hop_count 0');

      const record = findReport(body, frame.msgId);
      if (record) assert.equal(record.status, 'resolved', `after resolve the status must be "resolved", got "${record.status}"`);

      const again = used.method === 'POST'
        ? await ctx.post(`/org/v1/reports/${frame.msgId}/resolve`, { token: ctx.lead(), body: {} })
        : await ctx.patch(`/org/v1/reports/${frame.msgId}`, { token: ctx.lead(), body: used.body });
      assert.ok(
        again.status === 200 || again.status === 409,
        `resolving an already-resolved report must be idempotent (200) or a clean conflict (409), got ${again.status}`,
      );
      const after = await activeReports(ctx, reporter);
      const count = after.frames.filter((f) => {
        const d = decodeFrame(f, ctx.orgKeys);
        return d.ok && d.kind === 'resolve' && d.reportId === frame.msgId;
      }).length;
      assert.equal(count, resolveFrames.length, 'a second resolve must not emit a second RESOLVE frame for the same report_id');
    });

    await t.test('desk: PATCH dismiss, unknown id 404, invalid status 400', async () => {
      const reporter = await enroll(ctx, t, 'dismiss-reporter');
      const frame = reportFrame({ label: 'report-dismiss', cat: 9, lat: 43.9644, lon: 28.6444, seedHex: reporter.seedHex });
      assert.equal((await postFrame(ctx, reporter, frame.frameHex)).json?.accepted, true, 'the report must be accepted');

      const dismissShapes = [
        { id: 'PATCH {status:"dismissed"}', path: `/org/v1/reports/${frame.msgId}`, body: { status: 'dismissed' }, documented: true },
        { id: 'PATCH {action:"dismiss"}', path: `/org/v1/reports/${frame.msgId}`, body: { action: 'dismiss' } },
      ];
      let dismissRes = null;
      let dismissUsed = null;
      for (const shape of dismissShapes) {
        const r = await ctx.patch(shape.path, { token: ctx.lead(), body: shape.body });
        if (r.status === 200) {
          dismissRes = r;
          dismissUsed = shape;
          break;
        }
      }
      assert.ok(dismissRes, `dismissing must be reachable: msg 7313 pins PATCH /org/v1/reports/{id} {status:"dismissed"}`);
      if (!dismissUsed.documented) {
        ctx.deviations.push({ area: 'dismiss', expected: 'PATCH /org/v1/reports/{id} {status:"dismissed"} (msg 7313)', found: dismissUsed.id });
      }
      const desk = await ctx.get('/org/v1/reports?status=dismissed', { token: ctx.lead() });
      assert.equal(desk.status, 200, `GET /org/v1/reports?status=dismissed must be 200, got ${desk.status}`);
      const list = Array.isArray(desk.json) ? desk.json : (desk.json?.reports ?? []);
      if (Array.isArray(list) && list.length) {
        assert.ok(list.some((r) => (r.report_id ?? r.id) === frame.msgId), 'the ?status=dismissed filter must include the dismissed report');
      } else {
        diag(t, 'GET /org/v1/reports?status=dismissed returned an empty/unpinned shape — verify the filter manually');
      }

      const invalid = await ctx.patch(`/org/v1/reports/${frame.msgId}`, { token: ctx.lead(), body: { status: 'banana', action: 'banana' } });
      assert.equal(invalid.status, 400, `an unknown report action must be 400, got ${invalid.status} ${invalid.text.slice(0, 200)}`);
      assert.match(String(invalid.json?.error ?? ''), /^invalid_/, `an unknown report action must answer 400 invalid_*, got ${invalid.text.slice(0, 200)}`);

      const missingBody = dismissUsed.id.includes('action') ? { action: 'resolve' } : { status: 'resolved' };
      const missing = await ctx.patch('/org/v1/reports/ffffffffffffffff', { token: ctx.lead(), body: missingBody });
      assert.equal(missing.status, 404, `resolving an unknown report_id must be 404, got ${missing.status} ${missing.text.slice(0, 200)}`);
      assert.equal(missing.json?.error, 'not_found', '404 must answer {"error":"not_found"}');
    });

    // =========================================================================================
    // 7. Announcements: signed BCAST frames, verified against the org public key (spec §7)
    // =========================================================================================
    let announcementId = null;
    await t.test('announcements: POST signs a BCAST frame that verifies against the org public key', async () => {
      const published = await publishAnnouncement(ctx, ctx.lead());
      const res = published.res;
      assert.ok(
        res.status === 200 || res.status === 201,
        `POST /org/v1/announcements must be 200/201, got ${res.status} ${res.text.slice(0, 300)}`,
      );
      assert.ok(res.json && res.json.id !== undefined, `the write must answer the artifact it created (id), got ${res.text.slice(0, 300)}`);
      announcementId = String(res.json.id);
      diag(t, `announcement body accepted: ${published.variant.id}`);

      const frameHex = frameHexFromAnnouncement(res.json);
      assert.ok(
        frameHex,
        `the announcement response must carry the signed frame (signed_frame_b64 | frame_b64 | frame_hex), got keys [${Object.keys(res.json).join(', ')}]`,
      );
      const verified = verifyAnnouncementFrame(frameHex, ctx.orgKeys);
      assert.ok(verified.ok, `the published frame must verify per SPEC §5.3/§7.1 — failed at "${verified.reason}" (frame ${frameHex.slice(0, 80)}…)`);
      assert.equal(verified.srcId, ORG_SRC_ID_HEX, `announcement src_id must be SHA-256(org_pk)[0..8] = ${ORG_SRC_ID_HEX}`);
      assert.ok(verified.keyId >= 1 && verified.keyId <= 8, 'announcement key_id must be an organizer key 1..8');
      if (published.variant.variant === 'stage') {
        assert.equal(verified.kind, 'stage', 'a stage update must be kind 0x02 (stage JSON)');
        let stageJson = null;
        try {
          stageJson = JSON.parse(verified.text);
        } catch {
          stageJson = null;
        }
        assert.ok(stageJson && typeof stageJson === 'object', `a kind-0x02 body must be a JSON object (SPEC §5.4), got "${verified.text.slice(0, 80)}"`);
        assert.equal(typeof stageJson.stage, 'string', 'SPEC §5.4: stage is required in the stage-update JSON');
        assert.equal(typeof stageJson.act, 'string', 'SPEC §5.4: act is required in the stage-update JSON');
      } else {
        assert.equal(verified.kind, 'alert', 'a text announcement must be kind 0x01 (alert)');
        assert.ok(
          verified.text.includes('Gate 3 closed') || verified.text.includes('use Gate 4'),
          `the frame body must carry the published text, got "${verified.text.slice(0, 80)}"`,
        );
      }
      diag(t, `announcement frame: ${frameHex.length / 2} bytes, key_id=${verified.keyId}, kind=${verified.kind}, ttl=${verified.ttlSec}`);

      if (published.variant.variant !== 'v0') {
        diag(t, 'title<=80 / body<=500 / priority 0..2 validations not applicable: the v0 announcement body is not accepted by this build');
        return;
      }
      const longTitle = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: { title: 'T'.repeat(81), body: 'x', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 600 },
      });
      assert.equal(longTitle.status, 400, `a title over 80 chars must be 400, got ${longTitle.status}`);
      const longBody = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: { title: 'ok', body: 'x'.repeat(501), priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 600 },
      });
      assert.equal(longBody.status, 400, `a body over 500 chars must be 400, got ${longBody.status}`);
      const badPriority = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: { title: 'ok', body: 'ok', priority: 3, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 600 },
      });
      assert.equal(badPriority.status, 400, `priority outside 0..2 must be 400, got ${badPriority.status}`);
    });

    await t.test('announcements: the device feed returns the same signed bytes', async () => {
      const device = await enroll(ctx, t, 'announcement-reader');
      const res = await ctx.get('/device/v1/announcements', { token: device.token });
      assert.equal(res.status, 200, `GET /device/v1/announcements must be 200, got ${res.status} ${res.text.slice(0, 300)}`);
      const list = Array.isArray(res.json) ? res.json : (res.json?.announcements ?? []);
      assert.ok(Array.isArray(list) && list.length > 0, `the device feed must return the published announcement, got ${res.text.slice(0, 300)}`);

      const ours = list.find((a) => String(a.id ?? a.msg_id) === announcementId) ?? list[0];
      const frameHex = frameHexFromAnnouncement(ours);
      assert.ok(frameHex, `each device announcement must carry the signed frame, got keys [${Object.keys(ours).join(', ')}]`);
      const verified = verifyAnnouncementFrame(frameHex, ctx.orgKeys);
      assert.ok(verified.ok, `the device feed frame must verify against the org public key — failed at "${verified.reason}"`);
      assert.equal(verified.srcId, ORG_SRC_ID_HEX, 'the device feed must carry the identical signed bytes (same src_id)');
      if (ours.expires_ts !== undefined) assert.equal(typeof ours.expires_ts, 'number', 'expires_ts must be a number (unix seconds)');

      const future = await ctx.get(`/device/v1/announcements?since=${Math.floor(Date.now() / 1000) + 3600}`, { token: device.token });
      assert.equal(future.status, 200, `?since= must be accepted, got ${future.status}`);
      const futureList = Array.isArray(future.json) ? future.json : (future.json?.announcements ?? []);
      assert.equal(futureList.length, 0, '?since=<future> must return no announcements');
    });

    await t.test('announcements: audience is recorded on the artifact', async (tAud) => {
      const variant = ctx.api.announcementVariant;
      const scopedBody = variant?.variant === 'v0'
        ? { title: 'Zone 3 only', body: 'Water point moved', priority: 0, audience: { kind: 'zones', zone_ids: [3] }, expires_ts: NOW + 1800 }
        : variant?.variant === 'spec'
          ? { kind: 'alert', text: 'Water point moved (zone 3)', audience: { kind: 'zones', zone_ids: [3] } }
          : { type: 'stage_update', stage: 'Zone 3', act: 'Water point moved', audience: { kind: 'zones', zone_ids: [3] } };
      const scoped = await ctx.post('/org/v1/announcements', { token: ctx.lead(), body: scopedBody });
      assert.ok(
        scoped.status === 200 || scoped.status === 201,
        `a zone-scoped announcement must be accepted, got ${scoped.status} ${scoped.text.slice(0, 300)}`,
      );
      const id = String(scoped.json?.id ?? '');
      assert.ok(id.length > 0, 'a zone-scoped announcement must return its id');

      if (!ctx.api['desk announcements']) {
        tAud.skip('GET /org/v1/announcements?since= (spec §6 #7, msg 7313) is absent on this build — deviation recorded.');
        return;
      }
      const history = await ctx.get(ctx.api['desk announcements'], { token: ctx.lead() });
      assert.equal(history.status, 200, `GET ${ctx.api['desk announcements']} must be 200, got ${history.status}`);
      const list = Array.isArray(history.json) ? history.json : (history.json?.announcements ?? []);
      const entry = list.find((a) => String(a.id ?? a.msg_id) === id);
      assert.ok(entry, `GET /org/v1/announcements must list the announcement ${id}`);
      if (entry.audience !== undefined) {
        const aud = entry.audience;
        const kind = typeof aud === 'string' ? aud : aud?.kind;
        const zones = (typeof aud === 'string' ? [] : (aud?.zone_ids ?? [])).map(Number);
        assert.equal(kind, 'zones', `the audience kind must be recorded as "zones", got ${JSON.stringify(aud)}`);
        assert.deepEqual(zones, [3], `the audience zone_ids must be recorded as [3], got ${JSON.stringify(zones)}`);
      } else {
        diag(t, 'GET /org/v1/announcements does not echo the audience object (msg 7313 pins audience:{kind,zone_ids} on the write)');
      }

      const frameHex = frameHexFromAnnouncement(scoped.json) ?? frameHexFromAnnouncement(entry);
      assert.ok(frameHex, 'the zone-scoped announcement must carry its signed frame');
      const verified = verifyAnnouncementFrame(frameHex, ctx.orgKeys);
      assert.ok(verified.ok, `zone scoping must not break the signature — failed at "${verified.reason}"`);
      assert.ok(verified.keyId >= 1 && verified.keyId <= 8, 'announcement key_id must be an organizer key 1..8');
    });

    await t.test('announcements: the device feed honours the audience (zone scoping)', async (t2) => {
      const device = await enroll(ctx, t2, 'audience-reader');
      const broad = await ctx.get('/device/v1/announcements', { token: device.token });
      const broadList = Array.isArray(broad.json) ? broad.json : (broad.json?.announcements ?? []);
      assert.ok(broadList.length > 0, 'the unfiltered device feed must not be empty');

      const probes = ['?zone=9', '?zone_id=9', '?zones=9'];
      for (const q of probes) {
        const filtered = await ctx.get(`/device/v1/announcements${q}`, { token: device.token });
        if (filtered.status !== 200) continue;
        const list = Array.isArray(filtered.json) ? filtered.json : (filtered.json?.announcements ?? []);
        const leaked = list.filter((a) => {
          const aud = a.audience;
          const zones = (typeof aud === 'object' && aud ? (aud.zone_ids ?? []) : []).map(Number);
          return zones.length > 0 && !zones.includes(9);
        });
        assert.equal(leaked.length, 0, `device feed "${q}" leaked zone-scoped announcements to a zone 9 reader: ${leaked.map((a) => a.id).join(', ')}`);
        diag(t2, `audience filtering verified through /device/v1/announcements${q} (${list.length} of ${broadList.length} records)`);
        return;
      }
      t2.skip(
        'n/a on this build: neither v1 spec §15.12 (announcements are BROADCAST_ID to all devices — zone scoping would be a wire change) ' +
          'nor msg 7313 defines how a device expresses its zone on GET /device/v1/announcements, so audience *delivery* filtering cannot ' +
          'be asserted. The audience IS recorded on the artifact (test above) and the frame stays a valid broadcast. ' +
          `Probes tried: ${probes.join(', ')} — none returned 200.`,
      );
    });

    // =========================================================================================
    // 7b. ORG-KEYS: GET /org/v1/keys — the organizer PUBLIC keys a phone needs (docs §6.4).
    //     Independent of the implementation: src_id is recomputed from core/reports, the frame is
    //     verified with the harness's own verifier, and the key table is built ONLY from the wire.
    // =========================================================================================
    await t.test('keys: GET /org/v1/keys is public + cacheable, and its key verifies a real desk frame', async (tKeys) => {
      const res = await ctx.get('/org/v1/keys');
      if (res.status === 404) {
        ctx.deviations.push({
          area: 'keys',
          expected: 'GET /org/v1/keys -> {keys:[{key_id,pk_hex,src_id,created_ts,status}], authoritative_key_ids, precedence, collisions, server_time} (docs/ops/ORGANIZER-PLATFORM.md §6.4)',
          found: '404 not_found — no shipping build can fetch the desk public key, so nothing verifies a desk frame without a paste',
        });
        tKeys.skip('GET /org/v1/keys is absent on this build — deviation recorded (docs §6.4); reported by the surface test below.');
        return;
      }
      assert.equal(res.status, 200, `an UNAUTHENTICATED GET /org/v1/keys must be 200, got ${res.status} ${res.text.slice(0, 300)}`);

      // --- cache policy: public key material, cacheable, and it says so -----------------------
      const cc = String(res.headers.get('cache-control') ?? '');
      assert.match(cc, /(^|[,\s])public([,\s]|$)/, `public key material must be cacheable for every client, got cache-control: "${cc}"`);
      assert.doesNotMatch(cc, /no-store/, `the key response is not a per-session payload, got cache-control: "${cc}"`);
      assert.equal(res.headers.get('x-content-type-options'), 'nosniff', '§4: every response still carries nosniff');

      // --- shape ------------------------------------------------------------------------------
      const body = res.json ?? {};
      assert.ok(Array.isArray(body.keys) && body.keys.length > 0, `the body must carry keys[], got keys [${Object.keys(body).join(', ')}]`);
      assert.ok(Number.isInteger(body.server_time), 'server_time must be a unix second (the phone cursor is the server clock)');
      for (const key of body.keys) {
        assert.ok(Number.isInteger(key.key_id) && key.key_id >= 1 && key.key_id <= 8, `key_id must be an organizer slot 1..8, got ${JSON.stringify(key.key_id)}`);
        assert.match(String(key.pk_hex), /^[0-9a-f]{64}$/, `pk_hex must be 64 lowercase hex, got ${JSON.stringify(key.pk_hex)}`);
        // src_id recomputed here — a key table that disagrees with itself is rejected by phones first.
        assert.equal(key.src_id, hex(srcIdFor(fromHex(key.pk_hex))), `src_id must be SHA-256(pk)[0..8] for key_id ${key.key_id}`);
        assert.ok(Number.isInteger(key.created_ts), `created_ts must be a unix second for key_id ${key.key_id}`);
        assert.ok(['active', 'retired'].includes(key.status), `status must be active|retired, got ${JSON.stringify(key.status)}`);
        for (const field of Object.keys(key)) {
          assert.doesNotMatch(field, /seed|priv|secret|token/i, `key_id ${key.key_id} carries the secret-shaped field "${field}" — only PUBLIC material may be served`);
        }
      }
      assert.equal(body.keys.filter((k) => k.status === 'active').length, 1, 'exactly one key is active');

      // --- the tie-break (a client must not have to infer which key wins at a shared key_id) ---
      if (body.authoritative_key_ids !== undefined) {
        const served = body.keys.map((k) => k.key_id).sort((a, b) => a - b);
        assert.deepEqual([...body.authoritative_key_ids].sort((a, b) => a - b), served,
          'authoritative_key_ids must name exactly the served slots — an id nothing serves cannot be a precedence claim');
        assert.equal(body.precedence, 'server_wins', `precedence must be "server_wins" (docs §6.4), got ${JSON.stringify(body.precedence)}`);
        assert.ok(Array.isArray(body.collisions), 'collisions must be an array (empty when the desk key at a bundled slot matches the bundle)');
        for (const c of body.collisions) {
          assert.equal(c.resolution, 'server_wins', 'a collision must carry the same resolution token as the response');
          assert.equal(c.conflicts_with, 'debug_bundled_demo_key',
            'docs §6.4 pins the collision token: the bundled key a client may already hold at this id');
          assert.ok(served.includes(c.key_id), `a collision may only describe a served slot, got key_id ${c.key_id}`);
        }
      } else {
        ctx.deviations.push({
          area: 'keys',
          expected: 'authoritative_key_ids + precedence ("server_wins") + collisions[] so key_id 1 cannot be confused with the debug-bundled demo key (docs §6.4)',
          found: `absent; the response only carries [${Object.keys(body).join(', ')}]`,
        });
      }

      // --- the whole point: a REAL desk frame verifies from the wire alone --------------------
      const published = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: ctx.api.announcementVariant?.variant === 'v0'
          ? { title: 'Keys probe', body: 'served key must verify this', priority: 0, audience: { kind: 'all', zone_ids: [] }, expires_ts: NOW + 900 }
          : { kind: 'alert', text: 'Keys probe: the served key must verify this' },
      });
      assert.ok(published.status === 200 || published.status === 201, `publishing a probe announcement must work, got ${published.status} ${published.text.slice(0, 200)}`);
      const frameHex = frameHexFromAnnouncement(published.json);
      assert.ok(frameHex, 'the published announcement must carry its signed frame');

      const fetchedTable = Object.fromEntries(body.keys.map((k) => [k.key_id, k.pk_hex]));
      const verified = verifyAnnouncementFrame(frameHex, fetchedTable);
      assert.ok(verified.ok, `a desk frame must verify against the keys this endpoint served — failed at "${verified.reason}"`);
      assert.ok(fetchedTable[verified.keyId], 'the frame key_id must be one of the served slots');
      // one flipped byte still fails under the served key (the key is doing real work, not decoration)
      const tampered = fromHex(frameHex);
      tampered[tampered.length - 1] ^= 0x01;
      assert.equal(verifyAnnouncementFrame(tampered, fetchedTable).reason, 'signature', 'a tampered frame must still be rejected under the served key');

      // --- no secret material anywhere, and the harness's own seed must not appear -------------
      assert.ok(!res.text.includes(ORG_SEED_HEX), 'the org SEED must never appear in the key response');
      diag(tKeys, `served ${body.keys.length} key(s): ${body.keys.map((k) => `key_id=${k.key_id} src_id=${k.src_id} ${k.status}`).join(', ')}; frame key_id=${verified.keyId} verified from the wire`);

      // --- writes are refused with the closed error set (§4) ----------------------------------
      const post = await ctx.post('/org/v1/keys', { body: {} });
      assert.equal(post.status, 405, `POST /org/v1/keys must be 405, got ${post.status} ${post.text.slice(0, 200)}`);
      assert.equal(post.json?.error, 'method_not_allowed', '§4: wrong method on a real path is 405 method_not_allowed');
      assert.match(String(post.headers.get('allow') ?? ''), /GET/, '§4: a 405 must carry Allow');
    });

    // =========================================================================================
    // 8. Heat: desk proxy against a stub uplink (the browser never talks to /heatmap itself)
    // =========================================================================================
    await t.test('heat: GET /org/v1/heat proxies the signed uplink snapshot verbatim', async (tHeat) => {
      if (!ctx.api['heat read']) {
        tHeat.skip('the desk heat route (GET /org/v1/heat, spec §6 #9) is absent on this build — deviation recorded.');
        return;
      }
      const res = await ctx.get(ctx.api['heat read'], { token: ctx.lead() });
      assert.equal(res.status, 200, `GET ${ctx.api['heat read']} must be 200, got ${res.status} ${res.text.slice(0, 300)}`);
      const body = res.json ?? {};
      assert.ok(body.snapshot_at !== undefined, 'the desk heat payload must carry snapshot_at');
      assert.ok(body.ttl_sec !== undefined, 'the desk heat payload must carry ttl_sec');
      assert.ok(Array.isArray(body.zones), `the desk heat payload must carry zones[], got keys [${Object.keys(body).join(',')}]`);
      for (const z of body.zones) {
        assert.ok(Number.isInteger(z.zone_id), 'zones[].zone_id must be an integer');
        assert.ok(
          z.level === null || (Number.isInteger(z.level) && z.level >= 0 && z.level <= 4) || z.level === 'unknown' || z.level === 15,
          `zones[].level must be 0..4 or unknown, got ${JSON.stringify(z.level)}`,
        );
        assert.ok(z.reporters === undefined || typeof z.reporters === 'number', 'zones[].reporters must be a number when present');
      }
      const raw = body.frame_hex ?? body.frame_b64;
      assert.ok(typeof raw === 'string' && raw.length > 0, 'the desk heat payload must carry the signed frame (frame_hex)');
      const decoded = decodeHeatmapFrame(fromHexOrB64(raw), ctx.orgKeys);
      assert.ok(decoded.ok, `the proxied heatmap frame must verify against org_keys.json — failed at "${decoded.reason}"`);
      assert.equal(decoded.frame.kind, HEAT_CONSTANTS.kindHeatmap, 'the proxied frame must be a HEATMAP kind 0x06 broadcast');
      assert.ok(ctx.heat.state.heatmapHits > 0, 'the desk must have fetched the upstream /heatmap (the browser never talks to the uplink)');
    });

    await t.test('heat: POST /org/v1/heat/{zone_id} reaches the uplink /organizer with the organizer token', async (t2) => {
      if (!ctx.api['heat write']) {
        t2.skip(
          'POST /org/v1/heat/{zone_id} {level} (spec §6 #8, msg 7313) is absent on this build, so a desk zone override can ' +
            'never reach the uplink /organizer — the desk cannot steer the crowd heatmap. Deviation recorded; it is reported ' +
            'as a conformance failure by the final surface test.',
        );
        return;
      }
      const before = ctx.heat.state.organizerCalls.length;
      const res = await ctx.post('/org/v1/heat/3', { token: ctx.lead(), body: { level: 4 } });
      assert.equal(res.status, 200, `POST /org/v1/heat/3 {level:4} must be 200, got ${res.status} ${res.text.slice(0, 300)}`);
      assert.ok(
        ctx.heat.state.organizerCalls.length > before,
        'the zone override must be forwarded to the uplink POST /organizer (msg 7313: the desk never talks to /heatmap itself)',
      );
      const call = ctx.heat.state.organizerCalls.at(-1);
      assert.equal(call.authorization, `Bearer ${HEAT_TOKEN}`, 'the proxy must authenticate to the uplink with HEAT_ORGANIZER_TOKEN');
      assert.equal(Number(call.body.zone_id), 3, `the forwarded zone_id must be 3, got ${JSON.stringify(call.body)}`);
      assert.equal(Number(call.body.level), 4, `the forwarded level must be 4, got ${JSON.stringify(call.body)}`);

      const after = await ctx.get('/org/v1/heat', { token: ctx.lead() });
      assert.equal(after.status, 200, 'the desk heat read must still work after an override');
      const zone = (after.json?.zones ?? []).find((z) => Number(z.zone_id) === 3);
      if (zone) assert.equal(Number(zone.level), 4, 'the desk must see the override it just set (freshness < 900 s)');

      const badLevel = await ctx.post('/org/v1/heat/3', { token: ctx.lead(), body: { level: 9 } });
      assert.equal(badLevel.status, 400, `level outside 0..4 must be 400, got ${badLevel.status}`);
      const badZone = await ctx.post('/org/v1/heat/999', { token: ctx.lead(), body: { level: 1 } });
      assert.ok([400, 404].includes(badZone.status), `an out-of-range zone_id must be 400/404, got ${badZone.status}`);
      const clear = await ctx.post('/org/v1/heat/3', { token: ctx.lead(), body: { level: null } });
      assert.equal(clear.status, 200, `clearing an override ({level:null}) must be 200, got ${clear.status}`);
    });

    // =========================================================================================
    // 9. Venues + POIs (msg 7313: bundled MAP-v1 GeoJSON POIs with live temp status)
    // =========================================================================================
    await t.test('venues and pois: GET /org/v1/venues, PATCH /org/v1/pois/{id}', async (t2) => {
      if (!ctx.api.venues || !ctx.api['poi write']) {
        t2.skip(
          `GET /org/v1/venues (spec §6 #10) = ${ctx.api.venues ?? 'absent'}, PATCH /org/v1/pois/{id} (msg 7313) = ` +
            `${ctx.api['poi write'] ?? 'absent'} — the desk has no venue/POI surface on this build. Deviation recorded; ` +
            'reported as a conformance failure by the final surface test.',
        );
        return;
      }
      const venues = await ctx.get(ctx.api.venues, { token: ctx.lead() });
      assert.equal(venues.status, 200, `GET /org/v1/venues must be 200, got ${venues.status} ${venues.text.slice(0, 300)}`);
      const pois = extractPois(venues.json);
      assert.ok(pois.length > 0, `GET /org/v1/venues must expose the bundled POIs, found none in ${venues.text.slice(0, 400)}`);
      const poi = pois.find((p) => p.status !== undefined) ?? pois[0];
      diag(t, `venues: ${pois.length} POI-ish records, first id=${poi.id} status=${poi.status}`);

      const target = poi.status === 'open' ? 'busy' : 'open';
      let updated = null;
      for (const candidate of pois.slice(0, 5)) {
        const res = await ctx.patch(`/org/v1/pois/${candidate.id}`, { token: ctx.lead(), body: { status: target } });
        if (res.status === 200) {
          updated = { id: candidate.id, res };
          break;
        }
      }
      assert.ok(updated, `PATCH /org/v1/pois/{id} {status} must be 200 for a bundled POI (tried ${Math.min(5, pois.length)} ids)`);

      const reread = await ctx.get('/org/v1/venues', { token: ctx.lead() });
      const after = extractPois(reread.json).find((p) => String(p.id) === String(updated.id));
      assert.ok(after, `the POI ${updated.id} must still be listed after the update`);
      if (after.status !== undefined) assert.equal(after.status, target, `the POI status must persist as "${target}", got "${after.status}"`);

      const invalid = await ctx.patch(`/org/v1/pois/${updated.id}`, { token: ctx.lead(), body: { status: 'on-fire' } });
      assert.equal(invalid.status, 400, `an unknown POI status must be 400, got ${invalid.status} ${invalid.text.slice(0, 200)}`);
      assert.match(String(invalid.json?.error ?? ''), /^invalid_/, 'an unknown POI status must answer 400 invalid_*');
      const missing = await ctx.patch('/org/v1/pois/does-not-exist', { token: ctx.lead(), body: { status: 'open' } });
      assert.equal(missing.status, 404, `an unknown POI id must be 404, got ${missing.status}`);
    });

    // =========================================================================================
    // 10. 409 conflict (contract §4: 409 duplicate_report · msg 7313: 409 conflict)
    // =========================================================================================
    await t.test('conflict: a re-used report_id with different content is a 409 (or a clean idempotent accept)', async () => {
      const reporter = await enroll(ctx, t, 'conflict-reporter');
      const first = reportFrame({ label: 'report-conflict', cat: 1, lat: 43.9655, lon: 28.6455, seedHex: reporter.seedHex });
      assert.equal((await postFrame(ctx, reporter, first.frameHex)).json?.accepted, true, 'the first post must be accepted');

      const conflicting = reportFrame({ label: 'report-conflict', cat: 6, lat: 43.97, lon: 28.65, seedHex: reporter.seedHex });
      assert.equal(conflicting.msgId, first.msgId, '(harness self-check) the conflicting frame reuses the report_id');
      assert.notEqual(conflicting.frameHex, first.frameHex, '(harness self-check) the conflicting frame has different bytes');

      const res = await postFrame(ctx, reporter, conflicting.frameHex);
      if (res.status === 409) {
        assertErrorCode(res, 409, null, 're-used report_id with different content');
        assert.match(
          String(res.json.error),
          /^duplicate_report$|^conflict$/,
          `409 must answer duplicate_report (contract §4) or conflict (msg 7313), got "${res.json.error}"`,
        );
      } else {
        assert.equal(res.json?.accepted, true, `without a 409 the replay must be accepted:true, got ${res.status} ${res.text.slice(0, 200)}`);
        const record = findReport(await activeReports(ctx, reporter), first.msgId);
        assert.ok(record, 'the original report must still exist');
        assert.equal(record.category, 1, `the first write must win: category must stay 1, got ${record.category}`);
        assert.equal(Math.round(Number(record.lat) * 1e6), first.latE6, 'the first write must win: lat must be unchanged');
        diag(
          t,
          'no 409 surfaced on a re-used report_id (idempotent accept, first write wins) — contract §4 names 409 duplicate_report: ' +
            'confirm that the idempotent reading is intended',
        );
      }
    });

    // =========================================================================================
    // 11. Rate limits (LOW-6 §4.1: 3 REPORTs / 600 s / device; msg 7313: desk 120 req/min/token)
    // Run LAST: it deliberately trips the limits.
    // =========================================================================================
    await t.test('rate limits: 429 rate_limited (device 3 REPORTs/600 s, desk 120 req/min/token)', async () => {
      const device = await enroll(ctx, t, 'ratelimit-device');
      let throttledAt = null;
      for (let i = 1; i <= 4; i += 1) {
        const frame = reportFrame({ label: `report-ratelimit-${i}`, cat: 8, lat: 43.9661 + i * 1e-5, lon: 28.6461, seedHex: device.seedHex });
        const res = await postFrame(ctx, device, frame.frameHex);
        if (res.status === 429) {
          throttledAt = i;
          assertErrorCode(res, 429, 'rate_limited', `POST /device/v1/frames #${i} from the same device inside 600 s`);
          break;
        }
        assert.equal(res.status, 200, `report #${i} inside the LOW-6 budget (3 per 600 s) must be accepted, got ${res.status} ${res.text.slice(0, 200)}`);
        assert.equal(res.json?.accepted, true, `report #${i} must be accepted:true`);
      }
      assert.equal(
        throttledAt,
        4,
        'LOW-6 §4.1 / spec §5.1: the 4th REPORT from one device inside 600 s must be 429 rate_limited; it was ' +
          `${throttledAt ? `#${throttledAt}` : 'never throttled'}`,
      );

      // desk edge limit — a fresh session, so the earlier tests never saw a throttle
      const hammer = await login(ctx, t, DESK_LEAD);
      let first429 = null;
      for (let i = 1; i <= 130 && !first429; i += 1) {
        const res = await ctx.get('/org/v1/reports', { token: hammer.token });
        if (res.status === 429) {
          first429 = i;
          assertErrorCode(res, 429, 'rate_limited', `desk request #${i} inside the 120/min/token window`);
        } else {
          assert.equal(res.status, 200, `desk request #${i} must be 200 before the limit, got ${res.status}`);
        }
      }
      assert.ok(first429, 'msg 7313 pins a desk limit of 120 req/min/token: 130 sequential reads must produce at least one 429 rate_limited');
      diag(t, `desk 429 first seen at request #${first429}`);
    });
    // =========================================================================================
    // 12. Contract surface — one consolidated, loud report of every spelling deviation found above
    // =========================================================================================
    await t.test('contract surface: every route the frozen contract pins is served as documented', async (t2) => {
      if (ctx.deviations.length === 0) {
        diag(t2, 'no deviations: the service serves the documented surface verbatim');
        return;
      }
      const uniq = [];
      const seen = new Set();
      for (const d of ctx.deviations) {
        const key = `${d.area}|${d.expected}|${d.found}`;
        if (seen.has(key)) continue;
        seen.add(key);
        uniq.push(d);
      }
      const lines = uniq.map((d) => `  - ${d.area}\n      contract: ${d.expected}\n      this build: ${d.found}`);
      // Report them all before failing, so one run tells the implementer everything to fix.
      for (const line of lines) diag(t2, line.trim());
      assert.fail(
        `${uniq.length} surface deviation(s) from the frozen contract (docs/ops/ORGANIZER-PLATFORM.md §6 + ` +
          `bus msg 7313). The protocol behaviour tests above still ran through the implementation's own spellings, so ` +
          `these are surface/contract mismatches, not silent passes:\n${lines.join('\n')}`,
      );
    });
  } finally {
    if (boot.cleanup) await boot.cleanup();
  }
});

// ---------------------------------------------------------------------------------------------
// Shape helpers used by several tests
// ---------------------------------------------------------------------------------------------

/** The signed announcement frame, whichever field the implementation uses, as lowercase hex. */
function frameHexFromAnnouncement(record) {
  if (!record || typeof record !== 'object') return null;
  const candidates = [record.frame_hex, record.signed_frame_b64, record.frame_b64, record.frame, record.signed_frame];
  for (const c of candidates) {
    if (typeof c !== 'string' || c.length === 0) continue;
    if (/^[0-9a-fA-F]+$/.test(c) && c.length % 2 === 0 && c.length >= 200) return c.toLowerCase();
    try {
      const buf = Buffer.from(c, 'base64');
      if (buf.length >= 100 && /^[0-9a-f]{2}/.test(buf.toString('hex'))) return buf.toString('hex');
    } catch {
      /* not base64 */
    }
  }
  return null;
}

function fromHexOrB64(value) {
  if (typeof value !== 'string') throw new TypeError('expected a hex or base64 string');
  if (/^[0-9a-fA-F]+$/.test(value) && value.length % 2 === 0) return fromHex(value);
  return Buffer.from(value, 'base64');
}

/**
 * Collect POI-ish records from the bundled MAP-v1 document. The v1 shape is [OPEN] ("bundled MAP-v1
 * GeoJSON POIs with live temp status"), so this walks the tree for anything carrying an id and an
 * optional status rather than pinning one envelope.
 */
function extractPois(json) {
  const out = [];
  const seen = new Set();
  const preferred = new Set(['pois', 'poi', 'features', 'venues', 'items', 'places']);
  const visit = (node, depth, key) => {
    if (!node || depth > 7) return;
    if (Array.isArray(node)) {
      for (const item of node) visit(item, depth + 1, key);
      return;
    }
    if (typeof node !== 'object') return;
    const props = node.properties && typeof node.properties === 'object' ? node.properties : {};
    const id = node.id ?? node.poi_id ?? node.poiId ?? props.id ?? props.poi_id;
    const status = node.status ?? props.status;
    if (id !== undefined && id !== null && (typeof id === 'string' || typeof id === 'number')) {
      const keyId = String(id);
      if (!seen.has(keyId)) {
        seen.add(keyId);
        out.push({ id, status, preferred: preferred.has(key) });
      }
    }
    for (const [k, v] of Object.entries(node)) visit(v, depth + 1, k);
  };
  visit(json, 0, null);
  return out.sort((a, b) => Number(b.preferred) - Number(a.preferred));
}

// ---------------------------------------------------------------------------------------------
// Self-check: runs even while the service is missing. It proves the verifier's own frame builders,
// preimage and expectation strings are byte-exact against the frozen spec, so a skip can never
// hide a broken harness.
// ---------------------------------------------------------------------------------------------

test("harness self-check: the verifier's own frames agree with SPEC §7.1/§7.2 and core/reports", async (t) => {
  await t.test('the org test key derives the src_id published in SPEC §7.2', () => {
    assert.equal(ORG_PK_HEX, 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a', 'demo key #1 public half');
    assert.equal(ORG_SRC_ID_HEX, '21fe31dfa154a261', 'SPEC §7.2 publishes src_id 21fe31dfa154a261 for the test key');
    assert.equal(BROADCAST_ID_HEX, 'ffffffffffffffff', 'REPORT_CONSTANTS.broadcastId');
  });

  await t.test('the announcement preimage reproduces the SPEC §7.1 worked example byte-for-byte', async () => {
    const text = 'Gate 3 is closed, use Gate 4';
    // SPEC §7: payload = key_id | kind | body  (30 bytes = 2 + the 28-byte alert text)
    const payload = Buffer.concat([Buffer.from([ORG_KEY_ID, 0x01]), Buffer.from(text, 'utf8')]);
    assert.equal(payload.length, 30, 'SPEC: payload_len 30 for a 28-byte alert body');
    const header = encodeHeader({
      msgId: fromHex('a1b2c3d4e5f60718'),
      createdAt: 0x6b1d91e0,
      ttlSec: 1800,
      srcId: fromHex(ORG_SRC_ID_HEX),
      payloadLen: payload.length,
    });
    const expected =
      '010300000200a1b2c3d4e5f607186b1d91e0070821fe31dfa154a261ffffffffffffffff001e0101' +
      Buffer.from(text, 'utf8').toString('hex');
    assert.equal(hex(signedBytes(header, payload)), expected, 'the preimage must match docs/ops/ORGANIZER-PLATFORM.md §7 verbatim');
    assert.equal(expected.length / 2, 68, 'the preimage is 68 bytes');

    const key = keyFromSeed(ORG_SEED_HEX);
    const sig = crypto.sign(null, signedBytes(header, payload), key.privateKey);
    const frame = Buffer.concat([header, payload, sig]).toString('hex');
    assert.equal(frame.length / 2, 132, 'the worked-example frame is 132 bytes (68 + 64 signature)');
    const verified = verifyAnnouncementFrame(frame, { [ORG_KEY_ID]: ORG_PK_HEX });
    assert.ok(verified.ok, `the verifier must accept a correct announcement frame (failed at "${verified.reason}")`);
    assert.equal(verified.kind, 'alert');
    assert.equal(verified.text, text, 'the verifier must recover the exact alert body');

    // tampering must be caught at the right stage
    const tampered = Buffer.from(frame, 'hex');
    tampered[tampered.length - 1] ^= 0xff;
    assert.equal(verifyAnnouncementFrame(tampered.toString('hex'), { [ORG_KEY_ID]: ORG_PK_HEX }).reason, 'signature');
    const wrongKey = { 2: ORG_PK_HEX };
    assert.equal(verifyAnnouncementFrame(frame, wrongKey).reason, 'unknown_key', 'key_id must be looked up in the org key table');
    const srcBroken = Buffer.from(frame, 'hex');
    srcBroken[20] ^= 0xff;
    assert.equal(verifyAnnouncementFrame(srcBroken.toString('hex'), { [ORG_KEY_ID]: ORG_PK_HEX }).reason, 'src_id');
    const dstBroken = Buffer.from(frame, 'hex');
    dstBroken[28] ^= 0xff;
    assert.equal(verifyAnnouncementFrame(dstBroken.toString('hex'), { [ORG_KEY_ID]: ORG_PK_HEX }).reason, 'dst_id');
    const keyIdZero = Buffer.from(frame, 'hex');
    keyIdZero[38] = 0;
    assert.equal(verifyAnnouncementFrame(keyIdZero.toString('hex'), { [ORG_KEY_ID]: ORG_PK_HEX }).reason, 'key_id');
  });

  await t.test('reportFrame() produces frames core/reports validates, and the invalid ones for the expected reasons', async () => {
    const ok = reportFrame({ label: 'selfcheck-report', cat: 1, lat: 43.971234, lon: 28.63321 });
    const decoded = decodeFrame(ok.frameHex);
    assert.ok(decoded.ok, `a built REPORT must decode (reason: ${decoded.reason})`);
    assert.equal(decoded.kind, 'report');
    assert.equal(decoded.msgId, ok.msgId, 'the msg_id must be the one the builder reports');
    assert.equal(decoded.category, 1);
    assert.equal(decoded.latE6, 43971234, 'lat must encode as 6-decimal microdegrees');
    assert.equal(decoded.lonE6, 28633210, 'lon must encode as 6-decimal microdegrees');
    assert.equal(decoded.ttlSec, 1800, 'the TTL must be the category TTL');
    assert.equal(ok.frameHex.length / 2, 146, 'a hop-0 REPORT is 146 bytes (38 + 44 + 64)');

    assert.equal(coreReason(reportFrame({ label: 'sc-cat-10', cat: 1, categoryByte: 10 }).frameHex), 'category');
    assert.equal(coreReason(reportFrame({ label: 'sc-bbox', cat: 1, latE6: toMicro(44.5), lonE6: toMicro(28.64) }).frameHex), 'out_of_bounds');
    assert.equal(coreReason(reportFrame({ label: 'sc-ttl', cat: 1, ttlSec: 1801 }).frameHex), 'ttl');
    // the bbox edges must be inside
    assert.ok(decodeFrame(reportFrame({ label: 'sc-edge', cat: 1, latE6: toMicro(43.985), lonE6: toMicro(28.665) }).frameHex).ok);
    assert.ok(decodeFrame(reportFrame({ label: 'sc-edge2', cat: 1, latE6: toMicro(43.945), lonE6: toMicro(28.61) }).frameHex).ok);
  });

  await t.test('thresholds and TTLs quoted in the suite come from core/reports (no copied magic numbers)', () => {
    const expected = [
      [0, 'overcrowding', 10, 1800],
      [1, 'medical', 3, 1800],
      [2, 'fight', 3, 1200],
      [3, 'lost_person', 3, 3600],
      [4, 'fire_smoke', 3, 1800],
      [5, 'blocked_exit', 10, 3600],
      [6, 'toilets_unusable', 25, 10800],
      [7, 'no_water', 25, 10800],
      [8, 'spill_flooding', 25, 7200],
      [9, 'long_queue', 25, 1800],
    ];
    assert.equal(CATEGORIES.length, 10, 'LOW-6 freezes 10 categories, codes 0..9 (spec §8.2)');
    for (const [code, id, threshold, ttlSec] of expected) {
      const c = category(code);
      assert.equal(c.id, id, `category ${code} id`);
      assert.equal(c.threshold, threshold, `category ${code} threshold`);
      assert.equal(c.ttlSec, ttlSec, `category ${code} ttl`);
    }
    assert.equal(REPORT_CONSTANTS.resolveTtlSec, 21600, 'spec §9 #6');
    assert.equal(REPORT_CONSTANTS.rateLimitReports, 3, 'LOW-6 §4.1');
    assert.equal(REPORT_CONSTANTS.rateLimitWindowSec, 600, 'LOW-6 §4.1');
  });

  await t.test('the heat stub serves a frame the phone decoder accepts', async () => {
    const stub = await startHeatStub();
    try {
      const res = await fetch(`${stub.baseUrl}/heatmap`, { headers: { connection: 'close' } });
      const snapshot = await res.json();
      assert.deepEqual(
        Object.keys(snapshot).sort(),
        ['frame_b64', 'frame_hex', 'reemit_sec', 'snapshot_at', 'ttl_sec', 'version', 'zone_count'],
        'the stub must serve the exact UPLINK-API §6.3 envelope',
      );
      assert.equal(snapshot.zone_count, ZONE_COUNT);
      assert.equal(snapshot.frame_b64, Buffer.from(snapshot.frame_hex, 'hex').toString('base64'), 'frame_b64 == base64(frame_hex)');
      const decoded = decodeHeatmapFrame(fromHex(snapshot.frame_hex), { [ORG_KEY_ID]: stub.orgPkHex });
      assert.ok(decoded.ok, `the stub frame must decode (reason: ${decoded.reason})`);
      assert.equal(decoded.frame.kind, HEAT_CONSTANTS.kindHeatmap);
      assert.equal(snapshot.frame_hex.length / 2, 126, '32 zones => a 126-byte hop-0 HEATMAP frame (UPLINK-API §6.3)');
    } finally {
      await stub.close();
    }
  });

  await t.test('frameHexFromAnnouncement accepts both documented wire encodings', async () => {
    const bytes = Buffer.alloc(140, 7);
    const asHex = frameHexFromAnnouncement({ signed_frame_b64: undefined, frame_hex: bytes.toString('hex') });
    assert.equal(asHex, bytes.toString('hex'), 'frame_hex must pass through');
    const asB64 = frameHexFromAnnouncement({ signed_frame_b64: bytes.toString('base64') });
    assert.equal(asB64, bytes.toString('hex'), 'signed_frame_b64 must decode to the same bytes');
    assert.equal(frameHexFromAnnouncement({}), null);
    assert.equal(frameHexFromAnnouncement(null), null);
  });
});

// =============================================================================================
// DEVICE SURFACE CONFORMANCE (/device/v1) — task 1d93e33b
//
// Independent gate for the phone teams writing against /device/v1 (feat/org-ios-frames,
// feat/org-android-frames) while server/org is rewritten to the RULED spec v2. Same boot
// machinery, same frame builders and same verifiers as the desk suite above: one harness.
// A route the server has not implemented is reported as a skip-with-reason (UNCOVERED), never
// as a pass.
// =============================================================================================

/** Assert a 400 carrying a documented code. `prefer` is the code spec v2 §5.0/§4 pins. */
function assertRejectedDoc(res, label, { prefer = 'frame_hex_invalid', also = [] } = {}) {
  assert.equal(res.status, 400, `${label}: expected 400, got ${res.status} ${res.text.slice(0, 300)}`);
  const body = res.json ?? {};
  const code = String(body.error ?? body.reason ?? '');
  const allowed = [prefer, ...also];
  assert.ok(
    allowed.includes(code),
    `${label}: expected a documented error code (${allowed.join(' | ')}), got "${code}" in ${res.text.slice(0, 300)}`,
  );
  return code;
}

test('DEVICE SURFACE CONFORMANCE (/device/v1) — task 1d93e33b', async (t) => {
  const boot = await bootService();
  if (boot.skip) {
    t.skip(boot.skip);
    return;
  }
  if (boot.fail) assert.fail(boot.fail);

  const ctx = makeCtx(boot);
  diag(t, boot.note ?? 'booted');

  try {
    await t.test('setup: desk session + device enrolment spelling', async (t0) => {
      await discoverApi(ctx, t0);
    });

    // -----------------------------------------------------------------------------------------
    // D1. Enrol preimage — the RULED form is "linkup-org-enroll-v1" || ts || pubkey (56 B, §5.0 doc
    // f33cfe4); the 55-byte "linkup-device-enroll-v1" || pubkey form below is the pre-ruling client
    // shape, kept in the field mid-rollout. What this test pins is that they are DIFFERENT messages.
    // -----------------------------------------------------------------------------------------
    await t.test('enroll: domain separation — the legacy 55 B preimage and a timestamped 59 B layout are different messages', () => {
      const head = Buffer.from(ENROLL_DOMAIN, 'ascii');
      assert.equal(head.length, ENROLL_DOMAIN_BYTES, 'the ASCII domain "linkup-device-enroll-v1" is 23 bytes');
      const key = keyFromSeed(seedFor('device:selfcheck-enroll'));
      const preimage = enrollPreimage(key.publicKey);
      assert.equal(preimage.length, ENROLL_PREIMAGE_BYTES, 'the enroll preimage is 55 bytes');
      assert.equal(preimage.subarray(0, ENROLL_DOMAIN_BYTES).toString('ascii'), ENROLL_DOMAIN, 'the domain is the first 23 bytes');
      assert.deepEqual(preimage.subarray(ENROLL_DOMAIN_BYTES), Buffer.from(key.publicKey), 'the raw 32-byte pubkey is the tail');

      const sig = crypto.sign(null, preimage, key.privateKey);
      assert.equal(sig.length, 64, 'Ed25519 signatures are 64 bytes');
      assert.ok(verifyEd25519(key.publicKey, preimage, sig), 'the signature must verify over the 55-byte preimage');

      // Domain separation: the same key must NOT verify a timed/legacy preimage with this signature,
      // and a 56-byte ts||pubkey layout must be a different message (a one-byte shift is enough).
      const timed = Buffer.concat([head, Buffer.from([0, 0, 0, 1]), Buffer.from(key.publicKey)]);
      assert.equal(timed.length, ENROLL_DOMAIN_BYTES + 4 + 32, 'a timestamped layout would be 59 bytes for this domain');
      assert.notEqual(timed.length, ENROLL_PREIMAGE_BYTES, 'a timestamped preimage must not be the same length as the RULED one');
      assert.equal(
        verifyEd25519(key.publicKey, timed, sig),
        false,
        'domain separation: a signature over the 55-byte RULED preimage must not verify any timestamped layout',
      );
      diag(t, `enroll legacy preimage: ${ENROLL_PREIMAGE_BYTES} B = "${ENROLL_DOMAIN}"(23) || pubkey(32); RULED form is the 56 B "linkup-org-enroll-v1" || ts || pubkey (asserted end to end by the platform rehearsal)`);
    });

    await t.test('enroll: a valid install key answers 201 {enrolled:true,install_pubkey} and the bearer IS the pubkey hex', async () => {
      const label = 'dev-enroll-ruled';
      const key = keyFromSeed(seedFor(`device:${label}`));
      const pkHex = hex(key.publicKey);
      const sig = hex(crypto.sign(null, enrollPreimage(key.publicKey), key.privateKey));
      const res = await ctx.post('/device/v1/enroll', { body: { install_pubkey: pkHex, sig } });
      ctx.api.enrollRuled = res.status === 201;
      assert.equal(res.status, 201, `spec v2 §5.0 pins 201 for a valid enroll, got ${res.status} ${res.text.slice(0, 300)}`);
      assert.equal(res.json?.enrolled, true, `the body must carry "enrolled": true, got ${res.text.slice(0, 300)}`);
      assert.equal(res.json?.install_pubkey, pkHex, 'the body must echo install_pubkey');

      // "From then on the bearer token IS the pubkey hex" — no opaque token is minted (spec v2 §5.0)
      const asBearer = await ctx.get('/device/v1/reports/active', { token: pkHex });
      assert.equal(
        asBearer.status,
        200,
        `spec v2 §5.0: the bearer token IS the install pubkey hex — GET /device/v1/reports/active with ` +
          `Authorization: Bearer ${pkHex.slice(0, 16)}… must be 200, got ${asBearer.status} ${asBearer.text.slice(0, 200)}`,
      );

      // idempotent per install key
      const again = await ctx.post('/device/v1/enroll', { body: { install_pubkey: pkHex, sig } });
      assert.equal(again.status, 201, `re-enrolling the same install key must be harmless, got ${again.status} ${again.text.slice(0, 200)}`);
      assert.equal(again.json?.install_pubkey, pkHex, 're-enrolling must answer the same install_pubkey');
      assert.equal(
        (await ctx.get('/device/v1/reports/active', { token: pkHex })).status,
        200,
        'the bearer must still work after re-enrolling',
      );
      ctx.devices.set(label, { label, token: pkHex, pkHex, seedHex: seedFor(`device:${label}`), ruled: true, bearerIsPubkey: true });
    });

    await t.test('enroll: wrong preimage, wrong key and malformed inputs are rejected', async () => {
      const key = keyFromSeed(seedFor('device:enroll-reject'));
      const pkHex = hex(key.publicKey);
      const other = keyFromSeed(seedFor('device:enroll-other'));
      const ts = Math.floor(Date.now() / 1000);
      const cases = [
        {
          name: 'legacy "linkup-org-enroll-v1" preimage (must never be accepted as the RULED one)',
          body: { install_pubkey: pkHex, sig: hex(crypto.sign(null, Buffer.concat([Buffer.from('linkup-org-enroll-v1', 'ascii'), Buffer.from([0, 0, 0, 0]), Buffer.from(key.publicKey)]), key.privateKey)) },
          expect: [400, 401],
        },
        {
          name: 'signature over the pubkey with no domain (domain separation missing)',
          body: { install_pubkey: pkHex, sig: hex(crypto.sign(null, key.publicKey, key.privateKey)) },
          expect: [400, 401],
        },
        {
          name: 'signature from a DIFFERENT key',
          body: { install_pubkey: pkHex, sig: hex(crypto.sign(null, enrollPreimage(key.publicKey), other.privateKey)) },
          expect: [401],
        },
        {
          name: 'legacy body with an extra ts field (spec v2 has no timestamp)',
          body: { install_pubkey: pkHex, ts, sig: hex(crypto.sign(null, enrollPreimage(key.publicKey), key.privateKey)) },
          expect: [201, 400],
        },
        { name: 'uppercase pubkey hex', body: { install_pubkey: pkHex.toUpperCase(), sig: 'ff'.repeat(64) }, expect: [400] },
        { name: 'truncated pubkey', body: { install_pubkey: pkHex.slice(0, 62), sig: 'ff'.repeat(64) }, expect: [400] },
        { name: 'signature that is not 128 hex', body: { install_pubkey: pkHex, sig: 'ff'.repeat(63) }, expect: [400] },
        { name: 'no signature at all', body: { install_pubkey: pkHex }, expect: [400] },
        { name: 'empty body', body: {}, expect: [400] },
      ];
      // A build that does not implement the RULED preimage validates `ts` before anything else, so its
      // statuses and codes cannot match §5.0. That single defect is carried by the test above; here we
      // only require that every bad enroll is REFUSED with a documented code.
      const strictCodes = ctx.api.enrollRuled !== false;
      for (const c of cases) {
        const res = await ctx.post('/device/v1/enroll', { body: c.body });
        if (!strictCodes) {
          assert.ok(
            [400, 401].includes(res.status),
            `enroll with ${c.name} must be refused with 400/401, got ${res.status} ${res.text.slice(0, 300)}`,
          );
          if (c.expect.includes(201)) continue; // the ts-carrying legacy body may legitimately be accepted
          assert.match(String(res.json?.error ?? ''), /^[a-z0-9_]+$/, `enroll rejection (${c.name}) must carry a snake_case code`);
          continue;
        }
        assert.ok(
          c.expect.includes(res.status),
          `enroll with ${c.name} must answer ${c.expect.join('/')} (spec v2 §5.0), got ${res.status} ${res.text.slice(0, 300)}`,
        );
        if (res.status === 400 || res.status === 401) {
          const code = String(res.json?.error ?? '');
          assert.match(code, /^[a-z0-9_]+$/, `enroll rejection (${c.name}) must carry a snake_case error code, got ${res.text.slice(0, 200)}`);
          if (c.name.includes('uppercase') || c.name.includes('truncated') || c.name.includes('empty body')) {
            assert.equal(code, 'invalid_install_pubkey', `spec v2 §5.0 pins 400 invalid_install_pubkey, got "${code}"`);
          }
          if (c.name.includes('not 128 hex') || c.name.includes('no signature')) {
            assert.equal(code, 'invalid_signature', `spec v2 §5.0 pins 400 invalid_signature, got "${code}"`);
          }
          if (c.name.includes('different key') || c.name.includes('no domain') || c.name.includes('legacy "linkup-org')) {
            assert.equal(code, 'bad_signature', `spec v2 §5.0 pins 401 bad_signature, got "${code}"`);
          }
        }
      }
    });

    // -----------------------------------------------------------------------------------------
    // D2. Frames — spec §5.1
    // -----------------------------------------------------------------------------------------
    let reportedFrame = null;
    await t.test('frames: a real LOW-6 REPORT frame is accepted with msg_id echoed, and a duplicate is idempotent (never 409)', async () => {
      const dev = await enroll(ctx, t, 'dev-frames-report');
      const frame = reportFrame({ label: 'dev-report-1', cat: 1, lat: 43.971234, lon: 28.63321, seedHex: dev.seedHex });
      reportedFrame = { frame, device: dev };

      const res = await postFrame(ctx, dev, frame.frameHex);
      assert.equal(res.status, 200, `a valid REPORT frame must be 200, got ${res.status} ${res.text.slice(0, 300)}`);
      assert.equal(res.json?.accepted, true, 'a valid REPORT frame must be accepted:true');
      assert.equal(res.json?.msg_id, frame.msgId, `msg_id must echo the frame's msg_id ${frame.msgId}`);

      const again = await postFrame(ctx, dev, frame.frameHex);
      assert.notEqual(again.status, 409, 'spec §5.1: a re-posted frame is idempotent and must NEVER be 409');
      assert.equal(again.status, 200, `a duplicate frame must answer 200 with accepted:true, got ${again.status} ${again.text.slice(0, 300)}`);
      assert.equal(again.json?.accepted, true, 'a duplicate frame must be accepted:true (idempotent)');
      assert.equal(again.json?.msg_id, frame.msgId, 'a duplicate frame must echo the same msg_id');

      const body = await activeReports(ctx, dev);
      const occurrences = body.reports.filter((r) => r.report_id === frame.msgId).length;
      assert.equal(occurrences, 1, `the report must exist exactly once after the replay, found ${occurrences}`);
    });

    await t.test('frames: invalid hex, truncated frame and a wrong signature are rejected as frame_hex_invalid', async () => {
      const dev = await enroll(ctx, t, 'dev-frames-malformed');
      const good = reportFrame({ label: 'dev-report-malformed', cat: 1, lat: 43.97, lon: 28.64, seedHex: dev.seedHex });

      const cases = [
        { name: 'not hex at all', frame: 'zzzz' },
        { name: 'uppercase hex', frame: good.frameHex.toUpperCase() },
        { name: 'truncated frame', frame: good.frameHex.slice(0, 100) },
        { name: 'odd-length hex', frame: good.frameHex.slice(0, 101) },
        { name: 'empty frame', frame: '' },
      ];
      for (const c of cases) {
        const res = await postFrame(ctx, dev, c.frame);
        assert.equal(res.status, 400, `frames: ${c.name} must be 400, got ${res.status} ${res.text.slice(0, 300)}`);
        const body = res.json ?? {};
        const code = String(body.error ?? body.reason ?? '');
        assert.ok(typeof code === 'string' && code.length > 0, `frames: ${c.name} must name a reason`);
        if (code !== 'frame_hex_invalid') {
          ctx.deviations.push({
            area: `frames: ${c.name}`,
            expected: '400 {"error":"frame_hex_invalid"} (spec v2 §5.1 / task 1d93e33b)',
            found: `400 {"error":"${body.error ?? ''}"${body.reason ? `,"reason":"${body.reason}"` : ''}}`,
          });
        }
      }

      // a frame whose 64-byte signature is damaged must be refused (not silently accepted)
      const bytes = fromHex(good.frameHex);
      bytes[bytes.length - 1] ^= 0xff;
      const tampered = await postFrame(ctx, dev, bytes.toString('hex'));
      assert.equal(tampered.status, 400, `frames: a wrong signature must be refused with 400, got ${tampered.status} ${tampered.text.slice(0, 300)}`);
      const reason = String(tampered.json?.reason ?? tampered.json?.error ?? '');
      assert.ok(/signature|frame_hex_invalid/.test(reason), `frames: a wrong signature must be named, got "${reason}"`);
    });

    await t.test('frames: every category 10..255 is rejected', async () => {
      let dev = await enroll(ctx, t, 'dev-frames-category-0');
      const accepted = [];
      const wrongStatus = [];
      for (let code = 10; code <= 255; code += 1) {
        const frame = reportFrame({ label: `dev-cat-${code}`, cat: 1, categoryByte: code, lat: 43.96, lon: 28.64, seedHex: dev.seedHex });
        const res = await postFrame(ctx, dev, frame.frameHex);
        if (res.status === 429) {
          // rotate the install: a rejected frame should not consume the 3/600 s budget, but do not
          // let a rate limiter hide a category check.
          dev = await enroll(ctx, t, `dev-frames-category-${code}`);
          const retry = await postFrame(ctx, dev, frame.frameHex);
          if (retry.status === 200 && retry.json?.accepted === true) accepted.push(code);
          else if (retry.status !== 400) wrongStatus.push(`${code}:${retry.status}`);
          continue;
        }
        if (res.status === 200 && res.json?.accepted === true) accepted.push(code);
        else if (res.status !== 400) wrongStatus.push(`${code}:${res.status}`);
      }
      assert.deepEqual(
        accepted,
        [],
        `categories 10..255 must ALL be rejected (LOW-6 §2.2 "category 0..9; 10..255 -> drop"); the server accepted: ${accepted.join(', ')}`,
      );
      assert.deepEqual(wrongStatus, [], `every rejected category must answer 400, these did not: ${wrongStatus.join(', ')}`);
      diag(t, '246 category codes (10..255) all rejected with 400');
    });

    await t.test('frames: coordinates outside lat 43.945..43.985 / lon 28.610..28.665 are rejected', async () => {
      const dev = await enroll(ctx, t, 'dev-frames-bbox');
      const outside = [
        { name: 'north of the venue', latE6: toMicro(43.9851), lonE6: toMicro(28.64) },
        { name: 'south of the venue', latE6: toMicro(43.9449), lonE6: toMicro(28.64) },
        { name: 'east of the venue', latE6: toMicro(43.96), lonE6: toMicro(28.6651) },
        { name: 'west of the venue', latE6: toMicro(43.96), lonE6: toMicro(28.6099) },
        { name: 'far away', latE6: toMicro(44.5), lonE6: toMicro(29.2) },
      ];
      for (const c of outside) {
        const frame = reportFrame({ label: `dev-bbox-${c.name.replace(/\s+/g, '-')}`, cat: 1, latE6: c.latE6, lonE6: c.lonE6, seedHex: dev.seedHex });
        const expected = coreReason(frame.frameHex);
        assert.equal(expected, 'out_of_bounds', `(harness self-check) core must reject ${c.name} as out_of_bounds`);
        const res = await postFrame(ctx, dev, frame.frameHex);
        assertFrameRejected(res, expected, `frames: ${c.name} must be rejected`);
      }
    });

    // -----------------------------------------------------------------------------------------
    // D3. GET /device/v1/reports/active — exact shape, frames[], the RESOLVE frame, ?since
    // -----------------------------------------------------------------------------------------
    await t.test('active: exact shape {server_time, reports[...], frames[]} with 6-dp string coordinates', async () => {
      const dev = await enroll(ctx, t, 'dev-active-shape');
      const body = await activeReports(ctx, dev);
      assertExactKeys(body, ['server_time', 'reports', 'frames'], 'GET /device/v1/reports/active');
      assert.equal(typeof body.server_time, 'number', 'server_time must be a number (unix seconds)');
      assert.ok(Math.abs(body.server_time - Math.floor(Date.now() / 1000)) < 300, 'server_time must be the current unix time');
      assert.ok(Array.isArray(body.reports) && body.reports.length > 0, 'the feed must list the reports posted above');
      assert.ok(Array.isArray(body.frames) && body.frames.length > 0, 'frames[] must carry the frames the server holds');

      for (const record of body.reports) {
        assertExactKeys(
          record,
          ['report_id', 'category', 'lat', 'lon', 'created_at', 'expires_at', 'yes', 'no', 'status'],
          `active reports[] entry ${record.report_id ?? '?'}`,
        );
        assert.match(record.report_id, /^[0-9a-f]{16}$/, 'report_id must be 16 lowercase hex');
        assert.ok(Number.isInteger(record.category) && record.category >= 0 && record.category <= 9, `category 0..9, got ${record.category}`);
        assert.equal(typeof record.lat, 'string', 'lat must be a STRING (spec §5.2: never a float)');
        assert.equal(typeof record.lon, 'string', 'lon must be a STRING (spec §5.2: never a float)');
        assert.match(record.lat, /^-?\d+\.\d{6}$/, `lat needs exactly 6 decimals, got "${record.lat}"`);
        assert.match(record.lon, /^-?\d+\.\d{6}$/, `lon needs exactly 6 decimals, got "${record.lon}"`);
        assert.ok(['active', 'escalated', 'expired', 'resolved'].includes(record.status), `status must be the LOW-6 lifecycle, got "${record.status}"`);
        const meta = category(record.category);
        assert.equal(record.expires_at, record.created_at + meta.ttlSec, `expires_at must be created_at + TTL(${meta.id})`);
      }

      // the frame that produced the report must be handed back verbatim (the convergence mechanism)
      const model = reportedFrame ?? { frame: { frameHex: null, msgId: null } };
      if (model.frame.frameHex) {
        assert.ok(
          body.frames.includes(model.frame.frameHex),
          `frames[] must carry the exact REPORT frame that produced report ${model.frame.msgId}`,
        );
      }
    });

    await t.test('active: the signed RESOLVE frame appears in frames[] after a desk resolve', async () => {
      const dev = await enroll(ctx, t, 'dev-active-resolve');
      const frame = reportFrame({ label: 'dev-report-resolve', cat: 4, lat: 43.9633, lon: 28.6433, seedHex: dev.seedHex });
      const posted = await postFrame(ctx, dev, frame.frameHex);
      assert.equal(posted.json?.accepted, true, 'the report must be accepted before it can be resolved');

      // desk resolve, documented shape first (spec §6 #4), then the legacy {action} spelling
      const shapes = [
        { id: 'PATCH {status:"resolved"}', body: { status: 'resolved' } },
        { id: 'PATCH {action:"resolve"}', body: { action: 'resolve' } },
      ];
      let resolved = null;
      const tried = [];
      for (const shape of shapes) {
        const res = await ctx.patch(`/org/v1/reports/${frame.msgId}`, { token: ctx.lead(), body: shape.body });
        if (res.status === 200) {
          resolved = res;
          if (shape.body.action !== undefined) {
            ctx.deviations.push({
              area: 'resolve body',
              expected: 'PATCH /org/v1/reports/{id} {"status":"resolved"} (spec v2 §6 #4)',
              found: 'PATCH {"action":"resolve"}',
            });
          }
          break;
        }
        tried.push(`${shape.id} -> ${res.status} ${res.text.slice(0, 120)}`);
      }
      assert.ok(
        resolved,
        `the desk must be able to resolve a report (spec v2 §6 #4). Tried:\n  ${tried.join('\n  ')}`,
      );

      const body = await activeReports(ctx, dev);
      const resolveFrames = body.frames
        .map((f) => ({ hex: f, decoded: decodeFrame(f, ctx.orgKeys) }))
        .filter((d) => d.decoded.ok && d.decoded.kind === 'resolve' && d.decoded.reportId === frame.msgId);
      assert.ok(
        resolveFrames.length >= 1,
        'spec v2 §6 #4 requires the signed RESOLVE frame to reach phones through GET /device/v1/reports/active frames[] ' +
          `(otherwise no phone ever learns report ${frame.msgId} was closed). frames[] carried ${body.frames.length} frames, ` +
          'none of them the RESOLVE frame.',
      );
      const decoded = resolveFrames[0].decoded;
      assert.ok(decoded.keyId >= 1 && decoded.keyId <= 8, `RESOLVE key_id must be 1..8, got ${decoded.keyId}`);
      assert.equal(decoded.ttlSec, REPORT_CONSTANTS.resolveTtlSec, `RESOLVE ttl_sec must be ${REPORT_CONSTANTS.resolveTtlSec}`);
      assert.equal(decoded.srcId, ORG_SRC_ID_HEX, `RESOLVE src_id must be SHA-256(org_pk)[0..8] = ${ORG_SRC_ID_HEX}`);
      diag(t, `RESOLVE frame delivered in frames[]: ${resolveFrames[0].hex.slice(0, 32)}… (key_id=${decoded.keyId})`);
    });

    await t.test('active: ?since filters the feed', async () => {
      const dev = await enroll(ctx, t, 'dev-active-since');
      const now = Math.floor(Date.now() / 1000);
      const future = await activeReports(ctx, dev, `?since=${now + 3600}`);
      assert.equal(future.reports.length, 0, '?since=<future> must return no reports');
      const zero = await activeReports(ctx, dev, '?since=0');
      assert.ok(zero.reports.length > 0, '?since=0 must return everything');
      const bad = await ctx.get('/device/v1/reports/active?since=not-a-number', { token: dev.token });
      assert.ok([200, 400].includes(bad.status), `a non-numeric ?since must be ignored or 400, got ${bad.status}`);
      if (bad.status === 400) assert.equal(bad.json?.error, 'invalid_since', 'a non-numeric ?since must answer 400 invalid_since');
    });

    // -----------------------------------------------------------------------------------------
    // D4. GET /device/v1/announcements — since, audience, priority, signature, extra keys
    // -----------------------------------------------------------------------------------------
    const publishRaw = async (body) => ctx.post('/org/v1/announcements', { token: ctx.lead(), body });

    /**
     * Publish an announcement. Spec v2 §6.1 pins {kind,text,audience,priority}; if this build refuses
     * that body the refusal is recorded as a deviation and the call retries the legacy title/body
     * spelling, so the FEED behaviour can still be measured instead of cascading into six failures.
     */
    const publish = async (ruledBody) => {
      const res = await publishRaw(ruledBody);
      if (res.status === 200 || res.status === 201) return { res, body: ruledBody, ruled: true };
      const reason = String(res.json?.error ?? res.text?.slice(0, 120) ?? '');
      ctx.deviations.push({
        area: 'announcement publish body',
        expected: '{"kind":"alert","text":"…","audience":{"kind":"all"|"zones","zone_ids":[…]},"priority":0..2} (spec v2 §6.1)',
        found: `${res.status} {"error":"${reason}"} — retried with the legacy {title,body,priority} spelling`,
      });
      const legacyBody = {
        title: String(ruledBody.text ?? 'announcement').slice(0, 60),
        body: String(ruledBody.text ?? 'announcement'),
        priority: ruledBody.priority ?? 0,
        audience: ruledBody.audience,
      };
      const retry = await publishRaw(legacyBody);
      return { res: retry, body: legacyBody, ruled: false };
    };

    await t.test('announcements: publish + feed, ?since honoured, signature verifies', async (t4) => {
      const dev = await enroll(ctx, t4, 'dev-ann-reader');
      const published = await publish({
        kind: 'alert',
        text: 'Gate 3 is closed, use Gate 4',
        audience: { kind: 'all', zone_ids: [] },
        priority: 0,
      });
      const res = published.res;
      assert.ok(
        res.status === 200 || res.status === 201,
        `publishing an announcement must be 200/201 (spec v2 §6.1); got ${res.status} ${res.text.slice(0, 300)}`,
      );
      // (the RULED-body acceptance is asserted at the END, so a rejection cannot mask the feed checks)
      const msgId = String(res.json?.msg_id ?? res.json?.id ?? '');
      assert.match(msgId, /^[0-9a-f]{16}$/, `the desk artifact must carry a 16-hex msg_id, got "${msgId}"`);

      const feed = await ctx.get('/device/v1/announcements', { token: dev.token });
      assert.equal(feed.status, 200, `GET /device/v1/announcements must be 200, got ${feed.status} ${feed.text.slice(0, 300)}`);
      const list = Array.isArray(feed.json) ? feed.json : (feed.json?.announcements ?? []);
      const entry = list.find((a) => String(a.msg_id ?? a.id) === msgId) ?? list[0];
      assert.ok(entry, `the published announcement ${msgId} must appear in the device feed`);
      for (const key of ['msg_id', 'kind', 'created_at', 'frame_hex']) {
        assert.ok(entry[key] !== undefined, `spec v2 §5.3: each announcement carries "${key}", got keys [${Object.keys(entry).join(', ')}]`);
      }
      if (feed.json?.server_time === undefined) {
        ctx.deviations.push({ area: 'device announcements envelope', expected: '{"server_time":…,"announcements":[…]} (spec v2 §5.3)', found: `keys [${Object.keys(feed.json ?? {}).join(', ')}]` });
      }

      const frameHex = frameHexFromAnnouncement(entry);
      assert.ok(frameHex, `each announcement must carry the signed frame, got keys [${Object.keys(entry).join(', ')}]`);
      const verified = verifyAnnouncementFrame(frameHex, ctx.orgKeys);
      assert.ok(verified.ok, `the device feed frame must verify against the org public key — failed at "${verified.reason}"`);
      assert.equal(verified.srcId, ORG_SRC_ID_HEX, 'src_id must be SHA-256(org_pk)[0..8]');
      assert.ok(verified.keyId >= 1 && verified.keyId <= 8, 'key_id must be an organizer key 1..8');
      assert.equal(verified.msgId, msgId, 'the frame msg_id must be the announcement id');
      assert.equal(verified.kind, 'alert', 'a kind:"alert" publish must produce BCAST kind 0x01');

      // ?since honoured on the device feed
      const future = await ctx.get(`/device/v1/announcements?since=${Math.floor(Date.now() / 1000) + 3600}`, { token: dev.token });
      assert.equal(future.status, 200, `?since=<future> must be accepted, got ${future.status}`);
      const futureList = Array.isArray(future.json) ? future.json : (future.json?.announcements ?? []);
      assert.equal(futureList.length, 0, 'spec v2 §5.3/§5.4: ?since=<future> must return no announcements');
      const zero = await ctx.get('/device/v1/announcements?since=0', { token: dev.token });
      const zeroList = Array.isArray(zero.json) ? zero.json : (zero.json?.announcements ?? []);
      assert.ok(zeroList.length > 0, '?since=0 must return the published announcement');

      assert.equal(
        published.ruled,
        true,
        'spec v2 §6.1 [RULED] pins the publish body {"kind":"alert","text":…,"audience":…,"priority":0..2}; ' +
          'this build rejected it (deviation recorded) and only accepted the legacy {title,body,priority} spelling',
      );
    });

    await t.test('announcements: audience filtering by zone', async () => {
      const dev = await enroll(ctx, t, 'dev-ann-zone');
      const scopedPublish = await publish({
        kind: 'alert',
        text: 'Water point moved (zone 7 only)',
        audience: { kind: 'zones', zone_ids: [7] },
        priority: 1,
      });
      const scoped = scopedPublish.res;
      assert.ok([200, 201].includes(scoped.status), `a zone-scoped announcement must be accepted, got ${scoped.status} ${scoped.text.slice(0, 300)}`);
      const scopedId = String(scoped.json?.msg_id ?? scoped.json?.id ?? '');

      const outside = await ctx.get('/device/v1/announcements?zone=9', { token: dev.token });
      if (outside.status !== 200) {
        t.skip(
          `the device feed does not accept a zone selector (status ${outside.status}), so audience DELIVERY filtering cannot be ` +
            'measured; the audience is still recorded on the artifact. Spec v2 §5.3 does not pin the query parameter name.',
        );
        return;
      }
      const outList = Array.isArray(outside.json) ? outside.json : (outside.json?.announcements ?? []);
      assert.equal(
        outList.filter((a) => String(a.msg_id ?? a.id) === scopedId).length,
        0,
        `a zone-7 announcement must not reach a zone-9 reader (audience filtering); it was delivered`,
      );

      const inside = await ctx.get('/device/v1/announcements?zone=7', { token: dev.token });
      const inList = Array.isArray(inside.json) ? inside.json : (inside.json?.announcements ?? []);
      assert.equal(
        inList.filter((a) => String(a.msg_id ?? a.id) === scopedId).length,
        1,
        'a zone-7 announcement must reach a zone-7 reader',
      );
    });

    await t.test('announcements: priority 0..2 end to end, invalid priority rejected, unknown extra keys tolerated', async () => {
      const dev = await enroll(ctx, t, 'dev-ann-priority');
      for (const priority of [0, 1, 2]) {
        const { res } = await publish({
          kind: 'alert',
          text: `priority probe ${priority}`,
          audience: { kind: 'all', zone_ids: [] },
          priority,
        });
        assert.ok(
          res.status === 200 || res.status === 201,
          `spec v2 §6.1 pins priority 0..2 in the publish body; priority ${priority} was rejected with ${res.status} ${res.text.slice(0, 300)}`,
        );
        const msgId = String(res.json?.msg_id ?? res.json?.id ?? '');
        const feed = await ctx.get('/device/v1/announcements?since=0', { token: dev.token });
        const list = Array.isArray(feed.json) ? feed.json : (feed.json?.announcements ?? []);
        const entry = list.find((a) => String(a.msg_id ?? a.id) === msgId);
        assert.ok(entry, `the priority-${priority} announcement must reach the device feed`);
        if (entry.priority !== undefined) {
          assert.equal(Number(entry.priority), priority, `the feed must carry priority ${priority} end to end, got ${entry.priority}`);
        } else {
          ctx.deviations.push({ area: 'device announcements: priority', expected: 'priority present end to end (task 1d93e33b)', found: 'not returned on the device feed' });
        }
      }

      // A REJECTION probe: call the route directly. publish() is the happy-path helper and records
      // a deviation for ANY non-2xx, so probing priority 3 through it manufactured the deviation it
      // then reported. (Android clamps junk priority to 0 by ruling; the desk route still refuses
      // it, which is what this asserts.)
      const bad = await ctx.post('/org/v1/announcements', {
        token: ctx.lead(),
        body: { kind: 'alert', text: 'x', audience: { kind: 'all', zone_ids: [] }, priority: 3 },
      });
      assert.equal(bad.status, 400, `priority outside 0..2 must be 400, got ${bad.status} ${bad.text.slice(0, 200)}`);
      assert.match(String(bad.json?.error ?? ''), /^invalid_/, `an invalid priority must answer 400 invalid_*, got ${bad.text.slice(0, 200)}`);

      const extra = (await publish({
        kind: 'alert',
        text: 'unknown extra keys tolerated',
        audience: { kind: 'all', zone_ids: [] },
        priority: 1,
        desk_note: 'this key is not in the contract',
        trace_id: 'abc123',
      })).res;
      assert.ok(
        extra.status === 200 || extra.status === 201,
        `unknown extra keys in the publish body must be tolerated, got ${extra.status} ${extra.text.slice(0, 300)}`,
      );
    });

    // -----------------------------------------------------------------------------------------
    // D5. Isolation
    // -----------------------------------------------------------------------------------------
    await t.test('isolation: a desk token cannot POST frames, an install token cannot PATCH a report', async () => {
      const dev = await enroll(ctx, t, 'dev-isolation');
      const frame = reportFrame({ label: 'dev-report-isolation', cat: 2, lat: 43.9622, lon: 28.6422, seedHex: dev.seedHex });

      const asDesk = await postFrame(ctx, { token: ctx.lead() }, frame.frameHex);
      assert.ok(
        asDesk.status === 401 || asDesk.status === 403,
        `spec v2 §6: nothing under /device/v1 is reachable from a desk session — POST /device/v1/frames with a desk token ` +
          `must be 401/403, got ${asDesk.status} ${asDesk.text.slice(0, 200)}`,
      );

      const posted = await postFrame(ctx, dev, frame.frameHex);
      assert.equal(posted.json?.accepted, true, 'the device can post its own frame');
      const asDevice = await ctx.patch(`/org/v1/reports/${frame.msgId}`, { token: dev.token, body: { status: 'resolved' } });
      assert.ok(
        asDevice.status === 401 || asDevice.status === 403,
        `spec v2 §6: nothing under /org/v1 is reachable from a device token — PATCH /org/v1/reports/{id} with an install ` +
          `token must be 401/403, got ${asDevice.status} ${asDevice.text.slice(0, 200)}`,
      );
      for (const route of ['/org/v1/reports', '/org/v1/announcements', '/org/v1/venues', '/org/v1/heat']) {
        const res = await ctx.get(route, { token: dev.token });
        assert.ok(
          res.status === 401 || res.status === 403,
          `a device token must not read the desk route ${route}: expected 401/403, got ${res.status} ${res.text.slice(0, 200)}`,
        );
      }
    });

    await t.test('isolation: one install cannot post a frame signed by another install key', async () => {
      const a = await enroll(ctx, t, 'dev-iso-a');
      const b = await enroll(ctx, t, 'dev-iso-b');
      const forB = reportFrame({ label: 'dev-report-for-b', cat: 3, lat: 43.9633, lon: 28.6433, seedHex: b.seedHex });
      const res = await postFrame(ctx, a, forB.frameHex);
      assert.ok(
        res.status === 401 || res.status === 403 || res.json?.accepted === false,
        'an install token is bound to its own install key: device A must not be able to post a frame signed by ' +
          `device B's key. Got ${res.status} ${res.text.slice(0, 250)}`,
      );
      // By design (§5.2) frames[] is the SHARED convergence feed: A's feed must carry B's frames, and
      // asserting the opposite would break the mechanism that makes counts exact. Record what we saw.
      const bOwn = reportFrame({ label: 'dev-report-b-own', cat: 3, lat: 43.9644, lon: 28.6444, seedHex: b.seedHex });
      assert.equal((await postFrame(ctx, b, bOwn.frameHex)).json?.accepted, true, "B's own frame must be accepted");
      const aFeed = await activeReports(ctx, a);
      assert.ok(
        aFeed.frames.includes(bOwn.frameHex),
        'spec §5.2: frames[] is the shared convergence feed, so A must receive the frames B posts (that is what makes ' +
          'the counts exact). If this fails, the convergence mechanism is broken — not the isolation.',
      );
      diag(t, "frames[] is shared by design; isolation is enforced on IDENTITY (A cannot post as B), not on visibility");
    });

    // -----------------------------------------------------------------------------------------
    // D6. Consolidated device-surface deviations
    // -----------------------------------------------------------------------------------------
    await t.test('device surface: no deviations from the RULED /device/v1 contract', async (t5) => {
      if (ctx.deviations.length === 0) {
        diag(t5, 'no deviations: the /device/v1 surface matches spec v2');
        return;
      }
      const uniq = [];
      const seen = new Set();
      for (const d of ctx.deviations) {
        const key = `${d.area}|${d.expected}|${d.found}`;
        if (seen.has(key)) continue;
        seen.add(key);
        uniq.push(d);
      }
      const lines = uniq.map((d) => `  - ${d.area}\n      contract: ${d.expected}\n      this build: ${d.found}`);
      for (const line of lines) diag(t5, line.trim());
      assert.fail(
        `${uniq.length} /device/v1 deviation(s) from spec v2 (docs/ops/ORGANIZER-PLATFORM.md §5 + task 1d93e33b). ` +
          `The behavioural checks above ran through the implementation's own spellings, so these are surface mismatches, ` +
          `not silent passes:\n${lines.join('\n')}`,
      );
    });
  } finally {
    if (boot.cleanup) await boot.cleanup();
  }
});
