#!/usr/bin/env node
/**
 * Monte Carlo for bearing-from-shared-velocity (task 5cfdeabf, VELOCITY-BEARING).
 *
 * This EXTENDS tools/ranging/motion_bearing_sim.mjs (task 25b91a96) rather than replacing it. That sim
 * asks "can a peer's position be fitted from a stream of DISTANCES while I walk?" and its correction
 * digest is the thing to keep in mind here: a straight walk is mirror-symmetric, its solver was
 * silently handed the right side, and once that was fixed the honest answer was "refuse often". This
 * sim asks a different question — "if both phones broadcast their velocity vectors, does the peer's
 * RANGE RATE give a bearing?" — over the regime the product complains about: 1-5 m indoors, where the
 * GPS halo is 20-50 m and RSSI contradicts GPS 60% of the time (3 iPhones, 769 radar_plot events,
 * bearing true in 1.6%). The same discipline carries over: the number that matters is not the median
 * error, it is the fraction that is WRONG AND CONFIDENT — and the fraction that honestly refuses.
 *
 * Two sections:
 *   §FREE  both parties move however they like (the baseline). Tables T1-T9.
 *   §HANDSHAKE  the human lead's cooperative idea: one party is asked to walk a curved path while the
 *          other holds a straight constant-velocity line, negotiated by three small signed control
 *          messages (EXCITE_REQUEST / ACCEPT|DECLINE / EXCITE_DONE). Tables H1-H5. The point being
 *          tested is that pinning one party's velocity makes the nuisance term in
 *          ρ̇(t) = r̂(t)·(v_peer − v_self(t)) vanish, which is supposed to make the pair (peer
 *          velocity, bearing) observable from the asker's arc alone. §HANDSHAKE measures whether it
 *          does, per case × arc × window × range-rate source.
 *
 * Model, per trial:
 *   - two walkers on a 2D plane (x east, y north, metres), piecewise-linear paths at constant speed;
 *   - the finder's real ranges to the peer are sampled at `dt` and corrupted (Gaussian white noise, plus
 *     an optional AR(1) slowly-varying bias for the RSSI case, because indoor RSSI range error is
 *     dominated by a drifting bias over seconds, not by white noise);
 *   - the range rate at each sample comes from a least-squares slope over a centred window
 *     (windowedRangeRate), which is what a receiver would do;
 *   - the peer's velocity is broadcast at `peerDt` on its own timeline, ENCODED to the 12-byte
 *     PEER_VELOCITY frame, corrupted with velocity error, then DECODED and interpolated to the finder's
 *     range-sample instants (peerVelocityAt). Clock offset is applied by looking the sample up at the
 *     wrong instant, since a constant offset is exactly a shifted lookup and no freshness gate can see it;
 *   - both solvers run on the resulting (Δv, ρ̇) pairs; error is measured against the bearing from the
 *     true positions at the reporting instant.
 *
 * Everything is seeded (LCG from motion_bearing_sim.mjs); no wall clock, no Math.random.
 *
 *   node tools/ranging/velocity_bearing_sim.mjs                  # every table in docs/spec/VELOCITY-BEARING.md
 *   node tools/ranging/velocity_bearing_sim.mjs --json            # the same metrics as JSON
 *   node tools/ranging/velocity_bearing_sim.mjs --trials 400 --handshake-trials 120
 */

import { makeRng } from './motion_bearing_sim.mjs';
import {
  VB_CONSTANTS,
  bearingBetween,
  solveFarField,
  solveNearField,
  windowedRangeRate,
  wrap180,
} from '../../core/ranging/velocity_bearing.mjs';
import { decodePeerVelocity, encodePeerVelocity, peerVelocityAt } from '../../core/ranging/velocity_msg.mjs';

const DEG = 180 / Math.PI;
const RAD = Math.PI / 180;
const BASE_SEED = 20260214;

// ---------------------------------------------------------------------------------------------------
// geometry
// ---------------------------------------------------------------------------------------------------

/** Constant-speed walk along `points` = [[x,y], ...]; the walker stops dead at the last point. */
export function makePath(points, speed) {
  const segs = [];
  let acc = 0;
  for (let i = 1; i < points.length; i += 1) {
    const [x0, y0] = points[i - 1];
    const [x1, y1] = points[i];
    const len = Math.sqrt((x1 - x0) * (x1 - x0) + (y1 - y0) * (y1 - y0));
    if (!(len > 0)) continue;
    segs.push({ x0, y0, ux: (x1 - x0) / len, uy: (y1 - y0) / len, len, s0: acc });
    acc += len;
  }
  if (!segs.length) {
    // A stationary party: one point, zero velocity, and it never runs out of time.
    const [x, y] = points[0];
    return { totalLengthM: 0, durationS: Infinity, at: () => ({ x, y, vx: 0, vy: 0 }) };
  }
  const total = acc;
  const last = segs[segs.length - 1];
  return {
    totalLengthM: total,
    durationS: total / speed,
    at(t) {
      const d = speed * t;
      if (d <= 0) return { x: segs[0].x0, y: segs[0].y0, vx: segs[0].ux * speed, vy: segs[0].uy * speed };
      if (d >= total) return { x: last.x0 + last.ux * last.len, y: last.y0 + last.uy * last.len, vx: 0, vy: 0 };
      for (const g of segs) {
        if (d <= g.s0 + g.len) {
          const u = d - g.s0;
          return { x: g.x0 + g.ux * u, y: g.y0 + g.uy * u, vx: g.ux * speed, vy: g.uy * speed };
        }
      }
      return { x: last.x0 + last.ux * last.len, y: last.y0 + last.uy * last.len, vx: 0, vy: 0 };
    },
  };
}

/**
 * Waypoints of a walk that starts on `headingDeg`, turns monotonically by `turnDeg` over `lengthM`, and
 * ends there. turnDeg = 0 is a straight constant-velocity line — exactly what the handshake asks a user
 * to hold — and non-zero is a curved walk (the arc we ask for). `segments` = 24 keeps the chord error
 * under 3 mm for a 35° arc over 12 m.
 */
export function legWaypoints({ headingDeg = 0, turnDeg = 0, lengthM, segments = 24, x0 = 0, y0 = 0 }) {
  const pts = [[x0, y0]];
  const seg = lengthM / segments;
  let x = x0;
  let y = y0;
  for (let i = 1; i <= segments; i += 1) {
    const h = (headingDeg + (turnDeg * i) / segments) * RAD;
    x += seg * Math.sin(h);
    y += seg * Math.cos(h);
    pts.push([x, y]);
  }
  return pts;
}

