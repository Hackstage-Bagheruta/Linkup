/**
 * Bearing from shared velocity + range rate (task 5cfdeabf, VELOCITY-BEARING).
 *
 * The product complaint is "direction doesn't work" at 1-5 m indoors, where the GPS halo is 20-50 m and
 * RSSI contradicts GPS 60% of the time. The proposal on the table: each phone puts its own velocity
 * vector on the wire, so a peer's range RATE can be turned into a BEARING.
 *
 * Physics, in one line. With `r̂_k` the unit vector from finder to peer at sample k and `Δv_k` the
 * relative velocity (peer minus finder), the range rate is
 *
 *     ρ̇_k = r̂_k · Δv_k                                    (1)
 *
 * Both phones' velocities are known (one local, one received), and ρ̇ comes from differing the peer
 * ranges over a short window. So (1) is a measurement of r̂ projected on a known direction, which is
 * all a bearing is. The sign of ρ̇ is observable, which is the one thing the distance-only walk fit
 * (`tools/ranging/motion_bearing_sim.mjs`) can never see: that solver is mirror-symmetric on any
 * straight walk. This module does NOT inherit that fix for free — see REFUSALS below, the mirror
 * survives whenever Δv is parallel to the line of sight — but the mirror is *detected*, not guessed.
 *
 * REFUSALS. Every function returns a `verdict` of 'ok' or 'refuse', and on refusal a `reason`. A
 * bearing that cannot be trusted must not be drawn as an arrow; the refusal is the feature (same rule
 * as motion_bearing_sim.mjs). Reasons, in the order the gates run:
 *
 *   velocity_uncertainty_unknown  some pair carries no positive `sigmaDv`. A bearing needs to know how
 *                        good the velocities were; without that number the estimator cannot tell signal
 *                        from noise, and the honest answer is "unknown", not a guess
 *   motion_too_small     rms|Δv| is less than `minMotionRatio` × the declared velocity uncertainty: the
 *                        two phones moved together (or stood still), so Δv is noise and any bearing
 *                        fitted to it is noise with a tight-looking error bar
 *   peer_stationary      NEITHER party moved (rms speed below `minPeerSpeedMps` on both sides). Sits inside
 *                        motion_too_small's territory and is reported first because "you are both standing
 *                        still" is a thing the UI can say, while "your relative velocity is inside your
 *                        error bar" is not. See UWB-DIRECTION-ALGO's refusal table.
 *   co_walking           BOTH parties moved faster than `minPeerSpeedMps`, yet rms|Δv| is under
 *                        `cowalkSpeedRatio` × their own rms speed: side by side at the same pace. Distinct
 *                        from peer_stationary — the "am I moving?" check that would catch a standstill passes
 *                        here, and the window is completely flat.
 *   too_few_pairs        fewer than `minPairs` (ρ̇, Δv) pairs survive the window
 *   ranging_too_coarse   the caller declared the ranging source's own 1-sigma above `maxRangingSigmaM`.
 *                        Below that number a bearing is worth solving for; above it the honest answer is the
 *                        native direction if it is good, and "look around" if it is not.
 *   clock_offset_unbounded  the caller did not declare a bound on the inter-phone clock offset, or declared
 *                        one above `maxClockOffsetMs`. A constant offset is invisible to every check in this
 *                        file (see maxClockOffsetMs), so an undeclared one is a refusal, not a default of 0.
 *   clock_offset_exceeded   the declared offset itself is outside `maxClockOffsetMs`.
 *   degenerate_geometry  the Δv directions are (nearly) collinear: only the component of r̂ along that
 *                        single direction is observable, so the perpendicular component is whatever the
 *                        noise says — including, silently, the mirror image
 *   weak_concentration   the fitted |u| is far below 1. u is a UNIT vector in theory, so |u| ≪ 1 means
 *                        the model is invalid: either velocity error has attenuated the fit (errors in
 *                        variables) or the true bearing moved across the window. Both are refusals.
 *   uncertain            the reported 1-sigma of the bearing exceeds `maxSigmaDeg` degrees
 *   mirror_ambiguous     (near-field only) a second bearing at least `mirrorSeparationDeg` away explains
 *                        the data equally well — a stationary peer and a straight walk is the canonical
 *                        case, because reflecting the peer across the walk axis leaves r̂·Δv unchanged
 *                        when Δv is parallel to that axis. Note what this implies about the 45 deg
 *                        threshold: the reflection of bearing θ is −θ, so the two basins are 2θ apart, and
 *                        a gate at 45 deg means every peer within 22.5 deg of the walk axis is reported
 *                        (correctly, and with error bounded by 22.5 deg) while everything further off
 *                        refuses. The threshold is not a fudge, it is the half-width of the safe cone.
 *
 * Two solvers, same input:
 *
 *   solveFarField  (1) with r̂ held CONSTANT over the window. 2 unknowns, closed-form 2×2 least squares.
 *                  Simple enough to port to Swift/Kotlin without a maths library. Valid when the walk is
 *                  short compared with the peer range; it is exactly the "share the velocity vector"
 *                  proposal as stated.
 *   solveNearField (1) with r̂ RECONSTRUCTED per sample from the measured ranges and the assumed bearing.
 *                  1 unknown (the bearing), searched on a grid then refined. Uses the range stream, so it
 *                  stays valid at 1-5 m where r̂ rotates tens of degrees across the window — the regime
 *                  the product actually cares about.
 *
 * Conventions (must match the ports):
 *   - metres, seconds, m/s. x is EAST, y is NORTH, so a northbound walker has velocity (0, +v).
 *   - bearings are compass degrees: 0 = north (+y), 90 = east (+x), increasing clockwise,
 *     reported in [0, 360). bearing = atan2(u.x, u.y) in degrees.
 *   - `rhoDot` is d(ρ)/dt in m/s: negative while the peer approaches.
 *   - only +, −, ×, ÷, sqrt and atan2 are used; no exp/log/trig beyond atan2, so ports agree to 1e-9.
 *
 * Deterministic and allocation-light: no clock, no randomness, no I/O.
 */

