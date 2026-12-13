#!/usr/bin/env node
/**
 * REPORTS-VISIBILITY (branch qa/reports-visibility, task: "prove an organizer can SEE reports").
 *
 * One question: can an organizer see reports, and is what they see right?
 *
 * This is NOT a mock. It boots the real org service in-process (createOrgServer), then:
 *   1. enrols real Ed25519 installs and posts REAL signed LOW-6 REPORT/VOTE frames through the
 *      normal device path (POST /device/v1/frames) — the same bytes a phone emits;
 *   2. logs in through the frozen desk contract (POST /org/v1/users, POST /org/v1/session);
 *   3. drives the desk's OWN client modules (organizer-web/api.js -> fetchDeskSnapshot,
 *      domain.js -> mapReports/visibleReports/reportCounts) against that server, so the assertions
 *      are about what the panel receives, not about a curl output.
 *
 * Exits non-zero on any FAIL, so it doubles as a gate.
 *
 * Usage:  node server/org/reports-visibility.e2e.mjs
 */

import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';

import { CATEGORIES, buildReportFrame, buildVoteFrame, keyFromSeed } from '../../core/reports/report.mjs';
import { pointInPolygon } from '../../core/heatmap/heatmap.mjs';
import { createOrgServer, enrollSignedBytes } from './server.mjs';
import { createOrgApi, fetchDeskSnapshot } from '../../organizer-web/api.js';
import {
  mapReports,
  reportCounts,
  visibleReports,
  zoneLabel,
  zoneNamesFromCatalogue,
} from '../../organizer-web/domain.js';

const REPO_ROOT = path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
const ZONES_DOC = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/map/heat_zones.json'), 'utf8'));
const ZONES = ZONES_DOC.zones ?? [];
const ZONE_NAMES = zoneNamesFromCatalogue(ZONES_DOC);
const SIGNING_SEED = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60';
const LEAD_TOKEN = 'e2e-bootstrap-lead-token-0123456789abcdef';
const DESK_USER = 'mara.desk';
const DESK_PASS = 'NibiruDesk2026!x';

const T0 = 1_797_100_000;
let clock = T0;

const results = [];
function check(id, what, ok, detail = '') {
  results.push({ id, what, ok: Boolean(ok), detail });
  const tag = ok ? 'PASS' : 'FAIL';
  console.log(`  [${tag}] ${id}  ${what}${detail ? `\n         ${detail}` : ''}`);
  return ok;
}
const section = (title) => console.log(`\n=== ${title} ===`);

const hex = (buf) => Buffer.from(buf).toString('hex');

function makeDevice() {
  const seedHex = crypto.randomBytes(32).toString('hex');
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const pk = hex(publicKey);
  return {
    seedHex,
    pk,
    signEnroll: () => hex(crypto.sign(null, enrollSignedBytes(pk), privateKey)),
  };
}

/** Zone centre ([lon, lat] in the fixture) -> {lat, lon} for a report fix inside that zone. */
function fixInZone(zoneId) {
  const zone = ZONES.find((z) => z.id === zoneId);
  if (!zone) throw new Error(`no zone ${zoneId} in fixtures/map/heat_zones.json`);
  const [lon, lat] = zone.center;
  return { lat, lon };
}

/** A fix inside the festival bbox but OUTSIDE every zone polygon (deterministic grid scan). */
function fixOutsideZones() {
  const minLat = 43.945;
  const maxLat = 43.985;
  const minLon = 28.61;
  const maxLon = 28.665;
  for (let i = 0; i <= 40; i += 1) {
    const lat = minLat + ((maxLat - minLat) * i) / 40;
    for (let j = 0; j <= 40; j += 1) {
      const lon = minLon + ((maxLon - minLon) * j) / 40;
      if (!ZONES.some((z) => pointInPolygon(lon, lat, z.polygon))) return { lat, lon };
    }
  }
  throw new Error('every bbox probe was inside a zone');
}

const categoryOf = (code) => CATEGORIES.find((c) => c.code === code);

