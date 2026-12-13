#!/usr/bin/env python3
"""POI-1: build the invented 3D POI layer (polygons + heights) for fixtures/map/nibiru.geojson.

WHAT THIS IS
------------
`tools/map/poi_plan.json` says *what* POIs should exist (id, kind, name, height) and *where*, as
metres east/north of a frame origin. This script turns that data into the MAP-v1 correction features
that `tools/map/build_map.py` merges into `fixtures/map/nibiru.geojson`, and refuses to write anything
that breaks the geometry rules below.

It exists so the shapes are DATA (a fixture + a rule), never a hard-coded drawing in an app or in a
hand-edited GeoJSON: change the plan or the seed and the whole layer is regenerated deterministically.

NO EXTERNAL ASSETS (hard rule, task 1c868f8c)
---------------------------------------------
Nothing here reads, downloads, traces or derives from a NIBIRU or Beach Please! map, poster, photo,
site page, social post or coordinate. The only inputs are two files already in this repo:
  * fixtures/map/venues.json               - venue bbox/centre + the beach_please-inside-Nibiru relation,
  * fixtures/map/nibiru.geojson            - the drawn venue area we already ship (frame for the layout).
Every position and size produced here is invented and is marked `assumed: true` with a machine-readable
`assumed_fields` list in the generated fixture. See docs/MAP-POI-SHAPES.md for the one table listing them.

GEOMETRY RULES ENFORCED HERE (a failure means nothing is written)
-----------------------------------------------------------------
G1 every rectangle lies inside its frame polygon/box (corners, edge midpoints and centre tested);
G2 no extruded footprint overlaps another extruded footprint in the same frame (>= MIN_GAP_M apart);
G3 every height is inside the documented band for its kind (plan.height_rules);
G4 every feature id is unique and every `stage` value comes from fixtures/widget-seed.json;
G5 MAP-v1 geometry type per kind (Polygon where the contract wants a footprint, Point for entrance/
   exit/water);
G6 output is deterministic: same plan + same seed => byte-identical file (that is what --check asserts).

RE-ANCHORING WITH ONE REAL FIX (`--center-override`)
----------------------------------------------------
Anchors are metres from a frame origin, so a measured correction moves the whole layer coherently
instead of invalidating it. `tools/map/measure_venue_offset.py --fix <lat,lon> --venue halo` (or any
venue) prints the offset from the stored centre; feed that corrected centre here and every shape keeps
its invented relative arrangement around the new origin:

    python3 tools/map/build_poi_shapes.py --write --center-override 28.642998,43.964269

Usage:
    python3 tools/map/build_poi_shapes.py            # same as --write
    python3 tools/map/build_poi_shapes.py --check    # regenerate, compare to the committed file, validate
    python3 tools/map/build_poi_shapes.py --table    # human-readable table of the generated layer
    python3 tools/map/build_poi_shapes.py --json     # machine-readable summary of the generated layer

Exit codes: 0 ok, 1 validation/determinism failure, 2 unreadable input or bad arguments.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

sys.path.insert(0, str(Path(__file__).resolve().parent))
import measure_venue_offset  # noqa: E402  (reused for the frame-margin check, not re-derived)

REPO_ROOT = Path(__file__).resolve().parents[2]
PLAN_PATH = REPO_ROOT / "tools" / "map" / "poi_plan.json"
CORRECTIONS_PATH = REPO_ROOT / "tools" / "map" / "corrections.geojson"
VENUES_PATH = REPO_ROOT / "fixtures" / "map" / "venues.json"
NIBIRU_GEOJSON_PATH = REPO_ROOT / "fixtures" / "map" / "nibiru.geojson"
WIDGET_SEED_PATH = REPO_ROOT / "fixtures" / "widget-seed.json"

# Same projection series the rest of tools/map uses (measure_venue_offset.py, build_venues.py).
M_PER_DEG_LAT = 111_132.0
M_PER_DEG_LON_EQUATOR = 111_320.0

COORD_DECIMALS = 6
MIN_GAP_M = 10.0            # G2: extruded footprints must not come closer than this
INSIDE_SAMPLES_PER_EDGE = 6  # G1: how finely each rectangle edge is sampled
PLAN_REF_PREFIX = "tools/map/poi_plan.json#"

# Kinds this generator owns in corrections.geojson. A pre-existing `op: add` feature with one of these
# kinds is treated as a legacy hand-drawn POI and replaced by the generated layer; `replace`/`delete`
# housekeeping ops and any other kind (e.g. `fence`) are left untouched.
MANAGED_KINDS = {"stage", "tent", "bar", "food", "wc", "medical", "info", "charging", "exit", "water", "area"}

# MAP-v1 geometry contract (mirrors build_map.ALLOWED_GEOM_BY_KIND for the kinds used here).
POINT_KINDS = {"entrance", "exit", "water"}


# --------------------------------------------------------------------------------------- projections
def metres_per_deg_lon(lat_deg: float) -> float:
    return M_PER_DEG_LON_EQUATOR * math.cos(math.radians(lat_deg))


class Frame:
    """A local east/north frame anchored at a lon/lat origin taken from repo data."""

    def __init__(self, name: str, origin_lon: float, origin_lat: float, source: str) -> None:
        self.name = name
        self.origin_lon = origin_lon
        self.origin_lat = origin_lat
        self.source = source
        self.m_lon = metres_per_deg_lon(origin_lat)

    def to_lonlat(self, east_m: float, north_m: float) -> Tuple[float, float]:
        return (self.origin_lon + east_m / self.m_lon, self.origin_lat + north_m / M_PER_DEG_LAT)


# -------------------------------------------------------------------------------------- frame origins
def load_json(path: Path) -> Any:
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except FileNotFoundError:
        raise SystemExit(f"cannot read {path}")
    except json.JSONDecodeError as exc:
        raise SystemExit(f"{path} is not valid JSON: {exc}")


def venue_area_ring(geojson_path: Path) -> List[List[float]]:
    """The drawn venue area we already ship: the first Polygon whose kind is 'area' carrying the venue.

    Chosen by the largest area polygon in the document rather than by a hard-coded id, so a rename in
    build_map.py cannot silently point the layout at a garden.
    """
    doc = load_json(geojson_path)
    best: Optional[List[List[float]]] = None
    best_area = -1.0
    for feature in doc.get("features", []):
        geom = feature.get("geometry") or {}
        props = feature.get("properties") or {}
        if geom.get("type") != "Polygon" or props.get("kind") != "area":
            continue
        ring = geom["coordinates"][0]
        area = abs(_ring_area_m2(ring))
        if area > best_area:
            best_area, best = area, ring
    if best is None:
        raise SystemExit(f"no kind=area Polygon in {geojson_path}; cannot derive the layout frame")
    return best


def _ring_area_m2(ring: Sequence[Sequence[float]]) -> float:
    lat0 = sum(p[1] for p in ring) / len(ring)
    m_lon = metres_per_deg_lon(lat0)
    total = 0.0
    for i in range(len(ring)):
        x1, y1 = ring[i][0] * m_lon, ring[i][1] * M_PER_DEG_LAT
        x2, y2 = ring[(i + 1) % len(ring)][0] * m_lon, ring[(i + 1) % len(ring)][1] * M_PER_DEG_LAT
        total += x1 * y2 - x2 * y1
    return total / 2.0


def ring_centroid(ring: Sequence[Sequence[float]]) -> Tuple[float, float]:
    """Vertex mean (not the area centroid): simple, stable and good enough for a frame origin."""
    pts = list(ring)
    if pts[0] == pts[-1]:
        pts = pts[:-1]
    return (sum(p[0] for p in pts) / len(pts), sum(p[1] for p in pts) / len(pts))


def build_frames(plan: Dict[str, Any], venues_doc: Dict[str, Any], ring: List[List[float]]) -> Dict[str, Frame]:
    """The two frames the plan is allowed to use, both read from this repo's own fixtures."""
    area_lon, area_lat = ring_centroid(ring)
    venues = {v["id"]: v for v in venues_doc.get("venues", [])}
    if "nibiru" not in venues or "beach_please" not in venues:
        raise SystemExit("fixtures/map/venues.json must define 'nibiru' and 'beach_please'")
    bp_bbox = venues["beach_please"]["bbox"]
    bp_centre = venues["beach_please"].get("center") or [
        (bp_bbox[0] + bp_bbox[2]) / 2.0,
        (bp_bbox[1] + bp_bbox[3]) / 2.0,
    ]
    return {
        "venue_area": Frame("venue_area", area_lon, area_lat,
                            "fixtures/map/nibiru.geojson (largest kind=area polygon)"),
        "beach_please": Frame("beach_please", float(bp_centre[0]), float(bp_centre[1]),
                              "fixtures/map/venues.json#beach_please.center"),
    }