/** Gate thresholds. Every one of these is a number a port must hardcode; they are in the vectors file too. */
export const VB_CONSTANTS = Object.freeze({
  minPairs: 6,
  /**
   * UWB-DIRECTION-ALGO (563ada23): below this rms speed (m/s) a party is treated as NOT MOVING. 0.15 m/s is
   * a quarter of a slow walk and above any PDR/IMU noise floor we have measured, so a phone that reports
   * less than this is standing still wearing a noisy accelerometer rather than crawling.
   */
  minPeerSpeedMps: 0.15,
  /**
   * Co-walking: both parties move faster than minPeerSpeedMps, yet |Δv| is below this fraction of their own
   * speed. Two people walking side by side at the same pace are the canonical case, and it is a DIFFERENT
   * failure from standing still: a "am I moving?" check passes, ρ̇ ≈ 0 for the whole window, and any bearing
   * fitted to it is fitted to nothing. Kept strict (0.25) so it names the degeneracy without eating ordinary
   * slow relative motion.
   */
  cowalkSpeedRatio: 0.25,
  /**
   * The largest clock offset between the two phones that this estimator can survive, milliseconds.
   *
   * This is the one input the estimator cannot see. A constant offset τ makes every peer-velocity lookup τ
   * early, so Δv gains a spurious a·τ (a = the walker's acceleration) that does not look like noise in the
   * residuals and does not look stale in any freshness gate. tools/ranging/velocity_bearing_sim.mjs T4
   * measures it; the ranging round-trip has to bound τ BELOW this for a bearing to be claimed at all, which
   * is why the caller must declare the bound instead of leaving it undefined.
   */
  maxClockOffsetMs: 50,
  /**
   * Coarsest declared ranging 1-sigma the near-field solver will accept, metres. T7 shows the error budget
   * crossing the 25 deg gate between 1 m and 2 m, so 1 m is the last declared sigma that is worth solving
   * with; above it the honest answer is the native bearing or nothing.
   */
  maxRangingSigmaM: 1.0,
  /**
   * A native UWB direction whose own declared sigma exceeds this many degrees is not used: it is replaced by
   * the recovered bearing. Equal to maxSigmaDeg by design — the gate that decides "is this bearing good
   * enough to draw" is the same gate that decides "is the native bearings good enough to prefer".
   */
  nativeMaxSigmaDeg: 25,
  /** λ_min/λ_max of the Δv scatter matrix. 0.12 ⇒ the two dominant Δv directions differ by ≥ 38°. */
  minDiversity: 0.12,
  /** |u| below this is not a unit bearing vector any more: refuse rather than normalise a bad fit. */
  minConcentration: 0.6,
  /**
   * rms|Δv| must exceed the DECLARED velocity uncertainty by this factor. Without this gate the estimator
   * will happily fit a bearing to two noise vectors and report a tight sigma: the ordinary least-squares
   * covariance assumes Δv is exact, so when the true relative motion is smaller than the velocity error the
   * fit is 100% noise and its own error bars are 100% fiction. This is the gate that turns "confidently
   * random arrow" into "look around", and it is the reason the sigma field in the packet is compulsory.
   */
  minMotionRatio: 3,
  maxSigmaDeg: 25,
  /** Near-field search: 0.5° grid over a full turn, then ternary refinement inside one grid cell. */
  nearFieldGridDeg: 0.5,
  nearFieldRefineIters: 40,
  /** Two bearings this far apart that fit equally well (within ambiguousCostRatio) are a mirror pair. */
  mirrorSeparationDeg: 45,
  /*
   * DIRFRAME (task b38e79f6): the smallest separation between the winner and its REFLECTION about the
   * delta-v axis for the two to count as different hypotheses, degrees.
   *
   * A constant-velocity walk makes the cost exactly symmetric about the walk axis, so the twin sits at
   * 2 * |theta - axis| — which is INSIDE mirrorSeparationDeg exactly when the peer is near the walk axis,
   * the most common Find geometry there is. The runner-up scan skips that window, so it never saw the twin
   * and handed back one side as a confident bearing. The reflection is therefore compared explicitly; this
   * is the band in which the twin is the SAME answer (10 deg of separation = at most 5 deg of side
   * ambiguity, well inside the ±25 deg wedge FindCompass already draws).
   */
  mirrorTwinFloorDeg: 10,
  ambiguousCostRatio: 1.1,
});

const DEG_PER_RAD = 180 / Math.PI;
const RAD_PER_DEG = Math.PI / 180;

export function wrap360(deg) {
  const d = deg % 360;
  return d < 0 ? d + 360 : d;
}

export function wrap180(deg) {
  const d = wrap360(deg);
  return d > 180 ? d - 360 : d;
}

/** Compass bearing of a vector: 0 = north (+y), 90 = east (+x). */
export function bearingOfVector(ux, uy) {
  return wrap360(Math.atan2(ux, uy) * DEG_PER_RAD);
}

/**
 * Bearing from `from` to `to`, both `{x, y}` in metres. The truth function the sims and tests use.
 */
export function bearingBetween(from, to) {
  return bearingOfVector(to.x - from.x, to.y - from.y);
}

/**
 * Per-sample relative velocity and range rate for one peer, ready for either solver.
 *
 * @param {{t:number, self:{x:number,y:number}, selfVel:{x:number,y:number},
 *          peerVel:{x:number,y:number}, rho:number}[]} rows
 * @returns {{t:number, px:number, py:number, rho:number, dx:number, dy:number}[]} `d*` = peer − self
 */
export function relativeVelocities(rows) {
  return rows.map((r) => ({
    t: r.t,
    px: r.self.x,
    py: r.self.y,
    rho: r.rho,
    dx: r.peerVel.x - r.selfVel.x,
    dy: r.peerVel.y - r.selfVel.y,
  }));
}

