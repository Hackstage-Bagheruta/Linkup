#!/usr/bin/env node
/**
 * deploy/org/selftest/contract-fixture-server.mjs — TEST DOUBLE, not the product.
 *
 * The product backend is `server/org/` (branch feat/org-backend). It is not on `main` yet,
 * so this fixture exists for exactly one purpose: to let `deploy/org/selftest.sh` prove the
 * installer, the acceptance gate and the rollback work end to end — on a throwaway install
 * root, on a high port, as an unprivileged user, with no systemd, without touching a host.
 *
 * It implements ONLY the responses `deploy/org/verify.sh` asserts, straight from the frozen
 * contract (docs/ops/ORGANIZER-PLATFORM.md v1.2):
 *
 *   POST   /org/v1/session          {"secret"} -> 201 {token,expires_at,username,role,key_id}   §6 row 1
 *   DELETE /org/v1/session          -> 204                                                      §6 row 2
 *   GET    /org/v1/reports          -> 200 {reports:[…]} (bearer) / 401 (no bearer)             §6 row 3
 *   GET    /org/v1/announcements    -> 200 {announcements:[…]} (bearer)                         §6 row 5
 *   POST   /org/v1/users            -> 204, mints the desk address with scrypt (bootstrap bearer) RUNBOOK §D5
 *   POST   /device/v1/enroll        {"install_pubkey","sig"}, 55-byte preimage -> 201           §5.0
 *   POST   /device/v1/frames        {"frame"} -> 400 bad_signature / 400 frame_hex_invalid      §4, §5.1
 *   GET    /                        the desk site (static files)                                §10
 *
 * Everything else is 404 not_found, a wrong method is 405 + Allow (§4). It deliberately does
 * NOT implement the seven desk routes that need a database, POIs, heat or announcements POST:
 * the point is the deploy contract, not the product behaviour.
 *
 * The desk credential follows RUNBOOK §D5 exactly like the product: there is NO password in the
 * environment. POST /org/v1/users (lead bearer = ORG_DESK_TOKEN) mints the scrypt row, and
 * POST /org/v1/session tries the secret against every row. That is what makes the installer's
 * new provisioning step testable here.
 *
 * It refuses to start without ORG_SIGNING_SEED_HEX — the same "no key, no service" rule the
 * real backend applies, and the one selftest.sh leans on for its deliberate failure case.
 *
 * It never logs a client address, in keeping with §4 (do-not-log).
 */

import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

const env = process.env;
const HOST = env.ORG_HOST || '127.0.0.1';
const PORT = Number(env.ORG_PORT || 8788);
const HERE = path.dirname(new URL(import.meta.url).pathname);
// The desk root: ORG_SITE_DIR from org.env, else <release>/site (this file lives at
// <release>/deploy/org/selftest/…), which is what the vhost serves for '/'.
const SITE_DIR = env.ORG_SITE_DIR || path.resolve(HERE, '../../..', 'site');
const KEY_ID = Number(env.ORG_SIGNING_KEY_ID || 1);
const DESK_USER = env.ORG_DESK_USER || 'lead';
const DESK_TOKEN = env.ORG_DESK_TOKEN || '';
const SEED = (env.ORG_SIGNING_SEED_HEX || '').trim();

const log = (...a) => console.log('[fixture]', ...a);

// --- preconditions the real service also enforces --------------------------------
if (!/^[0-9a-f]{64}$/.test(SEED)) {
  console.error('[fixture] ORG_SIGNING_SEED_HEX is missing or not 64 lowercase hex: refusing to start');
  process.exit(1);
}
if (!/^[0-9a-f]{32,}$/.test(DESK_TOKEN)) {
  console.error('[fixture] ORG_DESK_TOKEN is missing or too short: refusing to start (it is the provisioning bearer)');
  process.exit(1);
}
// org_users equivalent: username -> { role, saltHex, hashHex }. RUNBOOK §D5: the hash is a row,
// never an environment variable. Persisted next to ORG_DB_PATH so a restart behaves like the
// product (the row survives), which is what lets the gate stay honest across restarts.
const USERS_FILE = `${env.ORG_DB_PATH || path.join(HERE, 'org.db')}.fixture-users.json`;
const USERS = new Map(
  (() => {
    try {
      return Object.entries(JSON.parse(fs.readFileSync(USERS_FILE, 'utf8')));
    } catch {
      return [];
    }
  })(),
);
const persistUsers = () => {
  try {
    fs.writeFileSync(USERS_FILE, JSON.stringify(Object.fromEntries(USERS)), { mode: 0o600 });
  } catch (err) {
    console.error(`[fixture] could not persist ${USERS_FILE}: ${err?.message || err}`);
  }
};
const SESSIONS = new Map();

