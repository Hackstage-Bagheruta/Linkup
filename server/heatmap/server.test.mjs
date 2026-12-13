import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  HEAT_CONSTANTS,
  decodeHeatmapFrame,
  keyFromSeed,
  signUplink,
} from '../../core/heatmap/heatmap.mjs';
import { cellIdOf } from '../../core/heatmap/grid.mjs';
import {
  GRID_UPLINK_DOMAIN,
  GRID_UPLINK_PREIMAGE_LEN,
  createHeatServer,
  decodeGridFrame,
  DEMO_SIGNING_SEED_HEX,
  gridUplinkSignedBytes,
  parseGridFlag,
  parseReemitSec,
  DEFAULT_TRUSTED_PROXIES,
  isTrustedProxy,
  normalizeIp,
  parseTrustedProxies,
  regionOfCell,
  resolveClientIp,
  signGridUplink,
  verifyGridUplink,
} from './server.mjs';

const T0 = 1_797_100_000;

/**
 * Public-keys-only trust table for the tests. `ios/LinkUp/Resources/org_keys.json` ships empty
 * (AUDIT-1), so a deployment/test must point at its own table (`HEAT_ORG_KEYS_PATH`).
 */
const TEST_DIR = path.dirname(fileURLToPath(import.meta.url));
const TEST_ORG_KEYS_PATH = path.join(TEST_DIR, 'fixtures/org_keys.test.json');
/** The CLI entry point (`node server/heatmap/server.mjs`), started for real by the env regression test. */
const SERVER_PATH = path.join(TEST_DIR, 'server.mjs');

const orgKey = () => keyFromSeed(DEMO_SIGNING_SEED_HEX);

function makeBody(ts, mid = '0123456789abcdef') {
  return {
    v: 1,
    mid,
    ts,
    n: crypto.randomBytes(12).toString('base64url'),
    c: crypto.randomBytes(32).toString('base64url'),
  };
}