/**
 * Range rate for the sample at `centre`, from a least-squares straight line through the `window`
 * ranges centred on it (a centred slope, NOT a difference of consecutive ranges: with a 4 Hz cadence a
 * naive difference multiplies the range noise by sqrt(2)/dt = 5.7, the windowed slope by
 * sqrt(12/(w(w²−1)))/dt, which at w = 9 is 4.2× smaller again — the difference between RSSI-grade and
 * RTT-grade range rate, i.e. between a useless arrow and a usable one).
 *
 * @param {{t:number, rho:number}[]} samples evenly spaced in time
 * @param {number} centre index of the sample the slope is reported at
 * @param {number} window number of samples in the fit, must be odd and ≥ 3
 * @returns {number} m/s, or NaN when the window does not fit inside the array
 */
export function windowedRangeRate(samples, centre, window) {
  const half = (window - 1) / 2;
  if (centre - half < 0 || centre + half >= samples.length) return NaN;
  let st = 0, sr = 0;
  for (let k = centre - half; k <= centre + half; k += 1) {
    st += samples[k].t;
    sr += samples[k].rho;
  }
  const mt = st / window;
  const mr = sr / window;
  let num = 0, den = 0;
  for (let k = centre - half; k <= centre + half; k += 1) {
    const dt = samples[k].t - mt;
    num += dt * (samples[k].rho - mr);
    den += dt * dt;
  }
  return den > 0 ? num / den : NaN;
}

/**
 * rms of |v_self|, |v_peer| and |Δv| over the window, plus the declared sigma, in one pass.
 *
 * `|Δv|` is what the estimator actually solves with; `|v_self|` and `|v_peer|` are what distinguishes
 * "nobody is moving" from "both are moving together". Both of the latter are recoverable from Δv and one of
 * the two velocities, but the pair is carried explicitly so a port never has to reconstruct it.
 *
 * @param {{dx:number, dy:number, vSelfX?:number, vSelfY?:number, vPeerX?:number, vPeerY?:number,
 *          sigmaDv:number}[]} pairs
 */
export function motionStats(pairs) {
  let sDelta = 0;
  let sSelf = 0;
  let sPeer = 0;
  let sigmaMax = 0;
  let unknown = false;
  // The two individual velocities are OPTIONAL: the solvers never read them, and a caller that does not carry
  // them must not be told "both parties are standing still" when the truth is "this window says nothing about
  // who was moving". `complete` is therefore a fact about the input, not an inference.
  let complete = pairs.length > 0;
  for (const p of pairs) {
    const sd = p.sigmaDv;
    if (!Number.isFinite(sd) || sd <= 0) unknown = true;
    else if (sd > sigmaMax) sigmaMax = sd;
    sDelta += p.dx * p.dx + p.dy * p.dy;
    const sx = p.vSelfX;
    const sy = p.vSelfY;
    const px = p.vPeerX;
    const py = p.vPeerY;
    if (!Number.isFinite(sx) || !Number.isFinite(sy) || !Number.isFinite(px) || !Number.isFinite(py)) {
      complete = false;
      continue;
    }
    sSelf += sx * sx + sy * sy;
    sPeer += px * px + py * py;
  }
  const n = Math.max(pairs.length, 1);
  const denom = complete ? n : 0; // NaN, not 0, when the input cannot answer the question
  return {
    n: pairs.length,
    complete,
    rmsDelta: Math.sqrt(sDelta / n),
    rmsSelf: complete ? Math.sqrt(sSelf / denom) : NaN,
    rmsPeer: complete ? Math.sqrt(sPeer / denom) : NaN,
    sigmaMax,
    unknown,
  };
}

/**
 * The motion gates, in the order they run: unknown sigma first (nothing can be judged without it), then the
 * three degeneracies — nothing moves at all, everything moves together, or the relative motion is inside its
 * own error bar. Returns `''` when the window carries real relative motion.
 */
export function motionGate(pairs, c = VB_CONSTANTS) {
  const st = motionStats(pairs);
  if (st.unknown) return 'velocity_uncertainty_unknown';
  if (!(st.rmsDelta >= c.minMotionRatio * st.sigmaMax)) {
    // Both regressions are subsets of the parent refusal: they only ever name an existing refusal more
    // precisely, never turn one into an arrow. That is why adding them cannot move a published number.
    if (st.complete && st.rmsSelf < c.minPeerSpeedMps && st.rmsPeer < c.minPeerSpeedMps) return 'peer_stationary';
    if (st.complete && st.rmsSelf >= c.minPeerSpeedMps && st.rmsPeer >= c.minPeerSpeedMps
      && st.rmsDelta < c.cowalkSpeedRatio * Math.min(st.rmsSelf, st.rmsPeer)) return 'co_walking';
    return 'motion_too_small';
  }
  return '';
}

/**
 * The clock-offset gate. `clock` is `{offsetMs, boundMs}` where `boundMs` is the round-trip-derived bound on
 * |τ| and `offsetMs` the current estimate of τ itself.
 *
 * A MISSING bound is a refusal, deliberately: defaulting to 0 would silently bless the one error the rest of
 * this file cannot detect. A caller that genuinely has synchronised clocks says so with `boundMs: 0`.
 *
 * @param {{offsetMs?:number, boundMs?:number}|null|undefined} clock
 * @returns {string} refusal reason, or '' when the offset is bounded well enough
 */
export function clockGate(clock, c = VB_CONSTANTS) {
  if (!clock || !Number.isFinite(clock.boundMs)) return 'clock_offset_unbounded';
  if (clock.boundMs > c.maxClockOffsetMs) return 'clock_offset_unbounded';
  const offset = Number.isFinite(clock.offsetMs) ? clock.offsetMs : 0;
  if (Math.abs(offset) > c.maxClockOffsetMs) return 'clock_offset_exceeded';
  return '';
}

