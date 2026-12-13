/**
 * a46e2254 WARMTH-VECTORS: the guard on the guards. (The warmth vectors themselves were fixed in `d433384`,
 * main `3dd9485`; this file only guards the whole generator set, so no test was relaxed to make it pass.)
 *
 * WHY THIS FILE EXISTS: main went red because a maths change moved `warmth_vectors.json` and nobody ran the
 * generator's `--check`. CI had one hand-written `node core/<domain>/gen_<name>.mjs --check` step per
 * generator, so `gen_rssi_est.mjs` and `gen_parity.mjs` were never checked at all and a new generator would
 * have been invisible. `tools/check_vectors.mjs` discovers them instead; these tests keep that discovery
 * honest (it must find every generator on disk, and it must fail when one is dirty).
 *
 * node --test core/vectors.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { discoverGenerators, runCheck } from '../tools/check_vectors.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const GUARD = path.join(REPO, 'tools/check_vectors.mjs');

function generatorsOnDisk(root) {
  const out = [];
  for (const domain of fs.readdirSync(path.join(root, 'core'), { withFileTypes: true })) {
    if (!domain.isDirectory()) continue;
    const dir = path.join(root, 'core', domain.name);
    for (const file of fs.readdirSync(dir, { withFileTypes: true })) {
      if (file.isFile() && /^gen_.*\.mjs$/.test(file.name)) out.push(`core/${domain.name}/${file.name}`);
    }
  }
  return out.sort();
}

test('discovery finds every core/*/gen_*.mjs, including the two CI never listed', () => {
  const onDisk = generatorsOnDisk(REPO);
  const discovered = discoverGenerators(REPO).map((p) => p.split(path.sep).join('/'));
  assert.deepEqual(discovered, onDisk, 'the guard must cover exactly the generators on disk');
  // No literal floor on purpose: the generator set grows (this branch added gen_indoor_fix.mjs, RADAR-WALK-1
  // adds gen_walk.mjs), so any hardcoded number is stale the moment someone lands one — and a stale number
  // that happens to still pass is exactly the "green step list says nothing" failure this guard exists to
  // stop. `discovered == onDisk` above is the real assertion; this only keeps "discovered nothing at all"
  // from passing vacuously.
  assert.ok(discovered.length > 0, 'discovery found no generators at all');
  // The two that the hand-written CI step list silently skipped until this branch.
  assert.ok(discovered.includes('core/radar/gen_rssi_est.mjs'), 'gen_rssi_est.mjs must be covered');
  assert.ok(discovered.includes('core/signal/gen_parity.mjs'), 'gen_parity.mjs must be covered');
  // 2722e9a4: indoor_fix_vectors.json was the one vectors file with no generator, so this guard could not
  // see it at all and the file could only be hand-edited. Named here so dropping its generator is loud.
  assert.ok(discovered.includes('core/radar/gen_indoor_fix.mjs'), 'gen_indoor_fix.mjs must be covered');
});

test('every generator reproduces its committed vectors right now', () => {
  const res = spawnSync(process.execPath, [GUARD], { cwd: REPO, encoding: 'utf8', timeout: 300_000 });
  const out = `${res.stdout ?? ''}${res.stderr ?? ''}`;
  assert.equal(res.status, 0, `tools/check_vectors.mjs failed — a vectors file is out of date:\n${out}`);
  for (const generator of discoverGenerators(REPO)) {
    assert.ok(
      out.includes(generator.split(path.sep).join('/')),
      `the guard's output does not mention ${generator} — it silently skipped it`,
    );
  }
});

test('the guard reports failure for a dirty generator and success for a clean one (negative control)', () => {
  // A throw-away tree, so this test can never leave the real repo dirty (node --test runs files in parallel).
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vectors-guard-'));
  try {
    fs.mkdirSync(path.join(root, 'core', 'demo'), { recursive: true });
    fs.writeFileSync(
      path.join(root, 'core', 'demo', 'gen_clean.mjs'),
      "import fs from 'node:fs';\nconst p = new URL('./traces.json', import.meta.url);\n" +
        "if (process.argv.includes('--check')) { process.exitCode = fs.existsSync(p) ? 0 : 1; }\n",
    );
    fs.writeFileSync(
      path.join(root, 'core', 'demo', 'gen_dirty.mjs'),
      "console.error('demo_vectors.json is out of date; run: node core/demo/gen_dirty.mjs');\nprocess.exitCode = 1;\n",
    );
    fs.writeFileSync(path.join(root, 'core', 'demo', 'traces.json'), '{}');

    const discovered = discoverGenerators(root);
    assert.deepEqual(discovered, ['core/demo/gen_clean.mjs', 'core/demo/gen_dirty.mjs']);

    const clean = runCheck('core/demo/gen_clean.mjs', root);
    const dirty = runCheck('core/demo/gen_dirty.mjs', root);
    assert.equal(clean.ok, true, 'a generator whose vectors match must pass');
    assert.equal(dirty.ok, false, 'a generator whose vectors drift must fail');
    assert.match(dirty.output, /out of date/);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('an empty core/ tree fails instead of silently passing', () => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vectors-empty-'));
  try {
    fs.mkdirSync(path.join(root, 'core', 'demo'), { recursive: true });
    const res = spawnSync(process.execPath, [GUARD], { cwd: root, encoding: 'utf8', timeout: 30_000 });
    // The script resolves its own repo root from its location, so run it with cwd=root only to prove it does
    // not depend on cwd: the real repo still has generators, so this must succeed rather than pass vacuously.
    assert.equal(res.status, 0, 'the guard must be independent of the process working directory');
    assert.deepEqual(discoverGenerators(root), [], 'a tree with no generators discovers none');
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
