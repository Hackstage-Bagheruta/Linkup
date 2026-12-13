/**
 * FIND-COMPASS (task 877f0fd0, user decision 2026-12-13 "method 2"): the Find screen for ONE friend.
 *
 * Why: the multi-friend radar cannot be precise indoors — several arrows on one ring at 10 m read as noise, and
 * the human lead's decision was to drop it. The Radar tab becomes a list with honest distance labels (F3) and a
 * Find button per friend; Find shows ONE big compass arrow relative to the phone heading (true north, F9).
 *
 * The rule this module exists to protect: **the arrow is shown only when the bearing is known**. That is
 * LOC-FUSE §9 / F2 (`plot.bearingKnown`: d > 2u, both smoothed accuracies ≤ 20 m, RSSI not contradicting the
 * GPS, compass usable). Everything else is `look_around`: the honest "no direction" state, which the UI pairs
 * with the existing FIND-WARMTH warmer/colder (RSSI trend) — never a made-up arrow.
 *
 * This module is pure: it takes the r6 plot the caller already has (`plotR6`/`plotR6Fused`), the current
 * heading, and the previous state; it returns the mode, the relative arrow angle, the label and the precision.
 * No coordinates are emitted, no wire change, nothing to port on the BLE side.
 *
 * Hysteresis, because a signal sitting on the F2 boundary would otherwise flip arrow ↔ look_around every tick
 * (the same flicker `contradictEnterTicks`/`contradictExitSec` stops for the RSSI bound, and the aperture
 * Schmitt trigger stops for RADAR-WALK-1):
 *  - ENTER arrow only after `arrowEnterTicks` consecutive ticks with a usable bearing;
 *  - LEAVE arrow only after `arrowExitSec` seconds without one, and while latched the last good bearing is held,
 *    so the needle does not spin back to the middle for one tick.
 *
 * What is held is the ABSOLUTE bearing (`state.lastBearingDeg`, degrees from true north), never the angle that was
 * last drawn on screen. The screen angle is relative to the heading, and a user looking for a friend turns the
 * phone during those five seconds: a stored relative angle would keep the old screen angle and point the wrong
 * way while the compass is perfectly good. So the hold re-projects the held bearing onto the CURRENT heading.
 */

import { normalizeDegrees, RADAR6 } from './radar.mjs';

export const COMPASS = Object.freeze({
  /** Consecutive ticks with a usable bearing before the arrow appears (2 ticks ≈ 2 radar updates). */
  arrowEnterTicks: 2,
  /** Seconds without a usable bearing before the arrow is replaced by "Look around" (latched in between). */
  arrowExitSec: 5,
  /** The arrow needs a current heading; unknown heading accuracy (null) counts as usable (F2 rule). */
  maxHeadingAccuracyDeg: RADAR6.compassMaxAccuracyDeg,
  /** #9044 (approved by the human lead 2026-12-13): the arrow is drawn as a ±sigma wedge, sigma = atan(u / d);
   *  above this the direction is too uncertain to draw and the screen says "Look around". */
  maxWedgeDeg: 25,
  /** #9044 distance bands, applied when the GPS distance is not reliable (d <= 2u), on the UPPER bound d + u so a
   *  band never promises more than the error bar allows. Above `poorHaloM` the halo alone is "distance uncertain". */
  bandRightHereM: 2,
  bandNearbyM: 10,
  bandSameAreaM: 25,
  poorHaloM: 25,
});

export const DISTANCE_TEXT = Object.freeze({
  rightHere: 'right here',
  nearby: 'nearby',
  sameArea: 'same area',
  uncertain: 'distance uncertain',
});

/**
 * #9044 honest distance copy for a GPS point (never "close by" for a 50 m error bar).
 *  - d > 2u: the distance is a measurement -> "~N m";
 *  - u > poorHaloM: "distance uncertain";
 *  - otherwise bands on the upper bound d + u: <= 2 "right here", <= 10 "nearby", <= 25 "same area",
 *    else "distance uncertain".
 * A list row (BLE only, no geometry) keeps its RSSI label (F3), which already never prints a sub-5 m number.
 */
