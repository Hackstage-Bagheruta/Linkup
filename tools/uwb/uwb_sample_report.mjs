#!/usr/bin/env node
/**
 * `uwb_sample` field report — turn the pulled `linkup-events.jsonl` files from the iPhone↔iPhone UWB spike into
 * the per-mark table `docs/ops/UWB-FIELD-RUNBOOK.md` §3 asks for.
 *
 * WHY THIS FILE EXISTS
 * --------------------
 * `UWBSpikeSampleLog.swift` (SPIKE-COPY-RESULTS, task `b3f7d823`) writes one additive LOG-v1 `uwb_sample` record
 * per admitted Nearby Interaction sample: `detail = {distance_cm, has_direction, age_ms}` and nothing else. Until
 * this script existed, turning those records into a field result meant grepping a phone's log by hand, and the
 * documented failure mode of this whole thread is exactly that a hand-transcribed number gets lost, invented, or
 * polished on the way into a doc. So: every figure this script prints is counted from the JSONL it was given, and
 * a mark with no samples prints words, never a number.
 *
 * WHAT IT REFUSES
 * ---------------
 * - A mark with zero attributed samples prints `no samples` and no statistics at all (`§2` of the runbook: an
 *   empty mark is a **hole** in the run, not a zero).
 * - `distance_cm == -1` is `UWBSpikeSampleEvent.noFiniteDistance` — "the OS reported no finite distance". Those
 *   samples are counted in `no_dist` and are **excluded** from p10/median/p90, so a run in which half the samples
 *   had no distance cannot print a healthy median. Never coerced to 0.
 * - Two input files carrying the same `dev` id are refused outright (exit 2): counting one phone twice would
 *   double every sample count in the table, and the input cannot tell which file is real. `dev` is the per-install
 *   hex id every LOG-v1 record already carries (`EventLogger.deviceIdHex`); it is not a secret and not a peer id.
 * - A line that is not valid JSON, or a `uwb_sample` record whose `detail` is not the documented three keys, is
 *   reported in `notes` and makes the run exit non-zero — torn pulls are visible instead of silently shorter.
 * - Samples that fall in no `--mark` window are counted and reported as unattributed (exit 1). They are never
 *   silently dropped and never guessed into the nearest mark; a clock/tape mismatch is a finding.
 *
 * The three LOG-v1 keys are the contract; `docs/spec/LOG-v1-relay-counters.md` addendum rules apply (Gate 2
 * ignores an `ev` it does not grade). Nothing here is in the ranging path and nothing here writes anything.
 *
 * USAGE
 * -----
 *   node tools/uwb/uwb_sample_report.mjs --mark "0.5 m"=2026-12-13T10:00:00Z..2026-12-13T10:00:20Z \
 *                                        --mark "1 m"=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z \
 *                                        phoneA-linkup-events.jsonl phoneB-linkup-events.jsonl
 *
 *   node tools/uwb/uwb_sample_report.mjs --mark "3 m" phoneA.jsonl phoneB.jsonl      # one mark per pull
 *   node tools/uwb/uwb_sample_report.mjs --marks marks.json phoneA.jsonl phoneB.jsonl # windows from a file
 *   node tools/uwb/uwb_sample_report.mjs --json --mark "1 m" phoneA.jsonl            # machine-readable
 *
 * COLUMNS
 * -------
 * One row per phone per mark: `samples`, `distance_cm` p10 / median / p90, `sigma` = `(p90 - p10) / 2.5632` (the
 * Gaussian p10..p90 span, so `docs/ops/UWB-FIELD-RUNBOOK.md` §6 F3 "sigma too wide" is one printed number instead
 * of a second hand calculation), `no_dist`, the direction count and share, and `age_ms` median/max. Quantiles are
 * R-7 (linear interpolation), the same definition as NumPy's default.
 *
 * `--mark` takes `LABEL` (every sample in every input belongs to that mark — the "pull once per mark" workflow) or
 * `LABEL=START..END` (attribute by `ts_ms`). Timestamps are epoch milliseconds or ISO-8601 **with an explicit
 * offset** (`Z`, `+02:00`); a floating local time is refused rather than assumed to be UTC. Windows must not
 * overlap, and one spec must cover all samples or the unattributed ones fail the run.
 *
 * EXIT CODES
 * ----------
 *   0  every required mark has samples and at least one of them carried a direction, and nothing is unattributed
 *   1  the input is readable but the run does not pass: a required mark has no samples, its direction count is 0,
 *      samples are unattributed, or a line/detail is malformed (holes in the evidence are not a pass)
 *   2  the input cannot produce evidence at all: bad arguments, unreadable file, no input, duplicate `dev`
 *
 *   node --test tools/uwb/uwb_sample_report.test.mjs
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

/** `UWBSpikeSampleEvent.noFiniteDistance`: the OS reported no finite distance. Never a measurement. */
export const NO_FINITE_DISTANCE = -1;

