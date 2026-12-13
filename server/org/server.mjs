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
 * Env: ORG_PORT (8788), ORG_HOST (127.0.0.1), ORG_DB_PATH, ORG_HEAT_URL, ORG_HEAT_TOKEN,
 *      ORG_HEAT_ZONES_PATH, ORG_SIGNING_SEED_HEX, ORG_SIGNING_KEY_ID (1), ORG_DESK_TOKEN,
 *      ORG_RETIRED_KEYS (public keys of an earlier desk key, kept served after a rotation).
 *
 * RULINGS BAKED IN (do not re-open — the conformance harness pins them):
 *  - duplicate_report is NOT a 409: re-posting the same REPORT frame is an idempotent accept
 *    ({accepted:true, duplicate:true}), because phones queue frames offline and retry. Only a
 *    RE-VOTE by the same device is refused silently (first vote wins, LOW-6 §4.2).
 *  - the desk surface is the frozen list and nothing else (§6, ruling D4): POST|DELETE
 *    /org/v1/session, GET /org/v1/reports, PATCH /org/v1/reports/{id} {status}, GET|POST
 *    /org/v1/announcements, GET /org/v1/heat, GET /org/v1/venues, PATCH /org/v1/pois/{id}.
 *    The v0 aliases /login, /logout, /whoami and /heatmap are GONE (404 not_found): a probe that
 *    still calls them is a broken probe, not a compatibility requirement. /org/v1/health and
 *    /org/v1/users are served although §6 lists them as absent, because the platform rehearsal
 *    (BOOT-2) and the deploy gate's desk provisioning probe them; they need a ruling, not a silent
 *    deletion. ORG-KEYS added a third facility, GET /org/v1/keys (unauthenticated, cacheable):
 *    it is the PUBLIC half of the signing key, which no other route answered, and without it no
 *    shipping phone can verify a desk frame (docs/ops/ORGANIZER-PLATFORM.md §6.4).
 *  - a RESOLVE frame produced by the desk MUST be served back in
 *    GET /device/v1/reports/active frames[], otherwise no phone ever learns the report is closed.
 *  - desk rows carry TWO independent fields (spec v1.3 §6.3, ORG-BACKEND-STATE-STATUS):
 *    `state` = the LOW-6 lifecycle (active|escalated|expired|resolved|dismissed, read-only, derived
 *    from votes + TTL + RESOLVE frames) and `status` = the organizer workflow (new|ack|resolved|
 *    dismissed, written only by PATCH). Mapping `escalated` onto "New" is the bug this split kills.
 *    `?status=` filters the workflow and `?state=` the lifecycle; `counts` keeps the lifecycle names
 *    and adds `counts.workflow`. The device route keeps its single `status` = lifecycle (§5.2).
 *  - enroll accepts two preimages during rollout (ORG-BACKEND-ENROLL-TOKEN): the RULED 56-byte
 *    'linkup-org-enroll-v1'||ts(u32 BE)||pubkey with `ts` validated BEFORE the signature, and the
 *    v1.2 55-byte 'linkup-device-enroll-v1'||pubkey bridge. Both answer 201 with the install pubkey
 *    hex AS the bearer (`token`/`device_token`, token_kind 'install_pubkey'): no opaque secret is
 *    minted, so nothing expires and no phone can be 401'd mid-event. Opaque tokens minted by older
 *    builds keep authenticating until they expire or are revoked.
 */

import http from 'node:http';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { openDb, one, all, run } from './db.mjs';
import {
  CATEGORIES,
  REPORT_CONSTANTS,
  ORG_REPORT_CONSTANTS,
  activeReportDto,
  countVotes,
  decodeFrame,
  decodeReportFrame,
  WORKFLOW_STATUSES,
  deskReportDto,
  frameHopTrace,
  frameRejectionCode,
  frameTimeError,
  isReportId,
  reportRateExceeded,
  reportState,
  zoneForFix,
} from './reports.mjs';
import { keyFromSeed, srcIdFor } from '../../core/reports/report.mjs';
// HEATMAP frames (GET /heatmap) are a different BCAST kind than LOW-6 report/vote/resolve frames:
// they MUST be decoded with the HEAT decoder, never with the LOW-6 one (one decoder per frame kind).
import { HEAT_CONSTANTS, buildHeatmapFrame, decodeHeatmapFrame } from '../../core/heatmap/heatmap.mjs';
import {
  alertBodyFromText,
  alertTitleFromText,
  buildAlertFrame,
  buildResolutionFrame,
  buildStageUpdateFrame,
  stageTitleFromPayload,
  validateAnnouncement,
  verifyAnnouncementFrame,
  verifyFrame,
} from './announce.mjs';
import { createHeatProxy, parseHeatmapLevels } from './heat.mjs';
// ORG-KEYS: the PUBLIC organizer key ring (GET /org/v1/keys). Never imports, derives or stores a seed.
import {
  KEYS_CACHE_CONTROL,
  assertPublicKeyShape,
  keysEtag,
  keysResponse,
  orgKeyMap,
  parseRetiredKeys,
  readOrgKeyLedger,
  syncOrgKeyLedger,
} from './keys.mjs';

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
  /**
   * Legacy opaque install tokens (v0). New enrollments mint NONE: the bearer IS the install pubkey
   * hex (spec v2 §5.0), so nothing expires and nothing has to be stored. The column stays so an
   * install enrolled by an older build keeps working.
   */
  deviceTokenTtlSec: 30 * 24 * 3600,
  enrollSkewSec: 300,
  /**
   * [RULED, spec v1.3 §5.0] 20-byte ASCII domain; preimage domain || ts(u32 BE) || pubkey(32) = 56 B.
   * `enrollDomain`/`enrollPreimageBytes` name the RULED shape, not the bridge: deployment tooling
   * introspects them (tools/e2e/platform_rehearsal.mjs reads enrollDomain + enrollSignedBytes) and
   * must see the bytes the contract froze, or it reports a disagreement that no longer exists.
   */
  enrollTimedDomain: 'linkup-org-enroll-v1',
  enrollTimedPreimageBytes: 56,
  enrollDomain: 'linkup-org-enroll-v1',
  enrollPreimageBytes: 56,
  /** [v1.2 contract form, bridge] 23-byte ASCII domain; preimage domain || pubkey(32) = 55 B, no ts. */
  enrollContractDomain: 'linkup-device-enroll-v1',
  enrollContractPreimageBytes: 55,
  scrypt: Object.freeze({ N: 16384, r: 8, p: 1, keylen: 32 }),
  /** Devices may not read other devices' reports; the desk sees aggregates only. */
  deskReportWindowSec: 24 * 3600,
  /** Announcement TTL chosen by the server (spec v2 §9 row 13: default 1800, range 1..21600). */
  announcementTtlSec: 1800,
  announcementTtlMaxSec: 21600,
});