test('HEAT-1 reference server', async (t) => {
  let clock = T0;
  const org = keyFromSeed(DEMO_SIGNING_SEED_HEX);
  const install = keyFromSeed('11'.repeat(32));
  const heat = createHeatServer({
    port: 0,
    orgKeysPath: TEST_ORG_KEYS_PATH,
    now: () => clock,
    nowMs: () => clock * 1000,
    organizerToken: 'test-token',
    log: () => {},
  });
  const { port } = await heat.start();
  const base = `http://127.0.0.1:${port}`;
  t.after(() => heat.server.close());

  const post = (path, body) =>
    fetch(base + path, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(body),
    });

  await t.test('health', async () => {
    const res = await fetch(base + '/health');
    assert.equal(res.status, 200);
    assert.equal((await res.json()).zone_count, 32);
  });

  await t.test('POST /crowd accepts a signed uplink, then rate-limits it', async () => {
    const uplink = signUplink({
      zone_id: 0,
      level: 2,
      people_range_bucket: 2,
      window_end: clock,
      privateKey: install.privateKey,
      publicKey: install.publicKey,
    });
    const first = await post('/crowd', uplink);
    assert.equal(first.status, 204);
    const second = await post('/crowd', uplink);
    assert.equal(second.status, 429, 'one accepted report per install per 60 s');
  });

  await t.test('POST /crowd rejects a bad signature', async () => {
    const uplink = signUplink({
      zone_id: 1,
      level: 1,
      people_range_bucket: 1,
      window_end: clock,
      privateKey: install.privateKey,
      publicKey: install.publicKey,
    });
    uplink.sig = uplink.sig.replace(/.$/, (ch) => (ch === '0' ? '1' : '0'));
    const res = await post('/crowd', uplink);
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'bad_signature');
  });

  await t.test('POST /organizer requires the env token and wins in the snapshot', async () => {
    const body = { zone_id: 3, level: 4, updated_at: clock };
    let res = await post('/organizer', body);
    assert.equal(res.status, 403);

    res = await fetch(`${base}/organizer`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', authorization: 'Bearer test-token' },
      body: JSON.stringify(body),
    });
    assert.equal(res.status, 204);

    clock += HEAT_CONSTANTS.reemitSec; // next GET builds a fresh signed snapshot
    res = await fetch(`${base}/heatmap`);
    const json = await res.json();
    const decoded = decodeHeatmapFrame(json.frame_hex, new Map([[1, org.publicKey]]), { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.levels[3], 4, 'fresh organizer level wins');
  });

  await t.test('GET /heatmap returns a verifiable signed HEATMAP frame', async () => {
    const res = await fetch(base + '/heatmap');
    assert.equal(res.status, 200);
    const json = await res.json();
    assert.equal(json.zone_count, 32);
    assert.equal(json.ttl_sec, HEAT_CONSTANTS.ttlSec);
    assert.equal(json.reemit_sec, HEAT_CONSTANTS.reemitSec);
    assert.equal(Buffer.from(json.frame_hex, 'hex').toString('base64'), json.frame_b64);

    const decoded = decodeHeatmapFrame(json.frame_hex, new Map([[1, org.publicKey]]), { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.zoneCount, 32);
    assert.equal(decoded.frame.kind, HEAT_CONSTANTS.kindHeatmap);
    assert.equal(decoded.frame.ttlSec, HEAT_CONSTANTS.ttlSec);
    assert.equal(decoded.frame.levels.length, 32);
  });

  await t.test('NET-LOC mailbox PUT/GET round-trip, latest wins, TTL 120 s', async () => {
    const mailbox = 'ab'.repeat(16);
    const first = makeBody(clock);
    let res = await fetch(`${base}/loc/${mailbox}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(first),
    });
    assert.equal(res.status, 204);

    res = await fetch(`${base}/loc/${mailbox}`);
    assert.equal(res.status, 200);
    assert.deepEqual(await res.json(), first);

    const second = makeBody(clock, 'fedcba9876543210');
    res = await fetch(`${base}/loc/${mailbox}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(second),
    });
    assert.equal(res.status, 204);
    res = await fetch(`${base}/loc/${mailbox}`);
    assert.deepEqual(await res.json(), second, 'only the latest body per mailbox');

    clock += 121; // beyond the 120 s TTL
    res = await fetch(`${base}/loc/${mailbox}`);
    assert.equal(res.status, 404);
    clock -= 121;
  });

  await t.test('NET-LOC rejects malformed bodies and paths', async () => {
    let res = await fetch(`${base}/loc/${'cd'.repeat(16)}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ v: 1, mid: 'x', ts: clock, n: '', c: '' }),
    });
    assert.equal(res.status, 400);

    res = await fetch(`${base}/loc/not-a-mailbox`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(makeBody(clock)),
    });
    assert.equal(res.status, 404);
  });

  await t.test('routing: 405 + Allow on a known path, 404 on an unknown one', async () => {
    let res = await fetch(`${base}/health`, { method: 'DELETE' });
    assert.equal(res.status, 405);
    assert.equal((await res.json()).error, 'method_not_allowed');
    assert.equal(res.headers.get('allow'), 'GET, OPTIONS');

    res = await fetch(`${base}/crowd`, { method: 'PUT' });
    assert.equal(res.status, 405);
    assert.equal(res.headers.get('allow'), 'POST, OPTIONS');

    res = await fetch(`${base}/nope`);
    assert.equal(res.status, 404);
    assert.equal((await res.json()).error, 'not_found');
  });

  await t.test('body caps: /crowd over 4 KiB and /loc over 2 KiB answer 413', async () => {
    const bigCrowd = { v: 1, pad: 'x'.repeat(5000) };
    let res = await post('/crowd', bigCrowd);
    assert.equal(res.status, 413);
    assert.equal((await res.json()).error, 'body_too_large');

    res = await fetch(`${base}/loc/${'ef'.repeat(16)}`, {
      method: 'PUT',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ v: 1, mid: 'x', ts: clock, n: 'y'.repeat(3000), c: 'z' }),
    });
    assert.equal(res.status, 413);
  });

  await t.test('/health advertises the service name', async () => {
    const res = await fetch(base + '/health');
    const body = await res.json();
    assert.equal(body.service, 'linkup-uplink');
    assert.equal(body.key_id, 1);
  });
});

test('client IP behind a proxy: CF-Connecting-IP only from a trusted hop', async (t) => {
  const fake = (peerAddress, cfHeader) => ({
    socket: { remoteAddress: peerAddress },
    headers: cfHeader === undefined ? {} : { 'cf-connecting-ip': cfHeader },
  });

  await t.test('normalizeIp / isTrustedProxy / parseTrustedProxies', () => {
    assert.equal(normalizeIp('::ffff:198.51.100.7'), '198.51.100.7');
    assert.equal(normalizeIp('[::1]'), '::1');
    assert.equal(normalizeIp(undefined), '');
    assert.equal(isTrustedProxy('127.0.0.1', DEFAULT_TRUSTED_PROXIES), true);
    assert.equal(isTrustedProxy('::1', DEFAULT_TRUSTED_PROXIES), true);
    assert.equal(isTrustedProxy('198.51.100.7', DEFAULT_TRUSTED_PROXIES), false);
    assert.equal(isTrustedProxy('10.2.3.4', ['10.2.']), true);
    assert.equal(isTrustedProxy('11.2.3.4', ['10.2.']), false);
    assert.deepEqual(parseTrustedProxies(undefined), [...DEFAULT_TRUSTED_PROXIES]);
    assert.deepEqual(parseTrustedProxies(''), [], 'an empty value trusts no hop');
    assert.deepEqual(parseTrustedProxies('127.0.0.1, ::1'), ['127.0.0.1', '::1']);
  });

  await t.test('header from an untrusted peer is ignored', () => {
    const resolved = resolveClientIp(fake('198.51.100.7', '203.0.113.9'), DEFAULT_TRUSTED_PROXIES);
    assert.deepEqual(resolved, { ip: '198.51.100.7', viaProxy: false });
  });

  await t.test('header from a trusted loopback peer wins', () => {
    const resolved = resolveClientIp(fake('127.0.0.1', '203.0.113.9'), DEFAULT_TRUSTED_PROXIES);
    assert.deepEqual(resolved, { ip: '203.0.113.9', viaProxy: true });
  });

  await t.test('garbage or missing header falls back to the peer address', () => {
    assert.deepEqual(resolveClientIp(fake('127.0.0.1', 'not-an-ip'), DEFAULT_TRUSTED_PROXIES), {
      ip: '127.0.0.1',
      viaProxy: false,
    });
    assert.deepEqual(resolveClientIp(fake('127.0.0.1'), DEFAULT_TRUSTED_PROXIES), {
      ip: '127.0.0.1',
      viaProxy: false,
    });
    assert.deepEqual(resolveClientIp(fake('::ffff:127.0.0.1', '203.0.113.9'), ['127.0.0.1']), {
      ip: '203.0.113.9',
      viaProxy: true,
    });
  });
});

test('the trusted proxy IP feeds the Sybil IP-prefix rules', async (t) => {
  const org = keyFromSeed(DEMO_SIGNING_SEED_HEX);
  const orgKeys = new Map([[1, org.publicKey]]);
  let clock = T0;

  const heat = createHeatServer({
    port: 0,
    orgKeysPath: TEST_ORG_KEYS_PATH,
    now: () => clock,
    nowMs: () => clock * 1000,
    log: () => {},
  });
  const { port } = await heat.start();
  const base = `http://127.0.0.1:${port}`;
  t.after(() => heat.server.close());

  const report = (seedHex, zoneId, cfIp) =>
    fetch(`${base}/crowd`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', 'cf-connecting-ip': cfIp },
      body: JSON.stringify(
        signUplink({
          zone_id: zoneId,
          level: 3,
          people_range_bucket: 3,
          window_end: clock,
          ...keyFromSeed(seedHex),
        }),
      ),
    });

  const levelOf = async (zoneId) => {
    clock += HEAT_CONSTANTS.reemitSec;
    const json = await (await fetch(`${base}/heatmap`)).json();
    const decoded = decodeHeatmapFrame(json.frame_hex, orgKeys, { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    return decoded.frame.levels[zoneId];
  };

  await t.test('three Cloudflare client IPs in three /24s publish a level', async () => {
    const seeds = ['21'.repeat(32), '22'.repeat(32), '23'.repeat(32)];
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    for (let i = 0; i < 3; i += 1) {
      const res = await report(seeds[i], 5, ips[i]);
      assert.equal(res.status, 204);
    }
    assert.equal(await levelOf(5), 3);
  });

  await t.test('three client IPs inside one /24 stay unknown (Sybil cap)', async () => {
    const seeds = ['31'.repeat(32), '32'.repeat(32), '33'.repeat(32)];
    const ips = ['198.51.100.7', '198.51.100.8', '198.51.100.9'];
    for (let i = 0; i < 3; i += 1) {
      const res = await report(seeds[i], 6, ips[i]);
      assert.equal(res.status, 204);
    }
    assert.equal(await levelOf(6), null, 'decoded `null` == unknown nibble 0x0F');
  });

  await t.test('without a trusted hop the header is ignored, so 3 /24s collapse to loopback', async () => {
    const noProxy = createHeatServer({
      port: 0,
      orgKeysPath: TEST_ORG_KEYS_PATH,
      trustedProxies: [],
      now: () => clock,
      nowMs: () => clock * 1000,
      log: () => {},
    });
    const other = await noProxy.start();
    const otherBase = `http://127.0.0.1:${other.port}`;
    t.after(() => noProxy.server.close());

    const seeds = ['41'.repeat(32), '42'.repeat(32), '43'.repeat(32)];
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    for (let i = 0; i < 3; i += 1) {
      const res = await fetch(`${otherBase}/crowd`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', 'cf-connecting-ip': ips[i] },
        body: JSON.stringify(
          signUplink({
            zone_id: 7,
            level: 3,
            people_range_bucket: 3,
            window_end: clock,
            ...keyFromSeed(seeds[i]),
          }),
        ),
      });
      assert.equal(res.status, 204);
    }
    clock += HEAT_CONSTANTS.reemitSec;
    const json = await (await fetch(`${otherBase}/heatmap`)).json();
    const decoded = decodeHeatmapFrame(json.frame_hex, orgKeys, { nowSec: clock });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.levels[7], null, 'loopback only => one prefix => unknown');
  });
});

