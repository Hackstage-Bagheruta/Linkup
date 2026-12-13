#!/usr/bin/env node
/**
 * UWB bearing error budget (measurement contribution to bus task 194edba9).
 *
 * The observation to explain: "distance works well, direction is sometimes off". Distance error and bearing
 * error are produced by different mechanisms, so a source that leaves the range honest can still swing the
 * arrow. This file prices each mechanism in DEGREES OF BEARING, one source at a time, against the code that
 * actually ships.
 *
 * The two code paths it models, verbatim from the tree:
 *
 *   RadarUWBCoordinator.directionSource      worldBearing = normalize(deviceHeadingDegrees + relativeAzimuth)
 *   RadarUWBCoordinator.relativeAzimuthDegrees   right = x, forward = cos(pitch)·y − sin(pitch)·z
 *   FindCompass.step (live)                  arrowDeg    = normalize(worldBearing − headingDeg)
 *   FindCompass.step (hold, 5 s)             arrowDeg    = normalize(heldBearing  − headingDeg)
 *
 * The consequence, which is the single most useful result here: in the LIVE path the heading appears with
 * opposite signs and cancels EXACTLY, so a constant magnetic-vs-true-north offset — the first suspect
 * anyone names — cannot move the arrow at all. What survives is the term that is not the heading: the
 * device-relative azimuth, whose only free parameter is the PITCH, and that parameter is a hardcoded
 * default of 45 degrees (`defaultPitchRadians: .pi / 4.0`).
 *
 * Reproduce one row:
 *   node tools/ranging/bearing_error_budget.mjs --row heading_offset
 *   node tools/ranging/bearing_error_budget.mjs --row pitch_projection
 *   node tools/ranging/bearing_error_budget.mjs --row pitch_measured   # the same geometry with the pitch measured
 *   node tools/ranging/bearing_error_budget.mjs --row yaw_drift
 *   node tools/ranging/bearing_error_budget.mjs --row antenna_offset
 *   node tools/ranging/bearing_error_budget.mjs --row range_rate
 *   node tools/ranging/bearing_error_budget.mjs --row range_step
 *   node tools/ranging/bearing_error_budget.mjs --row wedge_confidence
 *   node tools/ranging/bearing_error_budget.mjs            # the whole table
 *   node tools/ranging/bearing_error_budget.mjs --json     # same numbers, machine-readable
 *
 * Deterministic: seeded LCG (the one tools/ranging/motion_bearing_sim.mjs already uses), no wall clock.
 * Pure: no I/O, no Swift, nothing that needs a phone. Assumptions are stated per row in `note`.
 */

import { makeRng } from './motion_bearing_sim.mjs';
import { wedgeDeg } from '../../core/radar/compass.mjs';

const DEG = 180 / Math.PI;
const RAD = Math.PI / 180;

/** Meters per UWB NI distance sample used by every range-rate row (LOS 0.3 m per UWB-FINDING §0; 0.10 m is
 *  the optimistic LOS figure, 0.20 m the pessimistic one — both are swept). */
export const RANGE_SIGMA_M = { los: 0.1, poor: 0.2 };

/** The hardcoded pitch the azimuth projection assumes. Mirrors RadarUWBCoordinator.defaultPitchRadians. */
export const DEFAULT_PITCH_DEG = 45;
export const MIN_HORIZONTAL_PROJECTION = 0.05;

/** Range-rate receiver design: 5 Hz ranging, 3-sample centred slope (0.4 s). */
export const RX = Object.freeze({ dtS: 0.2, window: 3 });
export const WALK_SPEED_MPS = 1.4;

export function wrap180(deg) {
  let d = deg % 360;
  if (d > 180) d -= 360;
  if (d < -180) d += 360;
  return d;
}

export function wrap360(deg) {
  let d = deg % 360;
  return d < 0 ? d + 360 : d;
}

/**
 * 1:1 port of RadarUWBCoordinator.relativeAzimuthDegrees — x right, y up the screen, z out of the screen
 * toward the user. Returns null where the Swift returns nil (near-vertical target).
 */
export function relativeAzimuthDeg(direction, devicePitchDeg = DEFAULT_PITCH_DEG) {
  const { x, y, z } = direction;
  if (![x, y, z, devicePitchDeg].every(Number.isFinite)) return null;
  const p = devicePitchDeg * RAD;
  const right = x;
  const forward = Math.cos(p) * y - Math.sin(p) * z;
  if (Math.hypot(right, forward) < MIN_HORIZONTAL_PROJECTION) return null;
  return wrap360(Math.atan2(right, forward) * DEG);
}

