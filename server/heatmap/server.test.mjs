import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { spawn } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  HEAT_CONSTANTS,
  decodeHeatmapFrame,
  keyFromSeed,
  signUplink,
} from '../../core/heatmap/heatmap.mjs';
import {
  createHeatServer,
  DEMO_SIGNING_SEED_HEX,
  parseReemitSec,
  DEFAULT_TRUSTED_PROXIES,
  isTrustedProxy,
  normalizeIp,
  parseTrustedProxies,
  resolveClientIp,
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
async function spawnCli(t, extraEnv = {}) {
  const env = { ...process.env, HEAT_PORT: '0', HEAT_ORG_KEYS_PATH: TEST_ORG_KEYS_PATH };
  delete env.HEAT_REEMIT_SEC; // ambient env must not leak into the "nothing configured" case
  Object.assign(env, extraEnv);

  const child = spawn(process.execPath, [SERVER_PATH], { env, stdio: ['ignore', 'pipe', 'pipe'] });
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
