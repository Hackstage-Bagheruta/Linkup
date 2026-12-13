#!/usr/bin/env python3
"""MAP-VENUE-OFFSET (task d0ee0db8): measure, in metres, where a phone fix sits relative to the drawn venue area.

WHY THIS EXISTS
---------------
Field report: "we are physically INSIDE the hackathon building but the app draws us slightly outside the venue
area." Three candidate mechanisms, and only one of them is testable from a coordinate:

  * the phone's GPS is wrong                       -> the fix is metres from where the person stands,
  * the drawing is wrong (centre / sketch polygon) -> the fix is right and the SHAPE is in the wrong place,
  * a datum or raster-tile offset                  -> every point moves together, so a point can never be
                                                      pushed out of a polygon drawn from the same numbers.

This tool answers the question with numbers: feed it ONE fix taken while standing at a known point (the entrance,
the middle of the room, your chair) and it prints the offset from the venue centre, whether the fix is inside the
drawn sketch, and by how many metres it misses it. That is the measurement the fixture cannot make about itself:
`fixtures/map/halo.geojson` is a SCHEMATIC rectangle, so "inside the building" and "inside the sketch" are
different questions and the tool is what tells them apart.

WHAT THIS TOOL DOES NOT DO
--------------------------
It does not move any coordinate. Correcting the centre or the polygon needs one real fix as input (or a traced
building footprint); guessing a new centre would replace a known-invented shape with an unknown-invented one.
Feed it a fix from the venue and the corrected value falls out of the arithmetic.

Usage:
    python3 tools/map/measure_venue_offset.py --lon 26.06284 --lat 44.47678
    python3 tools/map/measure_venue_offset.py --fix 44.47678,26.06284 --venue halo --json
    python3 tools/map/measure_venue_offset.py --lon 26.06284 --lat 44.47678 --at "main entrance"

Exit codes: 0 measured, 2 bad arguments or a venue/file that cannot be read.
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
VENUES_PATH = REPO_ROOT / "fixtures" / "map" / "venues.json"

# Metres per degree at the venue's latitude. The same series the rest of the map tooling uses: 1 deg of latitude
# is 111 132 m; 1 deg of longitude is 111 320 m * cos(lat). Good to ~1 cm over the tens of metres measured here,
# which is far below the GPS noise the number is meant to expose.
M_PER_DEG_LAT = 111_132.0
M_PER_DEG_LON_EQUATOR = 111_320.0


def metres_per_deg_lon(lat_deg: float) -> float:
    return M_PER_DEG_LON_EQUATOR * math.cos(math.radians(lat_deg))


def offset_metres(lon_a: float, lat_a: float, lon_b: float, lat_b: float) -> tuple[float, float, float, float]:
    """(east_m, north_m, distance_m, bearing_deg) FROM a TO b. Bearing is 0 = north, clockwise."""
    east = (lon_b - lon_a) * metres_per_deg_lon(lat_a)
    north = (lat_b - lat_a) * M_PER_DEG_LAT
    distance = math.hypot(east, north)
    bearing = (math.degrees(math.atan2(east, north)) + 360.0) % 360.0
    return east, north, distance, bearing


def point_in_ring(lon: float, lat: float, ring: list[list[float]]) -> bool:
    """Even-odd ray cast against a closed GeoJSON linear ring of [lon, lat] pairs.

    Deliberately the plain textbook algorithm: `core/heatmap/heatmap.mjs` uses the same rule for heat zones, and
    a venue area that disagreed with the zone attribution would be the very inconsistency this task is chasing.
    """
    inside = False
    count = len(ring)
    for i in range(count):
        x1, y1 = ring[i][0], ring[i][1]
        x2, y2 = ring[(i + 1) % count][0], ring[(i + 1) % count][1]
        if (y1 > lat) != (y2 > lat):
            x_cross = x1 + (lat - y1) * (x2 - x1) / (y2 - y1)
            if lon < x_cross:
                inside = not inside
    return inside


def distance_to_ring_metres(lon: float, lat: float, ring: list[list[float]]) -> float:
    """Shortest distance from a point to a polygon's boundary, in metres (local flat approximation)."""
    m_lon = metres_per_deg_lon(lat)
    best = math.inf
    count = len(ring)
    for i in range(count):
        ax, ay = ring[i][0], ring[i][1]
        bx, by = ring[(i + 1) % count][0], ring[(i + 1) % count][1]
        # Work in metres relative to the point, so the maths is a plain 2-D projection.
        axm, aym = (ax - lon) * m_lon, (ay - lat) * M_PER_DEG_LAT
        bxm, bym = (bx - lon) * m_lon, (by - lat) * M_PER_DEG_LAT
        dx, dy = bxm - axm, bym - aym
        seg2 = dx * dx + dy * dy
        t = 0.0 if seg2 == 0 else max(0.0, min(1.0, -(axm * dx + aym * dy) / seg2))
        px, py = axm + t * dx, aym + t * dy
        best = min(best, math.hypot(px, py))
    return best