function offsetPath(points, dx, dy) {
  return points.map(([x, y]) => [x + dx, y + dy]);
}

/**
 * The free-motion scenario library. Every one of these is a thing two people actually do in a venue at
 * 1-5 m. `peerWps` are relative to the peer's own start, which is `startRangeM` at `startBearingDeg`
 * from the finder's start (bearing 0 = north, 90 = east).
 */
export function scenarios() {
  const s = (id, note, finderWps, peerWps, startRangeM, startBearingDeg, extra = {}) => ({
    id,
    note,
    finderWps,
    peerWps,
    startRangeM,
    startBearingDeg,
    finderSpeed: extra.finderSpeed ?? 1.3,
    peerSpeed: extra.peerSpeed ?? 1.3,
  });
  return [
    s('S1_radial_close', 'friend stands still 5 m north, you walk 4 m straight at them', [[0, 0], [0, 4]], [[0, 0]], 5, 0),
    s('S2_abeam_pass', 'friend stands still 3 m east, you walk 8 m north past them', [[0, 0], [0, 8]], [[0, 0]], 5, 90),
    s('S3_turn_L', 'friend stands still, you walk 4 m then turn 90 deg and walk 4 m', [[0, 0], [0, 4], [4, 4]], [[0, 0]], 5, 40),
    s('S4_cowalk_par', 'you and the friend walk north side by side at the same speed', [[0, 0], [0, 8]], [[0, 0], [0, 8]], 3, 90),
    s('S5_crossing', 'you walk north, the friend walks east on a crossing line', [[0, 0], [0, 8]], [[-4, 0], [8, 0]], 6, 90),
    s('S6_peer_walks', 'you stand still, the friend walks east past you', [[0, 0]], [[-4, 0], [8, 0]], 3, 90),
    s('S7_both_still', 'you and the friend both stand still (control: nothing to measure)', [[0, 0]], [[0, 0]], 3, 90),
    s('S8_zigzag', 'friend stands still, you walk 4 m north with a dog-leg half way', [[0, 0], [0, 2], [0.9, 3.8], [0.9, 5.8]], [[0, 0]], 4, 60),
    s('S9_both_turn', 'you both walk north then both turn east, 3 m apart, parallel', [[0, 0], [0, 4], [4, 4]], [[0, 0], [0, 4], [4, 4]], 3, 90),
  ];
}

// ---------------------------------------------------------------------------------------------------
// observation model
// ---------------------------------------------------------------------------------------------------

function ar1(gauss, n, sigma, tauS, dtS) {
  const phi = Math.exp(-dtS / tauS);
  const drive = sigma * Math.sqrt(Math.max(1 - phi * phi, 0));
  const out = new Array(n);
  let b = 0;
  for (let k = 0; k < n; k += 1) {
    b = k === 0 ? sigma * gauss() * 0.5 : phi * b + drive * gauss();
    out[k] = b;
  }
  return out;
}

/**
 * Seeded UNIFORM generator, same LCG constants as motion_bearing_sim.makeRng (1664525 / 1013904223) so both
 * sims shuffle identically, but returning [0,1) instead of a gaussian.
 *
 * The NLOS model below needs Bernoulli and uniform draws. Deriving a uniform from a gaussian would need the
 * normal CDF and would silently bias the epoch lengths, which is the sort of quiet modelling error the rest of
 * this file exists to avoid — so the decision stream is its own generator and the seed is part of the case.
 */
export function makeUniformRng(seed = 12345) {
  let s = seed >>> 0;
  return () => ((s = (1664525 * s + 1013904223) >>> 0) / 4294967296);
}

/**
 * NLOS bias as a JUMP, not a drift (UWB-DIRECTION-ALGO, 563ada23).
 *
 * UWB ranging error indoors is not white: 1-10 cm of zero-mean noise on a clear line of sight, and then a
 * BIAS THE MOMENT THE DIRECT PATH IS BLOCKED. A body in the path lengthens the measured range (the first
 * arrival is a reflection), and it stays lengthened for as long as the blockage lasts. Two properties matter
 * and neither is modelled by the AR(1) drift the RSSI rows use:
 *
 *  - the transition is a STEP, so a bias jump that lands inside a 3-sample slope window produces a fake range
 *    rate of about bias/dt (0.6 m at dt = 0.25 s is 2.4 m/s of range rate, twice a walker's speed), and a
 *    slope fit cannot average a step away however wide it is;
 *  - the sign is always POSITIVE in range: an obstruction can only make the peer look further away.
 *
 * Epochs are drawn from the uniform stream: with probability `prob` an epoch starts, it lasts
 * `minEpochS .. maxEpochS`, and its depth is `biasM × U(0.5, 1.5)` — a body edge is never exactly the nominal
 * occlusion depth. `minEpochS` is the axis that decides whether a receiver could have averaged the epoch
 * away: at 0.5 s an epoch is shorter than or equal to the slope window on both sides of a hop, which is the
 * worst honest case; at 4 s the epoch is longer than the window and only the two hops cost anything.
 *
 * @param {() => number} u uniform stream
 * @param {number} n number of range samples
 * @param {{prob:number, biasM:number, minEpochS:number, maxEpochS:number}} nlos
 * @param {number} dtS sample cadence, seconds
 * @returns {number[]} additive bias per sample, metres, always >= 0
 */
export function nlosEpochs(u, n, { prob, biasM, minEpochS, maxEpochS }, dtS) {
  const out = new Array(n).fill(0);
  if (n <= 0 || !(biasM > 0) || !(prob > 0)) return out;
  const minN = Math.max(1, Math.round(minEpochS / dtS));
  const maxN = Math.max(minN, Math.round(maxEpochS / dtS));
  let k = 0;
  while (k < n) {
    if (u() < prob) {
      const len = minN + Math.floor(u() * (maxN - minN + 1));
      const depth = biasM * (0.5 + u());
      for (let j = k; j < Math.min(n, k + len); j += 1) out[j] = depth;
      k += len;
    } else {
      k += 1 + Math.floor(u() * minN);
    }
  }
  return out;
}

function rotate(vx, vy, deg) {
  const a = deg * RAD;
  const c = Math.cos(a);
  const sn = Math.sin(a);
  return { x: vx * c - vy * sn, y: vx * sn + vy * c };
}

/**
 * The three range-rate sources the product could actually use. `bleRssi` is deliberately pessimistic in
 * the way the field logs are pessimistic: 4 m of white range noise AND a 3 m AR(1) bias with an 8 s
 * correlation time, because indoors the dominant error is a slowly drifting range bias, and a drifting
 * bias is what a slope fit cannot average away.
 */
