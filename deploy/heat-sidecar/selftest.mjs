#!/usr/bin/env node
/**
 * HEAT-SIDECAR selftest — proves, on ONE machine with no root, no systemd, no nginx and no live
 * host, exactly what `deploy/heat-sidecar/install.sh` changes on the origin:
 *
 *   503 heat_not_deployed   (the desk's answer today, measured live on linkup.zuik.us.to)
 *        -> 200 {zones:[…], upstream_frame_verified:true}   (after the sidecar is running)
 *
 * It builds the organizer release layout the installer expects (`<prefix>/<release>/…` plus the
 * `current` symlink), starts the heat service through that symlink — the exact ExecStart of the
 * shipped unit — and drives the desk through `createOrgServer()`, the factory the deployed
 * `server/org/server.mjs` runs. Nothing is written outside a temp directory.
 *
 *   node deploy/heat-sidecar/selftest.mjs        # exit 0 = every step passed
 */

import { spawn } from 'node:child_process';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { decodeHeatmapFrame, keyFromSeed } from '../../core/heatmap/heatmap.mjs';
import { createOrgServer } from '../../server/org/server.mjs';

const KIT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(KIT_DIR, '../..');

/** The release payload deploy/org stages; only what the heat service reads at boot is copied. */
const PAYLOAD = [
  'server/heatmap/server.mjs',
  'core/heatmap/heatmap.mjs',
  'core/heatmap/grid.mjs',
  'fixtures/map/heat_zones.json',
];

/** A fixed organizer seed for the run: the sidecar reuses it, so the desk can verify the frame. */
const ORG_SEED = '3a'.repeat(32);
const DESK_TOKEN = 'selftest-desk-bootstrap-token-0123456789';
const HEAT_TOKEN = 'selftest-heat-organizer-token-0123456789';

let failures = 0;
function step(n, label, detail) {
  process.stdout.write(`PASS ${String(n).padStart(2, ' ')} ${label.padEnd(58)} ${detail}\n`);
}
function fail(n, label, detail) {
  failures += 1;
  process.stdout.write(`FAIL ${String(n).padStart(2, ' ')} ${label.padEnd(58)} ${detail}\n`);
}
function check(n, label, condition, detail) {
  if (condition) step(n, label, detail);
  else fail(n, label, detail);
}

/** A port nobody is listening on: bind, read it, close. Used to reproduce "not deployed". */
function closedPort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      srv.close(() => resolve(port));
    });
  });
}

function copyPayload(root) {
  const release = path.join(root, 'release-selftest');
  for (const rel of PAYLOAD) {
    fs.mkdirSync(path.dirname(path.join(release, rel)), { recursive: true });
    fs.copyFileSync(path.join(REPO_ROOT, rel), path.join(release, rel));
  }
  fs.symlinkSync(release, path.join(root, 'current'));
  return { release, current: path.join(root, 'current') };
}

/**
 * Start the service the way the unit does: `/usr/bin/node <release>/current/server/heatmap/server.mjs`,
 * i.e. THROUGH the `current` symlink (HEAT-SIDECAR/D6 — a symlinked start used to exit 0 silently).
 */
function startSidecar(entry, env) {
  const child = spawn(process.execPath, [entry], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', (d) => { out += d; });
  child.stderr.on('data', (d) => { out += d; });
  const ready = new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`sidecar did not start: ${out}`)), 10_000);
    child.stdout.on('data', () => {
      const m = /listening on http:\/\/[^:]+:(\d+)/.exec(out);
      if (m) { clearTimeout(timer); resolve(Number(m[1])); }
    });
    child.once('exit', (code) => { clearTimeout(timer); reject(new Error(`sidecar exited ${code}: ${out}`)); });
  });
  return { child, ready, output: () => out };
}

function stopChild(child) {
  return new Promise((resolve) => {
    if (!child || child.exitCode !== null) { resolve(); return; }
    child.once('exit', resolve);
    child.kill('SIGTERM');
    setTimeout(() => { try { child.kill('SIGKILL'); } catch { /* already gone */ } }, 3000).unref();
  });
}

