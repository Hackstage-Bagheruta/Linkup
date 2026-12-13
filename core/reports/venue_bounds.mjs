/**
 * VENUE_BOUNDS (task 850023c5): the venue bounds the report and meet-link paths accept a coordinate in.
 *
 * ONE truth: `fixtures/map/venues.json` (generated and validated by `tools/map/build_venues.py`). This module
 * derives the bounds from that file at import time, so there is no second copy to drift, and
 * `venue_bounds.test.mjs` pins the numbers per venue (lat/lon min/max, 1e-6) so an edit to the fixture, to the
 * roster of venues, or to the derivation fails the suite instead of silently changing what "inside the
 * festival" means.
 *
 * Field used: each venue's `selection_bbox` = [west, south, east, north] (inclusive), the same box the venue
 * picker uses for automatic selection (core/map/venues.mjs `selectVenue`). The tighter `bbox` is the rendered
 * map extent and is NOT an admission bound.
 *
 * Ports:
 *   - iOS: ios/LinkUp/Map/VenueBounds.swift reads the bundle copy of the same file
 *     (`project.yml` post-build copies fixtures/map/venues.json -> venues.json).
 *   - Android STILL HARDCODES this list in
 *     android/app/src/main/java/org/linkup/app/protocol/ReportProtocol.kt
 *     (`ReportConstants.VENUE_BOUNDS`, plus `MIN_LAT`/`MAX_LAT`/`MIN_LON`/`MAX_LON` and their `*_E6` twins)
 *     and android/app/src/main/java/org/linkup/app/ui/MeetLinkCodec.kt (`MIN_LAT`, `MAX_LAT`).
 *     The Android owner can delete those literals and read venues.json instead.
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

/** Repo-relative path of the single truth. */
export const VENUE_BOUNDS_SOURCE = 'fixtures/map/venues.json';

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');

/** Integer microdegrees, half away from zero — the same rule as REPORT-1 / MEET-1 `toMicro`. */
export function toMicroE6(deg) {
  if (!Number.isFinite(deg)) throw new RangeError(`non-finite coordinate: ${deg}`);
  const micro = Math.floor(Math.abs(deg) * 1e6 + 0.5);
  return deg < 0 ? -micro : micro;
}

/**
 * One venue's admission bounds. Degrees keep the fixture's exact values; the E6 twins are what the wire
 * (report / meet payloads) compares against.
 */
function boundsFromVenue(venue) {
  const bbox = venue?.selection_bbox;
  if (!Array.isArray(bbox) || bbox.length !== 4 || !bbox.every(Number.isFinite)) {
    throw new Error(`venue ${venue?.id ?? '?'} has no selection_bbox [west, south, east, north]`);
  }
  const [minLon, minLat, maxLon, maxLat] = bbox;
  if (minLat > maxLat || minLon > maxLon) {
    throw new Error(`venue ${venue.id} has an inverted selection_bbox`);
  }
  return Object.freeze({
    venueId: venue.id,
    name: venue.name,
    minLat,
    maxLat,
    minLon,
    maxLon,
    minLatE6: toMicroE6(minLat),
    maxLatE6: toMicroE6(maxLat),
    minLonE6: toMicroE6(minLon),
    maxLonE6: toMicroE6(maxLon),
  });
}

/** Builds the bounds list from an already-parsed venues document (pure; used by tests and generators). */
export function venueBoundsFromDoc(doc) {
  const venues = doc?.venues;
  if (!Array.isArray(venues) || venues.length === 0) {
    throw new Error('venues document must contain at least one venue');
  }
  return Object.freeze(venues.map(boundsFromVenue));
}

/** Builds the bounds list from a venues.json path. */
export function venueBoundsFromFile(file) {
  return venueBoundsFromDoc(JSON.parse(fs.readFileSync(file, 'utf8')));
}

function defaultDoc() {
  const doc = JSON.parse(fs.readFileSync(path.join(REPO_ROOT, VENUE_BOUNDS_SOURCE), 'utf8'));
  return {
    doc,
    bounds: venueBoundsFromDoc(doc),
  };
}

const defaults = defaultDoc();

/** Every venue's admission bounds, in `venues.json` order (Nibiru, Sala Halo). */
export const VENUE_BOUNDS = defaults.bounds;

/** The venue id `venues.json` declares as the fallback (`nibiru`). */
export const DEFAULT_VENUE_ID = defaults.doc.default_venue_id;

/** One venue's bounds, or `null` for an unknown id. */
export function venueBounds(venueId) {
  return VENUE_BOUNDS.find((b) => b.venueId === venueId) ?? null;
}

/** The fallback venue's bounds (`venues.json` `default_venue_id`). */
export function defaultVenueBounds() {
  return venueBounds(DEFAULT_VENUE_ID) ?? VENUE_BOUNDS[0];
}

/** True when `(latE6, lonE6)` is inside one venue's `selection_bbox` (inclusive). */
export function inAnyVenueBounds(latE6, lonE6) {
  return VENUE_BOUNDS.some(
    (b) => latE6 >= b.minLatE6 && latE6 <= b.maxLatE6 && lonE6 >= b.minLonE6 && lonE6 <= b.maxLonE6,
  );
}

/** Venue ids whose `selection_bbox` contains `(latE6, lonE6)`, in `venues.json` order. */
export function venueIdsInside(latE6, lonE6) {
  return VENUE_BOUNDS.filter(
    (b) => latE6 >= b.minLatE6 && latE6 <= b.maxLatE6 && lonE6 >= b.minLonE6 && lonE6 <= b.maxLonE6,
  ).map((b) => b.venueId);
}

/** True when `(latE6, lonE6)` is inside that one venue's `selection_bbox` (inclusive). */
export function inVenueBounds(latE6, lonE6, venueId) {
  const b = venueBounds(venueId);
  if (!b) return false;
  return latE6 >= b.minLatE6 && latE6 <= b.maxLatE6 && lonE6 >= b.minLonE6 && lonE6 <= b.maxLonE6;
}
