#!/usr/bin/env node
/**
 * UWB-DIRECTION-ALGO (task 563ada23): bearing-from-range-rate vectors.
 * Writes `core/ranging/traces/velocity_bearing_vectors.json`; `--check` verifies it is current.
 *
 * WHAT THIS FILE IS FOR. The vectors are the contract between `core/ranging/velocity_bearing.mjs` and its
 * platform ports (`ios/LinkUp/Signal/RangeRateBearing.swift` replays this file in `RangeRateBearingTests`).
 * They are the two halves every other vectors file in this repo has:
 *
 *   `input`     the observation, as a phone hands it to the solver: peer range samples, my own velocity
 *               samples, and the declarations (ranging source, clock bound, optional native direction).
 *   `expected`  what `solveBearingFromRangeRate` returns for it — verdict, reason, bearing, sigma, source.
 *
 * The inputs are not invented. Every case carries `scenario`, `seed` and `noise`, and was captured once from
 * `tools/ranging/velocity_bearing_sim.mjs` `buildObservation()` on that scenario, so the geometry and the noise
 * are the ones the published error budget was measured on and `truthBearingDeg` is the sim's own truth. The
 * capture is a MEASUREMENT, not part of this generator: a generator that re-ran a 200-trial Monte Carlo would be
 * a sweep, and the point of a vectors file is that it is cheap, exact and replayed on every CI run.
 *
 * WHAT `--check` PROVES. It recomputes every `expected` from its `input` through the shipped solver and fails on
 * any drift — the same guarantee `tools/check_vectors.mjs` gives every other generator in the repo.
 *
 *   node core/ranging/gen_velocity_bearing.mjs            # regenerate expected from input
 *   node core/ranging/gen_velocity_bearing.mjs --check    # fail if the committed expected is stale
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

import { VB_CONSTANTS, solveBearingFromRangeRate } from './velocity_bearing.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
export const VECTORS_PATH = path.resolve(__dirname, './traces/velocity_bearing_vectors.json');

/** Nine decimals: exact in any JS engine, and inside the 1e-6 a Double Swift port can promise. */
const DP = 9;
const num = (v) => (Number.isFinite(v) ? Number(v.toFixed(DP)) : null);

function expectedOf(entry) {
  const out = solveBearingFromRangeRate(entry.input);
  return {
    verdict: out.verdict,
    reason: out.reason ?? '',
    bearingDeg: num(out.bearingDeg),
    sigmaDeg: num(out.sigmaDeg),
    source: out.source,
    nPairs: out.nPairs,
    refusals: { native: out.refusals.native, velocity: out.refusals.velocity },
  };
}

export function buildVectors() {
  const doc = JSON.parse(fs.readFileSync(VECTORS_PATH, 'utf8'));
  return {
    task: doc.task,
    spec: doc.spec,
    provenance: doc.provenance,
    constants: { ...VB_CONSTANTS },
    cases: doc.cases.map((entry) => ({ ...entry, expected: expectedOf(entry) })),
  };
}

const serialise = (doc) => `${JSON.stringify(doc, null, 2)}\n`;

function main() {
  const next = serialise(buildVectors());
  const caseCount = JSON.parse(next).cases.length;
  if (process.argv.includes('--check')) {
    const current = fs.existsSync(VECTORS_PATH) ? fs.readFileSync(VECTORS_PATH, 'utf8') : '';
    if (current !== next) {
      console.error('velocity_bearing_vectors.json is out of date; run: node core/ranging/gen_velocity_bearing.mjs');
      process.exitCode = 1;
      return;
    }
    console.log(`velocity_bearing_vectors.json is current (${caseCount} cases)`);
    return;
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, next);
  console.log(`wrote ${path.relative(process.cwd(), VECTORS_PATH)} (${caseCount} cases)`);
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) main();