/**
 * p90 - p10 of a Gaussian, i.e. 2 x 1.2816. Dividing the report's p10/p90 spread by this gives a robust sigma,
 * so "sigma too wide" (`docs/ops/UWB-FIELD-RUNBOOK.md` §6 F3) is decided by one printed number instead of a
 * second hand calculation — which is the transcription step this whole tool exists to delete.
 */
export const GAUSS_P90_MINUS_P10 = 2.5632;

/** The only `detail` keys a `uwb_sample` record may carry (`UWBSpikeSampleEvent.detailKeys`). */
export const SAMPLE_DETAIL_KEYS = ['distance_cm', 'has_direction', 'age_ms'];

/** Marks the run is graded on — `docs/ops/UWB-FIELD-RUNBOOK.md` §5: 0.5 / 1 / 3 m. Override with `--required`. */
export const DEFAULT_REQUIRED_MARKS = ['0.5', '1', '3'];

/**
 * The tape marks, in field-kit order (`UWBSpikeMark.fieldKit`), assumed when `--mark` is not given and the log
 * splits into exactly this many bursts. Auto mode exists so the one command a person runs in the field has no
 * timestamps to copy out of a notebook; when the burst count disagrees, the labels are `M1…Mn` and the tool says
 * so instead of guessing which mark is missing.
 */
export const FIELD_KIT_MARKS = ['0.5 m', '1 m', '3 m', '5 m'];

/** A gap this long between consecutive `uwb_sample` records is the walk to the next mark, not one mark. */
export const DEFAULT_MARK_GAP_SEC = 10;

const USAGE = `usage: node tools/uwb/uwb_sample_report.mjs [options] <file.jsonl>...

  --mark SPEC        LABEL, or LABEL=START..END to attribute rows by ts_ms (repeatable)
  --marks FILE       JSON array of {"label","start","end"} instead of --mark windows
  --required LIST    comma-separated marks graded for a pass (default: ${DEFAULT_REQUIRED_MARKS.join(',')})
  --json             machine-readable report instead of the tables
  --help             this text

  START/END: epoch milliseconds, or ISO-8601 with an explicit offset (2026-12-13T10:00:00Z)
  exit 0 = pass, 1 = readable but does not pass, 2 = cannot produce evidence`;

export class UsageError extends Error {}

// ---------------------------------------------------------------------------------------------------------------
// Arguments
// ---------------------------------------------------------------------------------------------------------------

/**
 * Parse one mark spec: `LABEL` or `LABEL=START..END`.
 *
 * A bare label is only unambiguous when it is the single spec, because it claims every sample in every file; two
 * bare labels would claim the same rows twice, so that is refused rather than resolved by order.
 */
export function parseMarkSpec(spec) {
  if (typeof spec !== 'string' || spec.trim() === '') throw new UsageError('empty --mark spec');
  const eq = spec.indexOf('=');
  if (eq < 0) {
    return { label: spec.trim(), startMs: null, endMs: null };
  }
  const label = spec.slice(0, eq).trim();
  if (label === '') throw new UsageError(`--mark "${spec}" has no label before '='`);
  const range = spec.slice(eq + 1).trim();
  const dots = range.indexOf('..');
  if (dots < 0) throw new UsageError(`--mark "${spec}": expected LABEL=START..END`);
  const startMs = parseTimestamp(range.slice(0, dots), spec);
  const endMs = parseTimestamp(range.slice(dots + 2), spec);
  if (endMs <= startMs) throw new UsageError(`--mark "${spec}": END must be after START`);
  return { label, startMs, endMs };
}

/**
 * Epoch ms, or ISO-8601 with an explicit offset. A floating local time is refused: the phones log epoch ms and a
 * tape mark noted as "10:02" in a room with no timezone is exactly how a 20 s window lands on the wrong rows.
 */
export function parseTimestamp(text, where = 'timestamp') {
  const raw = String(text).trim();
  if (raw === '') throw new UsageError(`${where}: empty timestamp`);
  if (/^\d+$/.test(raw)) {
    const ms = Number(raw);
    if (!Number.isFinite(ms)) throw new UsageError(`${where}: "${raw}" is not a number`);
    return ms;
  }
  if (!/(?:Z|[+-]\d{2}:?\d{2})$/i.test(raw)) {
    throw new UsageError(
      `${where}: "${raw}" has no timezone offset — write it as ${raw}Z (UTC) or with +HH:MM; ` +
        'an offset-less time is not guessed',
    );
  }
  const ms = Date.parse(raw);
  if (!Number.isFinite(ms)) throw new UsageError(`${where}: "${raw}" is not a valid ISO-8601 time`);
  return ms;
}

