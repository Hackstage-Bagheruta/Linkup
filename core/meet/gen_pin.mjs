#!/usr/bin/env node
/**
 * Generates (or with --check verifies byte-for-byte) core/meet/traces/pin_vectors.json, the shared PIN-1
 * vectors for iOS and Android (docs/spec/PIN-1.md).
 *
 *   node core/meet/gen_pin.mjs          # write
 *   node core/meet/gen_pin.mjs --check  # verify, exit 1 on drift
 *
 * Every number below is computed by core/meet/pin_link.mjs; venue coordinates come from fixtures/map/venues.json
 * so the per-venue cases follow the catalog. The generator refuses to emit a guidance case whose raw bearing or
 * distance sits within 1e-6 of a rounding tie, so ports cannot disagree on the last digit by float noise.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { PIN_CONSTANTS, GUIDANCE_LABELS, formatPinLine, formatPinMessage, formatRequestMessage, formatDeclineMessage, parsePinMessage, pinStatus, pinGuidance, roundDistanceM, formatDistance, roundBearingDeg, isArrived, isBleClose } from './pin_link.mjs';
import { haversineMeters, initialBearingDegrees } from '../radar/radar.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const OUT_PATH = path.join(__dirname, 'traces', 'pin_vectors.json');
const VENUES = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/map/venues.json'), 'utf8')).venues;

const venue = (id) => {
  const v = VENUES.find((x) => x.id === id);
  if (!v) throw new Error(`venue ${id} missing from fixtures/map/venues.json`);
  return v;
};
const centre = (id) => ({ lat: venue(id).center[1], lon: venue(id).center[0] });

/** Receiver clock for every case, unix seconds (2026-08-12T00:00:00Z). */
const NOW = 1786492800;
const FIX_T = NOW - 5;

const NIBIRU = { ...centre('nibiru'), accM: 12, t: FIX_T };
const HALO = { ...centre('halo'), accM: 25, t: FIX_T };
const BEACH = { ...centre('beach_please'), accM: 6, t: FIX_T };

function formatCase(id, sentence, fix, now = NOW) {
  const out = formatPinMessage(sentence, fix, now);
  return {
    id,
    input: { kind: 'pin', sentence, fix, now },
    expected: { message: out.message, bytes: out.bytes, truncated: out.truncated },
  };
}

function formatPlainCase(id, kind, sentence) {
  const out = kind === 'request' ? formatRequestMessage(sentence) : formatDeclineMessage(sentence);
  return { id, input: { kind, sentence }, expected: { message: out.message, bytes: out.bytes, truncated: out.truncated } };
}

function formatErrorCase(id, fix, reason, now = NOW) {
  let got = null;
  try {
    formatPinLine(fix, now);
  } catch (e) {
    got = e.message;
  }
  if (got !== reason) throw new Error(`${id}: expected ${reason}, got ${got}`);
  return { id, input: { fix, now }, expected: { error: reason } };
}

function parseCase(id, text) {
  const out = parsePinMessage(text);
  return { id, text, expected: out ? { card: true, ...out } : { card: false } };
}

function statusCase(id, t, now) {
  return { id, input: { t, now }, expected: { status: pinStatus(t, now) } };
}

/** Distance in metres where the display rounding has a tie (x.5 below 100, 5 below 1000, 50 above). */
function nearDistanceTie(d) {
  const step = d < 100 ? 1 : d < 1000 ? 10 : 100;
  const frac = (d / step) % 1;
  return Math.abs(frac - 0.5) < 1e-6 || Math.abs(d - 100) < 1e-6 || Math.abs(d - 1000) < 1e-6;
}

