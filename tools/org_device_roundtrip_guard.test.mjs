/**
 * Fake-fire-by-default gate for `tools/e2e/org_device_roundtrip.mjs` (review of c621606, ORG-E2E-DEVICE).
 *
 * WHY: the runner writes a REAL LOW-6 report into whatever origin it targets — default
 * `--category=4`, fire_smoke — and a report whose desk leg did not run is left ACTIVE on that desk.
 * When the branch landed it also carried `const DEFAULT_BASE = 'https://linkup.zuik.us.to'`, so
 * `node tools/e2e/org_device_roundtrip.mjs` with no arguments (the run a developer makes to see what
 * the script does) enrolled a synthetic install and posted a fabricated fire report at the LIVE
 * festival organizer, where the desk kept it. Loopback is not a safe fallback either: inside CT120
 * `127.0.0.1:8788` IS that same org service. The only safe policy is "the origin is named, never
 * guessed", and an unguarded default comes back the moment someone finds it convenient.
 *
 * So this gate pins the policy in two directions:
 *   1. the argument parser resolves `base` from an explicit source only ($ORG_E2E_BASE / --base /
 *      --local) and has no origin constant to fall back on;
 *   2. a zero-argument run exits 2 with the refusal BEFORE it opens a socket — asserted by running
 *      the real script and checking that the walk never started.
 *
 * Direction 2 is skipped (with the reason) while direction 1 is red: executing a script that still
 * has a default origin would send that traffic to production, which is the hazard this file exists
 * to remove. The suite still fails there, on direction 1. Node only, no network, no build.
 *
 *   node --test tools/org_device_roundtrip_guard.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');
const RUNNER = path.join(REPO, 'tools/e2e/org_device_roundtrip.mjs');
const SRC = fs.readFileSync(RUNNER, 'utf8');

/** The `base:` initializer of the options object literal in parseArgs, or null if it is not found. */
function baseInitializer(src) {
  const m = /^[ \t]*base:[ \t]*([^\n,]+),/m.exec(src);
  return m ? m[1].trim() : null;
}

/** A live origin only ever comes from the environment or the flag; nothing is compiled in. */
const ALLOWED_INITIALIZER = 'process.env.ORG_E2E_BASE || null';

test('the argument parser has no default origin: base is explicit or absent', () => {
  const init = baseInitializer(SRC);
  assert.ok(init, 'could not find the `base:` initializer in parseArgs — re-read tools/e2e/org_device_roundtrip.mjs before trusting this gate');
  assert.equal(
    init,
    ALLOWED_INITIALIZER,
    'the runner must resolve `base` from $ORG_E2E_BASE only, with no fallback constant: '
      + `got \`base: ${init}\`. A default origin means a zero-argument run posts a fabricated fire_smoke `
      + 'report at whatever it points to (it used to be the production origin).',
  );
});

test('no origin constant is left behind for a future default to fall back on', () => {
  assert.doesNotMatch(
    SRC,
    /DEFAULT_BASE/,
    'a DEFAULT_BASE-style origin constant is back (or never left): the origin must be named per run, '
      + 'not compiled in. See the ORIGIN_REQUIRED comment above parseArgs.',
  );
});

test('the refusal is wired into parseArgs, not just described in a comment', () => {
  assert.match(
    SRC,
    /if \(!opts\.help && !opts\.local && !opts\.base\) throw new Error\(ORIGIN_REQUIRED\)/,
    'parseArgs must throw ORIGIN_REQUIRED when nothing names the origin (help/local exempt); '
      + 'a comment is not a guard.',
  );
  assert.match(
    SRC,
    /^const ORIGIN_REQUIRED =/m,
    'the ORIGIN_REQUIRED message (which tells the operator how to name an origin) is gone',
  );
});

test('a zero-argument run refuses before it touches any origin', (t) => {
  const init = baseInitializer(SRC);
  if (init !== ALLOWED_INITIALIZER) {
    t.skip('the parser still has a default origin: not executing the script, it would post there');
    return;
  }

  const env = { ...process.env };
  delete env.ORG_E2E_BASE;
  delete env.ORG_E2E_DESK_SECRET;
  delete env.ORG_E2E_DESK_TOKEN;
  delete env.ORG_E2E_ORG_PUBKEY;

  const run = spawnSync(process.execPath, [RUNNER], { cwd: REPO, env, encoding: 'utf8', timeout: 30_000 });
  assert.equal(run.status, 2, `expected exit 2 (could not start), got ${run.status}`);
  assert.match(
    `${run.stderr}${run.stdout}`,
    /no origin to test/,
    'the refusal must say why and how to name an origin',
  );
  assert.doesNotMatch(
    run.stdout,
    /== ORG-E2E-DEVICE roundtrip ==/,
    'the walk started without an origin: something opened a socket against a guessed target',
  );
});

test('--help still works without an origin, so the usage text stays reachable', () => {
  const env = { ...process.env };
  delete env.ORG_E2E_BASE;
  const run = spawnSync(process.execPath, [RUNNER, '--help'], { cwd: REPO, env, encoding: 'utf8', timeout: 30_000 });
  assert.equal(run.status, 0, `--help must exit 0, got ${run.status}: ${run.stderr}`);
  assert.match(run.stdout, /--base=<url>\s+origin to test \(REQUIRED for a live run/, 'the usage text must state that --base is required');
});

/**
 * The same policy in the other direction: the run must not leak the credential it is given.
 * `POST /org/v1/session` answers with the desk bearer, and that answer lands in run.exchanges, is
 * printed by --verbose and is written to disk by --json — a JSON report attached to a task would
 * otherwise ship a live desk token.
 */
test('a desk session token never reaches the run report', () => {
  assert.match(SRC, /function redactResponse\(json\)/, 'there is no response-redaction helper');
  assert.match(
    SRC,
    /response: redactResponse\(json\)/,
    'run.exchanges keeps the raw session response, so --json writes the desk bearer to disk',
  );
  assert.match(
    SRC,
    /token: '<redacted>'/,
    'the redaction helper must replace the token field, not just mention it',
  );
  assert.doesNotMatch(
    SRC,
    /console\.log\(`  <- \$\{response\.status\}.*JSON\.stringify\(json \?\?/,
    'the --verbose response line prints the raw body',
  );
});