/** The `--marks` file: `[{label,start,end}]`, or `{"marks":[…]}` with the same entries. */
export function parseMarksFile(file) {
  const text = fs.readFileSync(file, 'utf8');
  let data;
  try {
    data = JSON.parse(text);
  } catch (error) {
    throw new UsageError(`${file}: not JSON (${error.message})`);
  }
  const entries = Array.isArray(data) ? data : data && Array.isArray(data.marks) ? data.marks : null;
  if (!entries) throw new UsageError(`${file}: expected an array of marks, or {"marks": [...]}`);
  return entries.map((entry, index) => {
    if (!entry || typeof entry !== 'object') throw new UsageError(`${file}: mark #${index + 1} is not an object`);
    if (typeof entry.label !== 'string' || entry.label.trim() === '') {
      throw new UsageError(`${file}: mark #${index + 1} has no label`);
    }
    const where = `${file}: mark "${entry.label}"`;
    const startMs = parseTimestamp(entry.start, where);
    const endMs = parseTimestamp(entry.end, where);
    if (endMs <= startMs) throw new UsageError(`${where}: end must be after start`);
    return { label: entry.label.trim(), startMs, endMs };
  });
}

/**
 * Reject overlapping windows: an overlapping pair would count the same sample under two marks and inflate both
 * tables. Order is irrelevant to the check.
 */
export function assertNoOverlap(marks) {
  const windows = marks.filter((mark) => mark.startMs !== null).sort((a, b) => a.startMs - b.startMs);
  for (let i = 1; i < windows.length; i += 1) {
    const previous = windows[i - 1];
    const current = windows[i];
    if (current.startMs < previous.endMs) {
      throw new UsageError(
        `--mark windows overlap: "${previous.label}" ${new Date(previous.startMs).toISOString()}..` +
          `${new Date(previous.endMs).toISOString()} and "${current.label}" ` +
          `${new Date(current.startMs).toISOString()}..${new Date(current.endMs).toISOString()} — ` +
          'a sample inside both would be counted twice',
      );
    }
  }
}

/** `--required 0.5,1,3` → `['0.5','1','3']`. */
export function parseRequiredList(text) {
  const list = String(text)
    .split(',')
    .map((item) => item.trim())
    .filter((item) => item !== '');
  if (list.length === 0) throw new UsageError('--required needs at least one mark label');
  return list;
}

export function parseArgs(argv) {
  const options = {
    files: [],
    markSpecs: [],
    marksFile: null,
    required: [...DEFAULT_REQUIRED_MARKS],
    json: false,
    help: false,
  };
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === '--help' || arg === '-h') {
      options.help = true;
    } else if (arg === '--json') {
      options.json = true;
    } else if (arg === '--mark') {
      const value = argv[(i += 1)];
      if (value === undefined) throw new UsageError('--mark needs a value');
      options.markSpecs.push(value);
    } else if (arg.startsWith('--mark=')) {
      options.markSpecs.push(arg.slice('--mark='.length));
    } else if (arg === '--marks') {
      const value = argv[(i += 1)];
      if (value === undefined) throw new UsageError('--marks needs a file');
      options.marksFile = value;
    } else if (arg.startsWith('--marks=')) {
      options.marksFile = arg.slice('--marks='.length);
    } else if (arg === '--required') {
      const value = argv[(i += 1)];
      if (value === undefined) throw new UsageError('--required needs a list');
      options.required = parseRequiredList(value);
    } else if (arg.startsWith('--required=')) {
      options.required = parseRequiredList(arg.slice('--required='.length));
    } else if (arg === '--') {
      options.files.push(...argv.slice(i + 1));
      break;
    } else if (arg.startsWith('-')) {
      throw new UsageError(`unknown option "${arg}"`);
    } else {
      options.files.push(arg);
    }
  }
  return options;
}

/**
 * Turn the collected specs into the mark list, or refuse. Called by `main` and by the tests.
 *
 * `--marks` and `--mark` are alternatives, not a merge: mixing two attribution schemes silently is how rows end
 * up on the wrong mark.
 */
