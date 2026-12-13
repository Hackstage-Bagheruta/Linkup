#!/usr/bin/env node
/**
 * ORG-E2E-DEVICE (task 3b35e633): prove the two halves of the org stack talk to each other.
 *
 * The gap this closes is not "is the backend deployed" and not "does the desk render a mock". It is
 * that nobody has ever driven a DEVICE-ORIGINATED LOW-6 report through the real /device/v1 routes
 * and then read it back from the real desk surface with a real desk session. Each half has tests
 * against its own stub; this script is the missing seam.
 *
 * What it does, once per run, over plain HTTP against one origin:
 *
 *   1. GET  /org/v1/health                       the stack is the real one (service, db, 10 categories)
 *   2. POST /device/v1/enroll                    a synthetic Ed25519 install, RULED 56-byte preimage
 *                                                ('linkup-org-enroll-v1' || ts(u32 BE) || pubkey(32))
 *                                                -> 201 {enrolled, install_pubkey, token_kind:'install_pubkey'}
 *   3. POST /device/v1/enroll (again)            idempotent per install key, same 201
 *   4. POST /device/v1/enroll (bad signature)    -> 401 bad_signature   (negative control)
 *   5. POST /device/v1/enroll (stale ts)         -> 400 ts_out_of_range  (negative control)
 *   6. POST /device/v1/frames                    the LOW-6 REPORT frame signed by that same install key,
 *                                                category inside 0..9, GPS at 1e-6 inside the venue bbox,
 *                                                ttl = the category's own TTL -> 200 {accepted, msg_id}
 *   7. POST /device/v1/frames (same frame)       -> 200 {duplicate:true}, never a 409 (LOW-6 §4.2)
 *   8. POST /device/v1/frames (foreign bearer)   -> 403 frame_not_owned (identity isolation)
 *   9. POST /device/v1/frames (second device)    a VOTE yes on that report, so the desk counts have
 *                                                something to disagree with if the two halves drift
 *  10. GET  /device/v1/reports/active            the originating device reads its OWN report back:
 *                                                exact yes/no, integer category, and frames[] carries
 *                                                the very frame it sent, byte for byte
 *  11. POST /org/v1/session                      a desk session (or a supplied bearer token)
 *  12. GET  /org/v1/reports                      the desk list shows the device's report: category,
 *                                                lifecycle state, workflow status, counts, threshold
 *  13. PATCH /org/v1/reports/{id} {status:resolved}
 *                                                the desk closes it -> the signed RESOLVE frame
 *  14. GET  /device/v1/reports/active            the DEVICE observes the change: status resolved and
 *                                                the RESOLVE frame in frames[] (decoded, and verified
 *                                                against the organizer key when it is known)
 *  15. GET  /org/v1/reports?state=resolved       the desk agrees, and a second PATCH emits no second
 *                                                frame (idempotent by report_id)
 *  16. GET  /device/v1/announcements             the fourth device route answers for the same bearer
 *
 * Nothing is mocked in either half and nothing is faked: the script signs real Ed25519 frames, and
 * every number it asserts on is a number the server computed. The one thing it cannot invent is the
 * desk credential, which lives on the origin (scrypt hash in org_users / the ORG_DESK_TOKEN bearer):
 * pass it in the environment, or run --local, which boots server/org here and provisions its own.
 *
 * It has NO default target: it writes a real report wherever it points, so the origin is named
 * (`--base=` / `$ORG_E2E_BASE`) or booted (`--local`), never guessed.
 *
 * ZERO dependencies (node:crypto, fetch). Node >= 22.
 *
 * Usage
 *   node tools/e2e/org_device_roundtrip.mjs --local                  # self-contained: boots server/org here
 *   node tools/e2e/org_device_roundtrip.mjs --base=<url> --device-only   # only the device half (no credential needed)
 *   node tools/e2e/org_device_roundtrip.mjs --base=<url> --desk-secret=<password>
 *   node tools/e2e/org_device_roundtrip.mjs --base=<url> --desk-token=<lead bearer>
 *
 * Options
 *   --base=<url>          origin to test (REQUIRED for a live run; $ORG_E2E_BASE also works)
 *   --desk-secret=<s>     desk password for POST /org/v1/session (default $ORG_E2E_DESK_SECRET)
 *   --desk-token=<t>      an existing org/v1 bearer, e.g. the bootstrap lead token ($ORG_E2E_DESK_TOKEN)
 *   --org-pubkey=<hex>    the organizer signing public key, so the RESOLVE frame is verified, not just
 *                         parsed ($ORG_E2E_ORG_PUBKEY; --local knows it)
 *   --local               boot server/org from this worktree on a random port with a temp SQLite db
 *   --device-only         skip the desk leg (steps 11-13, 15, 17)
 *   --category=<0..9>     LOW-6 category to report (default 4, fire_smoke: 3 confirmations, 1800 s)
 *   --timeout-ms=<n>      per-request timeout (default 15000)
 *   --json[=<file>]       also write the full run (exchanges + checks) as JSON
 *   --resolve=<report_id> close a report a previous (credential-less) run left active; repeatable.
 *                         Needs the desk leg: this is the desk move, not a device one.
 *   --verbose             print every request/response body
 *
 * Exit codes: 0 every assertion passed; 1 an assertion failed; 2 the run could not complete (no desk
 * credential for the desk leg, origin unreachable, server refused to boot).
 *
 * The report it creates is real data on the target: it is left RESOLVED by the end of a green run
 * (that is step 13), and its id is printed so an operator can find it. Nothing is deleted: the
 * frozen route list has no delete, and inventing one to tidy up a test would be a worse defect.
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  CATEGORIES,
  REPORT_CONSTANTS,
  buildReportFrame,
  buildVoteFrame,
  decodeFrame,
  keyFromSeed,
  srcIdFor,
  toMicro,
} from '../../core/reports/report.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');

// ---------------------------------------------------------------------------------------------
// The frozen contract, restated here on purpose: a runner that imports its expectations from the
// module under test can only prove the module agrees with itself.

/** SPEC §5.0 [RULED]: 20-byte ASCII domain, preimage domain || ts(u32 BE) || pubkey(32) = 56 bytes. */
const ENROLL_DOMAIN = 'linkup-org-enroll-v1';
const ENROLL_PREIMAGE_BYTES = 56;
/** LOW-6 §3: exactly ten integer categories 0..9, no severity, no free text, no photo. */
const LOW6_CODES = Object.freeze([0, 1, 2, 3, 4, 5, 6, 7, 8, 9]);
/** LOW-6 §6.1: a frame more than this far in the future is refused. */
const MAX_FUTURE_SKEW_SEC = 120;
/** Nibiru's selection_bbox (fixtures/map/venues.json) — the festival the deployment serves. */
const VENUE = Object.freeze({ lat: 43.964269, lon: 28.642998, minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665 });
/** A field the frozen LOW-6 wire does not carry: seeing one would mean the halves invented a shape. */
const FORBIDDEN_REPORT_FIELDS = Object.freeze(['severity', 'note', 'photo', 'description']);
/**
 * There is NO default target, on purpose.
 *
 * This script WRITES a real LOW-6 report (default `--category=4`, fire_smoke: 3 confirmations,
 * 1800 s) into whatever it targets, and a report it could not close is left ACTIVE on that origin's
 * desk (see the `--resolve` note). A default target therefore means one careless run puts a
 * fabricated fire on the desk it happens to point at. The default used to be the production origin,
 * and loopback would be no safer: 127.0.0.1:8788 IS that same service inside its own container. So
 * the origin has to be named — `--base=<url>` (or `$ORG_E2E_BASE`) for a live run, `--local` to boot
 * one here.
 */
