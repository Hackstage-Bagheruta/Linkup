#!/usr/bin/env node
/**
 * HEAT-1 (6ba15da4): heatmap aggregator + NET-LOC blind mailbox.
 *
 * Zero dependencies (node:http / node:crypto), all state in RAM:
 *  - POST /crowd  -> HEAT-0 aggregation (core/heatmap/heatmap.mjs);
 *  - GET  /heatmap -> the exact signed HEATMAP BCAST frame (same bytes as BLE);
 *  - PUT/GET /loc/{mailbox} -> NET-LOC (docs/spec/RADAR-3.md §NET.2, TTL 120 s, RAM only);
 *  - POST /organizer -> organizer override, only when HEAT_ORGANIZER_TOKEN is set;
 *  - POST /grid + GET /grid -> HEAT-GRID v2 (docs/spec/HEAT-GRID.md §4), only when HEAT_GRID=1.
 *
 * HEAT-GRID v2 is additive and off by default: with `HEAT_GRID` unset the two `/grid` routes do not exist (they
 * fall through to the same 404 as any unknown path) and every v1 byte on every v1 route is unchanged.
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
  encodeHeader,
  isReservedSrcId,
  keyFromSeed,
  loadHeatZones,
  signedBytes,
  srcIdFor,
} from '../../core/heatmap/heatmap.mjs';
import {
  GRID,
  aggregateCells,
  cellBbox,
  decodeGridPayload,
  encodeGridPayload,
  unpackCell,
} from '../../core/heatmap/grid.mjs';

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

// MARK: - HEAT-GRID v2 (docs/spec/HEAT-GRID.md §4; routes exist only with HEAT_GRID=1)
//
// The server is a thin shell around `core/heatmap/grid.mjs` here: the payload layout, the cell id scheme, the
// aggregation and the privacy floor all live there (frozen by HEAT-GRID §3/§5) and are only *called*. What is
// server-specific, and therefore lives in this file, is the envelope: the 63-byte uplink preimage of §4.1, the
// v1 BCAST frame wrapper of §3 around a v2 payload, the read-side body of §4.2, and the region window.

/** Domain separator of the v2 uplink signature: 17 ASCII bytes, disjoint from v1's `linkup-heat-up-v1`. */
export const GRID_UPLINK_DOMAIN = 'linkup-heat-up-v2';

/** Verbatim length of the §4.1 preimage; asserted below so a future edit cannot silently reshape it. */
export const GRID_UPLINK_PREIMAGE_LEN = 63;

/**
 * Region geometry: one region is a 4x4 block of grid cells — exactly `GRID.maxCellsPerPayload` (16) cells, so a
 * region frame is one payload that can hold every publishable cell of its region with nothing clipped and no
 * arbitrary subset. The region of a cell is two integer divisions, so every port derives the same one from a cell
 * id alone and the choice never needs to appear on the wire (see server/heatmap/README.md).
 */
export const GRID_REGION_CELLS_PER_SIDE = 4;

/** §9 ruling 2: `cell_id` travels as a u64, but anything >= 2^40 is refused. */
const GRID_CELL_ID_WIRE_LIMIT = 2 ** 40;

/** Highest id the half-open domain can produce: the north-east corner, 319_999_999_999 (§2.2). */
const GRID_MAX_CELL_ID =
  (GRID.latCellMax - GRID.latCellMin) * GRID.lonSpan + (GRID.lonCellMax - GRID.lonCellMin);

/** TTL of an emitted v2 region frame: the same 300 s the v1 HEATMAP frame carries. */
const GRID_TTL_SEC = HEAT_CONSTANTS.ttlSec;

/** RAM valves: inert reports and cached region frames must not grow without bound. */
const GRID_MAX_REPORTS = 50_000;
const GRID_MAX_REGION_FRAMES = 1024;

const GRID_HEX_64_RE = /^[0-9a-f]{64}$/;
const GRID_HEX_128_RE = /^[0-9a-f]{128}$/;

