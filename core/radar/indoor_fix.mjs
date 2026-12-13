/**
 * RADAR-INDOOR-1 (task 5f65ead9): F6 of `docs/research/radar-precision-2026-12-13.md`
 * (branch `docs/radar-precision-research` @ f8a3b28) — indoor / low-quality OWN-FIX detection,
 * "positioning is approximate here".
 *
 * RC4 in that research: indoors the own fix is often confident but wrong, and nothing gates its
 * quality. F6's heuristic (a hypothesis, to tune from the field log): a fix is *poor* when
 *
 *   - iOS shape: `horizontalAccuracy >= 27 m` AND `speedAccuracy < 0` AND `courseAccuracy < 0`
 *     (a negative accuracy is the platform saying "unknown" — typical of a Wi-Fi fix), or
 *   - Android shape: `provider` is `network` or `fused` and `hasGnss` is false,
 *
 * and positioning counts as approximate once poor fixes are sustained for >= 20 s. A good fix, or
 * a gap between own fixes longer than `maxGapSec`, restarts the run.
 *
 * What being approximate changes — one source of truth, `indoorFixEffects`:
 *   - the bearing is switched off (F2 rule: approximate => `bearingKnown` false), and
 *   - distances fall back to the RSSI bands (`distanceSource` `'rssi'`).
 * When the fix is not poor, both stay `null` and the caller decides (we do not invent a decision).
 *
 * This module never reads and never emits coordinates: inputs are accuracy / provider / motion
 * fields and timestamps only. Pure, deterministic, zero-dependency ESM; the iOS and Android ports
 * must reproduce `core/radar/traces/indoor_fix_vectors.json`.
 */

/** F6 constants (tunable; a hypothesis until the venue log proves or disproves RC4). */
export const INDOOR_FIX = Object.freeze({
  /** Poor-fix accuracy threshold (m): at or above this the own fix is Wi-Fi-grade on iOS. */
  minAccuracyM: 27,
  /** A poor run must last at least this long (s) before "positioning is approximate here". */
  sustainedSec: 20,
  /** Consecutive own fixes further apart than this (s) do not form one sustained run. */
  maxGapSec: 5,
});

/** Step outcomes, mirrored by the ports so the LOG reason strings stay identical. */
export const INDOOR_FIX_REASONS = Object.freeze({
  /** The sample could not be normalized (garbage, no `at`, negative iOS accuracy). */
  invalidFix: 'invalid_fix',
  /** The sample is older than the previous one; the fold ignores it. */
  outOfOrder: 'out_of_order',
  /** A good fix: the poor run (if any) is dropped. */
  goodFix: 'good_fix',
  /** A poor fix inside a run that is still shorter than `sustainedSec`. */
  poorPending: 'poor_pending',
  /** A poor fix in a run that has reached `sustainedSec`: positioning is approximate. */
  poorSustained: 'poor_sustained',
  /** The gap to the previous fix exceeded `maxGapSec` and the new fix is good. */
  gapResetGoodFix: 'gap_reset_good_fix',
  /** The gap to the previous fix exceeded `maxGapSec`; this poor fix starts a new run. */
  gapResetPoorFix: 'gap_reset_poor_fix',
});

const isNum = (v) => typeof v === 'number' && Number.isFinite(v);

/** Effective options: caller overrides on top of the F6 defaults. */
function resolveOpts(opts) {
  return { ...INDOOR_FIX, ...(opts && typeof opts === 'object' ? opts : {}) };
}

/** Fold start: nothing seen yet, not approximate. A fresh object, so no state is ever shared. */
export function initialIndoorFixState() {
  return Object.freeze({ approximate: false, poorSinceSec: null, lastAtSec: null, reason: null });
}

/**
 * Maps one platform fix to the single shape the heuristic works on.
 *
 * Accepts iOS `{ horizontalAccuracy, speedAccuracy, courseAccuracy, at }` and Android
 * `{ accuracyM, provider, hasGnss, at }`. The shape is derived from the fields present: a
 * `provider`/`hasGnss` field makes it the Android shape, everything else the iOS shape.
 *
 * @param {object|null} raw platform fix (never a coordinate: unknown keys are ignored)
 * @returns {object|null} frozen `{ at, accM, platform, provider, hasGnss, speedAccuracy,
 *   courseAccuracy }`, or `null` when the sample is garbage (not an object, no finite `at`, no
 *   accuracy, or a negative accuracy — iOS uses a negative `horizontalAccuracy` for an invalid fix)
 */
export function normalizeFix(raw) {
  if (raw == null || typeof raw !== 'object') return null;
  if (!isNum(raw.at)) return null;

  // iOS reports `horizontalAccuracy`, Android `accuracyM` (or the normalized `accM`).
  const accM = isNum(raw.accM)
    ? raw.accM
    : isNum(raw.horizontalAccuracy)
      ? raw.horizontalAccuracy
      : isNum(raw.accuracyM)
        ? raw.accuracyM
        : null;
  if (accM == null || accM < 0) return null;

  const provider = typeof raw.provider === 'string' ? raw.provider.toLowerCase() : null;
  const hasGnss = typeof raw.hasGnss === 'boolean' ? raw.hasGnss : null;
  const platform = provider != null || hasGnss != null ? 'android' : 'ios';

  return Object.freeze({
    at: raw.at,
    accM,
    platform,
    provider,
    hasGnss,
    speedAccuracy: isNum(raw.speedAccuracy) ? raw.speedAccuracy : null,
    courseAccuracy: isNum(raw.courseAccuracy) ? raw.courseAccuracy : null,
  });
}

