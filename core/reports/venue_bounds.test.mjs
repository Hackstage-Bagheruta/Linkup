import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import {
  DEFAULT_VENUE_ID,
  VENUE_BOUNDS,
  VENUE_BOUNDS_SOURCE,
  inAnyVenueBounds,
  inVenueBounds,
  toMicroE6,
  venueBounds,
  venueBoundsFromDoc,
  venueIdsInside,
} from './venue_bounds.mjs';
import { REPORT_CONSTANTS, inBounds } from './report.mjs';
import { MEET_CONSTANTS } from '../meet/meet_link.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const venuesDoc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, VENUE_BOUNDS_SOURCE), 'utf8'));

const TOL = 1e-6;

/** Pinned copy of the fixture's `selection_bbox` — the drift gate. An edit to venues.json must touch this. */
const EXPECTED = {
  nibiru: { name: 'Nibiru', minLon: 28.61, minLat: 43.945, maxLon: 28.665, maxLat: 43.985 },
  halo: { name: 'Sala Halo', minLon: 26.062339, minLat: 44.47052, maxLon: 26.075661, maxLat: 44.47988 },
};

test('the source file is the one this module claims, and it exists', () => {
  assert.equal(VENUE_BOUNDS_SOURCE, 'fixtures/map/venues.json');
  assert.ok(fs.existsSync(path.join(REPO_ROOT, VENUE_BOUNDS_SOURCE)));
});

test('VENUE_BOUNDS covers every venue in venues.json, in order', () => {
  assert.deepEqual(VENUE_BOUNDS.map((b) => b.venueId), venuesDoc.venues.map((v) => v.id));
  assert.deepEqual(VENUE_BOUNDS.map((b) => b.venueId).sort(), ['halo', 'nibiru']);
  assert.equal(DEFAULT_VENUE_ID, venuesDoc.default_venue_id);
});

test('VENUE_BOUNDS equals the fixture field by field (lat/lon min/max, 1e-6)', () => {
  for (const venue of venuesDoc.venues) {
    const bounds = venueBounds(venue.id);
    assert.ok(bounds, `no bounds for ${venue.id}`);
    const [minLon, minLat, maxLon, maxLat] = venue.selection_bbox;
    for (const [field, expected] of Object.entries({ minLat, maxLat, minLon, maxLon })) {
      assert.equal(bounds[field], expected, `${venue.id} ${field} is not the fixture value`);
      assert.ok(Math.abs(bounds[field] - expected) <= TOL, `${venue.id} ${field} drifted from the fixture`);
    }
    // The E6 twins are the same numbers on the wire grid.
    assert.equal(bounds.minLatE6, toMicroE6(minLat), `${venue.id} minLatE6`);
    assert.equal(bounds.maxLatE6, toMicroE6(maxLat), `${venue.id} maxLatE6`);
    assert.equal(bounds.minLonE6, toMicroE6(minLon), `${venue.id} minLonE6`);
    assert.equal(bounds.maxLonE6, toMicroE6(maxLon), `${venue.id} maxLonE6`);
    assert.ok(bounds.minLat < bounds.maxLat && bounds.minLon < bounds.maxLon, `${venue.id} not inverted`);
  }
});

test('the pinned numbers still describe both venues (Nibiru AND Sala Halo)', () => {
  assert.equal(VENUE_BOUNDS.length, Object.keys(EXPECTED).length, 'a venue was added or removed: update this test');
  for (const [venueId, expected] of Object.entries(EXPECTED)) {
    const bounds = venueBounds(venueId);
    assert.ok(bounds, `${venueId} missing from VENUE_BOUNDS`);
    assert.equal(bounds.name, expected.name);
    for (const field of ['minLat', 'maxLat', 'minLon', 'maxLon']) {
      assert.ok(
        Math.abs(bounds[field] - expected[field]) <= TOL,
        `${venueId}.${field}: ${bounds[field]} != pinned ${expected[field]}`,
      );
    }
  }
});