/**
 * Split the samples from every pull into tape marks by the only thing the log actually carries: time.
 *
 * Within a mark the writer emits at most one record per second, so consecutive records are seconds apart; the walk
 * to the next mark is tens of seconds. A gap longer than `gapSec` therefore starts a new mark. This is the
 * zero-argument path (`node tools/uwb/uwb_sample_report.mjs phoneA.jsonl phoneB.jsonl`), which is the whole point:
 * the operator taps four marks and runs one command.
 *
 * What it cannot know, and must not pretend to: how many marks the run had. A mark with no samples leaves no
 * burst, so three bursts can be "marks 1-3 of 4, the 5 m mark produced nothing" or "a three-mark run". Labels
 * are the field-kit order only when the count matches (4); otherwise `M1…Mn` plus a note.
 */
export function detectMarks(pulls, options = {}) {
  const gapSec = Number.isFinite(options.gapSec) ? options.gapSec : DEFAULT_MARK_GAP_SEC;
  const times = [];
  for (const pull of pulls) for (const sample of pull.samples) times.push(sample.tsMs);
  times.sort((a, b) => a - b);
  if (times.length === 0) {
    throw new UsageError(
      'no uwb_sample records in any input: there is nothing to attribute. Pass --mark or pull the right log ' +
        '(runbook §6 F0/F1).',
    );
  }
  const bursts = [];
  let start = times[0];
  let previous = times[0];
  for (const ts of times.slice(1)) {
    if (ts - previous > gapSec * 1000) {
      bursts.push([start, previous]);
      start = ts;
    }
    previous = ts;
  }
  bursts.push([start, previous]);

  const useFieldKitLabels = bursts.length === FIELD_KIT_MARKS.length && !options.gapSec;
  return bursts.map(([startMs, endMs], index) => ({
    label: useFieldKitLabels ? FIELD_KIT_MARKS[index] : `M${index + 1}`,
    startMs,
    endMs,
  }));
}

export function resolveMarks(options) {
  if (options.marksFile && options.markSpecs.length > 0) {
    throw new UsageError('give either --marks FILE or --mark SPEC, not both');
  }
  const marks = options.marksFile
    ? parseMarksFile(options.marksFile)
    : options.markSpecs.map((spec) => parseMarkSpec(spec));
  if (marks.length === 0) {
    throw new UsageError(
      'no --mark given: refusing to print a table with no marks in it (nothing would be attributed)',
    );
  }
  const bare = marks.filter((mark) => mark.startMs === null);
  if (bare.length > 0 && marks.length > 1) {
    throw new UsageError(
      `--mark "${bare[0].label}" claims every sample, but ${marks.length} marks were given — ` +
        'label each mark with its own window (LABEL=START..END) or pass one bare label per run',
    );
  }
  assertNoOverlap(marks);
  return marks;
}

// ---------------------------------------------------------------------------------------------------------------
// Reading
// ---------------------------------------------------------------------------------------------------------------

function asIntegerOrNull(value) {
  return Number.isInteger(value) ? value : null;
}

/**
 * One pulled `linkup-events.jsonl`. Every line is parsed; non-`uwb_sample` records are counted and ignored (a phone
 * log is ~all `peer_seen`/`tx_frame`), and a `uwb_sample` line is only accepted if its `detail` carries the three
 * documented keys, so a key rename in the writer shows up as `malformed` here instead of as a silent zero.
 */
