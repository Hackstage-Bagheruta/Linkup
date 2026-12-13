/**
 * UWB capability negotiation + BLE fallback reference (docs/spec/UWB-CAPABILITY.md).
 *
 * Task `edb9c2c7`, Phase 0: a platform-neutral contract shared by the future iOS and Android
 * adapters. It decides when an optional, foreground, pairwise UWB ranging session may start,
 * what it may display, and how it falls back to the existing BLE proximity radar. It does not
 * talk to Nearby Interaction or Jetpack UWB; no wire or BLE protocol change.
 *
 * Pure functions, zero dependencies. iOS/Android adapters must reproduce
 * core/uwb/traces/uwb_vectors.json exactly before the native phases can be accepted.
 */

export const UWB = Object.freeze({
  modes: Object.freeze({
    androidJetpack: 'android-jetpack',
    applePeer: 'apple-ni-peer',
    niAccessory: 'ni-accessory-compatible',
    none: 'none',
  }),
  minAndroidApi: 31, // androidx.core.uwb
  minAccessoryApi: 36, // Android Ranging module, cross-platform accessory-compatible mode
  maxFixAgeSec: 3, // a fresh UWB observation; older is shown as stale and falls back to BLE
  fallbackSeenSec: 60, // BLE sighting window used by the radar (RADAR-3 §4 rule 2)
  permissions: Object.freeze(['granted', 'denied', 'unknown']),
});

const MODE_VALUES = new Set(Object.values(UWB.modes));

function fail(message) {
  throw new RangeError(message);
}

function finiteOrNull(value, name) {
  if (value === null || value === undefined) return null;
  const number = Number(value);
  if (!Number.isFinite(number)) fail(`${name} must be a finite number or null`);
  return number;
}

/** Validate and freeze one side's capability tuple. */
export function normalizeCapability(raw) {
  if (!raw || typeof raw !== 'object') fail('capability must be an object');
  const mode = raw.mode ?? UWB.modes.none;
  if (!MODE_VALUES.has(mode)) fail('unknown UWB mode');
  const permission = raw.permission ?? 'unknown';
  if (!UWB.permissions.includes(permission)) fail('unknown permission state');
  const apiLevel = finiteOrNull(raw.apiLevel, 'apiLevel');
  if (apiLevel !== null && (!Number.isInteger(apiLevel) || apiLevel < 0)) fail('apiLevel must be a non-negative integer');
  return Object.freeze({
    mode,
    apiLevel,
    hardware: raw.hardware === true,
    permission,
    distance: raw.distance === true,
    direction: raw.direction === true,
    securityApproved: raw.securityApproved === true,
  });
}

/**
 * Decide whether to start UWB for one selected friend.
 *
 * `context` is the per-connection UI/security state, all required unless noted:
 *   radarOpen (default true), appForeground (default true), consent (default true),
 *   authenticatedOob (default false: must be true from the existing authenticated BLE exchange).
 *
 * Returns `{useUwb, mode, reason, measurements:{distance,direction}}`. `reason` is one of
 * ok | foreground_only | consent | oob | permission | unsupported | mode_mismatch | security_review.
 */
export function negotiate(localRaw, remoteRaw, context = {}) {
  const local = normalizeCapability(localRaw);
  const remote = normalizeCapability(remoteRaw);
  const radarOpen = context.radarOpen !== false;
  const appForeground = context.appForeground !== false;
  const consent = context.consent !== false;
  const authenticatedOob = context.authenticatedOob === true;

  const deny = (reason) => ({
    useUwb: false,
    mode: UWB.modes.none,
    reason,
    measurements: { distance: false, direction: false },
  });

  if (!radarOpen || !appForeground) return deny('foreground_only');
  if (!consent) return deny('consent');
  if (!authenticatedOob) return deny('oob');
  if (!local.hardware || !remote.hardware) return deny('unsupported');
  if (local.mode === UWB.modes.none || remote.mode === UWB.modes.none) return deny('unsupported');
  if (local.permission !== 'granted' || remote.permission !== 'granted') return deny('permission');
  if (local.mode !== remote.mode) return deny('mode_mismatch');

  if (local.mode === UWB.modes.androidJetpack) {
    for (const side of [local, remote]) {
      if (side.apiLevel !== null && side.apiLevel < UWB.minAndroidApi) return deny('unsupported');
    }
  }
  if (local.mode === UWB.modes.niAccessory) {
    for (const side of [local, remote]) {
      if (side.apiLevel !== null && side.apiLevel < UWB.minAccessoryApi) return deny('unsupported');
    }
    if (!local.securityApproved || !remote.securityApproved) return deny('security_review');
  }

  return {
    useUwb: true,
    mode: local.mode,
    reason: 'ok',
    measurements: {
      distance: local.distance && remote.distance,
      direction: local.direction && remote.direction,
    },
  };
}