export const NOISE = Object.freeze({
  perfect: { label: 'perfect', sigmaRangeM: 0, biasM: 0, sigmaVelMps: 0, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  uwb: { label: 'UWB 0.08 m', sigmaRangeM: 0.08, biasM: 0, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  cs: { label: 'BLE-CS 0.15 m', sigmaRangeM: 0.15, biasM: 0, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  rtt: { label: 'Wi-Fi RTT 0.35 m', sigmaRangeM: 0.35, biasM: 0, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  rssi: { label: 'RSSI 4 m white', sigmaRangeM: 4.0, biasM: 0, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  bleRssi: { label: 'BLE RSSI 4 m + AR1 3 m/8 s', sigmaRangeM: 4.0, biasM: 3.0, biasTauS: 8, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
  rssiReal: { label: 'BLE RSSI 4 m + AR1 3 m/8 s', sigmaRangeM: 4.0, biasM: 3.0, biasTauS: 8, sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0, skewMs: 0 },
});

/** Defaults for one trial. `window` is an ODD number of range samples in the slope fit. */
export const DEFAULTS = Object.freeze({
  dtS: 0.25,
  // 3 samples = 0.5 s. This is NOT a free choice: see table T8. A longer centred slope smooths the range
  // rate until the observation is nothing but a distance difference, and the estimator then inherits the
  // distance-only method's mirror ambiguity — measured as a 15-25 deg bias at 1-5 m with two minima
  // straddling the truth. The slope window is a receiver requirement, and 0.5 s at 4 Hz is the floor.
  window: 3,
  peerDtS: 0.25,
  quantMmps: 1,
  ...NOISE.rtt,
});

/** Receiver design used for §HANDSHAKE: 5 Hz ranging, 5-sample (0.8 s) centred slope. */
export const HANDSHAKE_RX = Object.freeze({ dtS: 0.2, window: 3, peerDtS: 0.2, quantMmps: 1 });

/**
 * Build one trial's observation: the (Δv, ρ̇) pairs plus a truth function. Shared by every table.
 *
 * `uniform` is the decision stream for the NLOS model (see nlosEpochs) and is only consulted when
 * `cfg.nlos` is set — so every case that existed before UWB-DIRECTION-ALGO takes exactly the same path
 * through this function and produces exactly the same numbers.
 *
 * @returns {{pairs:object[], truthAt:(t:number)=>number, durationS:number, dvRms:number, nlosRate:number}}
 */
export function buildObservation(scn, cfg, gauss, uniform = null) {
  const c = { ...DEFAULTS, ...cfg };
  const finder = makePath(scn.finderWps, scn.finderSpeed);
  const peerStart = {
    x: scn.startRangeM * Math.sin(scn.startBearingDeg * RAD),
    y: scn.startRangeM * Math.cos(scn.startBearingDeg * RAD),
  };
  const peer = makePath(offsetPath(scn.peerWps, peerStart.x, peerStart.y), scn.peerSpeed);

  // Both parties must actually be walking for the samples to be comparable: the shorter walk bounds the
  // window, and a party that stops mid-window would put a regime change inside one slope fit.
  const duration = Math.min(Math.max(Math.min(finder.durationS, peer.durationS), 1.0), 12);
  const n = Math.floor(duration / c.dtS) + 1;

  const track = [];
  for (let k = 0; k < n; k += 1) {
    const t = k * c.dtS;
    const f = finder.at(t);
    const p = peer.at(t);
    track.push({ t, f, p, trueRange: Math.sqrt((p.x - f.x) ** 2 + (p.y - f.y) ** 2) });
  }
  const bias = c.biasM > 0 ? ar1(gauss, n, c.biasM, c.biasTauS ?? 8, c.dtS) : new Array(n).fill(0);
  const jump = c.nlos ? nlosEpochs(uniform ?? makeUniformRng(c.nlos.seed ?? 1), n, c.nlos, c.dtS) : null;
  const nlosRate = jump ? jump.filter((b) => b > 0).length / Math.max(n, 1) : 0;
  const ranges = track.map((r, k) => ({
    t: r.t,
    rho: Math.max(0.05, r.trueRange + c.sigmaRangeM * gauss() + bias[k] + (jump ? jump[k] : 0)),
  }));

  // The peer's own velocity broadcast: on the peer's timeline, through the real 12-byte codec.
  const frames = [];
  const peerBias = c.headingBiasDeg * gauss();
  const finderBias = c.headingBiasDeg * gauss();
  for (let j = 0; j * c.peerDtS <= duration + c.peerDtS; j += 1) {
    const t = j * c.peerDtS;
    const p = peer.at(t);
    const rot = rotate(p.vx * (1 + c.scaleErr), p.vy * (1 + c.scaleErr), peerBias);
    const noisy = { x: rot.x + c.sigmaVelMps * gauss(), y: rot.y + c.sigmaVelMps * gauss() };
    frames.push(decodePeerVelocity(encodePeerVelocity({
      tMs: Math.round(t * 1000),
      vxMmps: Math.round(noisy.x * 1000),
      vyMmps: Math.round(noisy.y * 1000),
      sigmaMmps: Math.round(c.sigmaVelMps * 1000),
      seq: j & 0xff,
      valid: true,
      northReferenced: true,
    })));
  }
  if (c.quantMmps > 1) {
    for (const f of frames) {
      f.vxMmps = Math.round(f.vxMmps / c.quantMmps) * c.quantMmps;
      f.vyMmps = Math.round(f.vyMmps / c.quantMmps) * c.quantMmps;
      f.vx = f.vxMmps / 1000;
      f.vy = f.vyMmps / 1000;
    }
  }

  const half = (c.window - 1) / 2;
  const pairs = [];
  let dvSq = 0;
  for (let k = half; k < n - half; k += 1) {
    const rhoDot = windowedRangeRate(ranges, k, c.window);
    if (!Number.isFinite(rhoDot)) continue;
    const t = track[k].t;
    const found = peerVelocityAt(frames, Math.round((t - c.skewMs / 1000) * 1000), { maxAgeMs: 1000, maxGapMs: 1000 });
    if (found.verdict !== 'ok') continue;
    const f = finder.at(t);
    const selfRot = rotate(f.vx * (1 + c.scaleErr), f.vy * (1 + c.scaleErr), finderBias);
    const selfVel = { x: selfRot.x + c.sigmaVelMps * gauss(), y: selfRot.y + c.sigmaVelMps * gauss() };
    const dx = found.x - selfVel.x;
    const dy = found.y - selfVel.y;
    dvSq += dx * dx + dy * dy;
    // What the receiver can DECLARE about Δv: the peer's own sigma byte and the finder's local estimate,
    // in quadrature, plus the quantisation step. Heading bias and step-length scale error are deliberately
    // NOT in here — they are undeclared systematic errors, and the whole point of table T3 is that they are
    // what a confident arrow is made of.
    const sigmaPeer = (found.sigmaMmps || 0) / 1000;
    const sigmaDv = Math.sqrt(c.sigmaVelMps * c.sigmaVelMps + sigmaPeer * sigmaPeer + (c.quantMmps / 1000) ** 2 / 12);
    // `vSelf*` / `vPeer*` are what let the promoted entry point (recoverBearing) name the two "nobody moved"
    // refusals instead of collapsing them into motion_too_small. The two solvers never read them, so carrying
    // them cannot move a number: the refusal SET is identical, only the reason is more specific.
    pairs.push({
      t,
      px: track[k].f.x,
      py: track[k].f.y,
      rho: ranges[k].rho,
      dx,
      dy,
      rhoDot,
      sigmaDv,
      vSelfX: selfVel.x,
      vSelfY: selfVel.y,
      vPeerX: found.x,
      vPeerY: found.y,
    });
  }

  const truthAt = (t) => {
    const f = finder.at(t);
    const p = peer.at(t);
    return bearingBetween({ x: f.x, y: f.y }, { x: p.x, y: p.y });
  };
  return { pairs, truthAt, durationS: duration, dvRms: pairs.length ? Math.sqrt(dvSq / pairs.length) : 0, nlosRate };
}

/**
 * The instant an estimate over `pairs` actually refers to: the middle of the window it used.
 *
 * solveNearField fits the bearing at the MIDDLE sample of its window and solveFarField returns the window
 * average, so both refer to the middle. Truth is taken there: that is estimator error, not arrow age.
 *
 * The age is a separate and real requirement. A 1.5 s slope window reported at its newest sample is 0.75 s
 * old, and two people converging at 1.8 m/s of tangential motion change bearing by ~26 deg/s at 4 m, so an
 * arrow that carries no timestamp is wrong by ~20 deg out of the box. §5.3 of the spec makes that a wire
 * requirement (the sample time is in the packet) rather than a metric.
 */
export function refTime(pairs) {
  if (!pairs.length) return 0;
  return pairs[(pairs.length - 1) >> 1].t;
}

/** One trial, evaluated over the whole walk. */
export function oneTrial(scn, cfg, gauss) {
  const obs = buildObservation(scn, cfg, gauss);
  const ref = refTime(obs.pairs);
  return {
    truthBearingDeg: obs.truthAt(ref),
    nPairs: obs.pairs.length,
    dvRms: obs.dvRms,
    far: solveFarField(obs.pairs),
    near: solveNearField(obs.pairs),
  };
}

// ---------------------------------------------------------------------------------------------------
// metrics
// ---------------------------------------------------------------------------------------------------

function quantile(sorted, p) {
  if (!sorted.length) return NaN;
  return sorted[Math.min(sorted.length - 1, Math.floor(p * sorted.length))];
}

/**
 * `refused` is the honest failure. `wrongConfident` is the dishonest one: verdict 'ok', error > 60 deg,
 * and the solver's own reported 1-sigma inside the gate — an arrow that lies with a straight face.
 */
export function summarise(getResult, trials) {
  const errs = [];
  let refused = 0;
  let resolved = 0;
  let within10 = 0;
  let within20 = 0;
  let wrongConfident = 0;
  for (const r of trials) {
    const s = getResult(r);
    if (!s || s.verdict !== 'ok') {
      refused += 1;
      continue;
    }
    resolved += 1;
    const e = Math.abs(wrap180(s.bearingDeg - r.truthBearingDeg));
    errs.push(e);
    if (e <= 10) within10 += 1;
    if (e <= 20) within20 += 1;
    if (e > 60 && s.sigmaDeg != null && s.sigmaDeg <= VB_CONSTANTS.maxSigmaDeg) wrongConfident += 1;
  }
  errs.sort((a, b) => a - b);
  const rate = (k) => (trials.length ? k / trials.length : NaN);
  return {
    trials: trials.length,
    refused: rate(refused),
    resolved: rate(resolved),
    within10: resolved ? within10 / resolved : NaN,
    within20: resolved ? within20 / resolved : NaN,
    wrongConfident: resolved ? wrongConfident / resolved : NaN,
    wrongConfidentAll: rate(wrongConfident),
    medianDeg: quantile(errs, 0.5),
    p90Deg: quantile(errs, 0.9),
  };
}

function monteCarlo(scn, cfg, trials, seed = BASE_SEED) {
  const out = [];
  for (let i = 0; i < trials; i += 1) {
    out.push(oneTrial(scn, cfg, makeRng(seed + i * 7919 + scn.id.length * 131)));
  }
  return out;
}

/** Theory for the far-field solver: σ_θ ≈ σ_ρ̇ / (σ_Δv · sqrt(N/2)). */
export function theoryFarField({ sigmaRangeM, window, dtS, dvRms, nPairs }) {
  const sigmaRhoDot = sigmaRangeM * Math.sqrt(12 / (window * (window * window - 1))) / dtS;
  const rad = sigmaRhoDot / (Math.max(dvRms, 1e-9) * Math.sqrt(Math.max(nPairs, 1) / 2));
  return { sigmaRhoDot, sigmaDeg: rad * DEG };
}

const pct = (v) => (Number.isFinite(v) ? `${(v * 100).toFixed(0)}%` : '-');
const deg = (v) => (Number.isFinite(v) ? v.toFixed(1) : '-');
const secs = (v) => (Number.isFinite(v) ? v.toFixed(1) : '-');

// ---------------------------------------------------------------------------------------------------
// §HANDSHAKE
// ---------------------------------------------------------------------------------------------------

/**
 * The cooperative-handshake cases.
 *   A  both parties move freely (each turns by `freeTurnDeg` over the window) — the baseline
 *   B  the asker arcs by `arcDeg`, the peer moves freely (`freeTurnDeg`)
 *   C  the asker arcs by `arcDeg`, the peer holds a STRAIGHT constant-velocity line (the proposal)
 *   D  the peer arcs by `arcDeg`, the asker holds a straight constant-velocity line (mirror of C)
 */
export const HAND_CASES = Object.freeze([
  { key: 'A_free_free', label: 'A both free', arcApplies: false },
  { key: 'B_arc_peer_free', label: 'B asker arcs, peer free', arcApplies: true },
  { key: 'C_arc_peer_line', label: 'C asker arcs, peer on a line', arcApplies: true },
  { key: 'D_line_peer_arc', label: 'D peer arcs, asker on a line', arcApplies: true },
]);

/** Assumption for "moving freely": each party changes heading by this much across the window. */
export const FREE_TURN_DEG = 25;
export const HANDSHAKE_SPEED = 1.4;
export const HANDSHAKE_RANGE_M = 3;
/**
 * The peer's heading when asked to walk a line. It must not be parallel to the asker's: two people walking
 * side by side at the same speed have Δv ≈ 0 and NO method can recover a bearing from that (it is the same
 * degeneracy as table T1's `S4_cowalk_par`). 90 deg gives the usual crossing geometry.
 */
export const HANDSHAKE_PEER_HEADING_DEG = 90;

/**
 * @param {string} kase one of HAND_CASES[].key
 * @param {number} arcDeg arc the asked-for party walks, descending to 0 for case A
 * @param {number} windowS duration of the manoeuvre, seconds
 * @param {{signAsker?:number, signPeer?:number}} [dirs] turn directions, drawn per trial when omitted
 */
export function handshakeScenario({
  kase,
  arcDeg,
  windowS,
  signAsker = 1,
  signPeer = 1,
  rangeM = HANDSHAKE_RANGE_M,
  bearingDeg = 45,
  peerHeadingDeg = 90,
}) {
  const runLength = HANDSHAKE_SPEED * windowS; // the walk lasts exactly the window we asked for
  let finderTurn;
  if (kase === 'B_arc_peer_free' || kase === 'C_arc_peer_line') finderTurn = signAsker * arcDeg;
  else if (kase === 'A_free_free') finderTurn = signAsker * FREE_TURN_DEG;
  else finderTurn = 0; // D: the asker holds the line

  let peerTurn;
  if (kase === 'C_arc_peer_line') peerTurn = 0; // the handshake's whole promise: a straight constant velocity
  else if (kase === 'D_line_peer_arc') peerTurn = signPeer * arcDeg;
  else peerTurn = signPeer * FREE_TURN_DEG; // A and B: free motion

  return {
    id: `${kase}|arc${kase === 'A_free_free' ? '-' : arcDeg}|win${windowS}`,
    note: `${kase} arc ${kase === 'A_free_free' ? '-' : `${arcDeg} deg`} window ${windowS} s`,
    finderWps: legWaypoints({ headingDeg: 0, turnDeg: finderTurn, lengthM: runLength }),
    peerWps: legWaypoints({ headingDeg: peerHeadingDeg, turnDeg: peerTurn, lengthM: runLength }),
    startRangeM: rangeM,
    startBearingDeg: bearingDeg,
    finderSpeed: HANDSHAKE_SPEED,
    peerSpeed: HANDSHAKE_SPEED,
  };
}

/**
 * One handshake trial. The estimator is re-run on growing PREFIXES of the manoeuvre, which is what a
 * live phone does, so we get a real time-to-lock instead of one number at the end.
 *
 * @returns {{lockFar:number|null, lockNear:number|null, errFar:number|null, errNear:number|null,
 *            okFar:boolean, okNear:boolean, wrongFar:boolean, wrongNear:boolean, nPairs:number}}
 *          lock* = seconds from the start of the manoeuvre to the first arrow within 20 deg.
 */
export function handshakeTrial(scn, cfg, gauss) {
  const obs = buildObservation(scn, cfg, gauss);
  const pairs = obs.pairs;
  const out = {
    lockFar: null, lockNear: null, errFar: null, errNear: null,
    okFar: false, okNear: false, wrongFar: false, wrongNear: false,
    sigmaFar: null, sigmaNear: null, nPairs: pairs.length,
  };
  if (pairs.length < VB_CONSTANTS.minPairs) return out;
  const stride = Math.max(1, Math.ceil((pairs.length - VB_CONSTANTS.minPairs + 1) / 10));
  const ends = [];
  for (let i = VB_CONSTANTS.minPairs; i <= pairs.length; i += stride) ends.push(i);
  if (ends[ends.length - 1] !== pairs.length) ends.push(pairs.length);

  for (const end of ends) {
    const sub = pairs.slice(0, end);
    const tEnd = sub[sub.length - 1].t;
    const truth = obs.truthAt(refTime(sub));
    if (out.lockFar == null) {
      const far = solveFarField(sub);
      if (far.verdict === 'ok' && Math.abs(wrap180(far.bearingDeg - truth)) <= 20) out.lockFar = tEnd;
    }
    if (out.lockNear == null) {
      const near = solveNearField(sub);
      if (near.verdict === 'ok' && Math.abs(wrap180(near.bearingDeg - truth)) <= 20) out.lockNear = tEnd;
    }
  }

  const truth = obs.truthAt(refTime(pairs));
  const far = solveFarField(pairs);
  const near = solveNearField(pairs);
  out.okFar = far.verdict === 'ok';
  out.okNear = near.verdict === 'ok';
  if (out.okFar) {
    out.errFar = Math.abs(wrap180(far.bearingDeg - truth));
    out.sigmaFar = far.sigmaDeg;
    out.wrongFar = out.errFar > 60 && far.sigmaDeg <= VB_CONSTANTS.maxSigmaDeg;
  }
  if (out.okNear) {
    out.errNear = Math.abs(wrap180(near.bearingDeg - truth));
    out.sigmaNear = near.sigmaDeg;
    out.wrongNear = out.errNear > 60 && near.sigmaDeg <= VB_CONSTANTS.maxSigmaDeg;
  }
  return out;
}

function handshakeMC({ kase, arcDeg, windowS }, cfg, trials) {
  const out = [];
  for (let i = 0; i < trials; i += 1) {
    const gauss = makeRng(BASE_SEED + i * 7919 + kase.length * 131 + windowS * 17 + (arcDeg + 1) * 29);
    const signAsker = gauss() > 0 ? 1 : -1;
    const signPeer = gauss() > 0 ? 1 : -1;
    out.push(handshakeTrial(handshakeScenario({ kase, arcDeg, windowS, signAsker, signPeer }), cfg, gauss));
  }
  return out;
}

function handshakeSummary(trials) {
  const farErrs = [];
  const nearErrs = [];
  let lockFar = 0;
  let lockNear = 0;
  let okFar = 0;
  let okNear = 0;
  let wrongFar = 0;
  let wrongNear = 0;
  const lockFarT = [];
  const lockNearT = [];
  for (const t of trials) {
    if (t.lockFar != null) { lockFar += 1; lockFarT.push(t.lockFar); }
    if (t.lockNear != null) { lockNear += 1; lockNearT.push(t.lockNear); }
    if (t.okFar) { okFar += 1; farErrs.push(t.errFar); if (t.wrongFar) wrongFar += 1; }
    if (t.okNear) { okNear += 1; nearErrs.push(t.errNear); if (t.wrongNear) wrongNear += 1; }
  }
  farErrs.sort((a, b) => a - b);
  nearErrs.sort((a, b) => a - b);
  lockFarT.sort((a, b) => a - b);
  lockNearT.sort((a, b) => a - b);
  const n = trials.length;
  return {
    trials: n,
    far: {
      lock: lockFar / n,
      lockT: quantile(lockFarT, 0.5),
      medianDeg: quantile(farErrs, 0.5),
      p90Deg: quantile(farErrs, 0.9),
      refuseEnd: 1 - okFar / n,
      wrongConfident: okFar ? wrongFar / okFar : NaN,
    },
    near: {
      lock: lockNear / n,
      lockT: quantile(lockNearT, 0.5),
      medianDeg: quantile(nearErrs, 0.5),
      p90Deg: quantile(nearErrs, 0.9),
      refuseEnd: 1 - okNear / n,
      wrongConfident: okNear ? wrongNear / okNear : NaN,
    },
  };
}

const ARCS = [10, 20, 35];
const WINDOWS = [2, 4, 8];

function tableHandshakeGrid(noiseKey, trials) {
  const cfg = { ...HANDSHAKE_RX, ...NOISE[noiseKey] };
  const rows = [];
  for (const cse of HAND_CASES) {
    for (const windowS of WINDOWS) {
      const arcs = cse.arcApplies ? ARCS : [0];
      for (const arcDeg of arcs) {
        rows.push({
          case: cse.key,
          label: cse.label,
          arcDeg: cse.arcApplies ? arcDeg : null,
          windowS,
          ...handshakeSummary(handshakeMC({ kase: cse.key, arcDeg, windowS }, cfg, trials)),
        });
      }
    }
  }
  return rows;
}

function tableArcSweep(noiseKey, trials) {
  const cfg = { ...HANDSHAKE_RX, ...NOISE[noiseKey] };
  const rows = [];
  for (const arcDeg of [0, 5, 10, 15, 20, 25, 30, 35, 40, 45]) {
    rows.push({
      noiseKey,
      arcDeg,
      C: handshakeSummary(handshakeMC({ kase: 'C_arc_peer_line', arcDeg, windowS: 4 }, cfg, trials)),
      D: handshakeSummary(handshakeMC({ kase: 'D_line_peer_arc', arcDeg, windowS: 4 }, cfg, trials)),
    });
  }
  return rows;
}

// ---------------------------------------------------------------------------------------------------
// §FREE tables
// ---------------------------------------------------------------------------------------------------

function tableT1(trials) {
  const rows = [];
  for (const scn of scenarios()) {
    const t = monteCarlo(scn, NOISE.cs, trials);
    rows.push({
      id: scn.id,
      note: scn.note,
      far: summarise((r) => r.far, t),
      near: summarise((r) => r.near, t),
      nPairs: t[0].nPairs,
      dvRms: t.reduce((a, r) => a + r.dvRms, 0) / t.length,
    });
  }
  return rows;
}

function tableT2(trials) {
  const rows = [];
  for (const scnId of ['S5_crossing', 'S3_turn_L', 'S8_zigzag']) {
    const scn = scenarios().find((s) => s.id === scnId);
    for (const key of ['perfect', 'cs', 'rtt', 'rssi', 'bleRssi']) {
      const cfg = NOISE[key];
      const t = monteCarlo(scn, cfg, trials);
      const th = theoryFarField({ sigmaRangeM: cfg.sigmaRangeM, window: DEFAULTS.window, dtS: DEFAULTS.dtS, dvRms: t[0].dvRms, nPairs: t[0].nPairs });
      rows.push({ scnId, key, label: cfg.label, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t), theory: th.sigmaDeg });
    }
  }
  return rows;
}

function tableT3(trials) {
  const rows = [];
  const scn = scenarios().find((s) => s.id === 'S3_turn_L');
  const cfgs = [
    { key: 'perfect', sigmaVelMps: 0, headingBiasDeg: 0, scaleErr: 0 },
    { key: 'pdr 0.08 m/s', sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0 },
    { key: 'pdr 0.25 m/s', sigmaVelMps: 0.25, headingBiasDeg: 0, scaleErr: 0 },
    { key: 'gps-indoor 0.50 m/s', sigmaVelMps: 0.5, headingBiasDeg: 0, scaleErr: 0 },
    { key: 'pdr + 5% scale', sigmaVelMps: 0.08, headingBiasDeg: 0, scaleErr: 0.05 },
    { key: 'pdr + 10 deg heading bias', sigmaVelMps: 0.08, headingBiasDeg: 10, scaleErr: 0 },
    { key: 'pdr + 25 deg heading bias', sigmaVelMps: 0.08, headingBiasDeg: 25, scaleErr: 0 },
  ];
  for (const v of cfgs) {
    const t = monteCarlo(scn, { ...NOISE.cs, ...v, label: v.key }, trials);
    rows.push({ key: v.key, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t) });
  }
  return rows;
}

function tableT4(trials) {
  const rows = [];
  for (const scnId of ['S3_turn_L', 'S9_both_turn', 'S5_crossing']) {
    const scn = scenarios().find((s) => s.id === scnId);
    for (const skewMs of [0, 20, 50, 100, 250, 500, 1000]) {
      const t = monteCarlo(scn, { ...NOISE.cs, skewMs }, trials);
      rows.push({ scnId, skewMs, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t) });
    }
  }
  return rows;
}

function tableT5(trials) {
  const rows = [];
  for (const key of ['perfect', 'uwb', 'rtt', 'rssi', 'bleRssi']) {
    for (const rangeM of [1, 2, 3, 5, 10, 20]) {
      const scn = { ...scenarios().find((s) => s.id === 'S2_abeam_pass'), id: `S2@${rangeM}m`, startRangeM: rangeM };
      const t = monteCarlo(scn, NOISE[key], trials);
      rows.push({ key, label: NOISE[key].label, rangeM, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t) });
    }
  }
  return rows;
}

function tableT6(trials) {
  const rows = [];
  const scn = scenarios().find((s) => s.id === 'S5_crossing');
  for (const quantMmps of [1, 5, 10, 25, 50, 100, 250]) {
    const t = monteCarlo(scn, { ...NOISE.rtt, quantMmps }, trials);
    rows.push({ quantMmps, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t) });
  }
  return rows;
}

function tableT7(trials) {
  const rows = [];
  // S3 (an L-shaped walk) rather than S5 (a constant-velocity crossing): S5's cost surface has two minima
  // 45 deg apart, so its error distribution is a coin flip between "right" and "the twin" and a median over
  // it measures the coin, not the noise. That bimodality is itself reported in T2 and in §5.2.
  const scn = scenarios().find((s) => s.id === 'S3_turn_L');
  for (const sigma of [0, 0.1, 0.2, 0.35, 0.5, 0.75, 1.0, 1.5, 2.0, 3.0, 4.0]) {
    const t = monteCarlo(scn, { ...NOISE.cs, sigmaRangeM: sigma, sigmaVelMps: 0 }, trials);
    const th = theoryFarField({ sigmaRangeM: sigma, window: DEFAULTS.window, dtS: DEFAULTS.dtS, dvRms: t[0].dvRms, nPairs: t[0].nPairs });
    rows.push({ sigma, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t), theory: th.sigmaDeg });
  }
  return rows;
}