async function deskOn(heatUrl, zonesPath) {
  const desk = createOrgServer({
    host: '127.0.0.1',
    port: 0,
    dbPath: ':memory:',
    heatUrl,
    heatToken: HEAT_TOKEN,
    heatZonesPath: zonesPath,
    signingSeedHex: ORG_SEED,
    signingKeyId: 1,
    deskToken: DESK_TOKEN,
    log: () => {},
  });
  const { port } = await desk.start();
  return { base: `http://127.0.0.1:${port}`, close: () => { desk.server.close(); desk.close(); } };
}

async function getHeat(base) {
  const res = await fetch(`${base}/org/v1/heat`, { headers: { authorization: `Bearer ${DESK_TOKEN}` } });
  return { status: res.status, body: await res.json() };
}

async function main() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-heat-sidecar-'));
  const children = [];
  const desks = [];
  const cleanup = async () => {
    for (const c of children) await stopChild(c);
    for (const d of desks) { try { d.close(); } catch { /* already closed */ } }
    fs.rmSync(root, { recursive: true, force: true });
  };

  try {
    const { current } = copyPayload(root);
    const entry = path.join(current, 'server/heatmap/server.mjs');
    const zonesPath = path.join(current, 'fixtures/map/heat_zones.json');
    const keysPath = path.join(root, 'etc/linkup-heat/org_keys.json');
    const pk = keyFromSeed(ORG_SEED).publicKey;

    // The trust table `install.sh` derives: public half only.
    fs.mkdirSync(path.dirname(keysPath), { recursive: true });
    fs.writeFileSync(keysPath, `${JSON.stringify([{ key_id: 1, pk: pk.toString('hex') }], null, 2)}\n`, { mode: 0o644 });

    // --- 1. the desk today: nothing listening behind ORG_HEAT_URL -------------------------------
    const deadPort = await closedPort();
    const deadDesk = await deskOn(`http://127.0.0.1:${deadPort}`, zonesPath);
    desks.push(deadDesk);
    const before = await getHeat(deadDesk.base);
    check(1, 'desk with no sidecar: GET /org/v1/heat', before.status === 503
      && before.body.error === 'heat_not_deployed', `503 ${before.body.error} deployed=${before.body.deployed} reason=${before.body.reason}`);
    check(2, 'and it says why, in the words the desk shows', before.body.deployed === false
      && String(before.body.reason).startsWith('not_deployed:'), `base_url=${before.body.base_url} reason=${before.body.reason}`);
    check(3, 'and it invents no levels', before.body.zones === undefined,
      `zones key ${before.body.zones === undefined ? 'absent' : 'present'}`);

    // --- 2. the sidecar the installer starts ----------------------------------------------------
    const sidecarEnv = {
      ...process.env,
      HEAT_HOST: '127.0.0.1',
      HEAT_PORT: '0',
      HEAT_SIGNING_KEY_ID: '1',
      HEAT_SIGNING_SEED_HEX: ORG_SEED,
      HEAT_ORGANIZER_TOKEN: HEAT_TOKEN,
      HEAT_TRUSTED_PROXIES: '127.0.0.1,::1',
      HEAT_ZONES_PATH: zonesPath,
      HEAT_ORG_KEYS_PATH: keysPath,
    };
    delete sidecarEnv.HEAT_GRID;
    delete sidecarEnv.HEAT_REEMIT_SEC;
    const sidecar = startSidecar(entry, sidecarEnv);
    children.push(sidecar.child);
    const heatPort = await sidecar.ready;

    const health = await (await fetch(`http://127.0.0.1:${heatPort}/health`)).json();
    check(4, 'sidecar starts through the release `current` symlink', health.ok === true
      && health.service === 'linkup-uplink', `pid ${sidecar.child.pid} /health ${JSON.stringify(health)}`);
    check(5, 'the zone table came from the organizer release', health.zone_count === 32,
      `zone_count=${health.zone_count} key_id=${health.key_id}`);

    const snap = await (await fetch(`http://127.0.0.1:${heatPort}/heatmap`)).json();
    const frameBytes = Buffer.from(snap.frame_hex, 'hex');
    const decoded = decodeHeatmapFrame(snap.frame_hex, new Map([[1, pk]]), { nowSec: snap.snapshot_at });
    check(6, 'GET /heatmap is the signed HEATMAP frame the phones read', frameBytes.length === 126
      && decoded.ok === true, `frame=${frameBytes.length} B headers verify key_id=${decoded.ok ? decoded.payload?.keyId ?? 1 : '?'} snapshot_at=${snap.snapshot_at}`);

    // --- 3. the same desk, now that the sidecar answers --------------------------------------
    const liveDesk = await deskOn(`http://127.0.0.1:${heatPort}`, zonesPath);
    desks.push(liveDesk);
    const after = await getHeat(liveDesk.base);
    check(7, 'desk with the sidecar: GET /org/v1/heat', after.status === 200,
      `200 zones=${Array.isArray(after.body.zones) ? after.body.zones.length : 'none'} upstream_frame_verified=${after.body.upstream_frame_verified}`);
    check(8, 'the desk VERIFIES the frame instead of re-signing it', after.body.upstream_frame_verified === true
      && after.body.resigned === false, `shares the organizer key (key_id 1) -> resigned=${after.body.resigned}`);
    check(9, 'every zone carries a level, not an estimate', Array.isArray(after.body.zones)
      && after.body.zones.length === 32 && after.body.zones.every((z) => 'level' in z),
    `zone0=${JSON.stringify(after.body.zones?.[0])}`);

    // --- 4. the organizer override still works through the desk --------------------------------
    const override = await fetch(`${liveDesk.base}/org/v1/heat/0`, {
      method: 'POST',
      headers: { authorization: `Bearer ${DESK_TOKEN}`, 'content-type': 'application/json' },
      body: JSON.stringify({ level: 4 }),
    });
    const overrideBody = await override.json();
    const overridden = await getHeat(liveDesk.base);
    check(10, 'POST /org/v1/heat/0 steers the next snapshot', override.status === 200
      && overrideBody.forwarded === true
      && overridden.body.zones?.find((z) => z.zone_id === 0)?.level === 4,
    `level -> ${overridden.body.zones?.find((z) => z.zone_id === 0)?.level}`);

    // --- 5. stop it: the desk must go back to "not deployed", not to a stale lie ---------------
    await stopChild(sidecar.child);
    children.length = 0;
    const goneDesk = await deskOn(`http://127.0.0.1:${heatPort}`, zonesPath);
    desks.push(goneDesk);
    const gone = await getHeat(goneDesk.base);
    check(11, 'sidecar stopped: a fresh desk says heat is not deployed', gone.status === 503
      && gone.body.error === 'heat_not_deployed', `503 ${gone.body.error} reason=${gone.body.reason}`);

    process.stdout.write(`\n${failures === 0 ? `${11 - failures}/11 steps passed` : `${failures} step(s) FAILED`} on node ${process.version} (${process.platform}/${process.arch})\n`);
    process.stdout.write('What this proves: the desk\'s 503 heat_not_deployed is a missing service, not a broken desk, and\n');
    process.stdout.write('starting server/heatmap/server.mjs next to it turns that answer into zones[] with the frame\n');
    process.stdout.write('verified. What it does NOT prove: the nginx include, TLS, or the live host (docs/ops/HEAT-SIDECAR.md §5).\n');
    return failures === 0 ? 0 : 1;
  } finally {
    await cleanup();
  }
}

const code = await main().catch((err) => {
  process.stderr.write(`selftest crashed: ${err?.stack || err}\n`);
  return 1;
});
process.exit(code);