// --- helpers ---------------------------------------------------------------------
const sendJson = (res, status, body, headers = {}) => {
  const text = JSON.stringify(body);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'cache-control': 'no-store',
    'x-content-type-options': 'nosniff',
    ...headers,
  });
  res.end(text);
};
const sendEmpty = (res, status, headers = {}) => {
  res.writeHead(status, { 'cache-control': 'no-store', ...headers });
  res.end();
};
const fail = (res, status, error, headers) => sendJson(res, status, { error }, headers);

const bearer = (req) => {
  const h = String(req.headers.authorization || '');
  return h.startsWith('Bearer ') ? h.slice(7).trim() : null;
};
const sha256 = (buf) => crypto.createHash('sha256').update(buf).digest();
const spkiFromRaw = (raw32) =>
  Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), raw32]);

const readBody = (req) =>
  new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (c) => {
      total += c.length;
      if (total > 4096) {
        reject(Object.assign(new Error('body_too_large'), { code: 'body_too_large' }));
        req.destroy();
        return;
      }
      chunks.push(c);
    });
    req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    req.on('error', reject);
  });

const parseJson = (text) => {
  if (!text.trim()) return { ok: false, why: 'empty_body' };
  try {
    return { ok: true, value: JSON.parse(text) };
  } catch {
    return { ok: false, why: 'invalid_json' };
  }
};

// Same parameters the product pins (RUNBOOK §D5): scrypt N=16384 r=8 p=1, keylen 32,
// 16-byte salt as lowercase hex, 64-hex output.
const scryptHex = (secret, saltHex) =>
  crypto.scryptSync(secret, Buffer.from(saltHex, 'hex'), 32, { N: 16384, r: 8, p: 1 }).toString('hex');
const deskUserFor = (secret) => {
  if (typeof secret !== 'string' || secret.length === 0) return null;
  for (const [username, row] of USERS) {
    const hash = Buffer.from(scryptHex(secret, row.saltHex), 'hex');
    const want = Buffer.from(row.hashHex, 'hex');
    if (hash.length === want.length && crypto.timingSafeEqual(hash, want)) return { username, ...row };
  }
  return null;
};

// --- a LOW-6 frame check that is honest about what it verifies -------------------
// Header 38 B || payload || 64 B signature (LOW-6 §2.2/§2.3). Only what verify.sh needs:
// lowercase-hex shape, REPORT/VOTE shape with src_id == SHA-256(pk)[0..8], and the Ed25519
// signature over header(hop=0)||payload (SPEC §7.1).
function decodeReportFrame(hexFrame) {
  if (typeof hexFrame !== 'string' || !/^[0-9a-f]+$/.test(hexFrame) || hexFrame.length % 2 !== 0) {
    return { ok: false, reason: 'frame_hex_invalid' };
  }
  const f = Buffer.from(hexFrame, 'hex');
  if (f.length < 38) return { ok: false, reason: 'length' };
  if (f[0] !== 0x01 || f[1] !== 0x03) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = 38 + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + 64) return { ok: false, reason: 'length' };
  if (f.subarray(28, 36).toString('hex') !== 'ffffffffffffffff') return { ok: false, reason: 'dst_id' };
  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  if (payload.length < 3) return { ok: false, reason: 'payload_len' };
  const kind = payload[1];
  if (kind !== 0x03 && kind !== 0x04) return { ok: false, reason: 'unknown_kind' };
  if (payloadLen !== 44) return { ok: false, reason: 'payload_len' };
  const pk = payload.subarray(12, 44);
  if (!sha256(pk).subarray(0, 8).equals(f.subarray(20, 28))) return { ok: false, reason: 'src_id' };
  // signed bytes: the header with hop_count forced to 0, then the payload (SPEC §7.1)
  const header = Buffer.from(f.subarray(0, 38));
  header[3] = 0x00;
  const signed = Buffer.concat([header, payload]);
  let verified = false;
  try {
    verified = crypto.verify(null, signed, { key: spkiFromRaw(pk), format: 'der', type: 'spki' }, sig);
  } catch {
    verified = false;
  }
  if (!verified) return { ok: false, reason: 'bad_signature' };
  return { ok: true, msgId: f.subarray(6, 14).toString('hex') };
}

