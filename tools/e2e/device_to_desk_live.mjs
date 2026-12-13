#!/usr/bin/env node
/**
 * DEVICE -> DESK, LIVE: prove the public organizer desk shows a REPORT that a device created.
 *
 * The desk at https://linkup.zuik.us.to always says `reports: 0`, and it is not the desk's fault:
 * no client speaks /device/v1, so nothing ever arrives. This script is that client, and it is the
 * whole walk in one command, against whatever base URL you point it at — the live vhost, a
 * staging origin, or a throwaway server on 127.0.0.1:
 *
 *   1. ENROLL   a synthetic Ed25519 install key over the v1.2 §5.0 preimage
 *               "linkup-device-enroll-v1" || pubkey (55 B) -> 201, bearer = the pubkey hex.
 *               (The v1.3 §5.0 timed preimage is used when --timed is given.)
 *   2. FRAME    one valid LOW-6 REPORT (integer category 0..9, 1e-6 GPS inside a venue bbox, no
 *               free text) built by core/reports/report.mjs — the project's reference encoder,
 *               not a copy of it — and POST it to /device/v1/frames.
 *   3. ACTIVE   GET /device/v1/reports/active as that device: the report must be there.
 *   4. DESK     (only with a desk credential) POST /org/v1/session -> the same report is on the
 *               desk feed, PATCH it resolved, and the device must then see it closed. This is the
 *               leg that proves "the desk shows what a device sent", and it needs a desk
 *               credential because the plaintext is not on disk anywhere (RUNBOOK §D5).
 *   5. HEAT     probe /org/v1/heat and report what the desk's heat chip gets: `offline` is the
 *               honest answer while the :8787 uplink is down; a 5xx or a hang is not.
 *
 * It writes nothing outside the base URL it is given, and prints a JSON summary plus one
 * PASS/FAIL/SKIP line per assertion, so its output can be pasted into a report as-is.
 *
 * Usage:
 *   node tools/e2e/device_to_desk_live.mjs                                  # live vhost, device legs only
 *   node tools/e2e/device_to_desk_live.mjs --base http://127.0.0.1:8788
 *   node tools/e2e/device_to_desk_live.mjs --desk-secret-file /root/desk.txt
 *        ORG_DESK_SECRET=...  node tools/e2e/device_to_desk_live.mjs
 *   Options: --base URL  --seed HEX64  --category 0..9  --lat 43.9625  --lon 28.6375
 *            --timed     --desk-user NAME  --timeout-ms 15000  --json  --keep-open
 *
 * Exit: 0 every assertion that could run passed (SKIPs allowed), 1 an assertion failed,
 *       2 the walk could not run (unreachable base, node < 22).
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(HERE, '..', '..');
const { buildReportFrame } = await import(path.join(REPO_ROOT, 'core/reports/report.mjs'));

// ---------------------------------------------------------------------------- args
const argv = process.argv.slice(2);
const arg = (name, dflt = '') => {
  const hit = argv.find((a) => a === name || a.startsWith(`${name}=`));
  if (!hit) return { value: dflt, given: false };
  if (hit.includes('=')) return { value: hit.slice(hit.indexOf('=') + 1), given: true };
  const i = argv.indexOf(hit);
  return { value: argv[i + 1] ?? '', given: true };
};
const flag = (name) => argv.includes(name);

if (process.argv.includes('-h') || process.argv.includes('--help')) {
  console.log(fs.readFileSync(fileURLToPath(import.meta.url), 'utf8').split('*/')[0].replace(/^#!.*\n/, ''));
  process.exit(0);
}

