// FIND-WARMTH (d4b9c76f, field bug "Colder at 1.5 m"): the Find hot/cold state is a LEVEL BY DISTANCE,
// never an RSSI trend. Pure, deterministic reference for the iOS and Android ports; vectors in
// traces/warmth_vectors.json (node core/radar/gen_warmth.mjs [--check]). No wire change.
//
// Contract:
//  1. Distance input = the best estimate available (findDistanceM): UWB, else a GPS/fused distance that is
//     larger than its halo, else the CAL-2 RSSI distance, else the GPS distance (inside its halo).
//  2. Samples of that distance are kept for the last 2 s (t in [now - 2, now]); the level is computed from
//     their MEDIAN (even count: mean of the two middle values).
//  3. Nominal levels: Very hot <= 2 m, Hot (2, 10], Warm (10, 20], Cool (20, 50], Cold > 50 m.
//  4. Hysteresis: going HOTTER happens at the nominal boundary (d <= b); going COLDER needs d > b + h, with
//     h = 1 m at the 2 m and 10 m boundaries and 3 m at the 20 m and 50 m boundaries. A non-finite median
//     keeps the previous level.
//  5. Trend is only a secondary arrow: 'closer' / 'farther' when the Kalman RSSI changed by >= 3 dB between
//     the newest sample and the newest sample at least 4 s older; otherwise null. Never the main state.
//     No arrow during the first 6 s (inclusive) of a Find session (the CAL-2 Kalman converges from its first sample and
//     would show a false 'closer').
//  6. `changed` is true when the level differs from the previous non-null level (one haptic per change).

export const FIND_WARMTH = Object.freeze({
  levels: Object.freeze(['very_hot', 'hot', 'warm', 'cool', 'cold']),
  /** Upper bound (inclusive) of levels 0..3, in metres. */
  boundariesM: Object.freeze([2, 10, 20, 50]),
  /** Extra distance needed to go COLDER across boundary i. */
  hysteresisM: Object.freeze([1, 1, 3, 3]),
  medianWindowSec: 2,
  trendMinSpanSec: 4,
  trendMinDeltaDb: 3,
  /** No trend arrow until this long after the first step of a Find session (Kalman warm-up). */
  trendWarmupSec: 6,
  /** RSSI samples older than this are pruned by findWarmthStep. */
  trendKeepSec: 10,
});

/** Level index from the nominal boundaries only (no hysteresis). */
export function warmthLevelNominal(distanceM) {
  const d = Math.max(0, distanceM);
  const b = FIND_WARMTH.boundariesM;
  for (let i = 0; i < b.length; i += 1) {
    if (d <= b[i]) return i;
  }
  return b.length;
}

/**
 * Level index with hysteresis. `prevLevel` null → nominal level. Non-finite distance → `prevLevel`.
 * @returns {number|null}
 */
export function warmthLevel(distanceM, prevLevel = null) {
  if (!Number.isFinite(distanceM)) return prevLevel ?? null;
  const nominal = warmthLevelNominal(distanceM);
  if (prevLevel == null || !Number.isInteger(prevLevel) || prevLevel < 0 || prevLevel > 4) return nominal;
  if (nominal <= prevLevel) return nominal; // hotter (or same): nominal boundary
  const d = Math.max(0, distanceM);
  const b = FIND_WARMTH.boundariesM;
  const h = FIND_WARMTH.hysteresisM;
  let level = prevLevel;
  while (level < b.length && d > b[level] + h[level]) level += 1;
  return level;
}

/** Median of the finite, non-negative distances with t in [now - 2 s, now]; null when none. */
export function medianDistanceM(samples, nowSec) {
  if (!Array.isArray(samples)) return null;
  const w = FIND_WARMTH.medianWindowSec;
  const ds = samples
    .filter((s) => s && Number.isFinite(s.t) && Number.isFinite(s.d) && s.d >= 0 &&
      nowSec - s.t >= 0 && nowSec - s.t <= w)
    .map((s) => s.d)
    .sort((a, b) => a - b);
  if (ds.length === 0) return null;
  const mid = Math.floor(ds.length / 2);
  return ds.length % 2 === 1 ? ds[mid] : (ds[mid - 1] + ds[mid]) / 2;
}

