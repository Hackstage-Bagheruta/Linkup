import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  PIN_CONSTANTS,
  formatPinLine,
  formatPinMessage,
  formatRequestMessage,
  formatDeclineMessage,
  parsePinMessage,
  pinStatus,
  pinGuidance,
  roundDistanceM,
  formatDistance,
  roundBearingDeg,
  isArrived,
  isBleClose,
} from './pin_link.mjs';
import { VENUE_BOUNDS } from '../reports/venue_bounds.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces', 'pin_vectors.json'), 'utf8'));

/** JSON has no NaN: a null coordinate in a vector stands for "no value". */
const num = (x) => (x == null ? Number.NaN : x);
const fixOf = (f) => ({ lat: num(f.lat), lon: num(f.lon), accM: num(f.accM), t: num(f.t) });

function formatOne(input) {
  if (input.kind === 'request') return formatRequestMessage(input.sentence);
  if (input.kind === 'decline') return formatDeclineMessage(input.sentence);
  return formatPinMessage(input.sentence, fixOf(input.fix), input.now);
}

test('vector counts (the corpus cannot silently shrink)', () => {
  const total = ['format', 'format_errors', 'parse', 'status', 'guidance'].reduce((n, k) => n + vectors[k].length, 0);
  assert.ok(total >= 30, `only ${total} vectors`);
  for (const k of ['format', 'format_errors', 'parse', 'status', 'rounding', 'guidance']) assert.ok(vectors[k].length > 0, k);
});

test('format vectors', () => {
  for (const v of vectors.format) {
    const out = formatOne(v.input);
    assert.deepEqual({ message: out.message, bytes: out.bytes, truncated: out.truncated }, v.expected, v.id);
    assert.ok(out.bytes <= PIN_CONSTANTS.maxMessageBytes, v.id);
    assert.equal(Buffer.byteLength(out.message, 'utf8'), out.bytes, v.id);
  }
});

test('format errors carry the stated reason', () => {
  for (const v of vectors.format_errors) {
    assert.throws(() => formatPinLine(fixOf(v.input.fix), v.input.now), { name: 'RangeError', message: v.expected.error }, v.id);
  }
});

test('parse vectors', () => {
  for (const v of vectors.parse) {
    const out = parsePinMessage(v.text);
    assert.deepEqual(out ? { card: true, ...out } : { card: false }, v.expected, v.id);
  }
});

test('status vectors', () => {
  for (const v of vectors.status) assert.equal(pinStatus(v.input.t, v.input.now), v.expected.status, v.id);
});

test('guidance vectors', () => {
  for (const v of vectors.guidance) {
    const { ownLat, ownLon, ownAccM, now, pin } = v.input;
    assert.deepEqual(pinGuidance({ ownLat, ownLon, ownAccM, now, pin }), v.expected, v.id);
  }
});

test('round trip: every formatted message parses back to the same line, never cut', () => {
  for (const v of vectors.format) {
    const parsed = parsePinMessage(v.expected.message);
    assert.ok(parsed, v.id);
    assert.equal(parsed.kind, v.input.kind, v.id);
    if (v.input.kind === 'pin') {
      const line = formatPinLine(fixOf(v.input.fix), v.input.now);
      assert.ok(v.expected.message.endsWith(`\n${line}`) || v.expected.message === line, v.id);
      assert.equal(
        `${PIN_CONSTANTS.pinScheme}lat=${parsed.lat}&lon=${parsed.lon}&acc=${parsed.acc}&t=${parsed.t}`,
        line,
        v.id,
      );
    }
  }
});

test('request and decline carry no coordinates', () => {
  for (const v of vectors.parse) {
    if (v.expected.card && v.expected.kind !== 'pin') {
      assert.deepEqual(Object.keys(v.expected).sort(), ['card', 'kind', 'sentence'], v.id);
    }
  }
  assert.ok(!/\d/.test(PIN_CONSTANTS.requestLine) && !/\d/.test(PIN_CONSTANTS.declineLine));
});

test('every venue in the catalog has a pin that parses as a card attributed to it', () => {
  const venuesSeen = new Set(vectors.parse.filter((v) => v.expected.kind === 'pin').map((v) => v.expected.venueId));
  for (const b of VENUE_BOUNDS) assert.ok(venuesSeen.has(b.venueId), `no parse vector for venue ${b.venueId}`);
});

test('bounds come from the venue catalog, not a copy: each selection_bbox corner is a card, 1e-6 outside is not', () => {
  const now = 2_000_000_000;
  for (const b of VENUE_BOUNDS) {
    const fix = { lat: b.maxLat, lon: b.maxLon, accM: 5, t: now };
    assert.ok(parsePinMessage(formatPinLine(fix, now)), b.venueId);
    const outside = { ...fix, lat: b.maxLat + 0.000001 };
    const covered = VENUE_BOUNDS.some((o) => o !== b && outside.lat <= o.maxLat && outside.lat >= o.minLat &&
      outside.lon <= o.maxLon && outside.lon >= o.minLon);
    if (!covered) assert.throws(() => formatPinLine(outside, now), /out_of_bounds/, b.venueId);
  }
});