const nowSecDefault = () => Math.floor(Date.now() / 1000);

// ---------------------------------------------------------------------------
// small crypto helpers

const sha256Hex = (value) => crypto.createHash('sha256').update(value).digest('hex');
const randomToken = () => crypto.randomBytes(32).toString('hex'); // opaque 32-byte hex bearer (msg 7313)

function scryptHex(password, saltHex) {
  const { N, r, p, keylen } = ORG_CONSTANTS.scrypt;
  return crypto.scryptSync(password, Buffer.from(saltHex, 'hex'), keylen, { N, r, p }).toString('hex');
}

function constantTimeEquals(a, b) {
  const ab = Buffer.from(String(a));
  const bb = Buffer.from(String(b));
  return ab.length === bb.length && crypto.timingSafeEqual(ab, bb);
}

/**
 * Enrollment preimages. Two shapes exist in the field and the deployment accepts BOTH, each verified
 * strictly against its own bytes (no leniency, no partial match):
 *
 *   TIMED  [RULED, spec v1.3 §5.0]  "linkup-org-enroll-v1"(20 ASCII) || ts(u32 BE) || pubkey(32) = 56 B
 *          This is what the deployed clients sign; `ts` is validated BEFORE the signature, so a
 *          wrong preimage surfaces `400 ts_out_of_range`, not `bad_signature` (§5.0, SEED-1).
 *   CONTRACT [v1.2 §5.0]            "linkup-device-enroll-v1"(23 ASCII) || pubkey(32) = 55 B, no ts.
 *          Kept working because the written contract, the device conformance harness and the
 *          platform rehearsal's SEED-1 all still send it; it is not a second contract but a bridge,
 *          and it disappears the day those three stop sending it.
 *
 * Both are domain-separated from every other signature in the product (LOW-6 frames sign header ||
 * payload with no ASCII domain; the HEAT uplink signs "linkup-heat-up-v1" || …).
 */
export function enrollTimedSignedBytes(ts, pubkeyHex) {
  const head = Buffer.from(ORG_CONSTANTS.enrollTimedDomain, 'ascii');
  const buf = Buffer.alloc(head.length + 4 + 32);
  if (buf.length !== ORG_CONSTANTS.enrollTimedPreimageBytes) {
    throw new Error(`timed enroll preimage drifted to ${buf.length} bytes`);
  }
  head.copy(buf, 0);
  buf.writeUInt32BE(ts >>> 0, head.length);
  Buffer.from(pubkeyHex, 'hex').copy(buf, head.length + 4);
  return buf;
}

export function enrollContractSignedBytes(pubkeyHex) {
  const head = Buffer.from(ORG_CONSTANTS.enrollContractDomain, 'ascii');
  const buf = Buffer.alloc(head.length + 32);
  if (buf.length !== ORG_CONSTANTS.enrollContractPreimageBytes) {
    throw new Error(`contract enroll preimage drifted to ${buf.length} bytes`);
  }
  head.copy(buf, 0);
  Buffer.from(pubkeyHex, 'hex').copy(buf, head.length);
  return buf;
}

/**
 * The historical export name, kept working for BOTH shapes because it is introspected:
 *   enrollSignedBytes(ts, pubkeyHex)  -> the RULED 56-byte timed preimage (what this server verifies)
 *   enrollSignedBytes(pubkeyHex)      -> the v1.2 55-byte contract preimage (the rollout bridge)
 * Deployment tooling calls the two-argument form to read the server's own bytes
 * (tools/e2e/platform_rehearsal.mjs SEED-1), so the arity decides the shape and neither caller is
 * left guessing. New code should call enrollTimedSignedBytes / enrollContractSignedBytes directly.
 */
export function enrollSignedBytes(tsOrPubkey, maybePubkey) {
  return maybePubkey === undefined
    ? enrollContractSignedBytes(tsOrPubkey)
    : enrollTimedSignedBytes(tsOrPubkey, maybePubkey);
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

/**
 * ORG-KEYS: the ONE response in this service that is cacheable. Every other route keeps
 * `cache-control: no-store` (`sendJson` above) because it answers with per-session or per-install
 * data; public organizer keys are identical for every client and are not a credential, so hiding
 * them from a cache buys nothing and costs every phone a round trip per frame. The ETag is derived
 * from the exact bytes served, so revalidation is a `304` with no body and a rotation can never be
 * masked by a stale entry (see `KEYS_CACHE_CONTROL` in keys.mjs).
 */
function sendKeys(req, res, body) {
  assertPublicKeyShape(body);
  const payload = JSON.stringify(body);
  const etag = keysEtag(payload);
  const headers = { 'cache-control': KEYS_CACHE_CONTROL, etag };
  const inm = req.headers?.['if-none-match'];
  if (typeof inm === 'string' && inm.split(',').some((tag) => tag.trim() === etag)) {
    res.writeHead(304, headers);
    res.end();
    return;
  }
  sendJson(res, 200, body, headers);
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

const safeJson = (text) => {
  if (typeof text !== 'string' || text === '') return null;
  try {
    return JSON.parse(text);
  } catch {
    return null;
  }
};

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
  // ORG-KEYS: the organizer PUBLIC keys a phone needs to verify a desk frame. Unauthenticated and
  // cacheable because public key material is not a credential — see the route comment and
  // docs/ops/ORGANIZER-PLATFORM.md §6.4 (threat model included).
  ['/org/v1/keys', 'GET, OPTIONS'],
  ['/org/v1/session', 'POST, DELETE, OPTIONS'],
  ['/org/v1/reports', 'GET, OPTIONS'],
  ['/org/v1/announcements', 'GET, POST, OPTIONS'],
  ['/org/v1/heat', 'GET, OPTIONS'],
  ['/org/v1/venues', 'GET, OPTIONS'],
  ['/org/v1/users', 'POST, OPTIONS'],
  ['/device/v1/enroll', 'POST, OPTIONS'],
  ['/device/v1/frames', 'POST, OPTIONS'],
  ['/device/v1/reports/active', 'GET, OPTIONS'],
  ['/device/v1/announcements', 'GET, OPTIONS'],
]);

