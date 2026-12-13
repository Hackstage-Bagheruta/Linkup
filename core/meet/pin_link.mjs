/**
 * PIN-1: friend location as a STATIC PIN, shared with explicit consent (human-lead product decision: no
 * continuous tracking). Reference implementation of docs/spec/PIN-1.md. Pure, zero-dependency, deterministic.
 *
 * Three link lines, each the LAST line of an ordinary end-to-end encrypted direct MSG text (SPEC §5.3), so
 * there is no wire-format change and old clients just show text — the same carriage as MEET-1:
 *
 *   linkup://pin?lat=<6dp>&lon=<6dp>&acc=<int m 1..999>&t=<unix s>   a pin from the sender's own fix
 *   linkup://pinreq                                                   "please send me your pin"
 *   linkup://pinreq?decline                                           "no" (no coordinates)
 *
 * Reused, not re-derived:
 *  - 6 dp rounding (`toMicro`/`formatMicro`) and the 280-byte composer (`composeMessage`): core/meet/meet_link.mjs
 *  - venue admission (`inAnyVenueBounds`) and attribution (`resolveVenueId`): core/reports/venue_bounds.mjs,
 *    i.e. every venue's `selection_bbox` in fixtures/map/venues.json (built by tools/map/build_venues.py)
 *  - distance and bearing (`haversineMeters`, `initialBearingDegrees`, `roundHalfAway`): core/radar/radar.mjs,
 *    the same helpers the radar plot and the FIND-COMPASS screen use.
 */

import { toMicro, formatMicro, composeMessage, MEET_CONSTANTS } from './meet_link.mjs';
import { inAnyVenueBounds, resolveVenueId } from '../reports/venue_bounds.mjs';
import { haversineMeters, initialBearingDegrees, roundHalfAway } from '../radar/radar.mjs';

export const PIN_CONSTANTS = Object.freeze({
  pinScheme: 'linkup://pin?',
  requestLine: 'linkup://pinreq',
  declineLine: 'linkup://pinreq?decline',
  /** SPEC §5.3 MSG text limit (UTF-8 bytes), shared with MEET-1. */
  maxMessageBytes: MEET_CONSTANTS.maxMessageBytes,
  /** `acc` is whole metres, 1..999. A fix worse than 999 m is not shareable. */
  minAccM: 1,
  maxAccM: 999,
  /** `t` is unix seconds, 1..9999999999 (at most 10 digits, no leading zero). */
  maxT: 9999999999,
  /** A pin is usable for this long after its own `t` (inclusive). */
  ttlSec: 1800,
  /** A pin whose `t` is at most this far ahead of the receiver's clock is still accepted (inclusive). */
  futureSkewSec: 300,
  /** Human-lead directive (PIN-1 v1.1, matches Rares' iOS DirectPinNav): the arrow is ALWAYS shown until this
   *  radius; inside it the screen says "You're right here". Fixed, NOT the sum of accuracies. */
  arrivedM: 3,
  /** Inside this radius BLE proximity of the friend (if seen) is shown next to the arrow (`bleCloseRange`). */
  bleHandoffM: 15,
});

export const PIN_STATUS = Object.freeze({ fresh: 'fresh', expired: 'expired', future: 'future' });

export const GUIDANCE_STATE = Object.freeze({
  arrow: 'arrow',
  arrived: 'arrived',
  expired: 'expired',
  noFix: 'no_fix',
});

export const GUIDANCE_LABELS = Object.freeze({
  expired: 'Pin expired',
  future: 'Pin not valid yet',
  noFix: 'Waiting for your location',
});

const PIN_LINE_RE =
  /^linkup:\/\/pin\?lat=(-?\d{1,3}\.\d{6})&lon=(-?\d{1,3}\.\d{6})&acc=([1-9]\d{0,2})&t=([1-9]\d{0,9})$/;

/** Sender: whole metres, rounded UP so the "arrived" radius never understates the uncertainty. */
export function accToWire(accM) {
  if (!Number.isFinite(accM) || accM <= 0) throw new RangeError('invalid_accuracy');
  const acc = Math.max(PIN_CONSTANTS.minAccM, Math.ceil(accM));
  if (acc > PIN_CONSTANTS.maxAccM) throw new RangeError('accuracy_too_poor');
  return acc;
}