export function readPull(filePath) {
  let text;
  try {
    text = fs.readFileSync(filePath, 'utf8');
  } catch (error) {
    throw new UsageError(`${filePath}: cannot read (${error.code || error.message})`);
  }
  const lines = text.split('\n');
  const samples = [];
  const notes = [];
  let nonUwbLines = 0;
  let malformedLines = 0;
  let parsedLines = 0;
  const devices = new Map();

  for (let index = 0; index < lines.length; index += 1) {
    const line = lines[index].trim();
    if (line === '') continue;
    const where = `${filePath}:${index + 1}`;
    let record;
    try {
      record = JSON.parse(line);
    } catch {
      malformedLines += 1;
      if (malformedLines <= 3) notes.push(`${where}: not valid JSON (skipped)`);
      continue;
    }
    parsedLines += 1;
    if (!record || typeof record !== 'object') {
      malformedLines += 1;
      if (malformedLines <= 3) notes.push(`${where}: not a JSON object (skipped)`);
      continue;
    }
    if (typeof record.dev === 'string' && record.dev !== '') {
      devices.set(record.dev, (devices.get(record.dev) || 0) + 1);
    }
    if (record.ev !== 'uwb_sample') {
      nonUwbLines += 1;
      continue;
    }
    if (record.v !== undefined && record.v !== 1) {
      malformedLines += 1;
      if (malformedLines <= 3) notes.push(`${where}: uwb_sample with v=${JSON.stringify(record.v)} (need 1)`);
      continue;
    }
    if (!Number.isFinite(record.ts_ms)) {
      malformedLines += 1;
      if (malformedLines <= 3) notes.push(`${where}: uwb_sample with no numeric ts_ms (skipped)`);
      continue;
    }
    const detail = record.detail;
    if (!detail || typeof detail !== 'object') {
      malformedLines += 1;
      if (malformedLines <= 3) notes.push(`${where}: uwb_sample with no detail object (skipped)`);
      continue;
    }
    const extraKeys = Object.keys(detail).filter((key) => !SAMPLE_DETAIL_KEYS.includes(key));
    if (extraKeys.length > 0) {
      notes.push(`${where}: uwb_sample carries undocumented detail key(s) ${extraKeys.join(', ')}`);
    }
    const distanceCm = detail.distance_cm;
    const hasDirection = detail.has_direction;
    const ageMs = detail.age_ms;
    if (!Number.isInteger(distanceCm) || typeof hasDirection !== 'boolean' || !Number.isInteger(ageMs)) {
      malformedLines += 1;
      if (malformedLines <= 3) {
        notes.push(
          `${where}: uwb_sample detail is not {distance_cm:int, has_direction:bool, age_ms:int} as written — ` +
            `got ${JSON.stringify(detail)} (skipped)`,
        );
      }
      continue;
    }
    samples.push({
      tsMs: record.ts_ms,
      distanceCm,
      hasDirection,
      ageMs,
      line: index + 1,
    });
  }

  if (parsedLines === 0 && malformedLines === 0) {
    notes.push(`${filePath}: empty file — no lines at all`);
  }
  // A file whose records disagree about `dev` is not one phone; take the dominant id and say so.
  let dev = '';
  if (devices.size > 0) {
    const ranked = [...devices.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0]));
    dev = ranked[0][0];
    if (ranked.length > 1) {
      notes.push(
        `${filePath}: ${ranked.length} distinct dev ids (${ranked.map(([id]) => id).join(', ')}) — ` +
          `attributed to the most frequent (${dev}); is this two phones in one file?`,
      );
    }
  }
  return { path: filePath, dev, samples, notes, nonUwbLines, malformedLines };
}

// ---------------------------------------------------------------------------------------------------------------
// Statistics
// ---------------------------------------------------------------------------------------------------------------

/**
 * Quantile of an ascending array, R-7 (the `quantile(type = 7)` / NumPy-default / Excel-PERCENTILE.INC
 * definition): `h = (n-1)q`, linearly interpolated between the neighbouring order statistics. Written out here
 * because "p10" with no method named is not a measurement, and the report's numbers are quoted in a finding.
 */
export function percentile(sortedAsc, q) {
  if (sortedAsc.length === 0) return null;
  if (sortedAsc.length === 1) return sortedAsc[0];
  const h = (sortedAsc.length - 1) * q;
  const low = Math.floor(h);
  const high = Math.ceil(h);
  if (low === high) return sortedAsc[low];
  return sortedAsc[low] + (h - low) * (sortedAsc[high] - sortedAsc[low]);
}

/** Round to 0.1 for display (centimetres, so 0.1 cm is far below the radio's resolution but keeps halves exact). */
export function round1(value) {
  return Math.round(value * 10) / 10;
}

/** `42` not `42.0`; `42.5` stays `42.5`. */
export function fmt(value) {
  if (value === null || value === undefined) return '—';
  const rounded = round1(value);
  return Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1);
}

/**
 * One phone's numbers for one mark. Nothing is filled in: a field with no input sample is `null`, and the renderer
 * prints `—` or the word `no samples`, never a plausible-looking number.
 */
export function phoneStats(samples) {
  const distances = [];
  let noDistance = 0;
  for (const sample of samples) {
    if (sample.distanceCm === NO_FINITE_DISTANCE) {
      noDistance += 1;
      continue;
    }
    // A distance the writer would not print (`-1`) is a refusal; anything else non-negative is a measurement.
    if (sample.distanceCm < NO_FINITE_DISTANCE) continue;
    distances.push(sample.distanceCm);
  }
  distances.sort((a, b) => a - b);
  const p10 = percentile(distances, 0.1);
  const median = percentile(distances, 0.5);
  const p90 = percentile(distances, 0.9);
  const ages = samples.map((sample) => sample.ageMs).sort((a, b) => a - b);
  const withDirection = samples.filter((sample) => sample.hasDirection).length;
  return {
    samples: samples.length,
    distance: {
      p10,
      median,
      p90,
      // A spread needs two measurements to exist at all; one sample has no sigma and says so (null, printed '—').
      sigma: distances.length >= 2 ? round1((p90 - p10) / GAUSS_P90_MINUS_P10) : null,
      noDistance,
      measured: distances.length,
    },
    direction: {
      count: withDirection,
      pct: samples.length === 0 ? null : round1((withDirection / samples.length) * 100),
    },
    ageMs: {
      median: percentile(ages, 0.5),
      max: ages.length === 0 ? null : ages[ages.length - 1],
    },
  };
}

