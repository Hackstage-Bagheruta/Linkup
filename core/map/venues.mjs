/**
 * VENUE-HALO (923ef7dc): shared multi-venue selection model (Nibiru + Sala Halo + Beach Please).
 * Pure, zero-dependency reference for iOS (cleo-gemini) and Android (calin).
 *
 * Selection precedence:
 *  1. Manual switch (`manualVenueId`) when it matches a known venue in `venues.json` -> mode = 'manual'.
 *  2. Automatic by GPS (`gpsFix = { lat, lon }`): find all venues whose `selection_bbox` [W, S, E, N]
 *     contains `(lon, lat)` inclusively, and pick the nearest by Haversine distance to `venue.center`
 *     (tie-break: earlier entry in `venues`). -> mode = 'auto_gps'.
 *  3. Fallback: `venuesDoc.default_venue_id` -> mode = 'default'.
 *
 * REPORT-3VENUES (`4a5e5911`) NOTE: `beach_please` (Costinești sand) nests entirely inside `nibiru`'s box, so
 * for a fix in both this picker answers with the nearest CENTRE, while the report path attributes it with the
 * TIGHTEST box (`core/reports/venue_bounds.mjs` `resolveVenueId`). They agree in the middle of the sand and on
 * the resort centre, and differ near the north-west corner of the beach box — `venue_bounds.test.mjs` pins that
 * exact point. The behaviour here is intentionally unchanged: this module stays pure and doc-agnostic, and the
 * divergence is documented rather than silently "fixed" on one side.
 */

const EARTH_RADIUS_M = 6371008.8;

export function haversineMeters(lat1, lon1, lat2, lon2) {
  const toRad = (d) => (d * Math.PI) / 180;
  const dLat = toRad(lat2 - lat1);
  const dLon = toRad(lon2 - lon1);
  const a =
    Math.sin(dLat / 2) ** 2 +
    Math.cos(toRad(lat1)) * Math.cos(toRad(lat2)) * Math.sin(dLon / 2) ** 2;
  return 2 * EARTH_RADIUS_M * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
}

export function inBbox(lon, lat, bbox) {
  if (!Array.isArray(bbox) || bbox.length !== 4) return false;
  const [west, south, east, north] = bbox;
  return lon >= west && lon <= east && lat >= south && lat <= north;
}

export function selectVenue(venuesDoc, { gpsFix = null, manualVenueId = null } = {}) {
  const venues = venuesDoc?.venues ?? [];
  if (!venues.length) {
    throw new Error('venuesDoc must contain at least one venue');
  }

  // 1. Explicit manual picker selection wins
  if (manualVenueId) {
    const manual = venues.find((v) => v.id === manualVenueId);
    if (manual) {
      return {
        venueId: manual.id,
        mode: 'manual',
        hasHeatmap: Boolean(manual.has_heatmap),
        stages: [...manual.stages],
      };
    }
  }

  // 2. Automatic selection by GPS: nearest venue whose selection_bbox contains (lon, lat)
  if (gpsFix && Number.isFinite(gpsFix.lat) && Number.isFinite(gpsFix.lon)) {
    let best = null;
    let bestDist = Infinity;
    for (const v of venues) {
      if (!inBbox(gpsFix.lon, gpsFix.lat, v.selection_bbox)) continue;
      const dist = haversineMeters(gpsFix.lat, gpsFix.lon, v.center[1], v.center[0]);
      if (dist < bestDist) {
        bestDist = dist;
        best = v;
      }
    }
    if (best) {
      return {
        venueId: best.id,
        mode: 'auto_gps',
        hasHeatmap: Boolean(best.has_heatmap),
        stages: [...best.stages],
      };
    }
  }

  // 3. Default fallback
  const fallback = venues.find((v) => v.id === venuesDoc.default_venue_id) ?? venues[0];
  return {
    venueId: fallback.id,
    mode: 'default',
    hasHeatmap: Boolean(fallback.has_heatmap),
    stages: [...fallback.stages],
  };
}