def in_bbox(lon: float, lat: float, bbox: list[float]) -> bool:
    west, south, east, north = bbox
    return west <= lon <= east and south <= lat <= north


def sketch_ring(venue: dict) -> list[list[float]] | None:
    """The venue's drawn indoor floor: the first Polygon in its geojson whose kind is a drawn area/floor."""
    path = REPO_ROOT / "fixtures" / "map" / venue["geojson"]
    doc = json.loads(path.read_text(encoding="utf-8"))
    for feature in doc.get("features", []):
        geometry = feature.get("geometry") or {}
        if geometry.get("type") != "Polygon":
            continue
        kind = (feature.get("properties") or {}).get("kind")
        if kind in ("area", "floor"):
            return geometry["coordinates"][0]
    return None


def measure(lon: float, lat: float, venue_id: str | None) -> dict:
    venues_doc = json.loads(VENUES_PATH.read_text(encoding="utf-8"))
    venues = venues_doc.get("venues", [])
    venue = None
    if venue_id:
        venue = next((v for v in venues if v.get("id") == venue_id), None)
        if venue is None:
            raise SystemExit(f"unknown venue '{venue_id}'; known: {', '.join(v['id'] for v in venues)}")
    else:
        # Same rule as the app: the tightest selection_bbox that contains the fix (core/map/venues.mjs).
        containing = [v for v in venues if in_bbox(lon, lat, v.get("selection_bbox") or [])]
        if not containing:
            raise SystemExit(
                "this fix is inside NO venue's selection_bbox, so no venue would be selected for it; "
                "name one explicitly with --venue or check the coordinate"
            )
        venue = min(containing, key=lambda v: (v["selection_bbox"][2] - v["selection_bbox"][0])
                    * (v["selection_bbox"][3] - v["selection_bbox"][1]))

    centre_lon, centre_lat = venue["center"]
    east, north, distance, bearing = offset_metres(centre_lon, centre_lat, lon, lat)
    ring = sketch_ring(venue)
    inside_sketch = point_in_ring(lon, lat, ring) if ring else None
    miss = 0.0 if inside_sketch else (distance_to_ring_metres(lon, lat, ring) if ring else None)
    bbox = venue.get("bbox") or []
    return {
        "venue": venue["id"],
        "centre": [centre_lon, centre_lat],
        "fix": [lon, lat],
        "offset_east_m": east,
        "offset_north_m": north,
        "offset_distance_m": distance,
        "offset_bearing_deg": bearing,
        "inside_drawn_sketch": inside_sketch,
        "distance_outside_sketch_m": miss,
        "inside_rendered_bbox": in_bbox(lon, lat, bbox) if len(bbox) == 4 else None,
        "inside_admission_bbox": in_bbox(lon, lat, venue.get("selection_bbox") or []),
        "sketch_area_m2": (
            _ring_area_m2(ring) if ring else None
        ),
    }


def _ring_area_m2(ring: list[list[float]]) -> float:
    """Shoelace area in m^2, local flat approximation (same projection as the distances above)."""
    lat0 = sum(point[1] for point in ring) / len(ring)
    m_lon = metres_per_deg_lon(lat0)
    total = 0.0
    count = len(ring)
    for i in range(count):
        x1, y1 = ring[i][0] * m_lon, ring[i][1] * M_PER_DEG_LAT
        x2, y2 = ring[(i + 1) % count][0] * m_lon, ring[(i + 1) % count][1] * M_PER_DEG_LAT
        total += x1 * y2 - x2 * y1
    return abs(total) / 2.0


