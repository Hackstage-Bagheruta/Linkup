#!/usr/bin/env node
/**
 * HEAT-1 (6ba15da4): heatmap aggregator + NET-LOC blind mailbox.
 *
 * Zero dependencies (node:http / node:crypto), all state in RAM:
 *  - POST /crowd  -> HEAT-0 aggregation (core/heatmap/heatmap.mjs);
 *  - GET  /heatmap -> the exact signed HEATMAP BCAST frame (same bytes as BLE);
 *  - PUT/GET /loc/{mailbox} -> NET-LOC (docs/spec/RADAR-3.md §NET.2, TTL 120 s, RAM only);
 *  - POST /organizer -> organizer override, only when HEAT_ORGANIZER_TOKEN is set.
 *
 * Signing key: HEAT_SIGNING_SEED_HEX (32-byte hex) + HEAT_SIGNING_KEY_ID (default 1).
 * If no seed is supplied the public demo test key #1 is used, so local clients can verify
 * against the bundled org_keys.json. Never use that key for a real deployment.
 *
 * Hosting (deploy/uplink/, RUNBOOK.md): the process is meant to sit behind nginx on
 * 127.0.0.1:8787. Because it then sees the proxy as its TCP peer, the real client IP is read
 * from `CF-Connecting-IP` **only** when that peer is a trusted proxy hop
 * (`HEAT_TRUSTED_PROXIES`, default the loopback addresses). A header from any other peer is
 * ignored (anti-Sybil / rate-limit spoofing). Nothing is ever written to disk, and the only
 * log line (unexpected request error) never contains an IP, a mailbox id or a body.
 */

import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  HEAT_CONSTANTS,
  HeatmapAggregator,
  loadHeatZones,
  keyFromSeed,
} from '../../core/heatmap/heatmap.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');

/** Public Demo Organizer Test Key #1 seed (docs/SPEC.md / test vectors); a demo key, not a secret. */
export const DEMO_SIGNING_SEED_HEX =
  '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';

const LOC_PATH_RE = /^\/loc\/([0-9a-f]{32})$/;
const LOC_TTL_MS = 120_000;
const LOC_RATE_LIMIT = 120;
const LOC_RATE_WINDOW_MS = 60_000;
const MAX_BODY_BYTES = 4096;
const MAX_LOC_BODY_BYTES = 2048;
/** RAM safety valve: a mailbox flood must not grow the process without bound. */
const MAX_LOC_MAILBOXES = 50_000;
/** Paths that exist, so an unsupported method there is 405 + Allow instead of 404. */
const KNOWN_PATHS = new Map([
  ['/health', 'GET, OPTIONS'],
  ['/heatmap', 'GET, OPTIONS'],
  ['/crowd', 'POST, OPTIONS'],
  ['/organizer', 'POST, OPTIONS'],
]);

/**
 * Proxy hops allowed to speak for the client through `CF-Connecting-IP`.
 * Default: loopback only, i.e. the nginx vhost in deploy/uplink/. Never `*` in production.
 */
export const DEFAULT_TRUSTED_PROXIES = Object.freeze(['127.0.0.1', '::1']);

const nowSeconds = () => Math.floor(Date.now() / 1000);

/** Body over the cap: answered with 413 instead of a generic 400. */
export class BodyTooLargeError extends Error {
  constructor() {
    super('body_too_large');
    this.name = 'BodyTooLargeError';
  }
}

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
  res.writeHead(status, {
    'cache-control': 'no-store',
    'access-control-allow-origin': '*',
    ...extraHeaders,
  });
  res.end();
}

