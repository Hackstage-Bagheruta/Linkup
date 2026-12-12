/**
 * Compass gating (bearing window) and circular heading utilities for Friend Radar.
 *
 * Pure, deterministic, zero-dependency module.
 * All angles are in degrees, clockwise from North (0 = N, 90 = E, 180 = S, 270 = W).
 */

export const DEFAULT_COMPASS_GATE_CONFIG = Object.freeze({
  halfWindowDeg: 22.5,      // +/- 22.5 deg (45 deg total forward cone)
  hysteresisDeg: 3.0,       // extra exit margin to prevent boundary flicker
  smoothingAlpha: null,     // optional circular EMA factor in (0, 1]; null disables smoothing
});

/**
 * Normalize any finite angle in degrees to [0, 360).
 *
 * @param {number} deg
 * @returns {number}
 */
export function normalizeAngleDeg(deg) {
  if (!Number.isFinite(deg)) {
    throw new RangeError(`angle must be finite, got ${deg}`);
  }
  const m = deg % 360.0;
  return m < 0 ? m + 360.0 : (m === 0 ? 0.0 : m);
}

/**
 * Shortest signed angular difference (toDeg - fromDeg) in (-180, 180].
 * Positive means target is clockwise (to the right) of fromDeg.
 * Negative means target is counter-clockwise (to the left) of fromDeg.
 *
 * @param {number} fromDeg
 * @param {number} toDeg
 * @returns {number}
 */
export function shortestSignedAngleDiffDeg(fromDeg, toDeg) {
  const a = normalizeAngleDeg(fromDeg);
  const b = normalizeAngleDeg(toDeg);
  let diff = b - a;
  if (diff > 180.0) diff -= 360.0;
  if (diff <= -180.0) diff += 360.0;
  return diff === 0 ? 0.0 : diff;
}

/**
 * Unsigned shortest angular distance between two bearings in [0, 180].
 *
 * @param {number} aDeg
 * @param {number} bDeg
 * @returns {number}
 */
export function angularDistanceDeg(aDeg, bDeg) {
  return Math.abs(shortestSignedAngleDiffDeg(aDeg, bDeg));
}

/**
 * Stateless bearing window check.
 *
 * @param {number} headingDeg User's current compass heading in degrees
 * @param {number} targetBearingDeg Target bearing in degrees
 * @param {number} [halfWindowDeg=22.5] Half-width of the acceptance cone in (0, 180]
 * @returns {{
 *   inGate: boolean,
 *   signedErrorDeg: number,
 *   absErrorDeg: number,
 *   normalizedOffset: number,
 * }}
 */
export function isWithinBearingWindow(
  headingDeg,
  targetBearingDeg,
  halfWindowDeg = DEFAULT_COMPASS_GATE_CONFIG.halfWindowDeg
) {
  if (!Number.isFinite(halfWindowDeg) || halfWindowDeg <= 0 || halfWindowDeg > 180) {
    throw new RangeError(`halfWindowDeg must be in (0, 180], got ${halfWindowDeg}`);
  }
  const signedErrorDeg = shortestSignedAngleDiffDeg(headingDeg, targetBearingDeg);
  const absErrorDeg = Math.abs(signedErrorDeg);
  const inGate = absErrorDeg <= halfWindowDeg;
  const normalizedOffset = signedErrorDeg / halfWindowDeg;

  return {
    inGate,
    signedErrorDeg,
    absErrorDeg,
    normalizedOffset,
  };
}

/**
 * Circular exponential moving average step for two headings (degrees).
 * Handles 359° <-> 1° wrap-around via unit vector averaging.
 *
 * @param {number} prevHeadingDeg
 * @param {number} newHeadingDeg
 * @param {number} alpha Weight on newHeadingDeg in (0, 1]
 * @returns {number} smoothed heading in [0, 360)
 */
