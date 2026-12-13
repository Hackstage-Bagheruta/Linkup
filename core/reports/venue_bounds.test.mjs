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
  resolveVenueId,
  resolveVenueIdIn,
  toMicroE6,
  venueBounds,
  venueBoundsFromDoc,
  venueIdsInside,
} from './venue_bounds.mjs';
import { REPORT_CONSTANTS, inBounds } from './report.mjs';
import { MEET_CONSTANTS } from '../meet/meet_link.mjs';
import { selectVenue } from '../map/venues.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const venuesDoc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, VENUE_BOUNDS_SOURCE), 'utf8'));

const TOL = 1e-6;

/**
 * Pinned copy of the fixture's `selection_bbox` — the drift gate. An edit to venues.json must touch this.
 * `beach_please` was derived (REPORT-3VENUES) from `osm_export.json` way/32534053 (natural=beach, sand)
 * padded by 50 m; see tools/map/build_venues.py and docs/MAP_SOURCES.md.
 */
const EXPECTED = {
  nibiru: { name: 'Nibiru', minLon: 28.61, minLat: 43.945, maxLon: 28.665, maxLat: 43.985 },
  halo: { name: 'Sala Halo', minLon: 26.056182, minLat: 44.472118, maxLon: 26.069504, maxLat: 44.481478 },
  beach_please: {
    name: 'Beach Please',
    minLon: 28.645732,
    minLat: 43.960176,
    maxLon: 28.650384,
    maxLat: 43.964269,
  },
};

/** A point the field checklist uses: the middle of the Beach Please sand (fixture `center`). */
const BEACH_CENTER = venuesDoc.venues.find((v) => v.id === 'beach_please').center; // [lon, lat]
const BEACH_LAT_E6 = toMicroE6(BEACH_CENTER[1]);
const BEACH_LON_E6 = toMicroE6(BEACH_CENTER[0]);

test('the source file is the one this module claims, and it exists', () => {
  assert.equal(VENUE_BOUNDS_SOURCE, 'fixtures/map/venues.json');
  assert.ok(fs.existsSync(path.join(REPO_ROOT, VENUE_BOUNDS_SOURCE)));
});

