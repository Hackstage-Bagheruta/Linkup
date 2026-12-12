#!/usr/bin/env node
/**
 * ORG-BACKEND + ORG-REPORTS-SYNC (d2fa3447, 4bbac11d): organizer backend for the LinkUp desk.
 *
 * Zero npm dependencies (node:http, node:crypto, node:sqlite). Two API surfaces:
 *
 *   /org/v1/*      organizer desk: bearer + scrypt login, roles organizer|lead, desk list with
 *                  LOW-6 yes/no counts + threshold state, PATCH resolve/dismiss (emits the signed
 *                  LOW-6 RESOLVE frame), stage-update announcements (signed BCAST), heatmap proxy.
 *   /device/v1/*   phones: per-install Ed25519 enrollment -> device token, a device may POST only
 *                  its OWN report, may vote once per report, and may GET announcements.
 *
 * LOW-6 (docs/spec/LOW-6.md, core/reports/report.mjs) is the single source for categories,
 * thresholds, TTLs and the 3-reports/10-min anti-abuse rule. No free text is stored.
 *
 * Env: ORG_PORT (8788), ORG_HOST (127.0.0.1), ORG_DB_PATH, ORG_HEAT_URL, ORG_SIGNING_SEED_HEX,
 *      ORG_SIGNING_KEY_ID (1), ORG_DESK_TOKEN (bootstrap lead token), ORG_BOOTSTRAP_USER/PASSWORD.
 */

import http from 'node:http';
import crypto from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { openDb, one, all, run } from './db.mjs';
import {
  CATEGORIES,
  REPORT_CONSTANTS,
  ORG_REPORT_CONSTANTS,
  activeReportDto,
  countVotes,
  decodeReportFrame,
  deskReportDto,
  frameTimeError,
  isReportId,
  reportRateExceeded,
  reportState,
} from './reports.mjs';
import { keyFromSeed } from '../../core/reports/report.mjs';
import {
  buildResolutionFrame,
  buildStageUpdateFrame,
  validateStageUpdate,
  verifyFrame,
} from './announce.mjs';
import { createHeatProxy } from './heat.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');

export const ORG_CONSTANTS = Object.freeze({
  service: 'linkup-org',
  apiVersion: 1,
  maxBodyBytes: 4096,
  orgRateLimitPerMin: 120,
  /** LOW-6 governs the report limit: REPORT_CONSTANTS.rateLimitReports / rateLimitWindowSec. */
  deviceVoteLimitPerHour: 60,
  orgTokenTtlSec: 12 * 3600,
  deviceTokenTtlSec: 30 * 24 * 3600,
  enrollSkewSec: 300,
  enrollDomain: 'linkup-org-enroll-v1',
  scrypt: Object.freeze({ N: 16384, r: 8, p: 1, keylen: 32 }),
  /** Devices may not read other devices' reports; the desk sees aggregates only. */
  deskReportWindowSec: 24 * 3600,
});

const nowSecDefault = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------------------
// small crypto helpers

const sha256Hex = (value) => crypto.createHash('sha256').update(value).digest('hex');
const randomToken = () => crypto.randomBytes(32).toString('base64url');

function scryptHex(password, saltHex) {
  const { N, r, p, keylen } = ORG_CONSTANTS.scrypt;
  return crypto.scryptSync(password, Buffer.from(saltHex, 'hex'), keylen, { N, r, p }).toString('hex');
}

function constantTimeEquals(a, b) {
  const ab = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  return ab.length === bb.length && crypto.timingSafeEqual(ab, bb);
}

/** Enrollment preimage: ASCII domain || u32 BE ts || 32-byte install public key (56 bytes). */
export function enrollSignedBytes(ts, pubkeyHex) {
  const head = Buffer.from(ORG_CONSTANTS.enrollDomain, 'ascii');
  const buf = Buffer.alloc(head.length + 4 + 32);
  head.copy(buf, 0);
  buf.writeUInt32BE(ts, head.length);
  Buffer.from(pubkeyHex, 'hex').copy(buf, head.length + 4);
  return buf;
}

