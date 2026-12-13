/**
 * Generator-dependency probe (follow-on from the vector work: a46e2254 guard, 2722e9a4 generator).
 *
 * WHY: the drift guard proves a generator REPRODUCES its committed vectors. It cannot prove the generator
 * *computes* them. A generator that read its own committed file and wrote it back — or that hardcoded the
 * numbers it "generates" — would pass `--check` forever, and so would every test that replays those vectors.
 * That is the same class of hole as an assertion that cannot fail, one level up: the guard would be
 * certifying a stub.
 *
 * METHOD: for each generator, mutate ONE INPUT it reads — a constant in the module it imports from, or the
 * fixture it parses — regenerate, and require the committed vectors to change. Every mutation is reverted and
 * every touched file is restored byte-for-byte, and the whole tree is re-hashed at the end, so the test leaves
 * nothing behind. Mutating an input while holding the output proves the arrow actually runs that way.
 *
 * Two assertions per generator, because "the bytes changed" alone is weak:
 *   a) some generated file's content changed, and
 *   b) at least one changed line does NOT contain the injected literal — otherwise the only difference could
 *      be the generator echoing the constant into a `constants` block, which proves nothing about the maths.
 *
 * Coverage is discovered, never listed: every `core/<domain>/gen_*.mjs` on disk must have a probe here, so a
 * new generator cannot slip in without one (and this file is the place that fails, with its name).
 *
 * Known non-targets: files under `core/**\/traces/` are all probed. The two GPS/PDR track sources
 * (gen_walk.mjs) and the indoor-fix classifier (gen_indoor_fix.mjs) live on their own branches; probes for
 * them are included and simply skipped while those generators are absent, so this file needs no edit when
 * they land.
 *
 *   node --test tools/vector_dependency.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { discoverGenerators, unclaimedVectorFiles } from './check_vectors.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '..');

/** All files a generator may write: the traces it owns and the fixtures it may regenerate. */
function watchedFiles() {
  const out = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      const p = path.join(dir, entry.name);
      if (entry.isDirectory()) {
        if (entry.name === 'node_modules' || entry.name === '.git') continue;
        walk(p);
      } else if (entry.name.endsWith('.json')) {
        out.push(path.relative(REPO, p).split(path.sep).join('/'));
      }
    }
  };
  walk(path.join(REPO, 'core'));
  walk(path.join(REPO, 'fixtures'));
  return out.sort();
}

const sha = (file) => crypto.createHash('sha256').update(fs.readFileSync(path.join(REPO, file))).digest('hex');

function snapshot() {
  const map = new Map();
  for (const file of watchedFiles()) map.set(file, sha(file));
  return map;
}

/**
 * One probe per generator. `text` mutations replace an exact snippet in a file the generator reads (the
 * snippet must be unique: that is asserted, so a silent no-op replacement cannot pass as a probe);
 * `json` mutations edit a parsed input. Neither touches a generator's own output.
 */