/**
 * Freshness of the latest UWB observation. A future timestamp is treated as stale, never as fresh.
 * A fix without a direction yields distance only; a stale fix yields no bearing at all.
 */
export function applyFix(fix, nowSec, { maxAgeSec = UWB.maxFixAgeSec } = {}) {
  if (!fix || typeof fix !== 'object') return { state: 'none', ageSec: null, distanceM: null, directionDeg: null, showDirection: false, label: 'No UWB fix' };
  const observedAt = Number(fix.observedAt);
  const distanceM = Number(fix.distanceM);
  if (!Number.isFinite(observedAt)) fail('observedAt must be a finite number');
  if (!Number.isFinite(distanceM) || distanceM < 0) fail('distanceM must be a non-negative number');
  if (!Number.isFinite(nowSec)) fail('nowSec must be a finite number');
  if (!Number.isFinite(maxAgeSec) || maxAgeSec < 0) fail('maxAgeSec must be a non-negative number');
  const direction = fix.directionDeg === null || fix.directionDeg === undefined ? null : Number(fix.directionDeg);
  if (direction !== null) {
    if (!Number.isFinite(direction)) fail('directionDeg must be a finite number or null');
    if (direction < 0 || direction >= 360) fail('directionDeg must be in [0,360)');
  }
  const ageSec = nowSec - observedAt;
  const fresh = ageSec >= 0 && ageSec <= maxAgeSec;
  return {
    state: fresh ? 'fresh' : 'stale',
    ageSec,
    distanceM,
    directionDeg: fresh ? direction : null,
    showDirection: fresh && direction !== null,
    label: fresh
      ? (direction !== null ? 'Precise · direction + distance' : 'Precise · distance only')
      : 'UWB stale · BLE fallback',
  };
}

/** Coarse BLE/last-seen state. UWB never invents a bearing when it is unavailable or stale. */
export function fallbackState({ bleSeenAgoSec = null, lastSeenAgoSec = null } = {}) {
  const ble = finiteOrNull(bleSeenAgoSec, 'bleSeenAgoSec');
  const seen = finiteOrNull(lastSeenAgoSec, 'lastSeenAgoSec');
  if (ble !== null && ble >= 0 && ble <= UWB.fallbackSeenSec) {
    return { source: 'ble-rssi', precise: false, showDirection: false, label: 'Nearby · approximate distance' };
  }
  if (seen !== null && seen >= 0) {
    const minutes = Math.floor(seen / 60);
    return {
      source: 'last-seen',
      precise: false,
      showDirection: false,
      label: minutes >= 1 ? `Last seen ${minutes} min ago` : 'Last seen just now',
    };
  }
  return { source: 'none', precise: false, showDirection: false, label: 'Not nearby' };
}

/**
 * UI-facing precedence for one friend: fresh UWB (distance and, if available, direction) > BLE
 * proximity > last seen > not nearby. A stale UWB fix contributes nothing except an age.
 */
export function displayState({ uwbFix = null, nowSec, bleSeenAgoSec = null, lastSeenAgoSec = null, maxAgeSec = UWB.maxFixAgeSec } = {}) {
  const fix = applyFix(uwbFix, nowSec, { maxAgeSec });
  if (fix.state === 'fresh') {
    return {
      source: 'uwb',
      precise: true,
      showDirection: fix.showDirection,
      distanceM: fix.distanceM,
      directionDeg: fix.directionDeg,
      ageSec: fix.ageSec,
      label: fix.label,
    };
  }
  const fallback = fallbackState({ bleSeenAgoSec, lastSeenAgoSec });
  return { ...fallback, distanceM: null, directionDeg: null, ageSec: fix.ageSec };
}

/** Exported for the generator/tests: reason strings are the contract. */
export const UWB_REASONS = Object.freeze([
  'ok',
  'foreground_only',
  'consent',
  'oob',
  'permission',
  'unsupported',
  'mode_mismatch',
  'security_review',
]);
