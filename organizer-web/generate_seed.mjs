#!/usr/bin/env node
/**
 * ORG-SEED (task 9286c604): deterministic demo seed for the organizer desk.
 *
 * The seed is a test fixture, not an API response: it mirrors the frozen contract shapes
 * (ORGANIZER-PLATFORM.md §5/§6) so the desk and the phone apps can be built and demoed before
 * the backend exists. It never contains a real device id, email, IP or precise attendee data.
 *
 * Run:  node organizer-web/generate_seed.mjs
 * Check: node organizer-web/generate_seed.mjs --check
 */
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

import { CATEGORIES, REPORT_CONSTANTS } from '../core/reports/report.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(__dirname, '..');
const OUT = path.join(__dirname, 'fixtures/seed.json');

const ZONES_PATH = path.join(ROOT, 'fixtures/map/heat_zones.json');
const GEOJSON_PATH = path.join(ROOT, 'fixtures/map/nibiru.geojson');

/** Fixed clock: the fixture must be byte-identical on every machine. */
const NOW = 1797120000;
const SEED = 0x5eed1234;

const LABELS = Object.freeze({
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
});

function mulberry32(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

const rng = mulberry32(SEED);

function hexId(prefix, n, width = 16) {
  return `${prefix}${n.toString(16).padStart(width - prefix.length, '0')}`;
}

function coord(value) {
  return value.toFixed(6);
}

function zoneFor(index, zones) {
  return zones[index % zones.length];
}

function reportStatus(report) {
  if (report.resolved_at) return 'resolved';
  if (NOW >= report.expires_at || report.no > report.yes + 1) return 'expired';
  if (report.yes >= report.threshold) return 'escalated';
  return 'active';
}

function makeReport(index, category, zones) {
  const zone = zoneFor(index, zones);
  const threshold = category.threshold;
  const second = index % 2 === 1;
  const createdAge = second ? 8 + (index % 5) * 11 : 40 + index * 13;
  const ttl = category.ttlSec;
  const created_at = NOW - createdAge;
  const expires_at = created_at + ttl;

  let yes = second ? threshold : Math.max(0, threshold - 1);
  let no = 0;
  let resolved_at = null;
  let forcedExpiry = false;

  // Status coverage: 0 resolved, 1 TTL-expired, 6 "No > Yes + 1" expired, 7 above threshold.
  if (category.code === 0 && second) resolved_at = created_at + 300;
  if (category.code === 1 && !second) forcedExpiry = true;
  if (category.code === 6 && !second) { yes = 0; no = threshold + 4; }
  if (category.code === 7 && second) yes = threshold + 1;
  if (category.code === 9 && second) yes = threshold;

  const jitter = (rng() - 0.5) * 0.00024;
  const lat = Number(zone.center[1]) + jitter;
  const lon = Number(zone.center[0]) + jitter / 2;
  const report = {
    report_id: hexId('', index + 1),
    category: category.code,
    category_id: category.id,
    category_name: LABELS[category.id],
    lat: coord(lat),
    lon: coord(lon),
    zone_id: zone.id,
    created_at: forcedExpiry ? NOW - ttl - 60 : created_at,
    expires_at: forcedExpiry ? NOW - 60 : expires_at,
    yes,
    no,
    threshold,
    status: 'active',
    source: 'seed',
  };
  if (resolved_at) report.resolved_at = resolved_at;
  report.status = reportStatus(report);
  return report;
}

function makeReports(zones) {
  const reports = [];
  for (const category of CATEGORIES) {
    for (let n = 0; n < 2; n += 1) reports.push(makeReport(reports.length, category, zones));
  }
  // 20 reports, two per LOW-6 category; statuses cover active/escalated/expired/resolved.
  return reports;
}

function makeAnnouncements() {
  return [
    {
      msg_id: 'a000000000000001',
      kind: 'alert',
      key_id: 1,
      title: 'Water point reopened',
      body: 'The north water point is open again.',
      priority: 1,
      audience: { kind: 'all' },
      created_at: NOW - 7200,
      ttl_sec: 1800,
      expires_ts: NOW - 5400,
    },
    {
      msg_id: 'a000000000000002',
      kind: 'alert',
      key_id: 1,
      title: 'Crowd diversion',
      body: 'Zones 0 and 1 are full; use the east walkway.',
      priority: 2,
      audience: { kind: 'zones', zone_ids: [0, 1] },
      created_at: NOW - 240,
      ttl_sec: 1800,
      expires_ts: NOW + 1560,
    },
    {
      msg_id: 'a000000000000003',
      kind: 'stage',
      key_id: 1,
      stage: { stage: 'Main Stage', act: 'Midnight Pulse', crowd: 3 },
      priority: 0,
      audience: { kind: 'all' },
      created_at: NOW - 120,
      ttl_sec: 1800,
      expires_ts: NOW + 1680,
    },
  ];
}

function makeHeat(zones) {
  return zones.map((zone, i) => ({
    zone_id: zone.id,
    slug: zone.slug,
    name: zone.name,
    level: zone.id === 31 ? 15 : (zone.id * 3 + 1) % 5, // 15 = unknown, as in HEAT
    reporters: (zone.id * 7 + 2) % 41,
  }));
}

function makePois(geojson) {
  const kinds = new Set(['stage', 'bar', 'food', 'wc', 'medical', 'exit', 'info', 'water', 'charging']);
  const statuses = ['open', 'busy', 'closed', 'moved'];
  const features = geojson.features.filter((f) => kinds.has(f.properties?.kind));
  return features.slice(0, 8).map((f, i) => ({
    poi_id: String(f.properties.id),
    name: String(f.properties.name),
    kind: String(f.properties.kind),
    zone_id: (i * 3) % 32,
    status: statuses[i % statuses.length],
    updated_at: NOW - 60 * (i + 1),
  }));
}

export function buildSeed() {
  const zoneDoc = JSON.parse(fs.readFileSync(ZONES_PATH, 'utf8'));
  const geo = JSON.parse(fs.readFileSync(GEOJSON_PATH, 'utf8'));
  const zones = zoneDoc.zones;
  return {
    version: 1,
    venue: {
      venue_id: 'nibiru',
      name: 'NIBIRU 2026 (Costinesti)',
      bbox: { min_lat: 43.945, max_lat: 43.985, min_lon: 28.61, max_lon: 28.665 },
      zone_count: zones.length,
      timezone: 'Europe/Bucharest',
    },
    generated_at: NOW,
    reports: makeReports(zones),
    announcements: makeAnnouncements(),
    heat: {
      snapshot_at: NOW - 40,
      ttl_sec: 300,
      reemit_sec: 90,
      zones: makeHeat(zones),
    },
    venues: {
      venue_id: 'nibiru',
      name: 'NIBIRU 2026 (Costinesti)',
      pois: makePois(geo),
    },
    constants: {
      category_count: CATEGORIES.length,
      category_codes: CATEGORIES.map((c) => c.code),
      report_rate_limit: REPORT_CONSTANTS.rateLimitReports,
      report_rate_window_sec: REPORT_CONSTANTS.rateLimitWindowSec,
      prompt_radius_m: REPORT_CONSTANTS.promptRadiusM,
      bbox: REPORT_CONSTANTS.bbox,
    },
  };
}

function main() {
  const args = process.argv.slice(2);
  const text = `${JSON.stringify(buildSeed(), null, 2)}\n`;
  if (args.includes('--check')) {
    if (!fs.existsSync(OUT)) {
      console.error(`${OUT} missing; run node organizer-web/generate_seed.mjs`);
      process.exit(1);
    }
    if (fs.readFileSync(OUT, 'utf8') !== text) {
      console.error('seed.json is stale; run node organizer-web/generate_seed.mjs');
      process.exit(1);
    }
    console.log('organizer-web/fixtures/seed.json up to date');
    return;
  }
  fs.mkdirSync(path.dirname(OUT), { recursive: true });
  fs.writeFileSync(OUT, text);
  console.log(`wrote ${OUT}`);
}

// pathToFileURL, not `file://${argv[1]}`: the template form does not percent-encode, so any
// checkout path containing a space (or #, %, ?) silently failed to run main() and the seed
// test went red locally while CI, whose path has no spaces, stayed green.
if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) main();