test('the two venues do not overlap and are far apart', () => {
  const nibiru = venueBounds('nibiru');
  const halo = venueBounds('halo');
  const overlap =
    Math.min(nibiru.maxLat, halo.maxLat) >= Math.max(nibiru.minLat, halo.minLat) &&
    Math.min(nibiru.maxLon, halo.maxLon) >= Math.max(nibiru.minLon, halo.minLon);
  assert.equal(overlap, false, 'Nibiru and Sala Halo bounds must stay disjoint');
  // ~1.5 degrees of latitude apart: a bug that swapped the two lat ranges would still be "disjoint".
  assert.ok(Math.abs((nibiru.minLat + nibiru.maxLat) / 2 - (halo.minLat + halo.maxLat) / 2) > 0.1);
});

test('a Sala Halo fix is inside the festival bounds and a Nibiru fix is too (task 850023c5)', () => {
  // Sala Halo centre from venues.json: [lon, lat] = [26.069, 44.4752].
  const haloLatE6 = toMicroE6(44.4752);
  const haloLonE6 = toMicroE6(26.069);
  assert.deepEqual(venueIdsInside(haloLatE6, haloLonE6), ['halo']);
  assert.equal(inVenueBounds(haloLatE6, haloLonE6, 'halo'), true);
  assert.equal(inVenueBounds(haloLatE6, haloLonE6, 'nibiru'), false);
  assert.equal(inAnyVenueBounds(haloLatE6, haloLonE6), true);
  assert.equal(inBounds(haloLatE6, haloLonE6), true, 'REPORT-1 must accept a Sala Halo report');

  const nibiruLatE6 = toMicroE6(43.96585);
  const nibiruLonE6 = toMicroE6(28.64305);
  assert.deepEqual(venueIdsInside(nibiruLatE6, nibiruLonE6), ['nibiru']);
  assert.equal(inBounds(nibiruLatE6, nibiruLonE6), true);

  // Bucharest city centre: inside no venue (the vectors' out-of-bounds case).
  assert.deepEqual(venueIdsInside(444_268_000, 261_025_000), []);
  assert.equal(inBounds(444_268_000, 261_025_000), false);
});

test('pinning one venue keeps the original Nibiru-only answer', () => {
  const haloLatE6 = toMicroE6(44.4752);
  const haloLonE6 = toMicroE6(26.069);
  assert.equal(inBounds(haloLatE6, haloLonE6, REPORT_CONSTANTS.bbox), false);
  assert.equal(inBounds(toMicroE6(43.96585), toMicroE6(28.64305), REPORT_CONSTANTS.bbox), true);
});

test('REPORT-1 and MEET-1 constants come from the same default venue box', () => {
  const fallback = venueBounds(venuesDoc.default_venue_id);
  assert.deepEqual(REPORT_CONSTANTS.bbox, {
    minLat: fallback.minLat,
    maxLat: fallback.maxLat,
    minLon: fallback.minLon,
    maxLon: fallback.maxLon,
  });
  assert.deepEqual(MEET_CONSTANTS.bbox, REPORT_CONSTANTS.bbox, 'MEET-1 and REPORT-1 share one box');
});

test('the bounds list is frozen and venueBounds() rejects unknown ids', () => {
  assert.ok(Object.isFrozen(VENUE_BOUNDS));
  for (const bounds of VENUE_BOUNDS) assert.ok(Object.isFrozen(bounds), `${bounds.venueId} not frozen`);
  assert.equal(venueBounds('nowhere'), null);
  assert.equal(inVenueBounds(toMicroE6(43.96585), toMicroE6(28.64305), 'nowhere'), false);
});

test('a venue without usable bounds fails loudly instead of silently widening the festival', () => {
  assert.throws(() => venueBoundsFromDoc({ venues: [{ id: 'x', name: 'X' }] }), /selection_bbox/);
  assert.throws(
    () => venueBoundsFromDoc({ venues: [{ id: 'x', name: 'X', selection_bbox: [28.7, 43.9, 28.6, 43.8] }] }),
    /inverted/,
  );
  assert.throws(() => venueBoundsFromDoc({ venues: [] }), /at least one venue/);
});