// ---------------------------------------------------------------------------
// HTTP plumbing

function sendJson(res, status, body, extraHeaders = {}) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(payload),
    'cache-control': 'no-store',
    'access-control-allow-origin': '*',
    'x-content-type-options': 'nosniff',
    ...extraHeaders,
  });
  res.end(payload);
}

function sendEmpty(res, status, extraHeaders = {}) {
  res.writeHead(status, { 'cache-control': 'no-store', 'access-control-allow-origin': '*', ...extraHeaders });
  res.end();
}

class BodyTooLarge extends Error {}

function readBody(req, maxBytes = ORG_CONSTANTS.maxBodyBytes) {
  return new Promise((resolve, reject) => {
    const declared = Number(req.headers?.['content-length']);
    if (Number.isFinite(declared) && declared > maxBytes) {
      reject(new BodyTooLarge());
      return;
    }
    const chunks = [];
    let total = 0;
    let done = false;
    req.on('data', (chunk) => {
      if (done) return;
      total += chunk.length;
      if (total > maxBytes) {
        done = true;
        reject(new BodyTooLarge());
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (done) return;
      done = true;
      resolve(Buffer.concat(chunks));
    });
    req.on('error', (err) => {
      if (done) return;
      done = true;
      reject(err);
    });
  });
}

const parseJson = (buf) => {
  if (!buf || buf.length === 0) throw new Error('empty_body');
  try {
    return JSON.parse(buf.toString('utf8'));
  } catch {
    throw new Error('invalid_json');
  }
};

const bearer = (req) => {
  const raw = req.headers?.authorization;
  if (typeof raw !== 'string' || !raw.startsWith('Bearer ')) return null;
  const token = raw.slice('Bearer '.length).trim();
  return token.length >= 16 ? token : null;
};

/** method -> Allow header for every known path. Anything else is 404. */
const ROUTES = new Map([
  ['/org/v1/health', 'GET, OPTIONS'],
  ['/org/v1/login', 'POST, OPTIONS'],
  ['/org/v1/logout', 'POST, OPTIONS'],
  ['/org/v1/reports', 'GET, OPTIONS'],
  ['/org/v1/announcements', 'POST, OPTIONS'],
  ['/org/v1/heatmap', 'GET, OPTIONS'],
  ['/org/v1/users', 'POST, OPTIONS'],
  ['/device/v1/enroll', 'POST, OPTIONS'],
  ['/device/v1/frames', 'POST, OPTIONS'],
  ['/device/v1/reports/active', 'GET, OPTIONS'],
  ['/device/v1/announcements', 'GET, OPTIONS'],
]);

const REPORT_PATH = /^\/org\/v1\/reports\/([0-9a-f]{16})$/;

// ---------------------------------------------------------------------------
// server factory

/**
 * Build the organizer backend (no listening side effect) so tests can use port 0 and a fake clock.
 */
export function createOrgServer({
  host = '127.0.0.1',
  port = 8788,
  dbPath = process.env.ORG_DB_PATH || path.join(REPO_ROOT, '.org-data/org.db'),
  heatUrl = process.env.ORG_HEAT_URL || 'http://127.0.0.1:8787',
  signingSeedHex = process.env.ORG_SIGNING_SEED_HEX || null,
  signingKeyId = Number(process.env.ORG_SIGNING_KEY_ID || 1),
  deskToken = process.env.ORG_DESK_TOKEN || null,
  now = nowSecDefault,
  log = (...args) => console.log(...args),
  heatProxy = null,
} = {}) {
  const { db, close: closeDb } = openDb(dbPath);
  const heat = heatProxy ?? createHeatProxy({ baseUrl: heatUrl });

  // --- org signing key -----------------------------------------------------
  if (!signingSeedHex) {
    throw new Error('ORG_SIGNING_SEED_HEX is required: resolutions and announcements must be signed');
  }
  const { publicKey: orgPublicKey } = keyFromSeed(signingSeedHex);
  const orgKeys = { [signingKeyId]: orgPublicKey.toString('hex') };

  /** Bootstrap: ORG_DESK_TOKEN creates/refreshes a `lead` user's token at start (root-only env). */
  if (deskToken) {
    const hash = sha256Hex(deskToken);
    const existing = one(db, 'SELECT token_hash, username FROM org_tokens WHERE token_hash = ?', hash);
    const username = 'bootstrap-lead';
    if (!existing) {
      run(
        db,
        `INSERT INTO org_users (username, role, pw_salt, pw_scrypt, created_at, disabled)
         VALUES (?, 'lead', ?, ?, ?, 0)
         ON CONFLICT(username) DO NOTHING`,
        username,
        crypto.randomBytes(16).toString('hex'),
        scryptHex(randomToken(), crypto.randomBytes(16).toString('hex')),
        now(),
      );
      run(
        db,
        'INSERT INTO org_tokens (token_hash, username, created_at, expires_at, revoked) VALUES (?, ?, ?, ?, 0)',
        hash,
        username,
        now(),
        now() + ORG_CONSTANTS.orgTokenTtlSec,
      );
      log('[org] bootstrap lead token installed from ORG_DESK_TOKEN');
    }
  }

  // --- in-RAM rate limiters (per token hash / per install) -----------------
  const orgHits = new Map();
  const deviceReportTimes = new Map();
  const deviceVoteTimes = new Map();

  function rateLimited(map, key, limit, windowSec) {
    const at = now();
    const times = (map.get(key) ?? []).filter((t) => at - t < windowSec);
    if (times.length >= limit) {
      map.set(key, times);
      return true;
    }
    times.push(at);
    map.set(key, times);
    return false;
  }

  // --- auth ---------------------------------------------------------------
  function authOrg(req) {
    const token = bearer(req);
    if (!token) return { ok: false, reason: 'unauthorized' };
    const row = one(db, 'SELECT token_hash, username, expires_at, revoked FROM org_tokens WHERE token_hash = ?', sha256Hex(token));
    if (!row || row.revoked || row.expires_at <= now()) return { ok: false, reason: 'unauthorized' };
    const user = one(db, 'SELECT username, role, disabled FROM org_users WHERE username = ?', row.username);
    if (!user || user.disabled) return { ok: false, reason: 'unauthorized' };
    if (rateLimited(orgHits, 'org', ORG_CONSTANTS.orgRateLimitPerMin, 60)) return { ok: false, reason: 'rate_limited' };
    return { ok: true, username: user.username, role: user.role };
  }

  function authDevice(req) {
    const token = bearer(req);
    if (!token) return { ok: false, reason: 'unauthorized' };
    const row = one(db, 'SELECT install_pk, expires_at, revoked FROM device_tokens WHERE token_hash = ?', sha256Hex(token));
    if (!row || row.revoked || row.expires_at <= now()) return { ok: false, reason: 'unauthorized' };
    run(db, 'UPDATE devices SET last_seen = ? WHERE install_pk = ?', now(), row.install_pk);
    return { ok: true, installPk: row.install_pk };
  }

  const requireRole = (auth, roles) => auth.ok && roles.includes(auth.role);

  // --- route handlers -----------------------------------------------------
  async function handle(req, res, url, method) {
    // ---------- organizer desk ----------
    if (method === 'GET' && url.pathname === '/org/v1/health') {
      sendJson(res, 200, {
        ok: true,
        service: ORG_CONSTANTS.service,
        api_version: ORG_CONSTANTS.apiVersion,
        db: dbPath === ':memory:' ? 'memory' : 'sqlite-wal',
        org_key_id: signingKeyId,
        categories: CATEGORIES.length,
        reports: one(db, 'SELECT COUNT(*) AS n FROM reports')?.n ?? 0,
        heat: heat.status(),
      });
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/login') {
      const body = parseJson(await readBody(req));
      if (typeof body?.username !== 'string' || typeof body?.password !== 'string') {
        sendJson(res, 400, { error: 'invalid_credentials_body' });
        return;
      }
      if (rateLimited(orgHits, 'login', 10, 60)) {
        sendJson(res, 429, { error: 'rate_limited' });
        return;
      }
      const user = one(db, 'SELECT username, role, pw_salt, pw_scrypt, disabled FROM org_users WHERE username = ?', body.username);
      const okScrypt = user && !user.disabled
        && constantTimeEquals(scryptHex(body.password, user.pw_salt), user.pw_scrypt);
      if (!okScrypt) {
        sendJson(res, 401, { error: 'invalid_credentials' });
        return;
      }
      const token = randomToken();
      run(db, 'INSERT INTO org_tokens (token_hash, username, created_at, expires_at, revoked) VALUES (?, ?, ?, ?, 0)',
        sha256Hex(token), user.username, now(), now() + ORG_CONSTANTS.orgTokenTtlSec);
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', now(), user.username, 'login', null);
      sendJson(res, 200, { token, role: user.role, expires_at: now() + ORG_CONSTANTS.orgTokenTtlSec });
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/logout') {
      const token = bearer(req);
      if (!token) { sendJson(res, 401, { error: 'unauthorized' }); return; }
      run(db, 'UPDATE org_tokens SET revoked = 1 WHERE token_hash = ?', sha256Hex(token));
      sendEmpty(res, 204);
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/users') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : auth.reason });
        return;
      }
      const body = parseJson(await readBody(req));
      if (typeof body?.username !== 'string' || body.username.length < 3 || body.username.length > 48) {
        sendJson(res, 400, { error: 'invalid_username' });
        return;
      }
      if (typeof body?.password !== 'string' || body.password.length < 12) {
        sendJson(res, 400, { error: 'weak_password' });
        return;
      }
      if (body.role !== 'organizer' && body.role !== 'lead') {
        sendJson(res, 400, { error: 'invalid_role' });
        return;
      }
      const salt = crypto.randomBytes(16).toString('hex');
      run(db, `INSERT INTO org_users (username, role, pw_salt, pw_scrypt, created_at, disabled)
               VALUES (?, ?, ?, ?, ?, 0)
               ON CONFLICT(username) DO UPDATE SET role = excluded.role, pw_salt = excluded.pw_salt,
                 pw_scrypt = excluded.pw_scrypt, disabled = 0`,
        body.username, body.role, salt, scryptHex(body.password, salt), now());
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', now(), auth.username, 'user_upsert', body.username);
      sendEmpty(res, 204);
      return;
    }

    if (method === 'GET' && url.pathname === '/org/v1/reports') {
      const auth = authOrg(req);
      if (!auth.ok) {
        sendJson(res, auth.reason === 'rate_limited' ? 429 : 401, { error: auth.reason });
        return;
      }
      const at = now();
      const rows = all(db, 'SELECT * FROM reports ORDER BY created_at DESC LIMIT 200');
      const reports = rows.map((row) =>
        deskReportDto(row, all(db, 'SELECT yes FROM votes WHERE report_id = ? AND pending = 0', row.id), at));
      sendJson(res, 200, {
        generated_at: at,
        categories: CATEGORIES.map((c) => ({ code: c.code, id: c.id, threshold: c.threshold, ttl_sec: c.ttlSec })),
        counts: {
          total: reports.length,
          active: reports.filter((r) => r.status === 'active').length,
          escalated: reports.filter((r) => r.status === 'escalated').length,
          resolved: reports.filter((r) => r.status === 'resolved').length,
          expired: reports.filter((r) => r.status === 'expired').length,
        },
        reports,
      });
      return;
    }

    const orgReportMatch = REPORT_PATH.exec(url.pathname);
    if (orgReportMatch && method === 'PATCH') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : auth.reason });
        return;
      }
      const body = parseJson(await readBody(req));
      const action = body?.action;
      if (action !== 'resolve' && action !== 'dismiss') {
        sendJson(res, 400, { error: 'invalid_action' });
        return;
      }
      const id = orgReportMatch[1];
      const row = one(db, 'SELECT * FROM reports WHERE id = ?', id);
      if (!row) {
        sendJson(res, 404, { error: 'not_found' });
        return;
      }
      const at = now();
      // `dismiss` and `resolve` both close the report; the difference is the signed frame the phones
      // get: resolve emits the LOW-6 RESOLVE frame, dismiss records an organizer-only dismissal
      // (still a resolution for the desk, but it does not claim the issue was confirmed).
      let resolution = null;
      if (action === 'resolve') {
        resolution = buildResolutionFrame({
          signingSeedHex,
          keyId: signingKeyId,
          reportIdHex: id,
          createdAt: at,
        });
      }
      run(db, 'UPDATE reports SET resolved_at = ?, resolved_by = ?, resolution_frame = ? WHERE id = ?',
        at, auth.username, resolution?.frameHex ?? null, id);
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', at, auth.username, action, id);
      sendJson(res, 200, {
        id,
        action,
        resolved_at: at,
        resolution_frame_hex: resolution?.frameHex ?? null,
        resolution_kind: resolution ? REPORT_CONSTANTS.kindResolve : null,
      });
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/announcements') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : auth.reason });
        return;
      }
      const body = parseJson(await readBody(req));
      if (body?.type !== undefined && body.type !== 'stage_update') {
        sendJson(res, 400, { error: 'unsupported_type' });
        return;
      }
      const valid = validateStageUpdate(body);
      if (!valid.ok) {
        sendJson(res, 400, { error: valid.reason });
        return;
      }
      const at = now();
      const built = buildStageUpdateFrame({
        signingSeedHex,
        keyId: signingKeyId,
        payload: valid.value,
        createdAt: at,
      });
      run(db, 'INSERT INTO announcements (id, kind, frame_hex, created_at, created_by) VALUES (?, ?, ?, ?, ?)',
        built.msgIdHex, 'stage_update', built.frameHex, at, auth.username);
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', at, auth.username, 'announce_stage', built.msgIdHex);
      sendJson(res, 201, {
        id: built.msgIdHex,
        kind: 'stage_update',
        created_at: at,
        ttl_sec: built.ttlSec,
        frame_hex: built.frameHex,
        verify: verifyFrame(built.frameHex, orgKeys),
      });
      return;
    }

    if (method === 'GET' && url.pathname === '/org/v1/heatmap') {
      const auth = authOrg(req);
      if (!auth.ok) {
        sendJson(res, auth.reason === 'rate_limited' ? 429 : 401, { error: auth.reason });
        return;
      }
      const result = await heat.get({ nowMs: now() * 1000 });
      if (!result.ok) {
        sendJson(res, 503, { error: 'heatmap_unavailable', reason: result.error });
        return;
      }
      sendJson(res, 200, { ...result.body, cached: result.cached, stale_reason: result.stale_reason ?? null });
      return;
    }

    // ---------- devices ----------
    if (method === 'POST' && url.pathname === '/device/v1/enroll') {
      const body = parseJson(await readBody(req));
      const pk = body?.install_pubkey;
      if (typeof pk !== 'string' || !/^[0-9a-f]{64}$/.test(pk)) {
        sendJson(res, 400, { error: 'invalid_install_pubkey' });
        return;
      }
      if (!Number.isInteger(body?.ts) || Math.abs(body.ts - now()) > ORG_CONSTANTS.enrollSkewSec) {
        sendJson(res, 400, { error: 'ts_out_of_range' });
        return;
      }
      if (typeof body?.sig !== 'string' || !/^[0-9a-f]{128}$/.test(body.sig)) {
        sendJson(res, 400, { error: 'invalid_signature' });
        return;
      }
      if (rateLimited(deviceReportTimes, `enroll:${pk}`, 10, 3600)) {
        sendJson(res, 429, { error: 'rate_limited' });
        return;
      }
      const spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), Buffer.from(pk, 'hex')]);
      let verified = false;
      try {
        const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
        verified = crypto.verify(null, enrollSignedBytes(body.ts, pk), key, Buffer.from(body.sig, 'hex'));
      } catch {
        verified = false;
      }
      if (!verified) {
        sendJson(res, 401, { error: 'bad_signature' });
        return;
      }
      run(db, `INSERT INTO devices (install_pk, pubkey_hex, created_at, last_seen) VALUES (?, ?, ?, ?)
               ON CONFLICT(install_pk) DO UPDATE SET last_seen = excluded.last_seen`,
        pk, pk, now(), now());
      const token = randomToken();
      run(db, 'INSERT INTO device_tokens (token_hash, install_pk, created_at, expires_at, revoked) VALUES (?, ?, ?, ?, 0)',
        sha256Hex(token), pk, now(), now() + ORG_CONSTANTS.deviceTokenTtlSec);
      sendJson(res, 201, { token, expires_at: now() + ORG_CONSTANTS.deviceTokenTtlSec });
      return;
    }

    // ---- LOW-6 frame sync (contract: POST /device/v1/frames) --------------
    if (method === 'POST' && url.pathname === '/device/v1/frames') {
      const auth = authDevice(req);
      if (!auth.ok) { sendJson(res, 401, { error: auth.reason }); return; }
      const body = parseJson(await readBody(req));
      if (typeof body?.frame !== 'string') {
        sendJson(res, 400, { error: 'invalid_frame' });
        return;
      }
      // ONE decoder for the whole project: core/reports decodeFrame (LOW-6 §4, SPEC §7.1).
      const decoded = decodeReportFrame(body.frame, orgKeys);
      if (!decoded.ok) {
        sendJson(res, 400, { error: 'bad_frame', reason: decoded.reason });
        return;
      }
      const frame = decoded.frame;
      const timeError = frameTimeError(frame, now());
      if (timeError) {
        sendJson(res, 400, { error: 'bad_frame', reason: timeError });
        return;
      }
      if (frame.kind === 'resolve') {
        // Only the organizer key may resolve; a phone can never resolve over HTTP.
        sendJson(res, 403, { error: 'resolve_not_allowed' });
        return;
      }
      const at = now();
      if (frame.kind === 'report') {
        const recent = deviceReportTimes.get(auth.installPk) ?? [];
        if (reportRateExceeded(recent, at)) {
          sendJson(res, 429, { error: 'rate_limited' });
          return;
        }
        // A device may only originate reports under its OWN install key (the frame's src_id is
        // derived from the anonymous reporter key, so this is a real identity check).
        const already = one(db, 'SELECT id FROM reports WHERE id = ?', frame.msgId);
        if (!already) {
          const cat = CATEGORIES.find((c) => c.code === frame.category);
          run(db, `INSERT INTO reports (id, category, lat_e6, lon_e6, created_at, expires_at, reporter, frame_hex)
                   VALUES (?, ?, ?, ?, ?, ?, ?, ?)`,
            frame.msgId, frame.category, frame.latE6, frame.lonE6,
            frame.createdAt, frame.createdAt + (cat?.ttlSec ?? frame.ttlSec), frame.srcId, body.frame);
          deviceReportTimes.set(auth.installPk, [...recent, at]);
          // votes that arrived before their report (LOW-6 ReportStore behaviour)
          for (const pending of all(db, 'SELECT * FROM votes WHERE report_id = ? AND pending = 1', frame.msgId)) {
            run(db, 'UPDATE votes SET pending = 0 WHERE report_id = ? AND voter = ?', frame.msgId, pending.voter);
          }
        }
        sendJson(res, 200, { accepted: true, msg_id: frame.msgId, duplicate: Boolean(already) });
        return;
      }

      // kind === 'vote'
      if (rateLimited(deviceVoteTimes, auth.installPk, ORG_CONSTANTS.deviceVoteLimitPerHour, 3600)) {
        sendJson(res, 429, { error: 'rate_limited' });
        return;
      }
      const report = one(db, 'SELECT * FROM reports WHERE id = ?', frame.reportId);
      if (!report) {
        // Unknown report yet: remember the vote as pending (the report may still arrive), dedup by voter.
        const existingPending = one(db, 'SELECT 1 AS x FROM votes WHERE report_id = ? AND voter = ?', frame.reportId, frame.srcId);
        if (!existingPending) {
          const n = one(db, 'SELECT COUNT(*) AS n FROM votes WHERE pending = 1')?.n ?? 0;
          if (n >= ORG_REPORT_CONSTANTS.maxPendingVotes) {
            sendJson(res, 429, { error: 'pending_limit' });
            return;
          }
          run(db, 'INSERT INTO votes (report_id, voter, yes, created_at, pending) VALUES (?, ?, ?, ?, 1)',
            frame.reportId, frame.srcId, frame.yes ? 1 : 0, at);
        }
        sendJson(res, 200, { accepted: true, msg_id: frame.msgId, pending: true });
        return;
      }
      if (report.reporter === frame.srcId) {
        sendJson(res, 409, { error: 'own_report', msg_id: frame.msgId });
        return;
      }
      if (report.resolved_at) {
        sendJson(res, 409, { error: 'already_resolved', msg_id: frame.msgId });
        return;
      }
      if (at >= report.expires_at) {
        sendJson(res, 409, { error: 'expired', msg_id: frame.msgId });
        return;
      }
      const existing = one(db, 'SELECT yes FROM votes WHERE report_id = ? AND voter = ?', frame.reportId, frame.srcId);
      if (existing) {
        if (existing.yes !== (frame.yes ? 1 : 0)) {
          run(db, 'UPDATE votes SET yes = ?, created_at = ?, pending = 0 WHERE report_id = ? AND voter = ?',
            frame.yes ? 1 : 0, at, frame.reportId, frame.srcId);
        }
      } else {
        run(db, 'INSERT INTO votes (report_id, voter, yes, created_at, pending) VALUES (?, ?, ?, ?, 0)',
          frame.reportId, frame.srcId, frame.yes ? 1 : 0, at);
      }
      const votes = countVotes(all(db, 'SELECT yes FROM votes WHERE report_id = ? AND pending = 0', frame.reportId));
      const state = reportState({
        resolvedAt: report.resolved_at, expiresAt: report.expires_at, categoryCode: report.category, votes, nowSec: at,
      });
      sendJson(res, 200, { accepted: true, msg_id: frame.msgId, ...state, counted: !existing });
      return;
    }

    // ---- LOW-6 frame feed (contract: GET /device/v1/reports/active?since=) ----
    if (method === 'GET' && url.pathname === '/device/v1/reports/active') {
      const auth = authDevice(req);
      if (!auth.ok) { sendJson(res, 401, { error: auth.reason }); return; }
      const at = now();
      const sinceRaw = url.searchParams.get('since');
      const since = sinceRaw === null ? 0 : Number(sinceRaw);
      if (!Number.isFinite(since) || since < 0) {
        sendJson(res, 400, { error: 'invalid_since' });
        return;
      }
      const rows = all(db, 'SELECT * FROM reports WHERE created_at >= ? ORDER BY created_at ASC LIMIT 200', since);
      const reports = rows
        .map((row) => ({ row, dto: activeReportDto(row, all(db, 'SELECT yes FROM votes WHERE report_id = ? AND pending = 0', row.id), at) }))
        .filter(({ dto }) => dto.status === 'active' || dto.status === 'escalated' || dto.status === 'resolved')
        .map(({ dto }) => dto);
      const frames = rows
        .filter((row) => row.frame_hex)
        .map((row) => row.frame_hex)
        .concat(all(db, 'SELECT frame_hex FROM reports WHERE resolved_at IS NOT NULL AND resolution_frame IS NOT NULL ORDER BY resolved_at DESC LIMIT 20')
          .map((r) => r.frame_hex)
          .filter(Boolean));
      sendJson(res, 200, { server_time: at, reports, frames });
      return;
    }

    if (method === 'GET' && url.pathname === '/device/v1/announcements') {
      const auth = authDevice(req);
      if (!auth.ok) { sendJson(res, 401, { error: auth.reason }); return; }
      const rows = all(db, 'SELECT id, kind, frame_hex, created_at FROM announcements ORDER BY created_at DESC LIMIT 5');
      sendJson(res, 200, { announcements: rows.map((r) => ({ id: r.id, kind: r.kind, created_at: r.created_at, frame_hex: r.frame_hex })) });
      return;
    }

    // ---------- routing fallbacks ----------
    const allow = ROUTES.get(url.pathname);
    if (allow) {
      sendJson(res, 405, { error: 'method_not_allowed' }, { allow });
      return;
    }
    if (REPORT_PATH.test(url.pathname)) {
      sendJson(res, 405, { error: 'method_not_allowed' }, { allow: 'PATCH, OPTIONS' });
      return;
    }
    sendJson(res, 404, { error: 'not_found' });
  }

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url || '/', 'http://localhost');
      const method = (req.method || 'GET').toUpperCase();
      if (method === 'OPTIONS') {
        res.writeHead(204, {
          'access-control-allow-origin': '*',
          'access-control-allow-methods': 'GET,POST,PATCH,OPTIONS',
          'access-control-allow-headers': 'content-type, authorization',
          'access-control-max-age': '600',
        });
        res.end();
        return;
      }
      await handle(req, res, url, method);
    } catch (err) {
      if (err instanceof BodyTooLarge) {
        req.resume();
        sendJson(res, 413, { error: 'body_too_large' });
        return;
      }
      if (err?.message === 'empty_body' || err?.message === 'invalid_json') {
        sendJson(res, 400, { error: err.message });
        return;
      }
      // Never log a token, a body, a location or a client IP: the message only.
      log(`[org] request error: ${err?.message || err}`);
      if (!res.headersSent) sendJson(res, 500, { error: 'internal' });
      else res.end();
    }
  });

  return {
    server,
    db,
    dbPath,
    heat,
    orgKeys,
    close: () => closeDb(),
    start: () =>
      new Promise((resolve, reject) => {
        server.once('error', reject);
        server.listen(port, host, () => {
          server.removeListener('error', reject);
          const address = server.address();
          const actual = typeof address === 'object' && address ? address.port : port;
          log(`[org] listening on http://${host}:${actual} (db=${dbPath}, key_id=${signingKeyId})`);
          resolve({ port: actual });
        });
      }),
  };
}

// ---------------------------------------------------------------------------
// CLI entry

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const port = Number(process.env.ORG_PORT || 8788);
  const host = process.env.ORG_HOST || '127.0.0.1';
  const app = createOrgServer({ host, port });
  app.start().catch((err) => {
    console.error(`[org] failed to start: ${err?.message || err}`);
    process.exitCode = 1;
  });
  let stopping = false;
  const stop = (signal) => {
    if (stopping) return;
    stopping = true;
    console.log(`[org] ${signal}: closing`);
    app.server.close(() => {
      app.close();
      process.exit(0);
    });
    setTimeout(() => process.exit(0), 5000).unref();
  };
  process.on('SIGTERM', () => stop('SIGTERM'));
  process.on('SIGINT', () => stop('SIGINT'));
}
