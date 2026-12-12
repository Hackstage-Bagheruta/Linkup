#!/usr/bin/env node
/**
 * Deterministic generator & verifier for core/signal/traces/windowed_hll_vectors.json (CAL-1).
 *
 *   node core/signal/gen_windowed.mjs          # regenerate
 *   node core/signal/gen_windowed.mjs --check  # regenerate in memory and byte-compare
 *
 * Swift (SignalParityTests / WindowedCrowdTests) and Kotlin replay every scenario step and must match
 * each checkpoint: `estimate` within 1e-9 relative, `devices`, `foreground_sec` and `display` exactly.
 */

import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { CAL1_CONSTANTS, WindowedHll, crowdDisplay, roundPeople } from './windowed_hll.mjs';

const __dirname = dirname(fileURLToPath(import.meta.url));
export const WINDOWED_PATH = join(__dirname, 'traces', 'windowed_hll_vectors.json');

const T0 = 1797064800; // 2026-12-12T08:40:00Z, a multiple of 15 s

/** Fixed device ID format (same family as parity_vectors.json, offset by `base`). */
export function deviceId(i) {
  const h = (n) => n.toString(16).padStart(2, '0');
  return `02:00:01:${h((i >> 16) & 0xff)}:${h((i >> 8) & 0xff)}:${h(i & 0xff)}`;
}

/**
 * A scenario is a list of steps replayed in order on a fresh WindowedHll. Steps are written in
 * wall-clock order, as a phone would record them (scan seconds are credited as they elapse), except
 * where a scenario deliberately tests a late observation:
 *   {op: "add_range", t, first, count}      add deviceId(first .. first+count-1) at time t
 *   {op: "scan", start, end}                credit foreground scanning [start, end)
 *   {op: "check", now, estimate, devices, foreground_sec, display}
 */
function scenarios() {
  const out = [];

  // 1. Address rotation: 100 NEW IDs every 15 s for 10 buckets. A cumulative sketch would reach ~1000;
  //    the 2-minute window stays near 800 (8 buckets) and drops to 0 after the window passes.
  {
    // Steps are listed in wall-clock order; checks see only what was added before them.
    const steps = [];
    for (let b = 0; b < 10; b++) {
      steps.push({ op: 'scan', start: T0 + 15 * b, end: T0 + 15 * b + 15 });
      steps.push({ op: 'add_range', t: T0 + 15 * b + 3, first: 100 * b, count: 100 });
      if (b === 0) steps.push({ op: 'check', now: T0 + 14 });
      if (b === 7) steps.push({ op: 'check', now: T0 + 119 });
    }
    for (const now of [T0 + 149, T0 + 210, T0 + 150 + 105, T0 + 150 + 120]) steps.push({ op: 'check', now });
    out.push({ id: 'rotation_10_buckets_of_100_new_ids', steps });
  }

  // 2. The same 300 devices seen in every bucket: the union does not inflate.
  {
    const steps = [];
    for (let b = 0; b < 8; b++) {
      steps.push({ op: 'scan', start: T0 + 15 * b, end: T0 + 15 * b + 15 });
      steps.push({ op: 'add_range', t: T0 + 15 * b, first: 5000, count: 300 });
    }
    steps.push({ op: 'check', now: T0 + 119 });
    out.push({ id: 'same_devices_every_bucket', steps });
  }

  // 3. A late observation for a bucket that was already recycled is ignored.
  {
    const steps = [
      { op: 'scan', start: T0, end: T0 + 30 },
      { op: 'add_range', t: T0 + 120, first: 9000, count: 50 }, // epoch k+8 takes the slot of epoch k
      { op: 'add_range', t: T0 + 1, first: 9500, count: 50 },   // epoch k: late, must be dropped
      { op: 'check', now: T0 + 120 },
    ];
    out.push({ id: 'late_observation_ignored', steps });
  }

  // 4. Foreground accounting: intervals split across buckets and age out of the window.
  {
    const steps = [
      { op: 'add_range', t: T0 + 5, first: 20000, count: 40 },
      { op: 'scan', start: T0 + 10, end: T0 + 22 },   // 5 s in bucket 0, 7 s in bucket 1
      { op: 'check', now: T0 + 22 },                   // 12 s < 30 -> insufficient
      { op: 'scan', start: T0 + 22, end: T0 + 40 },   // +18 s -> 30 s
      { op: 'check', now: T0 + 40 },                   // 30 s, 40 devices -> range
      { op: 'check', now: T0 + 134 },                  // bucket 0 (5 s) left the window -> 25 s, devices gone too
    ];
    out.push({ id: 'foreground_accounting', steps });
  }

  // 5. Too few devices: 4 devices with plenty of scanning -> insufficient.
  {
    const steps = [
      { op: 'scan', start: T0, end: T0 + 60 },
      { op: 'add_range', t: T0 + 10, first: 30000, count: 4 },
      { op: 'check', now: T0 + 59 },
    ];
    out.push({ id: 'below_min_devices', steps });
  }

  // Replay with the reference implementation to fill in the expected checkpoint values.
  for (const scenario of out) {
    const w = new WindowedHll();
    for (const step of scenario.steps) {
      if (step.op === 'add_range') {
        for (let i = step.first; i < step.first + step.count; i++) w.add(deviceId(i), step.t);
      } else if (step.op === 'scan') {
        w.recordScanInterval(step.start, step.end);
      } else if (step.op === 'check') {
        const estimate = w.estimate(step.now);
        step.estimate = estimate;
        step.devices = Math.round(estimate);
        step.foreground_sec = w.foregroundSec(step.now);
        step.display = w.display(step.now);
      }
    }
  }
  return out;
}

