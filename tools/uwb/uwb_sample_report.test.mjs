/**
 * Tests for `tools/uwb/uwb_sample_report.mjs` — the report that turns the pulled `linkup-events.jsonl` files from
 * the two-iPhone UWB spike into the per-mark table `docs/ops/UWB-FIELD-RUNBOOK.md` §3 asks for.
 *
 * WHY THESE TESTS ARE THE POINT OF THE TOOL
 * ----------------------------------------
 * The whole reason SPIKE-COPY-RESULTS wrote `uwb_sample` at all is that the field sheet was transcribed by hand and
 * the number the check exists to produce kept getting lost or polished. So the properties tested here are the
 * refusals, not the arithmetic:
 *
 *   - a mark with **no samples** prints words and no numbers (never a 0, never a stale median);
 *   - `distance_cm = -1` ("the OS reported no finite distance") is excluded from p10/median/p90 and counted
 *     separately, so a run where half the samples had no distance cannot print a healthy median;
 *   - the same phone pulled twice is refused, because counting one device twice doubles every row;
 *   - samples outside every mark window are reported as holes, not guessed into the nearest mark;
 *   - a run where the session worked but the OS measured **no bearing** is a FAIL, and says so.
 *
 * The arithmetic itself is pinned against fixtures whose statistics are hand-checkable: 21 samples 50..70 cm give
 * p10 52 / median 60 / p90 68 exactly (no interpolation), and 12 samples 96..107 cm give 97.1 / 101.5 / 105.9 (the
 * R-7 interpolation, which is also what `statistics.quantiles(..., method='inclusive')` returns — checked against
 * Python when the fixtures were made).
 *
 * Fixtures live in `tools/uwb/samples/` (synthetic, one file per phone, same LOG-v1 envelope the app writes).
 *
 *   node --test tools/uwb/uwb_sample_report.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  NO_FINITE_DISTANCE,
  UsageError,
  assertNoOverlap,
  buildReport,
  detectMarks,
  labelMetres,
  parseArgs,
  parseMarkSpec,
  parseMarksFile,
  parseTimestamp,
  percentile,
  phoneStats,
  readPull,
  renderText,
  resolveMarks,
} from './uwb_sample_report.mjs';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const REPO = path.resolve(HERE, '../..');
const SCRIPT = path.join(HERE, 'uwb_sample_report.mjs');
const SAMPLES = path.join(HERE, 'samples');

/** Repo-relative, so the pasted report in a failure message reads like the command that produced it. */
const sample = (name) => path.relative(REPO, path.join(SAMPLES, name)).split(path.sep).join('/');

// The four tape marks of the runbook, laid out T+0/60/120/180 s in the fixtures. 20 s per mark (§1).
const T = '2026-12-13T10:00:00Z';
const MARK_ARGS = [
  '--mark',
  '0.5 m=2026-12-13T10:00:00Z..2026-12-13T10:00:20Z',
  '--mark',
  '1 m=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z',
  '--mark',
  '3 m=2026-12-13T10:02:00Z..2026-12-13T10:02:20Z',
  '--mark',
  '5 m=2026-12-13T10:03:00Z..2026-12-13T10:03:20Z',
];

/** Run the CLI the way the runbook says to, from the repo root, and keep stdout/stderr/status. */
function run(args, options = {}) {
  const result = spawnSync(process.execPath, [SCRIPT, ...args], {
    cwd: REPO,
    encoding: 'utf8',
    timeout: 60_000,
    ...options,
  });
  return { status: result.status, stdout: result.stdout ?? '', stderr: result.stderr ?? '' };
}

/** The rendered section for one mark, so an assertion cannot accidentally read a neighbouring mark's row. */
function section(stdout, label) {
  const lines = stdout.split('\n');
  const start = lines.findIndex((line) => line.startsWith(`## mark ${label}`));
  assert.notEqual(start, -1, `the report has no section for mark ${label}:\n${stdout}`);
  let end = lines.length;
  for (let i = start + 1; i < lines.length; i += 1) {
    if (lines[i].startsWith('## ')) {
      end = i;
      break;
    }
  }
  return lines.slice(start, end).join('\n');
}

