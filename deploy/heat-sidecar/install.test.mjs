/**
 * HEAT-SIDECAR installer test — runs the real `deploy/heat-sidecar/install.sh` unprivileged, against a
 * fake organizer release tree, and checks what it lays down. No root, no systemd, no nginx, no host.
 *
 * The installer is the artifact that closes UPLINK-DEPLOY's gap, so its own behaviour is pinned here:
 * it refuses a host without the org release, it never puts a secret in the unit, the trust table it
 * derives carries the PUBLIC half only, an existing seed survives a re-run, and --dry-run writes nothing.
 */
import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { keyFromSeed, srcIdFor } from '../../core/heatmap/heatmap.mjs';

const KIT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(KIT_DIR, '../..');
const INSTALL = path.join(KIT_DIR, 'install.sh');
const FIXTURE_SEED = '5f'.repeat(32);

/** A stand-in for `deploy/org`'s layout: <prefix>/<release-id>/… plus the `current` symlink. */
function fakeOrgPrefix(root, { withHeat = true } = {}) {
  const release = path.join(root, 'release-1');
  const copies = [
    ['server/heatmap/server.mjs', 'server/heatmap/server.mjs'],
    ['core/heatmap/heatmap.mjs', 'core/heatmap/heatmap.mjs'],
    ['fixtures/map/heat_zones.json', 'fixtures/map/heat_zones.json'],
  ];
  for (const [from, to] of copies) {
    if (!withHeat && to.startsWith('server/heatmap')) continue;
    fs.mkdirSync(path.dirname(path.join(release, to)), { recursive: true });
    fs.copyFileSync(path.join(REPO_ROOT, from), path.join(release, to));
  }
  fs.symlinkSync(release, path.join(root, 'current'));
  return { release, current: path.join(root, 'current') };
}

/** Run the installer with a hermetic environment: no ambient LINKUP_ or HEAT_ variable leaks in. */
function runInstaller(args, { stageDir, orgPrefix, orgEnv, extraEnv = {} } = {}) {
  const env = { ...process.env, TMPDIR: process.env.TMPDIR || os.tmpdir() };
  for (const key of Object.keys(env)) {
    if (key.startsWith('LINKUP_') || key.startsWith('HEAT_')) delete env[key];
  }
  if (stageDir) env.LINKUP_HEAT_STAGE_DIR = stageDir;
  if (orgPrefix) env.LINKUP_HEAT_RELEASE = path.join(orgPrefix, 'current');
  if (orgEnv) env.LINKUP_ORG_ENV = orgEnv;
  Object.assign(env, extraEnv);
  const res = spawnSync('bash', [INSTALL, ...args], { env, encoding: 'utf8' });
  return { code: res.status, out: `${res.stdout}${res.stderr}` };
}

function tmpDir(t, prefix) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), prefix));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  return dir;
}

/** An org.env carrying an organizer seed, so the installer can default to the desk's own key. */
function orgEnvWithSeed(dir, seedHex) {
  const file = path.join(dir, 'org.env');
  fs.writeFileSync(file, `ORG_SIGNING_KEY_ID=1\nORG_SIGNING_SEED_HEX='${seedHex}'\nORG_HEAT_URL=http://127.0.0.1:8787\n`, { mode: 0o600 });
  return file;
}

