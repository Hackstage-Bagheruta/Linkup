#!/usr/bin/env node
/**
 * PLATFORM-E2E rehearsal: drive the REAL organizer desk against the REAL org server.
 *
 * Everyone else tests one half:
 *   - server/org/*.test.mjs       calls createOrgServer()'s routes in-process with fetch;
 *   - organizer-web/*.test.js     calls the desk's api.js against a stub;
 *   - mobile clients             speak /device/v1 against fixtures.
 * Nobody has driven the two halves against each other. They can be, today, without merging
 * anything: the desk talks to the server over plain HTTP and lets the API base be overridden
 * with `?api=<origin>` (organizer-web/domain.js resolveApiBase).
 *
 * This script
 *   1. boots server/org out of a *worktree* of feat/org-backend on a random port with a temp
 *      SQLite db and the SPEC §7.2 test signing key (nothing is checked out over anything);
 *   2. seeds reports/votes the way a phone does it, through POST /device/v1/frames with frames
 *      built by core/reports/report.mjs;
 *   3. serves organizer-web out of a *worktree* of feat/org-web-desk;
 *   4. drives headless Chromium over the DevTools protocol (no npm packages: Node >= 22 has a
 *      global WebSocket and fetch) through sign-in -> report list -> open a report -> resolve
 *      it -> post an announcement -> read the desk state back;
 *   5. asserts on the WIRE (the browser's own requests/responses, captured by CDP): the signed
 *      RESOLVE frame exists and verifies against the org public key, the announcement frame
 *      verifies, and the desk's category codes are the LOW-6 integers 0..9 with no severity;
 *   6. writes screenshots plus a JSON report with every assertion and every HTTP exchange.
 *
 * It is deliberately a REHEARSAL, not a gate: a contract disagreement between the two branches
 * is reported as a finding with both sides, never patched here.
 *
 * Zero dependencies. Usage:
 *   node tools/e2e/platform_rehearsal.mjs [--org=<worktree>] [--web=<worktree>] [--out=<dir>]
 *                                         [--chrome=<binary>] [--timeout-ms=<n>] [--keep]
 * Exit codes: 0 = every assertion passed, 1 = at least one assertion failed,
 *             2 = the rehearsal could not run (missing worktree, no Chromium, server refused).
 */

import { spawn, spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import fsp from 'node:fs/promises';
import http from 'node:http';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

// ---------------------------------------------------------------------------------------------
// Constants pinned by the frozen contracts (LOW-6 / SPEC §7.2 / DESK-CONTRACT)

/** SPEC §7.2 / RFC 8032 test seed. Public key = d75a9801…f707511a. */
const SPEC_TEST_SEED_HEX = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const SPEC_TEST_PK_HEX = 'd75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a';
const ORG_KEY_ID = 1;
const BROADCAST_ID_HEX = 'ffffffffffffffff';
/** LOW-6 §3: exactly ten integer categories, 0..9. There is no severity on the wire. */
const LOW6_CODES = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9];
/** LOW-6 §3 TTLs, restated here so the runner does not trust the module under test. */
const LOW6_THRESHOLDS = { 0: 10, 1: 3, 2: 3, 3: 3, 4: 3, 5: 10, 6: 25, 7: 25, 8: 25, 9: 25 };
/** MEET-1 §1 festival bbox, inclusive. */
const BBOX = { minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665 };
const VENUE_LAT = 43.9625;
const VENUE_LON = 28.6345;

const REQUIRED_ORG_FILES = ['server/org/server.mjs', 'core/reports/report.mjs'];
const REQUIRED_WEB_FILES = ['organizer-web/index.html', 'organizer-web/app.js', 'fixtures/map/heat_zones.json'];

const HOME = os.homedir();
const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');

// ---------------------------------------------------------------------------------------------
// Small utilities

const hex = (buf) => Buffer.from(buf).toString('hex');
const fromHex = (s) => Buffer.from(String(s), 'hex');

function nowMs() {
  return Date.now();
}

function stamp() {
  return new Date().toISOString().replace(/[:.]/g, '-').replace('T', '_').slice(0, 19);
}

function parseArgs(argv) {
  const out = {
    org: process.env.LINKUP_ORG_WORKTREE || '',
    web: process.env.LINKUP_WEB_WORKTREE || '',
    out: process.env.LINKUP_E2E_OUT || '',
    chrome: process.env.LINKUP_CHROME || '',
    specDoc: process.env.LINKUP_SPEC_DOC || '',
    timeoutMs: Number(process.env.LINKUP_E2E_TIMEOUT_MS || 240000),
    keep: false,
    headed: false,
  };
  for (const arg of argv.slice(2)) {
    const [key, ...rest] = arg.split('=');
    const value = rest.join('=');
    switch (key) {
      case '--org': out.org = value; break;
      case '--web': out.web = value; break;
      case '--out': out.out = value; break;
      case '--chrome': out.chrome = value; break;
      case '--spec-doc': out.specDoc = value; break;
      case '--timeout-ms': out.timeoutMs = Number(value); break;
      case '--keep': out.keep = true; break;
      case '--headed': out.headed = true; break;
      default:
        if (arg.startsWith('--')) throw new Error(`unknown argument ${arg}`);
    }
  }
  return out;
}

/** First existing directory from a list, so an operator does not have to remember paths. */
function firstExisting(paths) {
  for (const candidate of paths) {
    if (!candidate) continue;
    try {
      if (fs.statSync(candidate).isDirectory()) return candidate;
    } catch {
      // keep looking
    }
  }
  return null;
}

function missingFiles(root, relPaths) {
  return relPaths.filter((rel) => !fs.existsSync(path.join(root, rel)));
}

function rmrf(target) {
  try {
    fs.rmSync(target, { recursive: true, force: true });
  } catch {
    // best effort
  }
}

// ---------------------------------------------------------------------------------------------
// Result collection: every assertion lands in one table, PASS/FAIL/UNCOVERED/SKIP.

const assertions = [];
const findings = [];
const exchange = [];
const consoleLines = [];

const AREAS = ['boot', 'seed', 'auth', 'ui', 'wire', 'announce', 'category', 'mobile'];

function record(id, area, title, status, detail, extra = {}) {
  if (!AREAS.includes(area)) throw new Error(`unknown area ${area}`);
  const row = { id, area, title, status, detail: detail === undefined ? null : detail, ...extra };
  assertions.push(row);
  const mark = status === 'PASS' ? 'ok  ' : status === 'FAIL' ? 'FAIL' : status === 'UNCOVERED' ? 'n/c ' : 'skip';
  process.stdout.write(`  [${mark}] ${id} ${title}${detail && status !== 'PASS' ? `\n         -> ${String(detail).slice(0, 400)}` : ''}\n`);
  return row;
}

/** Known contract disagreements: when the matching assertion fails, the report carries both sides. */
const KNOWN_DISAGREEMENTS = {
  'SEED-1': {
    title: 'the pinned enroll contract and server/org disagree about the preimage bytes',
    sides: {
      doc: 'docs/ops/ORGANIZER-PLATFORM.md §5.0 [RULED preimage]: "linkup-device-enroll-v1" || pubkey(32) = 55 bytes, no timestamp, no nonce',
      server: "server/org/server.mjs: ORG_CONSTANTS.enrollDomain 'linkup-org-enroll-v1' and enrollSignedBytes(ts, pubkey) = domain || ts(uint32 BE) || pubkey, verified within ±ORG_CONSTANTS.enrollSkewSec",
    },
  },
  'SEED-2': {
    title: 'the documented enroll contract is not implemented (preimage and bearer)',
    sides: {
      doc: 'body {"install_pubkey","sig"}, answer 201 {"enrolled":true,"install_pubkey":"<64 hex>"}, and the bearer on every /device/v1 call IS the pubkey hex — no opaque token is minted and none expires',
      server: 'body also needs ts, answer is 201 {token, expires_at}, and Bearer <install_pubkey> is rejected; the listed device token is the only working bearer',
    },
  },
  'UI-2b': {
    title: 'the desk reads the workflow status and ignores the LOW-6 lifecycle state',
    sides: {
      server: 'GET /org/v1/reports sends state = active|escalated|resolved|expired (lifecycle, read-only) and status = new|ack|resolved|dismissed (workflow), plus counts.escalated; deskReportDto in server/org/reports.mjs says "the desk card must show BOTH ... mapping escalated onto New is the bug this split exists to kill"',
      desk: 'organizer-web/domain.js mapReport() reads only dto.status, so a report whose state is escalated renders with the "New" pill, the summary strip reads 0 Escalated while the server says 1, and the desk own escalated status/label/TRANSITIONS row is unreachable from the wire',
    },
  },
  'UI-4': {
    title: 'the desk has no path from an active report to a RESOLVE frame',
    sides: {
      contract: 'PATCH {status:"resolved"} is one of the two writes the desk may make, and an escalated LOW-6 report is what an organizer resolves',
      desk: 'domain.js TRANSITIONS only offers "resolved" from the desk own "ack" state, and WIRE_TO_DESK maps escalated -> new, so "ack" is unreachable from any wire state',
    },
  },
  'UI-5': {
    title: 'the desk PATCHes a status the server does not accept',
    sides: {
      contract: 'PATCH /org/v1/reports/{id} {"status":"ack"|"resolved"|"dismissed"}',
      server: 'accepts only "resolved"/"dismissed" and answers 400 invalid_status for "ack"',
    },
  },
  'UI-6': {
    title: 'the desk cannot show a resolved report it did not resolve itself',
    sides: {
      contract: 'the desk polls /org/v1/reports and reflects the server state',
      desk: 'wire "resolved" maps to the desk "resolved" label, so this failure means the poll never saw it',
    },
  },
};

function deriveFindings(rows) {
  for (const row of rows) {
    if (row.status !== 'FAIL') continue;
    const known = KNOWN_DISAGREEMENTS[row.id] || null;
    findings.push({
      id: `F-${row.id}`,
      title: known?.title || row.title,
      sides: known?.sides || null,
      detail: row.detail,
    });
  }
}

/** Runs one assertion body; throws become FAIL with the message, `throw skip()` becomes SKIP. */
function skip(reason) {
  const err = new Error(reason);
  err.__skip = true;
  return err;
}

async function assertion(id, area, title, body, { soft = false } = {}) {
  try {
    const detail = await body();
    return record(id, area, title, 'PASS', detail);
  } catch (err) {
    if (err?.__skip) return record(id, area, title, 'UNCOVERED', err.message);
    record(id, area, title, 'FAIL', err?.message || String(err));
    if (!soft) return null;
    return null;
  }
}

function jsonSnippet(value, max = 600) {
  const text = typeof value === 'string' ? value : JSON.stringify(value);
  return text.length > max ? `${text.slice(0, max)}…` : text;
}

// ---------------------------------------------------------------------------------------------
// HTTP: the runner's own client (seeding, provisioning) and a log of everything it sends.

async function httpCall({ step, method = 'GET', url, token = null, body = null, timeoutMs = 15000, headers = {} }) {
  const sent = { step, origin: 'runner', method, url, at: nowMs() };
  const init = { method, headers: { ...headers }, redirect: 'manual' };
  if (token) init.headers.authorization = `Bearer ${token}`;
  if (body !== null) {
    init.headers['content-type'] = 'application/json';
    init.body = typeof body === 'string' ? body : JSON.stringify(body);
    sent.requestBody = init.body.length > 2000 ? `${init.body.slice(0, 2000)}…` : init.body;
  }
  let res;
  let text = '';
  try {
    const controller = new AbortController();
    const timer = setTimeout(() => controller.abort(), timeoutMs);
    init.signal = controller.signal;
    res = await fetch(url, init);
    clearTimeout(timer);
    text = await res.text();
  } catch (err) {
    sent.error = String(err?.message || err);
    exchange.push(sent);
    throw new Error(`${method} ${url} failed for the runner: ${sent.error}`);
  }
  sent.status = res.status;
  sent.responseHeaders = Object.fromEntries(res.headers.entries());
  sent.responseBody = text.length > 4000 ? `${text.slice(0, 4000)}…` : text;
  exchange.push(sent);
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
    json = null;
  }
  return { status: res.status, headers: sent.responseHeaders, text, json };
}

