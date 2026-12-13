/**
 * BUGHUNT-3 (fb8749a3): CI gate for the cross-platform parity hunt.
 *
 * Runs tools/parity/run.mjs in a child process and asserts that the set of divergent vectors is EXACTLY the
 * documented set in docs/audit/BUGHUNT-3-wire-parity.md. Consequences, both intended:
 *  - a new divergence (a port drifts from core) fails here;
 *  - fixing a documented divergence ALSO fails here until the doc and this list are updated together, so the
 *    audit cannot silently rot.
 *
 * node --test tools/parity/parity.test.mjs
 */

import test from 'node:test';
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DRIVER = path.join(HERE, 'run.mjs');

/**
 * Known, documented divergences: `suite/vector` -> { status, ref, why, target? }.
 *
 * `status` is the only allowed vocabulary:
 *   'decided' — a human decision exists and the work to close it is queued elsewhere; `target` names the
 *               behaviour that will make this vector agree, and `ref` names the branch/task that lands it.
 *   'tracked' — a plain defect with an owning task; `ref` names the task.
 * There is deliberately no 'open question' status: an undocumented or undecided divergence must fail the
 * build (see the assertions below), so this table cannot be used to park a finding.
 *
 * The audit doc (docs/audit/BUGHUNT-3-wire-parity.md) must name every `ref`; the second test enforces that,
 * and the first enforces that a divergence disappearing without a change here fails too.
 */
export const KNOWN_DIVERGENCES = Object.freeze({
  // D1 — DECIDED by alex-claude: venue-aware union is the target (Android's current behaviour). core and iOS
  // move to it through REPORT-3VENUES; nobody changes the bounds in this parity branch.
  'report/bounds/sala_halo_second_venue': {
    status: 'decided',
    ref: 'REPORT-3VENUES (feat/report-3venues-core)',
    target: 'venue-aware bounds union: a REPORT/VOTE inside ANY venue selection_bbox is accepted on both ports, exactly as Android ReportProtocol.kt:86-90 does today',
    why: 'Android ReportProtocol.kt:86-90 VENUE_BOUNDS (nibiru+halo) vs core report.mjs:92 / IssueReports.swift:78 (single nibiru bbox)',
  },

  // D2/D3 — CLOSED by PARITY-FIX-1 (a900532b): FrameCodec no longer validates LOW-6 payload
  // semantics; the wire path runs ReportProtocol.decodeFrame (signature before category/bounds/ttl/
  // vote) and maps to the same DropReason vocabulary as iOS. Every report row is in the suites now.
  // The same disagreement seen through the shipped pipeline on one tampered vector.

  // D4 — CLOSED by PARITY-FIX-1 (a900532b): one pipeline clock skew (300 s) on both ports;
  // HEAT.md §5.5's 60 s future rule is enforced when the snapshot is applied, so the frame is
  // still relayed/deduped and the store rejects `future_timestamp`.
});

function runDriver() {
  return new Promise((resolve, reject) => {
    execFile(process.execPath, [DRIVER, '--json'], { maxBuffer: 32 * 1024 * 1024 }, (err, stdout) => {
      // exit code 1 means "divergences found", which is the expected steady state — not a failure to run.
      if (err && err.code !== 1) return reject(new Error(`driver failed: ${err.message}\n${stdout?.slice(0, 800)}`));
      try {
        resolve(JSON.parse(stdout));
      } catch (e) {
        reject(new Error(`driver output is not JSON: ${stdout?.slice(0, 400)}`));
      }
    });
  });
}

test('cross-platform parity: core, iOS and Android agree everywhere except the documented set', async () => {
  const report = await runDriver();
  const actual = new Set((report.failures ?? []).map((f) => `${f.suite}/${f.vector}`));
  const known = new Set(Object.keys(KNOWN_DIVERGENCES));

  const unexpected = [...actual].filter((k) => !known.has(k));
  const fixed = [...known].filter((k) => !actual.has(k));

  assert.deepEqual(
    unexpected,
    [],
    `new cross-platform divergence(s) — one port drifted from core: ${unexpected.map((k) => `${k} (${KNOWN_DIVERGENCES[k]?.why ?? 'undocumented'})`).join('; ')}`,
  );
  assert.deepEqual(
    fixed,
    [],
    'documented divergence(s) no longer reproduce — the fix landed without updating the mirror. ' +
      'Move each one out of KNOWN_DIVERGENCES and record it in docs/audit/BUGHUNT-3-wire-parity.md as CLOSED ' +
      `(task/ref that closed it): ${fixed.map((k) => `${k} [${KNOWN_DIVERGENCES[k].ref}]`).join(', ')}`,
  );
});

test('every known divergence names its decision or owning task, and the audit doc mirrors it', () => {
  const doc = readFileSync(path.join(HERE, '../../docs/audit/BUGHUNT-3-wire-parity.md'), 'utf8');
  for (const [vector, entry] of Object.entries(KNOWN_DIVERGENCES)) {
    assert.ok(
      entry.status === 'decided' || entry.status === 'tracked',
      `${vector}: status must be 'decided' or 'tracked', got ${JSON.stringify(entry.status)}`,
    );
    assert.match(entry.ref, /[A-Z]{2,}-[A-Z0-9-]+|a900532b|feat\//, `${vector}: ref must name a task id, commit or branch`);
    assert.ok(entry.why && entry.why.length > 10, `${vector}: why must cite both sides`);
    if (entry.status === 'decided') {
      assert.ok(
        entry.target && entry.target.length > 20,
        `${vector}: a decided divergence must name the target behaviour that will close it`,
      );
    }
    // The doc must name the task AND the branch/commit the ref points at (split so the two can be written
    // where they read best, e.g. "`REPORT-3VENUES` (`feat/report-3venues-core`)").
    for (const token of entry.ref.split(/[\s()]+/).filter((t) => t.length >= 6)) {
      assert.ok(
        doc.includes(token),
        `${vector}: docs/audit/BUGHUNT-3-wire-parity.md does not mention ${JSON.stringify(token)} from ref ` +
          `${JSON.stringify(entry.ref)} — the mirror must move with the gate`,
      );
    }
  }
});

test('parity harness covers the corpora it claims to cover', async () => {
  const report = await runDriver();
  const suites = report.suites ?? {};
  // A silently empty corpus is the failure mode this guard exists for (the driver skips missing vectors).
  for (const [suite, minimum] of Object.entries({
    'wire/v1': 27,
    'wire/v1-sequence': 1,
    'report/negative': 16,
    'report/positive': 6,
    'report/vector-path': 16,
    'report/bounds': 3,
    'heat/future': 2,
    'hll/registers': 2,
    'hll/rho64': 1,
    'sas/fixture': 2,
    'meet/format': 9,
    'meet/errors': 4,
    'meet/parse': 15,
  })) {
    assert.ok(suites[suite], `suite ${suite} did not run`);
    assert.ok(
      suites[suite].total >= minimum,
      `suite ${suite} ran ${suites[suite].total} vectors, expected at least ${minimum}`,
    );
  }
});