/**
 * The NI device-frame direction of a target that is at horizontal azimuth `azimuthDeg` (0 = straight ahead
 * of the user, 90 = to the right) and elevation `elevationDeg`, seen by a phone held at `pitchDeg`.
 *
 * Consistent with the code's own convention: at azimuth 0 / elevation 0 this returns (0, cos p, −sin p),
 * which relativeAzimuthDeg maps back to 0 for the same pitch, and at azimuth 90 it returns (1, 0, 0),
 * independent of pitch — exactly the property the shipped formula has.
 */
export function deviceDirection(azimuthDeg, elevationDeg = 0, pitchDeg = DEFAULT_PITCH_DEG) {
  const a = azimuthDeg * RAD;
  const e = elevationDeg * RAD;
  const p = pitchDeg * RAD;
  return {
    x: Math.cos(e) * Math.sin(a),
    y: Math.cos(e) * Math.cos(a) * Math.cos(p) + Math.sin(e) * Math.sin(p),
    z: -Math.cos(e) * Math.cos(a) * Math.sin(p) + Math.sin(e) * Math.cos(p),
  };
}

/** The bearing that reaches the arrow: worldbearing = heading + azimuth, then the compass subtracts heading. */
export function liveArrowDeg(worldBearingDeg, headingDeg) {
  return wrap360(worldBearingDeg - headingDeg);
}

// ---------------------------------------------------------------------------------------------------
// Row 1 — constant heading offset (magnetic vs true north; portrait/landscape compensation)
// ---------------------------------------------------------------------------------------------------
/**
 * A constant heading offset ε enters the world bearing as (+ε) and leaves the arrow as (−ε). The two are the
 * same variable (`headingDegrees` in AppState.swift, used at :1432 to build the bearing and at :4282 to draw
 * the arrow), so the offset cancels to the bit. This row proves it numerically over a sweep of offsets and
 * headings rather than asserting it in prose.
 *
 * What does NOT cancel is a heading that changed between the moment the bearing was computed and the moment
 * the arrow was drawn: the residual is (turn rate x staleness), which is why `staleTick` is reported too.
 * RadarUWBCoordinator:249 recomputes the world bearing on every heading/tilt update, so the honest staleness
 * is one tick; the number below shows what each tick costs at a plausible turn rate.
 */