def apply_center_override(frames: Dict[str, Frame], override: Optional[str]) -> Optional[Tuple[float, float]]:
    """Move every frame origin by the delta between the measured centre and the stored one.

    `measure_venue_offset.py` prints a corrected centre as (lon, lat); the same shift is applied to both
    frames so the beach_please cluster keeps its relation to the main grounds.
    """
    if not override:
        return None
    parts = [p.strip() for p in override.split(",")]
    if len(parts) != 2:
        raise SystemExit("--center-override wants 'lon,lat' (same order measure_venue_offset.py prints)")
    try:
        lon, lat = float(parts[0]), float(parts[1])
    except ValueError:
        raise SystemExit("--center-override wants two numbers: 'lon,lat'")
    base = frames["venue_area"]
    d_east = (lon - base.origin_lon) * base.m_lon
    d_north = (lat - base.origin_lat) * M_PER_DEG_LAT
    for frame in frames.values():
        frame.origin_lon += d_east / frame.m_lon
        frame.origin_lat += d_north / M_PER_DEG_LAT
    return (d_east, d_north)


# -------------------------------------------------------------------------------------------- jitter
def jitter(seed: int, feature_id: str) -> Tuple[float, float]:
    """Deterministic, seed-derived offset. Same seed+id => same metres, forever."""
    def axis(name: str) -> float:
        digest = hashlib.sha256(f"{seed}:{feature_id}:{name}".encode("utf-8")).digest()
        unit = int.from_bytes(digest[:8], "big") / float(1 << 64)   # [0, 1)
        return (unit * 2.0 - 1.0)
    return axis("east"), axis("north")


