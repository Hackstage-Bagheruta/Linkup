#!/usr/bin/env node
// Motion triangulation from peer DISTANCE measurements (Wi-Fi Aware / NAN RTT, BLE Channel
// Sounding) — feasibility for ANDROID-RTT-PEER (task 25b91a96).
//
// RTT gives a distance, not a bearing. But distance sampled while the finder WALKS a known
// heading traces an arc around the peer, and a least-squares fit over those samples can solve
// for the peer's position — and therefore a bearing. The question this answers, in numbers:
// how far must you walk, and how good must the ranging be, before that bearing is honest
// enough to draw an arrow instead of saying "look around"?
//
// Geometry note that the first version of this got wrong, and which is the whole point:
// if the peer sits ON the walk line, distance-only is mirror-symmetric and the fit can land
// 180 deg away with a perfect-looking residual. So the peer is offset LATERALLY here, which is
// the realistic case (you walk toward "roughly that way") and the only one that is solvable.
//
// Deterministic: seeded PRNG (no Math.random). Run: node tools/ranging/motion_bearing_sim.mjs

export const DEFAULT_STEP_M = 0.7;
export const DEFAULT_PEER_X_M = 2;   // lateral offset: peer is not exactly on the walk line
export const DEFAULT_PEER_Y_M = 4;   // ahead of the walk start

export function makeRng(seed = 12345) {
  let s = seed >>> 0;
  const next = () => ((s = (1664525 * s + 1013904223) >>> 0) / 4294967296);
  return () => {
    const u = Math.max(next(), 1e-12);
    const v = next();
    return Math.sqrt(-2 * Math.log(u)) * Math.cos(2 * Math.PI * v);
  };
}

/** Walk NORTH from (0,0) in `stepM` steps; peer at (peerX, peerY). Distances carry gaussian noise. */
export function collectSamples({ walkM, sigma, peerX = DEFAULT_PEER_X_M, peerY = DEFAULT_PEER_Y_M, stepM = DEFAULT_STEP_M, rng }) {
  const n = Math.max(2, Math.round(walkM / stepM) + 1);
  const samples = [];
  for (let i = 0; i < n; i += 1) {
    const py = i * stepM;
    const trueD = Math.hypot(peerX - 0, peerY - py);
    samples.push({ px: 0, py, d: trueD + sigma * rng() });
  }
  return samples;
}

/** Gauss-Newton least squares for the peer position. Residual r_i = |p_i - P| - d_i. */
export function solvePosition(samples, { iterations = 40, initial } = {}) {
  const first = samples[0];
  const last = samples[samples.length - 1];
  // The initial guess must sit OFF the walk line: every sample shares x = 0, so starting on
  // the line makes the Jacobian's x column identically zero and the normal equations singular.
  // A small lateral offset plus Levenberg damping keeps Gauss-Newton well-posed.
  let x = initial?.x ?? first.px + 0.25 * first.d;
  let y = initial?.y ?? last.py + 0.9 * last.d;
  for (let it = 0; it < iterations; it += 1) {
    let a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
    for (const s of samples) {
      const dx = x - s.px;
      const dy = y - s.py;
      const r = Math.hypot(dx, dy);
      if (r < 1e-9) continue;
      const jx = dx / r;
      const jy = dy / r;
      const res = r - s.d;
      a11 += jx * jx;
      a12 += jx * jy;
      a22 += jy * jy;
      b1 += jx * res;
      b2 += jy * res;
    }
    const scale = Math.max(a11, a22, 1e-9);
    const lambda = 1e-3 * scale;
    a11 += lambda;
    a22 += lambda;
    const det = a11 * a22 - a12 * a12;
    if (Math.abs(det) < 1e-12) break;
    const dx = (a22 * b1 - a12 * b2) / det;
    const dy = (a11 * b2 - a12 * b1) / det;
    x -= dx;
    y -= dy;
    if (Math.hypot(dx, dy) < 1e-9) break;
  }
  return { x, y };
}

/** Compass bearing (deg, 0 = north, [0,360)) from the finder's LAST position to the peer. */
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

/** Signed bearing error (deg) for one trial set. */
export function bearingErrorDeg({ walkM, sigma, peerX = DEFAULT_PEER_X_M, peerY = DEFAULT_PEER_Y_M, trials = 400, seed = 12345 }) {
  const errs = [];
  for (let t = 0; t < trials; t += 1) {
    const rng = makeRng(seed + t * 7919);
    const samples = collectSamples({ walkM, sigma, peerX, peerY, rng });
    const peer = solvePosition(samples);
    const est = bearingToPeer(samples, peer);
    const last = samples[samples.length - 1];
    const truth = (Math.atan2(peerX - last.px, peerY - last.py) * 180) / Math.PI;
    errs.push(Math.abs(wrap180(est - truth)));
  }
  errs.sort((a, b) => a - b);
  const q = (p) => errs[Math.min(errs.length - 1, Math.floor(p * errs.length))];
  return { median: q(0.5), p90: q(0.9), within20: errs.filter((e) => e <= 20).length / errs.length, trials };
}

function main() {
  console.log(`peer at (${DEFAULT_PEER_X_M}, ${DEFAULT_PEER_Y_M}) m, ${DEFAULT_STEP_M} m steps, 400 trials per cell\n`);
  console.log('| RTT sigma (m) | walk (m) | median bearing err | p90 | within +/-20 deg |');
  console.log('|---|---|---|---|---|');
  for (const sigma of [0.5, 1.0, 2.0]) {
    for (const walkM of [2, 3, 4, 5, 8, 12]) {
      const r = bearingErrorDeg({ walkM, sigma });
      console.log(`| ${sigma.toFixed(1)} | ${walkM} | ${r.median.toFixed(1)} deg | ${r.p90.toFixed(1)} deg | ${(r.within20 * 100).toFixed(0)}% |`);
    }
  }
}

if (process.argv[1] && process.argv[1].endsWith('motion_bearing_sim.mjs')) main();