export function circularEmaStepDeg(prevHeadingDeg, newHeadingDeg, alpha) {
  if (!Number.isFinite(alpha) || alpha <= 0 || alpha > 1) {
    throw new RangeError(`alpha must be in (0, 1], got ${alpha}`);
  }
  const prevRad = (normalizeAngleDeg(prevHeadingDeg) * Math.PI) / 180.0;
  const newRad = (normalizeAngleDeg(newHeadingDeg) * Math.PI) / 180.0;

  const sinAvg = (1.0 - alpha) * Math.sin(prevRad) + alpha * Math.sin(newRad);
  const cosAvg = (1.0 - alpha) * Math.cos(prevRad) + alpha * Math.cos(newRad);

  // Degenerate antipodal case (exactly 180° apart with alpha = 0.5): prefer new heading
  if (Math.hypot(sinAvg, cosAvg) < 1e-12) {
    return normalizeAngleDeg(newHeadingDeg);
  }
  const angleDeg = (Math.atan2(sinAvg, cosAvg) * 180.0) / Math.PI;
  return normalizeAngleDeg(angleDeg);
}

/**
 * Stateful compass gate with hysteresis and optional circular heading smoothing.
 */
export class CompassGate {
  /**
   * @param {object} [config]
   */
  constructor(config = {}) {
    this.config = { ...DEFAULT_COMPASS_GATE_CONFIG, ...config };

    if (
      !Number.isFinite(this.config.halfWindowDeg) ||
      this.config.halfWindowDeg <= 0 ||
      this.config.halfWindowDeg > 180
    ) {
      throw new RangeError('halfWindowDeg must be in (0, 180]');
    }
    if (
      !Number.isFinite(this.config.hysteresisDeg) ||
      this.config.hysteresisDeg < 0 ||
      this.config.halfWindowDeg + this.config.hysteresisDeg > 180
    ) {
      throw new RangeError('hysteresisDeg must be >= 0 and halfWindowDeg + hysteresisDeg <= 180');
    }
    if (
      this.config.smoothingAlpha !== null &&
      (!Number.isFinite(this.config.smoothingAlpha) ||
        this.config.smoothingAlpha <= 0 ||
        this.config.smoothingAlpha > 1)
    ) {
      throw new RangeError('smoothingAlpha must be null or in (0, 1]');
    }

    this.inGate = false;
    this.smoothedHeadingDeg = null;
  }

  reset() {
    this.inGate = false;
    this.smoothedHeadingDeg = null;
  }

  /**
   * Evaluate whether the target bearing is inside the gated cone given a new
   * compass heading sample.
   *
   * @param {number} headingDeg
   * @param {number} targetBearingDeg
   * @returns {{
   *   inGate: boolean,
   *   headingDeg: number,
   *   signedErrorDeg: number,
   *   absErrorDeg: number,
   *   normalizedOffset: number,
   * }}
   */
  evaluate(headingDeg, targetBearingDeg) {
    const rawHeading = normalizeAngleDeg(headingDeg);
    let effectiveHeading = rawHeading;

    if (this.config.smoothingAlpha !== null) {
      effectiveHeading =
        this.smoothedHeadingDeg === null
          ? rawHeading
          : circularEmaStepDeg(this.smoothedHeadingDeg, rawHeading, this.config.smoothingAlpha);
    }
    this.smoothedHeadingDeg = effectiveHeading;

    const signedErrorDeg = shortestSignedAngleDiffDeg(effectiveHeading, targetBearingDeg);
    const absErrorDeg = Math.abs(signedErrorDeg);

    if (this.inGate) {
      if (absErrorDeg > this.config.halfWindowDeg + this.config.hysteresisDeg) {
        this.inGate = false;
      }
    } else {
      if (absErrorDeg <= this.config.halfWindowDeg) {
        this.inGate = true;
      }
    }

    return {
      inGate: this.inGate,
      headingDeg: effectiveHeading,
      signedErrorDeg,
      absErrorDeg,
      normalizedOffset: signedErrorDeg / this.config.halfWindowDeg,
    };
  }
}
