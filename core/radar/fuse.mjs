/**
 * LOC-FUSE (docs/spec/LOC-FUSE.md): the redundant per-friend location of the human lead's request
 * (2026-12-13) — at least 3 methods, the final position is an average of the methods, and a method
 * that lands where the others do not is ELIMINATED from that average.
 *
 * Methods (per friend):
 *   A `ble`  = the friend's own GPS over BLE, RADAR-3 `LOC` (already on main, r6)
 *   B `net`  = the same fix over the internet, NET-LOC mailbox (RADAR-3 §NET)
 *   C `rssi` = finder-side estimate from RSSI, LOC-RSSI-EST (walk-aperture)
 *
 * Pure functions, zero dependencies (the distance helper is RADAR-3's). iOS and Android must
 * reproduce core/radar/traces/fuse_vectors.json exactly.
 */

import { RADAR3, RADAR6, haversineMeters, plotR6 } from './radar.mjs';

export const FUSE = Object.freeze({
  /** Outlier gate: a source is out when dist(source, centre) > k * sqrt(acc_s^2 + acc_centre^2). */
  k: 2.5,
  /**
   * Per-method expiry (s), taken from the r6 contract: a BLE fix lives 45 s (RADAR-6.peerFixTtlSec),
   * a NET-LOC mailbox fix 60 s (RADAR-3.netFixMaxAgeSec), an RSSI estimate 10 s.
   */
  ttlSec: Object.freeze({ ble: RADAR6.peerFixTtlSec, net: RADAR3.netFixMaxAgeSec, rssi: 10 }),
  /** A fix whose `at` is at most this far in the future is a clock skew, not a bad source. */
  futureToleranceSec: RADAR6.smoothWindowSec,
});

const isNum = (v) => typeof v === 'number' && Number.isFinite(v);
const weight = (accM) => 1 / (accM * accM);

/** First value whose cumulative weight reaches half of the total (standard weighted median). */
function weightedMedian(pairs) {
  const sorted = [...pairs].sort((a, b) => a.value - b.value || b.w - a.w);
  const half = sorted.reduce((sum, p) => sum + p.w, 0) / 2;
  let acc = 0;
  for (const p of sorted) {
    acc += p.w;
    if (acc >= half) return p.value;
  }
  return sorted[sorted.length - 1].value;
}

/** Marginal weighted median of the cloud: the robust centre, one axis at a time. */
function weightedCentre(list) {
  return {
    lat: weightedMedian(list.map((v) => ({ value: v.lat, w: weight(v.accM) }))),
    lon: weightedMedian(list.map((v) => ({ value: v.lon, w: weight(v.accM) }))),
  };
}

/** The centre sits on (or next to) one of the inputs: its accuracy is the centre's own uncertainty. */
function centreAccuracyM(list, centre) {
  let best = null;
  let bestD = Infinity;
  for (const v of list) {
    const d = haversineMeters(centre.lat, centre.lon, v.lat, v.lon);
    if (d < bestD || (d === bestD && best != null && v.accM < best.accM)) {
      best = v;
      bestD = d;
    }
  }
  return best ? best.accM : 0;
}

function isOutlier(v, centre, accCentreM, k) {
  const d = haversineMeters(centre.lat, centre.lon, v.lat, v.lon);
  return d > k * Math.sqrt(v.accM * v.accM + accCentreM * accCentreM);
}

/** More precise wins; ties break on the method name so every port picks the same source. */
function mostPrecise(list) {
  return [...list].sort((a, b) => a.accM - b.accM || (a.source < b.source ? -1 : a.source > b.source ? 1 : 0))[0];
}

/**
 * Final fix from the kept methods: weighted mean (w = 1/acc^2, the human lead's "average of the
 * methods"), with the combined accuracy floored at the best single method's accuracy — a mean of
 * three correlated GPS fixes is not three times more accurate than the best of them.
 */
function combine(used, rejectedSources, conflict) {
  const sumW = used.reduce((sum, u) => sum + weight(u.accM), 0);
  const lat = used.reduce((sum, u) => sum + u.lat * weight(u.accM), 0) / sumW;
  const lon = used.reduce((sum, u) => sum + u.lon * weight(u.accM), 0) / sumW;
  const combined = 1 / Math.sqrt(sumW);
  const floor = Math.min(...used.map((u) => u.accM));
  return {
    lat,
    lon,
    accM: Math.max(combined, floor),
    used: used.map((u) => u.source),
    rejected: rejectedSources,
    conflict,
  };
}