function tableWindow(trials) {
  const rows = [];
  const scn = scenarios().find((s) => s.id === 'S5_crossing');
  for (const window of [3, 5, 7, 9, 13]) {
    for (const dtS of [0.25, 1.0]) {
      const t = monteCarlo(scn, { ...NOISE.rtt, window, dtS }, trials);
      rows.push({ window, dtS, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t), nPairs: t[0].nPairs });
    }
  }
  return rows;
}

function tableSector(trials) {
  const rows = [];
  const base = scenarios().find((s) => s.id === 'S8_zigzag');
  for (let b = 0; b < 360; b += 15) {
    const scn = { ...base, id: `sector${b}`, startBearingDeg: b };
    const t = monteCarlo(scn, NOISE.cs, trials);
    rows.push({ bearing: b, far: summarise((r) => r.far, t), near: summarise((r) => r.near, t) });
  }
  return rows;
}

// ---------------------------------------------------------------------------------------------------
// report
// ---------------------------------------------------------------------------------------------------

function head(title, note) {
  console.log(`\n### ${title}\n`);
  if (note) console.log(`${note}\n`);
}

function printHandshakeGrid(rows, noiseLabel) {
  console.log(`\n#### handshake grid — ${noiseLabel}\n`);
  console.log('`lock%` = arrow within 20 deg appeared at some point during the window; `t_lock` = median seconds to it;');
  console.log('`med/p90` = error at the END of the window among those that resolved then; `refuse@end` = still refusing');
  console.log('when the window closes (the honest "distance only" answer); `wrong+conf` = arrow drawn, > 60 deg off, sigma in gate.\n');
  console.log('| case | arc° | win s | far lock% | far t_lock s | far med° | far refuse@end | far wrong+conf | near lock% | near t_lock s | near med° | near p90° | near refuse@end | near wrong+conf |');
  console.log('|---|---|---|---|---|---|---|---|---|---|---|---|---|---|');
  for (const r of rows) {
    console.log(`| ${r.label} | ${r.arcDeg == null ? '—' : r.arcDeg} | ${r.windowS} | ${pct(r.far.lock)} | ${secs(r.far.lockT)} | ${deg(r.far.medianDeg)} | ${pct(r.far.refuseEnd)} | ${pct(r.far.wrongConfident)} | ${pct(r.near.lock)} | ${secs(r.near.lockT)} | ${deg(r.near.medianDeg)} | ${deg(r.near.p90Deg)} | ${pct(r.near.refuseEnd)} | ${pct(r.near.wrongConfident)} |`);
  }
}