/**
 * `HEAT_GRID` -> whether the v2 routes exist. Only the exact value `1` enables them; unset, empty, `0`, `true`
 * and every typo leave them off, because the default of a privacy-relevant feature must be "off".
 * @param {string|undefined|null} raw
 * @returns {boolean}
 */
export function parseGridFlag(raw) {
  if (raw === undefined || raw === null) return false;
  return String(raw).trim() === '1';
}

/** True for an id the half-open grid domain can actually produce (§2.1, §2.2 north-east corner). */
export function isGridCellId(value) {
  return Number.isInteger(value) && value >= 0 && value <= GRID_MAX_CELL_ID;
}

/**
 * The region (4x4 block of cells) a cell belongs to. Integer division on the unpacked cell index, so negative
 * indices floor toward the south-west exactly like the half-open cell scheme does.
 * @param {number} cellId
 * @returns {{latRegion:number, lonRegion:number}}
 */
export function regionOfCell(cellId) {
  const { latCell, lonCell } = unpackCell(cellId);
  return {
    latRegion: Math.floor(latCell / GRID_REGION_CELLS_PER_SIDE),
    lonRegion: Math.floor(lonCell / GRID_REGION_CELLS_PER_SIDE),
  };
}

/** Stable map key for a region. */
export function regionKeyOf({ latRegion, lonRegion }) {
  return `${latRegion}:${lonRegion}`;
}

/**
 * Canonical 63-byte preimage of the `POST /grid` Ed25519 signature (docs/spec/HEAT-GRID.md §4.1):
 *
 *   "linkup-heat-up-v2" (17 B ASCII)
 *   || cell_id       u64 BE (8 B) — 5 significant bytes zero-extended, so a wider id scheme is free later
 *   || level         u8     (1 B)
 *   || people_bucket u8     (1 B)
 *   || window_end    u32 BE (4 B)
 *   || install_pubkey       (32 B)
 *
 * The `-v2` in the domain string is the scheme marker (§9 ruling 2), so a v1 signature can never be replayed as a
 * v2 one: the two preimages differ in byte 16 and in nothing that could be confused.
 */
export function gridUplinkSignedBytes({ cell_id, level, people_bucket, window_end, install_pubkey }) {
  const pk = Buffer.isBuffer(install_pubkey) ? install_pubkey : Buffer.from(String(install_pubkey), 'hex');
  if (pk.length !== 32) throw new RangeError('install_pubkey must be 32 bytes');
  const buf = Buffer.alloc(GRID_UPLINK_PREIMAGE_LEN);
  Buffer.from(GRID_UPLINK_DOMAIN, 'ascii').copy(buf, 0);
  const high = Math.floor(cell_id / 2 ** 32);
  const low = cell_id - high * 2 ** 32;
  buf.writeUInt32BE(high >>> 0, 17);
  buf.writeUInt32BE(low >>> 0, 21);
  buf[25] = level & 0xff;
  buf[26] = people_bucket & 0xff;
  buf.writeUInt32BE(window_end >>> 0, 27);
  pk.copy(buf, 31);
  return buf;
}

/** v2 twin of `signUplink`, used by the tests and `verify_local_e2e.mjs` to act as a phone. */
export function signGridUplink({
  cell_id,
  level,
  people_bucket = HEAT_CONSTANTS.bucketUnknown,
  window_end,
  privateKey,
  publicKey,
}) {
  const pkHex = Buffer.isBuffer(publicKey) ? publicKey.toString('hex') : String(publicKey).toLowerCase();
  const payload = { cell_id, level, people_bucket, window_end, install_pubkey: pkHex };
  const sig = crypto.sign(null, gridUplinkSignedBytes({ ...payload, install_pubkey: Buffer.from(pkHex, 'hex') }), privateKey);
  return { ...payload, sig: sig.toString('hex') };
}