test('heat sidecar installer', async (t) => {
  await t.test('refuses a host that has no organizer release', () => {
    const dir = tmpDir(t, 'heat-sidecar-norelease-');
    const res = runInstaller(['--preflight'], { orgPrefix: path.join(dir, 'nothing-here') });
    assert.equal(res.code, 1);
    assert.match(res.out, /is not a directory/);
    assert.match(res.out, /deploy\/org/);
  });

  await t.test('refuses a release that lacks the heat service', () => {
    const dir = tmpDir(t, 'heat-sidecar-noheat-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix, { withHeat: false });
    const res = runInstaller(['--stage-only'], { orgPrefix: prefix, stageDir: path.join(dir, 'stage') });
    assert.equal(res.code, 1);
    assert.match(res.out, /server\/heatmap\/server\.mjs is missing/);
  });

  await t.test('--stage-only lays down env 0600, a rendered unit, the snippet and a public-only key table', () => {
    const dir = tmpDir(t, 'heat-sidecar-stage-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const orgEnv = orgEnvWithSeed(dir, FIXTURE_SEED);
    const stage = path.join(dir, 'stage');

    const res = runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv, stageDir: stage });
    assert.equal(res.code, 0, res.out);
    assert.match(res.out, /== staged/);

    const envFile = path.join(stage, 'etc/linkup-heat/heat.env');
    const env = fs.readFileSync(envFile, 'utf8');
    assert.equal(fs.statSync(envFile).mode & 0o777, 0o600, 'a secrets file must be 0600');
    assert.match(env, new RegExp(`HEAT_SIGNING_SEED_HEX='${FIXTURE_SEED}'`), 'the DESCENDANT seed is the organizer seed by default');
    assert.match(env, /HEAT_PORT=8787/);
    assert.match(env, new RegExp(`HEAT_ZONES_PATH=${prefix}/current/fixtures/map/heat_zones.json`));
    assert.match(env, new RegExp(`HEAT_ORG_KEYS_PATH=${stage}/etc/linkup-heat/org_keys.json`));
    assert.match(env, /HEAT_ORGANIZER_TOKEN='[A-Za-z0-9_-]{20,}'/, 'the override bearer is generated');

    const unit = fs.readFileSync(path.join(stage, 'etc/systemd/system/linkup-heat.service'), 'utf8');
    assert.match(unit, new RegExp(`ExecStart=/usr/bin/node ${prefix}/current/server/heatmap/server\\.mjs`),
      'the unit starts the entry point THROUGH the release symlink');
    assert.match(unit, new RegExp(`EnvironmentFile=${stage}/etc/linkup-heat/heat.env`));
    assert.doesNotMatch(unit, /__[A-Z_]+__/, 'no placeholder may survive rendering');
    const tokenValue = /HEAT_ORGANIZER_TOKEN='([^']+)'/.exec(env)[1];
    assert.ok(!unit.includes(FIXTURE_SEED), 'the seed must never be in the unit');
    assert.ok(!unit.includes(tokenValue), 'the token must never be in the unit');

    const keys = JSON.parse(fs.readFileSync(path.join(stage, 'etc/linkup-heat/org_keys.json'), 'utf8'));
    assert.ok(Array.isArray(keys), 'server.mjs parses the table with .map, so it is an array');
    assert.equal(keys.length, 1);
    assert.equal(keys[0].key_id, 1);
    assert.equal(keys[0].pk, keyFromSeed(FIXTURE_SEED).publicKey.toString('hex'));
    assert.ok(!JSON.stringify(keys).includes(FIXTURE_SEED), 'the trust table carries the public half only');
    assert.match(res.out, new RegExp(srcIdFor(keyFromSeed(FIXTURE_SEED).publicKey).toString('hex')));

    const snippet = fs.readFileSync(path.join(stage, 'etc/nginx/linkup-heat/locations.conf'), 'utf8');
    for (const route of ['health', 'heatmap', 'crowd', 'loc']) {
      assert.ok(snippet.includes(route), `the snippet must proxy /${route}`);
    }
    assert.match(snippet, /proxy_pass http:\/\/127\.0\.0\.1:8787;/);
    assert.match(snippet, /location = \/organizer \{\n    access_log off;\n    return 404;/,
      'the organizer override is never public');
    assert.doesNotMatch(snippet, /__[A-Z_]+__/);
  });

  await t.test('a second run keeps the existing seed (idempotent, no re-key of the phones)', () => {
    const dir = tmpDir(t, 'heat-sidecar-rerun-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const orgEnv = orgEnvWithSeed(dir, FIXTURE_SEED);
    const stage = path.join(dir, 'stage');

    assert.equal(runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv, stageDir: stage }).code, 0);
    const envFile = path.join(stage, 'etc/linkup-heat/heat.env');
    const first = fs.readFileSync(envFile, 'utf8');
    const firstSeed = /HEAT_SIGNING_SEED_HEX='([0-9a-f]{64})'/.exec(first)[1];
    const firstToken = /HEAT_ORGANIZER_TOKEN='([^']+)'/.exec(first)[1];

    const again = runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv, stageDir: stage });
    assert.equal(again.code, 0, again.out);
    assert.match(again.out, /keeping the existing seed/);
    assert.equal(fs.readFileSync(envFile, 'utf8'), first, 'heat.env must not be rewritten by a re-run');
    assert.equal(firstSeed, FIXTURE_SEED);
    assert.equal(firstToken, /HEAT_ORGANIZER_TOKEN='([^']+)'/.exec(first)[1]);
  });

  await t.test('--rotate-seed mints a new key and a matching trust table', () => {
    const dir = tmpDir(t, 'heat-sidecar-rotate-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const orgEnv = orgEnvWithSeed(dir, FIXTURE_SEED);
    const stage = path.join(dir, 'stage');
    assert.equal(runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv, stageDir: stage }).code, 0);

    const res = runInstaller(['--rotate-seed'], { orgPrefix: prefix, orgEnv, stageDir: stage });
    assert.equal(res.code, 0, res.out);
    // --rotate-seed still defaults to the organizer seed when one is configured, so nothing is lost.
    const env = fs.readFileSync(path.join(stage, 'etc/linkup-heat/heat.env'), 'utf8');
    const keys = JSON.parse(fs.readFileSync(path.join(stage, 'etc/linkup-heat/org_keys.json'), 'utf8'));
    assert.equal(keys[0].pk, keyFromSeed(FIXTURE_SEED).publicKey.toString('hex'));
    assert.match(env, /HEAT_SIGNING_SEED_HEX='[0-9a-f]{64}'/);

    // ... and a host with no organizer seed gets a genuinely fresh, separate seed.
    const other = tmpDir(t, 'heat-sidecar-fresh-');
    const otherStage = path.join(other, 'stage');
    const fresh = runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv: path.join(other, 'absent.env'), stageDir: otherStage });
    assert.equal(fresh.code, 0, fresh.out);
    assert.match(fresh.out, /generated a SEPARATE heat seed/);
    const freshEnv = fs.readFileSync(path.join(otherStage, 'etc/linkup-heat/heat.env'), 'utf8');
    const freshSeed = /HEAT_SIGNING_SEED_HEX='([0-9a-f]{64})'/.exec(freshEnv)[1];
    assert.notEqual(freshSeed, FIXTURE_SEED);
    const freshKeys = JSON.parse(fs.readFileSync(path.join(otherStage, 'etc/linkup-heat/org_keys.json'), 'utf8'));
    assert.equal(freshKeys[0].pk, keyFromSeed(freshSeed).publicKey.toString('hex'));
  });

  await t.test('--dry-run changes nothing', () => {
    const dir = tmpDir(t, 'heat-sidecar-dry-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const stage = path.join(dir, 'stage');
    const res = runInstaller(['--dry-run'], { orgPrefix: prefix, orgEnv: path.join(dir, 'absent.env'), stageDir: stage });
    assert.equal(res.code, 0, res.out);
    assert.match(res.out, /would: write .*heat\.env/);
    assert.equal(fs.existsSync(stage), false, 'dry-run must create nothing');
  });

  await t.test('refuses a heat.env the whole world can read', () => {
    const dir = tmpDir(t, 'heat-sidecar-perm-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const stage = path.join(dir, 'stage');
    assert.equal(runInstaller(['--stage-only'], { orgPrefix: prefix, orgEnv: path.join(dir, 'absent.env'), stageDir: stage }).code, 0);
    const envFile = path.join(stage, 'etc/linkup-heat/heat.env');
    fs.chmodSync(envFile, 0o644);
    const res = runInstaller(['--preflight'], { orgPrefix: prefix, orgEnv: path.join(dir, 'absent.env'), stageDir: stage });
    assert.equal(res.code, 1);
    assert.match(res.out, /must be 0600/);
  });

  await t.test('--print-nginx renders the snippet without touching the host', () => {
    const dir = tmpDir(t, 'heat-sidecar-print-');
    const prefix = path.join(dir, 'org');
    fakeOrgPrefix(prefix);
    const stage = path.join(dir, 'stage');
    const res = runInstaller(['--print-nginx'], { orgPrefix: prefix, orgEnv: path.join(dir, 'absent.env'), stageDir: stage, extraEnv: { HEAT_PORT: '8799' } });
    assert.equal(res.code, 0, res.out);
    assert.match(res.out, /proxy_pass http:\/\/127\.0\.0\.1:8799;/);
    assert.equal(fs.existsSync(stage), false);
  });
});