# ----------------------------------------------------------------------------------- shape building
def _round(value: float) -> float:
    out = round(float(value), COORD_DECIMALS)
    return 0.0 if out == 0 else out


def rect_ring(frame: Frame, east_m: float, north_m: float, width_m: float, height_m: float) -> List[List[float]]:
    """Closed, counter-clockwise rectangle (RFC 7946 exterior ring order) around a local anchor."""
    half_w, half_h = width_m / 2.0, height_m / 2.0
    corners = [
        (east_m - half_w, north_m - half_h),   # SW
        (east_m + half_w, north_m - half_h),   # SE
        (east_m + half_w, north_m + half_h),   # NE
        (east_m - half_w, north_m + half_h),   # NW
    ]
    ring = [[_round(lon), _round(lat)] for lon, lat in (frame.to_lonlat(e, n) for e, n in corners)]
    ring.append(list(ring[0]))
    return ring


def point_coord(frame: Frame, east_m: float, north_m: float) -> List[float]:
    lon, lat = frame.to_lonlat(east_m, north_m)
    return [_round(lon), _round(lat)]


def point_in_ring(lon: float, lat: float, ring: Sequence[Sequence[float]]) -> bool:
    inside = False
    count = len(ring)
    for i in range(count):
        x1, y1 = ring[i][0], ring[i][1]
        x2, y2 = ring[(i + 1) % count][0], ring[(i + 1) % count][1]
        if (y1 > lat) != (y2 > lat):
            if lon < x1 + (lat - y1) * (x2 - x1) / (y2 - y1):
                inside = not inside
    return inside


def sample_ring(ring: Sequence[Sequence[float]], per_edge: int = INSIDE_SAMPLES_PER_EDGE) -> List[Tuple[float, float]]:
    """Interior samples of a rectangle: corners, edge midpoints and a per-edge grid."""
    pts: List[Tuple[float, float]] = []
    for i in range(len(ring) - 1):
        (x1, y1), (x2, y2) = ring[i], ring[i + 1]
        for k in range(per_edge):
            t = k / (per_edge - 1)
            pts.append((x1 + (x2 - x1) * t, y1 + (y2 - y1) * t))
    # a coarse interior grid so a concave frame cannot hide behind a convex outline
    xs = [p[0] for p in ring]
    ys = [p[1] for p in ring]
    for ix in range(1, per_edge):
        for iy in range(1, per_edge):
            pts.append((min(xs) + (max(xs) - min(xs)) * ix / per_edge,
                        min(ys) + (max(ys) - min(ys)) * iy / per_edge))
    return pts


# ------------------------------------------------------------------------------------------ heights
def height_for(plan: Dict[str, Any], kind: str, requested: Optional[float]) -> float:
    rules = plan["height_rules"]
    if kind not in rules or kind == "basis":
        raise SystemExit(f"plan.height_rules has no band for kind {kind!r}")
    band = rules[kind]
    value = band["default_m"] if requested is None else float(requested)
    if not (band["min_m"] - 1e-9 <= value <= band["max_m"] + 1e-9):
        raise SystemExit(
            f"height {value} m for kind {kind!r} is outside the documented band "
            f"[{band['min_m']}, {band['max_m']}]"
        )
    return value