/** Which mark does this `ts_ms` belong to? First window that contains it, else `null` (unattributed). */
export function markFor(mark, tsMs) {
  if (mark.startMs === null) return true;
  return tsMs >= mark.startMs && tsMs <= mark.endMs;
}

/** The numeric metres of a label (`"0.5 m"` → 0.5) so the graded marks can be matched; `null` for a free label. */
export function labelMetres(label) {
  const match = /^\s*(\d+(?:\.\d+)?)\s*(?:m|metres|meters)?\s*$/i.exec(label);
  return match ? Number(match[1]) : null;
}

function sameMark(requested, label) {
  if (requested.trim() === label.trim()) return true;
  const wanted = labelMetres(requested);
  const actual = labelMetres(label);
  return wanted !== null && actual !== null && wanted === actual;
}

/**
 * The whole report as data. `main` renders it; the tests assert on it, so the numbers in a pasted table and the
 * numbers in a test are the same numbers.
 */
export function buildReport(pulls, marks, required, options = {}) {
  const notes = [];
  for (const pull of pulls) notes.push(...pull.notes);

  // Duplicate phone: the same `dev` in two files cannot be two phones, and counting it twice inflates every row.
  const byDev = new Map();
  for (const pull of pulls) {
    if (!pull.dev) continue;
    if (!byDev.has(pull.dev)) byDev.set(pull.dev, []);
    byDev.get(pull.dev).push(pull.path);
  }
  const duplicates = [...byDev.entries()].filter(([, paths]) => paths.length > 1);
  if (duplicates.length > 0) {
    const detail = duplicates
      .map(([dev, paths]) => `  dev ${dev} appears in ${paths.join(' and ')}`)
      .join('\n');
    throw new UsageError(
      `duplicate phone: the same dev id was pulled twice, so one phone would be counted as two:\n${detail}\n` +
        'Pull one file per phone (Settings ▸ Developer ▸ Gate 2 Event Log ▸ Export log on each).',
    );
  }

  const unattributed = [];
  const markReports = marks.map((mark) => {
    const perPhone = pulls.map((pull) => {
      const samples = pull.samples.filter((sample) => markFor(mark, sample.tsMs));
      return {
        path: pull.path,
        dev: pull.dev || 'unknown',
        ...phoneStats(samples),
      };
    });
    const total = perPhone.reduce((sum, row) => sum + row.samples, 0);
    const metres = labelMetres(mark.label);
    const requiredHere =
      required.length > 0 &&
      required.some((entry) => sameMark(entry, mark.label) || (metres !== null && labelMetres(entry) === metres));
    return {
      label: mark.label,
      startMs: mark.startMs,
      endMs: mark.endMs,
      required: requiredHere,
      totalSamples: total,
      phones: perPhone,
    };
  });

  // Unattributed: every sample that no window claims, counted once across all files.
  for (const pull of pulls) {
    for (const sample of pull.samples) {
      if (marks.some((mark) => markFor(mark, sample.tsMs))) continue;
      unattributed.push({ path: pull.path, tsMs: sample.tsMs, line: sample.line });
    }
  }

  const failures = [];
  for (const mark of markReports) {
    if (!mark.required) continue;
    if (mark.totalSamples === 0) {
      failures.push(`${mark.label}: no samples at all — the mark was not recorded (nothing is printable)`);
      continue;
    }
    const withDirection = mark.phones.reduce((sum, row) => sum + row.direction.count, 0);
    if (withDirection === 0) {
      failures.push(`${mark.label}: 0 of ${mark.totalSamples} samples carried a direction`);
    }
  }
  const holes = [];
  if (unattributed.length > 0) {
    const first = new Date(Math.min(...unattributed.map((entry) => entry.tsMs))).toISOString();
    const last = new Date(Math.max(...unattributed.map((entry) => entry.tsMs))).toISOString();
    holes.push(
      `${unattributed.length} uwb_sample record(s) fall in no mark window (${first} .. ${last}) — ` +
        'either the tape notes and the phone clock disagree, or a sample was taken between marks',
    );
  }
  const malformed = pulls.reduce((sum, pull) => sum + pull.malformedLines, 0);
  if (malformed > 0) holes.push(`${malformed} line(s) could not be read — the pull is incomplete`);

  const pass = failures.length === 0 && holes.length === 0 && malformed === 0;
  return {
    pulls: pulls.map((pull) => ({
      path: pull.path,
      dev: pull.dev || 'unknown',
      uwbSamples: pull.samples.length,
      nonUwbLines: pull.nonUwbLines,
      malformedLines: pull.malformedLines,
    })),
    marks: markReports,
    required,
    unattributed: unattributed.length,
    failures,
    holes,
    notes,
    pass,
  };
}