/**
 * Start the real CLI (`node server/heatmap/server.mjs`) on port 0 and resolve once it logs the bound port.
 * `stdout()` returns everything the child has printed so far, so a test can assert on single log lines.
 */
async function spawnCli(t, extraEnv = {}, entry = SERVER_PATH) {
  const env = { ...process.env, HEAT_PORT: '0', HEAT_ORG_KEYS_PATH: TEST_ORG_KEYS_PATH };
  delete env.HEAT_REEMIT_SEC; // ambient env must not leak into the "nothing configured" case
  delete env.HEAT_GRID; // ... and must not switch the v2 routes on behind a test's back
  Object.assign(env, extraEnv);

  const child = spawn(process.execPath, [entry], { env, stdio: ['ignore', 'pipe', 'pipe'] });
  let stdout = '';
  let stderr = '';
  child.stdout.setEncoding('utf8');
  child.stderr.setEncoding('utf8');
  child.stdout.on('data', (d) => { stdout += d; });
  child.stderr.on('data', (d) => { stderr += d; });

  const port = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`server did not start in time: ${stdout}${stderr}`)), 10_000);
    child.stdout.on('data', () => {
      const m = /listening on http:\/\/[^:]+:(\d+)/.exec(stdout);
      if (m) {
        clearTimeout(timer);
        resolve(Number(m[1]));
      }
    });
    child.once('exit', (code) => {
      clearTimeout(timer);
      reject(new Error(`server exited early (${code}): ${stdout}${stderr}`));
    });
  });
  t.after(() => child.kill('SIGKILL'));
  return { base: `http://127.0.0.1:${port}`, stdout: () => stdout, output: () => stdout + stderr };
}

/**
 * HEAT-SIDECAR [D6]: a deployment starts the entry point through a release symlink
 * (`/opt/linkup-org/current/server/heatmap/server.mjs`, `deploy/heat-sidecar/linkup-heat.service.in`), and
 * `current` -> `<release-id>`. Node only puts the entry point's realpath in `argv[1]` with
 * `--preserve-symlinks-main`, so the old `path.resolve(argv[1]) === fileURLToPath(import.meta.url)` test
 * was false through a symlink: the process started, opened no port, printed nothing and exited 0, which
 * `Restart=always` reads as a healthy unit. This starts the CLI exactly that way and requires an answer.
 */
test('the CLI starts through a symlinked entry point (the release `current` layout)', async (t) => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'linkup-heat-symlink-'));
  const linked = path.join(dir, 'server.mjs');
  fs.symlinkSync(SERVER_PATH, linked);
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));

  const cli = await spawnCli(t, {}, linked);
  const res = await fetch(`${cli.base}/health`);
  assert.equal(res.status, 200);
  const health = await res.json();
  assert.equal(health.ok, true);
  assert.equal(health.service, 'linkup-uplink');
  assert.equal(health.zone_count, 32);
});