/**
 * Validates and verifies a `POST /grid` body. Same shape vocabulary as v1's `verifyUplink`, plus the two v2-only
 * refusals §9 ruling 2 requires: `cell_id_range` (>= 2^40) and `invalid_cell_id` (not an id the half-open domain
 * can produce). Every reason is a 400 except `bad_signature`, which is the 401 of §4.1.
 * @returns {{ok:boolean, reason:string|null}}
 */
export function verifyGridUplink(uplink, { nowSec }) {
  if (!uplink || typeof uplink !== 'object' || Array.isArray(uplink)) return { ok: false, reason: 'invalid_json' };
  const { cell_id, level, people_bucket, window_end, install_pubkey, sig } = uplink;

  if (!Number.isInteger(cell_id) || cell_id < 0) return { ok: false, reason: 'invalid_cell_id' };
  if (cell_id >= GRID_CELL_ID_WIRE_LIMIT) return { ok: false, reason: 'cell_id_range' };
  if (!isGridCellId(cell_id)) return { ok: false, reason: 'invalid_cell_id' };
  if (!Number.isInteger(level) || level < HEAT_CONSTANTS.minLevel || level > HEAT_CONSTANTS.maxLevel) {
    return { ok: false, reason: 'invalid_level' };
  }
  const bucketValid =
    Number.isInteger(people_bucket) &&
    ((people_bucket >= 0 && people_bucket <= 4) || people_bucket === HEAT_CONSTANTS.bucketUnknown);
  if (!bucketValid) return { ok: false, reason: 'invalid_bucket' };
  if (!Number.isInteger(window_end) || window_end < 0 || window_end > 0xffffffff) {
    return { ok: false, reason: 'invalid_window_end' };
  }
  if (window_end < nowSec - HEAT_CONSTANTS.windowSec || window_end > nowSec + HEAT_CONSTANTS.maxClockSkewSec) {
    return { ok: false, reason: 'window_out_of_range' };
  }
  if (typeof install_pubkey !== 'string' || !GRID_HEX_64_RE.test(install_pubkey)) {
    return { ok: false, reason: 'invalid_pubkey' };
  }
  if (typeof sig !== 'string' || !GRID_HEX_128_RE.test(sig)) {
    return { ok: false, reason: 'invalid_signature' };
  }

  const pkBuf = Buffer.from(install_pubkey, 'hex');
  if (isReservedSrcId(srcIdFor(pkBuf))) return { ok: false, reason: 'src_id_reserved' };

  const preimage = gridUplinkSignedBytes({ cell_id, level, people_bucket, window_end, install_pubkey: pkBuf });
  if (!verifyEd25519(pkBuf, preimage, Buffer.from(sig, 'hex'))) return { ok: false, reason: 'bad_signature' };
  return { ok: true, reason: null };
}

function verifyEd25519(pk32, message, sig64) {
  try {
    const spki = Buffer.concat([Buffer.from('302a300506032b6570032100', 'hex'), pk32]);
    const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
    return crypto.verify(null, message, key, sig64);
  } catch {
    return false;
  }
}

/**
 * Wraps a v2 payload in the v1 BCAST frame (HEAT-GRID §3): 38-byte header + payload + 64-byte Ed25519 signature,
 * signed over header-and-payload with hop_count = 0, exactly like a v1 HEATMAP frame. Nothing about the v1 encoder
 * changes — the wrapper reuses `encodeHeader`/`signedBytes` from `core/heatmap/heatmap.mjs`; only the payload comes
 * from `encodeGridPayload`. 116 B..206 B at hop 0, i.e. always inside the 512 B BLE cap.
 */
export function buildGridFrame({
  keyId,
  privateKey,
  publicKey,
  msgId,
  snapshotAt,
  ttlSec = GRID_TTL_SEC,
  cells,
}) {
  const payload = encodeGridPayload({ cells, keyId, snapshotAt });
  const srcId = srcIdFor(publicKey);
  if (isReservedSrcId(srcId)) throw new Error('server key produces reserved src_id');
  const header = encodeHeader({
    hopCount: 0,
    maxHops: HEAT_CONSTANTS.maxHops,
    msgId,
    createdAt: snapshotAt,
    ttlSec,
    srcId,
    payloadLen: payload.length,
  });
  const sig = crypto.sign(null, signedBytes(header, payload), privateKey);
  return Buffer.concat([Buffer.from(header), Buffer.from(payload), sig]);
}