def assumed_fields_for(kind: str, height_m: float, plan: Dict[str, Any]) -> List[str]:
    """Computed, never authored: position/name are always invented; size for footprints; height
    only when it differs from the MAP-v1 default for that kind."""
    fields = ["position", "name"]
    if kind not in POINT_KINDS:
        fields.insert(1, "size")
    default = plan["height_rules"][kind]["default_m"]
    if abs(height_m - default) > 1e-9:
        fields.append("height")
    return fields


# ------------------------------------------------------------------------------------ plan -> features
def margin_floor(plan: Dict[str, Any], override_applied: bool) -> float:
    """How far a shape must stay from the frame boundary.

    The committed layout keeps `min_frame_margin_m` so that a correction of up to `reanchor_budget_m` can
    be applied without a shape leaving the venue; once that correction *is* applied the floor relaxes to
    the guaranteed minimum.
    """
    floor = float(plan.get("min_frame_margin_m", 0.0))
    if not override_applied:
        floor += float(plan.get("reanchor_budget_m", 0.0))
    return floor


def generate_features(
    plan: Dict[str, Any],
    frames: Dict[str, Frame],
    venues_doc: Dict[str, Any],
    widget_stages: Sequence[str],
    venue_ring: List[List[float]],
    override_applied: bool = False,
) -> List[Dict[str, Any]]:
    seed = int(plan["seed"])
    features: List[Dict[str, Any]] = []
    seen: set = set()
    extruded: List[Tuple[str, str, float, float, float, float]] = []   # id, frame, e, n, w, h (metres)

    for placement in plan["placements"]:
        fid = placement["id"]
        kind = placement["kind"]
        frame_name = placement["frame"]
        if fid in seen:
            raise SystemExit(f"duplicate id in plan: {fid}")
        seen.add(fid)
        if frame_name not in frames:
            raise SystemExit(f"{fid}: unknown frame {frame_name!r}")
        frame = frames[frame_name]

        east, north = (float(placement["anchor_m"][0]), float(placement["anchor_m"][1]))
        j_east, j_north = jitter(seed, fid)
        east += j_east * float(plan.get("jitter_m", 0.0))
        north += j_north * float(plan.get("jitter_m", 0.0))
        width, depth = (float(placement["size_m"][0]), float(placement["size_m"][1]))

        height_m = height_for(plan, kind, placement.get("height_m"))

        if kind in POINT_KINDS:
            if width or depth:
                raise SystemExit(f"{fid}: kind {kind!r} is a Point kind; size_m must be [0, 0]")
            geometry = {"type": "Point", "coordinates": point_coord(frame, east, north)}
            lon, lat = geometry["coordinates"]
            if not point_in_ring(lon, lat, venue_ring) and frame_name == "venue_area":
                raise SystemExit(f"G1 violated: {fid} point at {lon},{lat} is outside the drawn venue area")
            if not point_in_ring(lon, lat, _bbox_ring(venues_doc, "nibiru")):
                raise SystemExit(f"G1 violated: {fid} point is outside the nibiru bbox")
        else:
            if not width or not depth:
                raise SystemExit(f"{fid}: footprint kinds need a non-zero size_m")
            ring = rect_ring(frame, east, north, width, depth)
            if frame_name == "venue_area":
                margin = margin_floor(plan, override_applied)
                for lon, lat in sample_ring(ring):
                    if not point_in_ring(lon, lat, venue_ring):
                        raise SystemExit(
                            f"G1 violated: {fid} footprint reaches {lon:.6f},{lat:.6f} outside the drawn venue area"
                        )
                    if margin and measure_venue_offset.distance_to_ring_metres(lon, lat, venue_ring) < margin:
                        raise SystemExit(
                            f"G7 violated: {fid} comes closer than {margin:.0f} m to the venue boundary "
                            "(a small measured correction could push it outside)"
                        )
            for lon, lat in sample_ring(ring):
                if not point_in_ring(lon, lat, _bbox_ring(venues_doc, "nibiru")):
                    raise SystemExit(f"G1 violated: {fid} footprint is outside the nibiru bbox")
            geometry = {"type": "Polygon", "coordinates": [ring]}
            if height_m > 0:
                extruded.append((fid, frame_name, east, north, width, depth))

        if kind == "stage":
            stage = placement.get("stage")
            if not stage or stage not in set(widget_stages):
                raise SystemExit(
                    f"G4 violated: {fid} stage {stage!r} is not one of fixtures/widget-seed.json stages {sorted(set(widget_stages))}"
                )

        props: Dict[str, Any] = {
            "op": "add",
            "id": fid,
            "kind": kind,
            "name": placement["name"],
            "height_m": height_m,
        }
        if kind == "stage":
            props["stage"] = placement["stage"]
        props["confidence"] = "low"
        props["assumed"] = True
        props["assumed_fields"] = assumed_fields_for(kind, height_m, plan)
        props["assumed_basis"] = (
            "invented layout (poi_plan.json v%d, seed %d): no external map, asset, image, text or coordinate was used"
            % (int(plan["plan_version"]), seed)
        )
        props["source"] = ["repo:%s%s" % (PLAN_REF_PREFIX, fid)]
        props["plan_ref"] = "%s%s" % (PLAN_REF_PREFIX, fid)
        props["note"] = placement.get("note", "")

        features.append({"type": "Feature", "properties": props, "geometry": geometry})

    _check_no_overlap(extruded)
    return sorted(features, key=lambda f: f["properties"]["id"])