/**
 * The ranging gate: `ranging` is `{source, sigmaRangeM}` as the receiver would declare it. Absent means "the
 * caller has already vouched for its ranges" and no gate runs, which is what keeps the BLE-CS/RTT tables of
 * velocity_bearing_sim.mjs comparable with the numbers published before this gate existed.
 *
 * @param {{source?:string, sigmaRangeM?:number}|null|undefined} ranging
 * @returns {string} refusal reason, or '' when the ranging is precise enough to solve against
 */
export function rangingGate(ranging, c = VB_CONSTANTS) {
  if (!ranging) return '';
  const s = ranging.sigmaRangeM;
  if (!Number.isFinite(s) || s < 0) return 'ranging_too_coarse';
  return s <= c.maxRangingSigmaM ? '' : 'ranging_too_coarse';
}

/** Bearing of the relative motion when it is too weak to trust as a bearing, for the UI's "distance only". */
export function motionRms(pairs) {
  let sum = 0;
  for (const p of pairs) sum += p.dx * p.dx + p.dy * p.dy;
  return Math.sqrt(sum / Math.max(pairs.length, 1));
}

/** Ternary refinement of the cost inside one grid cell. Same deterministic arithmetic in every port. */
function refineCell(pairs, seedDeg, step, iterations) {
  let lo = seedDeg - step;
  let hi = seedDeg + step;
  for (let i = 0; i < iterations; i += 1) {
    const m1 = lo + (hi - lo) / 3;
    const m2 = hi - (hi - lo) / 3;
    if (nearFieldCost(pairs, m1) < nearFieldCost(pairs, m2)) hi = m2;
    else lo = m1;
  }
  return (lo + hi) / 2;
}

/**
 * The proposal as stated: ρ̇ = u · Δv with ONE unit vector u for the whole window (far-field / short
 * walk). Two unknowns, closed-form normal equations. `u` is the least-squares bearing vector, its
 * direction is the bearing and its length is the diagnostic that says whether to believe it.
 *
 * @param {{dx:number, dy:number, rhoDot:number}[]} pairs relative velocity and range rate, same instant
 * @param {object} [opts] overrides for VB_CONSTANTS
 */
export function solveFarField(pairs, opts = {}) {
  const c = { ...VB_CONSTANTS, ...opts };
  const n = pairs.length;
  const out = {
    verdict: 'refuse',
    reason: 'too_few_pairs',
    bearingDeg: null,
    sigmaDeg: null,
    concentration: null,
    diversity: null,
    residualRms: null,
    n,
  };
  if (n < c.minPairs) return out;
  const gate = motionGate(pairs, c);
  if (gate) return { ...out, reason: gate };

  let a11 = 0, a12 = 0, a22 = 0, b1 = 0, b2 = 0;
  for (const p of pairs) {
    a11 += p.dx * p.dx;
    a12 += p.dx * p.dy;
    a22 += p.dy * p.dy;
    b1 += p.dx * p.rhoDot;
    b2 += p.dy * p.rhoDot;
  }
  const trace = a11 + a22;
  const disc = Math.sqrt(Math.max((a11 - a22) * (a11 - a22) + 4 * a12 * a12, 0));
  const lambdaMax = (trace + disc) / 2;
  const lambdaMin = (trace - disc) / 2;
  const diversity = lambdaMax > 0 ? Math.max(lambdaMin, 0) / lambdaMax : 0;
  out.diversity = diversity;

  const det = a11 * a22 - a12 * a12;
  if (!(det > 0) || diversity < c.minDiversity) {
    out.reason = 'degenerate_geometry';
    return out;
  }

  const ux = (a22 * b1 - a12 * b2) / det;
  const uy = (a11 * b2 - a12 * b1) / det;
  const concentration = Math.sqrt(ux * ux + uy * uy);
  out.concentration = concentration;

  let ssr = 0;
  for (const p of pairs) {
    const r = p.rhoDot - (ux * p.dx + uy * p.dy);
    ssr += r * r;
  }
  out.residualRms = Math.sqrt(ssr / n);

  if (!(concentration >= c.minConcentration)) {
    out.reason = 'weak_concentration';
    return out;
  }

  // Covariance of u from the linear model, then the bearing variance by the delta method:
  // g = ∂θ/∂u = (uy, −ux)/|u|², and with t = (−uy, ux)/|u| that is varT/|u|².
  const dof = Math.max(n - 2, 1);
  const variance = ssr / dof;
  const c11 = (variance * a22) / det;
  const c12 = (-variance * a12) / det;
  const c22 = (variance * a11) / det;
  const tx = -uy / concentration;
  const ty = ux / concentration;
  const varT = tx * tx * c11 + 2 * tx * ty * c12 + ty * ty * c22;
  const sigmaRad = Math.sqrt(Math.max(varT, 0)) / concentration;
  const sigmaDeg = sigmaRad * DEG_PER_RAD;

  out.bearingDeg = bearingOfVector(ux, uy);
  out.sigmaDeg = sigmaDeg;
  if (!(sigmaDeg <= c.maxSigmaDeg)) {
    out.reason = 'uncertain';
    return out;
  }

  out.verdict = 'ok';
  out.reason = '';
  return out;
}

/**
 * Cost of a candidate bearing for the near-field model.
 *
 * The candidate is the bearing AT THE MIDDLE SAMPLE of the window (`mid = (n-1)>>1`, an integer in every
 * port). From that one hypothesis the peer track is reconstructed outward in both directions — forward
 * using w = Δv + v_self, backward using the same relation with a minus sign — and every reconstruction is
 * snapped onto the measured range at its own sample, so range error stays radial and range rate stays the
 * only thing that sets the angle. Cost is the sum of (ρ̇ − r̂·Δv)².
 *
 * Why the middle and not the first or last sample: the answer has to be a bearing for ONE instant, and the
 * middle is the instant the window is least uncertain about. Reporting the first sample's bearing makes the
 * arrow as old as the window; reporting the last makes it an extrapolation. Both are errors of the design,
 * not of the physics, and one of them is worth 26 deg at 4 m for two people converging (see §5.3).
 *
 * @param {{t:number, px:number, py:number, rho:number, dx:number, dy:number, rhoDot:number}[]} pairs
 * @param {number} bearingDeg the bearing at the middle sample
 * @param {number} [bound] return +Infinity as soon as the running sum exceeds this (branch and bound;
 *        the arithmetic of any surviving candidate is unchanged, so results are bit-identical)
 */
