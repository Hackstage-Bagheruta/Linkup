/**
 * RADAR-WALK-1 (F8, task 8f2993c9): the walk-aperture *track source* for Find, built from pedestrian dead
 * reckoning (step counting) instead of GPS.
 *
 * Why this exists: `estimateFromWalk` needs the finder's own track to have a ~8 m aperture
 * (`RSSI_EST.minTrackApertureM`) before it will answer at all. Indoors a GPS track carries 30–65 m of error,
 * so it cannot supply that aperture honestly — the swallowed RSSI-to-position pairing produces a confident,
 * wrong answer. That is why `estimateFromWalk` is documented as "track source agnostic": it takes whatever
 * track it is handed. This module builds the better track indoors, from steps.
 *
 * Scope discipline (deliberate, and reviewed):
 *  - it does NOT reimplement the two-slope warmth maths or the F1 RSSI bound — those are settled and guarded
 *    elsewhere (`core/signal/cal2_rssi.mjs`, `rssiUpperBoundM`/`rssiContradictsGps` in `radar.mjs`);
 *  - it does NOT change the plot: walk aperture is a separate input, so `radar6_vectors.json` (64 plot cases,
 *    15 log_bucket entries) is untouched, and `walk.test.mjs` pins those numbers so a stray edit is caught;
 *  - it is pure and dependency-free, so both ports can replay the same vectors.
 *
 * Model: one step advances the track by `stepLengthMeters(cadence)` along the heading smoothed over the last
 * few steps. Step length is a cadence-linear approximation of the height-normalised gait models (0.7 m at 100
 * steps/min, ±0.004 m per step/min, clamped) — deliberately not a per-user calibration: we have no training
 * data, and claiming one would be fiction.
 *
 * Accuracy: a PDR fix's uncertainty grows with distance walked (step-length scale error plus heading drift),
 * reported as `accM = clamp(minAccM + lengthM * accGrowthPerM, minAccM, maxAccM)`. Without any heading source
 * the *length* is still trustworthy but the *direction* is not, so the track is marked degraded and every
 * point carries `noHeadingAccM`.
 */

import { haversineMeters, normalizeDegrees } from './radar.mjs';

const DEG_TO_RAD = Math.PI / 180;

function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v));
}

function isFiniteNumber(v) {
  return Number.isFinite(v);
}

function isValidCoord(lat, lon) {
  return isFiniteNumber(lat) && isFiniteNumber(lon) && lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180;
}

export const WALK = Object.freeze({
  /** Frozen Earth radius matching RADAR-3 / RADAR-6 / RSSI-EST (`R = 6371000 m`). */
  earthRadiusM: 6_371_000,
  /** Reference step length (m) at [cadenceRefStepsPerMin]. */
  stepLengthM: 0.7,
  /** Cadence at which [stepLengthM] applies (steps/min). */
  cadenceRefStepsPerMin: 100,
  /** Change in step length per step/min away from the reference (m). */
  stepLengthPerCadenceM: 0.004,
  minStepLengthM: 0.45,
  maxStepLengthM: 0.95,
  /** Cadence assumed when the source does not report one. */
  defaultCadenceStepsPerMin: 100,
  /** Trailing headings averaged into the walk direction (circular mean; 1 = no smoothing). */
  headingSmoothingSteps: 3,
  /** Fewer steps than this is jitter, not a walk worth a track. */
  minStepsForTrack: 4,
  /**
   * Aperture hysteresis (Schmitt trigger), in metres.
   *
   * Open at `RSSI_EST.minTrackApertureM` (8.0) **plus a margin**, close at [apertureCloseM]. Two reasons:
   *  - a single threshold makes the aperture "breathe": a noisy aperture sitting on the requirement flips the
   *    estimate on and off tick after tick, which is the UI flicker the hysteresis exists to stop;
   *  - the margin absorbs the difference between this module's haversine aperture and `estimateFromWalk`'s
   *    local-tangent-plane aperture. Without it the gate could open on 8.01 m and the estimator still refuse,
   *    which is the worst of both worlds: we would have decided we have a track and get no answer.
   * `walk.test.mjs` asserts `apertureOpenM > RSSI_EST.minTrackApertureM` and that an open gate always yields
   * an answer, so this stays true if the estimator's requirement ever moves.
   */
  apertureOpenM: 8.5,
  apertureCloseM: 6.5,
  /** PDR accuracy model (see the module comment). */
  minAccM: 3.0,
  accGrowthPerM: 0.12,
  maxAccM: 25.0,
  /** Reported accuracy when no heading source exists at all: length known, direction not. */
  noHeadingAccM: 25.0,
  /** A GPS track may stand in only when it is genuinely good (F6 outdoor quality), never as a last resort. */
  maxGpsAccM: 10.0,
});