def _bbox_ring(venues_doc: Dict[str, Any], venue_id: str) -> List[List[float]]:
    """A closed ring covering a venue's rendered bbox (so the same point-in-ring test can be reused)."""
    venue = next(v for v in venues_doc["venues"] if v["id"] == venue_id)
    west, south, east, north = venue["bbox"]
    return [[west, south], [east, south], [east, north], [west, north], [west, south]]


def _check_no_overlap(extruded: Sequence[Tuple[str, str, float, float, float, float]]) -> None:
    for i in range(len(extruded)):
        id_a, frame_a, ea, na, wa, ha = extruded[i]
        for j in range(i + 1, len(extruded)):
            id_b, frame_b, eb, nb, wb, hb = extruded[j]
            if frame_a != frame_b:
                continue
            gap_east = abs(ea - eb) - (wa + wb) / 2.0
            gap_north = abs(na - nb) - (ha + hb) / 2.0
            if gap_east < MIN_GAP_M and gap_north < MIN_GAP_M:
                raise SystemExit(
                    f"G2 violated: {id_a} and {id_b} are {max(gap_east, gap_north):.1f} m apart "
                    f"(minimum gap {MIN_GAP_M} m)"
                )


# ------------------------------------------------------------------------------- corrections document
def merge_corrections(existing: Dict[str, Any], generated: Sequence[Dict[str, Any]], plan: Dict[str, Any]) -> Dict[str, Any]:
    """Keep housekeeping ops + non-managed kinds; replace the whole invented POI block."""
    kept: List[Dict[str, Any]] = []
    replaced: List[str] = []
    for feature in existing.get("features", []):
        props = feature.get("properties") or {}
        op = props.get("op")
        if op == "add" and props.get("kind") in MANAGED_KINDS:
            replaced.append(str(props.get("id")))
            continue
        kept.append(feature)
    managed_kinds = sorted(MANAGED_KINDS)
    metadata = {
        "note": (
            "Build input for fixtures/map/nibiru.geojson. The POI features below are GENERATED - do not edit "
            "them by hand: edit tools/map/poi_plan.json and run python3 tools/map/build_poi_shapes.py --write. "
            "Non-POI housekeeping ops (replace/delete) are maintained by hand as before."
        ),
        "poi_plan": "tools/map/poi_plan.json",
        "poi_plan_version": int(plan["plan_version"]),
        "poi_plan_seed": int(plan["seed"]),
        "poi_generator": "tools/map/build_poi_shapes.py",
        "managed_kinds": managed_kinds,
        "external_assets_used": 0,
    }
    doc = {"type": "FeatureCollection", "metadata": metadata, "features": kept + list(generated)}
    if replaced:
        doc["metadata"]["replaced_legacy_poi_ids"] = sorted(replaced)
    return doc


def serialize(doc: Dict[str, Any]) -> bytes:
    return (json.dumps(doc, ensure_ascii=False, indent=1) + "\n").encode("utf-8")