const PROBES = {
  'core/heatmap/gen_heatmap.mjs': [
    { file: 'core/heatmap/heatmap.mjs', from: 'minReporters: 3,', to: 'minReporters: 4,' },
  ],
  'core/heatmap/gen_heatgrid.mjs': [
    // The privacy floor is this generator's premise: raise it from 3 to 4 and the sub-floor cells that publish
    // nothing become a different set, so the committed vectors must move. (Moving microDegPerCell instead would
    // also move them, but it pushes the corner-cell fixtures out of their own domain and the probe would prove
    // a crash rather than a dependency.)
    { file: 'core/heatmap/grid.mjs', from: 'minReporters: HEAT_CONSTANTS.minReporters,', to: 'minReporters: 4,' },
  ],
  'core/heatmap/gen_crowd_key.mjs': [
    { file: 'core/heatmap/crowd_key.mjs', from: "hkdfInfo: 'linkup-crowd-key-v1',", to: "hkdfInfo: 'linkup-crowd-key-v0'," },
  ],
  'core/map/gen_venues.mjs': [
    // The fixture IS this generator's input; its case inputs are derived from the venues it parses.
    { json: 'fixtures/map/venues.json', apply: (doc) => {
      const halo = doc.venues.find((v) => v.id === 'halo');
      halo.center = [26.123456, 44.123456];
    } },
  ],
  'core/meet/gen_meet.mjs': [
    { file: 'core/meet/meet_link.mjs', from: 'maxMessageBytes: 280,', to: 'maxMessageBytes: 250,' },
  ],
  'core/meet/gen_pin.mjs': [
    // The TTL decides which status/guidance cases are fresh vs expired (and which sender fixes are stale), so
    // shortening it must move computed states and labels, not just the echoed constant.
    { file: 'core/meet/pin_link.mjs', from: 'ttlSec: 1800,', to: 'ttlSec: 1700,' },
  ],
  'core/netloc/gen_netloc.mjs': [
    { file: 'core/netloc/netloc.mjs', from: "hkdfInfoPrefix: 'linkup-netloc-v1',", to: "hkdfInfoPrefix: 'linkup-netloc-probe'," },
  ],
  'core/ranging/gen_velocity_bearing.mjs': [
    // The sigma gate decides whether an arrow is drawn AT ALL, so tightening it must turn resolved cases into
    // refusals — lines that cannot be the echoed constant because they carry verdict/reason/source instead.
    // (Not `nativeMaxSigmaDeg`, whose text also contains `maxSigmaDeg`: the probe snippet must be unique, and
    // the two spaces anchor it to the VB_CONSTANTS line.)
    { file: 'core/ranging/velocity_bearing.mjs', from: '  maxSigmaDeg: 25,', to: '  maxSigmaDeg: 5,' },
  ],
  'core/radar/gen_assist.mjs': [
    { file: 'core/radar/assist.mjs', from: 'ownMaxAgeSec: 10,', to: 'ownMaxAgeSec: 11,' },
  ],
  'core/radar/gen_compass.mjs': [
    // One tick of the enter hysteresis is what separates look_around from arrow, so moving it must move the vectors.
    { file: 'core/radar/compass.mjs', from: 'arrowEnterTicks: 2,', to: 'arrowEnterTicks: 3,' },
  ],
  'core/radar/gen_fuse.mjs': [
    { file: 'core/radar/fuse.mjs', from: 'k: 2.5,', to: 'k: 2.6,' },
  ],
  'core/radar/gen_indoor_fix.mjs': [
    { file: 'core/radar/indoor_fix.mjs', from: 'minAccuracyM: 27,', to: 'minAccuracyM: 30,' },
  ],
  'core/radar/gen_radar3.mjs': [
    { file: 'core/radar/radar.mjs', from: 'cacheTtlSec: 45,', to: 'cacheTtlSec: 46,' },
  ],
  'core/radar/gen_rssi_est.mjs': [
    { file: 'core/radar/rssi_est.mjs', from: 'minTrackApertureM: 8.0,', to: 'minTrackApertureM: 9.0,' },
  ],
  'core/radar/gen_walk.mjs': [
    { file: 'core/radar/walk.mjs', from: 'stepLengthM: 0.7,', to: 'stepLengthM: 0.75,' },
  ],
  'core/radar/gen_warmth.mjs': [
    { file: 'core/radar/warmth.mjs', from: 'boundariesM: Object.freeze([2, 10, 20, 50]),', to: 'boundariesM: Object.freeze([2.5, 10, 20, 50]),' },
  ],
  'core/reports/gen_reports.mjs': [
    { file: 'core/reports/report.mjs', from: 'maxHops: 2,', to: 'maxHops: 3,' },
  ],
  'core/session/gen_session.mjs': [
    // The 15-minute epoch divides every advertisement token, so shortening it rewrites the epoch numbers the
    // vectors carry (1996750 -> 2995125 at the fixture base time) plus the token chosen per epoch: epochFor()
    // and the ring running, not the constant echoed into the `constants` block. Pre-registered ahead of
    // feat/spec-te2-session (TE-2, which is 500+ commits behind main and owns core/session/), same as the
    // gen_walk/gen_indoor_fix probes: skipped, and reported as skipped, until that branch lands.
    { file: 'core/session/session.mjs', from: 'tokenEpochSec: 900,', to: 'tokenEpochSec: 600,' },
  ],
  'core/signal/gen_cal2.mjs': [
    { file: 'core/signal/cal2_rssi.mjs', from: 'processNoiseQPerSec: 0.8,', to: 'processNoiseQPerSec: 0.9,' },
  ],
  'core/signal/gen_parity.mjs': [
    { file: 'core/signal/hll.mjs', from: 'DEFAULT_HLL_PRECISION = 11;', to: 'DEFAULT_HLL_PRECISION = 12;' },
  ],
  'core/signal/gen_windowed.mjs': [
    { file: 'core/signal/windowed_hll.mjs', from: 'bucketCount: 8,', to: 'bucketCount: 7,' },
  ],
  'core/uwb/gen_uwb.mjs': [
    // The sighting window is rendered as a minute count ("Last seen 4 min ago"), so moving the divisor rewrites
    // labels with numbers that appear nowhere else in uwb_vectors.json: the only thing that can have produced
    // them is fallbackState() running on this input, which is what the probe has to prove.
    // Not the contract floors: minAndroidApi 31->32 (fix/uwb-gen-vector-probe eb52eb2) moves nothing at all —
    // no case sits at API 31 or 32, so no negotiate() verdict changes — and 31->30 does flip android-too-old to
    // ok, but every line it rewrites (useUwb, reason, mode) already exists in another case, so this guard's
    // position-independent line diff sees only the snake_case `min_android_api` echo: a pass that would prove
    // the constant was copied into the vectors, not read by the maths.
    { file: 'core/uwb/uwb.mjs', from: 'const minutes = Math.floor(seen / 60);', to: 'const minutes = Math.floor(seen / 30);' },
  ],
};