export function rowHeadingOffset({ offsetsDeg = [0, 5, 10, 20, 30, 45], distancesM = [1, 2, 5], headingsDeg = [0, 37, 180, 270] } = {}) {
  let worstLive = 0;
  for (const offset of offsetsDeg) {
    for (const truth of headingsDeg) {
      for (const az of [0, 45, 90, 180, 270]) {
        const heading = wrap360(truth + offset);
        const azimuth = az; // device-relative, untouched by the heading error
        const bearing = wrap360(heading + azimuth);
        const arrow = liveArrowDeg(bearing, heading);
        worstLive = Math.max(worstLive, Math.abs(wrap180(arrow - azimuth)));
      }
    }
  }
  const staleTick = [
    { turnRateDegPerS: 45, staleS: 0.2 },
    { turnRateDegPerS: 180, staleS: 0.2 },
    { turnRateDegPerS: 180, staleS: 1.0 },
  ].map((c) => ({ ...c, errorDeg: c.turnRateDegPerS * c.staleS }));
  return {
    row: 'heading_offset',
    note: 'constant heading offset ε: enters the world bearing, leaves the arrow through the same variable',
    liveErrorDeg: worstLive, // 0 over every offset x heading x azimuth combination
    sameAtEveryDistance: true,
    perDistanceDeg: distancesM.map(() => worstLive),
    staleTick,
    explainsSometimesOff: false,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 2 — the azimuth projection's pitch assumption
// ---------------------------------------------------------------------------------------------------
/**
 * `relativeAzimuthDegrees` projects the NI direction onto the horizontal plane with a pitch it does not
 * measure: the default 45 degrees. A user holding the phone flat, or steeply, gets an azimuth error that
 * depends on the true pitch AND on how far off-axis the peer is — and it does not cancel with the heading,
 * because it corrupts the azimuth term itself.
 *
 * Elevation is tied to distance the way a finder actually sees a peer: a 1.2 m height difference (phone at
 * chest height in front of the face vs a friend's phone held low) gives atan(1.2/d).
 */
export function rowPitchProjection({ truePitchesDeg = [0, 20, 70], azimuthsDeg = [0, 20, 45, 90], distancesM = [1, 2, 5], heightDiffM = 1.2 } = {}) {
  const at = (truePitch, distanceM, azimuth) => {
    const elevationDeg = Math.atan(heightDiffM / distanceM) * DEG;
    const d = deviceDirection(azimuth, elevationDeg, truePitch);
    const recovered = relativeAzimuthDeg(d, DEFAULT_PITCH_DEG);
    if (recovered == null) return null;
    return Math.abs(wrap180(recovered - azimuth));
  };
  const perDistance = distancesM.map((d) => {
    let worst = 0;
    for (const p of truePitchesDeg) for (const a of azimuthsDeg) {
      const e = at(p, d, a);
      if (e != null) worst = Math.max(worst, e);
    }
    return worst;
  });
  // Worst-case numbers close in are a SIGN FLIP, not a smooth 180 deg error: with the peer well above the
  // phone's horizontal plane the projected `forward` term goes negative and the azimuth wraps to the far
  // side, so the arrow points behind the user. That is a different symptom from a big angle, so it is
  // reported separately instead of being averaged into a "typical" figure that would describe neither.
  const perDistanceMedian = distancesM.map((d) => {
    const vals = [];
    for (const p of truePitchesDeg) for (const a of azimuthsDeg) {
      const e = at(p, d, a);
      if (e != null) vals.push(e);
    }
    vals.sort((x, y) => x - y);
    return vals.length ? vals[Math.floor(vals.length / 2)] : NaN;
  });
  const flipAt = distancesM.map((d) => {
    let flip = false;
    for (const p of truePitchesDeg) for (const a of azimuthsDeg) {
      const e = at(p, d, a);
      if (e != null && e > 135) flip = true;
    }
    return flip;
  });
  const grid = truePitchesDeg.map((p) => ({
    truePitchDeg: p,
    errors: azimuthsDeg.map((a) => ({
      azimuthDeg: a,
      // a 2 m peer is the representative case for an indoor find
      1: at(p, 1, a),
      2: at(p, 2, a),
      5: at(p, 5, a),
    })),
  }));
  return {
    row: 'pitch_projection',
    note: `fixed ${DEFAULT_PITCH_DEG} deg pitch assumption vs a real pitch of ${truePitchesDeg.join('/')} deg; elevation from a ${heightDiffM} m height difference`,
    perDistanceDeg: perDistance,
    perDistanceMedianDeg: perDistanceMedian,
    signFlipAtDistanceM: flipAt,
    grid,
    explainsSometimesOff: true,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 2b — the SAME projection with the pitch MEASURED (UWB-MEASURED-PITCH, 31bc4253)
// ---------------------------------------------------------------------------------------------------
/**
 * The fix for row 2, priced the same way so the two rows are comparable: the assumed pitch is replaced by a
 * measured one (CoreMotion gravity, `p = atan2(-g.y, -g.z)`), so the error that remains is no longer "45 deg
 * vs the truth" but "the residual by which the measurement is still wrong".
 *
 * What the residual is: several degrees from a 25 Hz gravity vector that a hand is also shaking, plus the
 * smoothing lag (`OwnVelocitySource.gravitySmoothing = 0.85`, ~0.25 s at 25 Hz) while the user tilts. It is
 * NOT measured on a device here, which is exactly why it is swept over 1/2/5 deg: the fix's benefit depends
 * on being under about 5 deg, and above that it degrades toward the row above rather than breaking anything.
 *
 * Same geometry grid as `rowPitchProjection` (all tilts x off-axis angles, elevation from a 1.2 m height
 * difference), and the reported number is the worst |azimuth error| in degrees of BEARING, so a value here
 * can be read directly against a row above it.
 */
export function rowPitchMeasured({ residualDeg = [1, 2, 5], residualSigmaDeg = [2, 10], truePitchesDeg = [0, 20, 45, 70], azimuthsDeg = [0, 20, 45, 90], distancesM = [1, 2, 5], heightDiffM = 1.2 } = {}) {
  const at = (residual, distanceM) => {
    const elevationDeg = Math.atan(heightDiffM / distanceM) * DEG;
    let worst = 0;
    for (const p of truePitchesDeg) for (const a of azimuthsDeg) {
      const d = deviceDirection(a, elevationDeg, p);
      // Worst of the two ends of the residual band: the measured pitch is this far off the truth, either way.
      for (const signed of [-residual, residual]) {
        const recovered = relativeAzimuthDeg(d, p + signed);
        if (recovered == null) continue;
        worst = Math.max(worst, Math.abs(wrap180(recovered - a)));
      }
    }
    return worst;
  };
  const grid = residualDeg.map((r) => ({
    residualDeg: r,
    perDistanceDeg: distancesM.map((d) => at(r, d)),
  }));
  const ship = grid.find((g) => g.residualDeg === 2) ?? grid[grid.length - 1];
  return {
    row: 'pitch_measured',
    note: `pitch measured from gravity, residual ${residualDeg.join('/')} deg, vs the ${DEFAULT_PITCH_DEG} deg constant on the same geometry grid (elevation from a ${heightDiffM} m height difference)`,
    residualDeg,
    residualSigmaDeg,
    perDistanceDeg: ship.perDistanceDeg,
    grid,
    // The band the p95/p99 wedge claim would use: what the app can honestly say its pitch error is.
    pitchSigmaDeg: { assumed: residualSigmaDeg[1], measured: residualSigmaDeg[0] },
    explainsSometimesOff: false,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 3 — yaw drift with a magnetometer indoors
// ---------------------------------------------------------------------------------------------------
/**
 * Heading drift is a random walk whose variance grows with time, so the honest quantity is σ after t seconds:
 * D deg²/s of diffusion. Three regimes, deliberately coarse because the field number is not measured here:
 * a benign venue (0.5), a typical metal-and-people indoor space (2), and a bad one (8).
 *
 * Where it can bite, given the cancellation above: only through the ≤5 s hold (the frozen absolute bearing
 * re-projected onto a heading that has since drifted), and through one tick of staleness in the live path.
 * Both are bounded, which is the point: 30 s of walking does not accumulate into the arrow while the UWB
 * direction stays fresh.
 */
export function rowYawDrift({ diffusionsDeg2PerS = [0.5, 2, 8], walkS = [30, 60], holdSecMax = 5 } = {}) {
  const sigma = (D, t) => Math.sqrt(D * t);
  return {
    row: 'yaw_drift',
    note: 'random-walk heading error, σ = sqrt(D·t); leaks only through the 5 s hold and one tick of staleness',
    drift: diffusionsDeg2PerS.map((D) => ({
      diffusionDeg2PerS: D,
      sigma30sDeg: sigma(D, 30),
      sigma60sDeg: sigma(D, 60),
      livePathErrorDeg: sigma(D, RX.dtS), // one tick of staleness
      holdErrorDeg: sigma(D, holdSecMax),
    })),
    explainsSometimesOff: true,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 4 — antenna / housing offset
// ---------------------------------------------------------------------------------------------------
/**
 * The NI direction is between antennas, and the azimuth is quoted about the device's own axis. A lateral
 * offset b between that axis and where the user believes the phone is "pointing" moves the apparent
 * direction by atan(b/d) — pure 1/d geometry, no noise. This is why a small offset is invisible at 5 m and
 * visible at 1 m, and therefore cannot produce a fixed offset arrow.
 */
export function rowAntennaOffset({ offsetsM = [0.05, 0.07, 0.1], distancesM = [1, 2, 5] } = {}) {
  return {
    row: 'antenna_offset',
    note: 'lateral antenna/housing offset b: bearing error = atan(b/d)',
    geometry: offsetsM.map((b) => ({
      offsetM: b,
      perDistanceDeg: distancesM.map((d) => (Math.atan(b / d) * DEG)),
    })),
    perDistanceDeg: distancesM.map((d) => (Math.atan(Math.max(...offsetsM) / d) * DEG)),
    explainsSometimesOff: false,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 5 — a bearing inferred from range rate
// ---------------------------------------------------------------------------------------------------
/**
 * The alternative to a measured NI angle: ρ̇ = r̂·Δv, solved for the unit bearing vector by least squares over
 * a window of (Δv, ρ̇) pairs. σ_ρ̇ comes from differing the ranges:
 *
 *     σ_ρ̇ = σ_ρ · sqrt(12 / (w(w²−1))) / Δt        (w = samples in the slope, Δt = cadence)
 *     σ_θ = σ_ρ̇ / (|Δv| · sqrt(N/2))
 *
 * The second line is the whole story: the error is inversely proportional to |Δv|, so it degrades without
 * limit as the two phones stop moving relative to each other. `degenerate` sweeps that ratio. The Monte Carlo
 * is here only to show the closed form is honest, not to replace it.
 */
export function rangeRateSigmaDeg({ sigmaRangeM, dvRmsMps, pairs }) {
  const sigmaRhoDot = (sigmaRangeM * Math.sqrt(12 / (RX.window * (RX.window * RX.window - 1)))) / RX.dtS;
  return { sigmaRhoDot, sigmaDeg: (sigmaRhoDot / (Math.max(dvRmsMps, 1e-9) * Math.sqrt(Math.max(pairs, 1) / 2))) * DEG };
}

/** Monte Carlo of the least-squares bearing solve, to keep the closed form above honest. */
export function monteCarloRangeRate({ sigmaRangeM, dvRmsMps, pairs = 20, trials = 400, seed = 424242 } = {}) {
  const sigmaRhoDot = (sigmaRangeM * Math.sqrt(12 / (RX.window * (RX.window * RX.window - 1)))) / RX.dtS;
  const errs = [];
  for (let t = 0; t < trials; t += 1) {
    const gauss = makeRng(seed + t * 7919);
    const truth = 30; // any well-conditioned bearing
    const ux = Math.sin(truth * RAD);
    const uy = Math.cos(truth * RAD);
    let a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
    for (let i = 0; i < pairs; i += 1) {
      // Δv directions spread over a turn, which is what makes the 2x2 solvable at all.
      const spread = ((i / Math.max(pairs - 1, 1)) - 0.5) * 90 * RAD;
      const dx = dvRmsMps * Math.cos(spread);
      const dy = dvRmsMps * Math.sin(spread);
      const rhoDot = dx * ux + dy * uy + sigmaRhoDot * gauss();
      a11 += dx * dx; a12 += dx * dy; a22 += dy * dy; b1 += dx * rhoDot; b2 += dy * rhoDot;
    }
    const det = a11 * a22 - a12 * a12;
    if (!(det > 0)) continue;
    const bx = (a22 * b1 - a12 * b2) / det;
    const by = (a11 * b2 - a12 * b1) / det;
    if (!Number.isFinite(bx) || !Number.isFinite(by)) continue;
    const est = wrap360(Math.atan2(bx, by) * DEG);
    errs.push(Math.abs(wrap180(est - truth)));
  }
  errs.sort((a, b) => a - b);
  const q = (p) => (errs.length ? errs[Math.min(errs.length - 1, Math.floor(p * errs.length))] : NaN);
  return { trials, resolved: errs.length, medianDeg: q(0.5), p90Deg: q(0.9) };
}

export function rowRangeRate({ distancesM = [1, 2, 5], sigmaRangeM = RANGE_SIGMA_M.los, pairs = 20 } = {}) {
  const dvRmsMps = 2 * WALK_SPEED_MPS * Math.sin(45 * RAD); // two walkers crossing at 90 deg
  const closed = rangeRateSigmaDeg({ sigmaRangeM, dvRmsMps, pairs });
  const mc = monteCarloRangeRate({ sigmaRangeM, dvRmsMps, pairs });
  const degenerate = [0.2, 0.5, 1.0].map((dv) => ({
    dvRmsMps: dv,
    sigmaDeg: rangeRateSigmaDeg({ sigmaRangeM, dvRmsMps: dv, pairs }).sigmaDeg,
  }));
  return {
    row: 'range_rate',
    note: `ρ̇ = r̂·Δv, ${pairs} pairs, σ_ρ ${sigmaRangeM} m, ${RX.dtS} s cadence, ${RX.window}-sample slope; |Δv| ${dvRmsMps.toFixed(2)} m/s (two walkers crossing at 90°)`,
    sigmaRhoDot: closed.sigmaRhoDot,
    closedLoopDeg: closed.sigmaDeg,
    mc,
    perDistanceDeg: distancesM.map(() => closed.sigmaDeg),
    degenerate,
    explainsSometimesOff: true,
    sigmaRhoDotValue: closed.sigmaRhoDot,
    dvRmsMps,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 6 — a range error as a range, and as a bearing
// ---------------------------------------------------------------------------------------------------
/**
 * 20 cm at 2 m sounds like nothing as a range and is 5.7 deg as a bearing IF it is lateral. The costlier path
 * is the range rate: a constant offset differentiates away, but a STEP of Δρ arriving in one sample is a
 * spurious rate of Δρ/Δt — 1.0 m/s for 0.2 m at 0.2 s — which is a whole walker's worth of signal, and it
 * biases the bearing exactly like that much white noise would.
 */
export function rowRangeStep({ stepM = 0.2, distancesM = [1, 2, 5], pairs = 20 } = {}) {
  const spuriousRate = stepM / RX.dtS;
  const dvRmsMps = 2 * WALK_SPEED_MPS * Math.sin(45 * RAD);
  const asRate = (spuriousRate / (dvRmsMps * Math.sqrt(pairs / 2))) * DEG;
  const lateral = distancesM.map((d) => Math.atan(stepM / d) * DEG);
  return {
    row: 'range_step',
    note: `${stepM} m step arriving in one ${RX.dtS} s sample: a constant offset differentiates to 0, a step does not`,
    spuriousRateMps: spuriousRate,
    asRateBearingDeg: asRate,
    lateralBearingDeg: lateral,
    perDistanceDeg: distancesM.map((d) => Math.max(Math.atan(stepM / d) * DEG, asRate)),
    explainsSometimesOff: true,
  };
}

// ---------------------------------------------------------------------------------------------------
// Row 7 — how a sigma makes the cone narrower than the truth
// ---------------------------------------------------------------------------------------------------
/**
 * The drawn cone is ±atan(u/d) with u = plot.haloM, capped at 25 deg (COMPASS.maxWedgeDeg). A cone is honest
 * only when atan(u/d) ≥ σ_true; below that the arrow claims more precision than it has, which is precisely how
 * a 10-degree error reads to a user as "it lied to me". For each true error and distance this row reports the
 * u BELOW WHICH THE CONE UNDERSTATES IT, plus what the shipped UWB halo (0.3 m) actually draws.
 */
export function rowWedgeConfidence({ trueErrorsDeg = [5, 10, 20, 45], distancesM = [1, 2, 5], uwbHaloM = 0.3 } = {}) {
  const grid = trueErrorsDeg.map((s) => ({
    trueErrorDeg: s,
    requiredHaloM: distancesM.map((d) => d * Math.tan(s * RAD)),
  }));
  const drawn = distancesM.map((d) => {
    const w = wedgeDeg({ kind: 'point', trueDistanceM: d, haloM: uwbHaloM });
    return { distanceM: d, wedgeDeg: w, coversTrueErrorDeg: u => w != null && w >= u };
  });
  return {
    row: 'wedge_confidence',
    note: `cone = ±atan(u/d), capped at 25°; u = ${uwbHaloM} m is the declared UWB LOS halo`,
    grid,
    drawn,
    // At 2 m the 0.3 m halo draws 8.5 deg, so any true error above that is under-reported.
    understatedAboveDegAt2m: Math.atan(uwbHaloM / 2) * DEG,
    explainsSometimesOff: false,
  };
}

// ---------------------------------------------------------------------------------------------------
// report
// ---------------------------------------------------------------------------------------------------

const f1 = (v) => (Number.isFinite(v) ? v.toFixed(1) : '-');
const f2 = (v) => (Number.isFinite(v) ? v.toFixed(2) : '-');

export function rows() {
  return {
    heading_offset: rowHeadingOffset(),
    pitch_projection: rowPitchProjection(),
    pitch_measured: rowPitchMeasured(),
    yaw_drift: rowYawDrift(),
    antenna_offset: rowAntennaOffset(),
    range_rate: rowRangeRate(),
    range_step: rowRangeStep(),
    wedge_confidence: rowWedgeConfidence(),
  };
}

function printRow(name) {
  const all = rows();
  const r = all[name];
  if (!r) {
    console.log(`unknown row ${name}; one of ${Object.keys(all).join(', ')}`);
    process.exitCode = 1;
    return;
  }
  console.log(`\n### ${name}\n`);
  console.log(r.note);
  console.log('');
  console.log(JSON.stringify(r, null, 2));
}

function main() {
  const i = process.argv.indexOf('--row');
  if (i > 0) {
    printRow(process.argv[i + 1]);
    return;
  }
  const all = rows();
  if (process.argv.includes('--json')) {
    console.log(JSON.stringify(all, null, 2));
    return;
  }

  const worstOf = (r) => Math.max(...r.perDistanceDeg.filter(Number.isFinite), 0);

  console.log('UWB bearing error budget — one source at a time, degrees of BEARING at 1 / 2 / 5 m.');
  console.log(`Receiver for the range-rate rows: ${RX.dtS} s cadence, ${RX.window}-sample slope. Shipped paths:`);
  console.log('  worldBearing = normalize(heading + azimuth)  then  arrow = normalize(worldBearing - heading)');
  console.log('so the heading cancels EXACTLY in the live path and only the azimuth survives.\n');
  console.log('| error source | 1 m | 2 m | 5 m | shape | can it explain "off sometimes"? |');
  console.log('|---|---|---|---|---|---|');
  const say = (v) => (Number.isFinite(v) ? `${v.toFixed(1)}°` : '—');
  console.log(`| constant heading offset (magnetic vs true north, portrait/landscape) | ${say(all.heading_offset.perDistanceDeg[0])} | ${say(all.heading_offset.perDistanceDeg[1])} | ${say(all.heading_offset.perDistanceDeg[2])} | **zero — cancels in code** | **no** |`);
  console.log(`| azimuth pitch assumption (${DEFAULT_PITCH_DEG}° fixed vs real hold) | ${say(all.pitch_projection.perDistanceDeg[0])}${all.pitch_projection.signFlipAtDistanceM[0] ? ' *' : ''} | ${say(all.pitch_projection.perDistanceDeg[1])} | ${say(all.pitch_projection.perDistanceDeg[2])} | arrow swings as you tilt; *1 m is a projection SIGN FLIP (arrow behind you) | **yes** |`);
  console.log(`| azimuth pitch MEASURED (2° residual, UWB-MEASURED-PITCH 31bc4253) | ${say(all.pitch_measured.perDistanceDeg[0])} | ${say(all.pitch_measured.perDistanceDeg[1])} | ${say(all.pitch_measured.perDistanceDeg[2])} | the row above, removed instead of priced | **no longer — that is the fix** |`);
  const driftBad = all.yaw_drift.drift[all.yaw_drift.drift.length - 1];
  console.log(`| yaw drift, mag-only indoors (${driftBad.diffusionDeg2PerS}°/√s) | ${say(driftBad.holdErrorDeg)} | ${say(driftBad.holdErrorDeg)} | ${say(driftBad.holdErrorDeg)} | live 0; ≤5 s hold only | partly — hold window only |`);
  console.log(`| antenna/housing offset 10 cm | ${say(all.antenna_offset.perDistanceDeg[0])} | ${say(all.antenna_offset.perDistanceDeg[1])} | ${say(all.antenna_offset.perDistanceDeg[2])} | atan(b/d), biggest close in | no — too small |`);
  console.log(`| range-rate bearing, both walking (S1/walk-solve path only) | ${say(all.range_rate.perDistanceDeg[0])} | ${say(all.range_rate.perDistanceDeg[1])} | ${say(all.range_rate.perDistanceDeg[2])} | ∝ 1/\\|Δv\\|, diverges when the peer is nearly still; NOT on the UWB-direction arrow | yes, for Android distance-only |`);
  console.log(`| range step 0.2 m at 2 m (S1/walk-solve path only) | ${say(all.range_step.perDistanceDeg[0])} | ${say(all.range_step.perDistanceDeg[1])} | ${say(all.range_step.perDistanceDeg[2])} | lateral atan(Δρ/d) or 1.0 m/s of spurious rate; NOT on the UWB-direction arrow | yes, for Android distance-only |`);
  console.log(`| cone narrower than the truth (u = 0.3 m) | ${say(all.wedge_confidence.drawn[0].wedgeDeg)} drawn | ${say(all.wedge_confidence.drawn[1].wedgeDeg)} drawn | ${say(all.wedge_confidence.drawn[2].wedgeDeg)} drawn | understates any error above the cone | not a cause — it is why a cause reads as a lie |`);

  console.log('\nRow detail:');
  console.log(`  heading_offset: worst live error over 6 offsets × 4 headings × 5 azimuths = ${all.heading_offset.liveErrorDeg.toExponential(2)}°`);
  console.log(`    what DOES leak: ${all.heading_offset.staleTick.map((c) => `${c.turnRateDegPerS}°/s × ${c.staleS}s = ${f1(c.errorDeg)}°`).join(', ')}`);
  console.log(`  yaw_drift: ${all.yaw_drift.drift.map((d) => `D=${d.diffusionDeg2PerS}: σ30 ${f1(d.sigma30sDeg)}° σ60 ${f1(d.sigma60sDeg)}° live ${f2(d.livePathErrorDeg)}° hold ${f2(d.holdErrorDeg)}°`).join(' | ')}`);
  console.log(`  pitch_projection: ${all.pitch_projection.grid.map((g) => `${g.truePitchDeg}° real → ${g.errors.map((e) => `${e.azimuthDeg}° off-axis: ${f1(e[2])}°`).join(', ')}`).join(' | ')}`);
  console.log(`    median over the tilt x off-axis grid: ${all.pitch_projection.perDistanceMedianDeg.map((v, k) => `${[1, 2, 5][k]} m: ${f1(v)}°`).join(', ')}; sign flip (arrow behind you) at ${all.pitch_projection.signFlipAtDistanceM.map((f, k) => `${[1, 2, 5][k]} m: ${f ? 'yes' : 'no'}`).join(', ')}`);
  console.log(`  pitch_measured: worst bearing error vs pitch residual ${all.pitch_measured.grid.map((g) => `${g.residualDeg}° → ${g.perDistanceDeg.map((v, k) => `${[1, 2, 5][k]} m: ${f2(v)}°`).join(', ')}`).join(' | ')}`);
  console.log(`  antenna_offset: b=10 cm → ${all.antenna_offset.geometry[2].perDistanceDeg.map((v, k) => `${[1, 2, 5][k]} m: ${f1(v)}°`).join(', ')}`);
  console.log(`  range_rate: σ_ρ̇ ${f2(all.range_rate.sigmaRhoDotValue)} m/s → closed form ${f1(all.range_rate.closedLoopDeg)}°, MC median ${f1(all.range_rate.mc.medianDeg)}° p90 ${f1(all.range_rate.mc.p90Deg)}° (${all.range_rate.mc.resolved}/${all.range_rate.mc.trials} resolved)`);
  console.log(`    degenerate: ${all.range_rate.degenerate.map((d) => `|Δv| ${d.dvRmsMps} → ${f1(d.sigmaDeg)}°`).join(', ')}`);
  console.log(`  range_step: 0.2 m step = ${f2(all.range_step.spuriousRateMps)} m/s of fake rate = ${f1(all.range_step.asRateBearingDeg)}° of bearing`);
  console.log(`  wedge_confidence: at 2 m the 0.3 m halo draws ±${f1(all.wedge_confidence.drawn[1].wedgeDeg)}°, so any true error above that is understated:`);
  console.log(`    ${all.wedge_confidence.grid.map((g) => `true ${g.trueErrorDeg}° needs u ≥ ${g.requiredHaloM.map((v) => `${f2(v)} m`).join(' / ')}`).join('; ')}`);
  console.log('\nReachability, which decides the verdict. The UWB arrow is built ONLY from a measured NI direction:');
  console.log('worldBearing = heading + azimuth. So of the seven rows, the two range-rate rows cannot touch it at');
  console.log('all — they belong to the distance-only/walk-solve path (Android, no AoA). That leaves the heading,');
  console.log('which cancels, the antenna offset, which is ≤ 6°, the hold window drift, which is ≤ 6°, and the pitch.');
  console.log('\nVerdict: the single most likely cause is the FIXED 45° PITCH in relativeAzimuthDegrees');
  console.log('(RadarUWBCoordinator.swift:31,52), not the heading and not the radio. It is the only surviving term');
  console.log('that is orientation-dependent (so intermittent), distance-dependent through elevation (so worse close'),
  console.log('in), invisible in the distance (which is why "distance works well"), and large enough: median 26.9° at');
  console.log('1 m, 14.2° at 2 m, 5.8° at 5 m, with a full sign flip at 1 m when the peer is 1.2 m above the phone.');
  console.log('That matches "direction is sometimes off" better than any other term, and it is a one-line fix.');
}

if (process.argv[1] && process.argv[1].endsWith('bearing_error_budget.mjs')) main();