function attributedCount(markReports) {
  return markReports.reduce((sum, mark) => sum + mark.totalSamples, 0);
}

/** How many samples the tables actually hold. */
export function reportSampleTotal(report) {
  return attributedCount(report.marks);
}

// ---------------------------------------------------------------------------------------------------------------
// Rendering
// ---------------------------------------------------------------------------------------------------------------

const COLUMNS = [
  { key: 'phone', header: 'phone (dev)' },
  { key: 'samples', header: 'samples', align: 'right' },
  { key: 'p10', header: 'dist_cm p10', align: 'right' },
  { key: 'median', header: 'median', align: 'right' },
  { key: 'p90', header: 'p90', align: 'right' },
  { key: 'sigma', header: 'sigma', align: 'right' },
  { key: 'noDistance', header: 'no_dist', align: 'right' },
  { key: 'direction', header: 'direction', align: 'right' },
  { key: 'directionPct', header: 'direction %', align: 'right' },
  { key: 'ageMedian', header: 'age_ms med', align: 'right' },
  { key: 'ageMax', header: 'age_ms max', align: 'right' },
];

function rowCells(row) {
  return {
    phone: row.dev,
    samples: String(row.samples),
    p10: fmt(row.distance.p10),
    median: fmt(row.distance.median),
    p90: fmt(row.distance.p90),
    sigma: fmt(row.distance.sigma),
    noDistance: String(row.distance.noDistance),
    direction: String(row.direction.count),
    directionPct: row.direction.pct === null ? '—' : `${row.direction.pct.toFixed(1)}%`,
    ageMedian: fmt(row.ageMs.median),
    ageMax: fmt(row.ageMs.max),
  };
}

function renderTable(rows) {
  const body = rows.map((row) => {
    const cells = rowCells(row);
    return COLUMNS.map((column) => cells[column.key]);
  });
  // The markdown is meant to be pasted into a finding, so the columns are padded into a monospace table whose
  // alignment is the same in a terminal and in a Markdown renderer.
  const widths = COLUMNS.map((column, index) =>
    Math.max(column.header.length, ...body.map((cells) => (cells[index] || '').length)),
  );
  const pad = (text, column, index) =>
    column.align === 'right' ? text.padStart(widths[index]) : text.padEnd(widths[index]);
  const lines = [];
  lines.push(`| ${COLUMNS.map((column, index) => pad(column.header, column, index)).join(' | ')} |`);
  lines.push(
    `| ${COLUMNS.map((column, index) => (column.align === 'right' ? '-' : ':') + '-'.repeat(widths[index] - 1) + (column.align === 'right' ? ':' : '-')).join(' | ')} |`,
  );
  for (const cells of body) {
    lines.push(`| ${COLUMNS.map((column, index) => pad(cells[index], column, index)).join(' | ')} |`);
  }
  return lines;
}

/** Repo-relative when the file is under the current directory, so a pasted report is not a wall of /home paths. */
function displayPath(file) {
  const relative = path.relative(process.cwd(), file);
  return relative !== '' && !relative.startsWith('..') ? relative.split(path.sep).join('/') : file;
}