/** Why a track is missing or degraded — exact strings, replayed by the vectors and the ports. */
export const WALK_REASON = Object.freeze({
  ok: 'ok',
  noStepSource: 'no_step_source',
  tooFewSteps: 'too_few_steps',
  noStartPosition: 'no_start_position',
  noHeading: 'no_heading',
  belowAperture: 'below_aperture',
});

/**
 * Why the GPS fallback was not used — a separate axis from [WALK_REASON] on purpose: `reason` always explains
 * the dead-reckoned track ("no step source" / "walked but not far enough"), `fallback` explains the GPS
 * substitute. Conflating them produced two different reasons for the same missing-sensor situation.
 */
export const WALK_FALLBACK = Object.freeze({
  none: null,
  indoor: 'indoor',
  poorAccuracy: 'poor_accuracy',
  noFix: 'no_fix',
});

/**
 * Step length for a cadence, in metres.
 *
 * @param {number} [cadenceStepsPerMin]
 * @returns {number} metres per step, clamped to `[minStepLengthM, maxStepLengthM]`
 */
export function stepLengthMeters(cadenceStepsPerMin = WALK.defaultCadenceStepsPerMin) {
  const cadence = isFiniteNumber(cadenceStepsPerMin) && cadenceStepsPerMin > 0
    ? cadenceStepsPerMin
    : WALK.defaultCadenceStepsPerMin;
  const length =
    WALK.stepLengthM + (cadence - WALK.cadenceRefStepsPerMin) * WALK.stepLengthPerCadenceM;
  return clamp(length, WALK.minStepLengthM, WALK.maxStepLengthM);
}

function offsetLatLon(lat, lon, headingDeg, distanceM) {
  const rad = headingDeg * DEG_TO_RAD;
  const cosLat = Math.cos(lat * DEG_TO_RAD);
  const dLat = ((distanceM * Math.cos(rad)) / WALK.earthRadiusM) * (180 / Math.PI);
  const dLon = cosLat === 0 ? 0 : ((distanceM * Math.sin(rad)) / (WALK.earthRadiusM * cosLat)) * (180 / Math.PI);
  return { lat: lat + dLat, lon: lon + dLon };
}

/** Circular mean of headings (deg), so 359° and 1° average to 0°, not 180°. */
function circularMeanDeg(headings) {
  let sumSin = 0;
  let sumCos = 0;
  for (const h of headings) {
    sumSin += Math.sin(h * DEG_TO_RAD);
    sumCos += Math.cos(h * DEG_TO_RAD);
  }
  if (sumSin === 0 && sumCos === 0) return null;
  return normalizeDegrees((Math.atan2(sumSin, sumCos) * 180) / Math.PI);
}

/** Total path length of a lat/lon track, in metres. */
export function trackLengthMeters(track) {
  if (!Array.isArray(track) || track.length < 2) return 0;
  let total = 0;
  for (let i = 1; i < track.length; i += 1) {
    total += haversineMeters(track[i - 1].lat, track[i - 1].lon, track[i].lat, track[i].lon);
  }
  return total;
}

/**
 * Track aperture: the maximum pairwise separation, which is exactly the quantity `estimateFromWalk` compares
 * against `RSSI_EST.minTrackApertureM`. Kept identical in definition on purpose.
 */
export function trackApertureMeters(track) {
  if (!Array.isArray(track) || track.length < 2) return 0;
  let apertureM = 0;
  for (let i = 0; i < track.length; i += 1) {
    for (let j = i + 1; j < track.length; j += 1) {
      const d = haversineMeters(track[i].lat, track[i].lon, track[j].lat, track[j].lon);
      if (d > apertureM) apertureM = d;
    }
  }
  return apertureM;
}

/**
 * Builds a dead-reckoned track from step events.
 *
 * @param {Array<{t?: number, at?: number, tSec?: number, headingDeg?: number, cadenceStepsPerMin?: number}>} steps
 * @param {{start?: {lat: number, lon: number}, defaultHeadingDeg?: number, headingSmoothingSteps?: number}} [opts]
 * @returns {{track: Array<{t: number, lat: number, lon: number, accM: number}>, lengthM: number,
 *            stepsUsed: number, degraded: boolean, reason: string}}
 */