function displayVectors() {
  const cases = [
    [700, 120], // report example: "About 800–2,000 people around"
    [5, 30], [4, 120], [5, 29.9], [40, 30], [120, 90], [1000, 120], [1460, 120], [4500, 120], [12000, 120],
  ];
  return cases.map(([estimate, foreground_sec]) => ({
    estimate, foreground_sec, expected: crowdDisplay(estimate, foreground_sec),
  }));
}

export function generateWindowedVectors() {
  return {
    generator: 'core/signal/gen_windowed.mjs',
    source: 'docs/research/crowd-calibration.md §4.4, §5, §8, §9 items 1-3 (CAL-1 dcda5ca5)',
    constants: { ...CAL1_CONSTANTS, uncalibrated: ['aPrior', 'aMin', 'aMax', 'pDet', 'nStatic'] },
    device_id_format: '02:00:01:%02x:%02x:%02x with (i>>16)&0xff, (i>>8)&0xff, i&0xff',
    window_rule: 'bucket epoch = floor(t / bucketSec); the window ending at now holds epochs (epoch(now) - bucketCount, epoch(now)]; '
      + 'a slot holding an older epoch is reset on use; an observation for an epoch older than the slot\'s is ignored',
    display_rule: 'devices = round(estimate); insufficient if foreground_sec < minForegroundSec or devices < minDevices or devices - nStatic <= 0; '
      + 'low = roundPeople((devices - nStatic) / (aMax * pDet)), high = roundPeople((devices - nStatic) / (aMin * pDet))',
    round_people_rule: 'round to an integer (half up), then to 1 significant figure, or 2 when the leading digit is 1',
    round_people_vectors: [0.4, 1, 5.56, 9.5, 14.4, 15.87, 99, 149, 150, 777.8, 1460, 1960, 2222.2, 9600, 19500]
      .map((value) => ({ value, expected: roundPeople(value) })),
    display_vectors: displayVectors(),
    scenarios: scenarios(),
  };
}

export function serialize(doc) {
  return `${JSON.stringify(doc, null, 2)}\n`;
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) {
  const output = serialize(generateWindowedVectors());
  if (process.argv.includes('--check')) {
    if (readFileSync(WINDOWED_PATH, 'utf8') !== output) {
      console.error('windowed_hll_vectors.json differs from the reference implementation');
      process.exit(1);
    }
    console.log('windowed_hll_vectors.json matches the reference implementation');
  } else {
    writeFileSync(WINDOWED_PATH, output);
    console.log(`wrote ${WINDOWED_PATH}`);
  }
}
