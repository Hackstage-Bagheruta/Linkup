#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/radar/traces/indoor_fix_vectors.json, the shared
 * RADAR-INDOOR-1 F6 vectors (task 5f65ead9) for iOS and Android. Every expected value comes from
 * indoor_fix.mjs.
 *
 *   node core/radar/gen_indoor_fix.mjs          # write
 *   node core/radar/gen_indoor_fix.mjs --check  # verify, exit 1 on drift
 *
 * WHY THIS FILE EXISTS (task 2722e9a4): indoor_fix_vectors.json was the only vectors file with no
 * generator, so `tools/check_vectors.mjs` — which discovers `core/<domain>/gen_*.mjs` and nothing else —
 * could not see it, and the file could only be hand-edited. The port-side audit that found this also found
 * that hand-maintained duplicates are exactly how a case silently stops being replayed. This script is the
 * generator that closes it: `--check` reproduces the committed bytes, so a change to the F6 constants or to
 * `classifyIndoorFix` can no longer leave the file stale without the guard naming this script.
 *
 * Shape: `cases[].fixes` are raw port-shaped samples (iOS `horizontalAccuracy/speedAccuracy/courseAccuracy`,
 * Android `accuracyM/provider/hasGnss`), replayed through `classifyIndoorFix`, whose result is the whole of
 * `expected`. Cases are written as constant-template runs so the hand-expanded 50 KB the file used to be is
 * one line per run here; `run(from, to, template)` reproduces every sample it replaces, byte for byte.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { INDOOR_FIX, classifyIndoorFix } from './indoor_fix.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.join(__dirname, '..', '..');
const OUT_PATH = path.join(__dirname, 'traces', 'indoor_fix_vectors.json');

/** `count` consecutive fixes at `from`, `from + 1`, ... carrying `template` (type is decided by the template). */
const run = (from, to, template) =>
  Array.from({ length: to - from + 1 }, (_, i) => ({ at: from + i, ...template }));

// iOS shapes (CoreLocation): a Wi-Fi-grade fix has both speed and course accuracy unknown (-1).
const IOS_WIFI_POOR = { horizontalAccuracy: 35, speedAccuracy: -1, courseAccuracy: -1 };
const IOS_GNSS_GOOD = { horizontalAccuracy: 5, speedAccuracy: 0.4, courseAccuracy: 12 };
const IOS_INVALID = { horizontalAccuracy: -1, speedAccuracy: -1, courseAccuracy: -1 };
const IOS_SLOW_WALK = { horizontalAccuracy: 40, speedAccuracy: 0.6, courseAccuracy: 45 };
// Android shapes (LocationManager): the F6 shape is a non-GNSS provider on a device without GNSS.
const ANDROID_FUSED_NO_GNSS = { accuracyM: 30, provider: 'fused', hasGnss: false };
const ANDROID_NETWORK_WITH_GNSS = { accuracyM: 30, provider: 'network', hasGnss: true };

const raw = [
  [
    'indoor_wifi_fix_detected',
    '60 s of iOS Wi-Fi fixes (acc 35 m, speed and course unknown) -> approximate at 20 s.',
    [...run(0, 60, IOS_WIFI_POOR)],
  ],
  [
    'outdoor_gnss_ok',
    'Good GNSS fixes (acc 5 m, speed and course known) -> not approximate, caller decides.',
    [...run(0, 60, IOS_GNSS_GOOD)],
  ],
  [
    'transient_bad_fix_under_20s_ignored',
    '18 s of poor Wi-Fi fixes (t 0..18) then a good GNSS fix at t 19 -> run too short.',
    [...run(0, 18, IOS_WIFI_POOR), ...run(19, 19, IOS_GNSS_GOOD)],
  ],
  [
    'android_fused_no_gnss_detected',
    "Android provider 'fused' with hasGnss false, acc 30 m, 25 s -> approximate at 20 s.",
    [...run(0, 25, ANDROID_FUSED_NO_GNSS)],
  ],
  [
    'boundary_exactly_20s',
    'Poor fixes from t 0 to t 20 inclusive (exactly sustainedSec) -> approximate.',
    [...run(0, 20, IOS_WIFI_POOR)],
  ],
  [
    'boundary_19s_not_sustained',
    'One sample less than the boundary (t 0..19, 19 s) -> still pending, not approximate.',
    [...run(0, 19, IOS_WIFI_POOR)],
  ],
  [
    'gap_longer_than_max_resets_run',
    '9 s of poor fixes, a 21 s gap (no own fix), then 10 s of poor fixes -> the gap restarts the run.',
    [...run(0, 9, IOS_WIFI_POOR), ...run(30, 40, IOS_WIFI_POOR)],
  ],
  [
    'ios_invalid_negative_accuracy_ignored',
    'iOS marks an invalid fix with horizontalAccuracy -1: the samples are dropped, no coordinates.',
    [...run(0, 30, IOS_INVALID)],
  ],
  [
    'ios_poor_accuracy_but_motion_known_is_not_poor',
    'acc 40 m with speed/course known: a slow walk on a known track, not a Wi-Fi fix.',
    [...run(0, 40, IOS_SLOW_WALK)],
  ],
  [
    'android_network_with_gnss_is_not_poor',
    "provider 'network' but hasGnss true -> not the F6 shape (the device has GNSS).",
    [...run(0, 40, ANDROID_NETWORK_WITH_GNSS)],
  ],
];

const cases = raw.map(([name, notes, fixes]) => ({ name, notes, fixes, expected: classifyIndoorFix(fixes) }));

const doc = {
  schema: 'linkup-radar-indoor-fix-vectors-v1',
  float_tolerance: 1e-4,
  constants: INDOOR_FIX,
  cases,
};

const text = JSON.stringify(doc, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const cur = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (cur !== text) {
    console.error('indoor_fix_vectors.json drift: run node core/radar/gen_indoor_fix.mjs');
    process.exit(1);
  }
  console.log('indoor_fix_vectors.json OK');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, text);
  console.log(`wrote ${path.relative(ROOT, OUT_PATH)}`);
}
