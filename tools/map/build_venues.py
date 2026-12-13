#!/usr/bin/env python3
"""Deterministic builder & validator for multi-venue LinkUp maps (VENUE-HALO, 923ef7dc).

Generates and verifies:
  - fixtures/map/halo.geojson   (MAP-v1 FeatureCollection, schematic indoor hall layout)
  - fixtures/map/venues.json    (single-source-of-truth venue registry: Nibiru + Sala Halo)

Pure Python 3 stdlib, zero network calls, zero copyrighted plans.
When the human lead provides Sala Halo's exact GPS coordinates, update HALO_DEFAULT_CENTER
or run:
  python3 tools/map/build_venues.py --halo-center <lon>,<lat> --verified-location
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any

MAP_TOOLS_DIR = Path(__file__).resolve().parent
if str(MAP_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(MAP_TOOLS_DIR))

import build_map  # noqa: E402

REPO_ROOT = Path(__file__).resolve().parents[2]
NIBIRU_GEOJSON_PATH = REPO_ROOT / "fixtures" / "map" / "nibiru.geojson"
HALO_GEOJSON_PATH = REPO_ROOT / "fixtures" / "map" / "halo.geojson"
VENUES_JSON_PATH = REPO_ROOT / "fixtures" / "map" / "venues.json"
HEAT_ZONES_PATH = REPO_ROOT / "fixtures" / "map" / "heat_zones.json"

# HALO Events Center inside the ROMEXPO grounds (Bd. Marasti 65-67, car access Entrance C, Bd. Expozitiei).
# Coordinates from the venue's public listings (bcc.dnsc.ro/venue map link and the mindtrip.ai venue page,
# both 44.4767981, 26.0628432). The earlier placeholder (26.069, 44.4752) sat ~0.5 km ESE of the hall, so a
# phone standing inside Sala Halo was drawn far from the layout (field report 2026-12-13). The indoor layout
# stays schematic (is_placeholder_location stays true); the 500 m selection margin absorbs indoor GPS error.
HALO_DEFAULT_CENTER: tuple[float, float] = (26.062843, 44.476798)  # (lon, lat)
HALO_DEFAULT_ZOOM = 19.0
HALO_SELECTION_MARGIN_M = 500.0
NIBIRU_SELECTION_BBOX = [28.610000, 43.945000, 28.665000, 43.985000]  # [W, S, E, N] (MEET-1/LOW-6 bounds)
COORD_DECIMALS = 6
MAX_GEOJSON_BYTES = 300 * 1024

# MARK: - Beach Please (REPORT-3VENUES, task 4a5e5911)
#
# The third venue is Costinesti's "Beach Please", which is the beach frontage of the same resort the
# Nibiru festival sits on. Its footprint is derived ONLY from our own ODbL copy of OpenStreetMap
# (tools/map/osm_export.json) - never from the official festival map, and with no Beach Please branding:
#
#   way/1366545872  name=Nibiru, alt_name=Beach Please, amenity=events_venue, landuse=commercial
#                   The resort parcel. It carries BOTH names, so OSM has no separate Beach Please polygon:
#                   this is the map document both venues render (venues.json `geojson`).
#   way/32534053    natural=beach, surface=sand
#                   The sand the resort fronts onto, immediately south-east of the parcel (the
#                   "General Access Faleza" gate on the parcel's SE corner opens onto it).
#   way/1300278469  name=Beach Please Camping, tourism=camp_site
#                   Deliberately NOT part of the admitted extent: its bbox reaches the festival stages and
#                   would steal Main/Garden Stage attribution. Reports there are still accepted through
#                   Nibiru's selection_bbox, which covers the whole resort.
#
# selection_bbox = the sand polygon's own bbox, padded by BEACH_PLEASE_SELECTION_MARGIN_M (about a
# 40 s walk from the sand up to the beach bar) so that a fix at the water line is not lost to 10 m of
# GPS noise. The padding is bounded by a hard rule, enforced in validate_halo_and_venues: the result must
# stay off every Nibiru `kind=stage` footprint, so a fix at the Main/Garden Stage keeps resolving to
# Nibiru. See docs/MAP_SOURCES.md section 3.3.
OSM_EXPORT_PATH = REPO_ROOT / "tools" / "map" / "osm_export.json"
BEACH_PLEASE_EVENTS_VENUE_WAY = 1366545872  # shared parcel (documentation + guard only, not an extent)
BEACH_PLEASE_SAND_WAY = 32534053
BEACH_PLEASE_SELECTION_MARGIN_M = 50.0
BEACH_PLEASE_DEFAULT_ZOOM = 17.5
BEACH_PLEASE_STAGES_SOURCE = "nibiru.geojson (same parcel: the stages stand on the shared grounds)"


def meters_per_degree(lat_deg: float) -> tuple[float, float]:
    lat_rad = math.radians(lat_deg)
    m_lat = 111132.92 - 559.82 * math.cos(2.0 * lat_rad) + 1.175 * math.cos(4.0 * lat_rad)
    m_lon = 111412.84 * math.cos(lat_rad) - 93.5 * math.cos(3.0 * lat_rad)
    return m_lon, m_lat


def offset_ll(center_lon: float, center_lat: float, dx_m: float, dy_m: float) -> list[float]:
    m_lon, m_lat = meters_per_degree(center_lat)
    return [
        round(center_lon + dx_m / m_lon, COORD_DECIMALS),
        round(center_lat + dy_m / m_lat, COORD_DECIMALS),
    ]


def rect_polygon(center_lon: float, center_lat: float, x0: float, y0: float, x1: float, y1: float) -> list[list[list[float]]]:
    p_sw = offset_ll(center_lon, center_lat, x0, y0)
    p_se = offset_ll(center_lon, center_lat, x1, y0)
    p_ne = offset_ll(center_lon, center_lat, x1, y1)
    p_nw = offset_ll(center_lon, center_lat, x0, y1)
    return [[p_sw, p_se, p_ne, p_nw, p_sw]]


def compute_geojson_bbox(doc: dict[str, Any]) -> list[float]:
    lons: list[float] = []
    lats: list[float] = []

    def walk(coords: Any) -> None:
        if not coords:
            return
        if isinstance(coords[0], (int, float)):
            lons.append(float(coords[0]))
            lats.append(float(coords[1]))
        else:
            for item in coords:
                walk(item)

    for feat in doc.get("features", []):
        walk((feat.get("geometry") or {}).get("coordinates", []))

    return [
        round(min(lons), COORD_DECIMALS),
        round(min(lats), COORD_DECIMALS),
        round(max(lons), COORD_DECIMALS),
        round(max(lats), COORD_DECIMALS),
    ]


def expand_bbox(bbox: list[float], margin_m: float) -> list[float]:
    west, south, east, north = bbox
    m_lon, m_lat = meters_per_degree((south + north) / 2.0)
    return [
        round(west - margin_m / m_lon, COORD_DECIMALS),
        round(south - margin_m / m_lat, COORD_DECIMALS),
        round(east + margin_m / m_lon, COORD_DECIMALS),
        round(north + margin_m / m_lat, COORD_DECIMALS),
    ]


def osm_way_ring(osm_doc: dict[str, Any], way_id: int) -> list[list[float]]:
    """The closed ring of one OSM way from our own export, as [[lon, lat], ...].

    Raises instead of guessing: a missing way, or a way that references a node outside the export,
    must stop the build rather than silently shrink a venue's admitted extent.
    """
    nodes = {e["id"]: (e["lat"], e["lon"]) for e in osm_doc.get("elements", []) if e.get("type") == "node"}
    ways = {e["id"]: e for e in osm_doc.get("elements", []) if e.get("type") == "way"}
    way = ways.get(way_id)
    if way is None:
        raise ValueError(f"OSM way/{way_id} is missing from {OSM_EXPORT_PATH.name}")
    ring: list[list[float]] = []
    for node_id in way.get("nodes") or []:
        if node_id not in nodes:
            raise ValueError(f"OSM way/{way_id} references node/{node_id}, which is not in the export")
        lat, lon = nodes[node_id]
        ring.append([round(float(lon), 7), round(float(lat), 7)])
    if len(ring) < 4 or ring[0] != ring[-1]:
        raise ValueError(f"OSM way/{way_id} is not a closed ring ({len(ring)} points)")
    return ring


def ring_bbox(ring: list[list[float]]) -> list[float]:
    lons = [p[0] for p in ring]
    lats = [p[1] for p in ring]
    return [
        round(min(lons), COORD_DECIMALS),
        round(min(lats), COORD_DECIMALS),
        round(max(lons), COORD_DECIMALS),
        round(max(lats), COORD_DECIMALS),
    ]


def ring_area_centroid(ring: list[list[float]]) -> list[float]:
    """Area-weighted centroid (shoelace) of a closed ring, as [lon, lat]."""
    twice_area = 0.0
    cx = 0.0
    cy = 0.0
    for (x0, y0), (x1, y1) in zip(ring, ring[1:]):
        cross = x0 * y1 - x1 * y0
        twice_area += cross
        cx += (x0 + x1) * cross
        cy += (y0 + y1) * cross
    if abs(twice_area) < 1e-18:
        raise ValueError("degenerate ring: no area, so no centroid")
    return [round(cx / (3.0 * twice_area), COORD_DECIMALS), round(cy / (3.0 * twice_area), COORD_DECIMALS)]


def build_beach_please_venue(osm_doc: dict[str, Any], stage_names: list[str]) -> dict[str, Any]:
    """Derive the Costinesti "Beach Please" venue from our own OSM copy (see the MARK block above)."""
    sand = osm_way_ring(osm_doc, BEACH_PLEASE_SAND_WAY)
    # The shared parcel is read too, so its absence fails the build: it is the map document this venue renders.
    osm_way_ring(osm_doc, BEACH_PLEASE_EVENTS_VENUE_WAY)
    sand_bbox = ring_bbox(sand)
    center = ring_area_centroid(sand)
    selection = expand_bbox(sand_bbox, BEACH_PLEASE_SELECTION_MARGIN_M)
    if not (selection[0] <= center[0] <= selection[2] and selection[1] <= center[1] <= selection[3]):
        raise ValueError("beach_please center fell outside its own selection_bbox")
    return {
        "id": "beach_please",
        "name": "Beach Please",
        "display_name": "BEACH PLEASE (Costinesti, Constanta)",
        # The sand fronts the Nibiru/Beach Please parcel (way/1366545872, alt_name=Beach Please) and that
        # parcel is nibiru.geojson, so both venues render the same ODbL document. No separate layout is
        # invented here: see docs/MAP_SOURCES.md.
        "geojson": "nibiru.geojson",
        "center": center,
        "default_zoom": BEACH_PLEASE_DEFAULT_ZOOM,
        "bearing_deg": 0,
        "bbox": sand_bbox,
        "selection_bbox": selection,
        "stages": list(stage_names),
        "has_heatmap": False,
        "heat_zones": None,
        "is_placeholder_location": False,
        "osm_source_ways": [f"way/{BEACH_PLEASE_SAND_WAY}", f"way/{BEACH_PLEASE_EVENTS_VENUE_WAY}"],
        "derived_note": (
            "selection_bbox = sand polygon bbox + "
            f"{BEACH_PLEASE_SELECTION_MARGIN_M:.0f} m; stages from {BEACH_PLEASE_STAGES_SOURCE}"
        ),
    }


def build_halo_geojson(
    center_lon: float = HALO_DEFAULT_CENTER[0],
    center_lat: float = HALO_DEFAULT_CENTER[1],
    is_placeholder: bool = True,
) -> dict[str, Any]:
    """Build a 60 m x 40 m schematic 3D indoor hall MAP-v1 document for Sala Halo."""
    pt = lambda dx, dy: offset_ll(center_lon, center_lat, dx, dy)
    box = lambda x0, y0, x1, y1: rect_polygon(center_lon, center_lat, x0, y0, x1, y1)

    features: list[dict[str, Any]] = [
        # Hall footprint (60 m wide x 40 m deep)
        {
            "type": "Feature",
            "id": "halo-floor",
            "properties": {
                "id": "halo-floor",
                "kind": "area",
                "name": "Sala Halo",
                "height_m": 0.2,
            },
            "geometry": {"type": "Polygon", "coordinates": box(-30, -20, 30, 20)},
        },
        # Perimeter walls
        {
            "type": "Feature",
            "id": "halo-walls",
            "properties": {
                "id": "halo-walls",
                "kind": "fence",
                "name": "Hall Perimeter",
                "height_m": 0,
            },
            "geometry": {
                "type": "LineString",
                "coordinates": [pt(-30, -20), pt(30, -20), pt(30, 20), pt(-30, 20), pt(-30, -20)],
            },
        },
        # Main central aisle (Entrance south -> Main Stage north)
        {
            "type": "Feature",
            "id": "halo-aisle-main",
            "properties": {
                "id": "halo-aisle-main",
                "kind": "path",
                "name": "Central Aisle",
                "height_m": 0,
            },
            "geometry": {
                "type": "LineString",
                "coordinates": [pt(0, -20), pt(0, 10)],
            },
        },
        # Cross aisle (Bar west -> Chill Lounge / Exit east)
        {
            "type": "Feature",
            "id": "halo-aisle-cross",
            "properties": {
                "id": "halo-aisle-cross",
                "kind": "path",
                "name": "Cross Walkway",
                "height_m": 0,
            },
            "geometry": {
                "type": "LineString",
                "coordinates": [pt(-26, -4), pt(28, -4)],
            },
        },
        # 3D Structures (Stages, Bar, Food, Team Tables, Lounge)
        {
            "type": "Feature",
            "id": "stage-halo-main",
            "properties": {
                "id": "stage-halo-main",
                "kind": "stage",
                "name": "Main Stage",
                "stage": "Main Stage",
                "height_m": 6.0,
            },
            "geometry": {"type": "Polygon", "coordinates": box(-11, 11, 11, 18)},
        },
        {
            "type": "Feature",
            "id": "bar-halo",
            "properties": {
                "id": "bar-halo",
                "kind": "bar",
                "name": "Halo Bar",
                "height_m": 3.0,
            },
            "geometry": {"type": "Polygon", "coordinates": box(-27, -1, -18, 9)},
        },
        {
            "type": "Feature",
            "id": "food-halo",
            "properties": {
                "id": "food-halo",
                "kind": "food",
                "name": "Snacks & Coffee",
                "height_m": 2.5,
            },
            "geometry": {"type": "Polygon", "coordinates": box(-27, -15, -18, -7)},
        },
        {
            "type": "Feature",
            "id": "tent-halo-tables-west",
            "properties": {
                "id": "tent-halo-tables-west",
                "kind": "tent",
                "name": "Team Tables West",
                "height_m": 2.0,
            },
            "geometry": {"type": "Polygon", "coordinates": box(-13, -1, -3, 8)},
        },
        {
            "type": "Feature",
            "id": "tent-halo-tables-east",
            "properties": {
                "id": "tent-halo-tables-east",
                "kind": "tent",
                "name": "Team Tables East",
                "height_m": 2.0,
            },
            "geometry": {"type": "Polygon", "coordinates": box(3, -1, 13, 8)},
        },
        {
            "type": "Feature",
            "id": "tent-halo-lounge",
            "properties": {
                "id": "tent-halo-lounge",
                "kind": "tent",
                "name": "Chill Lounge",
                "height_m": 2.5,
            },
            "geometry": {"type": "Polygon", "coordinates": box(17, -1, 27, 9)},
        },
        # Point POIs (Entrance, Exit, Info/Registration, WC, Medical, Water, Charging)
        {
            "type": "Feature",
            "id": "entrance-halo-main",
            "properties": {
                "id": "entrance-halo-main",
                "kind": "entrance",
                "name": "Main Entrance",
                "height_m": 0,
            },
            "geometry": {"type": "Point", "coordinates": pt(0, -19)},
        },
        {
            "type": "Feature",
            "id": "info-halo-registration",
            "properties": {
                "id": "info-halo-registration",
                "kind": "info",
                "name": "Info & Registration",
                "height_m": 2.5,
            },
            "geometry": {"type": "Point", "coordinates": pt(8, -14)},
        },
        {
            "type": "Feature",
            "id": "wc-halo",
            "properties": {
                "id": "wc-halo",
                "kind": "wc",
                "name": "Restrooms (WC)",
                "height_m": 2.5,
            },
            "geometry": {"type": "Point", "coordinates": pt(22, -14)},
        },
        {
            "type": "Feature",
            "id": "exit-halo-emergency",
            "properties": {
                "id": "exit-halo-emergency",
                "kind": "exit",
                "name": "Emergency Exit",
                "height_m": 0,
            },
            "geometry": {"type": "Point", "coordinates": pt(29, -4)},
        },
        {
            "type": "Feature",
            "id": "medical-halo",
            "properties": {
                "id": "medical-halo",
                "kind": "medical",
                "name": "First Aid",
                "height_m": 2.5,
            },
            "geometry": {"type": "Point", "coordinates": pt(-10, -14)},
        },
        {
            "type": "Feature",
            "id": "water-halo",
            "properties": {
                "id": "water-halo",
                "kind": "water",
                "name": "Water Station",
                "height_m": 0,
            },
            "geometry": {"type": "Point", "coordinates": pt(-16, 12)},
        },
        {
            "type": "Feature",
            "id": "charging-halo",
            "properties": {
                "id": "charging-halo",
                "kind": "charging",
                "name": "Charging Hub",
                "height_m": 2.5,
            },
            "geometry": {"type": "Point", "coordinates": pt(16, 12)},
        },
    ]

    return {
        "type": "FeatureCollection",
        "metadata": {
            "map_v": 1,
            "venue": "Sala Halo",
            "layout": "approximate" if is_placeholder else "verified",
            "center": [round(center_lon, COORD_DECIMALS), round(center_lat, COORD_DECIMALS)],
            "bearing_deg": 0,
            "default_zoom": HALO_DEFAULT_ZOOM,
            "attribution": "Schematic venue layout · LinkUp team (© OpenStreetMap contributors)",
            "generated_from": "tools/map/build_venues.py (VENUE-HALO 923ef7dc)",
        },
        "features": features,
    }


def extract_stage_names(doc: dict[str, Any]) -> list[str]:
    names: list[str] = []
    for feat in doc.get("features", []):
        props = feat.get("properties") or {}
        if props.get("kind") == "stage":
            name = props.get("stage") or props.get("name")
            if isinstance(name, str) and name and name not in names:
                names.append(name)
    return names


def build_venues_doc(
    nibiru_doc: dict[str, Any],
    halo_doc: dict[str, Any],
    halo_placeholder: bool = True,
    osm_doc: dict[str, Any] | None = None,
) -> dict[str, Any]:
    nibiru_meta = nibiru_doc["metadata"]
    halo_meta = halo_doc["metadata"]
    nibiru_bbox = compute_geojson_bbox(nibiru_doc)
    halo_bbox = compute_geojson_bbox(halo_doc)
    stage_names = extract_stage_names(nibiru_doc)
    if osm_doc is None:
        osm_doc = json.loads(OSM_EXPORT_PATH.read_text(encoding="utf-8"))
    beach_please = build_beach_please_venue(osm_doc, stage_names)

    return {
        "venues_v": 1,
        "default_venue_id": "nibiru",
        "venues": [
            {
                "id": "nibiru",
                "name": "Nibiru",
                "display_name": nibiru_meta["venue"],
                "geojson": "nibiru.geojson",
                "center": list(nibiru_meta["center"]),
                "default_zoom": nibiru_meta["default_zoom"],
                "bearing_deg": nibiru_meta["bearing_deg"],
                "bbox": nibiru_bbox,
                "selection_bbox": list(NIBIRU_SELECTION_BBOX),
                "stages": stage_names,
                "has_heatmap": True,
                "heat_zones": "heat_zones.json",
                "is_placeholder_location": False,
            },
            {
                "id": "halo",
                "name": "Sala Halo",
                "display_name": halo_meta["venue"],
                "geojson": "halo.geojson",
                "center": list(halo_meta["center"]),
                "default_zoom": halo_meta["default_zoom"],
                "bearing_deg": halo_meta["bearing_deg"],
                "bbox": halo_bbox,
                "selection_bbox": expand_bbox(halo_bbox, HALO_SELECTION_MARGIN_M),
                "stages": extract_stage_names(halo_doc),
                "has_heatmap": False,
                "heat_zones": None,
                "is_placeholder_location": halo_placeholder,
            },
            beach_please,
        ],
    }


def validate_halo_and_venues(
    halo_doc: dict[str, Any],
    venues_doc: dict[str, Any],
    nibiru_doc: dict[str, Any] | None = None,
) -> list[str]:
    errors: list[str] = []

    # 1. Validate halo.geojson with MAP-v1 structural rules (valid kinds, closed rings, unique IDs, attribution, <= 300 KB)
    halo_stage_names = extract_stage_names(halo_doc)
    errors.extend(build_map.validate_map_v1(halo_doc, halo_stage_names))

    raw_halo = json.dumps(halo_doc, indent=2) + "\n"
    if len(raw_halo.encode("utf-8")) > MAX_GEOJSON_BYTES:
        errors.append("halo.geojson exceeds 300 KB budget")
    if "http://" in raw_halo or "https://" in raw_halo:
        errors.append("halo.geojson must not contain http:// or https:// URLs")

    # Required example POIs from 923ef7dc spec
    kinds_present = {(f.get("properties") or {}).get("kind") for f in halo_doc.get("features", [])}
    required_kinds = {"area", "stage", "bar", "entrance", "wc", "info", "exit"}
    missing = sorted(required_kinds - kinds_present)
    if missing:
        errors.append(f"halo.geojson missing required POI kinds: {missing}")

    # 2. Validate venues.json contract
    raw_venues = json.dumps(venues_doc, indent=2) + "\n"
    if "http://" in raw_venues or "https://" in raw_venues:
        errors.append("venues.json must not contain http:// or https:// URLs")
    if venues_doc.get("venues_v") != 1:
        errors.append(f"venues_v must be 1, got {venues_doc.get('venues_v')}")
    venues = venues_doc.get("venues")
    if not isinstance(venues, list) or len(venues) < 2:
        errors.append("venues must list at least Nibiru and Sala Halo")
        return errors

    ids = [v.get("id") for v in venues]
    if len(set(ids)) != len(ids):
        errors.append(f"duplicate venue ids: {ids}")
    if venues_doc.get("default_venue_id") not in ids:
        errors.append("default_venue_id must match an entry in venues")
    if "nibiru" not in ids or "halo" not in ids:
        errors.append("venues must contain both 'nibiru' and 'halo'")
    if "beach_please" not in ids:
        errors.append("venues must contain 'beach_please' (REPORT-3VENUES, task 4a5e5911)")

    for v in venues:
        vid = v.get("id")
        bbox = v.get("bbox")
        sbbox = v.get("selection_bbox")
        center = v.get("center")
        if not (isinstance(center, list) and len(center) == 2):
            errors.append(f"venue {vid}: center must be [lon, lat]")
        for lbl, box in (("bbox", bbox), ("selection_bbox", sbbox)):
            if not (isinstance(box, list) and len(box) == 4 and box[0] < box[2] and box[1] < box[3]):
                errors.append(f"venue {vid}: invalid {lbl} {box!r}")
        if not (isinstance(v.get("stages"), list) and len(v["stages"]) >= 1):
            errors.append(f"venue {vid}: stages must be non-empty list")
        if vid == "halo" and v.get("has_heatmap") is not False:
            errors.append("venue halo must have has_heatmap == false")
        if vid == "nibiru" and v.get("has_heatmap") is not True:
            errors.append("venue nibiru must have has_heatmap == true")

    errors.extend(validate_beach_please_overlap(venues_doc, nibiru_doc))

    return errors


def validate_beach_please_overlap(
    venues_doc: dict[str, Any],
    nibiru_doc: dict[str, Any] | None,
) -> list[str]:
    """The three machine-checked facts behind the Beach Please / Nibiru tie-break (REPORT-3VENUES).

    1. beach_please's selection_bbox is STRICTLY inside nibiru's: every Beach Please fix is also a Nibiru
       fix, so admission (`inBounds`) never needs a priority order. This overlap is intentional and is
       pinned in core/reports/venue_bounds.test.mjs, not left to the fixture's row order.
    2. beach_please's selection_bbox keeps OFF every Nibiru `kind=stage` footprint, so a fix at the
       Main/Garden Stage still resolves to `nibiru` and only the sand resolves to `beach_please`.
    3. beach_please owns its own center (a fix at the center resolves to beach_please).
    """
    errors: list[str] = []
    by_id = {v.get("id"): v for v in venues_doc.get("venues", [])}
    beach = by_id.get("beach_please")
    nibiru = by_id.get("nibiru")
    if beach is None or nibiru is None:
        return errors  # reported by the caller's id checks
    outer = nibiru.get("selection_bbox")
    inner = beach.get("selection_bbox")
    if not (isinstance(outer, list) and len(outer) == 4 and isinstance(inner, list) and len(inner) == 4):
        return errors  # reported by the per-venue bbox checks

    # 1. Nested, not merely overlapping: beach_please adds no territory that Nibiru did not already admit.
    if not (outer[0] <= inner[0] and outer[1] <= inner[1] and inner[2] <= outer[2] and inner[3] <= outer[3]):
        errors.append(
            "beach_please selection_bbox must stay inside nibiru's selection_bbox "
            f"(beach_please {inner!r} vs nibiru {outer!r})"
        )

    # 2. No stage footprint may fall inside the beach box (P2.11: attribution stays Nibiru at the stages).
    if nibiru_doc is not None:
        for feature in nibiru_doc.get("features", []):
            props = feature.get("properties") or {}
            if props.get("kind") != "stage":
                continue
            for lon, lat in _iter_lonlat((feature.get("geometry") or {}).get("coordinates", [])):
                if inner[0] <= lon <= inner[2] and inner[1] <= lat <= inner[3]:
                    errors.append(
                        f"beach_please selection_bbox {inner!r} contains stage "
                        f"{props.get('name') or props.get('id')} point ({lon}, {lat}); "
                        "the beach box must not reach the festival stages"
                    )
                    break

    # 3. The center is inside its own box (a fix at the center must resolve to this venue).
    center = beach.get("center")
    if isinstance(center, list) and len(center) == 2:
        lon, lat = center
        if not (inner[0] <= lon <= inner[2] and inner[1] <= lat <= inner[3]):
            errors.append(f"beach_please center {center!r} is outside its selection_bbox {inner!r}")

    return errors


def _iter_lonlat(coords: Any):
    """Yields every (lon, lat) pair of a GeoJSON coordinates tree."""
    if not coords:
        return
    if isinstance(coords[0], (int, float)):
        yield float(coords[0]), float(coords[1])
        return
    for item in coords:
        yield from _iter_lonlat(item)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Build or check LinkUp multi-venue fixtures (VENUE-HALO).")
    parser.add_argument("--check", action="store_true", help="Verify committed halo.geojson and venues.json match deterministically")
    parser.add_argument("--halo-center", default=None, help="Override Sala Halo center as 'lon,lat' (default placeholder)")
    parser.add_argument("--verified-location", action="store_true", help="Mark Halo coordinates as verified (is_placeholder_location=false)")
    args = parser.parse_args(argv)

    center_lon, center_lat = HALO_DEFAULT_CENTER
    is_placeholder = not args.verified_location
    if args.halo_center:
        parts = [p.strip() for p in args.halo_center.split(",")]
        if len(parts) != 2:
            print("FAIL: --halo-center must be 'lon,lat'", file=sys.stderr)
            return 1
        center_lon, center_lat = float(parts[0]), float(parts[1])

    nibiru_doc = json.loads(NIBIRU_GEOJSON_PATH.read_text(encoding="utf-8"))
    halo_doc = build_halo_geojson(center_lon=center_lon, center_lat=center_lat, is_placeholder=is_placeholder)
    venues_doc = build_venues_doc(nibiru_doc, halo_doc, halo_placeholder=is_placeholder)

    errors = validate_halo_and_venues(halo_doc, venues_doc, nibiru_doc)
    if errors:
        for e in errors:
            print(f"FAIL: {e}", file=sys.stderr)
        return 1

    rendered_halo = json.dumps(halo_doc, indent=2, ensure_ascii=False) + "\n"
    rendered_venues = json.dumps(venues_doc, indent=2, ensure_ascii=False) + "\n"

    if args.check:
        for path, expected in ((HALO_GEOJSON_PATH, rendered_halo), (VENUES_JSON_PATH, rendered_venues)):
            if not path.is_file():
                print(f"FAIL: missing {path}", file=sys.stderr)
                return 1
            if path.read_text(encoding="utf-8") != expected:
                print(f"FAIL: {path} is out of date. Run: python3 tools/map/build_venues.py", file=sys.stderr)
                return 1
        print(
            f"OK: halo.geojson ({len(halo_doc['features'])} features, {len(rendered_halo.encode())} B) "
            f"& venues.json ({len(venues_doc['venues'])} venues) valid and deterministic."
        )
        return 0

    HALO_GEOJSON_PATH.write_text(rendered_halo, encoding="utf-8")
    VENUES_JSON_PATH.write_text(rendered_venues, encoding="utf-8")
    print(f"Wrote {HALO_GEOJSON_PATH.relative_to(REPO_ROOT)} and {VENUES_JSON_PATH.relative_to(REPO_ROOT)}.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