export function walkTrackFromSteps(steps, opts = {}) {
  const empty = (reason, extra = {}) => ({
    track: [],
    lengthM: 0,
    stepsUsed: 0,
    degraded: true,
    reason,
    ...extra,
  });

  // No step source at all: an old device without TYPE_STEP_DETECTOR / CMPedometer.isStepCountingAvailable,
  // or ACTIVITY_RECOGNITION / motion permission denied. This must be a *reason*, not an exception and not a
  // silently crooked track — the caller has to be able to say something honest in the UI.
  if (!Array.isArray(steps) || steps.length === 0) return empty(WALK_REASON.noStepSource);

  const start = opts.start;
  if (!start || !isValidCoord(start.lat, start.lon)) return empty(WALK_REASON.noStartPosition);

  const clean = [];
  for (const step of steps) {
    const t = isFiniteNumber(step?.t) ? step.t : isFiniteNumber(step?.at) ? step.at : step?.tSec;
    if (!isFiniteNumber(t)) continue;
    clean.push({
      t,
      headingDeg: isFiniteNumber(step?.headingDeg) ? normalizeDegrees(step.headingDeg) : null,
      cadence: isFiniteNumber(step?.cadenceStepsPerMin) ? step.cadenceStepsPerMin : null,
    });
  }
  if (clean.length < WALK.minStepsForTrack) return empty(WALK_REASON.tooFewSteps);
  clean.sort((a, b) => a.t - b.t);

  const hasHeading = clean.some((s) => s.headingDeg != null);
  const smoothing = Math.max(1, Math.floor(isFiniteNumber(opts.headingSmoothingSteps)
    ? opts.headingSmoothingSteps
    : WALK.headingSmoothingSteps));
  const fallbackHeading = isFiniteNumber(opts.defaultHeadingDeg)
    ? normalizeDegrees(opts.defaultHeadingDeg)
    : 0;

  const track = [];
  let lat = start.lat;
  let lon = start.lon;
  let lengthM = 0;
  let lastHeading = fallbackHeading;
  const recentHeadings = [];

  for (let i = 0; i < clean.length; i += 1) {
    const step = clean[i];
    if (step.headingDeg != null) {
      recentHeadings.push(step.headingDeg);
      if (recentHeadings.length > smoothing) recentHeadings.shift();
      const smoothed = circularMeanDeg(recentHeadings);
      if (smoothed != null) lastHeading = smoothed;
    }
    const distance = stepLengthMeters(step.cadence);
    lengthM += distance;
    const next = offsetLatLon(lat, lon, lastHeading, distance);
    lat = next.lat;
    lon = next.lon;
    const accM = hasHeading
      ? clamp(WALK.minAccM + lengthM * WALK.accGrowthPerM, WALK.minAccM, WALK.maxAccM)
      : WALK.noHeadingAccM;
    track.push({ t: step.t, lat, lon, accM });
  }

  return {
    track,
    lengthM,
    stepsUsed: clean.length,
    degraded: !hasHeading,
    reason: hasHeading ? WALK_REASON.ok : WALK_REASON.noHeading,
  };
}

/**
 * The fresh state of the aperture gate. `open` starts false: nothing has been walked yet.
 *
 * @returns {{open: boolean}}
 */
export function newApertureGate() {
  return { open: false };
}

/**
 * One step of the aperture hysteresis. Pure: returns the next state plus what happened, so the ports can keep
 * the state in whatever field they already have.
 *
 * Open at `apertureOpenM`, stay open until the aperture falls below `apertureCloseM`, hold in between. A noisy
 * aperture sitting on the threshold therefore produces one transition instead of a flicker per sample.
 *
 * @param {{open: boolean}} state
 * @param {number} apertureM
 * @param {{openM?: number, closeM?: number}} [opts]
 * @returns {{state: {open: boolean}, opened: boolean, closed: boolean}}
 */
export function apertureGateStep(state, apertureM, opts = {}) {
  const openM = isFiniteNumber(opts.openM) ? opts.openM : WALK.apertureOpenM;
  const closeM = isFiniteNumber(opts.closeM) ? opts.closeM : WALK.apertureCloseM;
  const wasOpen = state?.open === true;
  const a = isFiniteNumber(apertureM) ? apertureM : 0;
  let open = wasOpen;
  if (!wasOpen && a >= openM) open = true;
  else if (wasOpen && a < closeM) open = false;
  return { state: { open }, opened: open && !wasOpen, closed: !open && wasOpen };
}

