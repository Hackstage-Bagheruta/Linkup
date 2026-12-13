/**
 * LOC-RSSI-EST (task 59fd3132): Method C of the redundant location system.
 *
 * Finder-side location estimate from BLE RSSI only — zero data sent to third parties:
 * 1. Walk-aperture (`estimateFromWalk`): combines the finder's BLE RSSI samples with the finder's
 *    own GPS track to estimate a quasi-static friend's `{ lat, lon, accM }` via a deterministic
 *    2D Huber-weighted Bayesian grid posterior (realistically 5–15 m accuracy).
 * 2. Body-turn (`estimateBearingFromTurn`): the finder turns ~360° with the phone held against
 *    their chest; body attenuation (10–20 dB) produces a directional cardioid pattern whose peak
 *    yields `{ bearingDeg, spreadDeg }` (±30–60° cone, not lat/lon).
 *
 * Pure, deterministic, zero-dependency ESM reference. Feeds LOC-FUSE as source C (`rssi`).
 */

import { haversineMeters, normalizeDegrees } from './radar.mjs';

export const RSSI_EST = Object.freeze({
  /** Frozen Earth radius matching RADAR-3 / RADAR-6 (`R = 6371000 m`). */
  earthRadiusM: 6_371_000,
  /** Default reference RSSI at 1.0 m (dBm); midpoint of Android (-56) and iOS (-60). */
  txPowerDbm: -59.0,
  /** Default outdoor/festival log-distance path-loss exponent. */
  pathLossN: 2.4,
  /** Expected RSSI measurement noise std-dev (dB) for likelihood weighting. */
  rssiSigmaDb: 4.5,
  /** Huber transition threshold in multiples of sigma (down-weights body-shadow dips). */
  huberK: 1.8,
  /** Minimum paired RSSI samples required for walk-aperture estimation. */
  minWalkSamples: 6,
  /** Minimum finder track aperture (max pairwise distance in m) to avoid stationary collapse. */
  minTrackApertureM: 8.0,
  /** Maximum time gap (s) when matching an RSSI sample to the finder's own GPS track. */
  maxSampleTrackGapSec: 5.0,
  /** Maximum age window (s) of walk samples relative to the newest paired sample. */
  maxWalkWindowSec: 60.0,
  /** Minimum and maximum reported walk-aperture accuracy (m). */
  minAccM: 5.0,
  maxAccM: 25.0,
  /** Reject estimate as too ambiguous if raw posterior uncertainty exceeds this (m). */
  maxAmbiguousAccM: 32.0,
  /** Default assumed finder GPS accuracy (m) when a track point omits `accM`. */
  defaultOwnAccM: 4.0,
  /** Coarse and fine 2D grid step sizes (m). */
  coarseStepM: 2.0,
  fineStepM: 0.5,
  /** Minimum valid RSSI samples required for body-turn bearing estimation. */
  minTurnSamples: 8,
  /** Number of equal heading sectors (12 × 30° = 360°). */
  turnSectorCount: 12,
  /** Minimum heading coverage (deg) required for a valid body-turn (8 of 12 sectors). */
  minTurnCoverageDeg: 240,
  /** Minimum peak-to-trough sector RSSI contrast (dB) to accept a body-turn bearing. */
  minTurnContrastDb: 4.0,
  /** Realistic body-turn bearing cone half-width bounds (deg). */
  minSpreadDeg: 30.0,
  maxSpreadDeg: 60.0,
  /** Valid RSSI bounds (dBm). */
  minValidRssiDbm: -127.0,
  maxValidRssiDbm: 20.0,
});

const DEG_TO_RAD = Math.PI / 180;
const RAD_TO_DEG = 180 / Math.PI;

function clamp(v, lo, hi) {
  return Math.max(lo, Math.min(hi, v));
}

function isValidRssi(r) {
  return Number.isFinite(r) && r >= RSSI_EST.minValidRssiDbm && r <= RSSI_EST.maxValidRssiDbm;
}

function isValidCoord(lat, lon) {
  return Number.isFinite(lat) && Number.isFinite(lon) && lat >= -90 && lat <= 90 && lon >= -180 && lon <= 180;
}

function sampleTime(s) {
  if (!s || typeof s !== 'object') return NaN;
  if (Number.isFinite(s.t)) return s.t;
  if (Number.isFinite(s.at)) return s.at;
  if (Number.isFinite(s.tSec)) return s.tSec;
  return NaN;
}

function sampleRssi(s) {
  if (!s || typeof s !== 'object') return NaN;
  if (Number.isFinite(s.rssi)) return s.rssi;
  if (Number.isFinite(s.rssiDbm)) return s.rssiDbm;
  return NaN;
}

