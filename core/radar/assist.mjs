// LOC-ASSIST phase 1 (task 0fff0301): a phone without a usable own fix estimates where it is from
// friends that know theirs. No wire change: the anchors are friends' LOC fixes we already receive
// (BLE LOC or NET-LOC) plus our own BLE RSSI distance to them.
//
// The derived position is LOCAL ONLY: it is shown on the map as "approximate, via nearby friends" and
// may pick the venue, but it is never sent in LOC, NET-LOC or any other frame (docs/spec/LOC-ASSIST.md).

import { haversineMeters } from './radar.mjs';

export const LOC_ASSIST = Object.freeze({
  /** Own fix is usable when at most this old (s) — RADAR3.ownFixMaxAgeSec. */
  ownMaxAgeSec: 10,
  /** Own fix is usable when its accuracy is at most this (m). */
  ownMaxAccuracyM: 50,
  /** Anchor fix (finder receive clock) at most this old (s) — the NET-LOC TTL. */
  anchorMaxAgeSec: 60,
  /** Anchor fix accuracy at most this (m): an anchor that does not know where it is cannot help. */
  anchorMaxAccuracyM: 30,
  /** Anchor RSSI at most this old (s). */
  rssiMaxAgeSec: 10,
  /** Anchor RSSI at least this strong (dBm, inclusive): weaker means "somewhere in the hall". */
  rssiMinDbm: -80,
  /** At most this many anchors (strongest RSSI first) enter the solve. */
  maxAnchors: 8,
  /** Gauss-Newton iterations for >= 2 anchors (fixed, so every port gets the same answer). */
  iterations: 20,
  /** The result accuracy is never below this (m). */
  minAccuracyM: 3,
});

const EARTH_R = 6371000;
const rad = (d) => (d * Math.PI) / 180;

/** Own fix usable on its own: present, fresh, accurate and not flagged indoor-wrong (LOC-FAR). */
export function ownFixUsable(own) {
  return Boolean(own) &&
    [own.lat, own.lon, own.accuracyM, own.age].every(Number.isFinite) &&
    own.accuracyM > 0 && own.accuracyM <= LOC_ASSIST.ownMaxAccuracyM &&
    own.age >= 0 && own.age <= LOC_ASSIST.ownMaxAgeSec &&
    own.indoorWrong !== true;
}

/**
 * Anchors that may be used, strongest RSSI first (ties: id ascending), at most `maxAnchors`.
 * anchor = {id, lat, lon, accuracyM, rxAt, rssiDbm, rssiAgeSec, rssiDistanceM}
 */
export function usableAnchors(anchors, now) {
  const ok = (anchors ?? []).filter((a) => a &&
    [a.lat, a.lon, a.accuracyM, a.rxAt, a.rssiDbm, a.rssiAgeSec, a.rssiDistanceM].every(Number.isFinite) &&
    a.accuracyM > 0 && a.accuracyM <= LOC_ASSIST.anchorMaxAccuracyM &&
    now - a.rxAt >= 0 && now - a.rxAt <= LOC_ASSIST.anchorMaxAgeSec &&
    a.rssiAgeSec >= 0 && a.rssiAgeSec <= LOC_ASSIST.rssiMaxAgeSec &&
    a.rssiDbm >= LOC_ASSIST.rssiMinDbm &&
    a.rssiDistanceM >= 0);
  ok.sort((x, y) => (y.rssiDbm - x.rssiDbm) || (String(x.id) < String(y.id) ? -1 : String(x.id) > String(y.id) ? 1 : 0));
  return ok.slice(0, LOC_ASSIST.maxAnchors);
}

/**
 * @returns {null | {lat, lon, accuracyM, method: 'single'|'multi', anchorIds: string[]}}
 *   null when the own fix is usable (no assist) or no anchor qualifies.
 */
export function assistOwnPosition({ now, own = null, anchors = [] }) {
  if (ownFixUsable(own)) return null;
  const use = usableAnchors(anchors, now);
  if (use.length === 0) return null;
  const anchorIds = use.map((a) => String(a.id));
  if (use.length === 1) {
    const a = use[0];
    return {
      lat: a.lat,
      lon: a.lon,
      accuracyM: Math.max(LOC_ASSIST.minAccuracyM, a.accuracyM + a.rssiDistanceM),
      method: 'single',
      anchorIds,
    };
  }

  // Local tangent plane around the first (strongest) anchor: x east, y north, metres.
  const lat0 = use[0].lat;
  const lon0 = use[0].lon;
  const kx = rad(1) * EARTH_R * Math.cos(rad(lat0));
  const ky = rad(1) * EARTH_R;
  const pts = use.map((a) => {
    const sigma = a.accuracyM + Math.max(1, a.rssiDistanceM);
    return { x: (a.lon - lon0) * kx, y: (a.lat - lat0) * ky, d: a.rssiDistanceM, w: 1 / (sigma * sigma), acc: a.accuracyM };
  });
  const sw = pts.reduce((s, p) => s + p.w, 0);
  // Start at the weighted centroid of the anchors.
  let x = pts.reduce((s, p) => s + p.w * p.x, 0) / sw;
  let y = pts.reduce((s, p) => s + p.w * p.y, 0) / sw;
  // Weighted Gauss-Newton on sum w (|P - A| - d)^2, fixed iteration count.
  for (let it = 0; it < LOC_ASSIST.iterations; it++) {
    let a11 = 0;
    let a12 = 0;
    let a22 = 0;
    let b1 = 0;
    let b2 = 0;
    for (const p of pts) {
      const dx = x - p.x;
      const dy = y - p.y;
      const r = Math.hypot(dx, dy);
      if (r < 1e-6) continue; // on the anchor: direction undefined, skip this term this round
      const ux = dx / r;
      const uy = dy / r;
      const res = r - p.d;
      a11 += p.w * ux * ux;
      a12 += p.w * ux * uy;
      a22 += p.w * uy * uy;
      b1 += p.w * ux * res;
      b2 += p.w * uy * res;
    }
    // Levenberg damping (tiny, fixed): keeps the solve defined when every anchor is on one line
    // (the cross-line component of the step is then 0, so the point slides along the line).
    const damp = 1e-6 * sw;
    a11 += damp;
    a22 += damp;
    const det = a11 * a22 - a12 * a12;
    if (!(det > 0)) break;
    const sx = (a22 * b1 - a12 * b2) / det;
    const sy = (a11 * b2 - a12 * b1) / det;
    x -= sx;
    y -= sy;
    if (Math.hypot(sx, sy) < 1e-4) break;
  }
  // Accuracy: weighted RMS range residual + weighted mean anchor accuracy.
  let rss = 0;
  let accSum = 0;
  for (const p of pts) {
    const res = Math.hypot(x - p.x, y - p.y) - p.d;
    rss += p.w * res * res;
    accSum += p.w * p.acc;
  }
  const accuracyM = Math.max(LOC_ASSIST.minAccuracyM, Math.sqrt(rss / sw) + accSum / sw);
  return { lat: lat0 + y / ky, lon: lon0 + x / kx, accuracyM, method: 'multi', anchorIds };
}

/** Distance helper for tests and callers (re-export, so ports can mirror one module). */
export { haversineMeters };