const ORIGIN_REQUIRED =
  'no origin to test: pass --base=<url> (or set $ORG_E2E_BASE) for a live run, or --local to boot '
  + 'server/org in this worktree. This script writes a real report to whatever it targets, so it has '
  + 'no default origin.';

const hex = (buf) => Buffer.from(buf).toString('hex');
const nowSec = () => Math.floor(Date.now() / 1000);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

// ---------------------------------------------------------------------------------------------
// CLI

function parseArgs(argv) {
  const opts = {
    base: process.env.ORG_E2E_BASE || null,
    deskSecret: process.env.ORG_E2E_DESK_SECRET || null,
    deskToken: process.env.ORG_E2E_DESK_TOKEN || null,
    orgPubkey: process.env.ORG_E2E_ORG_PUBKEY || null,
    local: false,
    deviceOnly: false,
    category: 4,
    timeoutMs: 15000,
    json: null,
    verbose: false,
    keep: false,
    resolve: [],
  };
  for (const arg of argv) {
    if (arg === '--help' || arg === '-h') {
      opts.help = true;
    } else if (arg === '--local') opts.local = true;
    else if (arg === '--device-only') opts.deviceOnly = true;
    else if (arg === '--verbose') opts.verbose = true;
    else if (arg === '--keep') opts.keep = true;
    else if (arg.startsWith('--resolve=')) opts.resolve.push(arg.slice('--resolve='.length));
    else if (arg === '--json') opts.json = '-';
    else if (arg.startsWith('--json=')) opts.json = arg.slice('--json='.length);
    else if (arg.startsWith('--base=')) opts.base = arg.slice('--base='.length);
    else if (arg.startsWith('--desk-secret=')) opts.deskSecret = arg.slice('--desk-secret='.length);
    else if (arg.startsWith('--desk-token=')) opts.deskToken = arg.slice('--desk-token='.length);
    else if (arg.startsWith('--org-pubkey=')) opts.orgPubkey = arg.slice('--org-pubkey='.length);
    else if (arg.startsWith('--category=')) opts.category = Number(arg.slice('--category='.length));
    else if (arg.startsWith('--timeout-ms=')) opts.timeoutMs = Number(arg.slice('--timeout-ms='.length));
    else throw new Error(`unknown option: ${arg} (try --help)`);
  }
  if (!LOW6_CODES.includes(opts.category)) throw new Error(`--category must be an integer 0..9, got ${opts.category}`);
  // A run either names its origin or boots one; it never picks one for itself. --help is exempt so
  // that the usage text stays reachable without a target.
  if (!opts.help && !opts.local && !opts.base) throw new Error(ORIGIN_REQUIRED);
  return opts;
}