function median(values) {
  const sorted = [...values].sort((a, b) => a - b);
  const m = sorted.length >> 1;
  return sorted.length % 2 === 1 ? sorted[m] : 0.5 * (sorted[m - 1] + sorted[m]);
}

/**
 * Local flat-Earth projection (East x, North y in meters) around `(lat0, lon0)`.
 * Accurate to < 0.01% over festival-scale (< 2 km) distances.
 */
function toLocalXY(lat, lon, lat0, lon0) {
  const cosLat0 = Math.cos(lat0 * DEG_TO_RAD);
  const x = (lon - lon0) * DEG_TO_RAD * RSSI_EST.earthRadiusM * cosLat0;
  const y = (lat - lat0) * DEG_TO_RAD * RSSI_EST.earthRadiusM;
  return { x, y };
}

function fromLocalXY(x, y, lat0, lon0) {
  const cosLat0 = Math.max(1e-6, Math.cos(lat0 * DEG_TO_RAD));
  const lat = lat0 + (y / RSSI_EST.earthRadiusM) * RAD_TO_DEG;
  const lon = lon0 + (x / (RSSI_EST.earthRadiusM * cosLat0)) * RAD_TO_DEG;
  return { lat, lon };
}

/**
 * Interpolates the finder's position from a time-sorted `ownTrack` at time `t`.
 * Returns null if `t` is more than `maxGapSec` away from the nearest track point.
 */
function interpolateTrack(track, t, maxGapSec) {
  const n = track.length;
  if (n === 0) return null;
  if (t <= track[0].t) {
    return track[0].t - t <= maxGapSec ? track[0] : null;
  }
  if (t >= track[n - 1].t) {
    return t - track[n - 1].t <= maxGapSec ? track[n - 1] : null;
  }
  // Binary search for largest index lo with track[lo].t <= t.
  let lo = 0;
  let hi = n - 1;
  while (lo + 1 < hi) {
    const mid = (lo + hi) >> 1;
    if (track[mid].t <= t) lo = mid;
    else hi = mid;
  }
  const a = track[lo];
  const b = track[hi];
  const dt = b.t - a.t;
  if (dt <= 0) return a;
  const gap = Math.min(t - a.t, b.t - t);
  if (gap > maxGapSec) return null;
  const alpha = (t - a.t) / dt;
  return {
    t,
    lat: a.lat + alpha * (b.lat - a.lat),
    lon: a.lon + alpha * (b.lon - a.lon),
    accM: a.accM + alpha * (b.accM - a.accM),
  };
}

/**
 * Huber-robust negative log-likelihood for residual `r = measured - predicted` (in dB).
 * Quadratic for |r| <= k*sigma, linear beyond so occasional -15 dB body-shadow dips do not
 * pull the position estimate off-target.
 */
function huberLogLikelihood(residualDb, sigmaDb, k) {
  const u = Math.abs(residualDb) / sigmaDb;
  if (u <= k) return -0.5 * u * u;
  return -k * (u - 0.5 * k);
}

/**
 * Expected BLE RSSI (dBm) at distance `dMeters` under the log-distance path-loss model.
 */
export function expectedRssiDbm(dMeters, txPowerDbm = RSSI_EST.txPowerDbm, pathLossN = RSSI_EST.pathLossN) {
  const d = Math.max(1.0, dMeters);
  return txPowerDbm - 10.0 * pathLossN * Math.log10(d);
}

/**
 * Method C1 — Walk-aperture RSSI localization.
 *
 * Combines finder-side BLE RSSI samples (raw or Kalman-filtered) with the finder's own GPS track
 * to estimate a quasi-static friend's position `{ lat, lon, accM }` using a deterministic 2D
 * Huber-weighted Bayesian grid posterior.
 *
 * @param {Array<{t?: number, at?: number, tSec?: number, rssi?: number, rssiDbm?: number}>} samples
 * @param {Array<{t?: number, at?: number, tSec?: number, lat: number, lon: number, accM?: number}>} ownTrack
 * @param {object} [opts]
 * @returns {{lat: number, lon: number, accM: number, samplesUsed: number, apertureM: number} | null}
 */
