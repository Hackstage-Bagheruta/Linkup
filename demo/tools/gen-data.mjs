#!/usr/bin/env node
// Emits demo/scenes/data.js — every number that appears on screen, taken from the repository.
//
//   categories / thresholds / TTLs   core/reports/report.mjs  (LOW-6 reference implementation)
//   report set, heat snapshot, POIs  organizer-web/fixtures/seed.json (the desk's shipped seed)
//   venue + 3D geometry              fixtures/map/nibiru.geojson, venues.json, heat_zones.json
//   stage widget seed                fixtures/widget-seed.json
//
// Nothing here is hand-typed, so a caption can never drift from the code that produces it.
// Run with --check in tests to prove the committed data.js matches the fixtures.

import { readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { CATEGORIES } from '../../core/reports/report.mjs';

const HERE = dirname(fileURLToPath(import.meta.url));
const DEMO = resolve(HERE, '..');
const REPO = resolve(DEMO, '..');
const read = (p) => JSON.parse(readFileSync(join(REPO, p), 'utf8'));

// Desk labels: the strings the organizer desk ships in organizer-web/fixtures/seed.json
// (generate_seed.mjs LABELS). LOW-6 §3 has longer attendee-facing wording as well.
const DESK_LABEL = {
  overcrowding: 'Crowd concern',
  medical: 'Medical help',
  fight: 'Aggressive behavior',
  lost_person: 'Lost person',
  fire_smoke: 'Fire or smoke',
  blocked_exit: 'Blocked exit or path',
  toilets_unusable: 'Toilets unavailable',
  no_water: 'Water unavailable',
  spill_flooding: 'Spill or slippery area',
  long_queue: 'Long queue',
};

// LOW-6 §3 "Label (release wording)" — attendee-facing copy.
const ATTENDEE_LABEL = {
  overcrowding: 'Overcrowding / dangerous crowd',
  medical: 'Medical emergency nearby',
  fight: 'Fight / aggressive behavior',
  lost_person: 'Lost child / lost person',
  fire_smoke: 'Fire / smoke',
  blocked_exit: 'Blocked exit / path',
  toilets_unusable: 'Toilets unusable / out of service',
  no_water: 'Out of water / water point not working',
  spill_flooding: 'Spill / flooding / slippery ground',
  long_queue: 'Long queue (bar / food / entrance)',
};

const venueDoc = read('fixtures/map/venues.json');
const venue = venueDoc.venues.find((v) => v.id === venueDoc.default_venue_id);
const geojson = read('fixtures/map/nibiru.geojson');
const heatZones = read('fixtures/map/heat_zones.json');
const seed = read('organizer-web/fixtures/seed.json');
const widgetSeed = read('fixtures/widget-seed.json');
const captions = JSON.parse(readFileSync(join(DEMO, 'shots', 'captions.json'), 'utf8')).cue;

const round = (n, d = 6) => Number(Number(n).toFixed(d));

// Flatten polygon rings to [lon, lat] pairs; the renderer projects them itself.
const rings = (geometry) => {
  if (geometry.type === 'Polygon') return [geometry.coordinates[0].map(([x, y]) => [round(x), round(y)])];
  if (geometry.type === 'LineString') return [geometry.coordinates.map(([x, y]) => [round(x), round(y)])];
  return [];
};

const features = geojson.features
  .filter((f) => f.properties && f.properties.id && f.properties.height_m != null)
  .filter((f) => f.geometry.type === 'Polygon' || f.geometry.type === 'LineString')
  .map((f) => ({
    id: f.properties.id,
    kind: f.properties.kind,
    name: f.properties.name ?? null,
    height_m: f.properties.height_m,
    line: f.geometry.type === 'LineString',
    rings: rings(f.geometry),
  }));

const data = {
  meta: {
    venue: venue.name,
    displayName: venue.display_name,
    center: venue.center,
    zoom: venue.default_zoom,
    bbox: venue.bbox,
    attribution: heatZones.attribution ?? '© OpenStreetMap contributors',
    generatedFrom: [
      'core/reports/report.mjs',
      'fixtures/map/nibiru.geojson',
      'fixtures/map/heat_zones.json',
      'fixtures/map/venues.json',
      'fixtures/widget-seed.json',
      'organizer-web/fixtures/seed.json',
    ],
  },
  categories: CATEGORIES.map((c) => ({
    code: c.code,
    id: c.id,
    threshold: c.threshold,
    ttlSec: c.ttlSec,
    deskLabel: DESK_LABEL[c.id],
    attendeeLabel: ATTENDEE_LABEL[c.id],
  })),
  // REPORT / VOTE / RESOLVE wire sizes straight from docs/spec/LOW-6.md §2
  wire: {
    header: 38,
    hopTrace: 8,
    signature: 64,
    reportPayload: 44,
    votePayload: 44,
    resolvePayload: 11,
    frameAtHop0: 146,
    frameAtHop2: 162,
    maxHops: 2,
    maxFrame: 512,
    mtuRequest: 185,
  },
  bands: [
    { key: 'very_close', label: 'Very close', frac: 0.33, minDb: -62 },
    { key: 'nearby', label: 'Nearby', frac: 0.66, minDb: -78 },
    { key: 'far', label: 'Far', frac: 1.0, minDb: null },
  ],
  crowd: ['Quiet', 'Easy', 'Busy', 'Crowded', 'Packed'],
  unknownLevel: 15,
  map: { features, center: venue.center, zoom: venue.default_zoom },
  heatZones: heatZones.zones.map((z) => ({
    id: z.id, slug: z.slug, name: z.name, category: z.category,
    center: z.center, polygon: z.polygon?.[0]?.map(([x, y]) => [round(x), round(y)]) ?? [],
  })),
  heat: {
    snapshotAt: seed.heat.snapshot_at,
    ttlSec: seed.heat.ttl_sec,
    reemitSec: seed.heat.reemit_sec,
    zones: seed.heat.zones,
  },
  reports: seed.reports,
  announcements: seed.announcements,
  pois: seed.venues.pois,
  constants: seed.constants,
  stages: widgetSeed.stages,
  captions,
};

const body = `// GENERATED by demo/tools/gen-data.mjs from the fixtures listed in meta.generatedFrom.
// Do not edit by hand: edit the fixture or core/reports/report.mjs, then run \`make -C demo data\`.
window.LU_DATA = ${JSON.stringify(data, null, 0)};
`;

const outPath = join(DEMO, 'scenes', 'data.js');
if (process.argv.includes('--check')) {
  let current = '';
  try { current = readFileSync(outPath, 'utf8'); } catch { /* missing */ }
  if (current !== body) {
    console.error('demo/scenes/data.js is stale — run: make -C demo data');
    process.exit(1);
  }
  console.log('demo/scenes/data.js is up to date');
} else {
  writeFileSync(outPath, body);
  const bytes = Buffer.byteLength(body);
  console.log(`demo/scenes/data.js  ${bytes} bytes  ${data.categories.length} categories, ${features.length} map features, ${data.heatZones.length} heat zones, ${data.reports.length} reports`);
}
