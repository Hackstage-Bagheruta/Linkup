#!/usr/bin/env node
/**
 * HEAT (54de9dae, verified by 176ee670): local end-to-end check of the shipped uplink server.
 *
 * Starts the real entry point `node server/heatmap/server.mjs` on a free loopback port with the
 * public test key table, then walks the whole crowd-heatmap chain using the same modules the
 * phones use (`core/heatmap/heatmap.mjs`): signed `POST /crowd` -> `GET /heatmap` -> the exact
 * BCAST 0x06 frame -> the BLE path (`relayHeatmapFrame` + `decodeHeatmapFrame` /
 * `HeatmapClientStore.applyFrame`) an offline phone runs on the received bytes.
 *
 * No device, no simulator, no network beyond 127.0.0.1, nothing written to disk, nothing in /tmp.
 *
 *   node server/heatmap/verify_local_e2e.mjs
 *
 * Exit code 0 means every step passed; the table is the evidence to paste into
 * docs/ops/FIELD-HEATMAP-CHECKLIST.md. Device-only steps (real BLE link, map render) stay with the
 * iOS/Android owners: this file proves the server half and the frame that crosses the seam.
 */

import { spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const SERVER_ENTRY = path.join(__dirname, 'server.mjs');
const ORG_KEYS_PATH = path.join(__dirname, 'fixtures/org_keys.test.json');

/** Short re-emit interval so the 90 s cache cycle is covered in a couple of seconds. */
const REEMIT_SEC = 2;
const ORGANIZER_TOKEN = 'local-e2e-organizer-token';
const EXPECTED_HEATMAP_KEYS = [
  'frame_b64',
  'frame_hex',
  'reemit_sec',
  'snapshot_at',
  'ttl_sec',
  'version',
  'zone_count',
];
/** The exact `GET /grid` body of docs/spec/HEAT-GRID.md §4.2 — nothing missing, nothing widened. */
const EXPECTED_GRID_KEYS = [
  'cell_count',
  'frame_b64',
  'frame_hex',
  'reemit_sec',
  'snapshot_at',
  'ttl_sec',
  'version',
];

const { HEAT_CONSTANTS, HeatmapClientStore, decodeHeatmapFrame, keyFromSeed, relayHeatmapFrame, signUplink } =
  await import(pathToFileURL(path.join(REPO_ROOT, 'core/heatmap/heatmap.mjs')).href);
const { cellIdOf } = await import(pathToFileURL(path.join(REPO_ROOT, 'core/heatmap/grid.mjs')).href);
const { decodeGridFrame, signGridUplink } = await import(pathToFileURL(path.join(__dirname, 'server.mjs')).href);

const orgKeys = new Map(
  JSON.parse(fs.readFileSync(ORG_KEYS_PATH, 'utf8')).map((k) => [k.key_id, Buffer.from(k.pk, 'hex')]),
);

function fail(message) {
  throw new Error(message);
}

function assert(condition, message) {
  if (!condition) fail(message);
}

function freePort() {
  return new Promise((resolve, reject) => {
    const probe = net.createServer();
    probe.once('error', reject);
    probe.listen(0, '127.0.0.1', () => {
      const { port } = probe.address();
      probe.close(() => resolve(port));
    });
  });
}

async function startServer(port, extraEnv = {}) {
  const child = spawn(process.execPath, [SERVER_ENTRY], {
    cwd: REPO_ROOT,
    env: {
      ...process.env,
      HEAT_HOST: '127.0.0.1',
      HEAT_PORT: String(port),
      HEAT_ORG_KEYS_PATH: ORG_KEYS_PATH,
      HEAT_SIGNING_KEY_ID: '1',
      HEAT_REEMIT_SEC: String(REEMIT_SEC),
      HEAT_ORGANIZER_TOKEN: ORGANIZER_TOKEN,
      // Steps 1-13 prove the v1 surface with the v2 routes OFF; step 14 starts its own server with HEAT_GRID=1.
      HEAT_GRID: '',
      ...extraEnv,
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  let log = '';
  child.stdout.on('data', (b) => {
    log += b.toString();
  });
  child.stderr.on('data', (b) => {
    log += b.toString();
  });
  const base = `http://127.0.0.1:${port}`;
  const deadline = Date.now() + 10_000;
  for (;;) {
    if (child.exitCode !== null) fail(`server exited before becoming healthy:\n${log}`);
    try {
      const res = await fetch(`${base}/health`);
      if (res.ok) return { child, base, log: () => log };
    } catch {
      /* not listening yet */
    }
    if (Date.now() > deadline) fail(`server did not answer /health within 10 s:\n${log}`);
    await new Promise((r) => setTimeout(r, 50));
  }
}

function stopServer(child) {
  return new Promise((resolve) => {
    if (!child || child.exitCode !== null) {
      resolve();
      return;
    }
    child.once('exit', () => resolve());
    child.kill('SIGTERM');
    setTimeout(() => {
      if (child.exitCode === null) child.kill('SIGKILL');
      resolve();
    }, 3000).unref();
  });
}

/** Distinct /24 per reporter: the Sybil rule needs `minDistinctPrefixes` (2) of them. */
function uplinkFor(index, { level = 3, seedHex = crypto.randomBytes(32).toString('hex') } = {}) {
  const { privateKey, publicKey } = keyFromSeed(seedHex);
  const uplink = signUplink({
    zone_id: 0,
    level,
    people_range_bucket: level,
    window_end: Math.floor(Date.now() / 1000),
    publicKey,
    privateKey,
  });
  return { uplink, seedHex, prefix: `198.51.${index}.10` };
}

async function postCrowd(base, body, prefix) {
  const res = await fetch(`${base}/crowd`, {
    method: 'POST',
    headers: { 'content-type': 'application/json', 'cf-connecting-ip': prefix },
    body: JSON.stringify(body),
  });
  return { status: res.status, body: res.status === 204 ? null : await res.text() };
}

const steps = [];
async function step(title, fn) {
  try {
    const detail = await fn();
    steps.push({ title, ok: true, detail });
    console.log(`PASS  ${title.padEnd(52)} ${detail}`);
  } catch (err) {
    steps.push({ title, ok: false, detail: err?.message || String(err) });
    console.log(`FAIL  ${title.padEnd(52)} ${err?.message || err}`);
  }
}

async function main() {
  const port = await freePort();
  const server = await startServer(port);
  const { base } = server;
  const nowSec = () => Math.floor(Date.now() / 1000);

  try {
    let health;
    await step('1 GET /health', async () => {
      const res = await fetch(`${base}/health`);
      assert(res.status === 200, `expected 200, got ${res.status}`);
      assert(
        (res.headers.get('content-type') || '').startsWith('application/json'),
        `content-type ${res.headers.get('content-type')}`,
      );
      health = await res.json();
      assert(health.ok === true, `ok=${health.ok}`);
      assert(health.service === 'linkup-uplink', `service=${health.service}`);
      assert(health.zone_count === 32, `zone_count=${health.zone_count}`);
      assert(health.key_id === 1, `key_id=${health.key_id}`);
      assert(health.reemit_sec === REEMIT_SEC, `reemit_sec=${health.reemit_sec}`);
      return `200 zone_count=${health.zone_count} key_id=${health.key_id} reemit_sec=${health.reemit_sec}`;
    });

    await step('2 POST /crowd rejects a bad signature', async () => {
      const { uplink } = uplinkFor(9);
      const broken = { ...uplink, sig: '00'.repeat(32) + '11'.repeat(32) };
      const { status, body } = await postCrowd(base, broken, '203.0.113.9');
      assert(status === 400, `expected 400, got ${status}`);
      assert(/"error"\s*:\s*"bad_signature"/.test(body || ''), `body ${body}`);
      return `400 ${JSON.parse(body).error}`;
    });

    const reporters = [];
    await step('3 POST /crowd accepts 3 signed uplinks (zone 0, level 3)', async () => {
      for (let i = 1; i <= 3; i++) {
        const reporter = uplinkFor(i);
        reporters.push(reporter);
        const { status, body } = await postCrowd(base, reporter.uplink, reporter.prefix);
        assert(status === 204, `reporter ${i} (${reporter.prefix}) expected 204, got ${status} ${body}`);
      }
      return `3x 204 from ${reporters.map((r) => r.prefix).join(',')}`;
    });

    await step('4 POST /crowd rate-limits one install (60 s)', async () => {
      const { status, body } = await postCrowd(base, reporters[0].uplink, reporters[0].prefix);
      assert(status === 429, `expected 429, got ${status} ${body}`);
      return `429 ${JSON.parse(body).error}`;
    });

    let heat;
    let frameHex;
    await step('5 GET /heatmap returns the signed snapshot', async () => {
      const res = await fetch(`${base}/heatmap`);
      assert(res.status === 200, `expected 200, got ${res.status}`);
      heat = await res.json();
      assert(
        JSON.stringify(Object.keys(heat).sort()) === JSON.stringify(EXPECTED_HEATMAP_KEYS),
        `keys ${Object.keys(heat).sort().join(',')}`,
      );
      assert(heat.version === 1, `version=${heat.version}`);
      assert(heat.zone_count === 32, `zone_count=${heat.zone_count}`);
      assert(heat.ttl_sec === 300, `ttl_sec=${heat.ttl_sec}`);
      // `reemit_sec` is the cache/re-emit interval this server actually runs on, so the body must agree
      // with /health (HEAT-REEMIT-FIELD: it used to hardcode `HEAT_CONSTANTS.reemitSec` and diverge from
      // the configured HEAT_REEMIT_SEC). It is envelope metadata, not part of the signed frame.
      assert(heat.reemit_sec === REEMIT_SEC, `reemit_sec=${heat.reemit_sec} != /health ${health.reemit_sec}`);
      assert(heat.reemit_sec === health.reemit_sec, 'body and /health disagree on reemit_sec');
      assert(/^[0-9a-f]+$/.test(heat.frame_hex), 'frame_hex is not lowercase hex');
      assert(
        Buffer.from(heat.frame_hex, 'hex').toString('base64') === heat.frame_b64,
        'frame_b64 is not base64(frame_hex)',
      );
      frameHex = heat.frame_hex;
      const bytes = Buffer.from(frameHex, 'hex').length;
      assert(bytes === 126, `frame is ${bytes} B, expected 126 B for 32 zones at hop 0`);
      assert(heat.snapshot_at <= nowSec() + HEAT_CONSTANTS.maxClockSkewSec, 'snapshot_at is in the future');
      return (
        `200 frame=${bytes} B snapshot_at=${heat.snapshot_at} (${hexLen(frameHex)} hex chars) ` +
        `reemit_sec=${heat.reemit_sec} == /health`
      );
    });

    await step('6 frame verifies as the phones verify it', async () => {
      const decoded = decodeHeatmapFrame(Buffer.from(frameHex, 'hex'), orgKeys, { nowSec: nowSec() });
      assert(decoded.ok, `decode failed: ${decoded.reason}`);
      const f = decoded.frame;
      assert(f.kind === HEAT_CONSTANTS.kindHeatmap, `kind=${f.kind}`);
      assert(f.keyId === 1, `keyId=${f.keyId}`);
      assert(f.hopCount === 0 && f.trace.length === 0, `hopCount=${f.hopCount}`);
      assert(f.snapshotAt === f.createdAt, 'snapshot_at != header created_at');
      assert(f.ttlSec === 300, `ttlSec=${f.ttlSec}`);
      assert(f.zoneCount === 32, `zoneCount=${f.zoneCount}`);
      assert(f.levels[0] === 3, `zone 0 level=${f.levels[0]}, expected 3 (crowdsourced)`);
      return `ok key_id=${f.keyId} kind=0x06 zone0=${f.levels[0]} msg_id=${f.msgId} src_id=${f.srcId}`;
    });

    let hop1;
    await step('7 hop-1 and hop-2 relay stay verifiable (the BLE path)', async () => {
      const frame = Buffer.from(frameHex, 'hex');
      const relayA = crypto.randomBytes(8);
      const relayB = crypto.randomBytes(8);
      hop1 = relayHeatmapFrame(frame, relayA);
      const decoded1 = decodeHeatmapFrame(hop1, orgKeys, { nowSec: nowSec() });
      assert(decoded1.ok, `hop-1 decode failed: ${decoded1.reason}`);
      assert(decoded1.frame.hopCount === 1, `hopCount=${decoded1.frame.hopCount}`);
      assert(decoded1.frame.trace.length === 1, `trace=${decoded1.frame.trace.length}`);
      assert(decoded1.frame.levels[0] === 3, `hop-1 zone 0 level=${decoded1.frame.levels[0]}`);
      const hop2 = relayHeatmapFrame(hop1, relayB);
      const decoded2 = decodeHeatmapFrame(hop2, orgKeys, { nowSec: nowSec() });
      assert(decoded2.ok, `hop-2 decode failed: ${decoded2.reason}`);
      assert(decoded2.frame.hopCount === 2, `hopCount=${decoded2.frame.hopCount}`);
      let threw = false;
      try {
        relayHeatmapFrame(hop2, crypto.randomBytes(8));
      } catch {
        threw = true;
      }
      assert(threw, 'a third relay was allowed past max_hops=2');
      return `hop1=${decoded1.frame.trace[0]} hop2=+${decoded2.frame.trace[1]} bytes=${hop1.length}/${hop2.length} hop3 refused`;
    });

    await step('8 an offline phone applies the relayed frame', async () => {
      const store = new HeatmapClientStore({ orgKeys });
      const applied = store.applyFrame(hop1, nowSec());
      assert(applied.ok, `applyFrame failed: ${applied.reason}`);
      assert(applied.applied === true, `applied=${applied.applied} (${applied.reason})`);
      assert(applied.frame.levels[0] === 3, `zone 0 level=${applied.frame.levels[0]}`);
      const again = store.applyFrame(hop1, nowSec());
      assert(again.applied === false && again.reason === 'not_newer', `replay applied=${again.applied}`);
      return `applied zone0=${applied.frame.levels[0]} hop=${applied.frame.hopCount}; replay ignored (not_newer)`;
    });

    await step('9 an empty org_keys.json (Release, AUDIT-1) rejects the frame', async () => {
      const release = decodeHeatmapFrame(Buffer.from(frameHex, 'hex'), new Map(), { nowSec: nowSec() });
      assert(release.ok === false, 'frame verified without any trust anchor');
      assert(release.reason === 'unknown_key_id', `reason=${release.reason}`);
      return `dropped with ${release.reason}, as AUDIT-1 predicts`;
    });

    await step('10 the snapshot is cached for reemit_sec, then re-signed', async () => {
      const cached = await (await fetch(`${base}/heatmap`)).json();
      assert(cached.frame_hex === frameHex, 'a second GET inside reemit_sec rebuilt the frame');
      await new Promise((r) => setTimeout(r, REEMIT_SEC * 1000 + 400));
      const fresh = await (await fetch(`${base}/heatmap`)).json();
      assert(fresh.frame_hex !== frameHex, 'the frame was not re-signed after reemit_sec');
      const decoded = decodeHeatmapFrame(Buffer.from(fresh.frame_hex, 'hex'), orgKeys, { nowSec: nowSec() });
      assert(decoded.ok, `re-signed frame failed to verify: ${decoded.reason}`);
      assert(decoded.frame.snapshotAt > heat.snapshot_at, `snapshot_at did not advance (${decoded.frame.snapshotAt})`);
      frameHex = fresh.frame_hex;
      return `cached within ${REEMIT_SEC}s, new msg_id=${decoded.frame.msgId} snapshot_at=${decoded.frame.snapshotAt}`;
    });

    await step('11 the frame expires after ttl_sec=300', async () => {
      const decoded = decodeHeatmapFrame(Buffer.from(frameHex, 'hex'), orgKeys, {});
      assert(decoded.ok, `decode without a clock failed: ${decoded.reason}`);
      const atTtl = decodeHeatmapFrame(Buffer.from(frameHex, 'hex'), orgKeys, {
        nowSec: decoded.frame.createdAt + 300,
      });
      assert(atTtl.ok, `frame rejected at exactly ttl (${atTtl.reason})`);
      const expired = decodeHeatmapFrame(Buffer.from(frameHex, 'hex'), orgKeys, {
        nowSec: decoded.frame.createdAt + 301,
      });
      assert(expired.ok === false, 'frame still verified at ttl+1');
      assert(expired.reason === 'expired', `reason=${expired.reason}`);
      return `valid at snapshot_at+300, ${expired.reason} at +301`;
    });

    await step('12 POST /organizer overrides a zone in the next snapshot', async () => {
      const unauthorized = await fetch(`${base}/organizer`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ zone_id: 0, level: 4 }),
      });
      assert(unauthorized.status === 403, `no bearer: expected 403, got ${unauthorized.status}`);
      const res = await fetch(`${base}/organizer`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: `Bearer ${ORGANIZER_TOKEN}` },
        body: JSON.stringify({ zone_id: 0, level: 4 }),
      });
      assert(res.status === 204, `expected 204, got ${res.status} ${await res.text()}`);
      const after = await (await fetch(`${base}/heatmap`)).json();
      const decoded = decodeHeatmapFrame(Buffer.from(after.frame_hex, 'hex'), orgKeys, { nowSec: nowSec() });
      assert(decoded.ok, `override frame failed to verify: ${decoded.reason}`);
      assert(decoded.frame.levels[0] === 4, `zone 0 level=${decoded.frame.levels[0]}, expected 4`);
      return `403 without bearer; zone0 3 -> ${decoded.frame.levels[0]} immediately (cache invalidated)`;
    });

    await step('13 HEAT_GRID unset: /grid is an unknown path', async () => {
      const get = await fetch(`${base}/grid?cell=${cellIdOf(44_476_798, 26_062_843)}`);
      assert(get.status === 404, `expected 404, got ${get.status}`);
      assert((await get.json()).error === 'not_found', 'GET /grid must answer like any unknown path');
      const sent = await fetch(`${base}/grid`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ cell_id: cellIdOf(44_476_798, 26_062_843), level: 3 }),
      });
      assert(sent.status === 404, `expected 404, got ${sent.status}`);
      const h = await (await fetch(`${base}/health`)).json();
      assert(h.grid === undefined, '/health must not advertise a grid that is not enabled');
      return '404 not_found on GET and POST /grid; /health has no grid fields';
    });

    // HEAT-GRID v2 happy path (docs/spec/HEAT-GRID.md §4, §7 phase 1). Its own server on its own port, because the
    // flag is process-wide and steps 1-13 must keep proving that the flag-off surface is untouched.
    await step('14 HEAT_GRID=1: 3 v2 uplinks -> GET /grid region frame', async () => {
      const gridPort = await freePort();
      const grid = await startServer(gridPort, { HEAT_GRID: '1' });
      try {
        const haloCell = cellIdOf(44_476_798, 26_062_843); // §2.2 venue_halo_real_center
        const health = await (await fetch(`${grid.base}/health`)).json();
        assert(health.grid === true, `grid=${health.grid}`);
        assert(health.zone_count === 32, `zone_count=${health.zone_count}`);
        assert(health.reemit_sec === REEMIT_SEC, `reemit_sec=${health.reemit_sec}`);

        const empty = await fetch(`${grid.base}/grid?cell=${haloCell}`);
        assert(empty.status === 404, `an empty region must be 404, got ${empty.status}`);

        // 3 distinct installs from 3 distinct /24s: the floor is 3 DISTINCT installs, and the IP-prefix Sybil rule
        // needs 2 prefixes, so this is the smallest crowd that may publish.
        const seedHexes = ['d1', 'd2', 'd3'].map((s) => s.repeat(32));
        const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
        let lastBody = null;
        for (let i = 0; i < 3; i += 1) {
          const { privateKey, publicKey } = keyFromSeed(seedHexes[i]);
          lastBody = signGridUplink({
            cell_id: haloCell,
            level: 3,
            people_bucket: 3,
            window_end: nowSec(),
            privateKey,
            publicKey,
          });
          const res = await fetch(`${grid.base}/grid`, {
            method: 'POST',
            headers: { 'content-type': 'application/json', 'cf-connecting-ip': ips[i] },
            body: JSON.stringify(lastBody),
          });
          assert(res.status === 204, `v2 install ${i} expected 204, got ${res.status} ${await res.text()}`);
        }
        const repeat = await fetch(`${grid.base}/grid`, {
          method: 'POST',
          headers: { 'content-type': 'application/json', 'cf-connecting-ip': ips[0] },
          body: JSON.stringify(lastBody),
        });
        assert(repeat.status === 429, `a repeat install expected 429, got ${repeat.status}`);

        const res = await fetch(`${grid.base}/grid?cell=${haloCell}`);
        const raw = await res.text();
        assert(res.status === 200, `expected 200, got ${res.status} ${raw}`);
        const body = JSON.parse(raw);
        assert(
          JSON.stringify(Object.keys(body).sort()) === JSON.stringify(EXPECTED_GRID_KEYS),
          `keys ${Object.keys(body).sort().join(',')}`,
        );
        assert(body.version === 2, `version=${body.version}`);
        assert(body.ttl_sec === 300, `ttl_sec=${body.ttl_sec}`);
        assert(body.reemit_sec === REEMIT_SEC, `reemit_sec=${body.reemit_sec} != /health ${health.reemit_sec}`);
        assert(body.cell_count === 1, `cell_count=${body.cell_count}`);
        assert(
          Buffer.from(body.frame_hex, 'hex').toString('base64') === body.frame_b64,
          'frame_b64 is not base64(frame_hex)',
        );
        const bytes = Buffer.from(body.frame_hex, 'hex').length;
        assert(bytes === 116, `frame is ${bytes} B, expected 116 B for 1 cell at hop 0`);

        const decoded = decodeGridFrame(Buffer.from(body.frame_hex, 'hex'), orgKeys, { nowSec: nowSec() });
        assert(decoded.ok, `v2 decode failed: ${decoded.reason}`);
        assert(decoded.frame.payloadVer === 2, `payloadVer=${decoded.frame.payloadVer}`);
        assert(decoded.frame.keyId === 1, `keyId=${decoded.frame.keyId}`);
        assert(decoded.frame.ttlSec === 300, `ttlSec=${decoded.frame.ttlSec}`);
        const cell = decoded.frame.cells.find((c) => c.cellId === haloCell);
        assert(cell, 'the frame does not contain the requested cell');
        assert(cell.level === 3, `cell level=${cell.level}, expected 3`);
        assert(cell.reporterBucket === 0, `reporterBucket=${cell.reporterBucket}`);
        // Version separation in both directions: the v2 frame is not a v1 HEATMAP frame.
        const asV1 = decodeHeatmapFrame(Buffer.from(body.frame_hex, 'hex'), orgKeys, { nowSec: nowSec() });
        assert(asV1.ok === false && asV1.reason === 'bad_payload_ver', `v2 read as v1: ${JSON.stringify(asV1)}`);

        const after = await (await fetch(`${grid.base}/health`)).json();
        assert(after.grid_cell_count === 1, `grid_cell_count=${after.grid_cell_count}`);
        return (
          `204 x3 then 429; 200 cell=${haloCell} level=${cell.level} bucket=${cell.reporterBucket} ` +
          `frame=${bytes} B ttl=300 reemit=${body.reemit_sec} grid_cell_count=${after.grid_cell_count}`
        );
      } finally {
        await stopServer(grid.child);
      }
    });
  } finally {
    await stopServer(server.child);
  }

  const failed = steps.filter((s) => !s.ok);
  console.log('');
  console.log(
    `${steps.length - failed.length}/${steps.length} steps passed on node ${process.versions.node} ` +
      `(${process.platform}/${process.arch}), server pid ${server.child.pid ?? 'n/a'} closed`,
  );
  if (failed.length) {
    console.log('failed:');
    for (const s of failed) console.log(`  - ${s.title}: ${s.detail}`);
    process.exitCode = 1;
  }
}

function hexLen(hex) {
  return hex.length;
}

await main();