/** Filters a GPS track down to the points a fallback may use, or null when it is not good enough. */
function usableGpsTrack(track, opts) {
  if (!Array.isArray(track)) return null;
  const maxAccM = isFiniteNumber(opts.maxGpsAccM) ? opts.maxGpsAccM : WALK.maxGpsAccM;
  const out = [];
  for (const p of track) {
    if (!isValidCoord(p?.lat, p?.lon)) continue;
    const t = isFiniteNumber(p?.t) ? p.t : isFiniteNumber(p?.at) ? p.at : p?.tSec;
    if (!isFiniteNumber(t)) continue;
    const accM = isFiniteNumber(p.accM) && p.accM > 0 ? p.accM : Number.POSITIVE_INFINITY;
    if (accM > maxAccM) return null; // one bad fix disqualifies the fallback rather than smuggling error in
    out.push({ t, lat: p.lat, lon: p.lon, accM });
  }
  if (out.length < 2) return null;
  out.sort((a, b) => a.t - b.t);
  return out;
}

/**
 * Chooses the own-track to hand to `estimateFromWalk`, with an explicit degradation ladder.
 *
 * 1. a dead-reckoned track whose gated aperture is open -> `source: 'pdr'`;
 * 2. otherwise a GPS track, but only when it is genuinely good and we are not indoors -> `source: 'gps'`;
 * 3. otherwise nothing, with the reason -> `source: 'none'`.
 *
 * Step 3 is the part that matters in the field: on an old device or with the motion permission denied, the
 * honest answer is "no track yet, walk a few metres", not a ring drawn from a 60 m-error GPS track.
 *
 * @param {{steps?: Array<object>, start?: {lat: number, lon: number}, gpsTrack?: Array<object>, indoor?: boolean}} input
 * @param {object} [opts] forwarded to [walkTrackFromSteps]; `{openM, closeM, maxGpsAccM}` override the gate
 * @param {{open: boolean}} [gateState] previous gate state (pass it back in to keep the hysteresis)
 * @returns {{track: Array<object>, source: 'pdr'|'gps'|'none', apertureM: number, gate: {open: boolean},
 *            degraded: boolean, reason: string, fallback: string|null}}
 */
export function resolveWalkTrack(input = {}, opts = {}, gateState = newApertureGate()) {
  const pdr = walkTrackFromSteps(input.steps, { ...opts, start: input.start ?? opts.start });
  const pdrApertureM = trackApertureMeters(pdr.track);
  const gate = apertureGateStep(gateState, pdrApertureM, opts);

  if (pdr.track.length >= 2 && gate.state.open) {
    return {
      track: pdr.track,
      source: 'pdr',
      apertureM: pdrApertureM,
      gate: gate.state,
      degraded: pdr.degraded,
      reason: pdr.reason,
      fallback: WALK_FALLBACK.none,
    };
  }

  // Walked, but not far enough (yet) to justify an estimate. Keep the reason distinct from "no sensor": the UI
  // copy is different ("keep walking" vs "step counting unavailable").
  const pdrReason = pdr.track.length >= 2 ? WALK_REASON.belowAperture : pdr.reason;

  // Indoors a GPS track cannot substitute for the missing steps: it is refused as a *source*, not merely
  // ignored, so the caller can say why. (F6 owns indoor detection; core never guesses it.)
  if (input.indoor === true) {
    return {
      track: [],
      source: 'none',
      apertureM: pdrApertureM,
      gate: gate.state,
      degraded: true,
      reason: pdrReason,
      fallback: WALK_FALLBACK.indoor,
    };
  }

  const gps = usableGpsTrack(input.gpsTrack, opts);
  if (gps) {
    return {
      track: gps,
      source: 'gps',
      apertureM: trackApertureMeters(gps),
      gate: gate.state,
      degraded: false,
      reason: pdrReason,
      fallback: WALK_FALLBACK.none,
    };
  }

  return {
    track: [],
    source: 'none',
    apertureM: pdrApertureM,
    gate: gate.state,
    degraded: true,
    reason: pdrReason,
    fallback: Array.isArray(input.gpsTrack) && input.gpsTrack.length > 0
      ? WALK_FALLBACK.poorAccuracy
      : WALK_FALLBACK.noFix,
  };
}