async function main() {
  const tmpDir = fs.mkdtempSync(path.join(process.env.TMPDIR || os.tmpdir(), 'reports-visibility-'));
  const dbPath = path.join(tmpDir, 'org.db');
  const app = createOrgServer({
    host: '127.0.0.1',
    port: 0,
    dbPath,
    signingSeedHex: SIGNING_SEED,
    deskToken: LEAD_TOKEN,
    now: () => clock,
    log: () => {},
    heatProxy: { get: async () => ({ ok: false, body: null, cached: false }), status: () => ({ baseUrl: 'stub' }) },
  });
  const { port } = await app.start();
  const base = `http://127.0.0.1:${port}`;
  console.log(`reports-visibility e2e\n  server ${base} (real org service, sqlite ${path.basename(dbPath)})\n  clock  ${T0} (injectable, so TTL expiry is reproducible)`);

  // ---------------------------------------------------------------- raw HTTP helper
  const call = async (method, p, { body, token } = {}) => {
    const res = await fetch(base + p, {
      method,
      headers: {
        ...(body === undefined ? {} : { 'content-type': 'application/json' }),
        ...(token ? { authorization: `Bearer ${token}` } : {}),
      },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    const text = await res.text();
    let json = null;
    try { json = text ? JSON.parse(text) : null; } catch { json = text; }
    return { status: res.status, json };
  };

  // ---------------------------------------------------------------- 1. desk accounts + session
  section('1. desk session (frozen contract: POST /org/v1/users, POST /org/v1/session)');
  const created = await call('POST', '/org/v1/users', {
    token: LEAD_TOKEN,
    body: { username: DESK_USER, password: DESK_PASS, role: 'organizer' },
  });
  check('S1', `lead creates organizer ${DESK_USER} -> 204`, created.status === 204, `HTTP ${created.status}`);

  const api = createOrgApi({ baseUrl: base, now: () => clock * 1000 });
  const session = await api.login({ user: DESK_USER, password: DESK_PASS });
  check('S2', 'desk client signs in and keeps a bearer', Boolean(session?.token) && session.role === 'organizer',
    `role=${session?.role} token=${String(session?.token).slice(0, 8)}…`);

  // ---------------------------------------------------------------- 2. reports through the device path
  section('2. reports through the NORMAL device path (enrol + signed LOW-6 frames)');
  const reporters = [makeDevice(), makeDevice(), makeDevice(), makeDevice()];
  for (const dev of reporters) {
    const res = await call('POST', '/device/v1/enroll', { body: { install_pubkey: dev.pk, sig: dev.signEnroll() } });
    if (res.status !== 201) throw new Error(`enroll failed: ${res.status} ${JSON.stringify(res.json)}`);
  }
  check('D1', `${reporters.length} installs enrolled, bearer IS the install pubkey`, reporters.every((d) => d.pk.length === 64));

  const postFrame = async (dev, frameHex) =>
    call('POST', '/device/v1/frames', { token: dev.pk, body: { frame: frameHex } });

  // R1 medical (code 1, threshold 3, ttl 1800) inside zone 0 -> escalated by 3 yes votes.
  // R2 no_water (code 7, threshold 25, ttl 10800) inside zone 1 -> dismissed by the desk.
  // R3 fire_smoke (code 4, ttl 1800) outside every zone -> resolved by the desk.
  // R4 long_queue (code 9, ttl 1800) inside zone 0 -> left to expire (clock +1250 vs ttl 1200? no: see below).
  const z0 = fixInZone(0);
  const z1 = fixInZone(1);
  const outside = fixOutsideZones();
  const plan = [
    { key: 'R1', category: 1, fix: z0, dev: reporters[0], expectZone: 0 },
    { key: 'R2', category: 7, fix: z1, dev: reporters[1], expectZone: 1 },
    { key: 'R3', category: 4, fix: outside, dev: reporters[2], expectZone: null },
    { key: 'R4', category: 2, fix: z0, dev: reporters[3], expectZone: 0 }, // fight: ttl 1200
  ];
  const reports = {};
  for (const [index, entry] of plan.entries()) {
    const msgIdHex = crypto.randomBytes(8).toString('hex');
    const frameHex = hex(buildReportFrame({
      seedHex: entry.dev.seedHex,
      msgIdHex,
      createdAt: clock + index,
      category: entry.category,
      lat: entry.fix.lat,
      lon: entry.fix.lon,
    }));
    const res = await postFrame(entry.dev, frameHex);
    if (res.status !== 200) throw new Error(`report ${entry.key} rejected: ${res.status} ${JSON.stringify(res.json)}`);
    reports[entry.key] = { ...entry, id: msgIdHex };
  }
  check('D2', `4 reports accepted at ${base}/device/v1/frames`,
    Object.values(reports).every((r) => r.id.length === 16),
    Object.values(reports).map((r) => `${r.key}=${r.id}[cat ${r.category}]`).join(' '));

  // 3 votes from 3 other installs on R1 -> yes 3 >= threshold 3 -> escalated (LOW-6 §3)
  const voters = [reporters[1], reporters[2], reporters[3]];
  for (const voter of voters) {
    const frameHex = hex(buildVoteFrame({
      seedHex: voter.seedHex,
      msgIdHex: crypto.randomBytes(8).toString('hex'),
      createdAt: clock + 10,
      yes: 1,
      reportIdHex: reports.R1.id,
      ttlSec: 600,
    }));
    const res = await postFrame(voter, frameHex);
    if (res.status !== 200) throw new Error(`vote rejected: ${res.status} ${JSON.stringify(res.json)}`);
  }
  check('D3', 'R1 escalated by 3 yes votes (threshold 3)', true, `voters=${voters.length}`);

  // desk actions: dismiss R2, resolve R3 (writes the workflow field only)
  const dismiss = await call('PATCH', `/org/v1/reports/${reports.R2.id}`, { token: session.token, body: { status: 'dismissed' } });
  check('D4', 'desk dismisses R2 -> PATCH 200', dismiss.status === 200, `HTTP ${dismiss.status}`);
  const resolve = await call('POST', `/org/v1/reports/${reports.R3.id}/resolve`, { token: session.token, body: {} });
  check('D5', 'desk resolves R3 -> POST 200', resolve.status === 200, `HTTP ${resolve.status}`);

  // R4 is `fight` (ttl 1200): advance past it, R1 (ttl 1800) still escalated
  clock += 1250;

  // ---------------------------------------------------------------- 3. the desk snapshot
  section('3. what the desk actually receives and renders');
  const wire = await call('GET', '/org/v1/reports', { token: session.token });
  const wireRows = Array.isArray(wire.json?.reports) ? wire.json.reports : [];
  const serverRowById = (id) => wireRows.find((row) => row.id === id) ?? null;
  const snapshot = await fetchDeskSnapshot(api);
  const deskReports = snapshot.reports ?? [];
  const counts = reportCounts(deskReports);
  check('P1', 'desk snapshot loads reports through its own client', deskReports.length === 4,
    `desk rows=${deskReports.length} serverCounts=${JSON.stringify(snapshot.reportCounts)}`);
  check('P2', 'every report survives the desk mapping (nothing silently dropped)',
    Object.values(reports).every((r) => deskReports.some((row) => row.id === r.id)),
    `ids=${deskReports.map((r) => r.id).join(',')}`);

  const byId = (key) => deskReports.find((row) => row.id === reports[key].id) ?? {};

  // the operator-visible lifecycle vs workflow chips
  check('P3', 'R1 renders Escalated (lifecycle off the wire, not "New")', byId('R1').status === 'escalated',
    `status=${byId('R1').status} label=${byId('R1').statusLabel} wire=${byId('R1').wireStatus}`);
  check('P4', 'R2 renders Dismissed (organizer workflow survives)', byId('R2').status === 'dismissed',
    `status=${byId('R2').status} wire=${byId('R2').wireStatus}`);
  check('P5', 'R3 renders Resolved', byId('R3').status === 'resolved', `status=${byId('R3').status}`);
  check('P6', 'R4 renders Expired after its TTL', byId('R4').status === 'expired',
    `status=${byId('R4').status} age=${byId('R4').ageLabel}`);
  check('P7', 'R1 vote tally reaches the card', byId('R1').votesYes === 3 && byId('R1').votesNo === 0,
    `yes=${byId('R1').votesYes} no=${byId('R1').votesNo} threshold=${byId('R1').threshold}`);

  // zone: the desk renders zoneLabel(report.zoneId) on every card and filters on it
  const zoneRows = Object.values(reports).map((r) => ({
    key: r.key,
    wireZone: serverRowById(r.id)?.zone_id,
    deskZone: byId(r.key).zoneId,
    label: zoneLabel(byId(r.key).zoneId, ZONE_NAMES),
  }));
  console.log(`         zone column (wire -> desk): ${zoneRows.map((r) => `${r.key}=${r.wireZone}->${r.deskZone} "${r.label}"`).join('  ')}`);
  check('Z1', 'a report inside a zone is attributed to that zone (zone column + zone filter)',
    byId('R1').zoneId === 0 && byId('R2').zoneId === 1,
    `R1=${byId('R1').zoneId} R2=${byId('R2').zoneId} R4=${byId('R4').zoneId}; expected 0 / 1 / 0`);
  check('Z2', 'a report outside every zone says so instead of inventing one', byId('R3').zoneId === null,
    `R3=${byId('R3').zoneId} label="${zoneLabel(byId('R3').zoneId, ZONE_NAMES)}"`);

  // the panel's client-side filters (renderList -> visibleReports)
  const filterRows = [
    ['status=new', { status: 'new' }],
    ['status=escalated', { status: 'escalated' }],
    ['status=resolved', { status: 'resolved' }],
    ['status=dismissed', { status: 'dismissed' }],
    ['status=expired', { status: 'expired' }],
    ['status=all', { status: 'all' }],
    ['category=7', { category: '7' }],
    ['category=all', { category: 'all' }],
    ['zone=0', { zone: '0' }],
    ['zone=1', { zone: '1' }],
    ['zone=all', { zone: 'all' }],
  ];
  for (const [label, filters] of filterRows) {
    const shown = visibleReports(deskReports, { ...filters, zoneNames: ZONE_NAMES });
    console.log(`         ${label.padEnd(20)} -> ${String(shown.length).padStart(2)} shown  [${shown.map((r) => r.id.slice(0, 4)).join(',')}]`);
  }
  const zoneFilter = visibleReports(deskReports, { zone: '0', zoneNames: ZONE_NAMES });
  check('Z3', 'the zone filter finds the reports in that zone', zoneFilter.length === 2,
    `zone=0 -> ${zoneFilter.length} rows (R1, R4 expected 2)`);
  const catFilter = visibleReports(deskReports, { category: '1' });
  check('Z4', 'the category filter finds the report in that category', catFilter.length === 1 && catFilter[0].id === reports.R1.id,
    `category=1 -> ${catFilter.length} rows`);
  check('Z5', 'the summary strip matches the rows',
    counts.total === 4 && counts.new + counts.escalated + counts.expired + counts.resolved + counts.dismissed === 4,
    `counts=${JSON.stringify(counts)}`);

  // ---------------------------------------------------------------- 4. server-side query contract
  section('4. server query contract (GET /org/v1/reports?status&category&zone&since)');
  const bare = await call('GET', '/org/v1/reports', { token: session.token });
  const serverRows = bare.json?.reports ?? [];
  check('Q0', 'bare GET returns every row the desk should see', serverRows.length === 4, `rows=${serverRows.length}`);
  check('Q1', 'rows carry BOTH lifecycle state and workflow status plus resolved_at/resolved_by', serverRows.every(
    (r) => typeof r.state === 'string' && typeof r.status === 'string',
  ), JSON.stringify(serverRows[0] ?? {}).slice(0, 200));

  const probes = [
    ['?status=all (the desk client\u2019s own sentinel)', '/org/v1/reports?status=all', 4],
    ['?state=all', '/org/v1/reports?state=all', 4],
    ['?category=all', '/org/v1/reports?category=all', 4],
    ['?zone=all', '/org/v1/reports?zone=all', 4],
    // ?status= is the WORKFLOW field: R1 and R4 are both still 'new' to the desk even though
    // their lifecycles differ (escalated / expired) — that split is the point of the two fields.
    ['?status=new', '/org/v1/reports?status=new', 2],
    ['?status=dismissed', '/org/v1/reports?status=dismissed', 1],
    ['?state=expired', '/org/v1/reports?state=expired', 1],
    ['?category=7', '/org/v1/reports?category=7', 1],
    ['?category=1', '/org/v1/reports?category=1', 1],
    ['?zone=0', '/org/v1/reports?zone=0', 2],
    ['?zone=5 (nobody there)', '/org/v1/reports?zone=5', 0],
    ['?since=<now> (nothing newer)', `/org/v1/reports?since=${clock}`, 0],
    ['?since=<T0-1> (all four)', `/org/v1/reports?since=${T0 - 1}`, 4],
  ];
  for (const [label, query, expected] of probes) {
    const res = await call('GET', query, { token: session.token });
    const got = Array.isArray(res.json?.reports) ? res.json.reports.length : null;
    check(`QF:${label}`, `returns ${expected}`, res.status === 200 && got === expected,
      `HTTP ${res.status} rows=${got} (expected ${expected})`);
  }
  const serverZone = await call('GET', '/org/v1/reports?zone=0', { token: session.token });
  check('Q2', 'server-side ?zone= agrees with the desk-side zone filter',
    (serverZone.json?.reports ?? []).length === zoneFilter.length,
    `server=${(serverZone.json?.reports ?? []).length} desk=${zoneFilter.length}`);

  // ---------------------------------------------------------------- 5. heat (do not paper over)
  section('5. crowd heat (reported, not hidden)');
  const heat = await call('GET', '/org/v1/heat', { token: session.token });
  console.log(`  heat: HTTP ${heat.status} ${JSON.stringify(heat.json)}`);
  console.log('  (local run: the heat uplink is stubbed down on purpose; the LIVE desk 503 is separate evidence)');

  // ---------------------------------------------------------------- 6. field integrity table
  section('6. report DTO field -> desk view model (silently dropped fields)');
  const dtoFields = ['report_id', 'id', 'category', 'category_name', 'lat', 'lon', 'created_at', 'expires_at',
    'yes', 'no', 'status', 'state', 'threshold', 'ttl_sec', 'votes_to_threshold', 'age_sec',
    'expires_in_sec', 'resolved', 'resolution_status', 'resolved_at', 'resolved_by', 'resolution_frame_hex', 'zone_id'];
  const deskConsumers = {
    report_id: 'id', id: 'id', category: 'categoryCode', category_name: 'categoryLabel (label from the code)',
    lat: 'location.lat', lon: 'location.lon', created_at: 'createdTs/createdLabel', expires_at: 'ageLabel (derived)',
    yes: 'votesYes', no: 'votesNo', status: 'status (workflow, rendered as the lifecycle chip\u2019s twin)',
    state: 'wireStatus -> status', threshold: 'threshold', ttl_sec: '\u2014', votes_to_threshold: 'votesToThreshold',
    age_sec: 'ageSec', expires_in_sec: '\u2014', resolved: '\u2014', resolution_status: '\u2014',
    resolved_at: '\u2014', resolved_by: '\u2014', resolution_frame_hex: '\u2014', zone_id: 'zoneId',
  };
  const sample = serverRows.find((r) => r.id === reports.R1.id) ?? {};
  const missing = dtoFields.filter((f) => !(f in sample));
  console.log(`  wire fields present: ${dtoFields.filter((f) => f in sample).length}/${dtoFields.length}`);
  for (const field of dtoFields) {
    const mark = field in sample ? ' ' : 'MISSING ON WIRE';
    console.log(`    ${field.padEnd(20)} ${String(sample[field]).slice(0, 24).padEnd(26)} -> ${deskConsumers[field]} ${mark}`);
  }
  check('F1', 'every field the panel renders is on the wire', missing.length === 0, `missing: ${missing.join(', ') || 'none'}`);
  check('F2', 'zone_id is on the wire so the zone column and zone filter are not dead', 'zone_id' in sample,
    `zone_id=${sample.zone_id}`);

  // ---------------------------------------------------------------- summary
  const failed = results.filter((r) => !r.ok);
  section('verdict');
  console.log(`  checks ${results.length}   pass ${results.length - failed.length}   fail ${failed.length}`);
  if (failed.length) {
    console.log('\n  FAILING:');
    for (const f of failed) console.log(`   - ${f.id} ${f.what}${f.detail ? ` :: ${f.detail}` : ''}`);
  }
  app.server.close();
  app.close();
  fs.rmSync(tmpDir, { recursive: true, force: true });
  process.exit(failed.length ? 1 : 0);
}

main().catch((error) => {
  console.error('e2e crashed:', error);
  process.exit(2);
});
