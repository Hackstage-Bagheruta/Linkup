import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { pickVenueForFix, selectVenue, selectionBboxAreaDeg2 } from './venues.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const venuesDoc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/map/venues.json'), 'utf8'));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces/venue_selection_vectors.json'), 'utf8'));

test('venue selection vectors replay identically (auto GPS + manual override + fallback)', () => {
  for (const c of vectors.cases) {
    assert.deepEqual(selectVenue(venuesDoc, c.input), c.expected, `mismatch on ${c.name}`);
  }
});

// REPORT-3VENUES (4a5e5911, human-lead ruling): the picker uses the SAME rule as the report attribution —
// the tightest containing selection_bbox — and nearest-centre is no longer a selection rule.

test('overlapping selection bboxes: equal areas fall back to the venues.json row order', () => {
  const synthetic = {
    venues_v: 1,
    default_venue_id: 'a',
    venues: [
      { id: 'a', name: 'A', center: [26.0, 44.0], selection_bbox: [25.9, 43.9, 26.2, 44.2], has_heatmap: true, stages: ['S1'] },
      { id: 'b', name: 'B', center: [26.1, 44.1], selection_bbox: [25.9, 43.9, 26.2, 44.2], has_heatmap: false, stages: ['S2'] },
    ],
  };
  assert.equal(selectionBboxAreaDeg2(synthetic.venues[0].selection_bbox), selectionBboxAreaDeg2(synthetic.venues[1].selection_bbox));
  // Identical boxes: the earlier row wins, whichever way the fix leans. This used to be "nearest centre"
  // (which answered 'b' here), and the change is the point of the ruling, not an accident.
  const picked = selectVenue(synthetic, { gpsFix: { lat: 44.09, lon: 26.09 } });
  assert.equal(picked.venueId, 'a');
  assert.equal(picked.mode, 'auto_gps');
  assert.equal(picked.hasHeatmap, true);
  const reversed = { ...synthetic, venues: [...synthetic.venues].reverse() };
  assert.equal(selectVenue(reversed, { gpsFix: { lat: 44.09, lon: 26.09 } }).venueId, 'b');
});

test('a nested venue wins over the box that contains it, even when its centre is farther away', () => {
  // 'outer' centre sits right on the fix; 'inner' centre is ~10 km away. Nearest-centre would answer 'outer';
  // the tightest box answers 'inner', which is the whole point of a beach nested inside a resort.
  const synthetic = {
    venues_v: 1,
    default_venue_id: 'outer',
    venues: [
      { id: 'outer', name: 'Outer', center: [26.0, 44.0], selection_bbox: [25.9, 43.9, 26.2, 44.2], has_heatmap: true, stages: ['S1'] },
      { id: 'inner', name: 'Inner', center: [26.1, 44.1], selection_bbox: [25.99, 43.99, 26.01, 44.01], has_heatmap: false, stages: ['S2'] },
    ],
  };
  const picked = selectVenue(synthetic, { gpsFix: { lat: 44.0, lon: 26.0 } });
  assert.equal(picked.venueId, 'inner');
  assert.equal(picked.mode, 'auto_gps');
  assert.equal(picked.hasHeatmap, false);
  // Outside the inner box the outer one is the answer again.
  assert.equal(selectVenue(synthetic, { gpsFix: { lat: 44.15, lon: 26.15 } }).venueId, 'outer');
  // And nothing contains a fix outside both.
  assert.equal(selectVenue(synthetic, { gpsFix: { lat: 47.0, lon: 23.0 } }).mode, 'default');
  // pickVenueForFix is the shared primitive: same answers, venue object or null.
  assert.equal(pickVenueForFix(synthetic.venues, 44.0, 26.0).id, 'inner');
  assert.equal(pickVenueForFix(synthetic.venues, 47.0, 23.0), null);
  assert.equal(pickVenueForFix([{ id: 'broken' }], 44.0, 26.0), null);
});

test('the real fixtures: the sand is Beach Please for the picker too, and the stages stay Nibiru', () => {
  const beach = venuesDoc.venues.find((v) => v.id === 'beach_please');
  const [lon, lat] = beach.center;
  assert.equal(selectVenue(venuesDoc, { gpsFix: { lat, lon } }).venueId, 'beach_please');
  // Main Stage centre from nibiru.geojson: inside nibiru's box only.
  assert.equal(selectVenue(venuesDoc, { gpsFix: { lat: 43.96585, lon: 28.64305 } }).venueId, 'nibiru');
  // The north-west corner of the beach box used to answer 'nibiru' (nearest centre); it must not any more.
  const nwCorner = { lat: beach.selection_bbox[3] - 1e-5, lon: beach.selection_bbox[0] + 1e-5 };
  assert.equal(selectVenue(venuesDoc, { gpsFix: nwCorner }).venueId, 'beach_please');
});
