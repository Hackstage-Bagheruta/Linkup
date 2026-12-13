#!/usr/bin/env node
// FIND-DIRECTION-ANALYSIS (docs/ops/FIND-DIRECTION-ANALYSIS.md): the measurement harness behind the
// field report "the Find arrow is sometimes plainly wrong while the metres are right".
//
// It drives the SAME solver the app drives — core/ranging/velocity_bearing.mjs, which
// ios/LinkUp/Signal/RangeRateBearing.swift replays 1:1 against core/ranging/traces/velocity_bearing_vectors.json
// — in the EXACT iOS live configuration of RangeRateBearingTracker:
//
//   dt = 0.1 s          the Nearby Interaction update rate (~10 Hz)
//   window = 3          hardcoded in RangeRateBearingTracker.solve()
//   25 samples          RangeRateBearingTracker.maxRanges (2.5 s of walking)
//   selfSigma = 0.08    hardcoded in RangeRateBearingTracker (OwnVelocity.sigmaMps is discarded)
//   peerSigma = 0.3     peerStationarySigmaMps: peerVel is nil, the friend is declared still
//   ranging σ = 0.05, clock bound 10 ms
//
// and a velocity stream modelled the way OwnVelocitySource actually publishes it: the estimate is
// republished every 0.5 s (publishIntervalSec) and only goes (0,0) once no step has been seen for 1.5 s
// (OwnVelocityEstimator.stationaryAfterMs).
//
// The deterministic (noise-free) versions of these cases are pinned as Swift tests in
// ios/LinkUpTests/FindDirectionAnalysisTests.swift, which tools/ios/uwb_spike_pure_tests.sh runs against the
// REAL Swift port. This file adds what a unit test cannot: the Monte Carlo over noise and timing.
//
// Usage: node tools/ranging/find_direction_analysis.mjs [--trials N]

import {
  solveBearingFromRangeRate,
  wrap180,
  bearingOfVector,
} from '../../core/ranging/velocity_bearing.mjs';

const TRIALS = Number.parseInt(process.argv.includes('--trials')
  ? process.argv[process.argv.indexOf('--trials') + 1] : '300', 10);

// ----------------------------------------------------------------------------------------------- geometry

const DT = 0.1;
const N = 25;
const SIGMA_SELF_DECLARED = 0.08;
const SIGMA_PEER_STATIONARY = 0.3;

/** Seeded gaussian (same LCG constants as tools/ranging/motion_bearing_sim.makeRng). */
function makeGauss(seed = 12345) {
  let s = seed >>> 0;
  const next = () => ((s = (1664525 * s + 1013904223) >>> 0) / 4294967296);
  return () => {
    const u = Math.max(next(), 1e-12);
    const v = next();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
  };
}

/**
 * One window. `cfg`:
 *   speed, h0, h1, t0, t1   the TRUE walk (heading interpolates h0 -> h1 over [t0, t1])
 *   trueSpeed(t)             optional true speed profile (for a stop)
 *   rotateVelDeg             β: the velocity direction is rotated by this much (phone off the walk)
 *   publishS                 the own-velocity republish grid (0.5 s = OwnVelocitySource); Infinity = live
 *   stationaryAfterS         how long after the last step the estimate goes (0,0) (1.5 s = the estimator)
 *   stopAtS                  when the user stops (with trueSpeed)
 *   peer(t)                  the peer's true position
 *   sigmaRangeM              UWB range noise (0.05 m)
 *   sigmaVelMps              per-sample velocity noise
 */