/**
 * HEAT-REEMIT-FIELD regression: `HEAT_REEMIT_SEC` used to reach the cache cycle and `/health` but not the
 * signed `/heatmap` body, which hardcoded `HEAT_CONSTANTS.reemitSec` (90) inside
 * `HeatmapAggregator.buildSignedSnapshot()`. Both endpoints must report the effective value the server is
 * evicting on, while the default (nothing configured) stays 90.
 */
test('HEAT_REEMIT_SEC is the effective reemit_sec in /health AND the signed /heatmap body', async (t) => {
  await t.test('HEAT_REEMIT_SEC=2 shows up in /health and in the snapshot body', async () => {
    const base = (await spawnCli(t, { HEAT_REEMIT_SEC: '2' })).base;
    const health = await (await fetch(`${base}/health`)).json();
    assert.equal(health.reemit_sec, 2, '/health reports the configured interval');

    const json = await (await fetch(`${base}/heatmap`)).json();
    assert.equal(json.reemit_sec, 2, '/heatmap body must carry the EFFECTIVE interval, not the 90 s constant');
    // `reemit_sec` is envelope metadata: the frame is unchanged and still verifies on the phone decode path.
    assert.equal(decodeHeatmapFrame(json.frame_hex, new Map([[1, orgKey().publicKey]]), { nowSec: json.snapshot_at }).ok, true);
  });

  await t.test('with nothing configured the documented default of 90 is unchanged', async () => {
    const base = (await spawnCli(t, {})).base;
    const health = await (await fetch(`${base}/health`)).json();
    assert.equal(health.reemit_sec, HEAT_CONSTANTS.reemitSec);
    const json = await (await fetch(`${base}/heatmap`)).json();
    assert.equal(json.reemit_sec, HEAT_CONSTANTS.reemitSec);
    assert.equal(json.reemit_sec, 90);
  });
});

/**
 * HEAT_REEMIT_SEC validation: `Number("abc")` is NaN, and `at - createdAt >= NaN` is always false, so a typo
 * used to freeze the snapshot cache forever while `/health` printed `reemit_sec: null`. The env var is now
 * validated once at boot: a bad value falls back to the documented 90 s and is named in ONE log line.
 */
test('HEAT_REEMIT_SEC validation: a non-numeric value falls back to 90 and cannot wedge the cache', async (t) => {
  await t.test('parseReemitSec: unset keeps 90, valid values pass through, junk falls back and is reported once', () => {
    const warnings = [];
    const collect = (message) => warnings.push(message);

    assert.equal(parseReemitSec(undefined, collect), 90);
    assert.equal(parseReemitSec('', collect), 90, 'an empty value means "not configured"');
    assert.equal(parseReemitSec('7', collect), 7, 'a valid value is honoured');
    assert.equal(parseReemitSec(' 2 ', collect), 2);
    assert.equal(warnings.length, 0, 'nothing is logged for valid or unset values');

    for (const junk of ['abc', '2.5', '0', '-5', 'NaN', '1e3s']) {
      const before = warnings.length;
      assert.equal(parseReemitSec(junk, collect), 90, `${junk} must fall back to 90`);
      assert.equal(warnings.length, before + 1, `${junk} must log exactly one line`);
    }
    assert.match(warnings[0], /HEAT_REEMIT_SEC="abc"/);
    assert.match(warnings[0], /using 90 s/);
  });

  await t.test('the fallback interval keeps expiring the cache (NaN would pin it forever)', async () => {
    const org = keyFromSeed(DEMO_SIGNING_SEED_HEX);
    let clock = T0;
    const mk = (reemitSec) => createHeatServer({
      port: 0,
      orgKeysPath: TEST_ORG_KEYS_PATH,
      reemitSec,
      now: () => clock,
      nowMs: () => clock * 1000,
      log: () => {},
    });

    // Old behaviour: Number('abc') === NaN reaches the cache comparison and the snapshot never re-signs.
    const nanServer = mk(Number('abc'));
    const nanPort = (await nanServer.start()).port;
    t.after(() => nanServer.server.close());
    const nanBase = `http://127.0.0.1:${nanPort}`;
    const nanFirst = await (await fetch(`${nanBase}/heatmap`)).json();
    assert.equal(nanFirst.reemit_sec, null, 'JSON has no NaN: the body shows null (the reported symptom)');
    clock += 10_000;
    const nanLater = await (await fetch(`${nanBase}/heatmap`)).json();
    assert.equal(nanLater.snapshot_at, nanFirst.snapshot_at, 'a NaN interval caches forever');

    // With the validated value the same second request is a fresh snapshot.
    clock = T0;
    const fixed = mk(parseReemitSec('abc'));
    const fixedPort = (await fixed.start()).port;
    t.after(() => fixed.server.close());
    const fixedBase = `http://127.0.0.1:${fixedPort}`;
    const first = await (await fetch(`${fixedBase}/heatmap`)).json();
    assert.equal(first.reemit_sec, 90);
    clock += 91;
    const later = await (await fetch(`${fixedBase}/heatmap`)).json();
    assert.equal(later.reemit_sec, 90);
    assert.ok(later.snapshot_at > first.snapshot_at, 'the cache expires again after the fallback interval');
    assert.equal(decodeHeatmapFrame(later.frame_hex, new Map([[1, org.publicKey]]), { nowSec: clock }).ok, true);
  });

  await t.test('the real CLI with HEAT_REEMIT_SEC=abc serves 90 everywhere and logs it exactly once', async () => {
    const cli = await spawnCli(t, { HEAT_REEMIT_SEC: 'abc' });

    const health = await (await fetch(`${cli.base}/health`)).json();
    assert.equal(health.reemit_sec, 90, '/health must fall back to 90, never null');

    const json = await (await fetch(`${cli.base}/heatmap`)).json();
    assert.equal(json.reemit_sec, 90, '/heatmap body must fall back to 90 as well');

    const out = cli.stdout();
    const warningLines = out.split('\n').filter((line) => line.includes('HEAT_REEMIT_SEC'));
    assert.equal(warningLines.length, 1, `exactly one log line, got ${JSON.stringify(warningLines)}`);
    assert.match(warningLines[0], /HEAT_REEMIT_SEC="abc"/, 'the line names the bad value');
    assert.match(warningLines[0], /using 90 s/);
    assert.equal(/\n\s+at /.test(out), false, 'no stack trace');
    assert.equal(out.includes('Error'), false, 'no error object is printed');

    // Repeated requests must not repeat the warning.
    await fetch(`${cli.base}/health`);
    await fetch(`${cli.base}/heatmap`);
    assert.equal(cli.stdout().split('\n').filter((line) => line.includes('HEAT_REEMIT_SEC')).length, 1);
  });

  await t.test('a valid HEAT_REEMIT_SEC is still honoured end to end', async () => {
    const cli = await spawnCli(t, { HEAT_REEMIT_SEC: '3' });
    assert.equal((await (await fetch(`${cli.base}/health`)).json()).reemit_sec, 3);
    assert.equal((await (await fetch(`${cli.base}/heatmap`)).json()).reemit_sec, 3);
    assert.equal(cli.stdout().includes('WARNING: ignoring HEAT_REEMIT_SEC'), false, 'a valid value logs no warning');
  });
});

