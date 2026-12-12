/**
 * CAL-1: time-windowed passive crowd count ("people around now").
 *
 * - WindowedHll: a ring of 8 HyperLogLog sub-sketches of 15 s each (p = 11). The estimate is the union of
 *   the buckets inside the window, so old (rotated) BLE addresses age out after ~2 min instead of
 *   accumulating forever. Rotation is on wall clock: bucket epoch = floor(t / 15 s).
 * - Foreground accounting: seconds of active, unfiltered scanning credited per bucket. Below 30 s in
 *   the window (or N < 5 devices) the UI shows "—".
 * - People range: people = (N − N_static) / (a · p_det), shown as a range over a ∈ [0.35, 1.0] and
 *   rounded to 1–2 significant figures: "About 800–2,000 people around".
 *
 * Source: docs/research/crowd-calibration.md §1, §4.4, §5, §8, §9 items 1–3.
 * Pure and deterministic; ported to Swift (ios/LinkUp/Signal/WindowedCrowd.swift) and Kotlin with
 * parity vectors in core/signal/traces/windowed_hll_vectors.json (gen_windowed.mjs).
 */

import { DEFAULT_HLL_PRECISION, HyperLogLog } from './hll.mjs';

/**
 * All CAL-1 constants in one place. The people model values are UNCALIBRATED priors from the
 * research report and must be fitted in a field test (report §9 / §10) before they are trusted.
 */
export const CAL1_CONSTANTS = Object.freeze({
  bucketSec: 15,
  bucketCount: 8, // 8 × 15 s = 2-minute window
  precision: DEFAULT_HLL_PRECISION, // 11
  minForegroundSec: 30,
  minDevices: 5,
  // UNCALIBRATED: detectable advertising IDs per person (prior 0.6, plausible 0.35–1.0)
  aPrior: 0.6,
  aMin: 0.35,
  aMax: 1.0,
  // UNCALIBRATED: detection probability inside the window while scanning in the foreground
  pDet: 0.9,
  // UNCALIBRATED: static infrastructure devices (median empty-site count); 0 until measured
  nStatic: 0,
});

export class WindowedHll {
  /**
   * @param {{bucketSec?: number, bucketCount?: number, precision?: number}} [options]
   */
  constructor(options = {}) {
    this.bucketSec = options.bucketSec ?? CAL1_CONSTANTS.bucketSec;
    this.bucketCount = options.bucketCount ?? CAL1_CONSTANTS.bucketCount;
    this.precision = options.precision ?? CAL1_CONSTANTS.precision;
    if (!(this.bucketSec > 0) || !Number.isInteger(this.bucketCount) || this.bucketCount < 1) {
      throw new RangeError('bucketSec must be > 0 and bucketCount a positive integer');
    }
    /** @type {{epoch: number, sketch: HyperLogLog, scanSec: number}[]} */
    this.slots = Array.from({ length: this.bucketCount }, () => ({
      epoch: -Infinity,
      sketch: new HyperLogLog(this.precision),
      scanSec: 0,
    }));
  }

  /** Bucket epoch for a wall-clock time in seconds. */
  epochOf(tSec) {
    return Math.floor(tSec / this.bucketSec);
  }

  /** Returns the slot for `epoch`, recycling it if it holds an older epoch; null if it holds a newer one. */
  slotFor(epoch) {
    const index = ((epoch % this.bucketCount) + this.bucketCount) % this.bucketCount;
    const slot = this.slots[index];
    if (slot.epoch === epoch) return slot;
    if (slot.epoch > epoch) return null; // a late observation for a bucket that was already recycled
    slot.epoch = epoch;
    slot.sketch.reset();
    slot.scanSec = 0;
    return slot;
  }

  /** Records one advertiser ID seen at `tSec`. */
  add(deviceAddr, tSec) {
    const slot = this.slotFor(this.epochOf(tSec));
    if (slot) slot.sketch.add(deviceAddr);
  }

  /**
   * Credits [startSec, endSec) of active, unfiltered foreground scanning, split across buckets.
   */
  recordScanInterval(startSec, endSec) {
    if (!(endSec > startSec)) return;
    let t = startSec;
    while (t < endSec) {
      const epoch = this.epochOf(t);
      const bucketEnd = (epoch + 1) * this.bucketSec;
      const until = Math.min(endSec, bucketEnd);
      const slot = this.slotFor(epoch);
      if (slot) slot.scanSec += until - t;
      t = until;
    }
  }

  /** Slots whose epoch lies inside the window ending at `nowSec` (current bucket + 7 previous). */
  windowSlots(nowSec) {
    const current = this.epochOf(nowSec);
    return this.slots.filter((s) => s.epoch <= current && s.epoch > current - this.bucketCount);
  }

  /** Union HLL estimate of the window ending at `nowSec`. */
  estimate(nowSec) {
    const union = new HyperLogLog(this.precision);
    for (const slot of this.windowSlots(nowSec)) union.merge(slot.sketch);
    return union.estimate();
  }

  /** Seconds of foreground scanning credited inside the window ending at `nowSec`. */
  foregroundSec(nowSec) {
    return this.windowSlots(nowSec).reduce((sum, s) => sum + s.scanSec, 0);
  }

  /** Crowd display for the window ending at `nowSec` (see crowdDisplay). */
  display(nowSec, constants = CAL1_CONSTANTS) {
    return crowdDisplay(this.estimate(nowSec), this.foregroundSec(nowSec), constants);
  }
}

/**
 * Rounds a positive count to 1 significant figure, or 2 when the leading digit is 1
 * (778 → 800, 2222 → 2000, 1460 → 1500, 5.6 → 6). Half rounds up.
 */
export function roundPeople(value) {
  const v = Math.round(value);
  if (v <= 0) return 0;
  const digits = String(v).length;
  const sig = String(v)[0] === '1' ? 2 : 1;
  if (digits <= sig) return v;
  const factor = 10 ** (digits - sig);
  return Math.round(v / factor) * factor;
}

/** Formats an integer with "," thousands separators (locale-independent). */
export function formatThousands(n) {
  return String(n).replace(/\B(?=(\d{3})+(?!\d))/g, ',');
}

/**
 * @param {number} estimate raw HLL estimate of devices in the window
 * @param {number} foregroundSec seconds of foreground scanning in the window
 * @returns {{state: 'insufficient', devices: number} |
 *           {state: 'range', devices: number, low: number, high: number, text: string}}
 */
export function crowdDisplay(estimate, foregroundSec, constants = CAL1_CONSTANTS) {
  const devices = Math.round(estimate);
  const base = devices - constants.nStatic;
  if (foregroundSec < constants.minForegroundSec || devices < constants.minDevices || base <= 0) {
    return { state: 'insufficient', devices };
  }
  const low = roundPeople(base / (constants.aMax * constants.pDet));
  const high = roundPeople(base / (constants.aMin * constants.pDet));
  const text = low === high
    ? `About ${formatThousands(low)} people around`
    : `About ${formatThousands(low)}–${formatThousands(high)} people around`;
  return { state: 'range', devices, low, high, text };
}