function runGenerator(generator, extraArgs = []) {
  const res = spawnSync(process.execPath, [path.join(REPO, generator), ...extraArgs], {
    cwd: REPO,
    encoding: 'utf8',
    timeout: 120_000,
  });
  return { status: res.status, out: `${res.stdout ?? ''}${res.stderr ?? ''}`.trim() };
}

function applyMutation(mutation) {
  const file = mutation.file ?? mutation.json;
  const abs = path.join(REPO, file);
  const original = fs.readFileSync(abs);
  if (mutation.json) {
    const doc = JSON.parse(original.toString('utf8'));
    mutation.apply(doc);
    fs.writeFileSync(abs, JSON.stringify(doc, null, 2) + '\n');
    return { file, original };
  }
  const text = original.toString('utf8');
  const occurrences = text.split(mutation.from).length - 1;
  assert.equal(
    occurrences,
    1,
    `${file}: the probe snippet ${JSON.stringify(mutation.from)} appears ${occurrences} time(s), expected exactly 1 — ` +
      'a probe that matches nothing (or too much) would "pass" without mutating the input it claims to',
  );
  fs.writeFileSync(abs, text.replace(mutation.from, mutation.to));
  return { file, original };
}

/** Lines that differ between two texts, regardless of position (generated JSON is rewritten wholesale). */
function changedLines(before, after) {
  const b = new Set(before.split('\n'));
  const a = new Set(after.split('\n'));
  const changed = [];
  for (const line of a) if (!b.has(line)) changed.push(line);
  return changed;
}

/**
 * True when at least one changed line is NOT just the mutated literal reappearing. A generator that echoes its
 * constants into a `constants` block would otherwise "prove" a dependency it does not have.
 */
export function computedBeyondEcho(diffs, literals) {
  return diffs.some((d) => d.lines.some((line) => !literals.some((lit) => line.includes(lit))));
}

function probe(generator) {
  const mutations = PROBES[generator];
  assert.ok(mutations && mutations.length > 0, `no dependency probe for ${generator} — add one to PROBES`);

  // (0) The generator must be green before mutation, else "the bytes changed" proves nothing.
  const baseline = runGenerator(generator, ['--check']);
  assert.equal(baseline.status, 0, `${generator}: --check is not green before probing:\n${baseline.out}`);

  const before = snapshot();
  const texts = new Map([...before.keys()].map((f) => [f, fs.readFileSync(path.join(REPO, f), 'utf8')]));

  const backups = [];
  try {
    for (const mutation of mutations) backups.push(applyMutation(mutation));

    const run = runGenerator(generator);
    assert.equal(run.status, 0, `${generator}: failed while regenerating with a mutated input:\n${run.out}`);

    const after = snapshot();
    const mutated = new Set(mutations.map((m) => m.file ?? m.json));
    // A file the probe itself edited is not evidence: the generator must have written something ELSE.
    const changed = [...after.keys()].filter((f) => !mutated.has(f) && before.get(f) !== after.get(f));
    assert.ok(
      changed.length > 0,
      `${generator}: mutating ${mutations.map((m) => m.file ?? m.json).join(', ')} left every generated file ` +
        'byte-identical — this generator may be a pass-through copy of its own output, or the constant is not read',
    );

    const literals = mutations.filter((m) => m.to).map((m) => m.to);
    const diffs = changed.map((f) => ({ file: f, lines: changedLines(texts.get(f) ?? '', fs.readFileSync(path.join(REPO, f), 'utf8')) }));
    const totalChanged = diffs.reduce((n, d) => n + d.lines.length, 0);
    const computed = computedBeyondEcho(diffs, literals);
    assert.ok(
      computed,
      `${generator}: the only changed lines are echoes of the mutated literal ` +
        `(${literals.join(', ')}) — ${totalChanged} line(s) in ${changed.join(', ')}; that shows the constant is ` +
        'copied into the vectors, not that the maths reads it',
    );

    return { changed };
  } finally {
    // Restore the mutated inputs AND any file the generator rewrote, then verify the tree is pristine.
    for (const { file, original } of backups) fs.writeFileSync(path.join(REPO, file), original);
    for (const file of before.keys()) {
      const abs = path.join(REPO, file);
      const now = fs.readFileSync(abs, 'utf8');
      if (now !== texts.get(file)) fs.writeFileSync(abs, texts.get(file));
    }
  }
}