// ---------------------------------------------------------------------------------------------------------------
// Quantiles: the method is part of the measurement
// ---------------------------------------------------------------------------------------------------------------

test('percentile is R-7 (inclusive): exact on 21 samples, interpolated on 12', () => {
  const ascending = Array.from({ length: 21 }, (_, i) => 50 + i);
  assert.equal(percentile(ascending, 0.1), 52);
  assert.equal(percentile(ascending, 0.5), 60);
  assert.equal(percentile(ascending, 0.9), 68);

  const twelve = Array.from({ length: 12 }, (_, i) => 96 + i);
  assert.equal(percentile(twelve, 0.1), 97.1);
  assert.equal(percentile(twelve, 0.5), 101.5);
  assert.equal(percentile(twelve, 0.9), 105.9);

  // Degenerate inputs return the sample or nothing — never a fabricated middle.
  assert.equal(percentile([], 0.5), null);
  assert.equal(percentile([42], 0.5), 42);
  assert.equal(percentile([10, 20], 0.5), 15);
  // a p10 of a two-sample mark is an interpolation, not the smaller value: (n-1)q = 0.1.
  assert.equal(percentile([10, 20], 0.1), 11);
});

test('a no-finite-distance sample is counted, never averaged in as 0', () => {
  const stats = phoneStats([
    { tsMs: T, distanceCm: NO_FINITE_DISTANCE, hasDirection: false, ageMs: 0 },
    { tsMs: 0, distanceCm: 100, hasDirection: true, ageMs: 5 },
    { tsMs: 0, distanceCm: 200, hasDirection: true, ageMs: 7 },
  ]);
  assert.equal(stats.samples, 3);
  assert.equal(stats.distance.noDistance, 1);
  assert.equal(stats.distance.measured, 2);
  assert.equal(stats.distance.median, 150, 'the -1 must not drag the median down');
  // sigma is (p90 - p10) / 2.5632, the Gaussian p10..p90 span — the number that decides "sigma too wide".
  assert.equal(stats.distance.sigma, 31.2);
  assert.equal(stats.direction.count, 2);
  assert.equal(stats.ageMs.median, 5);
});

test('a mark with no samples has no statistics at all (no 0, no null rendered as a number)', () => {
  const stats = phoneStats([]);
  assert.equal(stats.samples, 0);
  assert.equal(stats.distance.median, null);
  assert.equal(stats.distance.sigma, null, 'one measurement or none has no spread, and must not invent one');
  assert.equal(stats.distance.p10, null);
  assert.equal(stats.direction.pct, null);
  assert.equal(stats.ageMs.max, null);
});

// ---------------------------------------------------------------------------------------------------------------
// Argument and attribution parsing
// ---------------------------------------------------------------------------------------------------------------

test('--mark takes a bare label or a window, and refuses an offset-less time', () => {
  assert.deepEqual(parseMarkSpec('3 m'), { label: '3 m', startMs: null, endMs: null });
  assert.deepEqual(parseMarkSpec('1 m=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z'), {
    label: '1 m',
    startMs: Date.parse('2026-12-13T10:01:00Z'),
    endMs: Date.parse('2026-12-13T10:01:20Z'),
  });
  assert.deepEqual(parseMarkSpec('1 m=1797156060000..1797156080000'), {
    label: '1 m',
    startMs: 1797156060000,
    endMs: 1797156080000,
  });
  // A tape mark noted as a wall-clock time has no timezone; guessing UTC is how a 20 s window lands on the
  // wrong rows, so this is a usage error rather than an assumption.
  assert.throws(() => parseMarkSpec('1 m=2026-12-13T10:01:00..2026-12-13T10:01:20'), /no timezone offset/);
  assert.throws(() => parseMarkSpec('1 m=2026-12-13T10:01:20Z..2026-12-13T10:01:00Z'), /END must be after START/);
  assert.throws(() => parseMarkSpec('=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z'), /no label/);
  // A bare label is legal (one mark per pull), so it must NOT throw.
  assert.doesNotThrow(() => parseMarkSpec('1 m'));
});

