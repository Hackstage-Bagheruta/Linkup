/**
 * 1D Scalar Kalman Filter for BLE RSSI smoothing and log-distance estimation.
 *
 * Pure, deterministic, zero-dependency module.
 * No BLE transport, no crypto, no ML.
 */

export const DEFAULT_KALMAN_CONFIG = Object.freeze({
  processNoiseQ: 0.125,      // dBm^2 per step (or per second when dtSec is provided)
  measurementNoiseR: 4.0,    // dBm^2 (typical BLE RSSI noise variance, sigma ~ 2 dBm)
  txPowerDbm: -59.0,         // calibrated RSSI at 1.0 m (dBm)
  pathLossExponent: 2.2,     // n: 2.0 free space, 2.2-2.5 outdoor festival crowd
  minDistanceM: 0.1,         // lower clamp on distance estimate (m)
  maxDistanceM: 100.0,       // upper clamp on distance estimate (m)
  minValidRssiDbm: -127.0,   // BLE signed 8-bit minimum
  maxValidRssiDbm: 20.0,     // upper sanity bound for BLE RSSI
});

/**
 * Convert an RSSI value (dBm) to an estimated distance (meters) using the
 * log-distance path loss model:
 *   d = 10 ^ ((txPowerDbm - rssiDbm) / (10 * pathLossExponent))
 *
 * @param {number} rssiDbm
 * @param {object} [opts]
 * @returns {number} clamped distance in meters
 */
export function rssiToDistanceMeters(rssiDbm, opts = {}) {
  const txPowerDbm = opts.txPowerDbm ?? DEFAULT_KALMAN_CONFIG.txPowerDbm;
  const pathLossExponent = opts.pathLossExponent ?? DEFAULT_KALMAN_CONFIG.pathLossExponent;
  const minDistanceM = opts.minDistanceM ?? DEFAULT_KALMAN_CONFIG.minDistanceM;
  const maxDistanceM = opts.maxDistanceM ?? DEFAULT_KALMAN_CONFIG.maxDistanceM;

  if (!Number.isFinite(rssiDbm)) {
    throw new RangeError(`rssiDbm must be finite, got ${rssiDbm}`);
  }
  if (!Number.isFinite(pathLossExponent) || pathLossExponent <= 0) {
    throw new RangeError(`pathLossExponent must be > 0, got ${pathLossExponent}`);
  }

  const exponent = (txPowerDbm - rssiDbm) / (10.0 * pathLossExponent);
  const raw = Math.pow(10.0, exponent);
  if (raw < minDistanceM) return minDistanceM;
  if (raw > maxDistanceM) return maxDistanceM;
  return raw;
}

/**
 * Map a distance estimate in meters to a deterministic proximity bucket
 * for the Friend Radar UI.
 *
 * @param {number} distanceM
 * @returns {'IMMEDIATE' | 'NEAR' | 'FAR' | 'OUT_OF_RANGE'}
 */
export function distanceToProximityBucket(distanceM) {
  if (!Number.isFinite(distanceM) || distanceM < 0) {
    throw new RangeError(`distanceM must be finite and >= 0, got ${distanceM}`);
  }
  if (distanceM <= 2.0) return 'IMMEDIATE';
  if (distanceM <= 10.0) return 'NEAR';
  if (distanceM <= 30.0) return 'FAR';
  return 'OUT_OF_RANGE';
}

/**
 * 1D Scalar Kalman filter for BLE RSSI time series.
 */
export class RssiKalmanFilter {
  /**
   * @param {object} [config]
   */
  constructor(config = {}) {
    this.config = { ...DEFAULT_KALMAN_CONFIG, ...config };

    if (!(this.config.processNoiseQ >= 0) || !Number.isFinite(this.config.processNoiseQ)) {
      throw new RangeError('processNoiseQ must be finite and >= 0');
    }
    if (!(this.config.measurementNoiseR > 0) || !Number.isFinite(this.config.measurementNoiseR)) {
      throw new RangeError('measurementNoiseR must be finite and > 0');
    }
    if (!(this.config.pathLossExponent > 0) || !Number.isFinite(this.config.pathLossExponent)) {
      throw new RangeError('pathLossExponent must be finite and > 0');
    }

    this.x = null;          // filtered RSSI state (dBm)
    this.p = null;          // error covariance (dBm^2)
    this.sampleCount = 0;
  }

  /**
   * Reset filter state.
   */
  reset() {
    this.x = null;
    this.p = null;
    this.sampleCount = 0;
  }

  /**
   * Process one raw RSSI sample (dBm) and optional elapsed time dtSec (> 0).
   *
   * @param {number} rssiDbm Raw RSSI measurement in dBm
   * @param {number | null} [dtSec=null] Optional seconds since previous sample
   * @returns {{
   *   filteredRssiDbm: number,
   *   distanceM: number,
   *   proximity: 'IMMEDIATE' | 'NEAR' | 'FAR' | 'OUT_OF_RANGE',
   *   covariance: number,
   *   kalmanGain: number,
   *   sampleCount: number,
   * }}
   */
  update(rssiDbm, dtSec = null) {
    if (
      !Number.isFinite(rssiDbm) ||
      rssiDbm < this.config.minValidRssiDbm ||
      rssiDbm > this.config.maxValidRssiDbm
    ) {
      throw new RangeError(
        `rssiDbm must be in [${this.config.minValidRssiDbm}, ${this.config.maxValidRssiDbm}], got ${rssiDbm}`
      );
    }
    if (dtSec !== null && (!Number.isFinite(dtSec) || dtSec <= 0)) {
      throw new RangeError(`dtSec must be null or a finite number > 0, got ${dtSec}`);
    }

    let k;
    if (this.x === null) {
      // First measurement initializes state directly with measurement variance R
      this.x = rssiDbm;
      this.p = this.config.measurementNoiseR;
      k = 1.0;
    } else {
      const qEff = dtSec !== null ? this.config.processNoiseQ * dtSec : this.config.processNoiseQ;
      const pPred = this.p + qEff;
      const s = pPred + this.config.measurementNoiseR;
      k = pPred / s;
      this.x = this.x + k * (rssiDbm - this.x);
      this.p = (1.0 - k) * pPred;
    }

    this.sampleCount += 1;
    const distanceM = rssiToDistanceMeters(this.x, this.config);

    return {
      filteredRssiDbm: this.x,
      distanceM,
      proximity: distanceToProximityBucket(distanceM),
      covariance: this.p,
      kalmanGain: k,
      sampleCount: this.sampleCount,
    };
  }

  /**
   * Return current snapshot without modifying state, or null if uninitialized.
   */
  state() {
    if (this.x === null) return null;
    const distanceM = rssiToDistanceMeters(this.x, this.config);
    return {
      filteredRssiDbm: this.x,
      distanceM,
      proximity: distanceToProximityBucket(distanceM),
      covariance: this.p,
      sampleCount: this.sampleCount,
    };
  }
}