test('every core/*/gen_*.mjs has a dependency probe', () => {
  const discovered = discoverGenerators(REPO).map((p) => p.split(path.sep).join('/'));
  const missing = discovered.filter((g) => !PROBES[g]);
  assert.deepEqual(missing, [], `generators with no probe: ${missing.join(', ')} — every generator must be proved to read an input`);
  // Probes for generators that are not on this branch are fine (they land with their own branch); say which.
  const absent = Object.keys(PROBES).filter((g) => !discovered.includes(g));
  assert.ok(discovered.length > 0, 'discovery found no generators at all — this test would pass vacuously');
  if (absent.length > 0) {
    // Not a failure: the probe set is allowed to be ahead of main. Reported so nobody thinks it ran.
    console.log(`vector_dependency: ${absent.length} probe(s) skipped, generator not on this tree: ${absent.join(', ')}`);
  }
});

test('every generator reads at least one input it cannot fake', () => {
  const discovered = discoverGenerators(REPO).map((p) => p.split(path.sep).join('/'));
  const results = [];
  const failures = [];
  const pristine = snapshot();
  try {
    for (const generator of discovered) {
      try {
        const r = probe(generator);
        results.push({ generator, ...r });
        console.log(`  bites: ${generator} -> ${r.changed.join(', ')}`);
      } catch (e) {
        failures.push(`${generator}: ${e.message}`);
      }
    }
  } finally {
    // Global restoration check: whatever happened above, the tree must be byte-identical to how it started.
    const now = snapshot();
    for (const [file, hash] of pristine) {
      assert.equal(now.get(file), hash, `${file} was left modified by the probe — restore it (the probe must be invisible)`);
    }
  }
  assert.deepEqual(
    failures,
    [],
    `${failures.length} of ${discovered.length} generators did not bite — each one either ignores the input it ` +
      `claims to read, is a pass-through copy of its committed vectors, or needs a different probe input:\n` +
      failures.join('\n'),
  );
  assert.deepEqual(results.map((r) => r.generator), discovered, 'every discovered generator was probed');
  console.log(`vector_dependency: ${results.length}/${discovered.length} generators bite (a mutated input changed their vectors)`);
});

test('the "not merely echoing the constant" check rejects an echo-only change (negative control)', () => {
  const echoOnly = [{ file: 'x_vectors.json', lines: ['    "reemitSec": 91,', '    "reemitSec": 91,'] }];
  assert.equal(
    computedBeyondEcho(echoOnly, ['"reemitSec": 91,']),
    false,
    'a diff made only of the mutated literal must not count as a computed dependency',
  );
  const computed = [
    { file: 'x_vectors.json', lines: ['    "reemitSec": 91,', '    "frame_len": 127,'] },
  ];
  assert.equal(
    computedBeyondEcho(computed, ['"reemitSec": 91,']),
    true,
    'a changed line that is not the literal is what proves the maths read it',
  );
});

/**
 * Handoff note (a46e2254 -> venues3 -> here): the traces-claims assertion was assigned to venues3 because they
 * own tools/check_vectors.mjs; venues3 is on the BUGHUNT-2 request-changes round, so it moved to this branch
 * rather than waiting. The check itself lives in the guard (it is a guard property, not a probe property); this
 * is the test that keeps it honest, and it is here rather than in core/vectors.test.mjs so venues3's file is
 * untouched while they are mid-round.
 */
test('every core/*/traces/*.json is claimed by some generator (a vectors file no generator writes is invisible)', () => {
  assert.deepEqual(unclaimedVectorFiles(REPO), [], 'these traces files have no gen_*.mjs, so --check never runs them');

  // Negative control in a throw-away tree: an orphan is reported, and a claimed file is not.
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'vectors-claims-'));
  try {
    fs.mkdirSync(path.join(root, 'core', 'demo', 'traces'), { recursive: true });
    fs.writeFileSync(path.join(root, 'core', 'demo', 'gen_claimed.mjs'), "const p = './traces/claimed_vectors.json';\n");
    fs.writeFileSync(path.join(root, 'core', 'demo', 'traces', 'claimed_vectors.json'), '{}\n');
    fs.writeFileSync(path.join(root, 'core', 'demo', 'traces', 'orphan_vectors.json'), '{}\n');
    assert.deepEqual(unclaimedVectorFiles(root), ['core/demo/traces/orphan_vectors.json']);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});