export function nearFieldCost(pairs, bearingDeg, bound = Infinity) {
  const n = pairs.length;
  if (n === 0) return Infinity;
  const mid = (n - 1) >> 1;
  const theta = bearingDeg * RAD_PER_DEG;
  const p0 = pairs[mid];
  const sx = Math.sin(theta);
  const sy = Math.cos(theta);
  let qx = p0.px + p0.rho * sx;
  let qy = p0.py + p0.rho * sy;
  let cost = p0.rhoDot - (sx * p0.dx + sy * p0.dy);
  cost *= cost;
  if (cost > bound) return Infinity;

  // forward: w = Δv + v_self at the sample we are leaving
  for (let k = mid + 1; k < n; k += 1) {
    const prev = pairs[k - 1];
    const p = pairs[k];
    const dt = p.t - prev.t;
    if (!(dt > 0)) return Infinity;
    const vx = (p.px - prev.px) / dt;
    const vy = (p.py - prev.py) / dt;
    qx += (prev.dx + vx) * dt;
    qy += (prev.dy + vy) * dt;
    let ex = qx - p.px;
    let ey = qy - p.py;
    const r = Math.sqrt(ex * ex + ey * ey);
    if (!(r > 0)) return Infinity;
    ex /= r;
    ey /= r;
    qx = p.px + p.rho * ex;
    qy = p.py + p.rho * ey;
    const res = p.rhoDot - (ex * p.dx + ey * p.dy);
    cost += res * res;
    if (cost > bound) return Infinity;
  }

  // backward: the same relation, run the other way
  qx = p0.px + p0.rho * sx;
  qy = p0.py + p0.rho * sy;
  for (let k = mid - 1; k >= 0; k -= 1) {
    const cur = pairs[k];
    const nxt = pairs[k + 1];
    const dt = nxt.t - cur.t;
    if (!(dt > 0)) return Infinity;
    const vx = (nxt.px - cur.px) / dt;
    const vy = (nxt.py - cur.py) / dt;
    qx -= (cur.dx + vx) * dt;
    qy -= (cur.dy + vy) * dt;
    let ex = qx - cur.px;
    let ey = qy - cur.py;
    const r = Math.sqrt(ex * ex + ey * ey);
    if (!(r > 0)) return Infinity;
    ex /= r;
    ey /= r;
    qx = cur.px + cur.rho * ex;
    qy = cur.py + cur.rho * ey;
    const res = cur.rhoDot - (ex * cur.dx + ey * cur.dy);
    cost += res * res;
    if (cost > bound) return Infinity;
  }
  return cost;
}

/**
 * Near-field bearing: the same equation (1) but with r̂ rebuilt for every sample, which is what makes
 * it valid at 1-5 m. One unknown, so a grid search is enough; the second-best basin at least
 * `mirrorSeparationDeg` away is compared so an exact mirror (stationary peer, straight walk) is
 * reported as ambiguous instead of picking a side at random.
 *
 * @param {{t:number, px:number, py:number, rho:number, dx:number, dy:number, rhoDot:number}[]} pairs
 * @param {object} [opts] overrides for VB_CONSTANTS
 */