function readBody(req, maxBytes = MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const declared = Number(req.headers?.['content-length']);
    if (Number.isFinite(declared) && declared > maxBytes) {
      reject(new BodyTooLargeError());
      return;
    }
    const chunks = [];
    let total = 0;
    let settled = false;
    req.on('data', (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > maxBytes) {
        settled = true;
        reject(new BodyTooLargeError());
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => {
      if (settled) return;
      settled = true;
      resolve(Buffer.concat(chunks));
    });
    req.on('error', (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
  });
}

function constantTimeStringEqual(a, b) {
  if (typeof a !== 'string' || typeof b !== 'string') return false;
  const ab = Buffer.from(a, 'utf8');
  const bb = Buffer.from(b, 'utf8');
  if (ab.length !== bb.length) return false;
  return crypto.timingSafeEqual(ab, bb);
}

function parseJsonBody(buf) {
  if (!buf || buf.length === 0) throw new Error('empty_body');
  try {
    return JSON.parse(buf.toString('utf8'));
  } catch {
    throw new Error('invalid_json');
  }
}

function bodyErrorStatus(err) {
  return err instanceof BodyTooLargeError ? 413 : 400;
}

/** `::ffff:1.2.3.4` -> `1.2.3.4`, `[::1]` -> `::1`. Empty when not a string. */
export function normalizeIp(ip) {
  if (typeof ip !== 'string') return '';
  let value = ip.trim();
  if (value.startsWith('[') && value.endsWith(']')) value = value.slice(1, -1);
  if (value.toLowerCase().startsWith('::ffff:') && value.includes('.')) value = value.slice(7);
  return value;
}

function isIpLiteral(value) {
  return net.isIP(normalizeIp(value)) !== 0;
}

/** Exact IP match, or a `10.0.0.` style IPv4 prefix. `*` is accepted but means "trust anyone". */
export function isTrustedProxy(peerIp, trustedProxies = DEFAULT_TRUSTED_PROXIES) {
  const peer = normalizeIp(peerIp);
  if (!peer) return false;
  for (const entry of trustedProxies || []) {
    const candidate = normalizeIp(String(entry ?? ''));
    if (!candidate) continue;
    if (candidate === '*') return true;
    if (candidate === peer) return true;
    if (candidate.endsWith('.') && peer.startsWith(candidate)) return true;
  }
  return false;
}

/** Comma-separated env value -> list; an empty value trusts no hop at all. */
export function parseTrustedProxies(raw) {
  if (raw === undefined || raw === null) return [...DEFAULT_TRUSTED_PROXIES];
  if (typeof raw !== 'string' || raw.trim() === '') return [];
  return raw
    .split(',')
    .map((entry) => normalizeIp(entry))
    .filter(Boolean);
}

/**
 * `HEAT_REEMIT_SEC` -> cache/re-emit interval in seconds.
 *
 * Unset (or empty) keeps the documented default. Anything that is not a positive integer would poison the
 * cache comparison (`at - createdAt >= NaN` is always false, so the snapshot would be cached forever while
 * `/health` printed `reemit_sec: null`), so a bad value falls back to the default and is reported **once**
 * through `log` — an operator sees the typo without a stack trace and without a line per request.
 * @param {string|undefined|null} raw
 * @param {(message: string) => void} log called only when the value is rejected
 * @returns {number} the effective interval, always a positive integer
 */
export function parseReemitSec(raw, log = () => {}) {
  if (raw === undefined || raw === null || String(raw).trim() === '') return HEAT_CONSTANTS.reemitSec;
  const value = Number(raw);
  if (!Number.isInteger(value) || value < 1) {
    log(
      `[heat] WARNING: ignoring HEAT_REEMIT_SEC=${JSON.stringify(String(raw))} ` +
        `(expected a positive integer); using ${HEAT_CONSTANTS.reemitSec} s`,
    );
    return HEAT_CONSTANTS.reemitSec;
  }
  return value;
}

/**
 * The IP used for the Sybil prefix and the /loc rate limit.
 * `CF-Connecting-IP` (set by nginx from the Cloudflare-verified address) is honoured **only**
 * when the TCP peer is a trusted proxy hop and the value is a real IP literal.
 * @returns {{ip: string, viaProxy: boolean}}
 */
export function resolveClientIp(req, trustedProxies = DEFAULT_TRUSTED_PROXIES) {
  const peerIp =
    normalizeIp(req?.socket?.remoteAddress || req?.connection?.remoteAddress) || 'unknown';
  if (!isTrustedProxy(peerIp, trustedProxies)) return { ip: peerIp, viaProxy: false };
  const rawHeader = req?.headers?.['cf-connecting-ip'];
  const headerValue = Array.isArray(rawHeader) ? rawHeader[0] : rawHeader;
  const candidate = normalizeIp(headerValue);
  if (candidate && isIpLiteral(candidate)) return { ip: candidate, viaProxy: true };
  return { ip: peerIp, viaProxy: false };
}

function ipPrefixFor(ip) {
  const address = normalizeIp(ip) || 'unknown';
  const prefix = address.includes(':')
    ? address.split(':').slice(0, 3).join(':') // IPv6 /48
    : address.split('.').slice(0, 3).join('.'); // IPv4 /24
  return crypto.createHmac('sha256', ipPrefixSalt).update(prefix).digest().subarray(0, 8).toString('hex');
}

/** Mirrors core/netloc/netloc.mjs validateBody (docs/spec/RADAR-3.md §NET.2). */
function validateLocBody(body) {
  if (body === null || typeof body !== 'object' || Array.isArray(body)) return 'body_type';
  const keys = Object.keys(body).sort().join(',');
  if (keys !== 'c,mid,n,ts,v') return 'body_keys';
  if (body.v !== 1) return 'version';
  if (typeof body.mid !== 'string' || !/^[0-9a-f]{16}$/.test(body.mid)) return 'mid';
  if (!Number.isInteger(body.ts) || body.ts < 0 || body.ts > 0xffffffff) return 'ts';
  const n = unb64u(body.n);
  if (!n || n.length !== 12 || b64u(n) !== body.n) return 'nonce';
  const c = unb64u(body.c);
  if (!c || c.length !== 32 || b64u(c) !== body.c) return 'ciphertext';
  return null;
}

const b64u = (buf) => Buffer.from(buf).toString('base64url');
const unb64u = (s) => {
  if (typeof s !== 'string' || !/^[A-Za-z0-9_-]*$/.test(s)) return null;
  try {
    return Buffer.from(s, 'base64url');
  } catch {
    return null;
  }
};

let ipPrefixSalt = crypto.randomBytes(32);

/**
 * Build the HTTP server without listening. Tests use port 0 + a controllable clock.
 * @returns {{server: http.Server, aggregator: HeatmapAggregator, start: () => Promise<{port:number}>}}
 */
export function createHeatServer({
  zonesPath = path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
  orgKeysPath = path.join(REPO_ROOT, 'ios/LinkUp/Resources/org_keys.json'),
  host = '127.0.0.1',
  port = 8787,
  signingKeyId = 1,
  signingSeedHex = process.env.HEAT_SIGNING_SEED_HEX || DEMO_SIGNING_SEED_HEX,
  reemitSec = HEAT_CONSTANTS.reemitSec,
  now = nowSeconds,
  nowMs = () => Date.now(),
  organizerToken = process.env.HEAT_ORGANIZER_TOKEN || null,
  trustedProxies = parseTrustedProxies(process.env.HEAT_TRUSTED_PROXIES),
  log = (...args) => console.log(...args),
} = {}) {
  const zonesDoc = loadHeatZones(zonesPath);
  const zoneCount = zonesDoc.zone_count;
  const orgKeysDoc = JSON.parse(fs.readFileSync(orgKeysPath, 'utf8'));
  const orgKeys = new Map(orgKeysDoc.map((k) => [k.key_id, Buffer.from(k.pk, 'hex')]));

  const { privateKey, publicKey } = keyFromSeed(signingSeedHex);
  const expected = orgKeys.get(signingKeyId);
  if (!expected || !expected.equals(publicKey)) {
    throw new Error(`signing key does not match org_keys.json key_id=${signingKeyId}`);
  }
  if (signingSeedHex === DEMO_SIGNING_SEED_HEX) {
    log('[heat] WARNING: using the public demo signing key; set HEAT_SIGNING_SEED_HEX for a real deployment');
  }
  if (organizerToken && organizerToken.length < 16) {
    log('[heat] WARNING: HEAT_ORGANIZER_TOKEN is shorter than 16 characters');
  }
  if (trustedProxies.includes('*')) {
    log('[heat] WARNING: every proxy hop is trusted; CF-Connecting-IP can be spoofed');
  }
  log(
    `[heat] trusted proxy hops: ${trustedProxies.length ? trustedProxies.join(',') : 'none'} ` +
      `(CF-Connecting-IP ${trustedProxies.length ? 'honoured from them only' : 'ignored'})`,
  );

  ipPrefixSalt = crypto.randomBytes(32);
  const aggregator = new HeatmapAggregator({ zoneCount });

  /** @type {{createdAt:number, httpResponse:object}|null} */
  let cachedSnapshot = null;
  function currentSnapshot() {
    const at = now();
    if (!cachedSnapshot || at - cachedSnapshot.createdAt >= reemitSec) {
      const built = aggregator.buildSignedSnapshot({
        keyId: signingKeyId,
        privateKey,
        publicKey,
        msgId: crypto.randomBytes(8),
        nowSec: at,
        // The snapshot body must advertise the interval this server is actually evicting on, otherwise
        // /health (which reports `reemitSec`) and /heatmap disagree as soon as HEAT_REEMIT_SEC is set.
        reemitSec,
      });
      cachedSnapshot = { createdAt: at, httpResponse: built.httpResponse };
    }
    return cachedSnapshot.httpResponse;
  }

  /** mailbox -> { body, expiresAtMs } (RAM only, latest wins). */
  const locMailboxes = new Map();
  /** client ip -> { windowStartMs, count } for the /loc rate limit. */
  const locRate = new Map();

  function locRateLimited(clientIp) {
    const at = nowMs();
    const entry = locRate.get(clientIp);
    if (!entry || at - entry.windowStartMs >= LOC_RATE_WINDOW_MS) {
      locRate.set(clientIp, { windowStartMs: at, count: 1 });
      return false;
    }
    entry.count += 1;
    return entry.count > LOC_RATE_LIMIT;
  }

  function pruneLoc() {
    const at = nowMs();
    for (const [mailbox, entry] of locMailboxes) {
      if (at >= entry.expiresAtMs) locMailboxes.delete(mailbox);
    }
    // The per-IP rate-limit table is pruned too, otherwise one rotating-IP flood grows it forever.
    for (const [ip, entry] of locRate) {
      if (at - entry.windowStartMs >= LOC_RATE_WINDOW_MS) locRate.delete(ip);
    }
  }

  /** Keep the mailbox map bounded: drop the entry that expires first. */
  function evictSoonestExpiring() {
    let victim = null;
    let soonest = Infinity;
    for (const [mailbox, entry] of locMailboxes) {
      if (entry.expiresAtMs < soonest) {
        soonest = entry.expiresAtMs;
        victim = mailbox;
      }
    }
    if (victim !== null) locMailboxes.delete(victim);
  }

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url || '/', 'http://localhost');
      const method = (req.method || 'GET').toUpperCase();
      const client = resolveClientIp(req, trustedProxies);

      if (method === 'OPTIONS') {
        res.writeHead(204, {
          'access-control-allow-origin': '*',
          'access-control-allow-methods': 'GET,POST,PUT,OPTIONS',
          'access-control-allow-headers': 'content-type',
          'access-control-max-age': '600',
        });
        res.end();
        return;
      }

      if (method === 'GET' && url.pathname === '/health') {
        sendJson(res, 200, {
          ok: true,
          service: 'linkup-uplink',
          zone_count: zoneCount,
          key_id: signingKeyId,
          reemit_sec: reemitSec,
        });
        return;
      }

      if (method === 'POST' && url.pathname === '/crowd') {
        let body;
        try {
          body = parseJsonBody(await readBody(req, MAX_BODY_BYTES));
        } catch (e) {
          if (e instanceof BodyTooLargeError) req.resume();
          sendJson(res, bodyErrorStatus(e), { error: String(e.message || 'invalid_body') });
          return;
        }
        const at = now();
        const result = aggregator.submitUplink(body, at, { ipPrefix: ipPrefixFor(client.ip) });
        if (result.ok) {
          sendEmpty(res, 204);
        } else if (result.reason === 'rate_limited') {
          sendJson(res, 429, { error: result.reason });
        } else {
          sendJson(res, 400, { error: result.reason });
        }
        return;
      }

      if (method === 'POST' && url.pathname === '/organizer') {
        if (!organizerToken) {
          sendJson(res, 403, { error: 'organizer_disabled' });
          return;
        }
        if (!constantTimeStringEqual(req.headers.authorization, `Bearer ${organizerToken}`)) {
          sendJson(res, 403, { error: 'forbidden' });
          return;
        }
        let body;
        try {
          body = parseJsonBody(await readBody(req, MAX_BODY_BYTES));
        } catch (e) {
          if (e instanceof BodyTooLargeError) req.resume();
          sendJson(res, bodyErrorStatus(e), { error: String(e.message || 'invalid_body') });
          return;
        }
        if (!Number.isInteger(body.zone_id) || body.zone_id < 0 || body.zone_id >= zoneCount) {
          sendJson(res, 400, { error: 'invalid_zone' });
          return;
        }
        if (!(body.level === null || (Number.isInteger(body.level) && body.level >= 0 && body.level <= 4))) {
          sendJson(res, 400, { error: 'invalid_level' });
          return;
        }
        const updatedAt = Number.isInteger(body.updated_at) ? body.updated_at : now();
        aggregator.setOrganizerLevel(body.zone_id, body.level, updatedAt);
        cachedSnapshot = null; // organizer override must be visible on the next GET
        sendEmpty(res, 204);
        return;
      }

      if (method === 'GET' && url.pathname === '/heatmap') {
        sendJson(res, 200, currentSnapshot());
        return;
      }

      const locMatch = LOC_PATH_RE.exec(url.pathname);
      if (locMatch) {
        if (locRateLimited(client.ip)) {
          sendJson(res, 429, { error: 'rate_limited' });
          return;
        }
        const mailbox = locMatch[1];
        if (method === 'PUT') {
          let body;
          try {
            body = parseJsonBody(await readBody(req, MAX_LOC_BODY_BYTES));
          } catch (e) {
            if (e instanceof BodyTooLargeError) req.resume();
            sendJson(res, bodyErrorStatus(e), { error: String(e.message || 'invalid_body') });
            return;
          }
          const shapeError = validateLocBody(body);
          if (shapeError) {
            sendJson(res, 400, { error: shapeError });
            return;
          }
          const at = now();
          if (body.ts < at - 300 || body.ts > at + 300) {
            sendJson(res, 400, { error: 'ts_out_of_range' });
            return;
          }
          pruneLoc();
          if (!locMailboxes.has(mailbox) && locMailboxes.size >= MAX_LOC_MAILBOXES) {
            evictSoonestExpiring();
          }
          locMailboxes.set(mailbox, { body, expiresAtMs: nowMs() + LOC_TTL_MS });
          sendEmpty(res, 204);
          return;
        }
        if (method === 'GET') {
          pruneLoc();
          const entry = locMailboxes.get(mailbox);
          if (!entry) {
            sendJson(res, 404, { error: 'not_found' });
          } else {
            sendJson(res, 200, entry.body);
          }
          return;
        }
        sendJson(res, 405, { error: 'method_not_allowed' }, { allow: 'GET, PUT, OPTIONS' });
        return;
      }

      const allow = KNOWN_PATHS.get(url.pathname);
      if (allow) {
        sendJson(res, 405, { error: 'method_not_allowed' }, { allow });
        return;
      }

      sendJson(res, 404, { error: 'not_found' });
    } catch (err) {
      // Never log the URL, the client IP, a mailbox id or a body: only the error message.
      log(`[heat] request error: ${err?.message || err}`);
      if (!res.headersSent) sendJson(res, 500, { error: 'internal' });
      else res.end();
    }
  });

  function start() {
    return new Promise((resolve, reject) => {
      server.once('error', reject);
      server.listen(port, host, () => {
        server.removeListener('error', reject);
        const address = server.address();
        const actualPort = typeof address === 'object' && address ? address.port : port;
        log(`[heat] listening on http://${host}:${actualPort} (zones=${zoneCount}, key_id=${signingKeyId})`);
        resolve({ port: actualPort });
      });
    });
  }

  return { server, aggregator, start, orgKeys, zoneCount };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const port = Number(process.env.HEAT_PORT || process.env.PORT || 8787);
  const host = process.env.HEAT_HOST || '127.0.0.1';
  const keyId = Number(process.env.HEAT_SIGNING_KEY_ID || 1);
  // One validated value: a typo must not turn the cache cycle into a never-expiring snapshot (and /health
  // into `reemit_sec: null`). The warning is emitted here, once, at boot.
  const reemitSec = parseReemitSec(process.env.HEAT_REEMIT_SEC, (message) => console.log(message));
  // Deployment may keep the repo layout elsewhere (deploy/uplink/install.sh installs to
  // /opt/linkup-uplink), so both data files can be pointed at explicitly.
  const zonesPath = process.env.HEAT_ZONES_PATH || path.join(REPO_ROOT, 'fixtures/map/heat_zones.json');
  const orgKeysPath =
    process.env.HEAT_ORG_KEYS_PATH || path.join(REPO_ROOT, 'ios/LinkUp/Resources/org_keys.json');
  const { server, start } = createHeatServer({
    host,
    port,
    signingKeyId: keyId,
    reemitSec,
    zonesPath,
    orgKeysPath,
  });
  start().catch((err) => {
    console.error(`[heat] failed to start: ${err?.message || err}`);
    process.exitCode = 1;
  });

  // systemd stops the unit with SIGTERM; close the listener instead of dropping connections.
  let stopping = false;
  const stop = (signal) => {
    if (stopping) return;
    stopping = true;
    console.log(`[heat] ${signal}: closing listener`);
    server.close(() => {
      console.log('[heat] stopped');
      process.exit(0);
    });
    setTimeout(() => process.exit(0), 5000).unref();
  };
  process.on('SIGTERM', () => stop('SIGTERM'));
  process.on('SIGINT', () => stop('SIGINT'));
}