test('VENUE_BOUNDS covers every venue in venues.json, in order', () => {
  assert.deepEqual(VENUE_BOUNDS.map((b) => b.venueId), venuesDoc.venues.map((v) => v.id));
  assert.deepEqual(VENUE_BOUNDS.map((b) => b.venueId).sort(), ['beach_please', 'halo', 'nibiru']);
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

test('the pinned numbers still describe all three venues (Nibiru, Sala Halo, Beach Please)', () => {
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

// MARK: - REPORT-3VENUES: Beach Please nests inside Nibiru, and the tie-break is a decision

test('beach_please nests strictly inside nibiru, and that overlap is stated, not accidental', () => {
  const nibiru = venueBounds('nibiru');
  const beach = venueBounds('beach_please');
  // Overlap is TOTAL: every corner of the beach box is inside the Nibiru box, so admission never depends
  // on a priority order. If this ever stops being true the checklist text and the picker parity note are
  // stale, so it fails here first.
  assert.ok(nibiru.minLon < beach.minLon && nibiru.minLat < beach.minLat, 'beach_please west/south inside nibiru');
  assert.ok(beach.maxLon < nibiru.maxLon && beach.maxLat < nibiru.maxLat, 'beach_please east/north inside nibiru');
  // The beach box is the tighter one by a wide margin (~75x), which is what makes "tightest wins" decided
  // by geometry rather than by ties.
  assert.ok(
    beach.selectionAreaDeg2 < nibiru.selectionAreaDeg2 / 10,
    `beach_please must be the tighter box (${beach.selectionAreaDeg2} vs ${nibiru.selectionAreaDeg2})`,
  );
});

test('a point inside BOTH venues resolves to beach_please (tightest box), proven without row order', () => {
  // 1. The point really is inside both boxes, so this is a genuine tie-break case.
  assert.deepEqual(venueIdsInside(BEACH_LAT_E6, BEACH_LON_E6), ['nibiru', 'beach_please']);
  assert.equal(inVenueBounds(BEACH_LAT_E6, BEACH_LON_E6, 'nibiru'), true);
  assert.equal(inVenueBounds(BEACH_LAT_E6, BEACH_LON_E6, 'beach_please'), true);

  // 2. Attribution is decided by the boxes, not by the order the fixture lists them in: reverse the rows
  //    and the answer is unchanged.
  assert.equal(resolveVenueId(BEACH_LAT_E6, BEACH_LON_E6), 'beach_please');
  const reversed = venueBoundsFromDoc({ ...venuesDoc, venues: [...venuesDoc.venues].reverse() });
  assert.deepEqual(reversed.map((b) => b.venueId), ['beach_please', 'halo', 'nibiru']);
  assert.equal(resolveVenueIdIn(reversed, BEACH_LAT_E6, BEACH_LON_E6), 'beach_please');

  // 3. And admission is unchanged by the overlap: it is a union, so both answers are "inside".
  assert.equal(inAnyVenueBounds(BEACH_LAT_E6, BEACH_LON_E6), true);
  assert.equal(inBounds(BEACH_LAT_E6, BEACH_LON_E6), true);
});

test('the tie-break backstop is the declared one: equal-area boxes fall back to venues.json order', () => {
  // Synthetic twin boxes with identical areas: only here does row order decide, and that is declared and
  // pinned so it can never become "whichever row happened to be first".
  const doc = {
    venues_v: 1,
    default_venue_id: 'a',
    venues: [
      { id: 'a', name: 'A', selection_bbox: [28.0, 43.0, 28.01, 43.01] },
      { id: 'b', name: 'B', selection_bbox: [28.0, 43.0, 28.01, 43.01] },
    ],
  };
  const bounds = venueBoundsFromDoc(doc);
  assert.equal(bounds[0].selectionAreaDeg2, bounds[1].selectionAreaDeg2);
  assert.equal(resolveVenueIdIn(bounds, toMicroE6(43.005), toMicroE6(28.005)), 'a');
  assert.equal(resolveVenueIdIn([...bounds].reverse(), toMicroE6(43.005), toMicroE6(28.005)), 'b');
  // A larger overlapping box never wins over a smaller one that also contains the fix.
  const nested = venueBoundsFromDoc({
    venues_v: 1,
    default_venue_id: 'outer',
    venues: [
      { id: 'outer', name: 'Outer', selection_bbox: [28.0, 43.0, 28.5, 43.5] },
      { id: 'inner', name: 'Inner', selection_bbox: [28.1, 43.1, 28.2, 43.2] },
    ],
  });
  assert.equal(resolveVenueIdIn(nested, toMicroE6(43.15), toMicroE6(28.15)), 'inner');
  assert.equal(resolveVenueIdIn(nested, toMicroE6(43.4), toMicroE6(28.4)), 'outer');
  assert.equal(resolveVenueIdIn(nested, toMicroE6(44.4), toMicroE6(29.4)), null);
  // Both venues are still admissible where they overlap (attribution is a label, not an admission rule).
  const insideBoth = nested
    .filter((b) => 43.15 >= b.minLat && 43.15 <= b.maxLat && 28.15 >= b.minLon && 28.15 <= b.maxLon)
    .map((b) => b.venueId);
  assert.deepEqual(insideBoth, ['outer', 'inner']);
});

test('the beach box never reaches a Nibiru stage: the stages stay Nibiru', () => {
  const nibiruDoc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/map/nibiru.geojson'), 'utf8'));
  const beach = venueBounds('beach_please');
  const stages = nibiruDoc.features.filter((f) => f.properties.kind === 'stage');
  assert.ok(stages.length >= 2, 'expected both Nibiru stage footprints');
  for (const stage of stages) {
    const flat = [];
    const walk = (c) => (typeof c[0] === 'number' ? flat.push(c) : c.forEach(walk));
    walk(stage.geometry.coordinates);
    assert.ok(flat.length >= 4, `${stage.properties.name} has a footprint`);
    for (const [lon, lat] of flat) {
      const inside = lon >= beach.minLon && lon <= beach.maxLon && lat >= beach.minLat && lat <= beach.maxLat;
      assert.equal(inside, false, `beach_please box must not contain ${stage.properties.name} at ${lon},${lat}`);
    }
    // ...so the stage centroid still attributes to Nibiru.
    const [lon, lat] = flat[0];
    assert.equal(resolveVenueId(toMicroE6(lat), toMicroE6(lon)), 'nibiru', `${stage.properties.name} is Nibiru`);
  }
});

test('the picker and the report attribution return the SAME venue id everywhere (one rule)', () => {
  // Human-lead ruling (REPORT-3VENUES): the venue pill and the report label must never disagree, so the
  // picker (core/map/venues.mjs selectVenue) and resolveVenueId now share one rule — the tightest containing
  // selection_bbox, exact-area tie -> venues.json row order. This test walks the whole overlap.
  const beach = venueBounds('beach_please');

  // 1. The historical divergence point: the north-west corner of the beach box, which reaches back into the
  //    resort. It used to answer 'nibiru' from the picker (nearest centre) and 'beach_please' from the report
  //    path. Both must now say beach_please.
  const corner = { lat: beach.maxLat - 1e-5, lon: beach.minLon + 1e-5 };
  assert.equal(resolveVenueId(toMicroE6(corner.lat), toMicroE6(corner.lon)), 'beach_please');
  assert.equal(selectVenue(venuesDoc, { gpsFix: corner }).venueId, 'beach_please', 'NW corner: picker must agree');

  // 2. Every other corner of the beach box agrees too.
  for (const [lat, lon] of [
    [beach.minLat + 1e-5, beach.minLon + 1e-5],
    [beach.minLat + 1e-5, beach.maxLon - 1e-5],
    [beach.maxLat - 1e-5, beach.maxLon - 1e-5],
  ]) {
    assert.equal(resolveVenueId(toMicroE6(lat), toMicroE6(lon)), 'beach_please');
    assert.equal(selectVenue(venuesDoc, { gpsFix: { lat, lon } }).venueId, 'beach_please');
  }

  // 3. Brute force: a 41 x 41 grid across the whole beach box and a margin around it, plus the Nibiru centre
  //    and both stage centres. Pickers and attribution must agree on every single point, and a fix inside
  //    both boxes must never be labelled with the outer one.
  const points = [];
  for (let i = 0; i <= 40; i += 1) {
    for (let j = 0; j <= 40; j += 1) {
      points.push({
        lat: beach.minLat - 0.005 + (0.02 * i) / 40,
        lon: beach.minLon - 0.005 + (0.02 * j) / 40,
      });
    }
  }
  points.push({ lat: 43.964269, lon: 28.642998 }, { lat: 43.96585, lon: 28.64305 }, { lat: 43.963, lon: 28.645 });
  for (const point of points) {
    const attributed = resolveVenueId(toMicroE6(point.lat), toMicroE6(point.lon));
    const picked = selectVenue(venuesDoc, { gpsFix: point }).venueId;
    assert.equal(picked, attributed ?? DEFAULT_VENUE_ID, `disagreement at ${point.lat},${point.lon}`);
    if (venueIdsInside(toMicroE6(point.lat), toMicroE6(point.lon)).includes('beach_please')) {
      assert.equal(attributed, 'beach_please', `nested box lost at ${point.lat},${point.lon}`);
    }
  }

  const nibiru = venueBounds('nibiru');
  assert.ok(nibiru.selectionAreaDeg2 > beach.selectionAreaDeg2);
});

test('the E6 wire grid and the venues.json degree grid are the same grid', () => {
  // resolveVenueIdIn delegates to pickVenueForFix, which compares in degrees; the report wire compares in
  // integer microdegrees. That is only interchangeable while every fixture edge has <= 6 decimals, which
  // tools/map/build_venues.py guarantees (COORD_DECIMALS = 6) and this pins.
  for (const bounds of VENUE_BOUNDS) {
    for (const field of ['minLat', 'maxLat', 'minLon', 'maxLon']) {
      const e6 = toMicroE6(bounds[field]);
      assert.equal(e6 / 1e6, bounds[field], `${bounds.venueId}.${field} does not survive the E6 round trip`);
      assert.equal(e6, bounds[`${field}E6`], `${bounds.venueId}.${field}E6 disagrees with toMicroE6`);
    }
  }
});

test('a Sala Halo fix is inside the festival bounds and a Nibiru fix is too (task 850023c5)', () => {
  // Sala Halo centre from venues.json: [lon, lat] = [26.062843, 44.476798] (HALO Events Center, Romexpo).
  const haloLatE6 = toMicroE6(44.476798);
  const haloLonE6 = toMicroE6(26.062843);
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
  const haloLatE6 = toMicroE6(44.476798);
  const haloLonE6 = toMicroE6(26.062843);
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