function trial(cfg, gauss) {
  const { speed = 1.3, h0 = 0, h1 = null, t0 = 0.6, t1 = 1.6 } = cfg;
  const heading = (t) => {
    if (h1 === null || t <= t0) return h0;
    if (t >= t1) return h1;
    return h0 + (h1 - h0) * (t - t0) / (t1 - t0);
  };
  const stopAtS0 = cfg.stopAtFn ? cfg.stopAtFn(cfg.trialIndex ?? 0) : (cfg.stopAtS ?? Infinity);
  const trueSpeed = cfg.trueSpeedFnFromStop
    ? (t) => (t < stopAtS0 ? speed : 0)
    : (cfg.trueSpeed ?? (() => speed));
  const publishS = cfg.publishS ?? 0.5;
  const stationaryAfterS = cfg.stationaryAfterS ?? 1.5;
  const stopAtS = cfg.stopAtS ?? Infinity;

  // true own track (trapezoid integration of the true walk)
  let x = 0, y = 0;
  const track = [];
  for (let k = 0; k < N; k += 1) {
    const t = k * DT;
    if (k > 0) {
      const s = (trueSpeed(t - DT) + trueSpeed(t)) / 2;
      const h = ((heading(t - DT) + heading(t)) / 2) * Math.PI / 180;
      x += s * Math.sin(h) * DT;
      y += s * Math.cos(h) * DT;
    }
    track.push({ t, x, y });
  }

  const r = (cfg.rotateVelDeg ?? 0) * Math.PI / 180;
  const ranges = [];
  const selfVel = [];
  for (let k = 0; k < N; k += 1) {
    const t = track[k].t;
    const p = cfg.peer(t);
    ranges.push({ t, rho: Math.max(0.05, Math.hypot(p.x - track[k].x, p.y - track[k].y)
      + (cfg.sigmaRangeM ?? 0.05) * gauss()) });
    // the estimate published at the last tick <= t (OwnVelocitySource.publishIntervalSec)
    const tick = publishS === Infinity ? t : Math.floor(t / publishS) * publishS;
    const still = stopAtS0 !== Infinity && tick >= stopAtS0 + stationaryAfterS;
    const sp = still ? 0 : trueSpeed(tick);
    const h = heading(tick) * Math.PI / 180;
    const vx = sp * Math.sin(h) + (cfg.sigmaVelMps ?? 0) * gauss();
    const vy = sp * Math.cos(h) + (cfg.sigmaVelMps ?? 0) * gauss();
    selfVel.push({
      t, sigmaMps: SIGMA_SELF_DECLARED,
      x: vx * Math.cos(r) - vy * Math.sin(r),
      y: vx * Math.sin(r) + vy * Math.cos(r),
    });
  }

  const out = solveBearingFromRangeRate({
    ranges, selfVel, window: 3, selfSigmaMps: SIGMA_SELF_DECLARED,
    peerStationarySigmaMps: SIGMA_PEER_STATIONARY, native: null,
    ranging: { source: 'uwb', sigmaRangeM: 0.05 }, clock: { offsetMs: 0, boundMs: 10 },
  });
  const mid = track[(N - 1) >> 1];
  const pm = cfg.peer(mid.t);
  const truth = bearingOfVector(pm.x - mid.x, pm.y - mid.y);
  return { out, truth };
}

function mc(label, cfg, trials = TRIALS, seed = 991) {
  const rows = [];
  const refused = {};
  for (let i = 0; i < trials; i += 1) {
    const { out, truth } = trial({ ...cfg, trialIndex: i }, makeGauss(seed + i * 7919));
    if (out.verdict === 'ok') {
      rows.push({ e: Math.abs(wrap180(out.bearingDeg - truth)), sigma: out.sigmaDeg });
    } else refused[out.reason] = (refused[out.reason] ?? 0) + 1;
  }
  rows.sort((a, b) => a.e - b.e);
  const q = (p) => (rows.length ? rows[Math.min(rows.length - 1, Math.floor(p * rows.length))].e : NaN);
  const cell = (v) => (Number.isFinite(v) ? v.toFixed(1).padStart(7) : '      -');
  return {
    label, trials,
    ok: `${(rows.length / trials).toFixed(3)}`,
    med: cell(q(0.5)), p90: cell(q(0.9)), max: cell(q(1)),
    sigma: cell(rows.reduce((s, r) => s + r.sigma, 0) / Math.max(rows.length, 1)),
    over45: rows.filter((r) => r.e > 45).length,
    over90: rows.filter((r) => r.e > 90).length,
    outside1sig: rows.length ? (rows.filter((r) => r.e > r.sigma).length / rows.length).toFixed(2) : '-',
    refused: JSON.stringify(refused),
  };
}

const still = (px, py) => () => ({ x: px, y: py });
const walker = (px, py, vx, vy) => (t) => ({ x: px + vx * t, y: py + vy * t });
const turn = { h0: 0, h1: 90, t0: 0.6, t1: 1.6, sigmaRangeM: 0.05, sigmaVelMps: 0.08 };

// ---------------------------------------------------------------------------------------------- the tables

function show(title, rows) {
  console.log(`\n## ${title}`);
  console.log('case'.padEnd(52), 'ok  '.padStart(6), 'medErr', 'p90Err', 'maxErr', 'sigma', '>45', '>90', 'e>σ');
  for (const r of rows) {
    console.log(r.label.padEnd(52), r.ok.padStart(6), r.med, r.p90, r.max, r.sigma,
      String(r.over45).padStart(4), String(r.over90).padStart(4), String(r.outside1sig).padStart(5),
      r.refused === '{}' ? '' : `  refusals=${r.refused}`);
  }
}

console.log(`FIND-DIRECTION-ANALYSIS harness — ${TRIALS} trials per case, seeded, deterministic.`);
console.log('iOS live configuration: dt=0.1 s, window=3, 25 samples, self σ declared 0.08, peer declared still σ 0.30.');
console.log('"sigma" = the σ the solver reports (the ±wedge Find draws); "e>σ" = accepted arrows whose true');
console.log('error exceeds that σ (a calibrated estimator says ~0.32; 1.00 means the wedge is pure fiction).');