export function estimateFromWalk(samples, ownTrack, opts = {}) {
  if (!Array.isArray(samples) || !Array.isArray(ownTrack)) return null;

  const txPowerDbm = Number.isFinite(opts.txPowerDbm) ? opts.txPowerDbm : RSSI_EST.txPowerDbm;
  const pathLossN = Number.isFinite(opts.pathLossN) && opts.pathLossN > 0 ? opts.pathLossN : RSSI_EST.pathLossN;
  const sigmaDb = Number.isFinite(opts.rssiSigmaDb) && opts.rssiSigmaDb > 0 ? opts.rssiSigmaDb : RSSI_EST.rssiSigmaDb;
  const huberK = Number.isFinite(opts.huberK) && opts.huberK > 0 ? opts.huberK : RSSI_EST.huberK;
  const minSamples = Number.isFinite(opts.minWalkSamples) ? opts.minWalkSamples : RSSI_EST.minWalkSamples;
  const minApertureM = Number.isFinite(opts.minTrackApertureM) ? opts.minTrackApertureM : RSSI_EST.minTrackApertureM;
  const maxGapSec = Number.isFinite(opts.maxSampleTrackGapSec) ? opts.maxSampleTrackGapSec : RSSI_EST.maxSampleTrackGapSec;
  const maxWindowSec = Number.isFinite(opts.maxWalkWindowSec) ? opts.maxWalkWindowSec : RSSI_EST.maxWalkWindowSec;

  const cleanTrack = [];
  for (const p of ownTrack) {
    const t = sampleTime(p);
    if (!Number.isFinite(t) || !isValidCoord(p.lat, p.lon)) continue;
    const accM = Number.isFinite(p.accM) && p.accM > 0 ? p.accM : RSSI_EST.defaultOwnAccM;
    cleanTrack.push({ t, lat: p.lat, lon: p.lon, accM });
  }
  if (cleanTrack.length < 2) return null;
  cleanTrack.sort((a, b) => a.t - b.t);

  const cleanSamples = [];
  for (const s of samples) {
    const t = sampleTime(s);
    const rssi = sampleRssi(s);
    if (!Number.isFinite(t) || !isValidRssi(rssi)) continue;
    cleanSamples.push({ t, rssi });
  }
  if (cleanSamples.length < minSamples) return null;
  cleanSamples.sort((a, b) => a.t - b.t);

  const pairedAll = [];
  for (const s of cleanSamples) {
    const pos = interpolateTrack(cleanTrack, s.t, maxGapSec);
    if (pos) pairedAll.push({ t: s.t, rssi: s.rssi, lat: pos.lat, lon: pos.lon, accM: pos.accM });
  }
  if (pairedAll.length < minSamples) return null;

  const tNewest = pairedAll[pairedAll.length - 1].t;
  const paired = pairedAll.filter((p) => tNewest - p.t <= maxWindowSec);
  if (paired.length < minSamples) return null;

  // Origin at mean finder position.
  let lat0 = 0;
  let lon0 = 0;
  for (const p of paired) {
    lat0 += p.lat;
    lon0 += p.lon;
  }
  lat0 /= paired.length;
  lon0 /= paired.length;

  const pts = paired.map((p) => {
    const xy = toLocalXY(p.lat, p.lon, lat0, lon0);
    return { x: xy.x, y: xy.y, rssi: p.rssi, accM: p.accM };
  });

  // Measure track aperture (maximum pairwise separation along the paired track).
  let apertureM = 0;
  for (let i = 0; i < pts.length; i += 1) {
    for (let j = i + 1; j < pts.length; j += 1) {
      const d = Math.hypot(pts[i].x - pts[j].x, pts[i].y - pts[j].y);
      if (d > apertureM) apertureM = d;
    }
  }
  if (apertureM < minApertureM) return null;

  // Center search grid near the strongest-RSSI observations (friend is nearest there).
  const maxRssi = Math.max(...pts.map((p) => p.rssi));
  let anchorX = 0;
  let anchorY = 0;
  let anchorW = 0;
  for (const p of pts) {
    const w = Math.exp((p.rssi - maxRssi) / 4.0);
    anchorX += w * p.x;
    anchorY += w * p.y;
    anchorW += w;
  }
  anchorX /= anchorW;
  anchorY /= anchorW;

  // Estimate rough maximum plausible range from strongest RSSI to size the grid cleanly.
  const estNearestD = Math.pow(10, Math.max(0, (txPowerDbm - maxRssi) / (10 * pathLossN)));
  const halfSpan = clamp(Math.max(30, estNearestD * 1.8 + 15, apertureM * 0.8 + 15), 30, 80);

  const evalGrid = (cx, cy, half, step) => {
    const steps = Math.round((2 * half) / step);
    const cells = [];
    let maxLL = -Infinity;
    for (let ix = 0; ix <= steps; ix += 1) {
      const gx = cx - half + ix * step;
      for (let iy = 0; iy <= steps; iy += 1) {
        const gy = cy - half + iy * step;
        let ll = 0;
        for (let k = 0; k < pts.length; k += 1) {
          const p = pts[k];
          const d = Math.hypot(gx - p.x, gy - p.y);
          const pred = expectedRssiDbm(d, txPowerDbm, pathLossN);
          ll += huberLogLikelihood(p.rssi - pred, sigmaDb, huberK);
        }
        if (ll > maxLL) maxLL = ll;
        cells.push({ x: gx, y: gy, ll });
      }
    }
    let sumW = 0;
    let mx = 0;
    let my = 0;
    let bestCell = cells[0];
    for (const c of cells) {
      if (c.ll === maxLL) bestCell = c;
      const w = Math.exp(c.ll - maxLL);
      sumW += w;
      mx += w * c.x;
      my += w * c.y;
    }
    mx /= sumW;
    my /= sumW;
    let varR = 0;
    for (const c of cells) {
      const w = Math.exp(c.ll - maxLL);
      const dx = c.x - mx;
      const dy = c.y - my;
      varR += w * (dx * dx + dy * dy);
    }
    const rmsM = Math.sqrt(varR / sumW);
    return { mx, my, bestX: bestCell.x, bestY: bestCell.y, rmsM };
  };

  // Coarse 2 m grid across full neighborhood -> captures bimodal/ambiguous uncertainty honestly.
  const coarse = evalGrid(anchorX, anchorY, halfSpan, RSSI_EST.coarseStepM);
  // Fine 0.5 m refinement around the coarse MAP cell for sub-meter centroid precision.
  const fine = evalGrid(coarse.bestX, coarse.bestY, 4.0, RSSI_EST.fineStepM);

  const ownAccMedian = median(pts.map((p) => p.accM));
  // Combine coarse global posterior spread (captures mirror ambiguity) with finder GPS accuracy.
  // Factor 1.25 calibrates 2D RMS radius to ~85% containment.
  const rawAccM = Math.hypot(coarse.rmsM * 1.25, ownAccMedian);
  if (rawAccM > RSSI_EST.maxAmbiguousAccM) return null;

  const accM = clamp(rawAccM, RSSI_EST.minAccM, RSSI_EST.maxAccM);
  // Use fine centroid when posterior is unimodal; otherwise coarse posterior mean.
  const useFine = Math.hypot(fine.mx - coarse.mx, fine.my - coarse.my) <= Math.max(6.0, coarse.rmsM);
  const fx = useFine ? fine.mx : coarse.mx;
  const fy = useFine ? fine.my : coarse.my;
  const out = fromLocalXY(fx, fy, lat0, lon0);

  return {
    lat: out.lat,
    lon: out.lon,
    accM,
    samplesUsed: paired.length,
    apertureM,
  };
}