// ---------------------------------------------------------------------------------------------
// A very small runner: assertions, HTTP exchanges, and an exit code that means something.

const run = {
  startedAt: new Date().toISOString(),
  target: null,
  mode: null,
  checks: [],
  exchanges: [],
  notes: [],
  reportId: null,
  device: null,
};

function check(ok, name, detail = '') {
  run.checks.push({ ok: Boolean(ok), name, detail });
  return Boolean(ok);
}

function note(text) {
  run.notes.push(text);
}

/** A hard stop: the run cannot continue (no origin, no credential, no server). Exit code 2. */
class CannotRun extends Error {}

function redactBody(body) {
  if (!body || typeof body !== 'object') return body;
  if (Object.prototype.hasOwnProperty.call(body, 'secret')) return { ...body, secret: '<redacted>' };
  return body;
}

/**
 * The other half of the same rule: a RESPONSE can carry a secret too. `POST /org/v1/session` answers
 * with the desk bearer, and that answer is kept in run.exchanges, printed by --verbose and written to
 * disk by --json, so a report attached to a task would ship a live desk token. Redact it on the way in.
 */
function redactResponse(json) {
  if (!json || typeof json !== 'object') return json;
  if (Object.prototype.hasOwnProperty.call(json, 'token')) return { ...json, token: '<redacted>' };
  return json;
}

function makeClient({ base, timeoutMs, verbose }) {
  return async function call(method, pathname, { body, bearer, raw } = {}) {
    const url = base + pathname;
    const started = performance.now();
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    let response;
    try {
      response = await fetch(url, {
        method,
        signal: controller.signal,
        headers: {
          accept: 'application/json',
          ...(body === undefined ? {} : { 'content-type': 'application/json' }),
          ...(bearer ? { authorization: `Bearer ${bearer}` } : {}),
        },
        ...(body === undefined ? {} : { body: JSON.stringify(body) }),
      });
    } finally {
      clearTimeout(timer);
    }
    const text = await response.text();
    let json = null;
    try {
      json = text ? JSON.parse(text) : null;
    } catch {
      json = null;
    }
    const ms = Math.round(performance.now() - started);
    const exchange = {
      method,
      path: pathname,
      status: response.status,
      ms,
      request: raw ?? { body: redactBody(body), bearer: bearer ? `<${bearer.length} chars>` : null },
      response: redactResponse(json) ?? (text ? text.slice(0, 200) : null),
    };
    run.exchanges.push(exchange);
    if (verbose) {
      console.log(`  -> ${method} ${url}`);
      console.log(`     ${JSON.stringify(redactBody(body))}`);
      console.log(`  <- ${response.status} (${ms} ms) ${JSON.stringify(redactResponse(json) ?? text.slice(0, 200))}`);
    }
    return { status: response.status, json, text, headers: response.headers, ms };
  };
}

/** One line per exchange, in the order the run made them. */
function printExchanges() {
  console.log('\nHTTP exchanges');
  const width = Math.max(...run.exchanges.map((e) => `${e.method} ${e.path.replace(/\?.*/, '')}`.length), 10);
  for (const e of run.exchanges) {
    const label = `${e.method} ${e.path.replace(/\?.*/, '')}`;
    const extra = e.response && typeof e.response === 'object' && e.response.error ? `  ${JSON.stringify(e.response.error)}` : '';
    console.log(`  ${label.padEnd(width)}  ${String(e.status).padEnd(4)}${String(e.ms).padStart(5)} ms${extra}`);
  }
}

function printChecks() {
  console.log('\nAssertions');
  for (const c of run.checks) {
    console.log(`  ${c.ok ? 'PASS' : 'FAIL'}  ${c.name}${c.detail ? `  — ${c.detail}` : ''}`);
  }
  const failed = run.checks.filter((c) => !c.ok);
  console.log(`\n  ${run.checks.length - failed.length} passed, ${failed.length} failed`);
  return failed;
}

// ---------------------------------------------------------------------------------------------
// Devices

/** An install key: the SAME key enrolls and originates LOW-6 frames (the bearer IS this pubkey). */
function makeDevice(label) {
  const seedHex = crypto.randomBytes(32).toString('hex');
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const pk = Buffer.from(publicKey).toString('hex');
  return {
    label,
    seedHex,
    pk,
    srcId: hex(srcIdFor(Buffer.from(publicKey))),
    signEnroll(ts) {
      const preimage = enrollPreimage(ts, pk);
      return { preimage, sig: hex(crypto.sign(null, preimage, privateKey)) };
    },
  };
}