# ------------------------------------------------------------------------------------------------ main
def load_inputs() -> Tuple[Dict[str, Any], Dict[str, Any], List[List[float]], List[str]]:
    plan = load_json(PLAN_PATH)
    venues_doc = load_json(VENUES_PATH)
    ring = venue_area_ring(NIBIRU_GEOJSON_PATH)
    widget = load_json(WIDGET_SEED_PATH)
    stages = [str(item["stage"]) for item in widget.get("stages", []) if "stage" in item]
    return plan, venues_doc, ring, stages


def build(center_override: Optional[str] = None) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    plan, venues_doc, ring, stages = load_inputs()
    frames = build_frames(plan, venues_doc, ring)
    override = apply_center_override(frames, center_override)
    generated = generate_features(plan, frames, venues_doc, stages, ring, override_applied=bool(override))
    existing = load_json(CORRECTIONS_PATH)
    return merge_corrections(existing, generated, plan), generated


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Generate the invented POI layer into tools/map/corrections.geojson.")
    parser.add_argument("--write", action="store_true", help="rewrite tools/map/corrections.geojson (default)")
    parser.add_argument("--check", action="store_true", help="regenerate in memory and compare with the committed file")
    parser.add_argument("--table", action="store_true", help="print a table of the generated features")
    parser.add_argument("--json", action="store_true", help="print a machine-readable summary")
    parser.add_argument("--center-override", help="measured centre as 'lon,lat' to re-anchor the whole layer")
    args = parser.parse_args(argv)

    doc, generated = build(args.center_override)
    payload = serialize(doc)

    if args.table or args.json:
        rows = []
        for feature in generated:
            props = feature["properties"]
            geom = feature["geometry"]
            entry = {
                "id": props["id"],
                "kind": props["kind"],
                "name": props["name"],
                "height_m": props["height_m"],
                "geometry": geom["type"],
                "assumed": props["assumed"],
                "assumed_fields": props["assumed_fields"],
                "confidence": props["confidence"],
            }
            if geom["type"] == "Polygon":
                ring = geom["coordinates"][0]
                lons = [p[0] for p in ring]
                lats = [p[1] for p in ring]
                entry["size_m"] = [
                    round((max(lons) - min(lons)) * metres_per_deg_lon(lats[0]), 1),
                    round((max(lats) - min(lats)) * M_PER_DEG_LAT, 1),
                ]
                entry["centroid"] = [round(sum(lons[:-1]) / (len(lons) - 1), 6),
                                     round(sum(lats[:-1]) / (len(lats) - 1), 6)]
            else:
                entry["size_m"] = None
                entry["centroid"] = geom["coordinates"]
            rows.append(entry)
        if args.json:
            print(json.dumps({"plan_version": doc["metadata"]["poi_plan_version"],
                              "seed": doc["metadata"]["poi_plan_seed"],
                              "features": rows}, indent=1))
        else:
            print("%-22s %-9s %-5s %-6s %-16s %-22s %s" % ("id", "kind", "h(m)", "geom", "size_m", "assumed_fields", "centroid"))
            for r in rows:
                size = "point" if not r["size_m"] else "%.0fx%.0f" % (r["size_m"][0], r["size_m"][1])
                print("%-22s %-9s %-5.1f %-6s %-16s %-22s %.6f,%.6f" % (
                    r["id"], r["kind"], r["height_m"], "Poly" if r["geometry"] == "Polygon" else "Point",
                    size, ",".join(r["assumed_fields"]), r["centroid"][1], r["centroid"][0]))
        return 0

    if args.check:
        if not CORRECTIONS_PATH.exists():
            print(f"FAIL: missing {CORRECTIONS_PATH}", file=sys.stderr)
            return 1
        actual = CORRECTIONS_PATH.read_bytes()
        if actual != payload:
            print(
                "FAIL: tools/map/corrections.geojson differs from the generated output "
                f"(actual={len(actual)}B, expected={len(payload)}B). "
                "Run: python3 tools/map/build_poi_shapes.py --write",
                file=sys.stderr,
            )
            return 1
        print(
            "OK: corrections.geojson matches poi_plan.json v%d seed %d - %d generated POIs "
            "(%d polygons, %d points), all marked assumed."
            % (
                doc["metadata"]["poi_plan_version"],
                doc["metadata"]["poi_plan_seed"],
                len(generated),
                sum(1 for f in generated if f["geometry"]["type"] == "Polygon"),
                sum(1 for f in generated if f["geometry"]["type"] == "Point"),
            )
        )
        return 0

    CORRECTIONS_PATH.write_bytes(payload)
    print(
        "Wrote %s (%d generated POIs, %d bytes)."
        % (CORRECTIONS_PATH, len(generated), len(payload))
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