// --- static desk ----------------------------------------------------------------
const CONTENT_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.geojson': 'application/geo+json; charset=utf-8',
  '.svg': 'image/svg+xml',
  '.png': 'image/png',
};

function serveStatic(res, pathname) {
  if (!SITE_DIR) {
    fail(res, 404, 'not_found');
    return;
  }
  const rel = pathname === '/' ? 'index.html' : pathname.replace(/^\/+/, '');
  const target = path.resolve(SITE_DIR, rel);
  if (!target.startsWith(path.resolve(SITE_DIR) + path.sep) && target !== path.resolve(SITE_DIR, 'index.html')) {
    fail(res, 404, 'not_found');
    return;
  }
  fs.readFile(target, (err, data) => {
    if (err) {
      fail(res, 404, 'not_found');
      return;
    }
    res.writeHead(200, {
      'content-type': CONTENT_TYPES[path.extname(target)] || 'application/octet-stream',
      'cache-control': 'no-cache',
      'x-content-type-options': 'nosniff',
    });
    res.end(data);
  });
}

// --- routes ---------------------------------------------------------------------
const ALLOW = {
  '/org/v1/session': 'POST, DELETE, OPTIONS',
  '/org/v1/reports': 'GET, OPTIONS',
  '/org/v1/announcements': 'GET, OPTIONS',
  '/org/v1/users': 'POST, OPTIONS',
  '/device/v1/enroll': 'POST, OPTIONS',
  '/device/v1/frames': 'POST, OPTIONS',
  '/device/v1/reports/active': 'GET, OPTIONS',
  '/device/v1/announcements': 'GET, OPTIONS',
};