def render(result: dict, at: str | None) -> str:
    out = []
    where = f' (fix taken at: {at})' if at else ""
    out.append(f"venue {result['venue']}{where}")
    out.append(f"  centre            {result['centre'][1]:.6f}, {result['centre'][0]:.6f}   (lat, lon)")
    out.append(f"  fix               {result['fix'][1]:.6f}, {result['fix'][0]:.6f}")
    out.append(
        f"  offset            {result['offset_east_m']:+.1f} m east, {result['offset_north_m']:+.1f} m north"
        f"  =>  {result['offset_distance_m']:.1f} m at {result['offset_bearing_deg']:.0f} deg"
    )
    sketch = result["inside_drawn_sketch"]
    if sketch is None:
        out.append("  drawn sketch      none found in the venue geojson")
    elif sketch:
        out.append("  drawn sketch      INSIDE")
    else:
        out.append(
            f"  drawn sketch      OUTSIDE by {result['distance_outside_sketch_m']:.1f} m"
            f"   <- the reported symptom, if this fix was taken indoors"
        )
    out.append(f"  rendered bbox     {'inside' if result['inside_rendered_bbox'] else 'outside'}")
    out.append(
        f"  admission bbox    {'inside' if result['inside_admission_bbox'] else 'OUTSIDE'}"
        "   (selection_bbox: reports/zones/venue picker use this, not the sketch)"
    )
    if result.get("sketch_area_m2"):
        out.append(f"  sketch area       {result['sketch_area_m2']:.0f} m2")
    out.append("")
    if sketch and result["inside_admission_bbox"]:
        out.append("VERDICT: the fix is admitted (reports, zones, venue selection all accept it) and drawn inside")
        out.append("the venue sketch: nothing to correct from this fix.")
    elif result["inside_admission_bbox"]:
        out.append("VERDICT: the fix is ADMITTED but drawn OUTSIDE the sketch, which is the field report. The sketch")
        out.append("is schematic, so this is a drawing/data defect, not a GPS one. Two ways to correct it:")
        out.append(f"  * if you were standing at the venue centre when you took this fix, the corrected centre is")
        out.append(f"    ({result['fix'][0]:.6f}, {result['fix'][1]:.6f}) - send it to whoever owns the fixture;")
        out.append("  * otherwise take a second fix at a second known point and the centre is the midpoint.")
    else:
        out.append("VERDICT: the fix is outside even the admission box, so the phone's coordinate or the venue's")
        out.append("selection_bbox is wrong by hundreds of metres - not the sketch. Check the datum first.")
    return "\n".join(out)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Measure a phone fix against the drawn venue area, in metres.")
    parser.add_argument("--lon", type=float, help="longitude of the fix")
    parser.add_argument("--lat", type=float, help="latitude of the fix")
    parser.add_argument("--fix", help="alternative to --lon/--lat: 'lat,lon' as the app shows it")
    parser.add_argument("--venue", help="venue id (default: the tightest selection_bbox containing the fix)")
    parser.add_argument("--at", help="human label for where the fix was taken, e.g. 'main entrance'")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    args = parser.parse_args(argv)

    lon, lat = args.lon, args.lat
    if args.fix:
        parts = [p.strip() for p in args.fix.split(",")]
        if len(parts) != 2:
            parser.error("--fix wants 'lat,lon'")
        try:
            lat, lon = float(parts[0]), float(parts[1])
        except ValueError:
            parser.error("--fix wants two numbers: 'lat,lon'")
    if lon is None or lat is None:
        parser.error("give --lon and --lat (or --fix lat,lon)")
    if not (-180.0 <= lon <= 180.0 and -90.0 <= lat <= 90.0):
        parser.error("coordinate out of range")

    result = measure(lon, lat, args.venue)
    print(json.dumps(result, indent=1) if args.json else render(result, args.at))
    return 0


if __name__ == "__main__":
    sys.exit(main())