/**
 * HEAT-GRID v2 (docs/spec/HEAT-GRID.md §4, §7 phase 1): `POST /grid` + `GET /grid` behind `HEAT_GRID=1`.
 *
 * The privacy regressions come first: below the floor nothing is published (no "not enough yet" rendered as a
 * confident zero), and above the floor the published frame decodes to the level the crowd actually sent. The
 * cell ids below are the spec's own vectors (§2.2), so a cell-scheme drift shows up here as a mismatch, not as a
 * silently empty map.
 */
const HALO_FIX = { latE6: 44_476_798, lonE6: 26_062_843 }; // §2.2 venue_halo_real_center
const HALO_CELL = cellIdOf(HALO_FIX.latE6, HALO_FIX.lonE6);
const FAR_FIX = { latE6: 41_000_000, lonE6: 12_000_000 }; // a different region entirely
const FAR_CELL = cellIdOf(FAR_FIX.latE6, FAR_FIX.lonE6);

/** One v2 uplink body from a named seed, at a cell, signed the way a phone signs it. */
function gridBody(seedHex, cellId, clock, { level = 3, peopleBucket = 3 } = {}) {
  return signGridUplink({
    cell_id: cellId,
    level,
    people_bucket: peopleBucket,
    window_end: clock,
    ...keyFromSeed(seedHex),
  });
}