/**
 * Fuses one friend's location methods into a single fix.
 *
 * @param {Array<{source:'ble'|'net'|'rssi', lat:number, lon:number, accM:number, at:number}>} sources
 *        `at` is the local (finder) receive time in seconds, same clock as `now`; one fix per method
 *        (the first entry of a method wins, the caller keeps its freshest one).
 * @param {number} now local seconds.
 * @param {{k?:number}} [opts] `k` overrides the outlier gate (default FUSE.k = 2.5).
 * @returns {{lat:number, lon:number, accM:number, used:string[], rejected:string[], conflict:boolean}|null}
 *          null when no method has a usable, unexpired fix. `used`/`rejected` keep the input order.
 */
export function fuseLocations(sources, now, opts = {}) {
  const k = isNum(opts.k) && opts.k > 0 ? opts.k : FUSE.k;
  const valid = [];
  for (const s of Array.isArray(sources) ? sources : []) {
    if (!s || typeof s !== 'object') continue;
    const ttl = FUSE.ttlSec[s.source];
    if (!ttl) continue; // unknown method (or a future one): ignored, never fused blind
    const { lat, lon, accM, at } = s;
    if (!isNum(lat) || !isNum(lon) || !isNum(accM) || !isNum(at)) continue;
    if (accM <= 0 || Math.abs(lat) > 90 || Math.abs(lon) > 180) continue;
    const age = now - at;
    if (age > ttl || age < -FUSE.futureToleranceSec) continue;
    if (valid.some((v) => v.source === s.source)) continue;
    valid.push({ source: s.source, lat, lon, accM, at, ageSec: age });
  }
  if (valid.length === 0) return null;
  if (valid.length === 1) return combine(valid, [], false);

  // Robust centre first (a weighted median ignores a far source by construction), then one
  // refinement pass on the kept set so the gate is measured from the consensus, not from the cloud.
  let kept = valid;
  let rejected = [];
  for (let pass = 0; pass < 2; pass += 1) {
    const centre = weightedCentre(kept);
    const accCentreM = centreAccuracyM(kept, centre);
    rejected = valid.filter((v) => !kept.includes(v) || isOutlier(v, centre, accCentreM, k));
    const next = valid.filter((v) => !rejected.includes(v));
    if (next.length === kept.length) break;
    kept = next;
  }

  // Two contradictory methods (or three that agree with nobody): keep the more precise, flag it.
  if (kept.length < 2) {
    const win = mostPrecise(valid);
    return combine([win], valid.filter((v) => v !== win).map((v) => v.source), true);
  }
  return combine(kept, rejected.map((v) => v.source), false);
}

/**
 * The r6 interface: `plotR6` takes a single peer fix, so hand it the fused fix instead of only the
 * BLE one. `rxAt = now` because `fuseLocations` already applied the per-method TTL.
 * Ports: `peer` = {lat, lon, accuracyM, rxAt}; `peerHistory` stays the raw (unfused) history.
 */
export function fusedPeerFix(fused, now) {
  return fused ? { lat: fused.lat, lon: fused.lon, accuracyM: fused.accM, rxAt: now } : null;
}

/**
 * r6 with the fused fix: one call per friend per radar frame.
 * @param {object} s plotR6 arguments plus `sources` (the friend's methods).
 * @returns {{fused: object|null, plot: object}} the fused fix and the r6 plot it produced.
 */
export function plotR6Fused({ now, own, sources, ownHistory = [], peerHistory = [], rssiDistanceM = null, rangeM = null, peerMaxAgeSec, k, rssiDbm = null, rssiAgeSec = null, rssiContradicted = null, headingAccuracyDeg = null }) {
  const fused = fuseLocations(sources, now, k == null ? {} : { k });
  const plot = plotR6({
    now,
    own,
    peer: fusedPeerFix(fused, now),
    ownHistory,
    peerHistory,
    rssiDistanceM,
    rangeM,
    rssiDbm,
    rssiAgeSec,
    rssiContradicted,
    headingAccuracyDeg,
    ...(peerMaxAgeSec == null ? {} : { peerMaxAgeSec }),
  });
  return { fused, plot };
}
