/**
 * CAL-2: Calibrated BLE RSSI pipeline — 2 s p75 prefilter + dtSec Kalman (Q=0.8 dB^2/s, R=25 dB^2)
 * + RSSI proximity bands with 3 dB hysteresis and 30 s timeout -> Out of range.
 *
 * Source: docs/research/crowd-calibration.md (§1 points 4-5, §2.1, §7, §8).
 * Pure, deterministic, zero-dependency reference; ported to Kotlin (Cal2RssiPipeline.kt) and Swift
 * with shared step-response & hysteresis vectors in core/signal/traces/cal2_rssi_vectors.json.
 */

import { RssiKalmanFilter, rssiToDistanceMeters } from './kalman.mjs';

/**
 * All CAL-2 constants in one place. Physical radio / crowd constants are marked UNCALIBRATED
 * until measured in the CAL-4 field calibration test.
 */
export const CAL2_CONSTANTS = Object.freeze({
  /** Process noise Q in dB^2 per second (always scaled by dtSec on both platforms). */
  processNoiseQPerSec: 0.8,
  /** Measurement noise R in dB^2 (sigma = 5 dB for body-shadowed 2.4 GHz BLE). */
  measurementNoiseR: 25.0,
  /** Minimum dtSec clamp to guard against identical/zero timestamps. */
  minDtSec: 0.05,
  /** Asymmetric body/pocket prefilter: rolling 2 s upper-quantile (75th percentile) window. */
  prefilterWindowSec: 2.0,
  prefilterQuantile: 0.75,
  /** Proximity band thresholds on offset-corrected filtered RSSI (dBm), 3 dB exit hysteresis. */
  veryCloseEnterDbm: -62.0,
  nearbyEnterDbm: -78.0,
  hysteresisDb: 3.0,
  /** Time without an advert after which a peer transitions to OUT_OF_RANGE. */
  timeoutSec: 30.0,
  /** UNCALIBRATED: per-platform reference RSSI at 1.0 m (prior estimates, fit in CAL-4). */
  txPowerAndroidDbm: -56.0,
  txPowerIosDbm: -60.0,
  /** UNCALIBRATED: receiver offset per platform (dB, added to raw RSSI; 0 until CAL-4). */
  rxOffsetAndroidDbm: 0.0,
  rxOffsetIosDbm: 0.0,
  /** Short-range path-loss exponent (d <= breakpointDistanceM). */
  pathLossShortN: 2.0,
  /** UNCALIBRATED: crowd far-band path-loss exponent (continuous two-slope above breakpointDistanceM). */
  pathLossCrowdN: 2.7,
  /** Breakpoint distance (meters) where the continuous two-slope model switches from pathLossShortN to pathLossCrowdN. */
  breakpointDistanceM: 2.0,
  minValidRssiDbm: -127.0,
  maxValidRssiDbm: 20.0,
});

/**
 * RADAR-CAL-1 (91bddc30 Part A): per-platform reference TX power at 1 m.
 * Uses txPowerIosDbm (-60 dBm) when peerPlatform is 'ios', else txPowerAndroidDbm (-56 dBm).
 */
export function txPowerForPlatform(peerPlatform, cfg = CAL2_CONSTANTS) {
  if (typeof peerPlatform === 'string' && peerPlatform.trim().toLowerCase() === 'ios') {
    return cfg.txPowerIosDbm;
  }
  return cfg.txPowerAndroidDbm;
}

/**
 * RADAR-CAL-1 (91bddc30 Part A): continuous, strictly monotonic two-slope log-distance estimator.
 * - For d <= breakpointDistanceM (2.0 m): d = 10^((tx - rssi) / (10 * nShort))
 * - For d >  breakpointDistanceM (2.0 m): d = d_bp * 10^((tx - delta_bp - rssi) / (10 * nCrowd))
 *   where delta_bp = 10 * nShort * log10(d_bp).
 * Eliminates the 2.82 m -> 2.17 m backward jump at -65 dBm and removes hysteresis dependence.
 */