/** Sender: the fix's own timestamp, floored to whole unix seconds. */
export function tToWire(tSec) {
  if (!Number.isFinite(tSec)) throw new RangeError('invalid_time');
  const t = Math.floor(tSec);
  if (t < 1 || t > PIN_CONSTANTS.maxT) throw new RangeError('invalid_time');
  return t;
}

/** fresh / expired / future for a pin time `t` at the receiver's clock `now` (both unix seconds). */
export function pinStatus(t, now) {
  if (now - t > PIN_CONSTANTS.ttlSec) return PIN_STATUS.expired;
  if (t - now > PIN_CONSTANTS.futureSkewSec) return PIN_STATUS.future;
  return PIN_STATUS.fresh;
}

/**
 * The pin line for the sender's OWN fix `{lat, lon, accM, t}` (t = the fix timestamp, unix seconds).
 * Throws RangeError with the reason as message: `invalid_coordinate`, `out_of_bounds`, `invalid_accuracy`,
 * `accuracy_too_poor`, `invalid_time`, `stale_fix` (already expired at `now`) or `future_fix` (beyond skew).
 */
export function formatPinLine(fix, now) {
  if (!fix || !Number.isFinite(fix.lat) || !Number.isFinite(fix.lon)) throw new RangeError('invalid_coordinate');
  const latE6 = toMicro(fix.lat);
  const lonE6 = toMicro(fix.lon);
  if (!inAnyVenueBounds(latE6, lonE6)) throw new RangeError('out_of_bounds');
  const acc = accToWire(fix.accM);
  const t = tToWire(fix.t);
  if (!Number.isFinite(now)) throw new RangeError('invalid_time');
  const status = pinStatus(t, now);
  if (status === PIN_STATUS.expired) throw new RangeError('stale_fix');
  if (status === PIN_STATUS.future) throw new RangeError('future_fix');
  return `${PIN_CONSTANTS.pinScheme}lat=${formatMicro(latE6)}&lon=${formatMicro(lonE6)}&acc=${acc}&t=${t}`;
}

/** Full MSG text carrying a pin (sentence cut to fit 280 bytes, the line never). */
export function formatPinMessage(sentence, fix, now) {
  return composeMessage(sentence, formatPinLine(fix, now), PIN_CONSTANTS.maxMessageBytes);
}

/** Full MSG text carrying a location request. No coordinates. */
export function formatRequestMessage(sentence) {
  return composeMessage(sentence, PIN_CONSTANTS.requestLine, PIN_CONSTANTS.maxMessageBytes);
}

/** Full MSG text declining a request. No coordinates. */
export function formatDeclineMessage(sentence) {
  return composeMessage(sentence, PIN_CONSTANTS.declineLine, PIN_CONSTANTS.maxMessageBytes);
}

/**
 * Parses a received MSG text (time-independent; freshness is `pinStatus`, evaluated at display time).
 * Returns one of
 *   { kind: 'pin', sentence, lat, lon, acc, t, venueId }   lat/lon as the exact 6 dp strings
 *   { kind: 'request', sentence }
 *   { kind: 'decline', sentence }
 * or null: show the whole text unchanged. Only the LAST line is looked at, and it must be byte-identical to
 * what the sender functions produce from the parsed values (canonical 6 dp, no leading zeros, no -0).
 */
export function parsePinMessage(text) {
  const cut = text.lastIndexOf('\n');
  const last = cut < 0 ? text : text.slice(cut + 1);
  const sentence = cut < 0 ? '' : text.slice(0, cut).trimEnd();
  if (last === PIN_CONSTANTS.requestLine) return { kind: 'request', sentence };
  if (last === PIN_CONSTANTS.declineLine) return { kind: 'decline', sentence };
  const m = PIN_LINE_RE.exec(last);
  if (!m) return null;
  const [, latS, lonS, accS, tS] = m;
  const latE6 = toMicro(Number(latS));
  const lonE6 = toMicro(Number(lonS));
  // Canonical form only: "043.964269", "-0.000000" and the like are not what a sender writes.
  if (formatMicro(latE6) !== latS || formatMicro(lonE6) !== lonS) return null;
  if (!inAnyVenueBounds(latE6, lonE6)) return null;
  return {
    kind: 'pin',
    sentence,
    lat: latS,
    lon: lonS,
    acc: Number(accS),
    t: Number(tS),
    venueId: resolveVenueId(latE6, lonE6),
  };
}