/** The normalized form of `fix` (already-normalized input is passed through untouched). */
function asFix(fix) {
  if (fix && typeof fix === 'object' && typeof fix.platform === 'string' && isNum(fix.at)) return fix;
  return normalizeFix(fix);
}

/**
 * F6 "poor fix" test on one sample (raw or already normalized).
 *
 * iOS shape: `accM >= minAccuracyM` with both `speedAccuracy` and `courseAccuracy` negative.
 * Android shape: `provider` `network`/`fused` with `hasGnss === false`.
 *
 * @param {object|null} fix raw platform fix or a `normalizeFix` result
 * @param {object} [opts] overrides for `INDOOR_FIX` (only `minAccuracyM` matters here)
 * @returns {boolean} `false` for a good fix and for garbage input
 */
export function isPoorFix(fix, opts) {
  const f = asFix(fix);
  if (!f) return false;
  const o = resolveOpts(opts);

  if (f.platform === 'android') {
    if (f.hasGnss !== false) return false;
    return f.provider === 'network' || f.provider === 'fused';
  }

  return (
    f.accM >= o.minAccuracyM &&
    f.speedAccuracy != null &&
    f.speedAccuracy < 0 &&
    f.courseAccuracy != null &&
    f.courseAccuracy < 0
  );
}

/**
 * Folds one own fix into the indoor-detection state. Never mutates `state`.
 *
 * The run starts at the first poor fix and is declared approximate once the run reaches
 * `sustainedSec`; a good fix or a gap longer than `maxGapSec` restarts it. Garbage samples
 * (`invalidFix`) and samples older than the previous one (`outOfOrder`) leave the state as is.
 *
 * @param {object} state previous state (usually from `initialIndoorFixState`)
 * @param {object|null} rawFix one platform fix
 * @param {object} [opts] overrides for `INDOOR_FIX`
 * @returns {object} new `{ approximate, poorSinceSec, lastAtSec, reason }`
 */
export function indoorFixStep(state, rawFix, opts) {
  const o = resolveOpts(opts);
  const prev = state && typeof state === 'object' ? state : initialIndoorFixState();
  const fix = asFix(rawFix);

  if (!fix) return { ...prev, reason: INDOOR_FIX_REASONS.invalidFix };
  if (isNum(prev.lastAtSec) && fix.at < prev.lastAtSec) {
    return { ...prev, reason: INDOOR_FIX_REASONS.outOfOrder };
  }

  const gapTooLong = isNum(prev.lastAtSec) && fix.at - prev.lastAtSec > o.maxGapSec;
  const poor = isPoorFix(fix, o);

  if (!poor) {
    return {
      approximate: false,
      poorSinceSec: null,
      lastAtSec: fix.at,
      reason: gapTooLong ? INDOOR_FIX_REASONS.gapResetGoodFix : INDOOR_FIX_REASONS.goodFix,
    };
  }

  const poorSinceSec = gapTooLong || !isNum(prev.poorSinceSec) ? fix.at : prev.poorSinceSec;
  const approximate = fix.at - poorSinceSec >= o.sustainedSec;
  return {
    approximate,
    poorSinceSec,
    lastAtSec: fix.at,
    reason: approximate
      ? INDOOR_FIX_REASONS.poorSustained
      : gapTooLong
        ? INDOOR_FIX_REASONS.gapResetPoorFix
        : INDOOR_FIX_REASONS.poorPending,
  };
}

/**
 * The single source of truth for what "approximate" does to a plot (F2 + RSSI bands).
 *
 * @param {boolean} approximate the F6 verdict
 * @returns {{ bearingKnown: boolean|null, distanceSource: string|null }} approximate `true` implies
 *   `{ bearingKnown: false, distanceSource: 'rssi' }`; `false` returns `{ null, null }` and leaves
 *   both decisions to the caller
 */
export function indoorFixEffects(approximate) {
  if (approximate === true) return { bearingKnown: false, distanceSource: 'rssi' };
  return { bearingKnown: null, distanceSource: null };
}

/**
 * Runs the whole own-fix list through `indoorFixStep` and maps the final state to plot effects.
 *
 * @param {object[]} fixes chronologically ordered platform fixes
 * @param {object} [opts] overrides for `INDOOR_FIX`
 * @returns {{ approximate: boolean, approximateSinceSec: number|null, bearingKnown: boolean|null,
 *   distanceSource: string|null }} `approximateSinceSec` is the first poor fix of the sustained
 *   run (i.e. since when positioning has been approximate), `null` when not approximate
 */
export function classifyIndoorFix(fixes, opts) {
  let state = initialIndoorFixState();
  for (const raw of Array.isArray(fixes) ? fixes : []) state = indoorFixStep(state, raw, opts);
  const { bearingKnown, distanceSource } = indoorFixEffects(state.approximate);
  return {
    approximate: state.approximate,
    approximateSinceSec: state.approximate ? state.poorSinceSec : null,
    bearingKnown,
    distanceSource,
  };
}