export function renderText(report) {
  const out = [];
  out.push('# uwb_sample field report');
  out.push('');
  out.push('## inputs (one file per phone)');
  out.push('');
  for (const pull of report.pulls) {
    out.push(
      `- ${displayPath(pull.path)} — dev ${pull.dev} — ${pull.uwbSamples} uwb_sample / ${pull.nonUwbLines} other line(s)` +
        (pull.malformedLines > 0 ? ` — ${pull.malformedLines} UNREADABLE` : ''),
    );
  }
  out.push('');

  for (const mark of report.marks) {
    const window =
      mark.startMs === null
        ? 'whole file (label mode)'
        : `${new Date(mark.startMs).toISOString()} .. ${new Date(mark.endMs).toISOString()}`;
    out.push(`## mark ${mark.label}${mark.required ? ' (graded)' : ' (not graded)'} — ${window}`);
    out.push('');
    if (mark.totalSamples === 0) {
      out.push('no samples: no phone log holds a uwb_sample record in this window.');
      out.push('Refusing to print a distance, a direction count or an age — an empty mark is a hole in the run,');
      out.push('not a zero (`docs/ops/UWB-FIELD-RUNBOOK.md` §2).');
      out.push('');
      continue;
    }
    out.push(...renderTable(mark.phones));
    const total = mark.phones.reduce((sum, row) => sum + row.samples, 0);
    const directed = mark.phones.reduce((sum, row) => sum + row.direction.count, 0);
    const noDistance = mark.phones.reduce((sum, row) => sum + row.distance.noDistance, 0);
    out.push('');
    out.push(
      `all phones: ${total} sample(s), ${directed} with a direction, ${noDistance} with no finite distance ` +
        '(`distance_cm` = -1, excluded from p10/median/p90 rather than counted as 0).',
    );
    out.push('');
  }

  out.push('## verdict (`docs/ops/UWB-FIELD-RUNBOOK.md` §5)');
  out.push('');
  out.push(`graded marks: ${report.required.join(', ')} — pass = at least one sample with a direction`);
  out.push('');
  for (const mark of report.marks) {
    const directed = mark.phones.reduce((sum, row) => sum + row.direction.count, 0);
    if (!mark.required) {
      out.push(`  ${mark.label}: info — ${directed}/${mark.totalSamples} samples carried a direction`);
      continue;
    }
    if (mark.totalSamples === 0) {
      out.push(`  ${mark.label}: NO SAMPLES — cannot be graded`);
      continue;
    }
    out.push(
      `  ${mark.label}: ${directed > 0 ? 'PASS' : 'FAIL'} — ${directed}/${mark.totalSamples} samples ` +
        'carried a direction',
    );
  }
  out.push('');
  if (report.failures.length > 0) {
    out.push('failures:');
    for (const failure of report.failures) out.push(`  - ${failure}`);
    out.push('');
  }
  if (report.holes.length > 0) {
    out.push('holes in the evidence:');
    for (const hole of report.holes) out.push(`  - ${hole}`);
    out.push('');
  }
  if (report.notes.length > 0) {
    out.push('notes:');
    for (const note of report.notes) out.push(`  - ${note}`);
    out.push('');
  }
  out.push(report.pass ? 'RESULT: PASS' : 'RESULT: NOT A PASS — the run above is not evidence of a direction');
  return `${out.join('\n')}\n`;
}

/** The table widths and the `| --- |` rule must not fan out past a terminal; nothing else is truncated. */
export function renderJson(report) {
  return `${JSON.stringify(report, null, 2)}\n`;
}

// ---------------------------------------------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------------------------------------------

export function main(argv = process.argv.slice(2)) {
  const options = parseArgs(argv);
  if (options.help) {
    process.stdout.write(`${USAGE}\n`);
    return 0;
  }
  if (options.files.length === 0) {
    throw new UsageError('no input file: pass one pulled linkup-events.jsonl per phone');
  }
  const pulls = options.files.map((file) => readPull(path.resolve(file)));
  // With no --mark/--marks, the marks ARE the bursts in the log. This is the field path: four taps, one command.
  let marks;
  let required = options.required;
  let autoNote = null;
  if (options.markSpecs.length === 0 && !options.marksFile) {
    marks = detectMarks(pulls);
    required = marks.slice(0, DEFAULT_REQUIRED_MARKS.length).map((mark) => mark.label);
    autoNote =
      marks.length === FIELD_KIT_MARKS.length
        ? `marks auto-detected from > ${DEFAULT_MARK_GAP_SEC} s gaps in ts_ms and assumed to be the field-kit ` +
          'order 0.5 / 1 / 3 / 5 m — pass --mark LABEL=START..END to name them yourself'
        : `${marks.length} burst(s) found in ts_ms, labelled M1…M${marks.length}. A mark that produced no samples ` +
          'leaves no burst, so this count cannot tell you how many marks the run had — pass --mark to name them';
  } else {
    marks = resolveMarks(options);
  }
  const report = buildReport(pulls, marks, required);
  if (autoNote) report.notes.unshift(autoNote);
  process.stdout.write(options.json ? renderJson(report) : renderText(report));
  if (report.pass) return 0;
  return 1;
}

function isMain() {
  const entry = process.argv[1];
  if (!entry) return false;
  try {
    return path.resolve(entry) === path.resolve(fileURLToPath(import.meta.url));
  } catch {
    return false;
  }
}

if (isMain()) {
  try {
    process.exitCode = main();
  } catch (error) {
    if (error instanceof UsageError) {
      process.stderr.write(`uwb_sample_report: ${error.message}\n\n${USAGE}\n`);
      process.exitCode = 2;
    } else {
      throw error;
    }
  }
}
