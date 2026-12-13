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
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = path.dirname(fileURLToPath(import.meta.url));
const DRIVER = path.join(HERE, 'run.mjs');

/**
 * Known, documented divergences: `suite/vector` -> why.
 * Keep this list and the audit table in lock-step; see the doc for file:line on both sides.
 */
export const KNOWN_DIVERGENCES = Object.freeze({
  // LOW-6 bounds: Android accepts a second venue (Sala Halo); core and iOS use the single festival bbox.
  'report/bounds/sala_halo_second_venue': 'Android ReportProtocol.kt:86-90 VENUE_BOUNDS (nibiru+halo) vs core report.mjs:92 / IssueReports.swift:78',
  // Android has two report decoders: the BLE pipeline collapses reasons, the vector path keeps them.
  'report/vector-path/report_payload_byte_flipped': 'FrameCodec.kt:351 bounds/geometry before signature vs ReportProtocol.kt:422',
  'report/vector-path/report_key_id_1': 'FrameCodec.kt:335 broadcast_kind vs ReportProtocol.kt:412 key_id',
  'report/vector-path/report_src_id_altered': 'FrameCodec.kt+OrgKeyStore.kt:118 organizer_source vs ReportProtocol.kt:421 src_id',
  'report/vector-path/report_src_id_all_00': 'FrameCodec.kt:259 source vs ReportProtocol.kt:358 src_id_reserved',
  'report/vector-path/report_src_id_all_ff': 'FrameCodec.kt:259 source vs ReportProtocol.kt:358 src_id_reserved',
  'report/vector-path/vote_src_id_all_ff': 'FrameCodec.kt:259 source vs ReportProtocol.kt:358 src_id_reserved',
  'report/vector-path/report_unknown_kind_7': 'FrameCodec.kt:309 broadcast_kind vs ReportProtocol.kt:372 unknown_kind',
  'report/vector-path/report_payload_version_2': 'FrameCodec.kt:338 payload_len vs ReportProtocol.kt:378 payload_version',
  'report/vector-path/report_category_10': 'FrameCodec.kt:343 payload_len vs ReportProtocol.kt:426 category',
  'report/vector-path/report_category_255': 'FrameCodec.kt:343 payload_len vs ReportProtocol.kt:426 category',
  'report/vector-path/report_outside_bbox': 'FrameCodec.kt:351 payload_len vs ReportProtocol.kt:430 out_of_bounds',
  'report/vector-path/vote_value_2': 'FrameCodec.kt:366 payload_len vs ReportProtocol.kt:447 vote_value',
  // The same disagreement seen through the shipped pipeline on one tampered vector.
  'report/negative/report_payload_byte_flipped': 'Android wire path drops payload_len before the signature; core/iOS say signature',
  // HEATMAP future-dated grace: Android 60 s inside the pipeline, iOS 300 s (§6.1) with the store at 60 s.
  'heat/future/future_61s': 'RelayEngine.kt:335-338 vs RelayEngine.swift:353',
  'heat/future/future_200s': 'RelayEngine.kt:335-338 vs RelayEngine.swift:353',
  // iOS rho64 helper traps/diverges for values with bits above `width` (unreachable through add()).
  'hll/rho64/high_bit_above_width': 'SignalBridge.swift:560 leadingZeroBitCount vs core/signal/hll.mjs:87',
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
    `new cross-platform divergence(s) — one port drifted from core: ${unexpected.map((k) => `${k} (${KNOWN_DIVERGENCES[k] ?? 'undocumented'})`).join('; ')}`,
  );
  assert.deepEqual(
    fixed,
    [],
    `documented divergence(s) no longer reproduce — update docs/audit/BUGHUNT-3-wire-parity.md and KNOWN_DIVERGENCES: ${fixed.join(', ')}`,
  );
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