export function distanceText(plot) {
  if (!plot) return null;
  if (plot.kind !== 'point') return typeof plot.label === 'string' ? plot.label : null;
  const d = plot.trueDistanceM;
  const u = plot.haloM;
  if (!Number.isFinite(d) || !Number.isFinite(u)) return DISTANCE_TEXT.uncertain;
  if (d > 2 * u) return `~${Math.round(d)} m`;
  if (u > COMPASS.poorHaloM) return DISTANCE_TEXT.uncertain;
  const upper = d + u;
  if (upper <= COMPASS.bandRightHereM) return DISTANCE_TEXT.rightHere;
  if (upper <= COMPASS.bandNearbyM) return DISTANCE_TEXT.nearby;
  if (upper <= COMPASS.bandSameAreaM) return DISTANCE_TEXT.sameArea;
  return DISTANCE_TEXT.uncertain;
}

/** #9044 wedge half-angle in degrees (0.1° half away from zero), sigma = atan(u / d); null without geometry. */
export function wedgeDeg(plot) {
  if (!plot || plot.kind !== 'point') return null;
  const d = plot.trueDistanceM;
  const u = plot.haloM;
  if (!Number.isFinite(d) || !Number.isFinite(u) || d <= 0 || u < 0) return null;
  const s = (Math.atan(u / d) * 180) / Math.PI;
  return Math.sign(s) * Math.floor(Math.abs(s) * 10 + 0.5) / 10;
}

export const COMPASS_MODE = Object.freeze({
  arrow: 'arrow',
  lookAround: 'look_around',
  noData: 'no_data',
});

/** Fresh state. Pass the returned `state` back in as `prevState` on the next tick. */
export function newCompassState() {
  return { mode: COMPASS_MODE.noData, knownStreak: 0, lastKnownAt: null, lastBearingDeg: null };
}

/** F2 compass rule, mirrored from radar.mjs `compassOk` so the arrow cannot appear on a bad heading. */
function headingUsable(headingDeg, headingAccuracyDeg) {
  if (!Number.isFinite(headingDeg)) return false;
  if (headingAccuracyDeg == null) return true;
  return Number.isFinite(headingAccuracyDeg) && headingAccuracyDeg >= 0 &&
    headingAccuracyDeg <= COMPASS.maxHeadingAccuracyDeg;
}

/**
 * One Find tick for the selected friend.
 *
 * @param {object} input
 * @param {object|null} input.plot r6 plot for the selected friend (`plotR6`/`plotR6Fused`), or null
 * @param {number|null} [input.headingDeg] current heading, degrees from true north (F9)
 * @param {number|null} [input.headingAccuracyDeg] compass accuracy in degrees; null = unknown = usable
 * @param {object} [input.prevState] state returned by the previous tick (`newCompassState()` to start)
 * @param {number} [input.now] local seconds
 * @returns {{mode:'arrow'|'look_around'|'no_data', arrowDeg:number|null, label:string|null,
 *            precisionM:number|null, distanceText:string|null, wedgeDeg:number|null, state:object}}
 */