export function rssiToCal2DistanceMeters(
  filteredRssiDbm,
  txPowerDbm = CAL2_CONSTANTS.txPowerAndroidDbm,
  cfg = CAL2_CONSTANTS,
) {
  const nShort = cfg.pathLossShortN;
  const nCrowd = cfg.pathLossCrowdN;
  const dBp = cfg.breakpointDistanceM;
  const deltaBp = 10.0 * nShort * Math.log10(dBp);
  const rssiAtBp = txPowerDbm - deltaBp;
  if (filteredRssiDbm >= rssiAtBp) {
    return rssiToDistanceMeters(filteredRssiDbm, { txPowerDbm, pathLossExponent: nShort });
  }
  return dBp * Math.pow(10, (rssiAtBp - filteredRssiDbm) / (10.0 * nCrowd));
}

/**
 * Deterministic 75th-percentile nearest-rank index for n >= 1 sorted ascending values:
 * idx = floor((3 * n - 1) / 4) == ceil(0.75 * n) - 1.
 * Rejects single-sample body dips even with n = 2.
 */
export function p75OfSorted(sortedAsc) {
  const n = sortedAsc.length;
  if (n === 0) throw new RangeError('p75OfSorted requires at least 1 sample');
  const idx = Math.floor((3 * n - 1) / 4);
  return sortedAsc[idx];
}

/**
 * Rolling 2-second 75th-percentile prefilter that absorbs transient negative body/pocket dips.
 */
export class RssiP75Prefilter {
  constructor(windowSec = CAL2_CONSTANTS.prefilterWindowSec) {
    this.windowSec = windowSec;
    /** @type {{tSec: number, rssiDbm: number}[]} */
    this.samples = [];
  }

  reset() {
    this.samples = [];
  }

  /** Adds a sample at `tSec`, prunes samples older than `tSec - windowSec`, returns p75 RSSI. */
  push(rssiDbm, tSec) {
    const cutoff = tSec - this.windowSec;
    this.samples = this.samples.filter((s) => s.tSec >= cutoff && s.tSec <= tSec);
    this.samples.push({ tSec, rssiDbm });
    const sorted = this.samples.map((s) => s.rssiDbm).sort((a, b) => a - b);
    return p75OfSorted(sorted);
  }
}

/**
 * Maps offset-corrected filtered RSSI to proximity band with 3 dB exit hysteresis:
 * - Initial (from OUT_OF_RANGE): >= -62 -> IMMEDIATE, >= -78 -> NEAR, else FAR.
 * - From IMMEDIATE: demotes only when < -65 (-62 - 3).
 * - From NEAR: promotes to IMMEDIATE at >= -62, demotes to FAR only when < -81 (-78 - 3).
 * - From FAR: promotes to NEAR at >= -78 (or IMMEDIATE at >= -62).
 */
export function classifyRssiBand(filteredRssiDbm, currentBand = 'OUT_OF_RANGE', cfg = CAL2_CONSTANTS) {
  const vcEnter = cfg.veryCloseEnterDbm;
  const vcExit = vcEnter - cfg.hysteresisDb; // -65.0
  const nearEnter = cfg.nearbyEnterDbm;
  const nearExit = nearEnter - cfg.hysteresisDb; // -81.0

  if (currentBand === 'IMMEDIATE') {
    if (filteredRssiDbm >= vcExit) return 'IMMEDIATE';
    return filteredRssiDbm >= nearExit ? 'NEAR' : 'FAR';
  }
  if (currentBand === 'NEAR') {
    if (filteredRssiDbm >= vcEnter) return 'IMMEDIATE';
    if (filteredRssiDbm >= nearExit) return 'NEAR';
    return 'FAR';
  }
  // FAR or OUT_OF_RANGE
  if (filteredRssiDbm >= vcEnter) return 'IMMEDIATE';
  if (filteredRssiDbm >= nearEnter) return 'NEAR';
  return 'FAR';
}

export function bandDisplayWord(band) {
  switch (band) {
    case 'IMMEDIATE': return 'Very close';
    case 'NEAR': return 'Nearby';
    case 'FAR': return 'Far';
    default: return 'Not nearby';
  }
}

/**
 * Formats user-facing proximity text: hides meters everywhere except IMMEDIATE ("Very close").
 */
export function formatProximityDisplay(band, distanceM) {
  const word = bandDisplayWord(band);
  if (band !== 'IMMEDIATE') return word;
  const rounded = Math.max(0.5, Math.round(distanceM * 2) / 2);
  const num = Number.isInteger(rounded) ? String(rounded) : rounded.toFixed(1);
  return `${word} · About ${num} m`;
}