const REPORT_PATH = /^\/org\/v1\/reports\/([0-9a-f]{16})$/;
/** An Ed25519 public key as lowercase hex, exactly as the wire spells it (spec v2 §5.0). */
const PUBKEY_HEX = /^[0-9a-f]{64}$/;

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
  heatToken = process.env.ORG_HEAT_TOKEN || process.env.HEAT_ORGANIZER_TOKEN || null,
  heatZonesPath = process.env.ORG_HEAT_ZONES_PATH || process.env.HEAT_ZONES_PATH
    || path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
  signingSeedHex = process.env.ORG_SIGNING_SEED_HEX || null,
  signingKeyId = Number(process.env.ORG_SIGNING_KEY_ID || 1),
  /**
   * ORG-KEYS: public keys from an earlier desk key that must keep being served (PUBLIC half only —
   * no seed exists for them here). `"2:<64 hex>"` pairs, comma/whitespace separated, or a JSON
   * array of `{key_id, pk_hex}`. See `server/org/keys.mjs` `parseRetiredKeys`.
   */
  retiredKeys = process.env.ORG_RETIRED_KEYS || null,
  deskToken = process.env.ORG_DESK_TOKEN || null,
  now = nowSecDefault,
  log = (...args) => console.log(...args),
  heatProxy = null,
} = {}) {
  const { db, close: closeDb } = openDb(dbPath);
  const heat = heatProxy ?? createHeatProxy({ baseUrl: heatUrl });
  // Bundled zones double as the venue/POI list (MSG 7313 §6 #10): id, name, centroid from the polygon.
  const zonesDoc = JSON.parse(fs.readFileSync(heatZonesPath, 'utf8'));
  const zones = (zonesDoc.zones ?? []).map((z) => {
    const ring = z.polygon ?? z.ring ?? [];
    const pts = ring.map(([lon, lat]) => [lon, lat]);
    const lat = pts.length ? pts.reduce((a, p) => a + p[1], 0) / pts.length : null;
    const lon = pts.length ? pts.reduce((a, p) => a + p[0], 0) / pts.length : null;
    return { id: `zone-${z.id}`, zone_id: z.id, name: z.name ?? `zone ${z.id}`, lat, lon };
  });
  const zoneCount = zonesDoc.zone_count ?? zones.length;
  // The polygon rings stay in the closure: a desk row's zone_id is the zone its STORED fix falls in
  // (REPORTS-VISIBILITY Z1), computed with the same point-in-polygon the heat path uses.
  const zoneRings = (zonesDoc.zones ?? []).map((z) => ({ id: z.id, polygon: z.polygon ?? z.ring ?? [] }));

  // --- org signing key -----------------------------------------------------
  if (!signingSeedHex) {
    throw new Error('ORG_SIGNING_SEED_HEX is required: resolutions and announcements must be signed');
  }
  const orgSigningKey = keyFromSeed(signingSeedHex);
  const orgPublicKey = orgSigningKey.publicKey;
  /**
   * ORG-KEYS (announcement key distribution): the PUBLIC key ring, in the DB so a rotation survives
   * a restart (`server/org/keys.mjs` `syncOrgKeyLedger`). `orgKeyRing` is what `GET /org/v1/keys`
   * serves; `orgKeys` is the same material as the `{ [key_id]: pk_hex }` table the verifiers in this
   * file already take — retired slots included, so a frame signed before a rotation still verifies
   * instead of turning every pre-rotation announcement into `unknown_key`.
   */
  const orgKeyRing = syncOrgKeyLedger(db, {
    keyId: signingKeyId,
    pkHex: orgPublicKey.toString('hex'),
    now: now(),
    retiredKeys: parseRetiredKeys(retiredKeys),
  });
  const orgKeys = orgKeyMap(orgKeyRing);

  /**
   * One stored announcement -> the desk/device view of it (ANNOUNCE-DESK-TEXT). The signed frame is
   * the only copy of the message, so `text` is decoded out of it and `verify` is a real Ed25519 check
   * against the desk's own key: the "Signed" badge is evidence, not structure. A row whose frame no
   * longer verifies (a rotated key, a corrupt blob) falls back to its stored columns and reports
   * `verify: {ok: false}` instead of failing the whole feed.
   */
  function announcementView(row) {
    const claim = verifyAnnouncementFrame(row.frame_hex, orgKeys);
    const text = claim.ok ? claim.text : null;
    const stage = claim.ok && claim.kind === 'stage' ? safeJson(claim.text) : null;
    const derived = row.kind === 'stage_update'
      ? { title: stageTitleFromPayload(stage), body: text }
      : { title: alertTitleFromText(text), body: alertBodyFromText(text) };
    return {
      title: row.title ?? derived.title,
      body: row.body ?? derived.body,
      text,
      stage: stage && typeof stage === 'object' && !Array.isArray(stage) ? stage : null,
      verify: claim.ok
        ? { ok: true, key_id: claim.keyId }
        : { ok: false, key_id: null, reason: claim.reason },
    };
  }

  /**
   * The title/body columns a POST persists. The v0 shape sends its own; the spec v2 shapes send one
   * signed string (alert) or a JSON payload (stage update) — those are derived from the frame input so
   * the desk history never renders "alert announcement".
   */
  function announcementColumns(announcement) {
    if (announcement.kind === 'stage_update') {
      return { title: stageTitleFromPayload(announcement.payload), body: JSON.stringify(announcement.payload) };
    }
    return {
      title: announcement.title ?? alertTitleFromText(announcement.text),
      body: announcement.body ?? alertBodyFromText(announcement.text),
    };
  }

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

  /**
   * Device auth (spec v2 §5.0 [RULED]): `Authorization: Bearer <install pubkey hex>`. The pubkey must
   * belong to an enrolled install; it never expires and no opaque token is minted. A token from an
   * older build (`device_tokens`) is still honoured so an already-enrolled phone keeps working.
   */
  function authDevice(req) {
    const token = bearer(req);
    if (!token) return { ok: false, reason: 'unauthorized' };
    if (PUBKEY_HEX.test(token)) {
      const dev = one(db, 'SELECT install_pk FROM devices WHERE install_pk = ?', token);
      if (dev) {
        run(db, 'UPDATE devices SET last_seen = ? WHERE install_pk = ?', now(), token);
        return { ok: true, installPk: token, bearerIsPubkey: true };
      }
    }
    const row = one(db, 'SELECT install_pk, expires_at, revoked FROM device_tokens WHERE token_hash = ?', sha256Hex(token));
    if (!row || row.revoked || row.expires_at <= now()) return { ok: false, reason: 'unauthorized' };
    run(db, 'UPDATE devices SET last_seen = ? WHERE install_pk = ?', now(), row.install_pk);
    return { ok: true, installPk: row.install_pk, bearerIsPubkey: false };
  }

  const requireRole = (auth, roles) => auth.ok && roles.includes(auth.role);

  /**
   * §4 [RULED, D3]: a rejected frame answers 400 with the LOW-6 validator's own word as `error` —
   * signature, src_id, out_of_bounds, category, payload_len, ttl, payload_version, unknown_kind, … —
   * taken verbatim from core/reports `decodeFrame` through `frameRejectionCode`. `frame_hex_invalid`
   * is reserved for a string that is not lowercase hex of the right length. `reason` carries the
   * validator's word only when the two differ (a hex/length rejection), so there is exactly one
   * vocabulary on the wire and no `bad_*` translation table anywhere.
   */
  function sendFrameRejection(res, reason) {
    const code = frameRejectionCode(reason);
    sendJson(res, 400, code === reason ? { error: code } : { error: code, reason });
  }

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

    /**
     * ORG-KEYS (announcement key distribution): `GET /org/v1/keys` — the organizer PUBLIC key ring.
     *
     * Why it exists: a phone verifies a desk frame against a `key_id` -> `pk` table it already holds
     * (SPEC §7.1/§7.2), and both app trust stores ship EMPTY, so without this endpoint nothing on a
     * shipping build can verify a desk announcement — the only alternatives were a paste on every
     * handset or a debug-only bundled anchor (docs/ops/ANNOUNCE-KEY-TRUST.md §2/§3).
     *
     * Why unauthenticated: the material IS public by definition (a signature's public half), it is
     * identical for every client, and a phone announces itself by holding nothing. The threat model
     * is written out in docs/ops/ORGANIZER-PLATFORM.md §6.4: a client that fetches over HTTPS trusts
     * TLS, so a hostile TLS termination can substitute keys and forge frames it signs itself — that
     * is the same power it already has over the page and the frames it serves, and it is bounded by
     * the fingerprint the operator reads off the desk host (`tools/org/desk_org_uri.mjs`). No
     * credential is exposed by serving this route to an anonymous caller, and no desk route is
     * weakened: every /org/v1 route below still requires its bearer.
     *
     * The body is built from the ledger, not from memory, and re-validated on the way out
     * (`assertPublicKeyShape`): there is no seed to leak, and a future field named like one fails the
     * response instead of shipping.
     */
    if (method === 'GET' && url.pathname === '/org/v1/keys') {
      const ring = readOrgKeyLedger(db);
      sendKeys(req, res, keysResponse({ entries: ring.length ? ring : orgKeyRing, serverTime: now() }));
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/session') {
      const body = parseJson(await readBody(req));
      // spec v2 §6 #1 [RULED] body: {"secret":"<desk password>"} -> 201
      //   {token, expires_at, username, role, key_id} — the ONLY place the identity is returned.
      // The legacy desk-web shape {user,pass} / {username,password} keeps working (200) so an older
      // web bundle is not locked out by the same deployment; it answers the same fields.
      const secret = typeof body?.secret === 'string' ? body.secret : null;
      const user = body?.user ?? body?.username;
      const pass = body?.pass ?? body?.password;
      const legacyShape = typeof user === 'string' && typeof pass === 'string';
      if (secret === null && !legacyShape) {
        sendJson(res, 400, { error: 'invalid_credentials_body' });
        return;
      }
      if (rateLimited(orgHits, 'login', 10, 60)) {
        sendJson(res, 429, { error: 'rate_limited' });
        return;
      }
      let row = null;
      if (secret !== null) {
        // No username in the RULED body: the secret identifies the desk user. Users are few, and the
        // scrypt test is constant-time per candidate, so the loop leaks nothing about WHICH one matched.
        for (const candidate of all(db, 'SELECT username, role, pw_salt, pw_scrypt, disabled FROM org_users')) {
          if (candidate.disabled) continue;
          if (constantTimeEquals(scryptHex(secret, candidate.pw_salt), candidate.pw_scrypt)) {
            row = candidate;
            break;
          }
        }
      } else {
        const found = one(db, 'SELECT username, role, pw_salt, pw_scrypt, disabled FROM org_users WHERE username = ?', user);
        if (found && !found.disabled && constantTimeEquals(scryptHex(pass, found.pw_salt), found.pw_scrypt)) {
          row = found;
        }
      }
      if (!row) {
        sendJson(res, 401, { error: 'unauthorized' });
        return;
      }
      const token = randomToken();
      const expiresTs = now() + ORG_CONSTANTS.orgTokenTtlSec;
      run(db, 'INSERT INTO org_tokens (token_hash, username, created_at, expires_at, revoked) VALUES (?, ?, ?, ?, 0)',
        sha256Hex(token), row.username, now(), expiresTs);
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', now(), row.username, 'session', null);
      const sessionBody = {
        token,
        expires_at: expiresTs,
        expires_ts: expiresTs,
        username: row.username,
        role: row.role,
        key_id: signingKeyId,
      };
      sendJson(res, secret !== null ? 201 : 200, sessionBody);
      return;
    }

    if (method === 'DELETE' && url.pathname === '/org/v1/session') {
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
      // spec v1.3 §6.3 rule 6: `?status=` filters the WORKFLOW field (it is the only mutable one, so
      // it is the one a desk filters by). The lifecycle filter is `?state=` (additive, same query
      // family) — the frozen list has no `?state=`, but leaving the desk no way to ask for "only
      // escalated" is what produced the escalated->new confusion in the rehearsal (UI-2b).
      //
      // REPORTS-VISIBILITY (Q1/QA-D9): the desk client's own sentinel for "no filter" is `all`
      // (`api.reports({status:"all",category:"all",zone:"all"})`), and `all` used to be compared as a
      // literal value — `?status=all` answered 0 rows, `?state=all` answered 0 rows, i.e. any caller
      // that spelled the default out got a blank desk and no error. `all`/``/absent now all mean
      // "no filter" on every desk filter, and `category`/`zone`/`since` are actually applied instead
      // of being accepted and silently ignored (an ignored filter shows data the operator asked to
      // hide — the worst of the two failures).
      const setFilter = (key) => {
        const raw = url.searchParams.get(key);
        if (raw === null) return null;
        const value = raw.trim();
        return value === '' || value === 'all' ? null : value;
      };
      const statusFilter = setFilter('status');
      const stateFilter = setFilter('state');
      const categoryFilter = setFilter('category');
      const zoneFilter = setFilter('zone');
      const sinceFilter = setFilter('since');

      const asIndex = (value, max) => {
        if (!/^\d{1,3}$/.test(value)) return null;
        const n = Number(value);
        return Number.isInteger(n) && n >= 0 && n <= max ? n : null;
      };
      let categoryCode = null;
      if (categoryFilter !== null) {
        categoryCode = asIndex(categoryFilter, 63);
        if (categoryCode === null || !CATEGORIES.some((c) => c.code === categoryCode)) {
          sendJson(res, 400, { error: 'invalid_category', allowed: CATEGORIES.map((c) => c.code) });
          return;
        }
      }
      let zoneIdFilter = null;
      if (zoneFilter !== null) {
        zoneIdFilter = asIndex(zoneFilter, Math.max(0, zoneCount - 1));
        if (zoneIdFilter === null) {
          sendJson(res, 400, { error: 'invalid_zone', max: Math.max(0, zoneCount - 1) });
          return;
        }
      }
      let sinceTs = null;
      if (sinceFilter !== null) {
        if (!/^\d{1,12}$/.test(sinceFilter)) {
          sendJson(res, 400, { error: 'invalid_since' });
          return;
        }
        sinceTs = Number(sinceFilter);
      }

      const rows = sinceTs === null
        ? all(db, 'SELECT * FROM reports ORDER BY created_at DESC LIMIT 200')
        : all(db, 'SELECT * FROM reports WHERE created_at >= ? ORDER BY created_at DESC LIMIT 200', sinceTs);
      const allReports = rows
        .map((row) => deskReportDto(
          row,
          all(db, 'SELECT yes FROM votes WHERE report_id = ? AND pending = 0', row.id),
          at,
          // the row's OWN stored fix (LOW-6 §2), never the category's default zone
          { zoneId: zoneForFix(zoneRings, row.lat_e6, row.lon_e6) },
        ));
      const reports = allReports
        .filter((r) => !statusFilter || r.status === statusFilter)
        .filter((r) => !stateFilter || r.state === stateFilter)
        .filter((r) => categoryCode === null || r.category === categoryCode)
        .filter((r) => zoneIdFilter === null || r.zone_id === zoneIdFilter);
      sendJson(res, 200, {
        generated_at: at,
        categories: CATEGORIES.map((c) => ({ code: c.code, id: c.id, threshold: c.threshold, ttl_sec: c.ttlSec })),
        // counts are of the LIFECYCLE by the names desks already chart, plus a workflow breakdown.
        // `dismissed` is its own lifecycle bucket because `reportState` returns exactly that word for
        // a desk-only closure: without it the four buckets silently stop summing to `total` the first
        // time an organizer dismisses anything (REPORTS-VISIBILITY Q3).
        counts: {
          total: reports.length,
          active: reports.filter((r) => r.state === 'active').length,
          escalated: reports.filter((r) => r.state === 'escalated').length,
          resolved: reports.filter((r) => r.state === 'resolved').length,
          dismissed: reports.filter((r) => r.state === 'dismissed').length,
          expired: reports.filter((r) => r.state === 'expired').length,
          workflow: WORKFLOW_STATUSES.reduce((acc, key) => {
            acc[key] = reports.filter((r) => r.status === key).length;
            return acc;
          }, {}),
        },
        reports,
      });
      return;
    }

    const orgReportMatch = REPORT_PATH.exec(url.pathname);
    const resolvePathMatch = /^\/org\/v1\/reports\/([0-9a-f]{16})\/resolve$/.exec(url.pathname);
    if ((orgReportMatch && method === 'PATCH') || (resolvePathMatch && method === 'POST')) {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : 'unauthorized' });
        return;
      }
      const body = method === 'POST' && resolvePathMatch ? { status: 'resolved' } : parseJson(await readBody(req));
      // Frozen spellings (msg 7313 + ORGANIZER-PLATFORM §6): {status:"resolved"|"dismissed"}.
      // The old {action:"resolve"|"dismiss"} shape is still accepted so nothing breaks mid-flight.
      const status = body?.status ?? (body?.action === 'resolve' ? 'resolved' : body?.action === 'dismiss' ? 'dismissed' : undefined);
      if (status !== 'resolved' && status !== 'dismissed') {
        sendJson(res, 400, { error: 'invalid_status' });
        return;
      }
      const id = (orgReportMatch ?? resolvePathMatch)[1];
      const row = one(db, 'SELECT * FROM reports WHERE id = ?', id);
      if (!row) {
        sendJson(res, 404, { error: 'not_found' });
        return;
      }
      const at = now();
      // Idempotent by report_id: a second resolve NEVER emits a second RESOLVE frame.
      let frameHex = row.resolution_frame ?? null;
      let emitted = false;
      if (!row.resolved_at) {
        if (status === 'resolved') {
          frameHex = buildResolutionFrame({
            signingSeedHex,
            keyId: signingKeyId,
            reportIdHex: id,
            createdAt: at,
          }).frameHex;
          emitted = true;
        }
        run(db, 'UPDATE reports SET resolved_at = ?, resolved_by = ?, resolution_status = ?, resolution_frame = ? WHERE id = ?',
          at, auth.username, status, frameHex, id);
        run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', at, auth.username, status, id);
      }
      const current = one(db, 'SELECT resolved_at, resolution_status, resolution_frame FROM reports WHERE id = ?', id);
      sendJson(res, 200, {
        report_id: id,
        id,
        status: current.resolution_status ?? status,
        action: current.resolution_status === 'dismissed' ? 'dismiss' : 'resolve',
        resolved_at: current.resolved_at ?? null,
        resolution_status: current.resolution_status ?? null,
        resolution_frame_hex: current.resolution_frame ?? null,
        resolution_kind: current.resolution_frame ? REPORT_CONSTANTS.kindResolve : null,
        emitted,
      });
      return;
    }

    if (method === 'POST' && url.pathname === '/org/v1/announcements') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : 'unauthorized' });
        return;
      }
      const body = parseJson(await readBody(req));
      const valid = validateAnnouncement(body);
      if (!valid.ok) {
        sendJson(res, 400, { error: valid.reason });
        return;
      }
      const at = now();
      const announcement = valid.value;
      // spec v2 §6.1/§9 row 13: the server chooses the TTL (default 1800, range 1..21600).
      const requestedTtl = announcement.ttlSec ?? ORG_CONSTANTS.announcementTtlSec;
      if (!Number.isInteger(requestedTtl) || requestedTtl < 1 || requestedTtl > ORG_CONSTANTS.announcementTtlMaxSec) {
        sendJson(res, 400, { error: 'invalid_ttl_sec' });
        return;
      }
      /**
       * [ANNOUNCE-COMPOSE-EXPIRY, qa/announce-compose] The desk picks an ABSOLUTE `expires_ts`; the
       * signed frame carries a TTL. Signing the TTL that belongs to the instant the organizer chose is
       * what keeps the two statements in agreement — and the desk never sent `ttl_sec`, so before this
       * every announcement was signed with the 1800 s default no matter what the composer said.
       *
       * That disagreement is not cosmetic: `GET /device/v1/announcements` reports
       * `ttl_sec = expires_ts - created_at`, and the iOS receive path
       * (ios/LinkUp/Models/AnnouncementsSync.swift, `AnnouncementDTO.verifiedAnnouncement`) returns nil
       * — the announcement is never shown — as soon as `ttl_sec` or `expires_ts` disagrees with the
       * frame. So the desk answered "Announcement sent. The server signed the frame", the history said
       * "Signed", and the phone dropped it. The composer's default (60 min) was one of the dropped ones;
       * only an expiry of exactly 30 min happened to agree.
       *
       * `expires_ts` is therefore re-derived from `at + ttlSec` in every shape (it was already that for
       * a `ttl_sec`-only body): the frame, the stored row and the device view now carry ONE expiry, and a
       * value outside the ruled 1..21600 s window is clamped rather than allowed to disagree.
       */
      const ttlSec = (announcement.ttlSec === null || announcement.ttlSec === undefined)
        && Number.isInteger(announcement.expiresTs)
        ? Math.min(Math.max(announcement.expiresTs - at, 1), ORG_CONSTANTS.announcementTtlMaxSec)
        : requestedTtl;
      const expiresTs = at + ttlSec;
      let built;
      try {
        built = announcement.kind === 'alert'
          ? buildAlertFrame({ signingSeedHex, keyId: signingKeyId, text: announcement.text, createdAt: at, ttlSec })
          : buildStageUpdateFrame({ signingSeedHex, keyId: signingKeyId, payload: announcement.payload, createdAt: at, ttlSec });
      } catch (err) {
        sendJson(res, 400, { error: 'invalid_announcement', reason: String(err?.message || err) });
        return;
      }
      const columns = announcementColumns(announcement);
      run(db, `INSERT INTO announcements (id, kind, frame_hex, title, body, priority, audience, created_at, expires_ts, created_by)
               VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
        built.msgIdHex, announcement.kind, built.frameHex, columns.title,
        columns.body, announcement.priority ?? 0,
        JSON.stringify(announcement.audience), at, expiresTs, auth.username);
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', at, auth.username, `announce_${announcement.kind}`, built.msgIdHex);
      sendJson(res, 201, {
        id: built.msgIdHex,
        msg_id: built.msgIdHex,
        kind: announcement.kind,
        key_id: built.keyId,
        created_at: at,
        expires_ts: expiresTs,
        ttl_sec: built.ttlSec,
        audience: announcement.audience,
        title: columns.title,
        body: columns.body,
        priority: announcement.priority ?? 0,
        text: announcement.kind === 'alert' ? announcement.text : JSON.stringify(announcement.payload),
        verify: { ok: true, key_id: built.keyId },
        frame_hex: built.frameHex,
        signed_frame_b64: Buffer.from(built.frameHex, 'hex').toString('base64'),
      });
      return;
    }

    if (method === 'GET' && url.pathname === '/org/v1/announcements') {
      const auth = authOrg(req);
      if (!auth.ok) {
        sendJson(res, auth.reason === 'rate_limited' ? 429 : 401, { error: auth.reason === 'rate_limited' ? 'rate_limited' : 'unauthorized' });
        return;
      }
      const sinceRaw = url.searchParams.get('since');
      const since = sinceRaw === null ? 0 : Number(sinceRaw);
      if (!Number.isFinite(since) || since < 0) {
        sendJson(res, 400, { error: 'invalid_since' });
        return;
      }
      const rows = all(db, 'SELECT * FROM announcements WHERE created_at >= ? ORDER BY created_at DESC LIMIT 50', since);
      sendJson(res, 200, {
        announcements: rows.map((r) => ({
          id: r.id,
          kind: r.kind,
          created_at: r.created_at,
          expires_ts: r.expires_ts,
          ...announcementView(r),
          priority: r.priority,
          audience: safeJson(r.audience) ?? { kind: 'all', zone_ids: [] },
          frame_hex: r.frame_hex,
          signed_frame_b64: Buffer.from(r.frame_hex, 'hex').toString('base64'),
        })),
      });
      return;
    }

    if (method === 'GET' && url.pathname === '/org/v1/venues') {
      const auth = authOrg(req);
      if (!auth.ok) {
        sendJson(res, auth.reason === 'rate_limited' ? 429 : 401, { error: auth.reason === 'rate_limited' ? 'rate_limited' : 'unauthorized' });
        return;
      }
      const statuses = new Map(all(db, 'SELECT poi_id, status FROM poi_status').map((r) => [r.poi_id, r.status]));
      sendJson(res, 200, {
        venue: zonesDoc.venue ?? zonesDoc.name ?? 'nibiru',
        zone_count: zoneCount,
        zones: zones.map((z) => ({ zone_id: z.zone_id, id: z.id, name: z.name })),
        pois: zones.map((z) => ({
          id: z.id,
          zone_id: z.zone_id,
          name: z.name,
          lat: z.lat,
          lon: z.lon,
          status: statuses.get(z.id) ?? 'open',
        })),
      });
      return;
    }

    const poiMatch = /^\/org\/v1\/pois\/([A-Za-z0-9._:-]{1,64})$/.exec(url.pathname);
    if (poiMatch && method === 'PATCH') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : 'unauthorized' });
        return;
      }
      const body = parseJson(await readBody(req));
      const status = body?.status;
      if (!['open', 'busy', 'closed', 'moved'].includes(status)) {
        sendJson(res, 400, { error: 'invalid_status' });
        return;
      }
      const poi = zones.find((z) => z.id === poiMatch[1] || `zone-${z.zone_id}` === poiMatch[1]);
      if (!poi) {
        sendJson(res, 404, { error: 'not_found' });
        return;
      }
      run(db, `INSERT INTO poi_status (poi_id, status, updated_at, updated_by) VALUES (?, ?, ?, ?)
               ON CONFLICT(poi_id) DO UPDATE SET status = excluded.status, updated_at = excluded.updated_at,
                 updated_by = excluded.updated_by`, poi.id, status, now(), auth.username);
      sendJson(res, 200, { id: poi.id, zone_id: poi.zone_id, status, updated_at: now() });
      return;
    }

    const heatZoneMatch = /^\/org\/v1\/heat\/(\d{1,3})$/.exec(url.pathname);
    if (heatZoneMatch && method === 'POST') {
      const auth = authOrg(req);
      if (!requireRole(auth, ['organizer', 'lead'])) {
        sendJson(res, auth.ok ? 403 : 401, { error: auth.ok ? 'forbidden' : 'unauthorized' });
        return;
      }
      const zoneId = Number(heatZoneMatch[1]);
      if (!Number.isInteger(zoneId) || zoneId < 0 || zoneId >= zoneCount) {
        sendJson(res, 400, { error: 'invalid_zone' });
        return;
      }
      const body = parseJson(await readBody(req));
      if (!(body?.level === null || (Number.isInteger(body?.level) && body.level >= 0 && body.level <= 4))) {
        sendJson(res, 400, { error: 'invalid_level' });
        return;
      }
      if (!heatToken) {
        sendJson(res, 503, { error: 'heat_write_disabled', reason: 'ORG_HEAT_TOKEN unset' });
        return;
      }
      try {
        const upstream = await fetch(`${heatUrl.replace(/\/$/, '')}/organizer`, {
          method: 'POST',
          headers: { 'content-type': 'application/json', authorization: `Bearer ${heatToken}` },
          body: JSON.stringify({ zone_id: zoneId, level: body.level, updated_at: now() }),
          signal: AbortSignal.timeout(1500),
        });
        if (!upstream.ok) {
          sendJson(res, 502, { error: 'heat_write_failed', status: upstream.status });
          return;
        }
      } catch (err) {
        sendJson(res, 504, { error: 'heat_write_timeout', reason: String(err?.message || err) });
        return;
      }
      // The override must be visible on the very next desk read, so drop the proxied snapshot.
      heat.invalidate?.();
      run(db, 'INSERT INTO audit (ts, actor, action, target) VALUES (?, ?, ?, ?)', now(), auth.username, 'heat_override', String(zoneId));
      sendJson(res, 200, { zone_id: zoneId, level: body.level, forwarded: true, updated_at: now() });
      return;
    }

    if (method === 'GET' && url.pathname === '/org/v1/heat') {
      const auth = authOrg(req);
      if (!auth.ok) {
        sendJson(res, auth.reason === 'rate_limited' ? 429 : 401, { error: auth.reason });
        return;
      }
      const result = await heat.get({ nowMs: now() * 1000 });
      if (!result.ok) {
        // Two different findings, two different words. The shipped org stack has NO heat service
        // behind ORG_HEAT_URL (deploy/org does not set HEAT_GRID=1 — deploying heat is the lead's
        // call), and calling that "heatmap_unavailable" made the desk read as broken. `heat_not_deployed`
        // is a state an operator can accept; `heatmap_unavailable` stays for a configured uplink that
        // is deployed but did not answer. Neither one ever invents a level.
        const notDeployed = result.kind === 'not_deployed';
        sendJson(res, 503, {
          error: notDeployed ? 'heat_not_deployed' : 'heatmap_unavailable',
          deployed: notDeployed ? false : null,
          reason: result.error,
          base_url: heatUrl,
          detail: notDeployed
            ? 'No heat service answered at base_url: heat is not part of this deployment. The desk shows '
              + 'no levels rather than estimates; levels appear only once an operator deploys heat.'
            : 'The heat uplink is configured but did not answer; the desk shows no levels rather than estimates.',
        });
        return;
      }
      const upstream = result.body;
      // zones[] comes from the frame's own levels (never from a second source), so the desk and the
      // phones cannot disagree about a level.
      let levels = null;
      let upstreamVerified = false;
      let decodedReason = null;
      try {
        const decoded = decodeHeatmapFrame(upstream.frame_hex, orgKeys);
        if (decoded.ok) {
          upstreamVerified = true;
          levels = decoded.frame.levels;
        } else {
          decodedReason = decoded.reason;
        }
      } catch (err) {
        decodedReason = String(err?.message || err);
      }
      if (!upstreamVerified) {
        // The uplink may sign with a key this deployment does not carry. The levels are still the
        // authority for the map, so re-sign exactly those levels with the organizer key: every frame
        // the desk or a phone receives verifies against org_keys.json.
        const parsed = parseHeatmapLevels(upstream.frame_hex);
        if (parsed.ok) levels = parsed.levels;
      }
      let frameHex = upstream.frame_hex;
      let resigned = false;
      let snapshotAt = upstream.snapshot_at ?? null;
      let ttlSec = upstream.ttl_sec ?? HEAT_CONSTANTS.ttlSec;
      if (Array.isArray(levels) && !upstreamVerified) {
        try {
          frameHex = Buffer.from(buildHeatmapFrame({
            keyId: signingKeyId,
            privateKey: orgSigningKey.privateKey,
            publicKey: orgPublicKey,
            msgId: crypto.randomBytes(8),
            snapshotAt: now(),
            ttlSec: HEAT_CONSTANTS.ttlSec,
            levels,
          })).toString('hex');
          resigned = true;
          snapshotAt = now();
          ttlSec = HEAT_CONSTANTS.ttlSec;
        } catch {
          frameHex = upstream.frame_hex;
        }
      }
      const zoneLevels = Array.isArray(levels)
        ? levels.map((level, zoneId) => ({ zone_id: zoneId, level: level === null ? 'unknown' : level }))
        : [];
      sendJson(res, 200, {
        ...upstream,
        frame_hex: frameHex,
        snapshot_at: snapshotAt,
        ttl_sec: ttlSec,
        zones: zoneLevels,
        upstream_frame_verified: upstreamVerified,
        upstream_decode_error: decodedReason,
        resigned,
        cached: result.cached,
        stale_reason: result.stale_reason ?? null,
      });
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
      // spec v1.3 §5.0: when a `ts` is present it is validated BEFORE the signature — a client whose
      // preimage is wrong must read `ts_out_of_range` ("your preimage is wrong"), not `bad_signature`.
      const hasTs = body?.ts !== undefined && body?.ts !== null;
      if (hasTs && !Number.isInteger(body.ts)) {
        sendJson(res, 400, { error: 'ts_out_of_range' });
        return;
      }
      if (hasTs && Math.abs(body.ts - now()) > ORG_CONSTANTS.enrollSkewSec) {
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
      const sigBytes = Buffer.from(body.sig, 'hex');
      let verified = false;
      try {
        const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
        const candidates = hasTs
          // RULED form first (56 B), then the contract form (55 B) so a client that sends an
          // informational `ts` next to a 55-byte preimage is not locked out mid-rollout.
          ? [enrollTimedSignedBytes(body.ts, pk), enrollContractSignedBytes(pk)]
          : [enrollContractSignedBytes(pk)];
        for (const preimage of candidates) {
          if (crypto.verify(null, preimage, key, sigBytes)) {
            verified = true;
            break;
          }
        }
      } catch {
        verified = false;
      }
      if (!verified) {
        sendJson(res, 401, { error: 'bad_signature' });
        return;
      }
      // Idempotent per install key: re-enrolling is harmless and answers the same body.
      run(db, `INSERT INTO devices (install_pk, pubkey_hex, created_at, last_seen) VALUES (?, ?, ?, ?)
               ON CONFLICT(install_pk) DO UPDATE SET last_seen = excluded.last_seen`,
        pk, pk, now(), now());
      // [RULED, §3 rule 3] the bearer IS the install pubkey hex: no opaque secret is minted and
      // nothing expires, so a phone never persists a server-issued credential that can silently 401
      // mid-event. The 201 is the frozen answer {enrolled, install_pubkey} plus:
      //   device_token  the same pubkey under the historical key name (an older reader still works);
      //   token_kind    says out loud which kind of bearer this is.
      // There is deliberately NO `token` key: a `token` in the 201 means "the server minted a
      // credential", which the platform rehearsal (SEED-2) and the frozen §5.0 answer both read as
      // the opaque-token defect this ruling removed. The bearer is the pubkey either way.
      sendJson(res, 201, {
        enrolled: true,
        install_pubkey: pk,
        device_token: pk,
        token_kind: 'install_pubkey',
      });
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
      // ONE decoder for the whole project: core/reports decodeFrame (LOW-6 §4, SPEC §7.1), and its
      // own reason strings go out verbatim (§4, ruling D3) — see sendFrameRejection().
      const decoded = decodeReportFrame(body.frame, orgKeys);
      if (!decoded.ok) {
        sendFrameRejection(res, decoded.reason);
        return;
      }
      const frame = decoded.frame;
      const timeError = frameTimeError(frame, now());
      if (timeError) {
        // Not a decoder verdict: the frame is well formed but outside the LOW-6 §6.1 time window.
        sendJson(res, 400, { error: timeError });
        return;
      }
      if (frame.kind === 'resolve') {
        // Only the organizer key may resolve; a phone can never resolve over HTTP.
        sendJson(res, 403, { error: 'resolve_not_allowed' });
        return;
      }
      // Identity isolation (msg 1d93e33b): a REPORT/VOTE is self-signed by the install key that
      // originated it, so the bearer must BE that key. A relay re-posting a frame it carried is the
      // one exception §5.1 allows ("devices post frames they received over BLE"): the poster's own
      // src_id must appear in the frame's hop trace. Visibility stays shared — frames[] is the
      // convergence feed — isolation is on identity, never on what a device may read.
      const installSrcId = Buffer.from(srcIdFor(Buffer.from(auth.installPk, 'hex'))).toString('hex');
      if (frame.srcId !== installSrcId) {
        const relays = frameHopTrace(body.frame);
        if (!relays.includes(installSrcId)) {
          sendJson(res, 403, {
            error: 'frame_not_owned',
            reason: 'src_id_mismatch',
            msg_id: frame.msgId,
          });
          return;
        }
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
        // LOW-6 §4.2 first vote wins: a later, even contrary, vote from the same device is accepted
        // over HTTP but never re-counted and never flips the tally.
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
      // frames[] = the exact REPORT frames of the reports above PLUS the signed RESOLVE frame of
      // every resolved report, so a phone can close a report it can no longer see as active.
      const reportFrames = rows.filter((row) => row.frame_hex).map((row) => row.frame_hex);
      const resolveFrames = all(
        db,
        'SELECT id, resolution_frame FROM reports WHERE resolved_at IS NOT NULL AND resolution_frame IS NOT NULL ORDER BY resolved_at DESC LIMIT 50',
      ).map((r) => r.resolution_frame).filter(Boolean);
      sendJson(res, 200, { server_time: at, reports, frames: [...reportFrames, ...resolveFrames] });
      return;
    }

    if (method === 'GET' && url.pathname === '/device/v1/announcements') {
      const auth = authDevice(req);
      if (!auth.ok) { sendJson(res, 401, { error: auth.reason }); return; }
      const sinceRaw = url.searchParams.get('since');
      const since = sinceRaw === null ? 0 : Number(sinceRaw);
      if (!Number.isFinite(since) || since < 0) {
        sendJson(res, 400, { error: 'invalid_since' });
        return;
      }
      // Audience zone scoping: a device may name the zone it is standing in (zone / zone_id /
      // zones=a,b). Broadcast announcements (zone_ids: []) reach everyone; a zone-scoped one only
      // reaches a reader inside that zone. The frame stays a BCAST either way.
      const zoneParam = url.searchParams.get('zone') ?? url.searchParams.get('zone_id') ?? url.searchParams.get('zones');
      let zoneFilter = null;
      if (zoneParam !== null) {
        const wanted = String(zoneParam).split(',').map((v) => Number(v.trim()));
        if (wanted.length === 0 || wanted.some((v) => !Number.isInteger(v) || v < 0)) {
          sendJson(res, 400, { error: 'invalid_zone' });
          return;
        }
        zoneFilter = new Set(wanted);
      }
      const allRows = all(db, 'SELECT * FROM announcements WHERE created_at >= ? ORDER BY created_at DESC LIMIT 20', since);
      const rows = zoneFilter === null ? allRows : allRows.filter((r) => {
        const aud = safeJson(r.audience);
        const zonesOf = Array.isArray(aud?.zone_ids) ? aud.zone_ids.map(Number) : [];
        return zonesOf.length === 0 || zonesOf.some((z) => zoneFilter.has(z));
      });
      // spec v2 §5.3: `server_time` is pinned so a phone's `?since` cursor is the SERVER's clock and
      // never its own — a handset with a wrong clock must not skip (or replay) announcements.
      sendJson(res, 200, {
        server_time: now(),
        announcements: rows.map((r) => ({
          id: r.id,
          msg_id: r.id,
          kind: r.kind,
          key_id: signingKeyId,
          created_at: r.created_at,
          ttl_sec: Math.max(0, (r.expires_ts ?? r.created_at) - r.created_at),
          expires_ts: r.expires_ts,
          ...announcementView(r),
          priority: r.priority,
          audience: safeJson(r.audience) ?? { kind: 'all', zone_ids: [] },
          frame_hex: r.frame_hex,
          signed_frame_b64: Buffer.from(r.frame_hex, 'hex').toString('base64'),
        })),
      });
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
    if (/^\/org\/v1\/reports\/[0-9a-f]{16}\/resolve$/.test(url.pathname)) {
      sendJson(res, 405, { error: 'method_not_allowed' }, { allow: 'POST, OPTIONS' });
      return;
    }
    if (/^\/org\/v1\/heat\/\d{1,3}$/.test(url.pathname)) {
      sendJson(res, 405, { error: 'method_not_allowed' }, { allow: 'POST, OPTIONS' });
      return;
    }
    if (/^\/org\/v1\/pois\/[A-Za-z0-9._:-]{1,64}$/.test(url.pathname)) {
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
          // [ANNOUNCE-COMPOSE-EXPIRY] DELETE was missing, so a desk served from another origin (the
          // documented `?api=` dev/staging mode) could not sign out at all: the browser refused the
          // preflight and the desk still printed "The session token was revoked on the server" while
          // the token stayed valid for its full 12 h. The frozen list has DELETE /org/v1/session (§6 #1).
          'access-control-allow-methods': 'GET,POST,PATCH,DELETE,OPTIONS',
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
    /** ORG-KEYS: the public key ring as served (validated records, `key_id` ascending). */
    orgKeyRing,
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

/**
 * CLI detection [D6]: compare REAL paths. A deployed unit runs `/opt/linkup-org/current/server/org/
 * server.mjs`, where `current` is a symlink — `path.resolve` keeps the symlink and the comparison
 * fails, so the process started, logged nothing and exited 0 while systemd reported it healthy. Node
 * only adds the realpath to `process.argv[1]` with `--preserve-symlinks-main`; the service must not
 * depend on a flag for its very first line of behaviour.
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