/**
 * Secondary trend arrow from Kalman-smoothed RSSI samples [{t, rssi}] (ascending t).
 * @returns {'closer'|'farther'|null}
 */
export function warmthTrend(rssiSamples) {
  if (!Array.isArray(rssiSamples) || rssiSamples.length < 2) return null;
  const last = rssiSamples[rssiSamples.length - 1];
  if (!last || !Number.isFinite(last.t) || !Number.isFinite(last.rssi)) return null;
  let past = null;
  for (let i = rssiSamples.length - 2; i >= 0; i -= 1) {
    const s = rssiSamples[i];
    if (s && Number.isFinite(s.t) && Number.isFinite(s.rssi) && last.t - s.t >= FIND_WARMTH.trendMinSpanSec) {
      past = s;
      break;
    }
  }
  if (!past) return null;
  const delta = last.rssi - past.rssi;
  if (delta >= FIND_WARMTH.trendMinDeltaDb) return 'closer';
  if (delta <= -FIND_WARMTH.trendMinDeltaDb) return 'farther';
  return null;
}

/**
 * Best distance estimate for Find (rule 1). Inputs may be null.
 * @param {{uwbM?:number|null, gpsDistanceM?:number|null, gpsHaloM?:number|null, rssiDistanceM?:number|null}} s
 * @returns {{distanceM:number, source:'uwb'|'gps'|'rssi'}|null}
 */
export function findDistanceM({ uwbM = null, gpsDistanceM = null, gpsHaloM = null, rssiDistanceM = null } = {}) {
  if (Number.isFinite(uwbM) && uwbM >= 0) return { distanceM: uwbM, source: 'uwb' };
  const gpsOk = Number.isFinite(gpsDistanceM) && gpsDistanceM >= 0;
  const halo = Number.isFinite(gpsHaloM) && gpsHaloM >= 0 ? gpsHaloM : 0;
  if (gpsOk && gpsDistanceM > halo) return { distanceM: gpsDistanceM, source: 'gps' };
  if (Number.isFinite(rssiDistanceM) && rssiDistanceM >= 0) return { distanceM: rssiDistanceM, source: 'rssi' };
  if (gpsOk) return { distanceM: gpsDistanceM, source: 'gps' };
  return null;
}

/** Empty tracker state. */
export function newWarmthState() {
  return { samples: [], rssi: [], level: null, startedAt: null };
}

/**
 * One step: adds the distance (and optional Kalman RSSI) sample at `now`, returns the new state and output.
 * Samples outside the median window / trend keep window are pruned. Does not mutate `state`.
 * @param {{samples:Array, rssi:Array, level:number|null, startedAt:number|null}} state
 * @param {{now:number, distanceM?:number|null, rssi?:number|null}} input
 */
export function findWarmthStep(state, { now, distanceM = null, rssi = null }) {
  const samples = state.samples.filter((s) => now - s.t >= 0 && now - s.t <= FIND_WARMTH.medianWindowSec);
  if (Number.isFinite(distanceM) && distanceM >= 0) samples.push({ t: now, d: distanceM });
  const rssiSamples = state.rssi.filter((s) => now - s.t >= 0 && now - s.t <= FIND_WARMTH.trendKeepSec);
  if (Number.isFinite(rssi)) rssiSamples.push({ t: now, rssi });
  const medianM = medianDistanceM(samples, now);
  const level = warmthLevel(medianM ?? NaN, state.level);
  const changed = state.level != null && level != null && level !== state.level;
  const startedAt = state.startedAt ?? now;
  const warmedUp = now - startedAt > FIND_WARMTH.trendWarmupSec;
  return {
    state: { samples, rssi: rssiSamples, level, startedAt },
    level,
    levelName: level == null ? null : FIND_WARMTH.levels[level],
    medianM,
    trend: warmedUp ? warmthTrend(rssiSamples) : null,
    changed,
  };
}