// ---------------------------------------------------------------------------------------------
// LOW-6 frame verification, independent of the server under test. Only core/reports helpers are
// reused (shared byte layout), never the server's own decoders.

function ed25519Verify(pkHex, message, sigHex) {
  const spki = Buffer.concat([fromHex('302a300506032b6570032100'), fromHex(pkHex)]);
  const key = crypto.createPublicKey({ key: spki, format: 'der', type: 'spki' });
  return crypto.verify(null, message, key, fromHex(sigHex));
}

function ed25519Sign(seedHex, message) {
  const pkcs8 = Buffer.concat([fromHex('302e020100300506032b657004220420'), fromHex(seedHex)]);
  const key = crypto.createPrivateKey({ key: pkcs8, format: 'der', type: 'pkcs8' });
  return crypto.sign(null, message, key);
}

/**
 * SPEC §5.3 / §7.1 BCAST frame check (alert + stage): version, type, dst_id, hop trace, payload
 * `key_id | kind | UTF-8 body`, and the Ed25519 signature over header||payload. Mirrors the
 * verifier in the conformance harness so the two suites cannot drift.
 */
function verifyBcastFrame(frameHex, orgKeys) {
  const f = fromHex(frameHex);
  if (f.length < 38 + 3 + 64) return { ok: false, reason: 'length' };
  if (f[0] !== 0x01) return { ok: false, reason: 'bad_version' };
  if (f[1] !== 0x03) return { ok: false, reason: 'not_bcast' };
  const hopCount = f[3];
  const payloadLen = f.readUInt16BE(36);
  const traceEnd = 38 + 8 * hopCount;
  if (f.length !== traceEnd + payloadLen + 64) return { ok: false, reason: 'length' };
  if (hex(f.subarray(28, 36)) !== BROADCAST_ID_HEX) return { ok: false, reason: 'dst_id' };
  const payload = f.subarray(traceEnd, traceEnd + payloadLen);
  const sig = f.subarray(traceEnd + payloadLen);
  if (payloadLen < 3 || payloadLen > 394) return { ok: false, reason: 'payload_len' };
  const keyId = payload[0];
  const kindByte = payload[1];
  if (keyId === 0 || keyId > 8) return { ok: false, reason: 'key_id' };
  if (kindByte !== 0x01 && kindByte !== 0x02) return { ok: false, reason: 'unknown_kind' };
  const bodyLen = payloadLen - 2;
  if (bodyLen < 1 || bodyLen > (kindByte === 0x01 ? 200 : 392)) return { ok: false, reason: 'payload_len' };
  const pkHex = orgKeys[keyId];
  if (!pkHex) return { ok: false, reason: 'unknown_key' };
  const header = f.subarray(0, 38);
  if (hex(srcIdOf(pkHex)) !== hex(f.subarray(20, 28))) return { ok: false, reason: 'src_id' };
  const signed = Buffer.concat([header, payload]);
  if (!ed25519Verify(pkHex, signed, hex(sig))) return { ok: false, reason: 'signature' };
  const body = payload.subarray(2);
  return {
    ok: true,
    keyId,
    kind: kindByte === 0x01 ? 'alert' : 'stage',
    msgId: hex(f.subarray(6, 14)),
    createdAt: f.readUInt32BE(14),
    ttlSec: f.readUInt16BE(18),
    srcId: hex(f.subarray(20, 28)),
    hopCount,
    text: body.toString('utf8'),
  };
}

/** src_id = SHA-256(pk)[0..8] (LOW-6 §2). Recomputed here from the public key. */
function srcIdOf(pkHex) {
  return crypto.createHash('sha256').update(fromHex(pkHex)).digest().subarray(0, 8);
}


// ---------------------------------------------------------------------------------------------
// The pinned enroll contract, read from the doc instead of guessed

/**
 * Pulls the enroll contract out of docs/ops/ORGANIZER-PLATFORM.md §5.0.
 * Tolerant on formatting, strict about the two things that decide the bytes: the ASCII domain
 * string and whether a timestamp takes part in the preimage. Returns null when the section is
 * not findable, so the caller can report "no pinned contract" instead of inventing one.
 */
function parseEnrollDoc(docText) {
  const headingAt = docText.search(/^\s*#+\s*5\.0\s.*\/device\/v1\/enroll/m);
  const slice = headingAt >= 0 ? docText.slice(headingAt, headingAt + 6000) : docText;
  const signedLine = slice.split('\n').find((line) => /Signed bytes/i.test(line)) || '';
  // The preimage is decided by the expression itself, not by prose: take the quoted domain and
  // read what sits between it and `pubkey`. `"<domain>" || pubkey(32)` = no ts;
  // `"<domain>" ‖ ts ‖ pubkey(32)` = ts participates.
  const domainMatch = /["'`]([a-z0-9][a-z0-9._-]{5,})["'`]/i.exec(signedLine)
    || /["'`](linkup-[a-z0-9-]+)["'`]/i.exec(slice);
  const hay = domainMatch && signedLine.includes(domainMatch[0]) ? signedLine : slice;
  const between = domainMatch
    ? hay.slice(domainMatch.index + domainMatch[0].length, domainMatch.index + domainMatch[0].length + 160).split(/pubkey/i)[0]
    : '';
  const hasTimestamp = /\bts\b|timestamp|uint\s*32|u32/i.test(between);
  const bytesMatch = /(\d{2})\s*bytes/i.exec(signedLine) || /preimage is \*\*exactly (\d{2}) bytes/i.exec(slice);
  const declaredBytes = bytesMatch ? Number(bytesMatch[1]) : null;
  const impliedBytes = domainMatch ? domainMatch[1].length + 32 + (hasTimestamp ? 4 : 0) : null;
  return {
    headingFound: headingAt >= 0,
    domain: domainMatch ? domainMatch[1] : null,
    hasTimestamp,
    declaredBytes,
    impliedBytes,
    // A doc that spells a byte count contradicting its own expression is worth reporting too.
    inconsistent: declaredBytes !== null && impliedBytes !== null && declaredBytes !== impliedBytes,
    expression: `${domainMatch ? `"${domainMatch[1]}"` : '(no domain)'}${between.replace(/\s+/g, ' ').slice(0, 40)}pubkey(32)`,
    section: headingAt >= 0 ? 'docs/ops/ORGANIZER-PLATFORM.md §5.0' : 'docs/ops/ORGANIZER-PLATFORM.md (heading not found, searched the whole file)',
  };
}

/**
 * Collects every readable copy of the pinned enroll contract:
 *   - --spec-doc=<path> if given;
 *   - docs/ops/ORGANIZER-PLATFORM.md inside the org/desk worktree, if that tree carries it;
 *   - the committed blob of origin/docs/organizer-platform-spec (always reproducible);
 *   - a local spec worktree, marked `dirty` when the file has uncommitted edits — someone
 *     editing the ruling is exactly the case where a harness must not silently trust the copy.
 * Every entry records its path/ref and commit, because a doc-based verdict without a commit is
 * not reproducible.
 */
function resolveSpecDocSources(explicit, roots, gitAnchor) {
  const rel = 'docs/ops/ORGANIZER-PLATFORM.md';
  const sources = [];
  const candidates = [];
  const addFile = (label, file) => {
    candidates.push(file);
    try {
      const text = fs.readFileSync(file, 'utf8');
      const dir = path.dirname(file);
      const commit = (spawnSync('git', ['-C', dir, 'rev-parse', 'HEAD'], { encoding: 'utf8' }).stdout || '').trim() || null;
      const status = spawnSync('git', ['-C', dir, 'status', '--porcelain', '--', rel], { encoding: 'utf8' });
      sources.push({ label, file, commit, dirty: status.status === 0 && Boolean((status.stdout || '').trim()), text });
    } catch {
      // not there
    }
  };
  if (explicit) addFile(`--spec-doc ${path.resolve(explicit)}`, path.resolve(explicit));
  for (const root of roots.filter(Boolean)) addFile(`worktree ${root}`, path.join(root, rel));
  for (const dir of [path.join(HOME, '.cache/wt-org-spec-e4'), path.join(HOME, '.cache/wt-org-spec')]) {
    addFile(`worktree ${dir}`, path.join(dir, rel));
  }
  // Last resort only: the ref may be stale because this tool never fetches (a harness that
  // silently fetches is a harness that silently changes its own verdict). A worktree copy always
  // wins, and the resolved commit is printed so staleness is visible.
  if (!sources.length) {
    const gitDir = gitAnchor || roots.filter(Boolean)[0] || REPO_ROOT;
    const ref = 'origin/docs/organizer-platform-spec';
    const show = spawnSync('git', ['-C', gitDir, 'show', `${ref}:${rel}`], { encoding: 'utf8' });
    if (show.status === 0 && show.stdout) {
      const commit = (spawnSync('git', ['-C', gitDir, 'rev-parse', ref], { encoding: 'utf8' }).stdout || '').trim() || null;
      candidates.push(`git ${ref}:${rel}`);
      sources.push({ label: `git ${ref} (no local copy found)`, file: `${ref}:${rel}`, commit, dirty: false, text: show.stdout });
    }
  }
  return { sources, candidates };
}

// ---------------------------------------------------------------------------------------------
// Static file server for organizer-web (the desk is a plain ES-module app + fixtures).

const CONTENT_TYPES = {
  '.html': 'text/html; charset=utf-8',
  '.js': 'text/javascript; charset=utf-8',
  '.mjs': 'text/javascript; charset=utf-8',
  '.css': 'text/css; charset=utf-8',
  '.json': 'application/json; charset=utf-8',
  '.geojson': 'application/geo+json; charset=utf-8',
  '.png': 'image/png',
  '.svg': 'image/svg+xml',
  '.ico': 'image/x-icon',
  '.woff2': 'font/woff2',
  '.txt': 'text/plain; charset=utf-8',
  '.md': 'text/markdown; charset=utf-8',
};

/** A HEAT-1 §6 uplink stub: GET /heatmap -> the snapshot the org server proxies to the desk. */
function startHeatStub(snapshotFn) {
  const calls = [];
  const server = http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    calls.push({ path: url.pathname, at: nowMs(), authorization: req.headers.authorization ? 'present' : null });
    if (url.pathname !== '/heatmap') {
      res.writeHead(404, { 'content-type': 'application/json' }).end('{"error":"not_found"}');
      return;
    }
    const payload = JSON.stringify(snapshotFn());
    res.writeHead(200, { 'content-type': 'application/json; charset=utf-8', 'content-length': Buffer.byteLength(payload) });
    res.end(payload);
  });
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve({ server, port: server.address().port, calls }));
  });
}

function startStaticServer(root) {
  const server = http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    let rel = decodeURIComponent(url.pathname);
    if (rel.endsWith('/')) rel += 'index.html';
    const target = path.resolve(root, `.${rel}`);
    if (!target.startsWith(path.resolve(root) + path.sep)) {
      res.writeHead(403).end('forbidden');
      return;
    }
    let body;
    try {
      body = fs.readFileSync(target);
    } catch {
      res.writeHead(404, { 'content-type': 'text/plain; charset=utf-8' }).end(`not found: ${rel}`);
      return;
    }
    res.writeHead(200, {
      'content-type': CONTENT_TYPES[path.extname(target)] || 'application/octet-stream',
      'content-length': body.length,
      'cache-control': 'no-store',
    });
    res.end(body);
  });
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => resolve({ server, port: server.address().port }));
  });
}