function guidanceCase(id, own, pinText, now = NOW) {
  const pin = parsePinMessage(pinText);
  if (!pin || pin.kind !== 'pin') throw new Error(`${id}: pin text does not parse`);
  const input = { ownLat: own.lat, ownLon: own.lon, ownAccM: own.accM, now };
  if (Number.isFinite(own.lat) && Number.isFinite(own.lon)) {
    const d = haversineMeters(own.lat, own.lon, Number(pin.lat), Number(pin.lon));
    const b = initialBearingDegrees(own.lat, own.lon, Number(pin.lat), Number(pin.lon));
    const bFrac = (b * 10) % 1;
    if (Math.abs(bFrac - 0.5) < 1e-6) throw new Error(`${id}: bearing ${b} is a rounding tie`);
    if (nearDistanceTie(d)) throw new Error(`${id}: distance ${d} is a rounding tie`);
    if (Math.abs(d - PIN_CONSTANTS.arrivedM) < 1e-6 || Math.abs(d - PIN_CONSTANTS.bleHandoffM) < 1e-6) {
      throw new Error(`${id}: distance ${d} is on the arrived boundary`);
    }
  }
  const out = pinGuidance({ ...input, pin });
  return {
    id,
    input: { ...input, pin: { lat: pin.lat, lon: pin.lon, acc: pin.acc, t: pin.t } },
    expected: out,
  };
}

const pinMsg = (lat, lon, acc, t = FIX_T, sentence = 'Here I am') =>
  `${sentence}\nlinkup://pin?lat=${lat}&lon=${lon}&acc=${acc}&t=${t}`;

const line = (fix) => formatPinLine(fix, NOW);
const longSentence =
  'I am right by the big ferris wheel next to the beach bar with the orange umbrellas, come find me before the ' +
  'headliner starts because after that it will be impossible to move anywhere near the main stage, ' +
  'seriously, it gets packed.';