show('T1 — identifiability: a straight walk past a still friend (peer 5 m, B deg off the walk axis)', [
  mc('straight, friend 90 deg off axis', { ...turn, h1: null, peer: still(5, 0) }),
  mc('straight, friend 45 deg off axis', { ...turn, h1: null, peer: still(5 * Math.sin(Math.PI / 4), 5 * Math.cos(Math.PI / 4)) }),
  mc('straight, friend 20 deg off axis', { ...turn, h1: null, peer: still(5 * Math.sin(Math.PI / 9), 5 * Math.cos(Math.PI / 9)) }),
  mc('straight, friend 10 deg off axis (twin 20 deg < the 45 deg mirror limit)', { ...turn, h1: null, peer: still(5 * Math.sin(Math.PI / 18), 5 * Math.cos(Math.PI / 18)) }),
]);

show('T2 — β: the phone is held off the walking direction (the velocity direction is rotated by β)', [
  mc('90 deg turn, friend still, β = 0 (control)', { ...turn, peer: still(4, 1) }),
  mc('90 deg turn, friend still, β = +20', { ...turn, rotateVelDeg: 20, peer: still(4, 1) }),
  mc('90 deg turn, friend still, β = +45', { ...turn, rotateVelDeg: 45, peer: still(4, 1) }),
  mc('90 deg turn, friend still, β = +90', { ...turn, rotateVelDeg: 90, peer: still(4, 1) }),
  mc('90 deg turn, friend still, β = +180 (heading reversed)', { ...turn, rotateVelDeg: 180, peer: still(4, 1) }),
]);

show('T3 — the friend is walking while the solver declares them still (peerVel = nil)', [
  mc('friend still (control)', { ...turn, peer: still(4, 1) }),
  mc('friend drifts 0.5 m/s', { ...turn, peer: walker(4, 1, -0.5, -0.2) }),
  mc('friend crosses at 1.4 m/s', { ...turn, peer: walker(4, 1, -1.2, 0.7) }),
  mc('friend walks away 1.3 m/s', { ...turn, peer: walker(4, 1, 1.0, 0.9) }),
  mc('friend walks TOWARD you 1.3 m/s (the mutual find)', { ...turn, peer: walker(4, 1, -1.3, -0.6) }),
  mc('friend walks toward you, phone +30 deg, 0.5 s publish', { ...turn, rotateVelDeg: 30, peer: walker(4, 1, -1.3, -0.6) }),
]);

show('T4 — the publish cadence and the stop (friend still, phone aligned)', [
  mc('90 deg turn, velocity LIVE (control)', { ...turn, publishS: Infinity, peer: still(4, 1) }),
  mc('90 deg turn, velocity on the 0.5 s publish grid', { ...turn, peer: still(4, 1) }),
  mc('user stops at 1.6 s, velocity live (control)', { ...turn, t0: 0.3, t1: 1.3, stopAtS: 1.6, trueSpeed: (t) => (t < 1.6 ? 1.3 : 0), publishS: Infinity, peer: still(4, 1) }),
  mc('user stops at 1.6 s, 0.5 s grid + 1.5 s stationary detection', { ...turn, t0: 0.3, t1: 1.3, stopAtS: 1.6, trueSpeed: (t) => (t < 1.6 ? 1.3 : 0), peer: still(4, 1) }),
  // The stop at a RANDOM phase of the window: this is the per-stop number rather than the
  // worst-window number (the window slides across the stop at 10 Hz, so a real stop samples
  // ~15-20 of these phases).
  mc('stop at a random phase in [0.8, 2.4] s', {
    ...turn, t0: 0.3, t1: 1.3, peer: still(4, 1),
    stopAtFn: (i) => 0.8 + (i % 17) * 0.1,
    trueSpeedFnFromStop: true,
  }),
  mc('pivot in place: true speed 0.08 m/s, PDR believes 0.8 m/s', {
    ...turn, t0: 0.5, t1: 1.5, peer: still(4, 1), publishS: Infinity,
    trueSpeed: () => 0.08, rotateVelDeg: 0,
  }),
]);

console.log('\n## T5 — staleness in degrees (closed form; see doc §6)');
console.log('standoff   own travel budget (rule 4)   seconds at 1.4 m/s   peer tangential 1.4 m/s');
for (const rho of [0.5, 1, 3, 5, 10]) {
  const budget = Math.min(3.0, Math.tan(25 * Math.PI / 180) * rho);
  const tOwn = budget / 1.4;
  const tPeer25 = (Math.tan(25 * Math.PI / 180) * rho) / 1.4;
  console.log(`${String(rho).padStart(6)} m   ${budget.toFixed(2).padStart(8)} m            ${tOwn.toFixed(2).padStart(8)} s        25 deg in ${tPeer25.toFixed(2)} s`);
}
console.log('Own motion is bounded at 25 deg by BearingLatch rule 4 + the wedge growth (the same formula).');
console.log('Peer motion is bounded by NOTHING: no rule keys on it while the user is still (doc §6.3).');