/**
 * Full per-peer CAL-2 RSSI pipeline: rx offset -> 2 s p75 prefilter -> dtSec Kalman (Q=0.8, R=25)
 * -> 3 dB hysteresis band classifier + 30 s staleness timeout.
 */
export class Cal2RssiTracker {
  /**
   * @param {{
   *   txPowerDbm?: number,
   *   peerPlatform?: 'ios' | 'android' | 'unknown' | null,
   *   rxOffsetDbm?: number,
   *   processNoiseQPerSec?: number,
   *   measurementNoiseR?: number,
   *   prefilterWindowSec?: number,
   *   timeoutSec?: number,
   * }} [opts]
   */
  constructor(opts = {}) {
    this.txPowerDbm = opts.txPowerDbm ?? txPowerForPlatform(opts.peerPlatform);
    this.rxOffsetDbm = opts.rxOffsetDbm ?? CAL2_CONSTANTS.rxOffsetAndroidDbm;
    this.timeoutSec = opts.timeoutSec ?? CAL2_CONSTANTS.timeoutSec;
    this.prefilter = new RssiP75Prefilter(opts.prefilterWindowSec ?? CAL2_CONSTANTS.prefilterWindowSec);
    this.kalman = new RssiKalmanFilter({
      processNoiseQ: opts.processNoiseQPerSec ?? CAL2_CONSTANTS.processNoiseQPerSec,
      measurementNoiseR: opts.measurementNoiseR ?? CAL2_CONSTANTS.measurementNoiseR,
      txPowerDbm: this.txPowerDbm,
      pathLossExponent: CAL2_CONSTANTS.pathLossShortN,
    });
    this.lastSeenSec = null;
    this.currentBand = 'OUT_OF_RANGE';
    this.lastFilteredRssi = null;
  }

  reset() {
    this.prefilter.reset();
    this.kalman.reset();
    this.lastSeenSec = null;
    this.currentBand = 'OUT_OF_RANGE';
    this.lastFilteredRssi = null;
  }

  /** Process one raw BLE advert RSSI at timestamp `tSec` (seconds). */
  update(rawRssiDbm, tSec) {
    const clamped = Math.max(
      CAL2_CONSTANTS.minValidRssiDbm,
      Math.min(CAL2_CONSTANTS.maxValidRssiDbm, rawRssiDbm + this.rxOffsetDbm),
    );
    // If peer was timed out (> 30 s gap), reset filter state so recovery is immediate.
    if (this.lastSeenSec !== null && tSec - this.lastSeenSec > this.timeoutSec) {
      this.prefilter.reset();
      this.kalman.reset();
      this.currentBand = 'OUT_OF_RANGE';
    }
    const p75Rssi = this.prefilter.push(clamped, tSec);
    const dtSec = this.lastSeenSec !== null && tSec > this.lastSeenSec
      ? Math.max(CAL2_CONSTANTS.minDtSec, tSec - this.lastSeenSec)
      : (this.kalman.sampleCount > 0 ? CAL2_CONSTANTS.minDtSec : null);

    const est = this.kalman.update(p75Rssi, dtSec);
    this.lastSeenSec = tSec;
    this.lastFilteredRssi = est.filteredRssiDbm;
    this.currentBand = classifyRssiBand(est.filteredRssiDbm, this.currentBand);

    const distanceM = rssiToCal2DistanceMeters(est.filteredRssiDbm, this.txPowerDbm);

    return {
      prefilteredRssiDbm: p75Rssi,
      filteredRssiDbm: est.filteredRssiDbm,
      band: this.currentBand,
      displayText: formatProximityDisplay(this.currentBand, distanceM),
      distanceM,
      covariance: est.covariance,
    };
  }

  /** Evaluates staleness at `nowSec`; returns OUT_OF_RANGE if > timeoutSec since last advert. */
  bandAt(nowSec) {
    if (this.lastSeenSec === null) return 'OUT_OF_RANGE';
    if (nowSec - this.lastSeenSec > this.timeoutSec) {
      this.currentBand = 'OUT_OF_RANGE';
      return 'OUT_OF_RANGE';
    }
    return this.currentBand;
  }
}