export function solveNearField(pairs, opts = {}) {
  const c = { ...VB_CONSTANTS, ...opts };
  const n = pairs.length;
  const out = {
    verdict: 'refuse',
    reason: 'too_few_pairs',
    bearingDeg: null,
    sigmaDeg: null,
    mirrorGap: null,
    residualRms: null,
    n,
  };
  if (n < c.minPairs) return out;
  const gate = motionGate(pairs, c);
  if (gate) return { ...out, reason: gate };

  const step = c.nearFieldGridDeg;
  let bestDeg = 0;
  let bestCost = Infinity;
  for (let a = 0; a < 360; a += step) {
    // Branch and bound: a candidate already worse than the incumbent cannot win, and the partial sum only
    // grows, so the grid minimum found this way is bit-identical to the exhaustive one.
    const cost = nearFieldCost(pairs, a, bestCost);
    if (cost < bestCost) {
      bestCost = cost;
      bestDeg = a;
    }
  }

  // Ternary refinement inside the winning cell. The cost is smooth in the bearing, so this converges;
  // the grid has already chosen the basin, which is the part a local method alone cannot do.
  const theta = wrap360(refineCell(pairs, bestDeg, step, c.nearFieldRefineIters));
  const cost1 = nearFieldCost(pairs, theta);
  out.bearingDeg = theta;
  out.residualRms = Math.sqrt(cost1 / n);

  // The mirror check has to refine the OTHER basin before comparing, or it compares a refined minimum
  // against a raw grid sample and never sees the twin: with noiseless data the winner's cost is ~1e-9 and
  // the grid point nearest the mirror minimum is ~1e-3, a factor of a million apart for two hypotheses the
  // data cannot tell apart. That bug is what this comment replaces.
  let runnerSeed = null;
  let runnerCost = Infinity;
  for (let a = 0; a < 360; a += step) {
    if (Math.abs(wrap180(a - theta)) <= c.mirrorSeparationDeg) continue;
    const cost = nearFieldCost(pairs, a, runnerCost);
    if (cost < runnerCost) {
      runnerCost = cost;
      runnerSeed = a;
    }
  }
  if (runnerSeed == null) {
    out.mirrorGap = null;
  } else {
    const rival = wrap360(refineCell(pairs, runnerSeed, step, c.nearFieldRefineIters));
    const rivalCost = nearFieldCost(pairs, rival);
    if (Math.abs(wrap180(rival - theta)) <= c.mirrorSeparationDeg) {
      out.mirrorGap = null; // the same basin, not a twin
    } else {
      out.mirrorGap = rivalCost - cost1;
      if (out.mirrorGap <= c.ambiguousCostRatio * cost1 + 1e-12) {
        out.reason = 'mirror_ambiguous';
        return out;
      }
    }
  }

  // Curvature of the cost at the minimum, from which var(θ) = 2σ²/C''.
  //
  // NOT from a three-point second difference. C(θ±1°) − 2C(θ) is a difference of three noisy numbers, and
  // dividing it by h² = 3·10⁻⁴ amplifies that noise by 3000: measured against a cost floor of ~3, the
  // curvature came out ~2000 instead of its true ~260, i.e. σ_θ was under-reported by a factor of ~3 and
  // the uncertainty gate waved through bearings that were 45 deg wrong. The failure is in the optimistic
  // direction, which is the direction that reaches a user as a confident lie.
  //
  // Instead, sample the cost at ±1, ±2, ±3 degrees and least-squares fit c = a + bδ + qδ². On the symmetric
  // grid δ = −3..3 the normal equations decouple and q = (Σcδ² − 4Σc)/84 exactly, with ~8x less noise in
  // the curvature than the three-point difference. Ports must use the same seven samples and the same
  // closed form: this number decides whether an arrow is drawn at all.
  let sumC = cost1;
  let sumCd2 = 0;
  for (let d = 1; d <= 3; d += 1) {
    for (const sgn of [-1, 1]) {
      const c = nearFieldCost(pairs, theta + sgn * d);
      sumC += c;
      sumCd2 += c * d * d;
    }
  }
  const q = (sumCd2 - 4 * sumC) / 84;
  const curvature = 2 * q * DEG_PER_RAD * DEG_PER_RAD;
  const sigma2 = cost1 / Math.max(n - 1, 1);
  if (!(curvature > 1e-12)) {
    out.reason = 'uncertain';
    return out;
  }
  const sigmaDeg = Math.sqrt((2 * sigma2) / curvature) * DEG_PER_RAD;
  out.sigmaDeg = sigmaDeg;
  if (!(sigmaDeg <= c.maxSigmaDeg)) {
    out.reason = 'uncertain';
    return out;
  }
  // Noise first, then geometry: the sigma gate above answers "this window is too noisy", which is a
  // different and more specific complaint than "these data fit two bearings equally well". The twin is
  // therefore compared last, so a merely noisy window still reports `uncertain`.
  // DIRFRAME (task b38e79f6): the REFLECTION twin, compared explicitly. See `mirrorTwinFloorDeg`: the
  // runner-up scan above skips everything within `mirrorSeparationDeg` of the winner, and a constant-velocity
  // walk places the twin `2 * |theta - axis|` from it — so it is blind exactly where the twin is. The
  // reflection about the delta-v axis is the model's exact twin (every residual is rho_dot - r_hat . delta_v,
  // so parallel delta-v directions make the cost invariant under that reflection), not a heuristic.
  {
    let axisX = 0;
    let axisY = 0;
    for (const p of pairs) {
      if (Number.isFinite(p.dx)) axisX += p.dx;
      if (Number.isFinite(p.dy)) axisY += p.dy;
    }
    if (Math.hypot(axisX, axisY) > 0) {
      const axisDeg = wrap360(Math.atan2(axisX, axisY) * DEG_PER_RAD);
      const twin = wrap360(2 * axisDeg - theta);
      if (Math.abs(wrap180(twin - theta)) > c.mirrorTwinFloorDeg) {
        const twinCost = nearFieldCost(pairs, twin);
        if (twinCost - cost1 <= c.ambiguousCostRatio * cost1 + 1e-12) {
          out.reason = 'mirror_ambiguous';
          out.mirrorGap = twinCost - cost1;
          return out;
        }
      }
    }
  }

  out.verdict = 'ok';
  out.reason = '';
  return out;
}

/**
 * Both solvers on one window. The sims and the vectors both drive this, so a case can never show a
 * flattering number from one solver and a flattering refusal from the other.
 */
export function solveBoth(pairs, opts = {}) {
  return {
    far: solveFarField(pairs, opts),
    near: solveNearField(pairs, opts),
  };
}

// ---------------------------------------------------------------------------------------------------
// UWB-DIRECTION-ALGO (563ada23): the one entry point a platform port should call
// ---------------------------------------------------------------------------------------------------

/**
 * Recover a bearing for ONE window, given whatever the UWB session could measure.
 *
 * This is the function the platform ports call, and the reason it exists as one function rather than as
 * "call solveNearField and remember the gates" is that the gate order is the algorithm. Every refusal below
 * is a thing a user would otherwise be shown as an arrow.
 *
 * The input is deliberately plain data — no session objects, no SDK types, no clock:
 *
 *   pairs    the (Δv, ρ̇) window, as `relativeVelocities()` / `windowedRangeRate()` produce it. Each pair may
 *            optionally carry `vSelfX/vSelfY` and `vPeerX/vPeerY` (both parties' own velocities); without
 *            them the two "nobody moved" refusals cannot run and the estimator says so rather than guessing.
 *   native   the platform's own direction measurement for the same instant, `{bearingDeg, sigmaDeg}`, or
 *            null when there is none. UWB gives one only while a session runs and its sigma is what decides
 *            whether it is worth drawing — NOT whether it exists. A `sigmaDeg` above `nativeMaxSigmaDeg`
 *            (25 deg) means the native arrow is replaced, which is exactly the "unreliable near the FOV
 *            edge" case.
 *   ranging  `{source, sigmaRangeM}` — the ranging source's declared 1-sigma. Absent ⇒ no gate (the caller
 *            vouches for its own ranges). UWB declares ~0.01-0.10 m; 1.0 m is the last value worth solving.
 *   clock    `{offsetMs, boundMs}` — the inter-phone offset and the round-trip-derived bound on it. A
 *            MISSING bound is a refusal: see maxClockOffsetMs. `{boundMs: 0}` is a caller that really did
 *            synchronise.
 *
 * Verdict 'ok' means: draw this arrow. Verdict 'refuse' means: say "look around". There is no third state
 * and no numeric bearing on a refusal — that is the whole contract.
 *
 * `source` reports WHICH measurement was drawn: 'native' (the platform's own direction), 'velocity' (the
 * near-field solve over UWB range + both velocities), or 'none'. `refusals` carries the reason each branch
 * declined, so a UI can distinguish "UWB has no direction and you are standing still" from "the session is
 * fine, the peer is too far".
 *
 * @param {{pairs?:object[], native?:{bearingDeg:number, sigmaDeg:number}|null,
 *          ranging?:{source?:string, sigmaRangeM?:number}|null,
 *          clock?:{offsetMs?:number, boundMs?:number}|null}} input
 * @param {object} [opts] overrides for VB_CONSTANTS
 */