test('windows that overlap are refused: a sample inside both would be counted twice', () => {
  const overlapping = [
    { label: '1 m', startMs: 0, endMs: 20_000 },
    { label: '3 m', startMs: 15_000, endMs: 35_000 },
  ];
  assert.throws(() => assertNoOverlap(overlapping), /overlap/);
  assert.doesNotThrow(() =>
    assertNoOverlap([
      { label: '1 m', startMs: 0, endMs: 20_000 },
      { label: '3 m', startMs: 20_000, endMs: 40_000 },
    ]),
  );
});

test('two bare labels are ambiguous and refused; one is fine', () => {
  assert.throws(
    () => resolveMarks({ markSpecs: ['1 m', '3 m'], marksFile: null }),
    /claims every sample, but 2 marks/,
  );
  assert.equal(resolveMarks({ markSpecs: ['3 m'], marksFile: null }).length, 1);
  assert.throws(() => resolveMarks({ markSpecs: [], marksFile: null }), /no --mark given/);
  assert.throws(
    () => resolveMarks({ markSpecs: ['3 m'], marksFile: 'marks.json' }),
    /either --marks FILE or --mark SPEC/,
  );
});

test('--marks file and --required parsing', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uwb-marks-'));
  try {
    const file = path.join(dir, 'marks.json');
    fs.writeFileSync(
      file,
      JSON.stringify([
        { label: '0.5 m', start: '2026-12-13T10:00:00Z', end: '2026-12-13T10:00:20Z' },
        { label: '1 m', start: '2026-12-13T10:01:00Z', end: '2026-12-13T10:01:20Z' },
      ]),
    );
    const marks = parseMarksFile(file);
    assert.deepEqual(
      marks.map((mark) => mark.label),
      ['0.5 m', '1 m'],
    );
    assert.equal(marks[1].endMs - marks[1].startMs, 20_000);

    const options = parseArgs(['--required', '1,3', '--mark', '1 m', 'a.jsonl', 'b.jsonl']);
    assert.deepEqual(options.required, ['1', '3']);
    assert.deepEqual(options.files, ['a.jsonl', 'b.jsonl']);
    assert.throws(() => parseArgs(['--nope']), /unknown option/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('a mark label is matched to the graded list by its metres, not by spelling', () => {
  assert.equal(labelMetres('0.5 m'), 0.5);
  assert.equal(labelMetres('0.50m'), 0.5);
  assert.equal(labelMetres('3'), 3);
  assert.equal(labelMetres('mark 3'), null, 'a free-form label is not guessed into a graded mark');
});

// ---------------------------------------------------------------------------------------------------------------
// Reading a pulled log
// ---------------------------------------------------------------------------------------------------------------

test('only uwb_sample records are read, and the three detail keys are required', () => {
  const pull = readPull(path.join(REPO, sample('good_phone_a.jsonl')));
  assert.equal(pull.dev, 'a1b2c3d4e5f60718');
  assert.equal(pull.samples.length, 57);
  assert.equal(pull.nonUwbLines, 5, 'peer_seen/scan_start/radar_plot lines are counted, not parsed as samples');
  assert.equal(pull.malformedLines, 0);
  // The -1 sentinel survives reading: it is data ("no finite distance"), not a parse failure.
  assert.equal(pull.samples.filter((entry) => entry.distanceCm === NO_FINITE_DISTANCE).length, 2);
});

test('a torn line or a renamed detail key is reported, not silently dropped', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uwb-torn-'));
  try {
    const file = path.join(dir, 'torn.jsonl');
    const good = JSON.stringify({
      v: 1,
      ts_ms: Date.parse(T),
      dev: 'ffffffffffffffff',
      os: 'ios',
      ev: 'uwb_sample',
      msg_id: null,
      type: null,
      hop: null,
      src: null,
      dst: null,
      peer: null,
      detail: { distance_cm: 100, has_direction: true, age_ms: 0 },
    });
    // A pull truncated mid-write, plus a record whose writer renamed a key.
    const renamed = good.replace('"age_ms"', '"age"');
    fs.writeFileSync(file, `${good}\n${renamed}\n{"v":1,"ts_ms":179715600`);
    const pull = readPull(file);
    assert.equal(pull.samples.length, 1, 'the one well-formed record is the only sample');
    assert.equal(pull.malformedLines, 2);
    assert.ok(
      pull.notes.some((note) => /not \{distance_cm:int, has_direction:bool, age_ms:int\}/.test(note)),
      `the renamed key must be named in the notes, got:\n${pull.notes.join('\n')}`,
    );
    assert.ok(pull.notes.some((note) => /not valid JSON/.test(note)), 'the torn line must be named');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

// ---------------------------------------------------------------------------------------------------------------
// End to end: the four fixtures the runbook has to survive
// ---------------------------------------------------------------------------------------------------------------

test('good run: two phones, a direction at every graded mark, PASS with the printed numbers', () => {
  const { status, stdout } = run([...MARK_ARGS, sample('good_phone_a.jsonl'), sample('good_phone_b.jsonl')]);
  assert.equal(status, 0, `a graded pass must exit 0:\n${stdout}`);

  const half = section(stdout, '0.5 m');
  assert.match(half, /\| a1b2c3d4e5f60718 \|\s+21 \|\s+52 \|\s+60 \|\s+68 \|\s+6\.2 \|\s+0 \|\s+21 \|\s+100\.0% \|/);
  assert.match(half, /\| 0f1e2d3c4b5a6978 \|\s+18 \|\s+56\.7 \|\s+63\.5 \|\s+70\.3 \|\s+5\.3 \|\s+0 \|\s+18 \|\s+100\.0% \|/);

  // 12 samples 96..107 cm: the two interpolated quantiles, and a direction on 10 of 12.
  const one = section(stdout, '1 m');
  assert.match(one, /\| a1b2c3d4e5f60718 \|\s+12 \|\s+97\.1 \|\s+101\.5 \|\s+105\.9 \|\s+3\.4 \|\s+0 \|\s+10 \|\s+83\.3% \|\s+55 \|\s+110 \|/);
  // A phone whose only -1 fell at 1 m: 13 samples, 12 measured.
  assert.match(one, /\| 0f1e2d3c4b5a6978 \|\s+13 \|\s+101\.1 \|\s+105\.5 \|\s+109\.9 \|\s+3\.4 \|\s+1 \|\s+6 \|\s+46\.2% \|/);

  // 15 samples at 3 m, two with no finite distance: no_dist 2 and the quantiles come from the 13 measured.
  const three = section(stdout, '3 m');
  assert.match(three, /\| a1b2c3d4e5f60718 \|\s+15 \|\s+296\.2 \|\s+301 \|\s+305\.8 \|\s+3\.7 \|\s+2 \|\s+3 \|\s+20\.0% \|\s+10 \|\s+17 \|/);

  // 5 m is past the direction range and is not graded: reported, never graded into the verdict.
  const five = section(stdout, '5 m');
  assert.match(five, /0\.0%/);
  assert.match(stdout, /5 m: info — 0\/17 samples carried a direction/);

  assert.match(stdout, /0\.5 m: PASS — 39\/39 samples carried a direction/);
  assert.match(stdout, /1 m: PASS — 16\/25 samples carried a direction/);
  assert.match(stdout, /3 m: PASS — 3\/29 samples carried a direction/);
  assert.match(stdout, /RESULT: PASS/);
  assert.doesNotMatch(stdout, /holes in the evidence/);
});

test('all-zero-direction run: samples exist at every mark, no bearing ever measured — every graded mark FAILS', () => {
  const { status, stdout } = run([
    ...MARK_ARGS,
    sample('zero_direction_phone_a.jsonl'),
    sample('zero_direction_phone_b.jsonl'),
  ]);
  assert.equal(status, 1, 'a run with no direction is not a pass');
  assert.match(stdout, /0\.5 m: FAIL — 0\/20 samples carried a direction/);
  assert.match(stdout, /1 m: FAIL — 0\/20 samples carried a direction/);
  assert.match(stdout, /3 m: FAIL — 0\/20 samples carried a direction/);
  assert.match(stdout, /3 m: 0 of 20 samples carried a direction/);
  assert.match(stdout, /RESULT: NOT A PASS/);
  // The distances are still reported: this outcome is "the session ran, the OS measured no bearing", which is the
  // finding, and the distance column is what makes it a finding rather than a broken rig.
  assert.match(section(stdout, '1 m'), /\|\s+11 \|\s+102 \|\s+106 \|\s+110 \|\s+3\.1 \|\s+0 \|\s+0 \|\s+0\.0% \|/);
});

test('gap run: a mark with no samples prints words and no numbers, and exits 1', () => {
  const { status, stdout } = run(MARK_ARGS.slice(0, 6).concat([sample('gap_phone_a.jsonl')]));
  assert.equal(status, 1);
  const missing = section(stdout, '1 m');
  assert.match(missing, /no samples: no phone log holds a uwb_sample record in this window/);
  assert.match(missing, /Refusing to print a distance/);
  // The refusal is real: no table row anywhere in that section, so no number can be read off it.
  assert.doesNotMatch(missing, /\|/, `the empty mark must not print a table at all:\n${missing}`);
  assert.match(stdout, /1 m: NO SAMPLES — cannot be graded/);
  assert.match(stdout, /1 m: no samples at all — the mark was not recorded/);
  // Samples between marks are a hole in the evidence, not silently folded into the nearest mark.
  assert.match(
    stdout,
    /- 2 uwb_sample record\(s\) fall in no mark window \(2026-12-13T10:00:40\.000Z \.\. 2026-12-13T10:00:41\.000Z\)/,
  );
  assert.match(stdout, /RESULT: NOT A PASS/);
});

test('duplicate phone: the same dev pulled twice is refused with exit 2, and nothing is printed', () => {
  const { status, stdout, stderr } = run([
    '--mark',
    '1 m',
    sample('duplicate_phone_a.jsonl'),
    sample('duplicate_phone_a_copy.jsonl'),
  ]);
  assert.equal(status, 2, 'this is not a graded run, it is an unusable input');
  assert.equal(stdout, '', 'no table may be printed before the refusal');
  assert.match(stderr, /duplicate phone/);
  assert.match(stderr, /dev a1b2c3d4e5f60718 appears in/);
  assert.match(stderr, /duplicate_phone_a\.jsonl and .*duplicate_phone_a_copy\.jsonl/);
});

test('--required overrides the graded marks: grading 5 m makes the good run fail', () => {
  const { status, stdout } = run([
    '--required',
    '5',
    ...MARK_ARGS,
    sample('good_phone_a.jsonl'),
    sample('good_phone_b.jsonl'),
  ]);
  assert.equal(status, 1);
  assert.match(stdout, /graded marks: 5 — pass = at least one sample with a direction/);
  assert.match(stdout, /5 m: FAIL — 0\/17 samples carried a direction/);
});

test('one mark per pull (bare label) is the whole file, and `--json` carries the same numbers', () => {
  const text = run(['--mark', '1 m', sample('good_phone_a.jsonl')]);
  assert.equal(text.status, 0);
  assert.match(text.stdout, /## mark 1 m \(graded\) — whole file \(label mode\)/);
  assert.match(text.stdout, /\|\s+57 \|\s+55\.4 \|\s+102 \|\s+507\.6 \|\s+176\.4 \|\s+2 \|\s+34 \|\s+59\.6% \|/);

  const json = run(['--json', '--mark', '1 m', sample('good_phone_a.jsonl')]);
  assert.equal(json.status, 0);
  const report = JSON.parse(json.stdout);
  assert.equal(report.pass, true);
  assert.deepEqual(report.required, ['0.5', '1', '3']);
  const phone = report.marks[0].phones[0];
  assert.equal(phone.samples, 57);
  assert.equal(phone.distance.median, 102);
  assert.equal(phone.distance.noDistance, 2);
  assert.equal(phone.distance.sigma, 176.4);
  assert.equal(phone.direction.count, 34);
  assert.equal(phone.direction.pct, 59.6);
  assert.equal(phone.ageMs.max, 110);
});

test('a log with no uwb_sample records at all is reported as an empty file, not as a zero measurement', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'uwb-empty-'));
  try {
    const file = path.join(dir, 'no-uwb.jsonl');
    fs.writeFileSync(
      file,
      JSON.stringify({ v: 1, ts_ms: Date.parse(T), dev: 'aaaabbbbccccdddd', os: 'ios', ev: 'peer_seen', detail: {} }) +
        '\n',
    );
    const pull = readPull(file);
    assert.equal(pull.samples.length, 0);
    assert.equal(pull.nonUwbLines, 1);
    const report = buildReport([pull], [{ label: '0.5 m', startMs: null, endMs: null }], ['0.5']);
    assert.equal(report.pass, false);
    assert.equal(reportSampleTotalIs(report), 0);
    const text = renderText(report);
    assert.match(text, /no samples: no phone log holds a uwb_sample record in this window/);
    assert.match(text, /0\.5 m: NO SAMPLES — cannot be graded/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

function reportSampleTotalIs(report) {
  return report.marks.reduce((sum, mark) => sum + mark.totalSamples, 0);
}

test('ONE command, no flags: the marks are the bursts in the log (the field path)', () => {
  const { status, stdout } = run([sample('good_phone_a.jsonl'), sample('good_phone_b.jsonl')]);
  assert.equal(status, 0, stdout);
  // Four bursts in ts_ms -> the four field-kit marks, and the same numbers the explicit --mark run prints.
  for (const label of ['0.5 m', '1 m', '3 m', '5 m']) assert.match(stdout, new RegExp(`## mark ${label} `));
  assert.match(stdout, /\| a1b2c3d4e5f60718 \|\s+21 \|\s+52 \|\s+60 \|\s+68 \|\s+6\.2 \|/);
  assert.match(stdout, /0\.5 m: PASS — 39\/39 samples carried a direction/);
  assert.match(stdout, /3 m: PASS — 3\/29 samples carried a direction/);
  assert.match(stdout, /RESULT: PASS/);
  assert.match(stdout, /marks auto-detected from > 10 s gaps in ts_ms and assumed to be the field-kit order/);
});

test('auto mode does not invent a mark count: 3 bursts are M1…M3 and it says so', () => {
  const { status, stdout } = run([sample('gap_phone_a.jsonl')]);
  assert.equal(status, 1, 'the gap fixture has no direction at every burst, so this is not a pass');
  assert.match(stdout, /## mark M1 \(graded\)/);
  assert.match(stdout, /## mark M2 \(graded\)/);
  assert.match(stdout, /## mark M3 \(graded\)/);
  assert.doesNotMatch(stdout, /## mark 0\.5 m /);
  assert.match(stdout, /3 burst\(s\) found in ts_ms, labelled M1…M3/);
  assert.match(stdout, /leaves no burst, so this count cannot tell you how many marks the run had/);
});

test('detectMarks splits on the gap and refuses an input with no samples at all', () => {
  const pull = readPull(path.join(REPO, sample('good_phone_a.jsonl')));
  const marks = detectMarks([pull]);
  assert.equal(marks.length, 4);
  assert.deepEqual(
    marks.map((mark) => mark.label),
    ['0.5 m', '1 m', '3 m', '5 m'],
  );
  // Same split when the gap is named explicitly, but then the labels are neutral (the caller asked for a knob).
  assert.deepEqual(
    detectMarks([pull], { gapSec: 10 }).map((mark) => mark.label),
    ['M1', 'M2', 'M3', 'M4'],
  );
  assert.throws(() => detectMarks([{ samples: [] }]), /no uwb_sample records in any input/);
});

test('bad usage never produces a table: no input, and a missing file, both exit 2', () => {
  const noFile = run(['--mark', '1 m']);
  assert.equal(noFile.status, 2);
  assert.match(noFile.stderr, /no input file/);
  assert.equal(noFile.stdout, '');

  const missing = run(['--mark', '1 m', 'tools/uwb/samples/does_not_exist.jsonl']);
  assert.equal(missing.status, 2);
  assert.match(missing.stderr, /cannot read/);
});

test('UsageError is what the CLI reports for a bad argument (the exit-2 branch is not a crash)', () => {
  assert.throws(() => parseTimestamp('not a time', 'mark 1'), UsageError);
  assert.throws(() => parseTimestamp('', 'mark 1'), UsageError);
  assert.equal(parseTimestamp('1797156000000'), 1797156000000);
});