// ---------------------------------------------------------------------------------------------
// Chromium + DevTools protocol (no playwright, no puppeteer, no npm)

const CHROME_CANDIDATES = [
  path.join(HOME, '.cache/ms-playwright/chromium-1259/chrome-linux64/chrome'),
  '/usr/bin/ungoogled-chromium',
  '/usr/bin/chromium',
  '/usr/bin/chromium-browser',
  '/usr/bin/google-chrome',
  '/usr/bin/google-chrome-stable',
];

function findChrome(explicit) {
  for (const candidate of [explicit, ...CHROME_CANDIDATES].filter(Boolean)) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
      // keep looking
    }
  }
  return null;
}

async function launchChrome({ binary, userDataDir, headed, width = 1440, height = 1100 }) {
  const args = [
    headed ? '--headless=false' : '--headless=new',
    '--remote-debugging-port=0',
    `--user-data-dir=${userDataDir}`,
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-gpu',
    '--disable-dev-shm-usage',
    '--disable-extensions',
    '--disable-background-networking',
    '--disable-sync',
    '--metrics-recording-only',
    '--mute-audio',
    '--hide-scrollbars',
    `--window-size=${width},${height}`,
    '--force-device-scale-factor=1',
    'about:blank',
  ];
  // detached: the browser becomes its own process group, so the cleanup below can take the
  // crashpad handler and the zygote with it instead of leaving them to write into a profile
  // directory that is about to be deleted.
  const child = spawn(binary, args, { stdio: ['ignore', 'pipe', 'pipe'], detached: true });
  const stderrChunks = [];
  child.stderr.on('data', (chunk) => {
    stderrChunks.push(String(chunk));
    if (stderrChunks.join('').length > 8000) stderrChunks.splice(0, stderrChunks.length - 20);
  });
  const activePortFile = path.join(userDataDir, 'DevToolsActivePort');
  const deadline = nowMs() + 30000;
  let wsUrl = null;
  while (nowMs() < deadline) {
    if (child.exitCode !== null) {
      throw new Error(`Chromium exited early (${child.exitCode}): ${stderrChunks.join('').slice(-600)}`);
    }
    try {
      const lines = fs.readFileSync(activePortFile, 'utf8').split('\n').filter(Boolean);
      if (lines.length >= 2) {
        wsUrl = `ws://127.0.0.1:${lines[0]}${lines[1]}`;
        break;
      }
    } catch {
      // not written yet
    }
    await new Promise((r) => setTimeout(r, 100));
  }
  if (!wsUrl) throw new Error('Chromium never wrote DevToolsActivePort');
  return { child, wsUrl, stderr: () => stderrChunks.join('') };
}

function connectCdp(wsUrl, timeoutMs = 15000) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(wsUrl);
    const timer = setTimeout(() => reject(new Error(`CDP websocket did not open within ${timeoutMs} ms`)), timeoutMs);
    let nextId = 0;
    const pending = new Map();
    const listeners = new Set();
    ws.onopen = () => {
      clearTimeout(timer);
      resolve({
        send(method, params = {}, sessionId = undefined) {
          const id = ++nextId;
          const promise = new Promise((res, rej) => pending.set(id, { res, rej, method }));
          ws.send(JSON.stringify(sessionId ? { id, method, params, sessionId } : { id, method, params }));
          return promise;
        },
        on(fn) {
          listeners.add(fn);
          return () => listeners.delete(fn);
        },
        close() {
          try {
            ws.close();
          } catch {
            // ignore
          }
        },
      });
    };
    ws.onerror = () => {
      clearTimeout(timer);
      reject(new Error('CDP websocket errored'));
    };
    ws.onclose = () => {
      for (const { rej, method } of pending.values()) rej(new Error(`CDP socket closed while waiting for ${method}`));
      pending.clear();
    };
    ws.onmessage = (event) => {
      let msg;
      try {
        msg = JSON.parse(typeof event.data === 'string' ? event.data : String(event.data));
      } catch {
        return;
      }
      if (msg.id && pending.has(msg.id)) {
        const entry = pending.get(msg.id);
        pending.delete(msg.id);
        if (msg.error) entry.rej(new Error(`${entry.method}: ${msg.error.message} (${msg.error.code})`));
        else entry.res(msg.result);
        return;
      }
      if (msg.method) {
        for (const fn of listeners) {
          try {
            fn(msg);
          } catch {
            // a listener must never kill the session
          }
        }
      }
    };
  });
}

async function openPage(client) {
  const { targetId } = await client.send('Target.createTarget', { url: 'about:blank' });
  const { sessionId } = await client.send('Target.attachToTarget', { targetId, flatten: true });
  const send = (method, params = {}) => client.send(method, params, sessionId);
  await send('Page.enable');
  await send('Runtime.enable');
  await send('Network.enable');
  await send('Log.enable');
  await send('Emulation.setDeviceMetricsOverride', { width: 1440, height: 1100, deviceScaleFactor: 1, mobile: false });
  return { targetId, sessionId, send };
}

async function evaluate(page, expression, { timeoutMs = 20000 } = {}) {
  const result = await Promise.race([
    page.send('Runtime.evaluate', { expression, awaitPromise: true, returnByValue: true }),
    new Promise((_, reject) => setTimeout(() => reject(new Error(`evaluate timed out after ${timeoutMs} ms: ${expression.slice(0, 120)}`)), timeoutMs)),
  ]);
  if (result.exceptionDetails) {
    const desc = result.exceptionDetails.exception?.description || result.exceptionDetails.text || 'exception';
    throw new Error(`page exception: ${String(desc).split('\n')[0]}`);
  }
  return result.result?.value;
}

async function waitFor(page, expression, { timeoutMs = 20000, label = expression, intervalMs = 150 } = {}) {
  const deadline = nowMs() + timeoutMs;
  let lastError = null;
  while (nowMs() < deadline) {
    try {
      const value = await evaluate(page, expression);
      if (value) return value;
    } catch (err) {
      lastError = err;
    }
    await new Promise((r) => setTimeout(r, intervalMs));
  }
  throw new Error(`timed out after ${timeoutMs} ms waiting for ${label}${lastError ? ` (last error: ${lastError.message})` : ''}`);
}

async function screenshot(page, outDir, name) {
  const { data } = await page.send('Page.captureScreenshot', { format: 'png', captureBeyondViewport: false });
  const file = path.join(outDir, name);
  await fsp.writeFile(file, Buffer.from(data, 'base64'));
  return file;
}

// ---------------------------------------------------------------------------------------------
// Main