/** The RULED 56-byte preimage, built here rather than imported, so the bytes are pinned by this file. */
function enrollPreimage(ts, pubkeyHex) {
  const head = Buffer.from(ENROLL_DOMAIN, 'ascii');
  const buf = Buffer.alloc(head.length + 4 + 32);
  if (buf.length !== ENROLL_PREIMAGE_BYTES) throw new Error(`enroll preimage is ${buf.length} B, contract says 56`);
  head.copy(buf, 0);
  buf.writeUInt32BE(ts >>> 0, head.length);
  Buffer.from(pubkeyHex, 'hex').copy(buf, head.length + 4);
  return buf;
}

/** Report id / msg id: 8 random bytes, the shape the routes match on ([0-9a-f]{16}). */
const newMsgId = () => hex(crypto.randomBytes(8));

// ---------------------------------------------------------------------------------------------
// Local mode: the same script against a server booted out of THIS worktree.

async function bootLocal({ opts }) {
  const { createOrgServer } = await import(new URL('../../server/org/server.mjs', import.meta.url));
  const seedHex = crypto.randomBytes(32).toString('hex');
  const deskToken = crypto.randomBytes(32).toString('base64url');
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'org-e2e-'));
  const dbPath = path.join(dir, 'org.db');
  const app = createOrgServer({
    port: 0,
    host: '127.0.0.1',
    dbPath,
    signingSeedHex: seedHex,
    deskToken,
    heatZonesPath: path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'),
    log: () => {},
  });
  const { port } = await app.start();
  const base = `http://127.0.0.1:${port}`;
  const pk = hex(keyFromSeed(seedHex).publicKey);
  note(`local server booted from this worktree: ${base} (db=${dbPath}, org key_id 1 = ${pk})`);

  // Provision a throwaway ORGANIZER through the bootstrap lead bearer, exactly as deploy/org/install.sh
  // does, so the walk exercises the RULED desk door (POST /org/v1/session {secret:"<password>"}, scrypt)
  // rather than a pre-made token. On the live origin that credential exists only on the host.
  const deskPassword = crypto.randomBytes(24).toString('hex');
  const provisioned = await fetch(`${base}/org/v1/users`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', authorization: `Bearer ${deskToken}` },
    body: JSON.stringify({ username: 'org-e2e', password: deskPassword, role: 'organizer' }),
  });
  const provisionText = await provisioned.text();
  if (provisioned.status !== 204) {
    throw new CannotRun(`could not provision the local desk user: ${provisioned.status} ${provisionText.slice(0, 200)}`);
  }
  note('local desk user provisioned: org-e2e (role organizer) via POST /org/v1/users + the bootstrap lead bearer');

  return {
    base,
    deskSecret: deskPassword,
    orgPubkey: pk,
    async teardown() {
      await new Promise((resolve) => app.server.close(resolve));
      app.close();
      if (!opts.keep) fs.rmSync(dir, { recursive: true, force: true });
    },
  };
}

// ---------------------------------------------------------------------------------------------
// The walk itself

