#!/usr/bin/env node
/**
 * Vector-drift guard (task a46e2254; warmth itself was superseded by `d433384`, main `3dd9485`).
 *
 * WHY: main went red because `core/signal/cal2_rssi.mjs` changed the distance maths (ede0a54), the ports and
 * core tests all followed the new maths, but `core/radar/traces/warmth_vectors.json` was never regenerated.
 * The warmth numbers were fixed properly in `d433384` (CAL-2 breakpoint, no test weakened); this branch keeps
 * only the structural guard, so the same class of drift cannot merge unseen again.
 * The check existed in CI as a hand-written list of `node core/<domain>/gen_<name>.mjs --check` steps, so it
 * only covered the generators someone remembered to add — and a green step list says nothing about a new one.
 *
 * This script DISCOVERS every `core/<domain>/gen_*.mjs` and requires each to reproduce its committed vectors,
 * so:
 *  - a maths change anywhere is caught by the next run, in every generated file that depends on it;
 *  - a new generator is covered the moment it exists (no list to update, no step to forget);
 *  - one command, one exit code, for CI and for humans: `node tools/check_vectors.mjs`.
 *
 *   node tools/check_vectors.mjs              # table + summary, exit 1 if anything is dirty
 *   node tools/check_vectors.mjs --list       # just the discovered generators
 *   node tools/check_vectors.mjs --quiet      # only failures
 *
 * Deliberately NOT wired to `--write`: this tool never mutates a vectors file. Regenerating is
 * `node core/<domain>/gen_<name>.mjs` and must be reviewed like any other change.
 */

import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');

const ARGS = new Set(process.argv.slice(2));

/** All `core/<domain>/gen_*.mjs`, the scripts that own a generated vectors/traces file. */
export function discoverGenerators(root = REPO) {
  const coreDir = path.join(root, 'core');
  if (!fs.existsSync(coreDir)) throw new Error(`no core/ directory under ${root}`);
  const out = [];
  for (const domain of fs.readdirSync(coreDir, { withFileTypes: true })) {
    if (!domain.isDirectory()) continue;
    const dir = path.join(coreDir, domain.name);
    for (const file of fs.readdirSync(dir, { withFileTypes: true })) {
      if (!file.isFile() || !/^gen_.*\.mjs$/.test(file.name)) continue;
      out.push(path.relative(root, path.join(dir, file.name)));
    }
  }
  // Stable order so the output (and any snapshot of it) is comparable run to run.
  return out.sort();
}

/**
 * `core/<domain>/traces/*.json` files that no generator claims.
 *
 * Discovery only sees what a `gen_*.mjs` owns, so a vectors file with no generator is invisible by
 * construction: `--check` cannot run it, and the drift guard certifies everything except it. That was true of
 * `core/radar/traces/indoor_fix_vectors.json` until 2722e9a4 gave it one, and it is the reason this check
 * exists. "Claims" means the generator's own source names the file, which is the only mechanical relation the
 * two have; anything else is a convention nobody can enforce.
 *
 * @param {string} [root] repo root, for tests
 * @returns {string[]} repo-relative paths, sorted, e.g. `core/radar/traces/orphan_vectors.json`
 */
export function unclaimedVectorFiles(root = REPO) {
  const generators = discoverGenerators(root);
  const sources = new Map(generators.map((g) => [g, fs.readFileSync(path.join(root, g), 'utf8')]));
  const out = [];
  const coreDir = path.join(root, 'core');
  for (const domain of fs.readdirSync(coreDir, { withFileTypes: true })) {
    if (!domain.isDirectory()) continue;
    const traces = path.join(coreDir, domain.name, 'traces');
    if (!fs.existsSync(traces)) continue;
    for (const file of fs.readdirSync(traces, { withFileTypes: true })) {
      if (!file.isFile() || !file.name.endsWith('.json')) continue;
      const claimed = generators.some((g) => sources.get(g).includes(file.name));
      if (!claimed) out.push(`core/${domain.name}/traces/${file.name}`);
    }
  }
  return out.sort();
}

export function runCheck(relativePath, root) {
  const result = spawnSync(process.execPath, [path.join(root, relativePath), '--check'], {
    cwd: root,
    encoding: 'utf8',
    timeout: 120_000,
  });
  const output = `${result.stdout ?? ''}${result.stderr ?? ''}`.trim();
  return { ok: result.status === 0, status: result.status, output };
}

function main() {
  const root = REPO;
  const generators = discoverGenerators(root);
  if (generators.length === 0) {
    console.error('check_vectors: no core/*/gen_*.mjs found — the guard would cover nothing, failing');
    process.exitCode = 1;
    return;
  }
  if (ARGS.has('--list')) {
    for (const g of generators) console.log(g);
    return;
  }

  const failures = [];
  for (const generator of generators) {
    const res = runCheck(generator, root);
    if (!res.ok) failures.push({ generator, ...res });
    if (!ARGS.has('--quiet')) {
      console.log(`${res.ok ? 'OK   ' : 'DIRTY'} ${generator}${res.ok ? '' : `  ->  ${res.output.split('\n')[0]}`}`);
    }
  }

  // A traces file no generator claims cannot be checked at all: name it, and say who should claim it.
  const unclaimed = unclaimedVectorFiles(root);
  if (unclaimed.length > 0) {
    console.error(`${unclaimed.length} vectors file(s) that no core/<domain>/gen_*.mjs claims:`);
    for (const file of unclaimed) {
      const domain = file.split('/')[1];
      const stem = path.basename(file).replace(/\.json$/, '').replace(/_vectors$/, '');
      console.error(`  ${file}`);
      console.error(`    no generator names this file, so --check never runs it. Add core/${domain}/gen_${stem}.mjs`);
      console.error(`    (or move it out of traces/ if it is fixture data, not generated vectors).`);
    }
    process.exitCode = 1;
  }

  console.log('');
  if (failures.length === 0 && unclaimed.length === 0) {
    console.log(`${generators.length}/${generators.length} generators reproduce their committed vectors`);
    return;
  }
  if (failures.length === 0) {
    console.log(`${generators.length}/${generators.length} generators reproduce, but ${unclaimed.length} vectors file(s) are unclaimed (above).`);
    return;
  }
  console.log(`${generators.length - failures.length}/${generators.length} generators OK, ${failures.length} dirty:`);
  for (const f of failures) {
    console.log(`  ${f.generator}`);
    for (const line of f.output.split('\n').filter(Boolean)) console.log(`    ${line}`);
    console.log(`    fix: node ${f.generator}   (then review the vectors diff like any other change)`);
  }
  console.log('\na maths change that moves a vectors file must land its regenerated vectors in the same commit.');
  process.exitCode = 1;
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