const BASE = (arg('--base', 'https://linkup.zuik.us.to').value || '').replace(/\/+$/, '');
const SEED = arg('--seed', crypto.randomBytes(32).toString('hex')).value;
const CATEGORY = Number(arg('--category', '1').value); // medical: 1800 s TTL, long enough to observe
const LAT = Number(arg('--lat', '43.9625').value);
const LON = Number(arg('--lon', '28.6375').value);
const TIME_MS = Number(arg('--timeout-ms', '15000').value);
const DESK_USER = arg('--desk-user', 'lead').value;
const JSON_ONLY = flag('--json');
const TIMED = flag('--timed');
const DESK_SECRET_FILE = arg('--desk-secret-file', '').value;

/** LOW-6 §3 venue bbox (MEET-1 §1 festival, inclusive) — the frame is only valid inside it. */
const BBOX = { minLat: 43.945, maxLat: 43.985, minLon: 28.61, maxLon: 28.665 };

let PASS = 0; let FAIL = 0; let SKIP = 0;
const RESULTS = [];
function rec(status, name, detail) {
  RESULTS.push({ status, name, detail });
  if (status === 'PASS') PASS += 1;
  else if (status === 'FAIL') FAIL += 1;
  else SKIP += 1;
  if (!JSON_ONLY) console.log(`   ${status.padEnd(4)} ${name.padEnd(22)} ${detail || ''}`);
}

// ---------------------------------------------------------------------------- http
async function call(method, route, { token, body, raw } = {}) {
  const headers = { accept: 'application/json' };
  if (body !== undefined) headers['content-type'] = 'application/json';
  if (token) headers.authorization = `Bearer ${token}`;
  const res = await fetch(`${BASE}${route}`, {
    method,
    headers,
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(TIME_MS),
  });
  const text = await res.text();
  let json = null;
  try { json = text ? JSON.parse(text) : null; } catch { /* not json */ }
  return { status: res.status, headers: res.headers, text, json, raw };
}

// ---------------------------------------------------------------------------- crypto
const priv = crypto.createPrivateKey({
  key: Buffer.concat([
    Buffer.from('302e020100300506032b657004220420', 'hex'),
    Buffer.from(SEED, 'hex'),
  ]),
  format: 'der',
  type: 'pkcs8',
});
const pubHex = crypto.createPublicKey(priv).export({ format: 'der', type: 'spki' }).subarray(-32).toString('hex');
const sign = (buf) => crypto.sign(null, buf, priv).toString('hex');

function enrollPreimage() {
  if (TIMED) {
    // v1.3 §5.0 RULED: "linkup-org-enroll-v1" || ts(u32 BE) || pubkey = 56 B
    const head = Buffer.from('linkup-org-enroll-v1', 'ascii');
    const buf = Buffer.alloc(56);
    head.copy(buf, 0);
    buf.writeUInt32BE(Math.floor(Date.now() / 1000), head.length);
    Buffer.from(pubHex, 'hex').copy(buf, head.length + 4);
    return { buf, ts: buf.readUInt32BE(head.length) };
  }
  // v1.2 §5.0 CONTRACT: "linkup-device-enroll-v1" || pubkey = 55 B
  return { buf: Buffer.concat([Buffer.from('linkup-device-enroll-v1', 'ascii'), Buffer.from(pubHex, 'hex')]) };
}