export function recoverBearing(input, opts = {}) {
  const c = { ...VB_CONSTANTS, ...opts };
  const src = input ?? {};
  const pairs = Array.isArray(src.pairs) ? src.pairs : [];
  const native = src.native ?? null;

  // The native direction is preferred whenever its OWN declared sigma is inside the wedge gate. Presence is
  // not evidence: on our phones direction arrives only with camera assistance, and when it does arrive it is
  // the least reliable measurement in the system near the FOV edge — which is the case this task exists for.
  const nativeUsable = Boolean(
    native
    && Number.isFinite(native.bearingDeg)
    && Number.isFinite(native.sigmaDeg)
    && native.sigmaDeg >= 0
    && native.sigmaDeg <= Math.min(c.nativeMaxSigmaDeg, c.maxSigmaDeg),
  );

  const refusals = { native: nativeUsable ? '' : (native ? 'native_uncertain' : 'native_absent'), velocity: '' };
  let velocity = null;

  if (pairs.length < c.minPairs) {
    refusals.velocity = 'too_few_pairs';
  } else {
    const gate = rangingGate(src.ranging, c) || clockGate(src.clock, c) || motionGate(pairs, c);
    if (gate) {
      refusals.velocity = gate;
    } else {
      velocity = solveNearField(pairs, c);
      refusals.velocity = velocity.verdict === 'ok' ? '' : (velocity.reason || 'uncertain');
    }
  }

  const base = {
    verdict: 'refuse',
    reason: '',
    bearingDeg: null,
    sigmaDeg: null,
    source: 'none',
    nativeUsable,
    refusals,
    stats: motionStats(pairs),
  };

  if (nativeUsable) {
    return {
      ...base,
      verdict: 'ok',
      bearingDeg: wrap360(native.bearingDeg),
      sigmaDeg: native.sigmaDeg,
      source: 'native',
    };
  }
  if (velocity && velocity.verdict === 'ok') {
    return {
      ...base,
      verdict: 'ok',
      bearingDeg: velocity.bearingDeg,
      sigmaDeg: velocity.sigmaDeg,
      source: 'velocity',
    };
  }
  return { ...base, reason: refusals.velocity || 'too_few_pairs' };
}

/**
 * Piecewise-linear lookup of a velocity stream at instant `t`, with the two refusals a real receiver must
 * make: a gap wider than `maxGapMs` is not interpolated across, and a sample older than `maxAgeMs` is not
 * used. Clamping the ends (rather than extrapolating) is deliberate: extrapolating a walker's velocity is how
 * a receiver invents acceleration it never measured.
 *
 * @param {{t:number, x:number, y:number}[]} samples ascending in `t` (seconds)
 * @param {number} t seconds
 * @param {{maxAgeMs?:number, maxGapMs?:number, assumeSigmaMps?:number}} [opts]
 * @returns {{verdict:'ok'|'refuse', reason:string, x:number, y:number, sigmaMps:number}}
 */
export function velocityAt(samples, t, opts = {}) {
  const maxAge = (opts.maxAgeMs ?? 500) / 1000;
  const maxGap = (opts.maxGapMs ?? 1000) / 1000;
  const assume = Number.isFinite(opts.assumeSigmaMps) ? opts.assumeSigmaMps : 0;
  const refuse = (reason) => ({ verdict: 'refuse', reason, x: NaN, y: NaN, sigmaMps: NaN });
  if (!Array.isArray(samples) || samples.length === 0) return refuse('no_velocity_samples');
  const first = samples[0];
  const last = samples[samples.length - 1];
  const clamp = (s, reason) => ({ verdict: 'ok', reason, x: s.x, y: s.y, sigmaMps: s.sigmaMps ?? assume });
  if (t <= first.t) return first.t - t > maxAge ? refuse('stale') : clamp(first, 'clamped_first');
  if (t >= last.t) return t - last.t > maxAge ? refuse('stale') : clamp(last, 'clamped_last');
  for (let i = 1; i < samples.length; i += 1) {
    const a = samples[i - 1];
    const b = samples[i];
    if (t > b.t) continue;
    const gap = b.t - a.t;
    if (gap > maxGap) return refuse('gap_too_wide');
    if (!(gap > 0)) return clamp(a, 'duplicate_instant');
    const f = (t - a.t) / gap;
    return {
      verdict: 'ok',
      reason: 'interpolated',
      x: a.x + (b.x - a.x) * f,
      y: a.y + (b.y - a.y) * f,
      sigmaMps: Math.max(a.sigmaMps ?? assume, b.sigmaMps ?? assume),
    };
  }
  return refuse('stale');
}