test('distance rounding tiers and labels', () => {
  assert.equal(roundDistanceM(0.49), 0);
  assert.equal(roundDistanceM(99.4), 99);
  assert.equal(roundDistanceM(99.6), 100);
  assert.equal(roundDistanceM(104.9), 100);
  assert.equal(roundDistanceM(105.1), 110);
  assert.equal(roundDistanceM(996), 1000);
  assert.equal(roundDistanceM(1049), 1000);
  assert.equal(roundDistanceM(1051), 1100);
  assert.equal(formatDistance(74), '74 m');
  assert.equal(formatDistance(990), '990 m');
  assert.equal(formatDistance(1000), '1.0 km');
  assert.equal(formatDistance(209000), '209.0 km');
  assert.equal(roundBearingDeg(359.96), 0);
  assert.equal(roundBearingDeg(359.94), 359.9);
});

test('arrived never shows an arrow; arrow always has a bearing in [0, 360)', () => {
  for (const v of vectors.guidance) {
    const g = v.expected;
    if (g.state === 'arrow') assert.ok(g.bearingDeg >= 0 && g.bearingDeg < 360, v.id);
    else assert.equal(g.bearingDeg, null, v.id);
    if (g.state === 'expired' || g.state === 'no_fix') assert.equal(g.distanceM, null, v.id);
  }
});

test('guidance with no pin is expired, never an arrow', () => {
  assert.equal(pinGuidance({ ownLat: 43.96, ownLon: 28.64, ownAccM: 5, pin: null, now: 1 }).state, 'expired');
});

test('rounding group: exact ties round half away from zero, arrived is inclusive', () => {
  for (const v of vectors.rounding) {
    if (v.fn === 'distance') {
      assert.equal(roundDistanceM(v.input.d), v.expected.distanceM, v.id);
      assert.equal(formatDistance(roundDistanceM(v.input.d)), v.expected.text, v.id);
    } else if (v.fn === 'bearing') {
      assert.equal(roundBearingDeg(v.input.b), v.expected.bearingDeg, v.id);
    } else if (v.fn === 'arrived') {
      assert.equal(isArrived(v.input.d), v.expected.arrived, v.id);
    } else if (v.fn === 'ble_close') {
      assert.equal(isArrived(v.input.d), v.expected.arrived, v.id);
      assert.equal(isBleClose(v.input.d), v.expected.bleCloseRange, v.id);
    } else assert.fail(`unknown fn ${v.fn}`);
  }
  const byId = Object.fromEntries(vectors.rounding.map((v) => [v.id, v]));
  assert.equal(byId['distance_99.5'].expected.text, '100 m');
  assert.equal(byId.distance_995.expected.text, '1.0 km');
  assert.equal(byId.distance_145.expected.distanceM, 150);
  assert.equal(byId.arrived_3.expected.arrived, true);
  assert.equal(byId['arrived_3.000001'].expected.arrived, false);
  // d == bleHandoffM exactly: arrow row (not arrived), BLE close range inclusive.
  assert.equal(byId.ble_close_15.input.d, PIN_CONSTANTS.bleHandoffM);
  assert.equal(byId.ble_close_15.expected.arrived, false);
  assert.equal(byId.ble_close_15.expected.bleCloseRange, true);
  assert.equal(vectors.rounding.length, 21);
  assert.equal(vectors.guidance.length, 24);
});

test('constants carry the v1.1 arrived and BLE handoff radii', () => {
  assert.equal(vectors.constants.arrived_m, PIN_CONSTANTS.arrivedM);
  assert.equal(vectors.constants.ble_handoff_m, PIN_CONSTANTS.bleHandoffM);
  assert.equal(vectors.constants.arrived_m, 3);
  assert.equal(vectors.constants.ble_handoff_m, 15);
});

test('human-lead directive: accuracy never hides the arrow outside 3 m; BLE hint only inside 15 m', () => {
  const byId = Object.fromEntries(vectors.guidance.map((v) => [v.id, v]));
  assert.equal(byId.arrow_despite_poor_own_acc_400m.expected.state, 'arrow');
  assert.equal(byId.arrow_halo_indoor_16m_poor_acc.expected.state, 'arrow');
  assert.equal(byId.arrow_just_outside_15m.expected.bleCloseRange, false);
  assert.equal(byId.arrow_ble_close_14_5m.expected.state, 'arrow');
  assert.equal(byId.arrow_ble_close_14_5m.expected.bleCloseRange, true);
  assert.equal(byId.arrived_2m.expected.state, 'arrived');
  for (const v of vectors.guidance) assert.equal(typeof v.expected.bleCloseRange, 'boolean', v.id);
});