const vectors = {
  spec: 'docs/spec/PIN-1.md',
  generated_by: 'core/meet/gen_pin.mjs',
  constants: {
    pin_scheme: PIN_CONSTANTS.pinScheme,
    request_line: PIN_CONSTANTS.requestLine,
    decline_line: PIN_CONSTANTS.declineLine,
    max_message_bytes: PIN_CONSTANTS.maxMessageBytes,
    min_acc_m: PIN_CONSTANTS.minAccM,
    max_acc_m: PIN_CONSTANTS.maxAccM,
    max_t: PIN_CONSTANTS.maxT,
    ttl_sec: PIN_CONSTANTS.ttlSec,
    future_skew_sec: PIN_CONSTANTS.futureSkewSec,
    arrived_m: PIN_CONSTANTS.arrivedM,
    ble_handoff_m: PIN_CONSTANTS.bleHandoffM,
    labels: GUIDANCE_LABELS,
    now: NOW,
  },
  format: [
    formatCase('pin_nibiru', 'Here I am', NIBIRU),
    formatCase('pin_halo', 'Here I am', HALO),
    formatCase('pin_beach_please', 'Here I am', BEACH),
    formatCase('pin_link_only', '   ', NIBIRU),
    formatCase('pin_trims_sentence', '  Here I am \n', NIBIRU),
    formatCase('pin_rounds_6dp_down', 'Here', { lat: 43.96426949, lon: 28.64299949, accM: 10, t: FIX_T }),
    formatCase('pin_rounds_6dp_up', 'Here', { lat: 43.96426951, lon: 28.64299951, accM: 10, t: FIX_T }),
    formatCase('pin_acc_ceil', 'Here', { ...NIBIRU, accM: 4.2 }),
    formatCase('pin_acc_sub_metre_is_1', 'Here', { ...NIBIRU, accM: 0.3 }),
    formatCase('pin_acc_999_max', 'Here', { ...NIBIRU, accM: 999 }),
    formatCase('pin_t_floored', 'Here', { ...NIBIRU, t: FIX_T + 0.9 }),
    formatCase('pin_fix_age_exactly_ttl', 'Here', { ...NIBIRU, t: NOW - PIN_CONSTANTS.ttlSec }),
    formatCase('pin_long_sentence_truncated', longSentence, NIBIRU),
    formatCase('pin_emoji_not_split', `Here ${'🎉👨‍👩‍👧'.repeat(40)}`, NIBIRU),
    formatCase('pin_exactly_fits', 'x'.repeat(280 - 1 - line(NIBIRU).length), NIBIRU),
    formatCase('pin_one_byte_over', 'x'.repeat(281 - 1 - line(NIBIRU).length), NIBIRU),
    formatPlainCase('request_with_sentence', 'request', 'Where are you?'),
    formatPlainCase('request_link_only', 'request', ''),
    formatPlainCase('request_emoji_truncated', 'request', '📍'.repeat(80)),
    formatPlainCase('decline_with_sentence', 'decline', 'Not sharing my location right now.'),
    formatPlainCase('decline_link_only', 'decline', ' '),
  ],
  format_errors: [
    formatErrorCase('out_of_bounds_constanta', { lat: 44.1733, lon: 28.6383, accM: 10, t: FIX_T }, 'out_of_bounds'),
    formatErrorCase('out_of_bounds_just_north_of_nibiru', { lat: 43.985001, lon: 28.64, accM: 10, t: FIX_T }, 'out_of_bounds'),
    formatErrorCase('out_of_bounds_bucharest_outside_halo', { lat: 44.4268, lon: 26.1025, accM: 10, t: FIX_T }, 'out_of_bounds'),
    formatErrorCase('invalid_coordinate_nan', { lat: Number.NaN, lon: 28.64, accM: 10, t: FIX_T }, 'invalid_coordinate'),
    formatErrorCase('acc_zero', { ...NIBIRU, accM: 0 }, 'invalid_accuracy'),
    formatErrorCase('acc_negative', { ...NIBIRU, accM: -1 }, 'invalid_accuracy'),
    formatErrorCase('acc_999_point_1_too_poor', { ...NIBIRU, accM: 999.1 }, 'accuracy_too_poor'),
    formatErrorCase('t_zero', { ...NIBIRU, t: 0 }, 'invalid_time'),
    formatErrorCase('stale_fix_ttl_plus_1', { ...NIBIRU, t: NOW - PIN_CONSTANTS.ttlSec - 1 }, 'stale_fix'),
    formatErrorCase('future_fix_skew_plus_1', { ...NIBIRU, t: NOW + PIN_CONSTANTS.futureSkewSec + 1 }, 'future_fix'),
  ],
  parse: [
    parseCase('pin_nibiru', pinMsg('43.964269', '28.642998', 12)),
    parseCase('pin_halo', pinMsg('44.476798', '26.062843', 25)),
    parseCase('pin_beach_please_nested_in_nibiru', pinMsg('43.961921', '28.647915', 6)),
    parseCase('pin_link_only', `linkup://pin?lat=43.964269&lon=28.642998&acc=1&t=${FIX_T}`),
    parseCase('pin_multiline_sentence', `Hi!\nI'm here  \nlinkup://pin?lat=43.964269&lon=28.642998&acc=999&t=${FIX_T}`),
    parseCase('pin_bbox_edge_inclusive', pinMsg('43.985000', '28.665000', 10)),
    parseCase('pin_expired_still_parses', pinMsg('43.964269', '28.642998', 12, NOW - 7200)),
    parseCase('request', 'Where are you?\nlinkup://pinreq'),
    parseCase('request_link_only', 'linkup://pinreq'),
    parseCase('decline', 'Not now\nlinkup://pinreq?decline'),
    parseCase('decline_link_only', 'linkup://pinreq?decline'),
    parseCase('plain_out_of_bounds', pinMsg('44.173300', '28.638300', 12)),
    parseCase('plain_between_venues', pinMsg('44.200000', '27.300000', 12)),
    parseCase('plain_5dp', pinMsg('43.96427', '28.64300', 12)),
    parseCase('plain_7dp', pinMsg('43.9642690', '28.6429980', 12)),
    parseCase('plain_leading_zero_lat', pinMsg('043.964269', '28.642998', 12)),
    parseCase('plain_negative_zero_lat', pinMsg('-0.000000', '28.642998', 12)),
    parseCase('plain_acc_zero', pinMsg('43.964269', '28.642998', 0)),
    parseCase('plain_acc_1000', pinMsg('43.964269', '28.642998', 1000)),
    parseCase('plain_acc_leading_zero', pinMsg('43.964269', '28.642998', '012')),
    parseCase('plain_acc_decimal', pinMsg('43.964269', '28.642998', '12.0')),
    parseCase('plain_t_leading_zero', pinMsg('43.964269', '28.642998', 12, `0${FIX_T}`)),
    parseCase('plain_t_11_digits', pinMsg('43.964269', '28.642998', 12, '17864927950')),
    parseCase('plain_t_negative', pinMsg('43.964269', '28.642998', 12, `-${FIX_T}`)),
    parseCase('plain_param_order', `Here\nlinkup://pin?lon=28.642998&lat=43.964269&acc=12&t=${FIX_T}`),
    parseCase('plain_missing_t', 'Here\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12'),
    parseCase('plain_extra_param', `${pinMsg('43.964269', '28.642998', 12)}&x=1`),
    parseCase('plain_trailing_space', `${pinMsg('43.964269', '28.642998', 12)} `),
    parseCase('plain_crlf', `Here\r\nlinkup://pin?lat=43.964269&lon=28.642998&acc=12&t=${FIX_T}\r`),
    parseCase('plain_not_last_line', `linkup://pin?lat=43.964269&lon=28.642998&acc=12&t=${FIX_T}\nsee you`),
    parseCase('plain_uppercase_scheme', `Here\nLINKUP://pin?lat=43.964269&lon=28.642998&acc=12&t=${FIX_T}`),
    parseCase('plain_request_trailing_slash', 'Where?\nlinkup://pinreq/'),
    parseCase('plain_request_empty_query', 'Where?\nlinkup://pinreq?'),
    parseCase('plain_request_accept', 'OK\nlinkup://pinreq?accept'),
    parseCase('plain_decline_with_value', 'No\nlinkup://pinreq?decline=1'),
    parseCase('plain_request_with_coords', 'Where?\nlinkup://pinreq?lat=43.964269&lon=28.642998'),
    parseCase('plain_no_link', 'Here I am'),
  ],
  status: [
    statusCase('fresh_age_0', NOW, NOW),
    statusCase('fresh_age_ttl_inclusive', NOW - PIN_CONSTANTS.ttlSec, NOW),
    statusCase('expired_age_ttl_plus_1', NOW - PIN_CONSTANTS.ttlSec - 1, NOW),
    statusCase('expired_hours_old', NOW - 7200, NOW),
    statusCase('fresh_future_skew_inclusive', NOW + PIN_CONSTANTS.futureSkewSec, NOW),
    statusCase('future_skew_plus_1', NOW + PIN_CONSTANTS.futureSkewSec + 1, NOW),
  ],
  // Pure helpers with exact ties and the inclusive arrived / BLE boundaries (review follow-ups): the guidance group
  // avoids ties on purpose (float haversine cannot land on exactly 15.0 m portably), so ports prove their
  // rounding and `<=` here instead.
  rounding: [
    ...[0.5, 2.5, 99.4, 99.5, 145, 155, 995, 1050, 1250, 12345].map((d) => ({
      id: `distance_${d}`, fn: 'distance', input: { d },
      expected: { distanceM: roundDistanceM(d), text: formatDistance(roundDistanceM(d)) },
    })),
    ...[12.25, 90.25, 359.75, 359.96, 0.04].map((b) => ({
      id: `bearing_${b}`, fn: 'bearing', input: { b }, expected: { bearingDeg: roundBearingDeg(b) },
    })),
    ...[3, 3.000001, 2.999999, 0, 16].map((d) => ({
      id: `arrived_${d}`, fn: 'arrived', input: { d },
      expected: { arrived: isArrived(d) },
    })),
    // d == bleHandoffM exactly: still the arrow row (not arrived) and BLE close range is inclusive.
    ...[PIN_CONSTANTS.bleHandoffM].map((d) => ({
      id: `ble_close_${d}`, fn: 'ble_close', input: { d },
      expected: { arrived: isArrived(d), bleCloseRange: isBleClose(d) },
    })),
  ],
  guidance: [
    // Cardinal bearings ~1.1 km at Nibiru (pin 0.01° of latitude / longitude away).
    guidanceCase('arrow_north', { lat: 43.954269, lon: 28.642998, accM: 5 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_south', { lat: 43.974269, lon: 28.642998, accM: 5 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_east', { lat: 43.964269, lon: 28.632998, accM: 5 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_west', { lat: 43.964269, lon: 28.652998, accM: 5 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_north_east_to_beach', { lat: 43.955, lon: 28.64, accM: 8 }, pinMsg('43.961921', '28.647915', 6)),
    guidanceCase('arrow_wraps_359_96_to_0', { lat: 43.96, lon: 28.64, accM: 5 }, pinMsg('43.970000', '28.639990', 5)),
    guidanceCase('arrow_under_100m_1m_steps', { lat: 43.9636, lon: 28.642998, accM: 4 }, pinMsg('43.964269', '28.642998', 6)),
    guidanceCase('arrow_hundreds_10m_steps', { lat: 43.962, lon: 28.641, accM: 4 }, pinMsg('43.964269', '28.642998', 6)),
    guidanceCase('arrow_ble_close_14_5m', { lat: 43.964139, lon: 28.642998, accM: 3 }, pinMsg('43.964269', '28.642998', 11)),
    guidanceCase('arrow_from_bucharest_to_nibiru_km', { lat: 44.4268, lon: 26.1025, accM: 20 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_ble_close_7_7m', { lat: 43.964200, lon: 28.642998, accM: 5 }, pinMsg('43.964269', '28.642998', 8)),
    guidanceCase('arrow_just_outside_15m', { lat: 43.964120, lon: 28.642998, accM: 40 }, pinMsg('43.964269', '28.642998', 30)),
    guidanceCase('arrived_2m', { lat: 43.964250, lon: 28.642998, accM: 8 }, pinMsg('43.964269', '28.642998', 8)),
    guidanceCase('arrived_same_point', { lat: 43.964269, lon: 28.642998, accM: 1 }, pinMsg('43.964269', '28.642998', 1)),
    guidanceCase('arrow_despite_poor_own_acc_400m', { lat: 43.962, lon: 28.641, accM: 400 }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('arrow_halo_indoor_16m_poor_acc', { lat: 44.476900, lon: 26.062700, accM: 15 }, pinMsg('44.476798', '26.062843', 25)),
    guidanceCase('expired_ttl_plus_1', { lat: 43.954269, lon: 28.642998, accM: 5 },
      pinMsg('43.964269', '28.642998', 12, NOW - PIN_CONSTANTS.ttlSec - 1)),
    guidanceCase('fresh_at_ttl_exactly', { lat: 43.954269, lon: 28.642998, accM: 5 },
      pinMsg('43.964269', '28.642998', 12, NOW - PIN_CONSTANTS.ttlSec)),
    guidanceCase('expired_beats_no_fix', { lat: null, lon: null, accM: null },
      pinMsg('43.964269', '28.642998', 12, NOW - 7200)),
    guidanceCase('future_beyond_skew', { lat: 43.954269, lon: 28.642998, accM: 5 },
      pinMsg('43.964269', '28.642998', 12, NOW + PIN_CONSTANTS.futureSkewSec + 1)),
    guidanceCase('future_within_skew_is_fresh', { lat: 43.954269, lon: 28.642998, accM: 5 },
      pinMsg('43.964269', '28.642998', 12, NOW + PIN_CONSTANTS.futureSkewSec)),
    guidanceCase('no_fix_null_position', { lat: null, lon: null, accM: null }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('no_fix_missing_accuracy', { lat: 43.954269, lon: 28.642998, accM: null }, pinMsg('43.964269', '28.642998', 12)),
    guidanceCase('no_fix_zero_accuracy', { lat: 43.954269, lon: 28.642998, accM: 0 }, pinMsg('43.964269', '28.642998', 12)),
  ],
};

const json = JSON.stringify(vectors, null, 2) + '\n';
if (process.argv.includes('--check')) {
  const current = fs.existsSync(OUT_PATH) ? fs.readFileSync(OUT_PATH, 'utf8') : '';
  if (current !== json) {
    console.error(`${OUT_PATH} is out of date; run node core/meet/gen_pin.mjs`);
    process.exit(1);
  }
  console.log('pin_vectors.json up to date');
} else {
  fs.mkdirSync(path.dirname(OUT_PATH), { recursive: true });
  fs.writeFileSync(OUT_PATH, json);
  console.log(`wrote ${OUT_PATH}`);
}