/**
 * THE entry point for a platform that has peer range and its own velocity (UWB-DIRECTION-ALGO, 563ada23).
 *
 * This is the function named in the task: peer range samples in, a bearing plus a sigma or an explicit REFUSE
 * out. It exists so a port never has to re-derive the pipeline — differencing the ranges, pairing them with the
 * velocities, applying the gates in the right order — because each of those steps has a failure mode that
 * produces a confident wrong arrow rather than an error.
 *
 * `peerVel` is optional and `null` means "the peer did not send a velocity": the peer is then treated as
 * stationary, which is the ordinary Find case (you walk, they stand still). That assumption is NOT free — an
 * unmodelled walking peer is exactly the thing that makes an arrow lie — so it is charged to the declared
 * uncertainty as `peerStationarySigmaMps` and the motion gate then refuses more often. Say `peerStationarySigmaMps: 0`
 * only if you actually know the peer is not moving.
 *
 *   const out = solveBearingFromRangeRate({
 *     ranges:  [{t: 0.0, rho: 4.02}, {t: 0.25, rho: 3.91}, ...],   // peer range, metres, ascending t
 *     selfVel: [{t: 0.0, x: 0.1, y: 1.29, sigmaMps: 0.08}, ...],   // MY velocity: x east, y north, m/s
 *     peerVel: null,                                               // neutral
 *     ranging: { source: 'uwb', sigmaRangeM: 0.05 },
 *     clock:   { offsetMs: 0, boundMs: 10 },                       // from the ranging round trip
 *   });
 *   if (out.verdict === 'ok') draw(out.bearingDeg, out.sigmaDeg); else lookAround(out.reason);
 *
 * @param {{ranges: {t:number, rho:number}[],
 *          selfVel: {t:number, x:number, y:number, sigmaMps?:number}[],
 *          peerVel?: {t:number, x:number, y:number, sigmaMps?:number}[]|null,
 *          window?: number, peerStationarySigmaMps?: number, selfSigmaMps?: number,
 *          native?: {bearingDeg:number, sigmaDeg:number}|null,
 *          ranging?: {source?:string, sigmaRangeM?:number}|null,
 *          clock?: {offsetMs?:number, boundMs?:number}|null}} input
 * @param {object} [opts] overrides for VB_CONSTANTS
 */
export function solveBearingFromRangeRate(input, opts = {}) {
  const c = { ...VB_CONSTANTS, ...opts };
  const src = input ?? {};
  const ranges = Array.isArray(src.ranges) ? src.ranges : [];
  const window = Number.isFinite(src.window) ? src.window : 3;
  const selfSigma = Number.isFinite(src.selfSigmaMps) ? src.selfSigmaMps : 0.08;
  const peerSigma = Number.isFinite(src.peerStationarySigmaMps) ? src.peerStationarySigmaMps : 0.3;

  const empty = {
    verdict: 'refuse',
    reason: '',
    bearingDeg: null,
    sigmaDeg: null,
    source: 'none',
    nPairs: 0,
    refusals: { native: '', velocity: '' },
  };
  if (window < 3 || window % 2 === 0) return { ...empty, reason: 'bad_window' };
  if (src.peerVel != null && (!Array.isArray(src.peerVel) || src.peerVel.length === 0)) {
    return { ...empty, reason: 'no_velocity_samples' };
  }

  const half = (window - 1) / 2;
  const pairs = [];
  let refuseReason = '';
  for (let k = half; k < ranges.length - half; k += 1) {
    const rhoDot = windowedRangeRate(ranges, k, window);
    if (!Number.isFinite(rhoDot)) continue;
    const t = ranges[k].t;
    const self = velocityAt(src.selfVel, t, { assumeSigmaMps: selfSigma });
    if (self.verdict !== 'ok') { refuseReason = self.reason; continue; }
    let peer;
    if (src.peerVel == null) {
      peer = { verdict: 'ok', reason: 'neutral', x: 0, y: 0, sigmaMps: peerSigma };
    } else {
      peer = velocityAt(src.peerVel, t, { assumeSigmaMps: peerSigma });
      if (peer.verdict !== 'ok') { refuseReason = peer.reason; continue; }
    }
    const dx = peer.x - self.x;
    const dy = peer.y - self.y;
    pairs.push({
      t,
      px: NaN,
      py: NaN,
      rho: ranges[k].rho,
      dx,
      dy,
      rhoDot,
      sigmaDv: Math.sqrt(self.sigmaMps * self.sigmaMps + peer.sigmaMps * peer.sigmaMps),
      vSelfX: self.x,
      vSelfY: self.y,
      vPeerX: peer.x,
      vPeerY: peer.y,
    });
  }

  if (pairs.length < c.minPairs) {
    const out = recoverBearing({ pairs: [], native: src.native, ranging: src.ranging, clock: src.clock }, c);
    return { ...out, reason: out.reason || refuseReason || 'too_few_pairs', nPairs: pairs.length };
  }

  // The near-field cost function needs each sample's own position (`px`, `py`) to rebuild the peer track
  // outward from the middle sample. The finder's position is NOT supplied by a range-only caller, so it is
  // integrated from the self velocity — which is exactly what a phone does with PDR, and the reason `selfVel`
  // is compulsory rather than nice to have: without a position track the near-field model degrades to the
  // far-field one, whose constant-r̂ bias is the 0%-within-20° result this whole task exists to replace.
  const mid = (pairs.length - 1) >> 1;
  const origin = mid;
  pairs[origin].px = 0;
  pairs[origin].py = 0;
  for (let k = origin + 1; k < pairs.length; k += 1) {
    const dt = pairs[k].t - pairs[k - 1].t;
    pairs[k].px = pairs[k - 1].px + pairs[k - 1].vSelfX * dt;
    pairs[k].py = pairs[k - 1].py + pairs[k - 1].vSelfY * dt;
  }
  for (let k = origin - 1; k >= 0; k -= 1) {
    const dt = pairs[k + 1].t - pairs[k].t;
    pairs[k].px = pairs[k + 1].px - pairs[k + 1].vSelfX * dt;
    pairs[k].py = pairs[k + 1].py - pairs[k + 1].vSelfY * dt;
  }

  const out = recoverBearing({ pairs, native: src.native, ranging: src.ranging, clock: src.clock }, c);
  return { ...out, nPairs: pairs.length };
}
