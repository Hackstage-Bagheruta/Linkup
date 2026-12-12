#!/usr/bin/env node
/**
 * HEAT-1 (6ba15da4): local reference heatmap aggregator + NET-LOC blind mailbox.
 *
 * This is a *reference* server, not a production deployment:
 *  - zero dependencies (node:http / node:crypto), state in RAM only;
 *  - POST /crowd  -> HEAT-0 aggregation (core/heatmap/heatmap.mjs);
 *  - GET  /heatmap -> the exact signed HEATMAP BCAST frame (same bytes as BLE);
 *  - PUT/GET /loc/{mailbox} -> NET-LOC (docs/spec/RADAR-3.md §NET.2, TTL 120 s, RAM only).
 *
 * Signing key: HEAT_SIGNING_SEED_HEX (32-byte hex) + HEAT_SIGNING_KEY_ID (default 1).
 * If no seed is supplied the public demo test key #1 is used, so local clients can verify
 * against the bundled org_keys.json. Never use that key for a real deployment.
 */

import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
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

const nowSeconds = () => Math.floor(Date.now() / 1000);

function sendJson(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    'content-type': 'application/json; charset=utf-8',
    'content-length': Buffer.byteLength(payload),
    'cache-control': 'no-store',
    'access-control-allow-origin': '*',
  });
  res.end(payload);
}

function sendEmpty(res, status) {
  res.writeHead(status, {
    'cache-control': 'no-store',
    'access-control-allow-origin': '*',
  });
  res.end();
}

function readBody(req, maxBytes = MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    req.on('data', (chunk) => {
      total += chunk.length;
      if (total > maxBytes) {
        reject(new Error('body_too_large'));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on('end', () => resolve(Buffer.concat(chunks)));
    req.on('error', reject);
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

function ipPrefixFor(req) {
  let ip = req.socket?.remoteAddress || 'unknown';
  if (ip.startsWith('::ffff:')) ip = ip.slice('::ffff:'.length);
  const prefix = ip.includes(':')
    ? ip.split(':').slice(0, 3).join(':') // IPv6 /48
    : ip.split('.').slice(0, 3).join('.'); // IPv4 /24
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
      });
      cachedSnapshot = { createdAt: at, httpResponse: built.httpResponse };
    }
    return cachedSnapshot.httpResponse;
  }

  /** mailbox -> { body, expiresAtMs } (RAM only, latest wins). */
  const locMailboxes = new Map();
  /** ip -> { windowStartMs, count } for the /loc rate limit. */
  const locRate = new Map();

  function locRateLimited(req) {
    const at = nowMs();
    const key = req.socket?.remoteAddress || 'unknown';
    const entry = locRate.get(key);
    if (!entry || at - entry.windowStartMs >= LOC_RATE_WINDOW_MS) {
      locRate.set(key, { windowStartMs: at, count: 1 });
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
  }

  const server = http.createServer(async (req, res) => {
    try {
      const url = new URL(req.url || '/', 'http://localhost');
      const method = (req.method || 'GET').toUpperCase();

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
        sendJson(res, 200, { ok: true, zone_count: zoneCount, key_id: signingKeyId, reemit_sec: reemitSec });
        return;
      }

      if (method === 'POST' && url.pathname === '/crowd') {
        let body;
        try {
          body = parseJsonBody(await readBody(req));
        } catch (e) {
          sendJson(res, 400, { error: String(e.message || 'invalid_body') });
          return;
        }
        const at = now();
        const result = aggregator.submitUplink(body, at, { ipPrefix: ipPrefixFor(req) });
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
          body = parseJsonBody(await readBody(req));
        } catch (e) {
          sendJson(res, 400, { error: String(e.message || 'invalid_body') });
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
        if (locRateLimited(req)) {
          sendJson(res, 429, { error: 'rate_limited' });
          return;
        }
        const mailbox = locMatch[1];
        if (method === 'PUT') {
          let body;
          try {
            body = parseJsonBody(await readBody(req, 2048));
          } catch (e) {
            sendJson(res, 400, { error: String(e.message || 'invalid_body') });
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
        sendJson(res, 405, { error: 'method_not_allowed' });
        return;
      }

      sendJson(res, 404, { error: 'not_found' });
    } catch (err) {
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
  const reemitSec = Number(process.env.HEAT_REEMIT_SEC || HEAT_CONSTANTS.reemitSec);
  const { start } = createHeatServer({ host, port, signingKeyId: keyId, reemitSec });
  start().catch((err) => {
    console.error(`[heat] failed to start: ${err?.message || err}`);
    process.exitCode = 1;
  });
}