/**
 * Method C2 — Body-turn RSSI bearing estimation.
 *
 * The finder holds the phone against their chest and rotates ~360°. Human-body attenuation
 * (10–20 dB at 2.4 GHz) creates a cardioid pattern `RSSI(θ) ≈ a0 + c*cos(θ) + s*sin(θ)` whose
 * peak points toward the friend. Returns `{ bearingDeg, spreadDeg }` (never lat/lon), or `null`
 * when coverage or signal contrast is insufficient.
 *
 * @param {Array<{headingDeg: number, rssi?: number, rssiDbm?: number}>} samples
 * @param {object} [opts]
 * @returns {{bearingDeg: number, spreadDeg: number, samplesUsed: number, coverageDeg: number, contrastDb: number} | null}
 */
export function estimateBearingFromTurn(samples, opts = {}) {
  if (!Array.isArray(samples)) return null;

  const minSamples = Number.isFinite(opts.minTurnSamples) ? opts.minTurnSamples : RSSI_EST.minTurnSamples;
  const sectorCount = Number.isFinite(opts.turnSectorCount) ? opts.turnSectorCount : RSSI_EST.turnSectorCount;
  const minCoverageDeg = Number.isFinite(opts.minTurnCoverageDeg) ? opts.minTurnCoverageDeg : RSSI_EST.minTurnCoverageDeg;
  const minContrastDb = Number.isFinite(opts.minTurnContrastDb) ? opts.minTurnContrastDb : RSSI_EST.minTurnContrastDb;

  const clean = [];
  for (const s of samples) {
    if (!s || typeof s !== 'object') continue;
    const h = s.headingDeg;
    const r = sampleRssi(s);
    if (!Number.isFinite(h) || !isValidRssi(r)) continue;
    clean.push({ headingDeg: normalizeDegrees(h), rssi: r });
  }
  if (clean.length < minSamples) return null;

  // Group into equal angular sectors and take per-sector median RSSI to eliminate uneven-speed bias.
  const sectorWidth = 360 / sectorCount;
  const buckets = Array.from({ length: sectorCount }, () => []);
  for (const s of clean) {
    const idx = Math.min(sectorCount - 1, Math.floor(s.headingDeg / sectorWidth));
    buckets[idx].push(s.rssi);
  }

  const sectors = [];
  for (let i = 0; i < sectorCount; i += 1) {
    if (buckets[i].length > 0) {
      const centerDeg = (i + 0.5) * sectorWidth;
      sectors.push({
        rad: centerDeg * DEG_TO_RAD,
        rssi: median(buckets[i]),
      });
    }
  }

  const coverageDeg = sectors.length * sectorWidth;
  if (coverageDeg < minCoverageDeg || sectors.length < 4) return null;

  let minR = Infinity;
  let maxR = -Infinity;
  for (const s of sectors) {
    if (s.rssi < minR) minR = s.rssi;
    if (s.rssi > maxR) maxR = s.rssi;
  }
  const contrastDb = maxR - minR;
  if (contrastDb < minContrastDb) return null;

  // Exact 3×3 normal equations for r_k ≈ a0 + c * cos(θ_k) + s * sin(θ_k).
  const m = sectors.length;
  let sumC = 0;
  let sumS = 0;
  let sumCC = 0;
  let sumSS = 0;
  let sumCS = 0;
  let sumR = 0;
  let sumRC = 0;
  let sumRS = 0;
  for (const sec of sectors) {
    const c = Math.cos(sec.rad);
    const s = Math.sin(sec.rad);
    sumC += c;
    sumS += s;
    sumCC += c * c;
    sumSS += s * s;
    sumCS += c * s;
    sumR += sec.rssi;
    sumRC += sec.rssi * c;
    sumRS += sec.rssi * s;
  }

  const A = [
    [m, sumC, sumS],
    [sumC, sumCC, sumCS],
    [sumS, sumCS, sumSS],
  ];
  const b = [sumR, sumRC, sumRS];
  const sol = solve3x3(A, b);
  if (!sol) return null;

  const [a0, cCoef, sCoef] = sol;
  const amp = Math.hypot(cCoef, sCoef);
  if (!Number.isFinite(amp) || amp < minContrastDb * 0.25) return null;

  const bearingDeg = normalizeDegrees(Math.atan2(sCoef, cCoef) * RAD_TO_DEG);

  // Residual RMS of cardioid fit -> maps SNR monotonically into [30°, 60°] cone half-width.
  let sqErr = 0;
  for (const sec of sectors) {
    const pred = a0 + cCoef * Math.cos(sec.rad) + sCoef * Math.sin(sec.rad);
    const err = sec.rssi - pred;
    sqErr += err * err;
  }
  const resRms = Math.sqrt(sqErr / m);
  const snr = amp / Math.max(1.0, resRms);
  const spreadDeg = clamp(
    RSSI_EST.minSpreadDeg + (RSSI_EST.maxSpreadDeg - RSSI_EST.minSpreadDeg) / (1.0 + Math.max(0, snr - 0.5)),
    RSSI_EST.minSpreadDeg,
    RSSI_EST.maxSpreadDeg,
  );

  return {
    bearingDeg,
    spreadDeg,
    samplesUsed: clean.length,
    coverageDeg,
    contrastDb,
  };
}