async function route(req, res, url, method) {
  // ---- desk session (§6 rows 1 and 2, §3) ----
  if (method === 'POST' && url.pathname === '/org/v1/session') {
    const parsed = parseJson(await readBody(req));
    if (!parsed.ok) return fail(res, 400, parsed.why);
    const body = parsed.value || {};
    const user = deskUserFor(body.secret);
    if (!user) return fail(res, 401, 'unauthorized');
    const token = crypto.randomBytes(32).toString('hex');
    const expiresAt = Math.floor(Date.now() / 1000) + 12 * 3600;
    SESSIONS.set(sha256(Buffer.from(token, 'hex')).toString('hex'), expiresAt);
    return sendJson(res, 201, {
      token,
      expires_at: expiresAt,
      username: user.username,
      role: user.role,
      key_id: KEY_ID,
    });
  }
  if (method === 'DELETE' && url.pathname === '/org/v1/session') {
    const token = bearer(req);
    if (!token) return fail(res, 401, 'unauthorized');
    SESSIONS.delete(sha256(Buffer.from(token, 'hex')).toString('hex'));
    return sendEmpty(res, 204);
  }

  // POST /org/v1/users — RUNBOOK §D5: the ONE documented way to mint a desk credential.
  // Auth is the bootstrap lead bearer (ORG_DESK_TOKEN), never a desk session.
  if (method === 'POST' && url.pathname === '/org/v1/users') {
    if (bearer(req) !== DESK_TOKEN) return fail(res, 401, 'unauthorized');
    const parsed = parseJson(await readBody(req));
    if (!parsed.ok) return fail(res, 400, parsed.why);
    const body = parsed.value || {};
    if (typeof body.username !== 'string' || body.username.length < 3 || body.username.length > 48) {
      return fail(res, 400, 'invalid_username');
    }
    if (typeof body.password !== 'string' || body.password.length < 12) return fail(res, 400, 'weak_password');
    if (body.role !== 'organizer' && body.role !== 'lead') return fail(res, 400, 'invalid_role');
    const saltHex = crypto.randomBytes(16).toString('hex');
    USERS.set(body.username, { role: body.role, saltHex, hashHex: scryptHex(body.password, saltHex) });
    persistUsers();
    return sendEmpty(res, 204);
  }

  const deskAuth = () => {
    const token = bearer(req);
    if (!token) return false;
    const key = sha256(Buffer.from(token, 'hex')).toString('hex');
    const exp = SESSIONS.get(key);
    if (!exp) return false;
    if (exp <= Math.floor(Date.now() / 1000)) {
      SESSIONS.delete(key);
      return false;
    }
    return true;
  };

  if (method === 'GET' && url.pathname === '/org/v1/reports') {
    if (!deskAuth()) return fail(res, 401, 'unauthorized');
    return sendJson(res, 200, { generated_at: Math.floor(Date.now() / 1000), reports: [] });
  }
  if (method === 'GET' && url.pathname === '/org/v1/announcements') {
    if (!deskAuth()) return fail(res, 401, 'unauthorized');
    return sendJson(res, 200, { announcements: [] });
  }

  // ---- device (§5.0, §5.1) ----
  if (method === 'POST' && url.pathname === '/device/v1/enroll') {
    const parsed = parseJson(await readBody(req));
    if (!parsed.ok) return fail(res, 400, parsed.why);
    const { install_pubkey: pkHex, sig: sigHex } = parsed.value || {};
    if (typeof pkHex !== 'string' || !/^[0-9a-f]{64}$/.test(pkHex)) return fail(res, 400, 'invalid_install_pubkey');
    if (typeof sigHex !== 'string' || !/^[0-9a-f]{128}$/.test(sigHex)) return fail(res, 400, 'invalid_signature');
    const pk = Buffer.from(pkHex, 'hex');
    const preimage = Buffer.concat([Buffer.from('linkup-device-enroll-v1', 'ascii'), pk]);
    let ok = false;
    try {
      ok = crypto.verify(null, preimage, { key: spkiFromRaw(pk), format: 'der', type: 'spki' }, Buffer.from(sigHex, 'hex'));
    } catch {
      ok = false;
    }
    if (!ok) return fail(res, 401, 'bad_signature');
    return sendJson(res, 201, { enrolled: true, install_pubkey: pkHex });
  }
  if (method === 'POST' && url.pathname === '/device/v1/frames') {
    // §3: the bearer IS the install pubkey hex; no bearer at all is 401.
    const token = bearer(req);
    if (!token || !/^[0-9a-f]{64}$/.test(token)) return fail(res, 401, 'unauthorized');
    const parsed = parseJson(await readBody(req));
    if (!parsed.ok) return fail(res, 400, parsed.why);
    const frame = parsed.value?.frame;
    if (typeof frame !== 'string' || !/^[0-9a-f]+$/.test(frame) || frame.length % 2 !== 0) {
      return fail(res, 400, 'frame_hex_invalid');
    }
    const decoded = decodeReportFrame(frame);
    if (!decoded.ok) return fail(res, 400, decoded.reason);
    return sendJson(res, 200, { accepted: true, msg_id: decoded.msgId });
  }
  if (method === 'GET' && (url.pathname === '/device/v1/reports/active' || url.pathname === '/device/v1/announcements')) {
    const token = bearer(req);
    if (!token || !/^[0-9a-f]{64}$/.test(token)) return fail(res, 401, 'unauthorized');
    return sendJson(res, 200, { server_time: Math.floor(Date.now() / 1000), reports: [], frames: [], announcements: [] });
  }

  // ---- known path, wrong method: 405 + Allow (§4) ----
  if (ALLOW[url.pathname]) return fail(res, 405, 'method_not_allowed', { allow: ALLOW[url.pathname] });

  // ---- everything else: the desk site, or 404 ----
  if (method === 'GET' || method === 'HEAD') {
    if (url.pathname.startsWith('/org/') || url.pathname.startsWith('/device/')) return fail(res, 404, 'not_found');
    return serveStatic(res, url.pathname);
  }
  return fail(res, 404, 'not_found');
}

const server = http.createServer((req, res) => {
  const url = new URL(req.url || '/', `http://${HOST}:${PORT}`);
  const method = (req.method || 'GET').toUpperCase();
  // §4 do-not-log: no client address is ever written, only method + path + outcome code.
  res.on('finish', () => log(`${method} ${url.pathname} -> ${res.statusCode}`));
  route(req, res, url, method).catch((err) => {
    const code = err?.code === 'body_too_large' ? 413 : 500;
    if (code === 413) fail(res, 413, 'body_too_large');
    else fail(res, 500, 'internal');
  });
});

server.listen(PORT, HOST, () => {
  log(`listening on http://${HOST}:${PORT} (key_id ${KEY_ID}, site ${SITE_DIR || '(none)'}, desk users ${USERS.size})`);
  log('TEST FIXTURE for deploy/org/selftest.sh — not the product backend (server/org)');
});

for (const sig of ['SIGINT', 'SIGTERM']) {
  process.on(sig, () => {
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 2000).unref();
  });
}
