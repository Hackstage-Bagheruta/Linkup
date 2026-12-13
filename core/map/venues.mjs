/**
 * VENUE-HALO (923ef7dc): shared multi-venue selection model (Nibiru + Sala Halo + Beach Please).
 * Pure, zero-dependency reference for iOS (cleo-gemini) and Android (calin).
 *
 * Selection precedence:
 *  1. Manual switch (`manualVenueId`) when it matches a known venue in `venues.json` -> mode = 'manual'.
 *  2. Automatic by GPS (`gpsFix = { lat, lon }`): `pickVenueForFix` — the venue with the TIGHTEST
 *     `selection_bbox` [W, S, E, N] that contains `(lon, lat)` inclusively; an exact area tie goes to the
 *     earlier entry in `venues`. -> mode = 'auto_gps'.
 *  3. Fallback: `venuesDoc.default_venue_id` -> mode = 'default'.
 *
 * ONE RULE (REPORT-3VENUES `4a5e5911`, decided by the human lead): the venue pill and the report attribution
 * must never disagree, so `pickVenueForFix` is the only selection rule and
 * `core/reports/venue_bounds.mjs` `resolveVenueId` is defined in terms of it. The old rule — nearest
 * `venue.center` among the containing boxes — is GONE as a selection rule: it mislabels the inland edge of a
 * nested venue (`beach_please` is the Costinesti sand, entirely inside `nibiru`'s box, and its centroid sits
 * further from that inland edge than nibiru's centre does). `haversineMeters` stays exported as a plain
 * distance helper (the mobile ports expose the same function and their tests assert it); it is NOT a
 * selection rule and nothing here calls it to choose a venue.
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

/**
 * Area of a `selection_bbox` in square DEGREES. Comparison only (it orders nested admission boxes); it is not
 * a physical area and must never be displayed. A malformed box scores `Infinity` so it can never win.
 */
export function selectionBboxAreaDeg2(bbox) {
  if (!Array.isArray(bbox) || bbox.length !== 4) return Number.POSITIVE_INFINITY;
  const area = (bbox[2] - bbox[0]) * (bbox[3] - bbox[1]);
  return Number.isFinite(area) && area >= 0 ? area : Number.POSITIVE_INFINITY;
}

/**
 * THE venue-selection rule (REPORT-3VENUES `4a5e5911`): the venue whose `selection_bbox` contains
 * `(lat, lon)` and is the TIGHTEST (smallest `selectionBboxAreaDeg2`). A tighter box is a more specifically
 * located venue, so a beach nested in a resort wins over the resort. On an exact area tie the EARLIER entry
 * in `venues` wins (declared and tested, not an accident of `Array.prototype.find`). Returns `null` when the
 * fix is inside no venue.
 *
 * `core/reports/venue_bounds.mjs` `resolveVenueIdIn` delegates here, so the map pill and the report
 * attribution cannot drift apart.
 */
export function pickVenueForFix(venues, lat, lon) {
  let best = null;
  let bestArea = Number.POSITIVE_INFINITY;
  for (const venue of venues ?? []) {
    if (!inBbox(lon, lat, venue?.selection_bbox)) continue;
    const area = selectionBboxAreaDeg2(venue.selection_bbox);
    // Strict `<` keeps the earliest entry on an exact area tie.
    if (area < bestArea) {
      bestArea = area;
      best = venue;
    }
  }
  return best;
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

  // 2. Automatic selection by GPS: the tightest selection_bbox that contains (lon, lat)
  if (gpsFix && Number.isFinite(gpsFix.lat) && Number.isFinite(gpsFix.lon)) {
    const best = pickVenueForFix(venues, gpsFix.lat, gpsFix.lon);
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
