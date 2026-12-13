#!/usr/bin/env node
// Distance -> bearing by walking (ANDROID-RTT-PEER, task 25b91a96).
//
// Wi-Fi Aware/NAN RTT and BLE Channel Sounding give a peer DISTANCE, not a bearing. Sampling that
// distance while the finder moves traces an arc around the peer, and a least-squares fit can solve
// for the peer's position, hence a bearing.
//
// CORRECTION (review finding, msg on 25b91a96): the first version of this file initialised the
// solver at `first.px + 0.25 * first.d` — ALWAYS the same side of the walk line — so its error
// statistics were conditional on being handed the correct side, and its "zero noise is exact"
// test passed identically on the MIRROR image. With every sample at px = 0 the reflection is exact
// at ANY lateral offset of the peer, so a straight walk is fundamentally mirror-ambiguous: no amount
// of walk length fixes it. This version therefore:
//   1. runs a MULTI-START fit (both sides + a small lateral grid),
//   2. reports `ambiguous` when two distinct basins explain the data equally well,
//   3. measures an L-SHAPED walk, where the turn breaks the symmetry.
// The refusal is the feature: an ambiguous fit must produce "look around", never an arrow.
//
// Deterministic: seeded LCG, no wall clock, no Math.random.
// Run: node tools/ranging/motion_bearing_sim.mjs

export const DEFAULT_STEP_M = 0.7;
export const DEFAULT_PEER_X_M = 2;
export const DEFAULT_PEER_Y_M = 4;

export function makeRng(seed = 12345) {
  let s = seed >>> 0;
  const next = () => ((s = (1664525 * s + 1013904223) >>> 0) / 4294967296);
  return () => {
    const u = Math.max(next(), 1e-12);
    const v = next();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
  };
}

/**
 * Walk NORTH for `leg1M`, then EAST for `leg2M` (leg2 = 0 gives a straight walk).
 * Peer at (peerX, peerY). Distances carry gaussian noise sigma.
 */
export function collectSamples({ leg1M, leg2M = 0, sigma, peerX = DEFAULT_PEER_X_M, peerY = DEFAULT_PEER_Y_M, stepM = DEFAULT_STEP_M, rng }) {
  const samples = [];
  const n1 = Math.max(1, Math.round(leg1M / stepM));
  for (let i = 0; i <= n1; i += 1) {
    const py = i * stepM;
    samples.push({ px: 0, py, d: Math.hypot(peerX - 0, peerY - py) + sigma * rng() });
  }
  const n2 = Math.round(leg2M / stepM);
  for (let j = 1; j <= n2; j += 1) {
    const px = j * stepM;
    const py = n1 * stepM;
    samples.push({ px, py, d: Math.hypot(peerX - px, peerY - py) + sigma * rng() });
  }
  return samples;
}

/** Sum of squared residuals for a candidate peer position. */
function ssr(samples, x, y) {
  let s = 0;
  for (const p of samples) {
    const r = Math.hypot(x - p.px, y - p.py) - p.d;
    s += r * r;
  }
  return s;
}

/** Gauss-Newton / Levenberg from one seed. */
function refine(samples, x0, y0, iterations = 60) {
  let x = x0, y = y0;
  for (let it = 0; it < iterations; it += 1) {
    let a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
    for (const s of samples) {
      const dx = x - s.px;
      const dy = y - s.py;
      const r = Math.hypot(dx, dy);
      if (r < 1e-9) continue;
      const jx = dx / r, jy = dy / r;
      const res = r - s.d;
      a11 += jx * jx; a12 += jx * jy; a22 += jy * jy;
      b1 += jx * res; b2 += jy * res;
    }
    const scale = Math.max(a11, a22, 1e-9);
    const lambda = 1e-3 * scale;
    a11 += lambda; a22 += lambda;
    const det = a11 * a22 - a12 * a12;
    if (Math.abs(det) < 1e-12) break;
    const dx = (a22 * b1 - a12 * b2) / det;
    const dy = (a11 * b2 - a12 * b1) / det;
    x -= dx; y -= dy;
    if (Math.hypot(dx, dy) < 1e-9) break;
  }
  return { x, y, ssr: ssr(samples, x, y) };
}