/**
 * Reference v2 read path, used by the tests and the local end-to-end check (the server itself never needs it):
 * unwraps the v1 BCAST frame, verifies it against `orgKeys` exactly as a phone would, then decodes the v2 payload.
 * A v1 frame fed to it fails with `wrong_version` and a v2 frame fed to `decodeHeatmapFrame` fails with
 * `bad_payload_ver` — the two layouts are mutually unreadable rather than mutually corrupting (§3).
 * @returns {{ok:true, frame:object}|{ok:false, reason:string}}
 */
export function decodeGridFrame(frameBytes, orgKeys, { nowSec = null } = {}) {
  const buf = Buffer.isBuffer(frameBytes) ? frameBytes : Buffer.from(frameBytes ?? []);
  if (buf.length < HEAT_CONSTANTS.headerLen + GRID.payloadHeaderLen + GRID.cellRecordLen + HEAT_CONSTANTS.signatureLen) {
    return { ok: false, reason: 'frame_too_short' };
  }
  const hopCount = buf[3];
  if (hopCount > HEAT_CONSTANTS.maxHops) return { ok: false, reason: 'bad_hops' };
  const traceLen = 8 * hopCount;
  const payloadStart = HEAT_CONSTANTS.headerLen + traceLen;
  const payloadLen = buf.readUInt16BE(36);
  const expected = payloadStart + payloadLen + HEAT_CONSTANTS.signatureLen;
  if (buf.length !== expected) return { ok: false, reason: 'length_mismatch' };

  if (buf[1] !== HEAT_CONSTANTS.typeBcast) return { ok: false, reason: 'bad_type' };
  const header = buf.subarray(0, HEAT_CONSTANTS.headerLen);
  const trace = [];
  for (let i = 0; i < hopCount; i += 1) {
    const at = HEAT_CONSTANTS.headerLen + 8 * i;
    trace.push(buf.subarray(at, at + 8).toString('hex'));
  }
  const payload = buf.subarray(payloadStart, payloadStart + payloadLen);
  const sig = buf.subarray(payloadStart + payloadLen);

  const decoded = decodeGridPayload(payload);
  if (!decoded.ok) return decoded;
  const createdAt = buf.readUInt32BE(14);
  const ttlSec = buf.readUInt16BE(18);
  if (decoded.snapshotAt !== createdAt) return { ok: false, reason: 'timestamp_mismatch' };

  let orgPk = orgKeys instanceof Map ? orgKeys.get(decoded.keyId) : orgKeys?.[decoded.keyId];
  if (!orgPk) return { ok: false, reason: 'unknown_key_id' };
  if (typeof orgPk === 'string') orgPk = Buffer.from(orgPk, 'hex');
  if (!Buffer.isBuffer(orgPk) || orgPk.length !== 32) return { ok: false, reason: 'unknown_key_id' };
  if (!buf.subarray(20, 28).equals(srcIdFor(orgPk))) return { ok: false, reason: 'src_id_mismatch' };
  if (!verifyEd25519(orgPk, signedBytes(header, payload), sig)) return { ok: false, reason: 'bad_signature' };

  if (nowSec !== null) {
    if (createdAt > nowSec + HEAT_CONSTANTS.maxClockSkewSec) return { ok: false, reason: 'future_timestamp' };
    if (nowSec > createdAt + ttlSec) return { ok: false, reason: 'expired' };
  }

  return {
    ok: true,
    frame: {
      keyId: decoded.keyId,
      kind: payload[1],
      payloadVer: GRID.payloadVersion,
      msgId: buf.subarray(6, 14).toString('hex'),
      srcId: buf.subarray(20, 28).toString('hex'),
      hopCount,
      maxHops: buf[4],
      trace,
      createdAt,
      snapshotAt: decoded.snapshotAt,
      ttlSec,
      cellCount: decoded.cells.length,
      cells: decoded.cells,
    },
  };
}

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
  gridEnabled = parseGridFlag(process.env.HEAT_GRID),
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
  log(
    gridEnabled
      ? '[heat] HEAT-GRID v2 routes enabled (HEAT_GRID=1): POST /grid, GET /grid; v1 routes unchanged'
      : '[heat] HEAT-GRID v2 routes OFF (set HEAT_GRID=1 to enable /grid)',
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

  // --- HEAT-GRID v2 state (RAM only, like everything else; nothing here is touched when the flag is off) ------

  /**
   * Accepted v2 uplinks. A cell id is the ONLY location the server ever holds: `cellBbox` re-anchors it to the
   * cell's south-west corner before it reaches `aggregateCells`, and that corner maps back to the same cell id
   * (§2.3 half-open), so no sub-cell geometry enters aggregation.
   * @type {Array<{cellId:number, level:number, peopleBucket:number, installPubkey:string,
   *               windowEnd:number, receivedAt:number, ipPrefix:string}>}
   */
  const gridReports = [];
  /** @type {Map<number, {level:number, updatedAt:number}>} organizer override per cell id */
  const gridOrganizer = new Map();
  /** @type {Map<string, number>} install_pubkey -> last accepted second (the /crowd 60 s rule, per protocol) */
  const gridRate = new Map();
  /** @type {Map<string, {createdAt:number, httpResponse:object}>} region key -> cached signed frame */
  const gridRegionFrames = new Map();

  /** Drop reports that left the rolling window and rate-limit entries that expired. */
  function pruneGrid(at) {
    const cutoff = at - GRID.windowSec;
    const horizon = at + HEAT_CONSTANTS.maxClockSkewSec;
    let write = 0;
    for (let i = 0; i < gridReports.length; i += 1) {
      const report = gridReports[i];
      if (report.windowEnd >= cutoff && report.windowEnd <= horizon) gridReports[write++] = report;
    }
    gridReports.length = write;
    if (gridReports.length > GRID_MAX_REPORTS) {
      gridReports.splice(0, gridReports.length - GRID_MAX_REPORTS);
    }
    for (const [install, lastAt] of gridRate) {
      if (Math.abs(at - lastAt) >= HEAT_CONSTANTS.rateLimitSec) gridRate.delete(install);
    }
  }

  /**
   * One `aggregateCells` call over the whole store. The floor, the distinct-install dedup, MAD rejection, the
   * IP-prefix Sybil rules and the organizer override all happen inside `core/heatmap/grid.mjs` — this function
   * only translates the wire's cell ids into the report shape that module documents and hands over the clock.
   */
  function aggregateGrid(at) {
    pruneGrid(at);
    const reports = gridReports.map((report) => {
      const box = cellBbox(report.cellId);
      return {
        latE6: box.minLatE6,
        lonE6: box.minLonE6,
        level: report.level,
        peopleBucket: report.peopleBucket,
        installPubkey: report.installPubkey,
        windowEnd: report.windowEnd,
        receivedAt: report.receivedAt,
        ipPrefix: report.ipPrefix,
      };
    });
    const organizer = [...gridOrganizer].map(([cellId, entry]) => ({
      cellId,
      level: entry.level,
      updatedAt: entry.updatedAt,
    }));
    return aggregateCells(reports, { now: at, organizer });
  }

  /** Cells that may go on the wire: `status: 'ok'` with a real level. `insufficient`/`no_data` never do (§5.3). */
  function publishableCells(aggregation) {
    return aggregation.cells.filter(
      (cell) => cell.status === 'ok' && cell.level !== null && cell.reporterBucket !== null,
    );
  }

  /**
   * The §4.2 body for one region, cached for `reemitSec` exactly like `/heatmap` caches its snapshot: `server.mjs`
   * has no timer loop (re-emission is the lazy `at - createdAt >= reemitSec` rebuild), and the v2 region frames
   * ride that same machinery, so one frame per active region per re-emit interval with TTL 300 s.
   * @returns {object|null} null when the region has nothing publishable (there is no empty v2 frame: the encoder
   *   refuses zero cells, and inventing a placeholder cell would put a made-up level on the wire)
   */
  function gridRegionResponse({ latRegion, lonRegion }) {
    const at = now();
    const key = regionKeyOf({ latRegion, lonRegion });
    const cached = gridRegionFrames.get(key);
    if (cached && at - cached.createdAt < reemitSec) return cached.httpResponse;

    const inRegion = publishableCells(aggregateGrid(at)).filter(
      (cell) => regionKeyOf(regionOfCell(cell.cellId)) === key,
    );
    if (inRegion.length === 0) return null;
    const cells = inRegion.slice(0, GRID.maxCellsPerPayload);
    const frame = buildGridFrame({
      keyId: signingKeyId,
      privateKey,
      publicKey,
      msgId: crypto.randomBytes(8),
      snapshotAt: at,
      ttlSec: GRID_TTL_SEC,
      cells,
    });
    // `reemit_sec` is the EFFECTIVE interval this server evicts on (HEAT-REEMIT-FIELD): the same value /health
    // reports and the same one the cache above compares against, never the bare 90 s constant.
    const httpResponse = {
      version: GRID.payloadVersion,
      snapshot_at: at,
      ttl_sec: GRID_TTL_SEC,
      reemit_sec: reemitSec,
      cell_count: cells.length,
      frame_hex: frame.toString('hex'),
      frame_b64: frame.toString('base64'),
    };
    if (gridRegionFrames.size >= GRID_MAX_REGION_FRAMES) gridRegionFrames.clear();
    gridRegionFrames.set(key, { createdAt: at, httpResponse });
    return httpResponse;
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
        const health = {
          ok: true,
          service: 'linkup-uplink',
          zone_count: zoneCount,
          key_id: signingKeyId,
          reemit_sec: reemitSec,
        };
        if (gridEnabled) {
          // v2 fields only with the flag on, so a v1-only deployment's /health body stays what it was.
          const at = now();
          const cells = publishableCells(aggregateGrid(at));
          health.grid = true;
          health.grid_cell_count = cells.length;
          health.grid_region_count = new Set(cells.map((cell) => regionKeyOf(regionOfCell(cell.cellId)))).size;
        }
        sendJson(res, 200, health);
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
        if (gridEnabled && body.cell_id !== undefined) {
          // HEAT-GRID §5.4 organizer override for a cell: the same endpoint, token and level vocabulary as the v1
          // zone override, keyed by cell id instead of zone id. Additive: a body without `cell_id` (and every body
          // when the flag is off) takes the zone path below unchanged.
          if (!isGridCellId(body.cell_id)) {
            sendJson(res, 400, { error: 'invalid_cell_id' });
            return;
          }
          if (!(body.level === null || (Number.isInteger(body.level) && body.level >= 0 && body.level <= 4))) {
            sendJson(res, 400, { error: 'invalid_level' });
            return;
          }
          if (body.level === null) {
            gridOrganizer.delete(body.cell_id);
          } else {
            const updatedAt = Number.isInteger(body.updated_at) ? body.updated_at : now();
            gridOrganizer.set(body.cell_id, { level: body.level, updatedAt });
          }
          gridRegionFrames.clear(); // an override must be visible on the next GET /grid, like /heatmap
          sendEmpty(res, 204);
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

      // HEAT-GRID v2 (docs/spec/HEAT-GRID.md §4). With HEAT_GRID unset nothing here matches and `/grid` falls
      // through to the same 404 as any unknown path, so the v1 surface is byte-identical.
      if (gridEnabled && url.pathname === '/grid') {
        if (method === 'POST') {
          let body;
          try {
            body = parseJsonBody(await readBody(req, MAX_BODY_BYTES));
          } catch (e) {
            if (e instanceof BodyTooLargeError) req.resume();
            sendJson(res, bodyErrorStatus(e), { error: String(e.message || 'invalid_body') });
            return;
          }
          const at = now();
          const verdict = verifyGridUplink(body, { nowSec: at });
          if (!verdict.ok) {
            // §4.1: 401 is reserved for a signature that does not verify; every shape refusal is 400.
            sendJson(res, verdict.reason === 'bad_signature' ? 401 : 400, { error: verdict.reason });
            return;
          }
          // The 60 s per-install rule of /crowd, over a v2-only table: sharing v1's table would let a v2 report
          // spend a v1 budget and turn a v1 client's next /crowd into a 429, and v1 must not move.
          pruneGrid(at);
          const lastAt = gridRate.get(body.install_pubkey);
          if (lastAt !== undefined && Math.abs(at - lastAt) < HEAT_CONSTANTS.rateLimitSec) {
            sendJson(res, 429, { error: 'rate_limited' });
            return;
          }
          gridRate.set(body.install_pubkey, at);
          gridReports.push({
            cellId: body.cell_id,
            level: body.level,
            peopleBucket: body.people_bucket,
            installPubkey: body.install_pubkey,
            windowEnd: body.window_end,
            receivedAt: at,
            ipPrefix: ipPrefixFor(client.ip),
          });
          // Like /crowd: no cache invalidation here. A new report shows up in the next re-emitted region frame,
          // which is exactly the cadence the TTL and `reemit_sec` describe.
          sendEmpty(res, 204);
          return;
        }

        if (method === 'GET') {
          const rawCell = url.searchParams.get('cell');
          let region;
          if (rawCell !== null) {
            const cellId = /^\d{1,15}$/.test(rawCell) ? Number(rawCell) : null;
            if (cellId === null || !isGridCellId(cellId)) {
              sendJson(res, 400, { error: 'invalid_cell_id' });
              return;
            }
            region = regionOfCell(cellId);
          } else {
            // No ?cell: the region of the lowest publishable cell id, i.e. the first active region in id order.
            // Deterministic, derived from data only, and documented in server/heatmap/README.md.
            const cells = publishableCells(aggregateGrid(now()));
            if (cells.length === 0) {
              sendJson(res, 404, { error: 'no_grid_data' });
              return;
            }
            region = regionOfCell(cells[0].cellId);
          }
          const body = gridRegionResponse(region);
          if (!body) {
            // Nothing publishable in that region: absence, never a placeholder cell with a made-up level.
            sendJson(res, 404, { error: 'no_grid_data' });
            return;
          }
          sendJson(res, 200, body);
          return;
        }

        sendJson(res, 405, { error: 'method_not_allowed' }, { allow: 'GET, POST, OPTIONS' });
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

/**
 * CLI detection [D6, the trap `server/org/server.mjs` already fixed]: compare REAL paths.
 *
 * `node /opt/linkup-org/current/server/heatmap/server.mjs` is how the sidecar is started
 * (`deploy/heat-sidecar/`), and `current` is a symlink to the release directory. Node only resolves
 * the entry point's realpath with `--preserve-symlinks-main`, so `path.resolve(process.argv[1])`
 * keeps the symlink and never equals this module's realpath: the process started, opened no port,
 * logged nothing and exited 0 — while `Restart=always` reported the unit as healthy. A service must
 * not depend on a flag for its very first line of behaviour.
 */
function realPathOrNull(value) {
  if (!value) return null;
  try {
    return fs.realpathSync(value);
  } catch {
    return path.resolve(value);
  }
}

const isMain = Boolean(process.argv[1])
  && realPathOrNull(process.argv[1]) === realPathOrNull(fileURLToPath(import.meta.url));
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