/**
 * Display rounding for a distance in metres: < 100 m to 1 m, < 1000 m to 10 m, otherwise to 100 m
 * (half away from zero, on the raw value).
 */
export function roundDistanceM(d) {
  if (d < 100) return roundHalfAway(d);
  if (d < 1000) return roundHalfAway(d / 10) * 10;
  return roundHalfAway(d / 100) * 100;
}

/** "8 m", "240 m", "1.2 km" from an already rounded distance. */
export function formatDistance(roundedM) {
  if (roundedM < 1000) return `${roundedM} m`;
  const tenths = roundHalfAway(roundedM / 100);
  return `${Math.floor(tenths / 10)}.${tenths % 10} km`;
}

/** True-north bearing rounded to 0.1° (half away), 360.0 folded to 0.0. */
export function roundBearingDeg(b) {
  const r = roundHalfAway(b * 10) / 10;
  return r >= 360 ? 0 : r;
}

/** The `arrived` rule on the raw distance: inclusive, `d <= PIN_CONSTANTS.arrivedM` (PIN-1 §5 row 3). */
export function isArrived(d) {
  return d <= PIN_CONSTANTS.arrivedM;
}

/** The `bleCloseRange` rule on the raw distance: inclusive, `d <= PIN_CONSTANTS.bleHandoffM` (PIN-1 §5 rows 3-4). */
export function isBleClose(d) {
  return d <= PIN_CONSTANTS.bleHandoffM;
}

/**
 * Compass guidance from the receiver's LIVE position toward a static pin.
 *
 * @param {object} input
 * @param {number|null} input.ownLat
 * @param {number|null} input.ownLon
 * @param {number|null} input.ownAccM own horizontal accuracy, metres (> 0)
 * @param {{lat:string|number, lon:string|number, acc:number, t:number}} input.pin parsed pin
 * @param {number} input.now receiver clock, unix seconds
 * @returns {{state:'arrow'|'arrived'|'expired'|'no_fix', bearingDeg:number|null, distanceM:number|null, bleCloseRange:boolean,
 *            label:string}}
 */
export function pinGuidance({ ownLat = null, ownLon = null, ownAccM = null, pin, now } = {}) {
  const status = pin ? pinStatus(pin.t, now) : PIN_STATUS.expired;
  if (!pin || status !== PIN_STATUS.fresh || !Number.isFinite(now)) {
    return {
      state: GUIDANCE_STATE.expired,
      bearingDeg: null,
      distanceM: null,
      bleCloseRange: false,
      label: status === PIN_STATUS.future ? GUIDANCE_LABELS.future : GUIDANCE_LABELS.expired,
    };
  }
  const ownOk = Number.isFinite(ownLat) && Number.isFinite(ownLon) && Number.isFinite(ownAccM) && ownAccM > 0;
  if (!ownOk) {
    return { state: GUIDANCE_STATE.noFix, bearingDeg: null, distanceM: null, bleCloseRange: false, label: GUIDANCE_LABELS.noFix };
  }
  const pinLat = Number(pin.lat);
  const pinLon = Number(pin.lon);
  const d = haversineMeters(ownLat, ownLon, pinLat, pinLon);
  const distanceM = roundDistanceM(d);
  const bleCloseRange = isBleClose(d);
  if (isArrived(d)) {
    return {
      state: GUIDANCE_STATE.arrived,
      bearingDeg: null,
      distanceM,
      bleCloseRange,
      label: `You're right here (~${formatDistance(distanceM)})`,
    };
  }
  return {
    state: GUIDANCE_STATE.arrow,
    bearingDeg: roundBearingDeg(initialBearingDegrees(ownLat, ownLon, pinLat, pinLon)),
    distanceM,
    bleCloseRange,
    label: `~${formatDistance(distanceM)} away`,
  };
}