async function main() {
  const args = parseArgs(process.argv);
  const runStartedAt = nowMs();

  const orgWorktree = args.org
    ? path.resolve(args.org)
    : firstExisting([
      path.join(HOME, '.cache/wt-orgqa-verify2'),
      path.join(HOME, '.cache/wt-uplink-deploy'),
      path.join(HOME, '.cache/wt-orgbackend'),
    ]);
  const webWorktree = args.web
    ? path.resolve(args.web)
    : firstExisting([
      path.join(HOME, '.cache/wt-web-desk'),
      path.join(HOME, '.cache/wt-orgweb'),
    ]);

  const outDir = args.out
    ? path.resolve(args.out)
    : path.join(REPO_ROOT, 'artifacts/e2e', stamp());

  console.log('PLATFORM-E2E rehearsal: real desk + real org server, headless Chromium\n');

  // ---- preflight ---------------------------------------------------------------------------
  const preflight = [];
  if (!orgWorktree) preflight.push('no feat/org-backend worktree found (looked for ~/.cache/wt-orgqa-verify2, ~/.cache/wt-uplink-deploy, ~/.cache/wt-orgbackend); pass --org=<worktree>');
  if (!webWorktree) preflight.push('no feat/org-web-desk worktree found (looked for ~/.cache/wt-web-desk, ~/.cache/wt-orgweb); pass --web=<worktree>');
  if (orgWorktree) {
    const missing = missingFiles(orgWorktree, REQUIRED_ORG_FILES);
    if (missing.length) preflight.push(`${orgWorktree} is missing ${missing.join(', ')} (is ORG-BACKEND merged into that worktree?)`);
  }
  if (webWorktree) {
    const missing = missingFiles(webWorktree, REQUIRED_WEB_FILES);
    if (missing.length) preflight.push(`${webWorktree} is missing ${missing.join(', ')} (is ORG-WEB-DESK in that worktree?)`);
  }
  const chromeBinary = findChrome(args.chrome);
  if (!chromeBinary) preflight.push(`no Chromium found (looked for ${CHROME_CANDIDATES.join(', ')}); pass --chrome=<binary>`);
  if (preflight.length) {
    console.error('CANNOT RUN — the rehearsal could not start:\n' + preflight.map((line) => `  - ${line}`).join('\n'));
    console.error('\nThis is not a pass: nothing was verified.');
    return 2;
  }

  const gitOf = (dir) => {
    const r = spawnSync('git', ['-C', dir, 'rev-parse', 'HEAD'], { encoding: 'utf8' });
    const branch = spawnSync('git', ['-C', dir, 'rev-parse', '--abbrev-ref', 'HEAD'], { encoding: 'utf8' });
    return { head: (r.stdout || '').trim(), branch: (branch.stdout || '').trim() };
  };
  const orgGit = gitOf(orgWorktree);
  const webGit = gitOf(webWorktree);
  const specDocResolved = resolveSpecDocSources(args.specDoc, [orgWorktree, webWorktree], orgWorktree);
  const docSources = specDocResolved.sources;
  const docCandidates = specDocResolved.candidates;
  const docInfo = {
    sources: docSources.map((src) => ({ label: src.label, commit: src.commit, dirty: src.dirty })),
    candidates: docCandidates,
  };
  const parsedDocs = docSources
    .map((src) => ({ ...src, parsed: parseEnrollDoc(src.text) }))
    .filter((src) => src.parsed.domain);
  const docEnroll = parsedDocs[0]?.parsed ?? null;
  const docEnrollSource = parsedDocs[0]?.label ?? null;

  await fsp.mkdir(outDir, { recursive: true });
  const tmpRoot = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'linkup-e2e-'));
  const dbPath = path.join(tmpRoot, 'org.db');
  const userDataDir = path.join(tmpRoot, 'chrome-profile');
  await fsp.mkdir(userDataDir, { recursive: true });

  const sameTree = path.resolve(orgWorktree) === path.resolve(webWorktree);
  const shortHead = (git) => (git.head ? git.head.slice(0, 7) : 'no git');
  console.log(`  server worktree : ${orgWorktree} (${shortHead(orgGit)})`);
  console.log(`  desk worktree   : ${sameTree ? 'same checkout (post-merge mode)' : webWorktree} (${shortHead(webGit)})`);
  console.log(`  pinned spec doc : ${docSources.length
    ? docSources.map((src) => `${src.label}${src.commit ? ` @ ${src.commit.slice(0, 7)}` : ''}${src.dirty ? ' (dirty working copy)' : ''}`).join(' | ')
    : 'NOT FOUND'}`);
  console.log(`  chromium        : ${chromeBinary}`);
  console.log(`  artifacts       : ${outDir}`);
  console.log(`  temp db         : ${dbPath}\n`);

  const report = {
    generated_at: new Date().toISOString(),
    duration_ms: 0,
    command: `node tools/e2e/platform_rehearsal.mjs --org=${orgWorktree} --web=${webWorktree}`,
    sources: {
      server: { worktree: orgWorktree, head: orgGit.head, branch: orgGit.branch },
      desk: { worktree: webWorktree, head: webGit.head, branch: webGit.branch },
      spec_test_seed: SPEC_TEST_SEED_HEX,
      spec_test_pk: SPEC_TEST_PK_HEX,
      spec_doc: docInfo,
    },
    ports: {},
    assertions,
    findings,
    http_exchange: exchange,
    browser_console: consoleLines,
    screenshots: [],
  };

  let org = null;
  let staticServer = null;
  let heatStub = null;
  let chrome = null;
  let cdp = null;

  const cleanup = async () => {
    try {
      cdp?.close();
    } catch { /* ignore */ }
    try {
      if (chrome?.child && chrome.child.exitCode === null) {
        const pid = chrome.child.pid;
        try {
          process.kill(-pid, 'SIGKILL'); // whole group: the browser, its crashpad and zygote
        } catch {
          chrome.child.kill('SIGKILL');
        }
      }
    } catch { /* ignore */ }
    try {
      if (staticServer?.server) await new Promise((r) => staticServer.server.close(r));
    } catch { /* ignore */ }
    try {
      if (heatStub?.server) await new Promise((r) => heatStub.server.close(r));
    } catch { /* ignore */ }
    try {
      if (org) {
        await new Promise((r) => org.server.close(r));
        org.close();
      }
    } catch { /* ignore */ }
    if (!args.keep) {
      await new Promise((r) => setTimeout(r, 200));
      rmrf(tmpRoot);
      await new Promise((r) => setTimeout(r, 150));
      rmrf(tmpRoot); // a dying Chrome child can recreate the profile dir between the two calls
    }
  };

  const watchdog = setTimeout(() => {
    console.error(`\nWATCHDOG: the rehearsal exceeded ${args.timeoutMs} ms and was stopped.`);
    void cleanup().then(() => process.exit(2));
  }, args.timeoutMs);
  watchdog.unref?.();

  try {
    // ---- 1. boot the real server -----------------------------------------------------------
    const serverModule = await import(pathToFileURL(path.join(orgWorktree, 'server/org/server.mjs')).href);
    const reportModule = await import(pathToFileURL(path.join(orgWorktree, 'core/reports/report.mjs')).href);
    const { buildReportFrame, buildVoteFrame, decodeFrame, REPORT_CONSTANTS, srcIdFor, keyFromSeed } = reportModule;
    if (typeof buildReportFrame !== 'function' || typeof decodeFrame !== 'function') {
      throw new Error('core/reports/report.mjs does not export buildReportFrame/decodeFrame');
    }
    const orgKeys = { [ORG_KEY_ID]: SPEC_TEST_PK_HEX };

    // The desk's heat panel is a proxy onto the HEAT-1 service, so the rehearsal needs a real
    // signed snapshot rather than a dead port: build one with core/heatmap and serve it.
    const heatModule = await import(pathToFileURL(path.join(orgWorktree, 'core/heatmap/heatmap.mjs')).href);
    const zonesDoc = JSON.parse(await fsp.readFile(path.join(orgWorktree, 'fixtures/map/heat_zones.json'), 'utf8'));
    const zoneCount = Number(zonesDoc.zone_count ?? zonesDoc.zones?.length ?? 0);
    if (!zoneCount) throw new Error('fixtures/map/heat_zones.json has no zones, cannot stub the heat uplink');
    const heatKey = heatModule.keyFromSeed(SPEC_TEST_SEED_HEX);
    const heatLevels = Array.from({ length: zoneCount }, (_, index) => index % 5);
    const heatSnapshotAt = Math.floor(nowMs() / 1000);
    const heatFrameHex = hex(heatModule.buildHeatmapFrame({
      keyId: ORG_KEY_ID,
      privateKey: heatKey.privateKey,
      publicKey: heatKey.publicKey,
      msgId: crypto.randomBytes(8),
      snapshotAt: heatSnapshotAt,
      ttlSec: heatModule.HEAT_CONSTANTS.ttlSec,
      levels: heatLevels,
    }));
    heatStub = await startHeatStub(() => ({
      snapshot_at: heatSnapshotAt,
      ttl_sec: heatModule.HEAT_CONSTANTS.ttlSec,
      frame_hex: heatFrameHex,
    }));
    report.ports.heatStub = heatStub.port;
    report.fixtures = { zone_count: zoneCount, heat_levels: heatLevels };

    const deskBootstrapToken = `e2e-bootstrap-${crypto.randomBytes(12).toString('hex')}`;
    await assertion('BOOT-1', 'boot', 'server/org boots on a random port with a temp SQLite db and the SPEC §7.2 key', async () => {
      org = serverModule.createOrgServer({
        host: '127.0.0.1',
        port: 0,
        dbPath,
        signingSeedHex: SPEC_TEST_SEED_HEX,
        signingKeyId: ORG_KEY_ID,
        deskToken: deskBootstrapToken,
        heatUrl: `http://127.0.0.1:${heatStub.port}`,
        log: () => {},
      });
      const { port } = await org.start();
      report.ports.org = port;
      return `listening on 127.0.0.1:${port}, db ${dbPath}`;
    });
    if (!org) throw new Error('server did not start; nothing else can be rehearsed');
    const orgBase = `http://127.0.0.1:${report.ports.org}`;

    await assertion('BOOT-2', 'boot', 'GET /org/v1/health answers 200 and reports ten LOW-6 categories', async () => {
      const res = await httpCall({ step: 'health', url: `${orgBase}/org/v1/health` });
      if (res.status !== 200) throw new Error(`expected 200, got ${res.status}: ${jsonSnippet(res.text, 200)}`);
      if (res.json?.categories !== 10) throw new Error(`health.categories should be 10 (LOW-6 §3), got ${jsonSnippet(res.json?.categories)}`);
      if (res.json?.org_key_id !== ORG_KEY_ID) throw new Error(`health.org_key_id should be ${ORG_KEY_ID}, got ${jsonSnippet(res.json?.org_key_id)}`);
      return `service=${res.json.service} api_version=${res.json.api_version} categories=${res.json.categories}`;
    });

    // ---- 2. desk account + device enrollment (the phone half) ------------------------------
    const deskUser = 'rehearsal-organizer';
    const deskPassword = `rehearsal-pass-${crypto.randomBytes(6).toString('hex')}`;

    await assertion('SEED-AUTH-1', 'auth', 'a lead session can provision a scoped organizer account (POST /org/v1/users)', async () => {
      const res = await httpCall({
        step: 'provision-organizer',
        method: 'POST',
        url: `${orgBase}/org/v1/users`,
        token: deskBootstrapToken,
        body: { username: deskUser, password: deskPassword, role: 'organizer' },
      });
      if (res.status !== 204) throw new Error(`expected 204, got ${res.status}: ${jsonSnippet(res.text, 200)}`);
      return `user ${deskUser} (role organizer) provisioned with the bootstrap lead token`;
    });

    // ---- enrollment contract: never hardcode the preimage --------------------------------
    // Two independent sources, compared instead of guessed:
    //   (a) the server's own exported helper enrollSignedBytes(ts, pubkey) — by definition the
    //       exact bytes it will verify — plus ORG_CONSTANTS.enrollDomain;
    //   (b) the pinned doc, docs/ops/ORGANIZER-PLATFORM.md §5.0 "POST /device/v1/enroll".
    // If the two disagree that IS the finding, so the rehearsal reports both layouts and keeps
    // going with the shape the server actually accepts (recorded, never silent).
    const probeTs = Math.floor(nowMs() / 1000);
    const probePkHex = '11'.repeat(32);
    const probePk = fromHex(probePkHex);
    const serverDomain = serverModule.ORG_CONSTANTS?.enrollDomain ?? null;
    // Two lineages of this helper exist on origin: ba73a3d exports enrollTimedSignedBytes(ts,pk) and
    // enrollContractSignedBytes(pk) plus a 2-arity enrollSignedBytes overload, while the older
    // feat/org-reports-state-status lineage exports only enrollSignedBytes(pk). Ask the module what it
    // has instead of assuming an arity, so one rehearsal runs against both.
    const enrollHelpers = {
      timed: typeof serverModule.enrollTimedSignedBytes === 'function'
        ? (ts, pk) => serverModule.enrollTimedSignedBytes(ts, pk)
        : (typeof serverModule.enrollSignedBytes === 'function' && serverModule.enrollSignedBytes.length >= 2
          ? (ts, pk) => serverModule.enrollSignedBytes(ts, pk)
          : null),
      contract: typeof serverModule.enrollContractSignedBytes === 'function'
        ? (pk) => serverModule.enrollContractSignedBytes(pk)
        : (typeof serverModule.enrollSignedBytes === 'function' && serverModule.enrollSignedBytes.length === 1
          ? (pk) => serverModule.enrollSignedBytes(pk)
          : null),
    };
    let serverPreimage = null;
    let serverPreimageForm = null;
    if (enrollHelpers.timed) {
      serverPreimage = enrollHelpers.timed(probeTs, probePkHex);
      serverPreimageForm = 'timed';
    } else if (enrollHelpers.contract) {
      serverPreimage = enrollHelpers.contract(probePkHex);
      serverPreimageForm = 'contract';
    }
    const serverGap = serverPreimage ? serverPreimage.length - (serverDomain ? serverDomain.length : 0) - 32 : null;
    const serverHasTs = serverGap !== null && serverGap === 4;
    const bridgePreimage = enrollHelpers.timed && enrollHelpers.contract ? enrollHelpers.contract(probePkHex) : null;
    report.sources.spec_doc = docInfo;

    const enrollLayouts = {
      doc: docEnroll
        ? `${docEnroll.domain ? `"${docEnroll.domain}"` : '(domain not found in the doc)'}${docEnroll.hasTimestamp ? ' || ts(uint32 BE)' : ''} || pubkey(32), ${docEnroll.domain ? docEnroll.domain.length + 32 + (docEnroll.hasTimestamp ? 4 : 0) : '?'} bytes, ${docEnroll.hasTimestamp ? 'timestamp in the preimage' : 'no timestamp'}`
        : 'no pinned doc found',
      server: serverPreimage
        ? `${serverDomain ? `"${serverDomain}"` : '(domain not exported)'}${serverHasTs ? ' || ts(uint32 BE)' : serverGap === 0 ? '' : ` || ${serverGap} unexpected byte(s)`} || pubkey(32), ${serverPreimage.length} bytes, skew ±${serverModule.ORG_CONSTANTS?.enrollSkewSec ?? '?'} s, primary form = ${serverPreimageForm}${bridgePreimage ? `, plus a ${bridgePreimage.length}-byte bridge accepting pre-rollout clients` : ''}`
        : 'the server exports no enroll preimage builder (looked for enrollTimedSignedBytes / enrollContractSignedBytes / enrollSignedBytes)',
    };
    report.enroll_layouts = enrollLayouts;

    /** One line per doc source: does it agree with the server's bytes? */
    const docVerdicts = parsedDocs.map((src) => {
      const problems = [];
      if (serverDomain && src.parsed.domain !== serverDomain) problems.push(`domain "${src.parsed.domain}" != server "${serverDomain}"`);
      if (src.parsed.hasTimestamp !== serverHasTs) problems.push(src.parsed.hasTimestamp ? 'signs a ts, the server does not' : 'signs no ts, the server does');
      if (src.parsed.inconsistent) problems.push(`the doc declares ${src.parsed.declaredBytes} bytes but its own expression implies ${src.parsed.impliedBytes}`);
      const where = `${src.label}${src.commit ? ` @ ${src.commit.slice(0, 7)}` : ''}${src.dirty ? ' (DIRTY working copy)' : ''}`;
      return { where, problems, parsed: src.parsed };
    });
    report.enroll_doc_sources = docVerdicts;

    await assertion('SEED-1', 'mobile', 'every readable copy of the pinned enroll contract agrees with the server on the preimage bytes', async () => {
      if (!docVerdicts.length) {
        throw skip(`no readable copy of docs/ops/ORGANIZER-PLATFORM.md (looked at ${docCandidates.join(', ')}); pass --spec-doc=<path>. SERVER layout: ${enrollLayouts.server}`);
      }
      if (!serverPreimage) throw new Error(`the server exports no enroll preimage builder, so its bytes cannot be read: ${enrollLayouts.server}`);
      if (serverPreimageForm !== 'timed') {
        throw new Error(`the server's PRIMARY enroll preimage is the ${serverPreimageForm} form, not the RULED timed one — the documented client would be the fallback: ${enrollLayouts.server}`);
      }
      if (!serverPreimage.subarray(serverPreimage.length - 32).equals(probePk)) {
        throw new Error(`the server preimage does not end with the install public key (${enrollLayouts.server})`);
      }
      const disagreeing = docVerdicts.filter((v) => v.problems.length);
      const summary = docVerdicts.map((v) => `${v.where}: ${v.problems.length ? v.problems.join(', ') : `AGREES (${v.parsed.domain}${v.parsed.hasTimestamp ? ' || ts' : ''} || pubkey, ${v.parsed.domain.length + 32 + (v.parsed.hasTimestamp ? 4 : 0)} bytes)`}`).join(' | ');
      if (disagreeing.length) {
        throw new Error(`${disagreeing.length} of ${docVerdicts.length} doc cop${docVerdicts.length === 1 ? 'y' : 'ies'} disagree with the server. SERVER: ${enrollLayouts.server}. DOC: ${summary}`);
      }
      return `${docVerdicts.length} doc copy(ies) agree with the server: ${summary}`;
    });

    /** Enroll one install key. Tries the documented shape, falls back to the server's, records both. */
    const devices = [];
    async function enrollDevice(label) {
      const seedHex = crypto.randomBytes(32).toString('hex');
      const { publicKey } = keyFromSeed(seedHex);
      const pkHex = hex(publicKey);
      const ts = Math.floor(nowMs() / 1000);

      // (a) the documented shape, built from the doc's own domain string
      let docAttempt = null;
      if (docEnroll?.domain) {
        const domainBytes = Buffer.from(docEnroll.domain, 'ascii');
        const docPreimage = docEnroll.hasTimestamp
          ? Buffer.concat([domainBytes, (() => { const b = Buffer.alloc(4); b.writeUInt32BE(ts >>> 0, 0); return b; })(), publicKey])
          : Buffer.concat([domainBytes, publicKey]);
        const body = { install_pubkey: pkHex, sig: hex(ed25519Sign(seedHex, docPreimage)) };
        if (docEnroll.hasTimestamp) body.ts = ts;
        const res = await httpCall({ step: `enroll-${label}-doc`, method: 'POST', url: `${orgBase}/device/v1/enroll`, body });
        docAttempt = { preimageBytes: docPreimage.length, status: res.status, body: res.json };
      }

      // (b) the server's shape, derived from its own helper (no string in this file)
      const serverPreimageFresh = enrollHelpers.timed
        ? enrollHelpers.timed(ts, pkHex)
        : (enrollHelpers.contract ? enrollHelpers.contract(pkHex) : null);
      let serverAttempt = null;
      if (serverPreimageFresh) {
        const body = { install_pubkey: pkHex, sig: hex(ed25519Sign(seedHex, serverPreimageFresh)) };
        // `ts` belongs in the body only when the preimage this server verifies carries one.
        if (serverHasTs) body.ts = ts;
        const res = await httpCall({ step: `enroll-${label}-server`, method: 'POST', url: `${orgBase}/device/v1/enroll`, body });
        serverAttempt = { preimageBytes: serverPreimageFresh.length, status: res.status, body: res.json };
      }

      const device = {
        label,
        seedHex,
        pkHex,
        srcId: hex(srcIdFor(publicKey)),
        docAttempt,
        serverAttempt,
        bearer: null,
        bearerKind: null,
        docEnrollAccepted: docAttempt?.status === 201 || docAttempt?.status === 200,
      };

      // The documented identity: the install pubkey IS the bearer. Test it, do not assume it.
      const asPubkey = await httpCall({
        step: `enroll-${label}-bearer-pubkey`,
        url: `${orgBase}/device/v1/reports/active`,
        token: pkHex,
      });
      device.pubkeyBearerStatus = asPubkey.status;
      if (asPubkey.status === 200) {
        device.bearer = pkHex;
        device.bearerKind = 'install-pubkey (documented)';
      } else {
        const issued = docAttempt?.body?.token ?? serverAttempt?.body?.token;
        if (typeof issued === 'string' && issued) {
          device.bearer = issued;
          device.bearerKind = 'opaque server token (server-current)';
        }
      }
      devices.push(device);
      return device;
    }

    const enrolled = [];
    for (const label of ['A', 'B', 'C', 'D']) enrolled.push(await enrollDevice(label));

    await assertion('SEED-2', 'mobile', 'enroll honors the documented contract end to end: documented preimage accepted, install pubkey is the bearer', async () => {
      if (!docEnroll?.domain) throw skip(`no pinned doc to test against (${docInfo.path || 'not found'})`);
      const dev = enrolled[0];
      const problems = [];
      if (!dev.docEnrollAccepted) {
        problems.push(`the documented preimage (${dev.docAttempt?.preimageBytes} bytes) got ${dev.docAttempt?.status} ${jsonSnippet(dev.docAttempt?.body, 160)}`);
      }
      if (dev.pubkeyBearerStatus !== 200) {
        problems.push(`Authorization: Bearer <install_pubkey> got ${dev.pubkeyBearerStatus} on GET /device/v1/reports/active, so the documented bearer is not honored`);
      }
      if (dev.docEnrollAccepted && dev.docAttempt?.body && dev.docAttempt.body.token) {
        problems.push(`the 201 minted an opaque token (${String(dev.docAttempt.body.token).slice(0, 8)}…) although the documented answer is {"enrolled":true,"install_pubkey":…}`);
      }
      if (problems.length) {
        throw new Error(`${problems.join('; ')}. DOC: ${enrollLayouts.doc}. SERVER: ${enrollLayouts.server}. The server's own shape answered ${dev.serverAttempt?.status}.`);
      }
      return `documented preimage accepted (${dev.docAttempt?.preimageBytes} B, from ${docEnrollSource}), install pubkey works as the bearer, no token minted`;
    });

    await assertion('SEED-3', 'mobile', 'a device bearer can POST /device/v1/frames (whichever bearer this server honors)', async () => {
      const dev = enrolled[0];
      if (!dev.bearer) {
        throw new Error(`no usable bearer: documented pubkey bearer got ${dev.pubkeyBearerStatus}, documented enroll ${dev.docAttempt?.status}, server-shape enroll ${dev.serverAttempt?.status}`);
      }
      if (dev.bearerKind !== 'install-pubkey (documented)') {
        return `FALLBACK bearer = ${dev.bearerKind}; the documented one is not honored yet (pubkey bearer ${dev.pubkeyBearerStatus})`;
      }
      return `bearer = ${dev.bearerKind}`;
    });

    if (enrolled.some((d) => !d.bearer)) {
      throw new Error('no device could enroll, so /device/v1 could not be seeded and the desk would have nothing to show');
    }

    /** Post one LOW-6 frame as a device, and log the exchange. */
    async function postFrame(device, frameHex, step) {
      const res = await httpCall({
        step,
        method: 'POST',
        url: `${orgBase}/device/v1/frames`,
        token: device.bearer,
        body: { frame: frameHex },
      });
      return res;
    }

    let seq = 0;
    const msgId = () => crypto.createHash('sha256').update(`e2e-${seq += 1}-${crypto.randomBytes(4).toString('hex')}`).digest().subarray(0, 8).toString('hex');

    // R1: category 1 (medical, threshold 3) — stays ACTIVE (2 yes, one short of the threshold).
    // R2: category 4 (fire_smoke, threshold 3) — reaches the threshold exactly (3 yes).
    const reportDefs = [
      { key: 'R1', category: 1, label: 'medical, one vote short of threshold' },
      { key: 'R2', category: 4, label: 'fire/smoke, threshold reached exactly' },
    ];
    const seeded = {};

    for (const def of reportDefs) {
      const reporter = enrolled[def.key === 'R1' ? 0 : 0];
      const id = msgId();
      const createdAt = Math.floor(nowMs() / 1000);
      // core/reports builds the bytes; hex() is the wire spelling.
      const frameHex = hex(buildReportFrame({
        seedHex: reporter.seedHex,
        msgIdHex: id,
        createdAt,
        category: def.category,
        lat: VENUE_LAT + (def.key === 'R2' ? 0.0004 : 0),
        lon: VENUE_LON,
      }));
      const res = await postFrame(reporter, frameHex, `report-${def.key}`);
      seeded[def.key] = { id, category: def.category, frameHex, res, votes: [] };
      await assertion(`SEED-REPORT-${def.key}`, 'seed', `POST /device/v1/frames accepts a real LOW-6 REPORT frame for ${def.label} and echoes msg_id`, async () => {
        if (res.status !== 200) throw new Error(`expected 200, got ${res.status}: ${jsonSnippet(res.text, 300)}`);
        if (res.json?.accepted !== true) throw new Error(`accepted should be true, got ${jsonSnippet(res.json)}`);
        if (res.json?.msg_id !== id) throw new Error(`msg_id echo mismatch: sent ${id}, got ${jsonSnippet(res.json?.msg_id)}`);
        if (res.json?.duplicate !== false) throw new Error(`a first submission must not be reported as duplicate, got ${jsonSnippet(res.json)}`);
        return `msg_id ${id} echoed, category ${def.category}, frame ${frameHex.length / 2} bytes`;
      });
    }

    // Votes: R1 gets 2 yes from B and C (still below 3); R2 gets 3 yes from B, C, D.
    const voteSpec = [
      { report: 'R1', voters: [1, 2] },
      { report: 'R2', voters: [1, 2, 3] },
    ];
    for (const spec of voteSpec) {
      for (const voterIndex of spec.voters) {
        const voter = enrolled[voterIndex];
        const target = seeded[spec.report];
        const ttlSec = 600;
        const frameHex = hex(buildVoteFrame({
          seedHex: voter.seedHex,
          msgIdHex: msgId(),
          createdAt: Math.floor(nowMs() / 1000),
          ttlSec,
          reportIdHex: target.id,
          yes: true,
        }));
        const res = await postFrame(voter, frameHex, `vote-${spec.report}-${voter.label}`);
        target.votes.push({ voter: voter.label, status: res.status, body: res.json });
      }
    }

    await assertion('SEED-VOTE-1', 'seed', 'votes are counted once per device and the tally reaches the threshold exactly', async () => {
      const r1 = seeded.R1;
      const r2 = seeded.R2;
      const bad = [...r1.votes, ...r2.votes].filter((v) => v.status !== 200);
      if (bad.length) throw new Error(`a vote was rejected: ${jsonSnippet(bad[0], 300)}`);
      const r1Last = r1.votes.at(-1)?.body;
      const r2Last = r2.votes.at(-1)?.body;
      if (r1Last?.yes !== 2 || r1Last?.status !== 'active') {
        throw new Error(`R1 should sit at yes=2, status=active (threshold ${LOW6_THRESHOLDS[1]}): ${jsonSnippet(r1Last)}`);
      }
      if (r2Last?.yes !== 3 || r2Last?.status !== 'escalated') {
        throw new Error(`R2 should be escalated at exactly yes=3 (threshold ${LOW6_THRESHOLDS[4]}): ${jsonSnippet(r2Last)}`);
      }
      return `R1 yes=2 active (threshold ${LOW6_THRESHOLDS[1]}), R2 yes=3 escalated (threshold ${LOW6_THRESHOLDS[4]})`;
    });

    // ---- 3. serve the desk -----------------------------------------------------------------
    staticServer = await startStaticServer(webWorktree);
    report.ports.desk = staticServer.port;
    const deskUrl = `http://127.0.0.1:${staticServer.port}/organizer-web/index.html?api=${encodeURIComponent(orgBase)}`;

    await assertion('BOOT-3', 'boot', 'the desk worktree serves organizer-web/index.html over HTTP', async () => {
      const res = await httpCall({ step: 'desk-static', url: deskUrl });
      if (res.status !== 200) throw new Error(`static server returned ${res.status}`);
      if (!/id="login-form"/.test(res.text)) throw new Error('the served index.html does not contain the login form');
      return `${deskUrl} (${res.text.length} bytes)`;
    });

    // ---- 4. drive Chromium -----------------------------------------------------------------
    chrome = await launchChrome({ binary: chromeBinary, userDataDir, headed: args.headed });
    cdp = await connectCdp(chrome.wsUrl);
    const page = await openPage(cdp);
    report.browser = await evaluate(page, 'navigator.userAgent');

    // Capture the browser's own HTTP exchange — this is the "on the wire" evidence.
    const inFlight = new Map();
    cdp.on((msg) => {
      if (msg.sessionId !== page.sessionId) return;
      const params = msg.params || {};
      if (msg.method === 'Network.requestWillBeSent') {
        const req = params.request || {};
        if (!String(req.url).startsWith(orgBase)) return;
        inFlight.set(params.requestId, {
          step: 'browser',
          origin: 'browser',
          method: req.method,
          url: req.url,
          at: nowMs(),
          requestBody: req.postData ? req.postData.slice(0, 2000) : null,
          requestHeaders: req.headers,
        });
      }
      if (msg.method === 'Network.responseReceived') {
        const entry = inFlight.get(params.requestId);
        if (!entry) return;
        entry.status = params.response?.status;
        entry.responseHeaders = params.response?.headers;
        inFlight.delete(params.requestId);
        exchange.push(entry);
        void page.send('Network.getResponseBody', { requestId: params.requestId })
          .then((body) => {
            const text = body?.base64Encoded ? Buffer.from(body.body, 'base64').toString('utf8') : body?.body ?? '';
            entry.responseBody = text.length > 4000 ? `${text.slice(0, 4000)}…` : text;
          })
          .catch(() => { /* body may be gone */ });
      }
      if (msg.method === 'Network.loadingFailed' && inFlight.has(params.requestId)) {
        const entry = inFlight.get(params.requestId);
        entry.error = `${params.errorText} (${params.blockedReason || params.corsErrorStatus?.corsError || 'no cors detail'})`;
        inFlight.delete(params.requestId);
        exchange.push(entry);
      }
      if (msg.method === 'Runtime.consoleAPICalled') {
        consoleLines.push({
          type: params.type,
          text: (params.args || []).map((a) => a.value ?? a.description ?? a.type).join(' ').slice(0, 500),
        });
      }
      if (msg.method === 'Runtime.exceptionThrown') {
        consoleLines.push({ type: 'exception', text: String(params.exceptionDetails?.exception?.description || params.exceptionDetails?.text).slice(0, 800) });
      }
      if (msg.method === 'Log.entryAdded') {
        consoleLines.push({ type: params.entry?.level, text: `${params.entry?.text} ${params.entry?.url || ''}`.slice(0, 500) });
      }
    });

    const browserCalls = (predicate) => exchange.filter((e) => e.origin === 'browser' && predicate(e));

    await assertion('UI-1', 'ui', 'the desk boots with the login form and shows the API base it was told to use', async () => {
      await page.send('Page.navigate', { url: deskUrl });
      await waitFor(page, 'document.readyState === "complete"', { timeoutMs: 20000, label: 'page load' });
      await waitFor(page, '!!document.querySelector("#login-form") && !document.querySelector("#login-view").hidden', {
        timeoutMs: 15000,
        label: 'login view visible',
      });
      const apiBaseText = await evaluate(page, 'document.querySelector("#api-base").textContent');
      if (!apiBaseText.includes(orgBase)) {
        throw new Error(`the desk did not adopt the api override: "#api-base" reads "${apiBaseText}", expected it to contain ${orgBase}`);
      }
      return `#api-base = ${apiBaseText}`;
    });

    await screenshot(page, outDir, '01-login.png').then((f) => report.screenshots.push(path.basename(f)));

    let deskSession = null;
    await assertion('AUTH-1', 'auth', 'a scoped organizer sign-in gets a session token from the real server', async () => {
      await evaluate(page, `(() => {
        document.querySelector('#login-user').value = ${JSON.stringify(deskUser)};
        document.querySelector('#login-pass').value = ${JSON.stringify(deskPassword)};
        document.querySelector('#remember-tab').checked = true;
        document.querySelector('#login-form').requestSubmit();
        return true;
      })()`);
      await waitFor(page, '!document.querySelector("#desk-view").hidden', { timeoutMs: 25000, label: 'desk view after sign-in' });
      const role = await evaluate(page, `document.querySelector('#role-chip').textContent`);
      const stored = await evaluate(page, `sessionStorage.getItem('linkup-org-desk-session') || ''`);
      try {
        deskSession = JSON.parse(stored);
      } catch {
        deskSession = null;
      }
      const login = browserCalls((e) => e.url.includes('/org/v1/session') && e.method === 'POST');
      if (!login.length) throw new Error('the desk never posted to /org/v1/session');
      if (login[0].status !== 200) throw new Error(`POST /org/v1/session answered ${login[0].status}: ${jsonSnippet(login[0].responseBody, 300)}`);
      if (!deskSession?.token) throw new Error('no session token in sessionStorage after sign-in');
      return `POST /org/v1/session 200, role chip "${role.trim()}", token kept in sessionStorage`;
    });

    await screenshot(page, outDir, '02-desk-signed-in.png').then((f) => report.screenshots.push(path.basename(f)));

    await assertion('UI-2', 'ui', 'the seeded reports appear in the desk list', async () => {
      await waitFor(page, 'document.querySelectorAll("#report-list .report-card").length >= 2', {
        timeoutMs: 25000,
        label: 'two report cards',
      });
      const cards = await evaluate(page, `[...document.querySelectorAll('#report-list .report-card')].map((c) => ({
        id: c.dataset.id, status: c.dataset.status,
        text: c.innerText.replace(/\\s+/g, ' ').trim().slice(0, 200),
      }))`);
      const ids = cards.map((c) => c.id);
      for (const key of ['R1', 'R2']) {
        if (!ids.includes(seeded[key].id)) throw new Error(`report ${key} (${seeded[key].id}) is missing from the list; saw ${jsonSnippet(ids)}`);
      }
      const reportsCall = browserCalls((e) => e.method === 'GET' && /\/org\/v1\/reports(\?|$)/.test(e.url));
      if (!reportsCall.length) throw new Error('the desk never called GET /org/v1/reports');
      if (reportsCall.at(-1).status !== 200) throw new Error(`GET /org/v1/reports answered ${reportsCall.at(-1).status}`);
      return `${cards.length} cards: ${cards.map((c) => `${c.id} [${c.status}]`).join(', ')}`;
    });


    await assertion('UI-2b', 'ui', "the desk renders the lifecycle from `state` (§6.3 'Desk lifecycle rendering [RULED]')", async () => {
      // ORGANIZER-PLATFORM §6.3 item 5 + "Desk lifecycle rendering [RULED]" (doc 011b7f4): a card
      // carries BOTH the workflow chip (from `status`) and the lifecycle badge (from `state`), read
      // with a state-or-status fallback; `escalated` and `expired` each get their own presentation,
      // neither may be normalised to "New"; and the Escalated counter comes from `counts.escalated`,
      // never recomputed from the page of rows. The document calls rendering only one of them
      // "exactly the bug this section exists to prevent ... a defect, not a wording preference".
      const listCall = browserCalls((e) => e.method === 'GET' && /\/org\/v1\/reports(\?|$)/.test(e.url) && e.responseBody).at(-1);
      if (!listCall) throw new Error('no captured GET /org/v1/reports response to read the lifecycle from');
      let body = null;
      try {
        body = JSON.parse(listCall.responseBody);
      } catch {
        throw new Error(`GET /org/v1/reports did not return JSON: ${jsonSnippet(listCall.responseBody, 160)}`);
      }
      const rows = Array.isArray(body?.reports) ? body.reports : [];
      if (!rows.length) throw new Error('the desk received no reports');
      // state-or-status fallback, exactly as §6.3 pins it for servers that pre-date the split.
      const lifecycle = new Map(rows.map((row) => [String(row.id ?? row.report_id), String(row.state ?? row.status ?? '')]));
      const countsEscalated = Number(body?.counts?.escalated);
      const rendered = await evaluate(page, `[...document.querySelectorAll('#report-list .report-card')].map((card) => ({
        id: card.dataset.id,
        deskStatus: card.dataset.status,
        saysEscalated: /escalated/i.test(card.innerText),
        text: card.innerText.replace(/\\s+/g, ' ').trim().slice(0, 160),
      }))`);
      const mismatched = [];
      for (const card of rendered) {
        const state = lifecycle.get(String(card.id));
        if (!state) continue;
        if (state === 'escalated' && !card.saysEscalated) {
          mismatched.push(`${card.id}: wire state "escalated", desk shows "${card.deskStatus}" (${card.text})`);
        }
        if (state !== 'escalated' && card.saysEscalated) {
          mismatched.push(`${card.id}: wire state "${state}", desk claims "Escalated" (${card.text})`);
        }
      }
      // The desk's own counter must agree with the server's, or the summary strip lies.
      const deskRow = await evaluate(page, `(() => {
        const cells = [...document.querySelectorAll('#summary .metric')].map((m) => m.innerText.replace(/\\s+/g, ' ').trim());
        const hit = cells.find((t) => /escalated/i.test(t));
        return { cells, escalated: hit ? Number((hit.match(/^(\\d+)/) || [])[1]) : null };
      })()`);
      const problems = [...mismatched];
      if (Number.isFinite(countsEscalated) && deskRow.escalated !== null && deskRow.escalated !== countsEscalated) {
        problems.push(`counts disagree: server counts.escalated=${countsEscalated}, desk summary shows ${deskRow.escalated}`);
      }
      if (problems.length) {
        throw new Error(`ORGANIZER-PLATFORM §6.3 ("Desk lifecycle rendering [RULED]") violation: ${problems.join(' | ')}. Server rows: ${jsonSnippet(rows.map((r) => ({ id: r.id ?? r.report_id, state: r.state, status: r.status, yes: r.yes, threshold: r.threshold })), 400)}`);
      }
      return `${rows.length} rows: lifecycle ${jsonSnippet([...lifecycle.entries()])}, counts.escalated=${countsEscalated} matches the desk summary, no report claims a state it is not in`;
    });

    await screenshot(page, outDir, '03-report-list.png').then((f) => report.screenshots.push(path.basename(f)));

    let detailActions = [];
    await assertion('UI-3', 'ui', 'opening a report shows the detail panel with its status actions', async () => {
      await evaluate(page, `document.querySelector('#report-list .report-card[data-id="${seeded.R1.id}"]').click(), true`);
      await waitFor(page, '!document.querySelector("#report-detail").hidden', { timeoutMs: 10000, label: 'detail panel' });
      detailActions = await evaluate(page, `[...document.querySelectorAll('#report-detail [data-action]')].map((b) => b.dataset.action)`);
      const text = await evaluate(page, 'document.querySelector("#report-detail").innerText.replace(/\\s+/g," ").slice(0,300)');
      if (!detailActions.length) throw new Error(`the detail panel offers no actions at all: "${text}"`);
      return `actions = [${detailActions.join(', ')}]`;
    });

    await screenshot(page, outDir, '04-report-detail.png').then((f) => report.screenshots.push(path.basename(f)));

    await assertion('UI-4', 'ui', 'the desk offers a Resolve action for an active LOW-6 report', async () => {
      if (detailActions.includes('resolved')) return `actions = [${detailActions.join(', ')}]`;
      throw new Error(`an active report (wire status "active") offers only [${detailActions.join(', ')}]; "resolved" is reachable only from the desk's own "ack" state, which it never enters because the wire maps escalated -> new. There is no path in the UI that emits a RESOLVE frame.`);
    });

    // The desk's own Resolve button is the actor here: whatever frame the wire ends up carrying
    // must be produced by the browser driving the product, not by this script.
    let resolution = null;
    let resolutionOrigin = null;
    await assertion('UI-5', 'ui', 'the desk Resolve button writes {status:"resolved"} and never an invented status (no "ack")', async () => {
      const resolveAction = detailActions.includes('resolved') ? 'resolved' : detailActions[0];
      await evaluate(page, `document.querySelector('#report-detail [data-action="${resolveAction}"]').click(), true`);
      await waitFor(page, `(() => { const s = document.querySelector('#detail-status'); return s && /Saved as|failed|rejected|error/i.test(s.textContent); })()`, {
        timeoutMs: 15000,
        label: 'detail status after clicking the desk action',
      });
      const statusText = await evaluate(page, 'document.querySelector("#detail-status")?.textContent ?? ""');
      const patch = browserCalls((e) => e.url.includes(`/org/v1/reports/${seeded.R1.id}`) && e.method === 'PATCH').at(-1);
      if (!patch) throw new Error(`the desk sent no PATCH for the ${resolveAction} action (status line: "${statusText}")`);
      if (patch.status !== 200) {
        throw new Error(`desk PATCH ${patch.requestBody} -> ${patch.status} ${jsonSnippet(patch.responseBody, 200)}; desk status line: "${statusText}"`);
      }
      let sent = null;
      try {
        sent = JSON.parse(patch.requestBody);
      } catch {
        sent = null;
      }
      if (sent?.status !== resolveAction) {
        throw new Error(`the desk offered "${resolveAction}" but sent ${jsonSnippet(patch.requestBody, 120)}`);
      }
      // The 2b3001de regression: no PATCH in the whole run may carry the status the server refuses.
      const acks = exchange.filter((e) => e.method === 'PATCH' && /\/org\/v1\/reports\//.test(e.url) && /"status"\s*:\s*"ack"/.test(String(e.requestBody || '')));
      if (acks.length) throw new Error(`${acks.length} PATCH(es) still send status "ack", which the server answers 400 invalid_status: ${jsonSnippet(acks[0].requestBody, 120)}`);
      try {
        resolution = JSON.parse(patch.responseBody);
      } catch {
        resolution = null;
      }
      resolutionOrigin = 'the desk Resolve button (browser)';
      if (!resolution?.resolution_frame_hex) throw new Error(`the 200 response carries no resolution_frame_hex: ${jsonSnippet(patch.responseBody, 200)}`);
      return `desk PATCH ${patch.requestBody} -> 200, resolution_frame_hex ${resolution.resolution_frame_hex.length / 2} bytes, no "ack" PATCH anywhere in the run`;
    });

    await assertion('WIRE-1', 'wire', 'a RESOLVE frame reaches the desk client (the desk button, or the contract path when the UI cannot)', async () => {
      if (resolution?.resolution_frame_hex) {
        return `${resolutionOrigin}: resolution_frame_hex ${resolution.resolution_frame_hex.length / 2} bytes, emitted=${resolution.emitted}`;
      }
      // Fallback: no button produced a frame, so drive the documented route from the page with the
      // desk's own session token. This keeps WIRE-2/WIRE-3 evaluable while UI-4/UI-5 report why.
      if (!deskSession?.token) throw new Error('no desk token available to drive the contract path from the page');
      const result = await evaluate(page, `(async () => {
        const res = await fetch(${JSON.stringify(`${orgBase}/org/v1/reports/${seeded.R1.id}`)}, {
          method: 'PATCH',
          credentials: 'omit',
          mode: 'cors',
          headers: { 'content-type': 'application/json', authorization: 'Bearer ' + ${JSON.stringify(deskSession.token)} },
          body: JSON.stringify({ status: 'resolved' }),
        });
        const text = await res.text();
        const headers = {};
        res.headers.forEach((value, key) => { headers[key] = value; });
        return { status: res.status, body: text.slice(0, 4000), headers };
      })()`);
      exchange.push({
        step: 'browser-resolve-contract-path',
        // 'browser-page' = issued from the page by this script; its headers are CORS-filtered, so
        // it is kept out of the header-level assertions that rely on CDP's view of the wire.
        origin: 'browser-page',
        method: 'PATCH',
        url: `${orgBase}/org/v1/reports/${seeded.R1.id}`,
        requestBody: '{"status":"resolved"}',
        status: result.status,
        responseHeaders: result.headers || {},
        responseBody: result.body.slice(0, 4000),
        at: nowMs(),
        note: 'FALLBACK: issued from the desk page because no desk control produced a frame',
      });
      if (result.status !== 200) throw new Error(`expected 200, got ${result.status}: ${jsonSnippet(result.body, 300)}`);
      try {
        resolution = JSON.parse(result.body);
      } catch {
        resolution = null;
      }
      resolutionOrigin = 'FALLBACK contract path (no desk control produced a frame)';
      if (!resolution?.resolution_frame_hex) throw new Error(`the response carries no resolution_frame_hex: ${jsonSnippet(result.body, 300)}`);
      return `${resolutionOrigin}: 200, resolution_frame_hex ${resolution.resolution_frame_hex.length / 2} bytes, emitted=${resolution.emitted}`;
    });

    await assertion('WIRE-2', 'wire', 'the RESOLVE frame verifies against the org public key and names the resolved report', async () => {
      if (!resolution?.resolution_frame_hex) throw skip('WIRE-1 produced no frame');
      const decoded = decodeFrame(resolution.resolution_frame_hex, orgKeys);
      if (!decoded?.ok) throw new Error(`decodeFrame rejected the organizer's own resolve frame: ${decoded?.reason}`);
      if (decoded.kind !== 'resolve') throw new Error(`frame kind is ${decoded.kind}, expected resolve`);
      if (decoded.reportId !== seeded.R1.id) throw new Error(`frame names report ${decoded.reportId}, expected ${seeded.R1.id}`);
      if (hex(srcIdFor(fromHex(SPEC_TEST_PK_HEX))) !== decoded.srcId) throw new Error(`src_id ${decoded.srcId} is not SHA-256(org_pk)[0..8]`);
      return `produced by ${resolutionOrigin}: kind=resolve report_id=${decoded.reportId} src_id=${decoded.srcId} ttl=${decoded.ttlSec}s`;
    });

    await assertion('WIRE-3', 'wire', 'the resolved report is still carried in GET /device/v1/reports/active frames[] so a phone can close it', async () => {
      if (!resolution?.resolution_frame_hex) throw skip('WIRE-1 produced no frame');
      const res = await httpCall({
        step: 'device-active-after-resolve',
        url: `${orgBase}/device/v1/reports/active`,
        token: enrolled[0].bearer,
      });
      if (res.status !== 200) throw new Error(`expected 200, got ${res.status}`);
      const frames = Array.isArray(res.json?.frames) ? res.json.frames : null;
      if (!frames) throw new Error('the body has no frames[] array (LOW-6 §6 shape)');
      if (!frames.includes(resolution.resolution_frame_hex)) {
        throw new Error(`the signed RESOLVE frame is not in frames[] (${frames.length} frames present) — a phone can never learn the report was closed`);
      }
      const dto = (res.json.reports || []).find((r) => r.report_id === seeded.R1.id);
      if (dto && dto.status !== 'resolved') throw new Error(`reports[] still calls ${seeded.R1.id} "${dto.status}"`);
      return `frames[] carries the RESOLVE frame; ${res.json.reports.length} reports, server_time=${res.json.server_time}`;
    });

    await assertion('UI-6', 'ui', 'the desk state shows the report as Resolved after a poll', async () => {
      await evaluate(page, `(() => { const b = document.querySelector('#retry-button'); if (b) b.click(); return true; })()`);
      await waitFor(page, `!!document.querySelector('#report-list .report-card[data-id="${seeded.R1.id}"][data-status="resolved"]')`, {
        timeoutMs: 20000,
        label: `card ${seeded.R1.id} to render as resolved`,
      });
      const pill = await evaluate(page, `document.querySelector('#report-list .report-card[data-id="${seeded.R1.id}"] .status-pill')?.textContent ?? ''`);
      return `card status pill reads "${pill.trim()}"`;
    });

    await screenshot(page, outDir, '05-report-resolved.png').then((f) => report.screenshots.push(path.basename(f)));

    let announcement = null;
    await assertion('ANNOUNCE-1', 'announce', 'the desk composer posts an announcement and the server accepts it', async () => {
      const title = 'Water point near Main Stage is closed';
      const body = 'Crew are refilling it now. Use the north water point in the meantime.';
      await evaluate(page, `(() => {
        document.querySelector('#announcement-title').value = ${JSON.stringify(title)};
        document.querySelector('#announcement-title').dispatchEvent(new Event('input'));
        document.querySelector('#announcement-body').value = ${JSON.stringify(body)};
        document.querySelector('#announcement-body').dispatchEvent(new Event('input'));
        document.querySelector('#announcement-priority').value = '1';
        document.querySelector('#audience-all').checked = true;
        document.querySelector('#announcement-form').requestSubmit();
        return true;
      })()`);
      await waitFor(page, `(() => { const s = document.querySelector('#announce-status'); return s && /Sent|signature|could not/i.test(s.textContent); })()`, {
        timeoutMs: 25000,
        label: 'announcement status line',
      });
      const statusText = await evaluate(page, 'document.querySelector("#announce-status").textContent');
      const post = browserCalls((e) => e.url.includes('/org/v1/announcements') && e.method === 'POST').at(-1);
      if (!post) throw new Error(`the composer never posted to /org/v1/announcements (status line: "${statusText}")`);
      if (post.status !== 201 && post.status !== 200) {
        throw new Error(`POST /org/v1/announcements -> ${post.status} ${jsonSnippet(post.responseBody, 300)}; desk status line: "${statusText}"`);
      }
      try {
        announcement = JSON.parse(post.responseBody);
      } catch {
        announcement = null;
      }
      if (!announcement?.frame_hex) throw new Error(`the response has no frame_hex: ${jsonSnippet(post.responseBody, 300)}`);
      return `POST /org/v1/announcements -> ${post.status}, request ${jsonSnippet(post.requestBody, 200)}`;
    });

    await assertion('ANNOUNCE-2', 'announce', 'the published announcement is a signed BCAST frame that verifies against the org public key', async () => {
      if (!announcement?.frame_hex) throw skip('ANNOUNCE-1 produced no frame');
      const verified = verifyBcastFrame(announcement.frame_hex, orgKeys);
      if (!verified.ok) throw new Error(`frame does not verify: ${verified.reason}`);
      if (verified.srcId !== hex(srcIdOf(SPEC_TEST_PK_HEX))) throw new Error(`src_id ${verified.srcId} is not SHA-256(org_pk)[0..8]`);
      if (verified.kind !== 'alert') throw new Error(`kind is ${verified.kind}, the composed title+body should be an alert (0x01)`);
      const expectedText = 'Water point near Main Stage is closed';
      if (!verified.text.includes(expectedText)) throw new Error(`frame body does not carry the composed title: "${verified.text.slice(0, 120)}"`);
      if (announcement.signed_frame_b64) {
        const fromB64 = Buffer.from(announcement.signed_frame_b64, 'base64').toString('hex');
        if (fromB64 !== announcement.frame_hex) throw new Error('signed_frame_b64 and frame_hex disagree');
      }
      return `key_id=${verified.keyId} kind=${verified.kind} ttl=${verified.ttlSec}s src_id verified against SHA-256(org_pk)`;
    });

    await assertion('ANNOUNCE-3', 'announce', 'the desk renders the sent announcement with a verified signature state', async () => {
      if (!announcement?.frame_hex) throw skip('ANNOUNCE-1 produced no frame');
      await waitFor(page, 'document.querySelectorAll("#sent-list .sent-row").length >= 1', { timeoutMs: 15000, label: 'a sent row' });
      const rows = await evaluate(page, `[...document.querySelectorAll('#sent-list .sent-row')].map((r) => ({
        title: r.querySelector('.sent-title')?.textContent ?? '',
        sigState: r.querySelector('.sig-pill')?.dataset.state ?? '',
        sigLabel: r.querySelector('.sig-pill')?.textContent ?? '',
        text: r.innerText.replace(/\\s+/g, ' ').trim().slice(0, 240),
      }))`);
      const row = rows.find((r) => r.title.includes('Water point'));
      if (!row) throw new Error(`the sent list does not contain the announcement; rows: ${jsonSnippet(rows.map((r) => r.title))}`);
      if (row.sigState !== 'signed') throw new Error(`the desk shows signature state "${row.sigState}" ("${row.sigLabel}") for a frame that verifies: ${jsonSnippet(row.text, 240)}`);
      return `row "${row.title}" sig=${row.sigState} (${row.sigLabel})`;
    });

    await screenshot(page, outDir, '06-announcement-sent.png').then((f) => report.screenshots.push(path.basename(f)));

    await assertion('ANNOUNCE-4', 'announce', 'GET /org/v1/announcements returns the same signed frame for history', async () => {
      const res = await httpCall({ step: 'announcements-history', url: `${orgBase}/org/v1/announcements`, token: deskSession?.token || deskBootstrapToken });
      if (res.status !== 200) throw new Error(`expected 200, got ${res.status}`);
      const rows = Array.isArray(res.json?.announcements) ? res.json.announcements : null;
      if (!rows) throw new Error(`the body has no announcements[]: ${jsonSnippet(res.text, 200)}`);
      if (!rows.length) throw new Error('the published announcement is not in the history');
      const match = rows.find((r) => r.frame_hex === announcement?.frame_hex);
      if (!match) throw new Error(`the history does not return the frame the POST returned (${rows.length} rows)`);
      return `${rows.length} row(s), the same frame_hex as the POST, id ${match.id}`;
    });

    await assertion('HEAT-1', 'wire', 'GET /org/v1/heat proxies the HEAT-1 snapshot and verifies the upstream frame', async () => {
      const res = await httpCall({ step: 'heat-through-proxy', url: `${orgBase}/org/v1/heat`, token: deskSession?.token || deskBootstrapToken });
      if (res.status !== 200) throw new Error(`expected 200 from the proxied heat, got ${res.status}: ${jsonSnippet(res.text, 200)}`);
      if (res.json?.upstream_frame_verified !== true) throw new Error(`the org server could not verify the HEAT-1 frame: ${jsonSnippet(res.json?.upstream_decode_error ?? res.json, 200)}`);
      const zones = Array.isArray(res.json?.zones) ? res.json.zones : [];
      if (zones.length !== zoneCount) throw new Error(`expected ${zoneCount} zones from the frame levels, got ${zones.length}`);
      if (!heatStub.calls.length) throw new Error('the stub uplink was never called, so the proxy path is untested');
      return `${zones.length} zones, upstream_frame_verified=true, stub called ${heatStub.calls.length}x`;
    });

    await assertion('HEAT-2', 'ui', 'the desk renders the proxied crowd levels it just polled', async () => {
      await waitFor(page, 'document.querySelectorAll("#heat-grid > *").length > 0', { timeoutMs: 20000, label: 'heat rows in the desk' });
      const summary = await evaluate(page, 'document.querySelector("#heat-summary")?.textContent?.trim() ?? ""');
      const rows = await evaluate(page, 'document.querySelectorAll("#heat-grid > *").length');
      if (!summary) throw new Error('the heat summary is empty even though the proxy answered 200');
      const heatCall = exchange.filter((e) => e.origin === 'browser' && e.url.includes('/org/v1/heat') && e.status).at(-1);
      if (heatCall && heatCall.status !== 200) throw new Error(`the browser heat poll answered ${heatCall.status}`);
      return `summary "${summary}", ${rows} rendered level rows, last browser poll ${heatCall ? heatCall.status : 'n/a'}`;
    });

    // ---- 5. categories, severity, CORS -----------------------------------------------------
    await assertion('CATEGORY-1', 'category', 'the desk offers exactly the LOW-6 integer categories 0..9', async () => {
      const codes = await evaluate(page, `[...document.querySelectorAll('#category-filter option')].map((o) => o.value)`);
      const numeric = codes.map(Number).filter((n) => Number.isInteger(n));
      if (numeric.length !== 10) throw new Error(`expected 10 category options, got ${numeric.length}: ${jsonSnippet(codes)}`);
      for (const code of LOW6_CODES) {
        if (!numeric.includes(code)) throw new Error(`category code ${code} is missing from the desk: ${jsonSnippet(codes)}`);
      }
      const labels = await evaluate(page, `[...document.querySelectorAll('#category-filter option')].map((o) => o.textContent)`);
      const extra = numeric.filter((n) => n < 0 || n > 9);
      if (extra.length) throw new Error(`category codes outside 0..9 on the desk: ${jsonSnippet(extra)}`);
      return `options [${labels.join(' | ')}]`;
    });

    await assertion('CATEGORY-2', 'category', 'no report on the wire or in the DOM carries a severity', async () => {
      const dtoTexts = exchange
        .filter((e) => e.origin === 'browser' && e.url.includes('/org/v1/reports') && e.responseBody)
        .map((e) => e.responseBody);
      if (!dtoTexts.length) throw new Error('no captured /org/v1/reports response body to inspect');
      for (const text of dtoTexts) {
        if (/"severity"|"priority"\s*:\s*"?(high|medium|low|critical)/i.test(text)) {
          throw new Error(`a report DTO carries a severity: ${jsonSnippet(String(text).slice(0, 300))}`);
        }
      }
      const domHasSeverity = await evaluate(page, `/severity/i.test(document.body.innerText)`);
      if (domHasSeverity) throw new Error('the rendered desk contains the word "severity"');
      const cardCodes = await evaluate(page, `[...document.querySelectorAll('#report-list .report-card')].map((c) => {
        const m = c.innerText.match(/category\\s+(\\S+)/); return m ? Number(m[1]) : null;
      })`);
      for (const code of cardCodes) {
        if (!Number.isInteger(code) || code < 0 || code > 9) throw new Error(`a report card shows category ${jsonSnippet(code)}, outside LOW-6 0..9`);
      }
      return `${dtoTexts.length} DTO bodies and ${cardCodes.length} rendered cards carry integer categories ${jsonSnippet(cardCodes)} and no severity`;
    });

    await assertion('CORS-1', 'wire', 'the server answered the desk cross-origin with access-control-allow-origin', async () => {
      const apiCalls = exchange.filter((e) => e.origin === 'browser' && e.url.startsWith(orgBase) && e.status);
      if (!apiCalls.length) throw new Error('no cross-origin API calls were captured from the browser');
      const withoutCors = apiCalls.filter((e) => {
        const headers = e.responseHeaders || {};
        return !Object.keys(headers).some((k) => k.toLowerCase() === 'access-control-allow-origin');
      });
      if (withoutCors.length) throw new Error(`${withoutCors.length} API response(s) carried no access-control-allow-origin, e.g. ${withoutCors[0].method} ${withoutCors[0].url}`);
      const failed = exchange.filter((e) => e.origin === 'browser' && e.error);
      if (failed.length) throw new Error(`${failed.length} browser request(s) failed at the network layer: ${jsonSnippet(failed[0])}`);
      return `${apiCalls.length} cross-origin calls, all with access-control-allow-origin`;
    });

    await assertion('HTTP-1', 'wire', 'no request in the flow returned a 5xx or failed at the transport layer', async () => {
      const apiCalls = exchange.filter((e) => e.origin === 'browser' && e.url.startsWith(orgBase) && e.status);
      const serverErrors = apiCalls.filter((e) => e.status >= 500);
      const transport = exchange.filter((e) => e.origin === 'browser' && e.error);
      const rejected = apiCalls.filter((e) => e.status >= 400 && e.status < 500);
      // A 4xx is a contract disagreement about one write; those are reported by their own
      // assertions (UI-5). Here we only fail on a server that breaks or hangs.
      if (transport.length) throw new Error(`${transport.length} transport failure(s): ${jsonSnippet(transport[0])}`);
      if (serverErrors.length) {
        throw new Error(`${serverErrors.length} 5xx: ${serverErrors.map((e) => `${e.method} ${e.url.replace(orgBase, '')} -> ${e.status} ${jsonSnippet(e.responseBody, 120)}`).join(' | ')}`);
      }
      const rejectedNote = rejected.length ? `; ${rejected.length} 4xx, reported separately: ${rejected.map((e) => `${e.method} ${e.url.replace(orgBase, '')} -> ${e.status}`).join(', ')}` : '';
      return `${apiCalls.length} requests, no 5xx, no transport failure${rejectedNote}`;
    });
  } catch (err) {
    record('RUN-ABORT', 'boot', 'the rehearsal ran to completion', 'FAIL', err?.message || String(err));
  } finally {
    clearTimeout(watchdog);
    await cleanup();
  }

  // ---- 6. verdict + artifacts --------------------------------------------------------------
  report.duration_ms = nowMs() - runStartedAt;
  deriveFindings(assertions);
  report.summary = summarize(assertions);
  report.exchanges = exchange.length;
  const jsonPath = path.join(outDir, 'rehearsal-report.json');
  await fsp.writeFile(jsonPath, `${JSON.stringify(report, null, 2)}\n`);

  console.log(`\n${report.summary.line}`);
  console.log(`json report : ${jsonPath}`);
  if (report.screenshots.length) console.log(`screenshots : ${report.screenshots.map((s) => path.join(outDir, s)).join('\n              ')}`);
  if (findings.length) {
    console.log(`\n${findings.length} contract disagreement(s):`);
    for (const f of findings) console.log(`  - ${f.id} ${f.title}`);
  }
  if (report.summary.failed > 0) {
    console.log('\nFailed assertions:');
    for (const row of assertions.filter((a) => a.status === 'FAIL')) console.log(`  - ${row.id} ${row.title}\n    ${String(row.detail).replace(/\n/g, '\n    ')}`);
  }
  return report.summary.failed > 0 ? 1 : 0;
}

function summarize(rows) {
  const by = (status) => rows.filter((r) => r.status === status).length;
  const failed = by('FAIL');
  const passed = by('PASS');
  const uncovered = by('UNCOVERED');
  return {
    total: rows.length,
    passed,
    failed,
    uncovered,
    line: `VERDICT: ${passed}/${rows.length} assertions passed, ${failed} failed, ${uncovered} uncovered`,
  };
}

main()
  .then((code) => {
    // The report is already on disk at this point. Chromium's DevTools socket keeps the loop alive
    // for up to ~20 s after the last command, which turns a 3 s rehearsal into a 25 s wait, so stop
    // once the handles have had a tick to flush. The timer is unref'd: it never keeps the run alive.
    setTimeout(() => process.exit(code), 300).unref?.();
  })
  .catch((err) => {
    console.error(`\nREHEARSAL ERROR: ${err?.stack || err}`);
    process.exitCode = 2;
  });