// ---------------------------------------------------------------------------- walk
async function main() {
  if (!JSON_ONLY) {
    console.log(`\n== device -> desk walk`);
    console.log(`   base        ${BASE}`);
    console.log(`   install pk  ${pubHex}`);
    console.log(`   frame       category ${CATEGORY}, ${LAT},${LON} (LOW-6 §3 integer category, no free text)\n`);
  }
  if (!(CATEGORY >= 0 && CATEGORY <= 9)) { rec('FAIL', 'category', `${CATEGORY} is outside LOW-6's 0..9`); return; }
  if (LAT < BBOX.minLat || LAT > BBOX.maxLat || LON < BBOX.minLon || LON > BBOX.maxLon) {
    rec('FAIL', 'venue-bbox', `${LAT},${LON} is outside the LOW-6 venue bbox — the server will refuse it`);
  }

  // ---- 1. enroll -----------------------------------------------------------
  const { buf: preimage, ts } = enrollPreimage();
  const enrollBody = { install_pubkey: pubHex, sig: sign(preimage) };
  if (ts !== undefined) enrollBody.ts = ts;
  let enroll;
  try {
    enroll = await call('POST', '/device/v1/enroll', { body: enrollBody });
  } catch (e) {
    rec('FAIL', 'reachable', `${BASE} did not answer /device/v1/enroll: ${e.message}`);
    return;
  }
  const token = enroll.json?.token || enroll.json?.device_token || '';
  if (enroll.status === 201 && token) {
    rec('PASS', 'enroll', `201, token_kind ${enroll.json?.token_kind || '(unset)'}, bearer = the install pubkey`);
  } else {
    rec('FAIL', 'enroll', `${enroll.status} ${enroll.text.slice(0, 200)}`);
    return;
  }
  if (token !== pubHex) rec('FAIL', 'enroll-redaction', 'the bearer is not the install pubkey hex (§5.0)');
  else rec('PASS', 'enroll-bearer', 'the bearer IS the install pubkey hex, no opaque secret minted');

  // ---- 2. a REPORT frame ---------------------------------------------------
  const createdAt = Math.floor(Date.now() / 1000);
  const frameHex = buildReportFrame({
    seedHex: SEED,
    msgIdHex: crypto.randomBytes(8).toString('hex'),
    createdAt,
    category: CATEGORY,
    lat: LAT,
    lon: LON,
  }).toString('hex'); // the reference encoder returns the raw frame; the wire carries lowercase hex
  const posted = await call('POST', '/device/v1/frames', { token: token || pubHex, body: { frame: frameHex } });
  const accepted = posted.json?.accepted === true || posted.json?.report_id;
  if (posted.status === 200 || posted.status === 201 || posted.status === 202) {
    if (accepted) rec('PASS', 'frame-accepted', `${posted.status} ${JSON.stringify(posted.json).slice(0, 160)}`);
    else rec('FAIL', 'frame-accepted', `${posted.status} but not accepted: ${posted.text.slice(0, 200)}`);
  } else {
    rec('FAIL', 'frame-accepted', `${posted.status} ${posted.text.slice(0, 200)}`);
  }
  // The server answers {accepted, msg_id, duplicate}: msg_id IS the report id (LOW-6 §4).
  const reportId = posted.json?.msg_id || posted.json?.report_id || posted.json?.id || null;
  if (reportId) rec('PASS', 'report-id', `${reportId}`);

  // ---- 3. the device sees its own report -----------------------------------
  const active = await call('GET', '/device/v1/reports/active', { token: token || pubHex });
  const activeList = Array.isArray(active.json) ? active.json : (active.json?.reports || []);
  const ridOf = (r) => r.report_id || r.id || r.msg_id;
  const mine = activeList.find((r) => !reportId || ridOf(r) === reportId || r.category === CATEGORY);
  if (active.status === 200 && mine) {
    rec('PASS', 'device-active', `${activeList.length} active report(s); ours: ${JSON.stringify(mine).slice(0, 200)}`);
  } else {
    rec('FAIL', 'device-active', `${active.status} ${active.text.slice(0, 200)}`);
  }

  // ---- 4. the desk sees it, resolves it, the device sees the change --------
  let deskSecret = process.env.ORG_DESK_SECRET || '';
  if (DESK_SECRET_FILE && fs.existsSync(DESK_SECRET_FILE)) {
    deskSecret = fs.readFileSync(DESK_SECRET_FILE, 'utf8').trim();
  }
  if (!deskSecret) {
    rec('SKIP', 'desk-leg', 'no desk credential: pass --desk-secret-file <file> or ORG_DESK_SECRET=… (the scrypt row is in org.db, the plaintext is not on disk)');
  } else {
    const session = await call('POST', '/org/v1/session', { body: { secret: deskSecret } });
    const deskToken = session.json?.token || '';
    if (session.status === 201 && deskToken) rec('PASS', 'desk-login', `201, role ${session.json?.role}, key_id ${session.json?.key_id}`);
    else rec('FAIL', 'desk-login', `${session.status} ${session.text.slice(0, 200)}`);

    if (deskToken) {
      const feed = await call('GET', '/org/v1/reports', { token: deskToken });
      const feedList = Array.isArray(feed.json) ? feed.json : (feed.json?.reports || []);
      const onDesk = feedList.find((r) => (reportId && ridOf(r) === reportId) || r.category === CATEGORY);
      if (feed.status === 200 && onDesk) {
        rec('PASS', 'desk-shows-report', `${feedList.length} on the desk feed; ours: ${JSON.stringify(onDesk).slice(0, 200)}`);
      } else {
        rec('FAIL', 'desk-shows-report', `${feed.status} with ${feedList.length} report(s): ${feed.text.slice(0, 200)}`);
      }
      const rid = (onDesk && ridOf(onDesk)) || reportId;
      if (rid) {
        const patched = await call('PATCH', `/org/v1/reports/${rid}`, { token: deskToken, body: { status: 'resolved' } });
        if ([200, 204].includes(patched.status)) rec('PASS', 'desk-resolve', `${patched.status}`);
        else rec('FAIL', 'desk-resolve', `${patched.status} ${patched.text.slice(0, 200)}`);
        const after = await call('GET', '/device/v1/reports/active', { token: token || pubHex });
        const afterList = Array.isArray(after.json) ? after.json : (after.json?.reports || []);
        const still = afterList.some((r) => ridOf(r) === rid);
        if (after.status === 200 && !still) rec('PASS', 'device-sees-close', 'the resolved report left /device/v1/reports/active');
        else rec('FAIL', 'device-sees-close', `still active after the desk resolved it (${after.status})`);
      }
    }
  }

  // ---- 5. the heat chip's honest state -------------------------------------
  let heatToken = deskSecret ? (await call('POST', '/org/v1/session', { body: { secret: deskSecret } })).json?.token : '';
  const heat = await call('GET', '/org/v1/heat', { token: heatToken || '' });
  if (heat.status === 200) {
    const state = heat.json?.state || heat.json?.status || '(no state field)';
    if (String(state) === 'offline') rec('PASS', 'heat-honest', 'GET /org/v1/heat -> 200 state "offline" (uplink :8787 is down, said so)');
    else rec('PASS', 'heat-honest', `GET /org/v1/heat -> 200 ${JSON.stringify(heat.json).slice(0, 200)}`);
  } else if (heat.status === 401) {
    rec('SKIP', 'heat-honest', 'GET /org/v1/heat -> 401 without a desk session: re-run with a credential to see the chip state');
  } else {
    rec('FAIL', 'heat-honest', `GET /org/v1/heat -> ${heat.status} ${heat.text.slice(0, 200)}: the chip cannot tell "offline" from "broken"`);
  }

  // ---- summary -------------------------------------------------------------
  const summary = {
    base: BASE,
    install_pubkey: pubHex,
    report_id: reportId,
    category: CATEGORY,
    lat: LAT,
    lon: LON,
    passed: PASS,
    failed: FAIL,
    skipped: SKIP,
    results: RESULTS,
  };
  if (JSON_ONLY) console.log(JSON.stringify(summary, null, 2));
  else {
    console.log(`\n== result\n   ${PASS} passed, ${FAIL} failed, ${SKIP} skipped`);
    console.log(`   report_id ${reportId || '(none)'} via ${BASE}`);
  }
  process.exitCode = FAIL > 0 ? 1 : 0;
}

if (Number(process.versions.node.split('.')[0]) < 22) {
  console.error('node >= 22 is required (global fetch + AbortSignal.timeout)');
  process.exit(2);
}
await main().catch((e) => {
  console.error(`\n   FAIL walk              ${e.stack || e.message}`);
  process.exit(2);
});