async function walk(opts, call, desks) {
  console.log(`\n== ORG-E2E-DEVICE roundtrip == target ${opts.base} (${opts.local ? 'local worktree' : 'live'})\n`);
  let serverTime = null;

  // --- 1. the stack is the real one ---------------------------------------------------------
  const health = await call('GET', '/org/v1/health');
  check(health.status === 200, 'GET /org/v1/health answers 200', `got ${health.status}`);
  check(health.json?.ok === true, 'health.ok is true');
  check(health.json?.service === 'linkup-org', 'health.service is linkup-org', String(health.json?.service));
  check(health.json?.categories === 10, 'health reports the ten LOW-6 categories', `categories=${health.json?.categories}`);
  const heatState = health.json?.heat ?? null;
  if (heatState) {
    const deployed = heatState.deployed;
    note(
      `heat on this origin: ${deployed === false ? 'NOT DEPLOYED' : deployed === true ? 'deployed' : 'unknown'}`
      + ` (upstream ${heatState.base_url ?? heatState.baseUrl ?? 'n/a'}${heatState.last_error || heatState.lastError ? `, last error ${heatState.last_error ?? heatState.lastError}` : ''})`,
    );
  }

  // --- 2. enroll a synthetic device ---------------------------------------------------------
  const deviceA = makeDevice('device A (reporter)');
  const enrollTs = serverTime ?? nowSec();
  const enrollA = deviceA.signEnroll(enrollTs);
  check(enrollA.preimage.length === ENROLL_PREIMAGE_BYTES, 'enroll preimage is the RULED 56 bytes', `${enrollA.preimage.length} B`);
  const enrollRes = await call('POST', '/device/v1/enroll', { body: { install_pubkey: deviceA.pk, ts: enrollTs, sig: enrollA.sig } });
  check(enrollRes.status === 201, 'POST /device/v1/enroll answers 201', `got ${enrollRes.status}`);
  check(enrollRes.json?.enrolled === true, 'enroll body says enrolled');
  check(enrollRes.json?.install_pubkey === deviceA.pk, 'the install pubkey comes back verbatim');
  check(enrollRes.json?.token_kind === 'install_pubkey', 'the bearer is the install pubkey (token_kind)');
  check(enrollRes.json?.device_token === deviceA.pk, 'device_token is the same pubkey (historical key name)');
  check(enrollRes.json ? !Object.prototype.hasOwnProperty.call(enrollRes.json, 'token') : false,
    'enroll mints NO opaque token (spec §5.0: nothing can silently expire)');
  const bearerA = enrollRes.json?.device_token ?? deviceA.pk;
  run.device = { install_pubkey: deviceA.pk, src_id: deviceA.srcId };

  // --- 3. enroll is idempotent per install key ----------------------------------------------
  const enrollAgain = await call('POST', '/device/v1/enroll', { body: { install_pubkey: deviceA.pk, ts: enrollTs, sig: enrollA.sig } });
  check(enrollAgain.status === 201 && enrollAgain.json?.enrolled === true, 're-enrolling the same key is idempotent 201', `got ${enrollAgain.status}`);

  // --- 4/5. negative controls on the enroll door --------------------------------------------
  const stranger = makeDevice('stranger');
  const badSig = await call('POST', '/device/v1/enroll', { body: { install_pubkey: stranger.pk, ts: nowSec(), sig: 'ab'.repeat(64) } });
  check(badSig.status === 401 && badSig.json?.error === 'bad_signature', 'a forged enroll signature is 401 bad_signature',
    `got ${badSig.status} ${JSON.stringify(badSig.json?.error)}`);
  const staleTs = nowSec() - 3600;
  const staleEnroll = stranger.signEnroll(staleTs);
  const stale = await call('POST', '/device/v1/enroll', { body: { install_pubkey: stranger.pk, ts: staleTs, sig: staleEnroll.sig } });
  check(stale.status === 400 && stale.json?.error === 'ts_out_of_range', 'a stale enroll ts is 400 ts_out_of_range before the signature is read',
    `got ${stale.status} ${JSON.stringify(stale.json?.error)}`);

  // --- 6. the device learns the SERVER clock, then posts a LOW-6 REPORT frame ---------------
  const clock = await call('GET', '/device/v1/reports/active?since=0', { bearer: bearerA });
  check(clock.status === 200, 'GET /device/v1/reports/active answers for an enrolled device', `got ${clock.status}`);
  check(Number.isInteger(clock.json?.server_time), 'the feed carries server_time (the cursor is the server clock)');
  serverTime = clock.json?.server_time ?? nowSec();
  const skew = Math.abs(nowSec() - serverTime);
  note(`server clock vs workstation clock: ${serverTime - nowSec()} s (the frame is stamped with the server's, not ours)`);

  const msgId = newMsgId();
  const frame = buildReportFrame({
    seedHex: deviceA.seedHex,
    msgIdHex: msgId,
    createdAt: serverTime,
    category: opts.category,
    lat: VENUE.lat,
    lon: VENUE.lon,
  });
  const frameHex = hex(frame);
  const decodedOwn = decodeFrame(frameHex, {});
  check(decodedOwn.ok && decodedOwn.kind === 'report', 'the frame we are about to post decodes as a REPORT');
  check(decodedOwn.ok && decodedOwn.srcId === deviceA.srcId, 'the frame src_id is SHA-256(install pubkey)[0..8]',
    `${decodedOwn.srcId} vs ${deviceA.srcId}`);

  const posted = await call('POST', '/device/v1/frames', { body: { frame: frameHex }, bearer: bearerA });
  check(posted.status === 200 && posted.json?.accepted === true, 'POST /device/v1/frames accepts the LOW-6 REPORT', `got ${posted.status} ${JSON.stringify(posted.json?.error ?? '')}`);
  check(posted.json?.msg_id === msgId, 'the server echoes the frame msg_id, so the device can dequeue it', `${posted.json?.msg_id}`);
  run.reportId = msgId;

  // --- 7. duplicate is an idempotent accept, never a 409 ------------------------------------
  const dup = await call('POST', '/device/v1/frames', { body: { frame: frameHex }, bearer: bearerA });
  check(dup.status === 200 && dup.json?.duplicate === true, 're-posting the same frame is 200 duplicate (phones retry offline)', `got ${dup.status} ${JSON.stringify(dup.json?.duplicate)}`);

  // --- 8. a frame is owned by the install that signed it ------------------------------------
  const deviceB = makeDevice('device B (voter)');
  const enrollB = deviceB.signEnroll(nowSec());
  const enrolledB = await call('POST', '/device/v1/enroll', { body: { install_pubkey: deviceB.pk, ts: nowSec(), sig: enrollB.sig } });
  check(enrolledB.status === 201, 'a second device enrolls too', `got ${enrolledB.status}`);
  const foreign = await call('POST', '/device/v1/frames', { body: { frame: frameHex }, bearer: deviceB.pk });
  check(foreign.status === 403 && foreign.json?.error === 'frame_not_owned', 'another install cannot re-post a frame it does not own (403 frame_not_owned)',
    `got ${foreign.status} ${JSON.stringify(foreign.json?.error)}`);

  // --- 9. a second device votes yes, so the desk has a real count to show -------------------
  const voteId = newMsgId();
  const reportTtl = CATEGORIES.find((c) => c.code === opts.category)?.ttlSec ?? 1800;
  const voteTtl = Math.max(1, Math.min(REPORT_CONSTANTS.maxVoteTtlSec, reportTtl));
  const voteFrame = buildVoteFrame({
    seedHex: deviceB.seedHex,
    msgIdHex: voteId,
    createdAt: serverTime,
    ttlSec: voteTtl,
    reportIdHex: msgId,
    yes: true,
  });
  const voted = await call('POST', '/device/v1/frames', { body: { frame: hex(voteFrame) }, bearer: deviceB.pk });
  check(voted.status === 200 && voted.json?.accepted === true, 'a VOTE yes from the second device is accepted', `got ${voted.status}`);
  check(voted.json?.yes === 1 && voted.json?.no === 0, 'the vote response carries the exact tally for that report',
    `yes=${voted.json?.yes} no=${voted.json?.no}`);

  // --- 10. the originating device reads its own report back --------------------------------
  const feed = await call('GET', `/device/v1/reports/active?since=${serverTime - 1}`, { bearer: bearerA });
  const mine = (feed.json?.reports ?? []).find((r) => r.report_id === msgId) ?? null;
  check(Boolean(mine), 'the device feed contains the report it just posted', mine ? `report_id ${mine.report_id}` : 'not found');
  if (mine) {
    check(mine.category === opts.category, 'the category crosses the wire as the integer 0..9', `category=${mine.category}`);
    check(mine.status === 'active', 'its LOW-6 lifecycle status is active', `status=${mine.status}`);
    check(mine.yes === 1 && mine.no === 0, 'the exact yes/no the server counted come back to the device', `yes=${mine.yes} no=${mine.no}`);
    check(Math.abs(Number(mine.lat) - VENUE.lat) < 1e-6 && Math.abs(Number(mine.lon) - VENUE.lon) < 1e-6,
      'the position survives the 1e-6 round trip', `${mine.lat},${mine.lon}`);
    for (const field of FORBIDDEN_REPORT_FIELDS) {
      check(!Object.prototype.hasOwnProperty.call(mine, field), `the device DTO carries no ${field} (LOW-6 has no such field)`);
    }
  }
  check(Array.isArray(feed.json?.frames) && feed.json.frames.includes(frameHex),
    'frames[] carries the very bytes the device sent (byte-for-byte, not a re-encode)');

  // --- device announcements (the fourth frozen device route) -------------------------------
  const announce = await call('GET', '/device/v1/announcements?since=0', { bearer: bearerA });
  check(announce.status === 200, 'GET /device/v1/announcements answers for the same bearer', `got ${announce.status}`);
  check(Array.isArray(announce.json?.announcements), 'the announcement feed is a list');

  if (!desks) return null;

  // --- 11. a desk session ------------------------------------------------------------------
  // Created HERE, not before the walk: a wrong desk password must cost the desk leg and nothing
  // else, never the device half that already ran above.
  if (!desks.token && desks.secret) {
    const session = await call('POST', '/org/v1/session', { body: { secret: desks.secret } });
    desks.sessionResponse = session;
    desks.token = session.json?.token ?? null;
  }
  if (!desks.token) {
    check(desks.sessionResponse?.status === 201, 'the desk credential produces a session',
      `got ${desks.sessionResponse?.status} ${JSON.stringify(desks.sessionResponse?.json?.error ?? '')}`);
    return null;
  }
  const deskBearer = desks.token;
  if (desks.sessionResponse) {
    const s = desks.sessionResponse;
    check(s.status === 201, 'POST /org/v1/session answers 201', `got ${s.status}`);
    check(typeof s.json?.token === 'string' && s.json.token.length >= 16, 'the session carries a bearer token');
    check(['organizer', 'lead'].includes(s.json?.role), 'the session names a desk role', String(s.json?.role));
    check(Number.isInteger(s.json?.expires_at), 'the session states when it expires');
  } else {
    note('desk leg authenticated with a supplied bearer token (no POST /org/v1/session: the token is already a session)');
  }

  // --- 11b. close anything a previous credential-less run left open ------------------------
  for (const leftover of opts.resolve) {
    const closed = await call('PATCH', `/org/v1/reports/${leftover}`, { body: { status: 'resolved' }, bearer: deskBearer });
    check(closed.status === 200 && closed.json?.status === 'resolved',
      `leftover report ${leftover} from an earlier run is closed`, `${closed.status} ${closed.json?.status ?? closed.json?.error ?? ''}`);
  }

  // --- 12. the desk list shows the device's report ----------------------------------------
  const deskList = await call('GET', '/org/v1/reports', { bearer: deskBearer });
  check(deskList.status === 200, 'GET /org/v1/reports answers for the desk', `got ${deskList.status}`);
  const rows = Array.isArray(deskList.json) ? deskList.json : deskList.json?.reports ?? [];
  const row = rows.find((r) => r.id === msgId) ?? null;
  check(Boolean(row), 'the desk list contains the device-originated report', row ? `id ${row.id}` : `not in ${rows.length} rows`);
  if (row) {
    check(row.category === opts.category, 'the desk row keeps the integer category', `category=${row.category}`);
    check(row.state === 'active', 'the desk state (LOW-6 lifecycle) is active', `state=${row.state}`);
    check(row.status === 'new', 'the desk status (workflow) is new — the two fields stay independent', `status=${row.status}`);
    check(row.yes === 1 && row.no === 0, 'the desk sees the exact counts the devices produced', `yes=${row.yes} no=${row.no}`);
    check(row.threshold === (CATEGORIES.find((c) => c.code === opts.category)?.threshold ?? null), 'the desk row carries the category threshold',
      `threshold=${row.threshold}`);
    check(row.resolution_frame_hex === null, 'an open report has no RESOLVE frame yet');
    for (const field of FORBIDDEN_REPORT_FIELDS) {
      check(!Object.prototype.hasOwnProperty.call(row, field), `the desk DTO carries no ${field} (nothing is invented desk-side)`);
    }
  }

  // --- 13. the desk closes it --------------------------------------------------------------
  const patched = await call('PATCH', `/org/v1/reports/${msgId}`, { body: { status: 'resolved' }, bearer: deskBearer });
  check(patched.status === 200, 'PATCH /org/v1/reports/{id} {status:"resolved"} answers 200', `got ${patched.status}`);
  check(patched.json?.status === 'resolved', 'the desk row is now resolved', String(patched.json?.status));
  check(patched.json?.resolution_kind === REPORT_CONSTANTS.kindResolve, 'the desk signed a RESOLVE frame (kind 0x05)', String(patched.json?.resolution_kind));
  const resolveHex = patched.json?.resolution_frame_hex ?? null;
  check(typeof resolveHex === 'string' && resolveHex.length > 0, 'the PATCH response hands back the signed RESOLVE frame');
  check(patched.json?.emitted === true, 'this PATCH emitted the frame (the first closure of an open report)');

  // --- 14. the device observes the change --------------------------------------------------
  const after = await call('GET', `/device/v1/reports/active?since=${serverTime - 1}`, { bearer: bearerA });
  const mineAfter = (after.json?.reports ?? []).find((r) => r.report_id === msgId) ?? null;
  check(Boolean(mineAfter), 'the device still sees the report after the desk closed it');
  check(mineAfter?.status === 'resolved', 'the device now reads status resolved (the change reached the phone)',
    `status=${mineAfter?.status}`);
  check(Array.isArray(after.json?.frames) && resolveHex !== null && after.json.frames.includes(resolveHex),
    'frames[] carries the desk RESOLVE frame, so a phone can close a report it can no longer see as active');

  if (resolveHex) {
    const orgKeys = opts.orgPubkey ? { [health.json?.org_key_id ?? 1]: opts.orgPubkey } : {};
    const decoded = decodeFrame(resolveHex, orgKeys);
    if (opts.orgPubkey) {
      check(decoded.ok === true, 'the RESOLVE frame verifies against the organizer key', decoded.ok ? `key_id ${decoded.keyId}` : String(decoded.reason));
      check(decoded.ok && decoded.reportId === msgId, 'the RESOLVE frame names this report', decoded.ok ? decoded.reportId : '');
    } else {
      // Structural check only: the organizer public key is not published by any frozen route, and
      // pretending to verify a signature without the key would be the dishonesty this script hunts.
      const buf = Buffer.from(resolveHex, 'hex');
      const hopCount = buf[3];
      const payload = buf.subarray(38 + 8 * hopCount, 38 + 8 * hopCount + buf.readUInt16BE(36));
      const structural = buf[0] === REPORT_CONSTANTS.frameVersion
        && payload[1] === REPORT_CONSTANTS.kindResolve
        && payload[2] === REPORT_CONSTANTS.payloadVersion
        && payload.length === REPORT_CONSTANTS.resolvePayloadLen
        && hex(payload.subarray(3, 11)) === msgId;
      check(structural, 'the RESOLVE frame is structurally a RESOLVE for this report');
      note('RESOLVE signature not verified: pass --org-pubkey=<hex> (the frozen route list does not publish the organizer public key)');
    }
  }

  // --- 15. the desk agrees, and a second PATCH emits nothing -------------------------------
  const resolvedList = await call('GET', '/org/v1/reports?state=resolved', { bearer: deskBearer });
  const resolvedRow = (Array.isArray(resolvedList.json) ? resolvedList.json : resolvedList.json?.reports ?? [])
    .find((r) => r.id === msgId) ?? null;
  check(Boolean(resolvedRow) && resolvedRow.state === 'resolved' && resolvedRow.status === 'resolved',
    'the desk lists it as resolved under ?state=resolved', resolvedRow ? `${resolvedRow.state}/${resolvedRow.status}` : 'not found');
  check(resolvedRow?.resolved_by !== null && resolvedRow?.resolved_by !== undefined, 'the desk row records who closed it', String(resolvedRow?.resolved_by));

  const patchedAgain = await call('PATCH', `/org/v1/reports/${msgId}`, { body: { status: 'resolved' }, bearer: deskBearer });
  check(patchedAgain.status === 200 && patchedAgain.json?.emitted === false, 'a second resolve emits no second frame (idempotent by report_id)',
    `emitted=${patchedAgain.json?.emitted}`);
  check(patchedAgain.json?.resolution_frame_hex === resolveHex, 'the RESOLVE frame is stable across replays');

  return { resolveHex };
}