test('HEAT-GRID v2: /grid exists only with HEAT_GRID=1 and publishes from 3 distinct installs', async (t) => {
  const orgPublicKey = keyFromSeed(DEMO_SIGNING_SEED_HEX).publicKey;
  const orgKeys = new Map([[1, orgPublicKey]]);

  /** A v2 server with its own controllable clock. `t.after` closes it with the test. */
  const gridServer = async (options = {}) => {
    const clock = { at: T0 };
    const heat = createHeatServer({
      port: 0,
      orgKeysPath: TEST_ORG_KEYS_PATH,
      organizerToken: 'test-token',
      gridEnabled: true,
      now: () => clock.at,
      nowMs: () => clock.at * 1000,
      log: () => {},
      ...options,
    });
    const { port } = await heat.start();
    t.after(() => heat.server.close());
    return { base: `http://127.0.0.1:${port}`, clock };
  };

  const post = (base, body, ip) =>
    fetch(`${base}/grid`, {
      method: 'POST',
      headers: { 'content-type': 'application/json', ...(ip ? { 'cf-connecting-ip': ip } : {}) },
      body: typeof body === 'string' ? body : JSON.stringify(body),
    });

  const readGrid = async (base, cellId) => {
    const res = await fetch(`${base}/grid?cell=${cellId}`);
    return { status: res.status, json: await res.json() };
  };

  await t.test('the §4.1 preimage is exactly 63 bytes and domain-separated from v1', () => {
    const bytes = gridUplinkSignedBytes({
      cell_id: HALO_CELL,
      level: 3,
      people_bucket: 3,
      window_end: T0,
      install_pubkey: '11'.repeat(32),
    });
    assert.equal(bytes.length, 63);
    assert.equal(GRID_UPLINK_PREIMAGE_LEN, 63);
    assert.equal(bytes.subarray(0, 17).toString('ascii'), GRID_UPLINK_DOMAIN);
    assert.equal(GRID_UPLINK_DOMAIN, 'linkup-heat-up-v2');
    assert.notEqual(GRID_UPLINK_DOMAIN, HEAT_CONSTANTS.uplinkDomain, 'a v1 signature must never be replayable');
    // cell_id is a u64 BE: the low 5 significant bytes of the Halo cell, zero-extended in the high 3.
    assert.equal(bytes.subarray(17, 25).toString('hex'), '000000' + '37a9af95bd');
    assert.deepEqual([bytes[25], bytes[26]], [3, 3], 'level then people_bucket, one byte each');
    assert.equal(bytes.readUInt32BE(27), T0 >>> 0);
    assert.equal(bytes.subarray(31).toString('hex'), '11'.repeat(32));
    assert.equal(HALO_CELL, 239070057917, 'HEAT-GRID §2.2 venue_halo_real_center');
  });

  await t.test('(a) 3 distinct installs in one Sala Halo cell decode to a visible level', async () => {
    const { base, clock } = await gridServer();
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    const seeds = ['21'.repeat(32), '22'.repeat(32), '23'.repeat(32)];
    for (let i = 0; i < 3; i += 1) {
      const res = await post(base, gridBody(seeds[i], HALO_CELL, clock.at), ips[i]);
      assert.equal(res.status, 204, `install ${i} expected 204, got ${res.status} ${await res.text()}`);
    }

    const { status, json } = await readGrid(base, HALO_CELL);
    assert.equal(status, 200);
    assert.equal(json.version, 2);
    assert.equal(json.ttl_sec, 300, 'a v2 region frame lives 300 s');
    assert.equal(json.reemit_sec, 90, 'the effective re-emit interval this server evicts on');
    assert.equal(json.cell_count, 1);
    assert.equal(Buffer.from(json.frame_hex, 'hex').toString('base64'), json.frame_b64);

    const decoded = decodeGridFrame(Buffer.from(json.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.payloadVer, 2);
    assert.equal(decoded.frame.kind, HEAT_CONSTANTS.kindHeatmap, 'v2 rides the same BCAST kind');
    assert.equal(decoded.frame.ttlSec, 300);
    assert.equal(decoded.frame.hopCount, 0);
    const cell = decoded.frame.cells.find((c) => c.cellId === HALO_CELL);
    assert.ok(cell, 'the requested region frame does not contain the requested cell');
    assert.equal(cell.level, 3, 'three installs saying 3 must publish 3');
    assert.equal(cell.reporterBucket, 0, 'bucket index 0 == the floor of 3 reporters');
    assert.equal(decoded.frame.cells.length, 1);

    // The declared body is exactly the §4.2 shape: nothing widened, nothing missing.
    assert.deepEqual(Object.keys(json).sort(), [
      'cell_count',
      'frame_b64',
      'frame_hex',
      'reemit_sec',
      'snapshot_at',
      'ttl_sec',
      'version',
    ]);
  });

  await t.test('(b) 2 installs are insufficient: nothing is published for that cell', async () => {
    const { base, clock } = await gridServer();
    const ips = ['198.51.100.7', '203.0.113.9'];
    const seeds = ['41'.repeat(32), '42'.repeat(32)];
    for (let i = 0; i < 2; i += 1) {
      const res = await post(base, gridBody(seeds[i], FAR_CELL, clock.at), ips[i]);
      assert.equal(res.status, 204);
    }
    const { status, json } = await readGrid(base, FAR_CELL);
    assert.equal(status, 404, 'a sub-floor cell has no frame at all');
    assert.equal(json.error, 'no_grid_data');
    // ... and the default (no ?cell) read is empty too, so a client cannot get a frame via the other door.
    const whole = await fetch(`${base}/grid`);
    assert.equal(whole.status, 404);
    assert.equal((await whole.json()).error, 'no_grid_data');
  });

  await t.test('(c) with the flag off both routes are 404, exactly like an unknown path', async () => {
    const heat = createHeatServer({
      port: 0,
      orgKeysPath: TEST_ORG_KEYS_PATH,
      gridEnabled: false,
      now: () => T0,
      nowMs: () => T0 * 1000,
      log: () => {},
    });
    const { port } = await heat.start();
    t.after(() => heat.server.close());
    const base = `http://127.0.0.1:${port}`;

    const get = await fetch(`${base}/grid?cell=${HALO_CELL}`);
    assert.equal(get.status, 404);
    assert.deepEqual(await get.json(), { error: 'not_found' });

    const sent = await post(base, gridBody('51'.repeat(32), HALO_CELL, T0));
    assert.equal(sent.status, 404);
    assert.deepEqual(await sent.json(), { error: 'not_found' });

    // The body was never parsed, so nothing entered the store: /health has no v2 fields at all.
    const health = await (await fetch(`${base}/health`)).json();
    assert.deepEqual(Object.keys(health).sort(), ['key_id', 'ok', 'reemit_sec', 'service', 'zone_count']);
    assert.equal(health.zone_count, 32);
    assert.equal(health.service, 'linkup-uplink');
    assert.equal(health.key_id, 1);
    assert.equal(health.reemit_sec, 90);
  });

  await t.test('the real CLI: HEAT_GRID unset keeps /grid unknown, HEAT_GRID=1 turns it on', async () => {
    const off = await spawnCli(t, {});
    for (const [method, url] of [['GET', '/grid'], ['POST', '/grid']]) {
      const res = await fetch(off.base + url, {
        method,
        ...(method === 'POST'
          ? { headers: { 'content-type': 'application/json' }, body: JSON.stringify({ cell_id: HALO_CELL }) }
          : {}),
      });
      assert.equal(res.status, 404, `${method} ${url} with the flag unset`);
      assert.deepEqual(await res.json(), { error: 'not_found' });
    }
    assert.equal((await (await fetch(`${off.base}/health`)).json()).grid, undefined);

    const on = await spawnCli(t, { HEAT_GRID: '1' });
    const health = await (await fetch(`${on.base}/health`)).json();
    assert.equal(health.grid, true);
    assert.equal(health.grid_cell_count, 0);
    assert.equal(health.zone_count, 32, 'the v1 health fields do not move');
    assert.equal(health.reemit_sec, 90);
    const empty = await fetch(`${on.base}/grid`);
    assert.equal(empty.status, 404, 'the flag alone publishes nothing without reporters');
    assert.equal((await empty.json()).error, 'no_grid_data');

    // parseGridFlag: only the exact "1" enables the routes.
    assert.equal(parseGridFlag('1'), true);
    assert.equal(parseGridFlag(' 1 '), true);
    assert.equal(parseGridFlag(undefined), false);
    assert.equal(parseGridFlag(''), false);
    assert.equal(parseGridFlag('0'), false);
    assert.equal(parseGridFlag('true'), false);
    assert.equal(parseGridFlag('2'), false);
  });

  await t.test('(d) 401 bad signature, 400 malformed / wide cell id, 429 repeat install', async () => {
    const { base, clock } = await gridServer();

    const broken = gridBody('61'.repeat(32), HALO_CELL, clock.at);
    broken.sig = broken.sig.replace(/.$/, (ch) => (ch === '0' ? '1' : '0'));
    let res = await post(base, broken);
    assert.equal(res.status, 401, '§4.1: a signature that does not verify is 401');
    assert.equal((await res.json()).error, 'bad_signature');

    // A v2-shaped body signed over the V1 domain must not verify: the domains are disjoint (§4.1).
    const v2 = gridBody('62'.repeat(32), HALO_CELL, clock.at);
    const v1DomainBytes = Buffer.concat([
      Buffer.from(HEAT_CONSTANTS.uplinkDomain, 'ascii'),
      gridUplinkSignedBytes({ ...v2, install_pubkey: v2.install_pubkey }).subarray(17),
    ]);
    const crossedSig = crypto
      .sign(null, v1DomainBytes, keyFromSeed('62'.repeat(32)).privateKey)
      .toString('hex');
    res = await post(base, { ...v2, sig: crossedSig });
    assert.equal(res.status, 401);
    assert.equal((await res.json()).error, 'bad_signature');

    // Malformed bodies: not JSON, missing fields, a non-integer cell id.
    res = await post(base, 'not json at all');
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_json');
    res = await post(base, {});
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_cell_id');
    res = await post(base, { ...gridBody('63'.repeat(32), HALO_CELL, clock.at), cell_id: 'x' });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_cell_id');

    // §9 ruling 2: cell_id is a u64 on the wire, but >= 2^40 is refused, as is any id outside the domain.
    res = await post(base, { ...gridBody('64'.repeat(32), HALO_CELL, clock.at), cell_id: 2 ** 40 });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'cell_id_range');
    res = await post(base, { ...gridBody('64'.repeat(32), HALO_CELL, clock.at), cell_id: 319_999_999_999 + 1 });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_cell_id');
    res = await post(base, { ...gridBody('64'.repeat(32), HALO_CELL, clock.at), cell_id: -1 });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_cell_id');
    assert.deepEqual(verifyGridUplink(gridBody('64'.repeat(32), 319_999_999_999, clock.at), { nowSec: clock.at }), { ok: true, reason: null }, 'the north-east corner id is legal');

    // Level / bucket / window / key vocabulary, same as /crowd.
    res = await post(base, { ...gridBody('65'.repeat(32), HALO_CELL, clock.at), level: 5 });
    assert.equal((await res.json()).error, 'invalid_level');
    res = await post(base, { ...gridBody('65'.repeat(32), HALO_CELL, clock.at), people_bucket: 9 });
    assert.equal((await res.json()).error, 'invalid_bucket');
    res = await post(base, { ...gridBody('65'.repeat(32), HALO_CELL, clock.at), window_end: clock.at - 5000 });
    assert.equal((await res.json()).error, 'window_out_of_range');
    res = await post(base, { ...gridBody('65'.repeat(32), HALO_CELL, clock.at), install_pubkey: 'zz' });
    assert.equal((await res.json()).error, 'invalid_pubkey');
    assert.equal(res.status, 400);

    // The per-install 60 s rule: the same install twice is 429, and it never published.
    const first = gridBody('66'.repeat(32), HALO_CELL, clock.at);
    assert.equal((await post(base, first, '198.51.100.7')).status, 204);
    const again = await post(base, first, '198.51.100.7');
    assert.equal(again.status, 429);
    assert.equal((await again.json()).error, 'rate_limited');

    // A method that is neither GET nor POST is 405 with Allow, not 404 (the path exists while the flag is on).
    res = await fetch(`${base}/grid`, { method: 'DELETE' });
    assert.equal(res.status, 405);
    assert.equal(res.headers.get('allow'), 'GET, POST, OPTIONS');
  });

  await t.test('(e) a v1 frame is not readable as v2, and GET /heatmap still says version 1', async () => {
    const { base, clock } = await gridServer();

    const heat = await (await fetch(`${base}/heatmap`)).json();
    assert.equal(heat.version, 1, 'the v1 body is untouched');
    assert.equal(heat.zone_count, 32);

    const asV2 = decodeGridFrame(Buffer.from(heat.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(asV2.ok, false);
    assert.equal(asV2.reason, 'wrong_version', 'a v1 payload version 1 must never parse as cells');

    // The other direction: publish a cell, then hand the v2 frame to the v1 decoder.
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    for (let i = 0; i < 3; i += 1) {
      const res = await post(base, gridBody(`7${i}`.repeat(32), HALO_CELL, clock.at), ips[i]);
      assert.equal(res.status, 204);
    }
    const grid = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    const asV1 = decodeHeatmapFrame(Buffer.from(grid.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(asV1.ok, false);
    assert.equal(asV1.reason, 'bad_payload_ver', 'a v2 payload must never parse as 32 zone nibbles');
  });

  await t.test('a fresh organizer level for a cell wins under the crowd floor (§5.4)', async () => {
    const { base, clock } = await gridServer();
    const only = gridBody('81'.repeat(32), HALO_CELL, clock.at, { level: 0, peopleBucket: 0 });
    assert.equal((await post(base, only, '198.51.100.7')).status, 204);

    // One install cannot publish: status 'insufficient', level null, nothing on the wire.
    assert.equal((await fetch(`${base}/grid?cell=${HALO_CELL}`)).status, 404);

    const organizer = (body) =>
      fetch(`${base}/organizer`, {
        method: 'POST',
        headers: { 'content-type': 'application/json', authorization: 'Bearer test-token' },
        body: JSON.stringify(body),
      });
    let res = await organizer({ cell_id: HALO_CELL, level: 4, updated_at: clock.at });
    assert.equal(res.status, 204, await res.text());

    const published = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    const decoded = decodeGridFrame(Buffer.from(published.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.cells[0].cellId, HALO_CELL);
    assert.equal(decoded.frame.cells[0].level, 4, 'an operator statement publishes with reporters: 1');

    // A stale organizer does not: 900 s later the cell falls back under the floor again.
    clock.at += HEAT_CONSTANTS.organizerFreshSec + 1;
    res = await organizer({ cell_id: HALO_CELL, level: 4, updated_at: clock.at });
    assert.equal(res.status, 204);
    clock.at += HEAT_CONSTANTS.organizerFreshSec + 1;
    const stale = await fetch(`${base}/grid?cell=${HALO_CELL}`);
    assert.equal(stale.status, 404, 'a stale organizer level is not published');

    // ... and it can be cleared, like the v1 zone override.
    res = await organizer({ cell_id: HALO_CELL, level: null });
    assert.equal(res.status, 204);
    res = await organizer({ cell_id: 2 ** 40, level: 1 });
    assert.equal(res.status, 400);
    assert.equal((await res.json()).error, 'invalid_cell_id');
  });

  await t.test('a region frame carries the publishable cells of its own region and nothing else', async () => {
    const { base, clock } = await gridServer();
    // Two cells in the SAME 4x4 region (Halo and the cell one step east), each backed by 3 distinct installs from
    // 3 distinct /24s, so both publish. A 4x4 block is exactly the 16-cell encoder cap, so a region frame never
    // has to drop a cell or be split.
    assert.deepEqual(regionOfCell(HALO_CELL), regionOfCell(HALO_CELL + 1), 'cell+1 stays in the same region');
    const neighbours = [HALO_CELL, HALO_CELL + 1];
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    // Six DISTINCT installs: the 60 s rule is per install across the whole grid, so one install cannot vote twice.
    const seeds = ['91', '92', '93', '94', '95', '96'];
    for (let c = 0; c < neighbours.length; c += 1) {
      for (let i = 0; i < 3; i += 1) {
        const seedHex = seeds[c * 3 + i].repeat(32);
        const res = await post(base, gridBody(seedHex, neighbours[c], clock.at, { level: c + 1 }), ips[i]);
        assert.equal(res.status, 204, await res.text());
      }
    }
    const json = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    const decoded = decodeGridFrame(Buffer.from(json.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.deepEqual(
      decoded.frame.cells.map((c) => [c.cellId, c.level]),
      [[HALO_CELL, 1], [HALO_CELL + 1, 2]],
      'only the cells of the requested region, ascending, with the levels the crowd sent',
    );
    assert.equal(json.cell_count, 2);

    // The far cell is in another region and was never reported: the same request for it is an absence.
    assert.equal((await fetch(`${base}/grid?cell=${FAR_CELL}`)).status, 404);
    // An out-of-domain or non-numeric cell is a shape error, not a 404.
    assert.equal((await fetch(`${base}/grid?cell=${'x'}`)).status, 400);
    assert.equal((await fetch(`${base}/grid?cell=${2 ** 40}`)).status, 400);
  });

  await t.test('the region frame is cached for reemit_sec, then re-signed', async () => {
    const { base, clock } = await gridServer({ reemitSec: 2 });
    const ips = ['198.51.100.7', '203.0.113.9', '192.0.2.5'];
    for (let i = 0; i < 3; i += 1) {
      assert.equal((await post(base, gridBody(`b${i}`.repeat(32), HALO_CELL, clock.at), ips[i])).status, 204);
    }
    const first = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    assert.equal(first.reemit_sec, 2, 'the body carries the effective interval, not the 90 s constant');
    clock.at += 1;
    const cached = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    assert.equal(cached.frame_hex, first.frame_hex, 'inside reemit_sec the frame is served from cache');
    clock.at += 2;
    const fresh = await (await fetch(`${base}/grid?cell=${HALO_CELL}`)).json();
    assert.notEqual(fresh.frame_hex, first.frame_hex, 'after reemit_sec the frame is re-signed');
    assert.ok(fresh.snapshot_at > first.snapshot_at);
    const decoded = decodeGridFrame(Buffer.from(fresh.frame_hex, 'hex'), orgKeys, { nowSec: clock.at });
    assert.equal(decoded.ok, true, decoded.reason);
    assert.equal(decoded.frame.ttlSec, 300, 'the TTL stays 300 s even when the re-emit cycle is short');
  });

  await t.test('the v2 routes do not move the v1 byte stream', async () => {
    const { base, clock } = await gridServer();
    const v1Clock = clock.at;
    // A v1 uplink still works while v2 is on, and a v2 uplink does not consume its 60 s budget or vice versa.
    const install = keyFromSeed('c1'.repeat(32));
    const v1 = signUplink({
      zone_id: 4,
      level: 2,
      people_range_bucket: 2,
      window_end: v1Clock,
      privateKey: install.privateKey,
      publicKey: install.publicKey,
    });
    assert.equal((await post(base, gridBody('c2'.repeat(32), HALO_CELL, clock.at))).status, 204);
    const crowd = await fetch(`${base}/crowd`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify(v1),
    });
    assert.equal(crowd.status, 204, 'an accepted v2 report must not spend the v1 rate-limit budget');
  });
});