export function findCompassState({ plot, headingDeg = null, headingAccuracyDeg = null, prevState, now = 0 } = {}) {
  const prev = prevState && typeof prevState === 'object' ? { ...newCompassState(), ...prevState } : newCompassState();
  const t = Number.isFinite(now) ? now : 0;

  // Nothing to point at: no plot (no friend selected / no fix at all), or a list row whose distance is unknown.
  // This is never latched — the screen says so immediately.
  const listWithoutDistance = plot && plot.kind === 'list' && plot.distanceM == null;
  if (!plot || listWithoutDistance) {
    return {
      mode: COMPASS_MODE.noData,
      arrowDeg: null,
      label: plot && typeof plot.label === 'string' ? plot.label : null,
      precisionM: null,
      distanceText: plot && typeof plot.label === 'string' ? plot.label : null,
      wedgeDeg: null,
      state: { ...prev, mode: COMPASS_MODE.noData, knownStreak: 0, lastKnownAt: null, lastBearingDeg: null },
    };
  }

  const isPoint = plot.kind === 'point';
  const headingOk = headingUsable(headingDeg, headingAccuracyDeg);
  const wedge = wedgeDeg(plot);
  const text = distanceText(plot);
  const bearingKnown = isPoint && plot.bearingKnown === true && headingOk && wedge != null && wedge <= COMPASS.maxWedgeDeg;
  const label = typeof plot.label === 'string' ? plot.label : null;
  // Precision = the halo radius u for a point (the uncertainty the label already refuses to print as a
  // distance, F3); a list row has no geometry, so no number.
  const precisionM = isPoint && Number.isFinite(plot.haloM) ? plot.haloM : null;

  if (bearingKnown) {
    const knownStreak = prev.knownStreak + 1;
    const arrowDeg = normalizeDegrees(plot.bearingDeg - headingDeg);
    const latched = prev.mode === COMPASS_MODE.arrow;
    const showArrow = latched || knownStreak >= COMPASS.arrowEnterTicks;
    return {
      mode: showArrow ? COMPASS_MODE.arrow : COMPASS_MODE.lookAround,
      arrowDeg: showArrow ? arrowDeg : null,
      label,
      precisionM,
      distanceText: text,
      wedgeDeg: showArrow ? wedge : null,
      state: {
        mode: showArrow ? COMPASS_MODE.arrow : COMPASS_MODE.lookAround,
        knownStreak,
        lastKnownAt: t,
        lastBearingDeg: plot.bearingDeg,
      },
    };
  }

  // Bearing lost. Hold the arrow for `arrowExitSec` so one bad tick does not blank the screen, then fall back
  // to "Look around" — and drop the held angle with it, so a stale needle is never redrawn later.
  //
  // What the hold may and may not cover, because these are different failures wearing the same flag:
  //  - a POINT whose bearingKnown went false at the F2 boundary (close, poor accuracy) -> hold. This is the
  //    flicker the hysteresis exists for;
  //  - a missing or bad COMPASS (`headingOk` false) -> no hold. The arrow angle is computed from that heading,
  //    so holding it would draw a needle for a direction the phone is no longer facing;
  //  - an RSSI-CONTRADICTED GPS (`rssiOverride`) -> no hold. The bearing is junk, not noisy;
  //  - a LIST row (no geometry at all) -> no hold, and no_data already caught the distance-less case.
  const canHold = isPoint && headingOk && plot.rssiOverride !== true;
  const lastKnownAt = prev.lastBearingDeg != null ? prev.lastKnownAt : null;
  const stillLatched = canHold && prev.mode === COMPASS_MODE.arrow && lastKnownAt != null &&
    t - lastKnownAt <= COMPASS.arrowExitSec && prev.lastBearingDeg != null;
  if (stillLatched) {
    return {
      mode: COMPASS_MODE.arrow,
      // Held bearing, CURRENT heading. `canHold` already requires `headingOk`, so this angle is always computable
      // and always honest: if the phone turned during the hold, the needle turned with it.
      arrowDeg: normalizeDegrees(prev.lastBearingDeg - headingDeg),
      label,
      precisionM,
      distanceText: text,
      wedgeDeg: wedge,
      state: { ...prev, mode: COMPASS_MODE.arrow, knownStreak: 0, lastBearingDeg: prev.lastBearingDeg },
    };
  }
  return {
    mode: COMPASS_MODE.lookAround,
    arrowDeg: null,
    label,
    precisionM,
    distanceText: text,
    wedgeDeg: null,
    state: { mode: COMPASS_MODE.lookAround, knownStreak: 0, lastKnownAt: null, lastBearingDeg: null },
  };
}

export default findCompassState;
