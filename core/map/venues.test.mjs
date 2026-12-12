import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { selectVenue } from './venues.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const venuesDoc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, 'fixtures/map/venues.json'), 'utf8'));
const vectors = JSON.parse(fs.readFileSync(path.join(__dirname, 'traces/venue_selection_vectors.json'), 'utf8'));

test('venue selection vectors replay identically (auto GPS + manual override + fallback)', () => {
  for (const c of vectors.cases) {
    assert.deepEqual(selectVenue(venuesDoc, c.input), c.expected, `mismatch on ${c.name}`);
  }
});

test('overlapping selection bboxes pick the nearest venue center', () => {
  const synthetic = {
    venues_v: 1,
    default_venue_id: 'a',
    venues: [
      { id: 'a', name: 'A', center: [26.0, 44.0], selection_bbox: [25.9, 43.9, 26.2, 44.2], has_heatmap: true, stages: ['S1'] },
      { id: 'b', name: 'B', center: [26.1, 44.1], selection_bbox: [25.9, 43.9, 26.2, 44.2], has_heatmap: false, stages: ['S2'] },
    ],
  };
  const nearB = selectVenue(synthetic, { gpsFix: { lat: 44.09, lon: 26.09 } });
  assert.equal(nearB.venueId, 'b');
  assert.equal(nearB.mode, 'auto_gps');
  assert.equal(nearB.hasHeatmap, false);
});