function solve3x3(mat, rhs) {
  const a = mat.map((row, i) => [...row, rhs[i]]);
  for (let col = 0; col < 3; col += 1) {
    let pivot = col;
    for (let r = col + 1; r < 3; r += 1) {
      if (Math.abs(a[r][col]) > Math.abs(a[pivot][col])) pivot = r;
    }
    if (Math.abs(a[pivot][col]) < 1e-10) return null;
    if (pivot !== col) {
      const tmp = a[col];
      a[col] = a[pivot];
      a[pivot] = tmp;
    }
    const div = a[col][col];
    for (let k = col; k < 4; k += 1) a[col][k] /= div;
    for (let r = 0; r < 3; r += 1) {
      if (r === col) continue;
      const factor = a[r][col];
      for (let k = col; k < 4; k += 1) a[r][k] -= factor * a[col][k];
    }
  }
  return [a[0][3], a[1][3], a[2][3]];
}

/**
 * Helper to format a walk-aperture estimate as a LOC-FUSE source C entry (`source: 'rssi'`).
 */
export function toFuseSource(estimate, atSec) {
  if (!estimate) return null;
  return {
    source: 'rssi',
    lat: estimate.lat,
    lon: estimate.lon,
    accM: estimate.accM,
    at: atSec,
  };
}

export { haversineMeters, normalizeDegrees };
