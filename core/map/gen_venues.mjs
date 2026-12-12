#!/usr/bin/env node
/**
 * Deterministic vector generator for VENUE-HALO (923ef7dc) venue selection.
 * Writes core/map/traces/venue_selection_vectors.json.
 * Pass --check to verify committed vectors match byte-for-byte.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { selectVenue } from './venues.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(__dirname, '../..');
const VENUES_PATH = path.join(REPO_ROOT, 'fixtures/map/venues.json');
const VECTORS_PATH = path.join(__dirname, 'traces/venue_selection_vectors.json');

export function generateVectors() {
  const venuesDoc = JSON.parse(fs.readFileSync(VENUES_PATH, 'utf8'));
  const nibiru = venuesDoc.venues.find((v) => v.id === 'nibiru');
  const halo = venuesDoc.venues.find((v) => v.id === 'halo');

  const cases = [
    {
      name: 'no_gps_no_manual_defaults_to_nibiru',
      input: { gpsFix: null, manualVenueId: null },
    },
    {
      name: 'gps_inside_nibiru_selects_nibiru',
      input: { gpsFix: { lat: nibiru.center[1], lon: nibiru.center[0] }, manualVenueId: null },
    },
    {
      name: 'gps_inside_halo_selects_halo_with_heatmap_off',
      input: { gpsFix: { lat: halo.center[1], lon: halo.center[0] }, manualVenueId: null },
    },
    {
      name: 'gps_near_halo_within_500m_margin_selects_halo',
      input: { gpsFix: { lat: halo.center[1] + 0.002, lon: halo.center[0] + 0.002 }, manualVenueId: null },
    },
    {
      name: 'gps_outside_all_venues_falls_back_to_nibiru',
      input: { gpsFix: { lat: 45.75, lon: 21.23 }, manualVenueId: null },
    },
    {
      name: 'manual_halo_overrides_nibiru_gps',
      input: { gpsFix: { lat: nibiru.center[1], lon: nibiru.center[0] }, manualVenueId: 'halo' },
    },
    {
      name: 'manual_nibiru_overrides_halo_gps',
      input: { gpsFix: { lat: halo.center[1], lon: halo.center[0] }, manualVenueId: 'nibiru' },
    },
    {
      name: 'unknown_manual_id_falls_back_to_gps',
      input: { gpsFix: { lat: halo.center[1], lon: halo.center[0] }, manualVenueId: 'unknown-venue' },
    },
  ].map((c) => ({ ...c, expected: selectVenue(venuesDoc, c.input) }));

  return {
    venues_v: venuesDoc.venues_v,
    generated_by: 'core/map/gen_venues.mjs',
    cases,
  };
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  const check = process.argv.includes('--check');
  const vectors = generateVectors();
  const rendered = JSON.stringify(vectors, null, 2) + '\n';
  if (check) {
    if (!fs.existsSync(VECTORS_PATH) || fs.readFileSync(VECTORS_PATH, 'utf8') !== rendered) {
      console.error('FAIL: venue_selection_vectors.json out of date. Run: node core/map/gen_venues.mjs');
      process.exit(1);
    }
    console.log(`OK: core/map/traces/venue_selection_vectors.json up to date (${vectors.cases.length} cases).`);
    process.exit(0);
  }
  fs.mkdirSync(path.dirname(VECTORS_PATH), { recursive: true });
  fs.writeFileSync(VECTORS_PATH, rendered, 'utf8');
  console.log(`Wrote core/map/traces/venue_selection_vectors.json (${vectors.cases.length} cases).`);
}