function main() {
  const argOf = (name, dflt) => {
    const i = process.argv.indexOf(name);
    return i > 0 ? Number(process.argv[i + 1]) : dflt;
  };
  const trials = argOf('--trials', 200);
  const hsTrials = argOf('--handshake-trials', 60);
  const json = process.argv.includes('--json');
  const only = argOf('--only', 0);
  const t0 = Date.now();

  const tables = {};
  if (!only || only === 1) {
    tables.T1 = tableT1(trials);
    tables.T2 = tableT2(trials);
    tables.T3 = tableT3(trials);
    tables.T4 = tableT4(trials);
    tables.T5 = tableT5(trials);
    tables.T6 = tableT6(trials);
    tables.T7 = tableT7(trials);
    tables.window = tableWindow(trials);
    tables.sector = tableSector(trials);
  }
  if (!only || only === 2) {
    tables.H = {};
    for (const key of ['uwb', 'rtt', 'bleRssi']) tables.H[key] = tableHandshakeGrid(key, hsTrials);
    tables.arcSweep = {};
    for (const key of ['uwb', 'rtt', 'bleRssi']) tables.arcSweep[key] = tableArcSweep(key, hsTrials);
  }

  const elapsedS = (Date.now() - t0) / 1000;

  if (json) {
    console.log(JSON.stringify({ trials, hsTrials, constants: VB_CONSTANTS, freeTurnDeg: FREE_TURN_DEG, tables }, null, 2));
    return;
  }

  console.log(`velocity-bearing sim: ${trials} trials/cell (§FREE), ${hsTrials} trials/cell (§HANDSHAKE), seed ${BASE_SEED}`);
  console.log(`§FREE receiver: ${DEFAULTS.dtS} s cadence, ${DEFAULTS.window}-sample centred slope. ` +
    `§HANDSHAKE receiver: ${HANDSHAKE_RX.dtS} s cadence, ${HANDSHAKE_RX.window}-sample slope.`);
  console.log(`gates: minPairs=${VB_CONSTANTS.minPairs} minDiversity=${VB_CONSTANTS.minDiversity} ` +
    `minConcentration=${VB_CONSTANTS.minConcentration} maxSigmaDeg=${VB_CONSTANTS.maxSigmaDeg}`);
  console.log('\n"refused" = no arrow. "wrong+confident" = arrow drawn, error > 60 deg, and the solver\'s own');
  console.log('1-sigma inside the gate. That last column is the one that reaches a user as a lie.');

    if (tables.T1) {
  head('T1  which indoor walks carry a bearing at all', 'BLE-CS ranging, PDR velocity, no clock offset. "resolved%" is coverage; within20 / wrong+confident are conditional on resolving.');
    console.log('| scenario | what it is | pairs | \\|Δv\\| rms m/s | far resolved | far within20 | far wrong+conf | near resolved | near within20 | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.T1) {
      console.log(`| \`${r.id}\` | ${r.note} | ${r.nPairs} | ${r.dvRms.toFixed(2)} | ${pct(r.far.resolved)} | ${pct(r.far.within20)} | ${pct(r.far.wrongConfident)} | ${pct(r.near.resolved)} | ${pct(r.near.within20)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

    if (tables.T2) {
  head('T2  what the range rate has to be measured with', 'PDR velocity. `theory` = σ_ρ̇/(σ_Δv·sqrt(N/2)), the far-field floor. NOTE `within20` is conditional on resolving, so it must be read next to the resolve% — the RSSI rows resolve 10-15% of the time and their "100% within20" is survivorship, not skill.');
    console.log('| scenario | ranging | far resolved | far median° | far within20 | far wrong+conf | far floor° | near resolved | near median° | near within20 | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.T2) {
      console.log(`| \`${r.scnId}\` | ${r.label} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.far.wrongConfident)} | ${deg(r.theory)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

    if (tables.T3) {
  head('T3  how good the shared velocity has to be', '`S3_turn_L`, BLE-CS ranging. Heading bias is a per-trial constant rotation of one phone\'s velocity — the shape a compass/gyro bias actually has, not the shape white noise has.');
    console.log('| velocity source | far resolved | far median° | far within20 | far wrong+conf | near resolved | near median° | near within20 | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.T3) {
      console.log(`| ${r.key} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.far.wrongConfident)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

    if (tables.T4) {
  head('T4  clock offset between the two phones', 'The receiver interpolates the peer velocity to its own range-sample instants. A constant offset τ makes every lookup τ early, so Δv carries a·τ. Nothing about the packet looks stale.');
    console.log('| scenario | offset τ ms | far resolved | far median° | far within20 | far wrong+conf | near resolved | near median° | near within20 | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.T4) {
      console.log(`| \`${r.scnId}\` | ${r.skewMs} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.far.wrongConfident)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

    if (tables.T5) {
  head('T5  near field vs far field: does the constant-r̂ assumption survive 1-5 m', 'S2 (friend stands still, you walk 8 m north past them) moved out to 20 m. The only thing changing along a row block is how far away the friend is.');
    console.log('| ranging | peer range m | far resolved | far median° | far within20 | near resolved | near median° | near within20 |');
    console.log('|---|---|---|---|---|---|---|---|');
    for (const r of tables.T5) {
      console.log(`| ${r.label} | ${r.rangeM} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} |`);
    }
  }

    if (tables.T6) {
  head('T6  velocity quantisation vs the wire field width', 'S5 crossing, RTT ranging, perfect velocity. `quant` is the resolution of the velocity field; the proposed frame carries mm/s.');
    console.log('| quant mm/s | far resolved | far median° | far within20 | near resolved | near median° | near within20 |');
    console.log('|---|---|---|---|---|---|---|');
    for (const r of tables.T6) {
      console.log(`| ${r.quantMmps} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} |`);
    }
  }

    if (tables.T7) {
  head('T7  the master curve: bearing error vs range noise', 'S3 (L-shaped walk), perfect velocity, so only the range rate is noisy. `theory` is the far-field floor σ_ρ̇/(σ_Δv·sqrt(N/2)); the near-field solver also uses the ranges, so it should beat that floor.');
    console.log('| σ_ρ m | far resolved | far median° | far p90° | far wrong+conf | far floor° | near resolved | near median° | near p90° | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.T7) {
      console.log(`| ${r.sigma.toFixed(2)} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${deg(r.far.p90Deg)} | ${pct(r.far.wrongConfident)} | ${deg(r.theory)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${deg(r.near.p90Deg)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

    if (tables.window) {
  head('T8  receiver design: slope window vs cadence', 'S5 crossing, RTT ranging. Longer windows make each slope quieter but leave fewer of them; 1 s is what a background BLE scan gives you.');
    console.log('| window samples | cadence s | pairs | far resolved | far median° | far within20 | near resolved | near median° | near within20 |');
    console.log('|---|---|---|---|---|---|---|---|---|');
    for (const r of tables.window) {
      console.log(`| ${r.window} | ${r.dtS} | ${r.nPairs} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.within20)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.within20)} |`);
    }
  }

    if (tables.sector) {
  head('T9  where around the compass does it work', 'Friend stands at 4 m on the given bearing; you walk the S8 dog-leg. A usable arrow has to work at every bearing, not only the ones that agree with the walk.');
    console.log('| true bearing | far resolved | far median° | far wrong+conf | near resolved | near median° | near wrong+conf |');
    console.log('|---|---|---|---|---|---|---|');
    for (const r of tables.sector) {
      console.log(`| ${r.bearing} | ${pct(r.far.resolved)} | ${deg(r.far.medianDeg)} | ${pct(r.far.wrongConfident)} | ${pct(r.near.resolved)} | ${deg(r.near.medianDeg)} | ${pct(r.near.wrongConfident)} |`);
    }
  }

  if (tables.H) {
    console.log('\n---\n');
    console.log(`§HANDSHAKE: free motion is modelled as each party changing heading by ${FREE_TURN_DEG} deg across the window;`);
    console.log(`both parties walk at ${HANDSHAKE_SPEED} m/s, the peer starts ${HANDSHAKE_RANGE_M} m away on bearing 45 deg,`);
    console.log(`the peer's line is on heading ${HANDSHAKE_PEER_HEADING_DEG} deg, turn direction is drawn per trial.`);
    for (const [key, rows] of Object.entries(tables.H)) printHandshakeGrid(rows, NOISE[key].label);

    head('H4  smallest honest arc', 'Case C (asker arcs, peer pinned to a line) and case D (the mirror), 4 s window, arc swept 0-45 deg. This is the table that decides what we ask a festival-goer to walk.');
    for (const [key, rows] of Object.entries(tables.arcSweep)) {
      console.log(`\n**${NOISE[key].label}**\n`);
      console.log('| arc° | C far lock% | C far med° | C far refuse@end | C near lock% | C near med° | C near refuse@end | D far lock% | D far med° | D near lock% | D near med° |');
      console.log('|---|---|---|---|---|---|---|---|---|---|---|');
      for (const r of rows) {
        console.log(`| ${r.arcDeg} | ${pct(r.C.far.lock)} | ${deg(r.C.far.medianDeg)} | ${pct(r.C.far.refuseEnd)} | ${pct(r.C.near.lock)} | ${deg(r.C.near.medianDeg)} | ${pct(r.C.near.refuseEnd)} | ${pct(r.D.far.lock)} | ${deg(r.D.far.medianDeg)} | ${pct(r.D.near.lock)} | ${deg(r.D.near.medianDeg)} |`);
      }
    }
  }

  console.log(`\n(${elapsedS}s)`);
}

if (process.argv[1] && process.argv[1].endsWith('velocity_bearing_sim.mjs')) main();