/**
 * Multi-start fit: seeds on both sides of the walk line and along it, because a straight walk is
 * mirror-symmetric. Returns the best basin plus whether a second basin explains the data equally
 * well (`ambiguous`) — callers must refuse to draw an arrow when it does.
 */
export function solvePosition(samples, { lateralSeeds = [0.25, -0.25, 0.6, -0.6, 1.2, -1.2] } = {}) {
  const first = samples[0];
  const last = samples[samples.length - 1];
  const best = [];
  for (const f of lateralSeeds) {
    const cand = refine(samples, first.px + f * first.d, last.py + 0.9 * last.d);
    best.push(cand);
  }
  best.sort((a, b) => a.ssr - b.ssr);
  const winner = best[0];
  const runnerUp = best.find((c) => Math.hypot(c.x - winner.x, c.y - winner.y) > 0.5);
  const ambiguous = Boolean(runnerUp) && runnerUp.ssr <= winner.ssr * 1.05 + 1e-9;
  return { x: winner.x, y: winner.y, ssr: winner.ssr, ambiguous, runnerUp };
}

export function bearingToPeer(samples, peer) {
  const last = samples[samples.length - 1];
  const deg = (Math.atan2(peer.x - last.px, peer.y - last.py) * 180) / Math.PI;
  return (deg + 360) % 360;
}

function wrap180(deg) {
  let d = deg % 360;
  if (d > 180) d -= 360;
  if (d < -180) d += 360;
  return d;
}

/** Signed bearing error stats. Ambiguous fits are excluded from the error and counted separately. */
export function bearingErrorDeg({ leg1M, leg2M = 0, sigma, peerX = DEFAULT_PEER_X_M, peerY = DEFAULT_PEER_Y_M, trials = 400, seed = 12345 }) {
  const errs = [];
  let ambiguous = 0;
  for (let t = 0; t < trials; t += 1) {
    const rng = makeRng(seed + t * 7919);
    const samples = collectSamples({ leg1M, leg2M, sigma, peerX, peerY, rng });
    const peer = solvePosition(samples);
    if (peer.ambiguous) { ambiguous += 1; continue; }
    const last = samples[samples.length - 1];
    const truth = (Math.atan2(peerX - last.px, peerY - last.py) * 180) / Math.PI;
    errs.push(Math.abs(wrap180(bearingToPeer(samples, peer) - truth)));
  }
  errs.sort((a, b) => a - b);
  const q = (p) => (errs.length ? errs[Math.min(errs.length - 1, Math.floor(p * errs.length))] : NaN);
  return { median: q(0.5), p90: q(0.9), within20: errs.length ? errs.filter((e) => e <= 20).length / errs.length : 0, ambiguousRate: ambiguous / trials, resolved: errs.length, trials };
}

function main() {
  console.log('peer at (2, 4) m, 0.7 m steps, 400 trials per cell. leg2 = turn to the east.\n');
  console.log('| RTT sigma (m) | walk | median err | p90 | resolved within +/-20 deg | ambiguous (refused) |');
  console.log('|---|---|---|---|---|---|');
  const shapes = [
    ['straight 5 m', { leg1M: 5, leg2M: 0 }],
    ['straight 12 m', { leg1M: 12, leg2M: 0 }],
    ['L: 3 m + 3 m', { leg1M: 3, leg2M: 3 }],
    ['L: 5 m + 5 m', { leg1M: 5, leg2M: 5 }],
    ['L: 8 m + 8 m', { leg1M: 8, leg2M: 8 }],
  ];
  for (const sigma of [0.5, 1.0, 2.0]) {
    for (const [name, shape] of shapes) {
      const r = bearingErrorDeg({ ...shape, sigma });
      console.log(`| ${sigma.toFixed(1)} | ${name} | ${Number.isNaN(r.median) ? '-' : r.median.toFixed(1) + ' deg'} | ${Number.isNaN(r.p90) ? '-' : r.p90.toFixed(1) + ' deg'} | ${(r.within20 * 100).toFixed(0)}% | ${(r.ambiguousRate * 100).toFixed(0)}% |`);
    }
  }
}

if (process.argv[1] && process.argv[1].endsWith('motion_bearing_sim.mjs')) main();