// ---------------------------------------------------------------------------------------------
// main

async function main() {
  let opts;
  try {
    opts = parseArgs(process.argv.slice(2));
  } catch (err) {
    console.error(`org_device_roundtrip: ${err.message}`);
    process.exitCode = 2;
    return;
  }
  if (opts.help) {
    const header = fs.readFileSync(fileURLToPath(import.meta.url), 'utf8').split('*/')[0];
    console.log(header.replace(/^#!.*\n/, '').replace(/^\/\*\*?/, '').replace(/^ \* ?/gm, ''));
    return;
  }

  let local = null;
  let exitCode = 0;
  try {
    if (opts.local) {
      local = await bootLocal({ opts });
      opts.base = local.base;
      opts.deskSecret = local.deskSecret;
      opts.deskToken = null;
      opts.orgPubkey = local.orgPubkey;
    }
    run.target = opts.base;
    run.mode = opts.local ? 'local' : 'live';

    // A desk credential is required for the desk leg. A missing one is a clear exit 2; a WRONG one
    // costs the desk leg only (the session is created at step 11, after the device half has run).
    let desks = null;
    if (!opts.deviceOnly) {
      if (opts.deskToken) {
        desks = { token: opts.deskToken, secret: null, sessionResponse: null };
      } else if (opts.deskSecret) {
        desks = { token: null, secret: opts.deskSecret, sessionResponse: null };
      } else {
        note('desk leg skipped: no desk credential. Pass --desk-secret=<desk password>, --desk-token=<org/v1 bearer>, or run --local.');
        exitCode = 2;
      }
    } else {
      note('desk leg skipped: --device-only');
    }

    const call = makeClient({ base: opts.base, timeoutMs: opts.timeoutMs, verbose: opts.verbose });
    const result = await walk(opts, call, desks);

    printExchanges();
    const notesBlock = run.notes.length ? `\nNotes\n${run.notes.map((n) => `  - ${n}`).join('\n')}\n` : '';
    console.log(notesBlock);
    if (run.reportId) {
      const closed = run.checks.some((c) => c.ok && c.name.startsWith('the desk row is now resolved'));
      console.log(`  target report: ${run.reportId} ${closed
        ? '(left RESOLVED by this run; the frozen route list has no delete)'
        : '(still ACTIVE: the desk leg did not run, so nothing closed it — see --resolve=<id>)'}`);
    }
    const failed = printChecks();
    if (failed.length > 0 && exitCode === 0) exitCode = 1;
    if (result === null && desks === null && exitCode === 0) exitCode = 2;

    const summary = {
      task: 'ORG-E2E-DEVICE',
      started_at: run.startedAt,
      finished_at: new Date().toISOString(),
      target: run.target,
      mode: run.mode,
      device: run.device,
      report_id: run.reportId,
      checks_total: run.checks.length,
      checks_failed: run.checks.filter((c) => !c.ok).length,
      checks: run.checks,
      notes: run.notes,
      exchanges: run.exchanges,
      exit_code: exitCode,
    };
    if (opts.json) {
      const text = JSON.stringify(summary, null, 2);
      if (opts.json === '-') console.log(`\n${text}`);
      else {
        fs.writeFileSync(opts.json, `${text}\n`);
        console.log(`\n  JSON run report: ${opts.json}`);
      }
    }
    if (exitCode === 0) {
      console.log('\nOK: the device half and the desk half are talking.');
    } else if (exitCode === 1) {
      console.log('\nFAILED: at least one assertion above did not hold.');
    } else {
      console.log('\nINCOMPLETE: every assertion that ran held, but the walk did not finish (no desk credential for the desk leg, or the origin refused).');
    }
  } catch (err) {
    if (err instanceof CannotRun) {
      console.error(`org_device_roundtrip: ${err.message}`);
    } else {
      console.error(`org_device_roundtrip: ${err?.stack || err?.message || err}`);
    }
    if (run.checks.length > 0) {
      printExchanges();
      printChecks();
    }
    exitCode = 2;
  } finally {
    if (local) await local.teardown();
  }
  process.exitCode = exitCode;
}

await main();
