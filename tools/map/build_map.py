#!/usr/bin/env python3
"""Deterministic MAP-v1 GeoJSON builder & contract validator for LinkUp.

Pure Python 3 standard library, zero network calls at build time.

Pipeline:
  tools/map/osm_export.json (ODbL Overpass export)
  + tools/map/corrections.geojson (manual festival overlay: add | replace | delete)
  -> fixtures/map/nibiru.geojson (MAP-v1 FeatureCollection, <= 300 KB)

Usage:
  python3 tools/map/build_map.py          # regenerate fixtures/map/nibiru.geojson
  python3 tools/map/build_map.py --check  # regenerate in memory, compare & validate
"""

from __future__ import annotations

import argparse
import json
import math
import sys
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Set, Tuple

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_OSM_PATH = REPO_ROOT / "tools" / "map" / "osm_export.json"
DEFAULT_CORRECTIONS_PATH = REPO_ROOT / "tools" / "map" / "corrections.geojson"
DEFAULT_WIDGET_SEED_PATH = REPO_ROOT / "fixtures" / "widget-seed.json"
DEFAULT_OUTPUT_PATH = REPO_ROOT / "fixtures" / "map" / "nibiru.geojson"

MAX_GEOJSON_BYTES = 300 * 1024  # 300 KB hard cap
COORD_DECIMALS = 6

# Venue filter box (Nibiru way/1366545872 + immediate buffer for venue buildings)
VENUE_BUILDING_BBOX = (43.9614, 28.6383, 43.9672, 28.6478)  # S, W, N, E

VALID_KINDS: Set[str] = {
    "stage",
    "tent",
    "bar",
    "food",
    "wc",
    "medical",
    "info",
    "entrance",
    "exit",
    "charging",
    "water",
    "camping",
    "area",
    "fence",
    "path",
}

DEFAULT_HEIGHT_M: Dict[str, float] = {
    "stage": 8.0,
    "tent": 4.0,
    "bar": 3.0,
    "food": 3.0,
    "wc": 2.5,
    "medical": 2.5,
    "info": 2.5,
    "charging": 2.5,
    "entrance": 0.0,
    "exit": 0.0,
    "water": 0.0,
    "camping": 0.0,
    "area": 0.0,
    "fence": 0.0,
    "path": 0.0,
}

ALLOWED_GEOM_BY_KIND: Dict[str, Set[str]] = {
    "stage": {"Polygon"},
    "tent": {"Polygon"},
    "bar": {"Polygon"},
    "food": {"Polygon"},
    "area": {"Polygon"},
    "camping": {"Polygon"},
    "path": {"LineString"},
    "fence": {"LineString"},
    "wc": {"Point", "Polygon"},
    "medical": {"Point", "Polygon"},
    "info": {"Point", "Polygon"},
    "charging": {"Point", "Polygon"},
    "entrance": {"Point"},
    "exit": {"Point"},
    "water": {"Point"},
}

DEFAULT_METADATA: Dict[str, Any] = {
    "map_v": 1,
    "venue": "NIBIRU (Costinesti-Tuzla, Constanta)",
    "layout": "approximate",
    "center": [28.642998, 43.964269],
    "bearing_deg": 0,
    "default_zoom": 16.5,
    "attribution": "© OpenStreetMap contributors",
    "generated_from": "osm_export.json + corrections.geojson (MAP-1 main@d7b35d8)",
}


def _round_coord(pair: Sequence[float]) -> List[float]:
    return [round(float(pair[0]), COORD_DECIMALS), round(float(pair[1]), COORD_DECIMALS)]


def round_geometry(geom: Dict[str, Any]) -> Dict[str, Any]:
    gtype = geom.get("type")
    coords = geom.get("coordinates")
    if gtype == "Point":
        return {"type": "Point", "coordinates": _round_coord(coords)}
    if gtype == "LineString":
        return {"type": "LineString", "coordinates": [_round_coord(c) for c in coords]}
    if gtype == "Polygon":
        rings: List[List[List[float]]] = []
        for ring in coords:
            rounded = [_round_coord(c) for c in ring]
            if rounded and rounded[0] != rounded[-1]:
                rounded.append(list(rounded[0]))
            rings.append(rounded)
        return {"type": "Polygon", "coordinates": rings}
    raise ValueError(f"Unsupported geometry type: {gtype!r}")


def _clean_number(val: Any) -> Any:
    if isinstance(val, bool) or not isinstance(val, (int, float)):
        return val
    if float(val).is_integer():
        return int(round(val))
    return float(val)


def _in_bbox(lon: float, lat: float, bbox: Tuple[float, float, float, float]) -> bool:
    s, w, n, e = bbox
    return s <= lat <= n and w <= lon <= e


def _parse_osm_height(tags: Dict[str, Any], default_h: float) -> float:
    raw = tags.get("height")
    if isinstance(raw, str):
        token = raw.strip().split()[0].rstrip("m")
        try:
            v = float(token)
            if math.isfinite(v) and v >= 0:
                return v
        except ValueError:
            pass
    return default_h


# Additive provenance properties (POI-1). MAP-v1's frozen *required* set is id/kind/name/stage/height_m;
# these are extra, optional keys that travel with a correction so the shipped fixture says out loud which
# of its own shapes are invented. Both clients tolerate them: iOS decodes FestivalMapProperties with an
# explicit CodingKeys set and re-sanitises the payload before MapLibre, and Android copies properties
# through without a whitelist. Nothing here is required by either client.
OPTIONAL_PROVENANCE_KEYS: Tuple[str, ...] = (
    "source",
    "confidence",
    "assumed",
    "assumed_fields",
    "assumed_basis",
    "plan_ref",
    "note",
)
CONFIDENCE_VALUES: Set[str] = {"high", "med", "low"}


def _provenance_props(props: Dict[str, Any]) -> Dict[str, Any]:
    """Copy the optional provenance keys from a correction onto the built feature."""
    out: Dict[str, Any] = {}
    for key in OPTIONAL_PROVENANCE_KEYS:
        if key in props and props[key] is not None:
            out[key] = props[key]
    return out


def _make_feature(
    fid: str,
    kind: str,
    name: Optional[str],
    geometry: Dict[str, Any],
    height_m: Optional[float] = None,
    stage: Optional[str] = None,
    provenance: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    h = DEFAULT_HEIGHT_M.get(kind, 0.0) if height_m is None else float(height_m)
    props: Dict[str, Any] = {
        "id": fid,
        "kind": kind,
        "name": name,
        "height_m": _clean_number(h),
    }
    if stage is not None:
        props["stage"] = stage
    if provenance:
        props.update(provenance)
    return {
        "type": "Feature",
        "id": fid,
        "properties": props,
        "geometry": round_geometry(geometry),
    }


def osm_export_to_features(osm_doc: Dict[str, Any]) -> Dict[str, Dict[str, Any]]:
    """Convert Overpass JSON elements into MAP-v1 features keyed by stable id."""
    elements = osm_doc.get("elements", [])
    nodes: Dict[int, Tuple[float, float]] = {}
    for el in elements:
        if el.get("type") == "node" and "lon" in el and "lat" in el:
            nodes[int(el["id"])] = (float(el["lon"]), float(el["lat"]))

    features: Dict[str, Dict[str, Any]] = {}

    # 1. Tagged OSM nodes (entrances, gates, amenities)
    for el in elements:
        if el.get("type") != "node":
            continue
        tags = el.get("tags") or {}
        if not tags:
            continue
        nid = int(el["id"])
        lon, lat = nodes[nid]
        name = tags.get("name")
        fid = f"osm-node-{nid}"

        kind: Optional[str] = None
        if "entrance" in tags or tags.get("barrier") in ("gate", "entrance"):
            kind = "entrance"
        elif tags.get("amenity") == "toilets":
            kind = "wc"
        elif tags.get("amenity") == "drinking_water":
            kind = "water"
        elif tags.get("amenity") == "first_aid":
            kind = "medical"
        elif tags.get("amenity") == "bar":
            continue  # MAP-v1 requires Polygon for bar
        elif tags.get("amenity") in ("restaurant", "fast_food"):
            continue  # MAP-v1 requires Polygon for food

        if kind is not None:
            features[fid] = _make_feature(
                fid=fid,
                kind=kind,
                name=name if isinstance(name, str) else None,
                geometry={"type": "Point", "coordinates": [lon, lat]},
            )

    # 2. Tagged OSM ways
    for el in elements:
        if el.get("type") != "way":
            continue
        tags = el.get("tags") or {}
        if not tags:
            continue
        wid = int(el["id"])
        nids = el.get("nodes") or []
        coords = [list(nodes[int(n)]) for n in nids if int(n) in nodes]
        if len(coords) < 2:
            continue

        is_closed = len(coords) >= 4 and coords[0] == coords[-1]
        cx = sum(c[0] for c in coords) / len(coords)
        cy = sum(c[1] for c in coords) / len(coords)
        name = tags.get("name") if isinstance(tags.get("name"), str) else None
        fid = f"osm-way-{wid}"

        if tags.get("tourism") == "camp_site" and is_closed:
            features[fid] = _make_feature(
                fid=fid,
                kind="camping",
                name=name,
                geometry={"type": "Polygon", "coordinates": [coords]},
                height_m=0.0,
            )
        elif (
            tags.get("name") == "Nibiru"
            or tags.get("amenity") == "events_venue"
            or tags.get("leisure") == "garden"
            or tags.get("landuse") in ("grass", "meadow", "recreation_ground")
        ) and is_closed:
            features[fid] = _make_feature(
                fid=fid,
                kind="area",
                name=name,
                geometry={"type": "Polygon", "coordinates": [coords]},
                height_m=0.0,
            )
        elif "building" in tags and is_closed:
            # Only keep venue/immediate buildings so surrounding town doesn't bloat map
            if not _in_bbox(cx, cy, VENUE_BUILDING_BBOX):
                continue
            h = _parse_osm_height(tags, DEFAULT_HEIGHT_M["tent"])
            features[fid] = _make_feature(
                fid=fid,
                kind="tent",
                name=name,
                geometry={"type": "Polygon", "coordinates": [coords]},
                height_m=h,
            )
        elif "barrier" in tags:
            features[fid] = _make_feature(
                fid=fid,
                kind="fence",
                name=name,
                geometry={"type": "LineString", "coordinates": coords},
                height_m=0.0,
            )
        elif "highway" in tags:
            features[fid] = _make_feature(
                fid=fid,
                kind="path",
                name=name,
                geometry={"type": "LineString", "coordinates": coords},
                height_m=0.0,
            )

    return features


def apply_corrections(
    features: Dict[str, Dict[str, Any]],
    corrections_doc: Dict[str, Any],
) -> Dict[str, Dict[str, Any]]:
    """Apply add | replace | delete correction features onto base features."""
    out = dict(features)
    for idx, feat in enumerate(corrections_doc.get("features", [])):
        props = feat.get("properties") or {}
        op = props.get("op")
        fid = props.get("id") or feat.get("id")
        if not isinstance(fid, str) or not fid.strip():
            raise ValueError(f"correction[{idx}]: missing non-empty id")
        if op not in ("add", "replace", "delete"):
            raise ValueError(f"correction[{idx}] ({fid}): invalid op {op!r}")

        if op == "delete":
            if fid not in out:
                raise ValueError(f"correction[{idx}]: cannot delete missing id {fid!r}")
            del out[fid]
            continue

        if op == "add":
            if fid in out:
                raise ValueError(f"correction[{idx}]: cannot add duplicate id {fid!r}")
            kind = props.get("kind")
            geom = feat.get("geometry")
            if not isinstance(geom, dict):
                raise ValueError(f"correction[{idx}] ({fid}): add requires geometry")
            out[fid] = _make_feature(
                fid=fid,
                kind=kind,
                name=props.get("name"),
                geometry=geom,
                height_m=props.get("height_m"),
                stage=props.get("stage"),
                provenance=_provenance_props(props),
            )
            continue

        # op == "replace": allow keeping existing geometry if geometry is null
        if fid not in out:
            raise ValueError(f"correction[{idx}]: cannot replace missing id {fid!r}")
        existing = out[fid]
        geom = feat.get("geometry") if feat.get("geometry") is not None else existing["geometry"]
        kind = props.get("kind", existing["properties"]["kind"])
        name = props.get("name", existing["properties"].get("name"))
        height_m = props.get("height_m", existing["properties"].get("height_m"))
        stage = props.get("stage") if "stage" in props else existing["properties"].get("stage")
        provenance = {
            key: existing["properties"][key]
            for key in OPTIONAL_PROVENANCE_KEYS
            if key in existing["properties"]
        }
        provenance.update(_provenance_props(props))
        out[fid] = _make_feature(
            fid=fid,
            kind=kind,
            name=name,
            geometry=geom,
            height_m=height_m,
            stage=stage,
            provenance=provenance,
        )

    return out


def load_widget_seed_stages(widget_seed_path: Path) -> List[str]:
    doc = json.loads(widget_seed_path.read_text(encoding="utf-8"))
    stages = [str(item["stage"]) for item in doc.get("stages", []) if "stage" in item]
    return stages


def build_map_document(
    osm_doc: Dict[str, Any],
    corrections_doc: Dict[str, Any],
    metadata: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    base = osm_export_to_features(osm_doc)
    merged = apply_corrections(base, corrections_doc)
    ordered = [merged[k] for k in sorted(merged.keys())]
    meta = dict(DEFAULT_METADATA)
    if metadata:
        meta.update(metadata)
    return {
        "type": "FeatureCollection",
        "metadata": meta,
        "features": ordered,
    }


def serialize_map(doc: Dict[str, Any]) -> bytes:
    # Compact canonical JSON (LF) to stay comfortably under the 300 KB cap
    return (json.dumps(doc, ensure_ascii=False, separators=(",", ":")) + "\n").encode("utf-8")


def _check_coord_pair(pair: Any, ctx: str, errors: List[str]) -> None:
    if not isinstance(pair, list) or len(pair) != 2:
        errors.append(f"{ctx}: coordinate must be [lon, lat], got {pair!r}")
        return
    lon, lat = pair
    if isinstance(lon, bool) or isinstance(lat, bool) or not isinstance(lon, (int, float)) or not isinstance(lat, (int, float)):
        errors.append(f"{ctx}: non-numeric coordinate {pair!r}")
        return
    if not (-180.0 <= lon <= 180.0 and -90.0 <= lat <= 90.0):
        errors.append(f"{ctx}: out-of-range WGS84 coord {pair!r}")
    if round(lon, COORD_DECIMALS) != lon or round(lat, COORD_DECIMALS) != lat:
        errors.append(f"{ctx}: coordinate exceeds {COORD_DECIMALS} decimal places: {pair!r}")


def validate_map_v1(
    doc: Dict[str, Any],
    widget_seed_stages: Sequence[str],
    raw_size_bytes: Optional[int] = None,
) -> List[str]:
    """Validate MAP-v1 contract. Returns list of human-readable errors (empty == valid)."""
    errors: List[str] = []

    if doc.get("type") != "FeatureCollection":
        errors.append(f"top-level type must be 'FeatureCollection', got {doc.get('type')!r}")

    size_bytes = raw_size_bytes if raw_size_bytes is not None else len(serialize_map(doc))
    if size_bytes > MAX_GEOJSON_BYTES:
        errors.append(f"size {size_bytes} bytes exceeds cap {MAX_GEOJSON_BYTES} bytes (300 KB)")

    meta = doc.get("metadata")
    if not isinstance(meta, dict):
        errors.append("missing top-level 'metadata' object")
    else:
        if meta.get("map_v") != 1:
            errors.append(f"metadata.map_v must be 1, got {meta.get('map_v')!r}")
        if not isinstance(meta.get("venue"), str) or not meta["venue"].strip():
            errors.append("metadata.venue must be a non-empty string")
        center = meta.get("center")
        _check_coord_pair(center, "metadata.center", errors)
        bearing = meta.get("bearing_deg")
        if isinstance(bearing, bool) or not isinstance(bearing, (int, float)) or not (0 <= bearing <= 360):
            errors.append(f"metadata.bearing_deg must be in [0, 360], got {bearing!r}")
        zoom = meta.get("default_zoom")
        if isinstance(zoom, bool) or not isinstance(zoom, (int, float)) or zoom <= 0:
            errors.append(f"metadata.default_zoom must be > 0, got {zoom!r}")
        attr = meta.get("attribution")
        if not isinstance(attr, str) or "OpenStreetMap contributors" not in attr:
            errors.append("metadata.attribution must include '© OpenStreetMap contributors'")
        if not isinstance(meta.get("generated_from"), str) or not meta["generated_from"].strip():
            errors.append("metadata.generated_from must be a non-empty string")

    features = doc.get("features")
    if not isinstance(features, list) or len(features) == 0:
        errors.append("features must be a non-empty list")
        return errors

    valid_stage_set = set(widget_seed_stages)
    seen_ids: Set[str] = set()
    covered_stages: Set[str] = set()

    for idx, feat in enumerate(features):
        ctx = f"features[{idx}]"
        if not isinstance(feat, dict) or feat.get("type") != "Feature":
            errors.append(f"{ctx}: must be a GeoJSON Feature")
            continue

        props = feat.get("properties")
        if not isinstance(props, dict):
            errors.append(f"{ctx}: missing properties object")
            continue

        fid = props.get("id")
        if not isinstance(fid, str) or not fid.strip():
            errors.append(f"{ctx}: properties.id must be a non-empty string")
        else:
            if feat.get("id") is not None and feat.get("id") != fid:
                errors.append(f"{ctx}: top-level id {feat.get('id')!r} != properties.id {fid!r}")
            if fid in seen_ids:
                errors.append(f"{ctx}: duplicate feature id {fid!r}")
            seen_ids.add(fid)

        kind = props.get("kind")
        if kind not in VALID_KINDS:
            errors.append(f"{ctx} ({fid}): invalid kind {kind!r}")
            continue

        name = props.get("name")
        if name is not None and not isinstance(name, str):
            errors.append(f"{ctx} ({fid}): name must be string or null")

        height_m = props.get("height_m")
        if isinstance(height_m, bool) or not isinstance(height_m, (int, float)) or not math.isfinite(height_m) or height_m < 0:
            errors.append(f"{ctx} ({fid}): height_m must be finite number >= 0, got {height_m!r}")

        # Optional additive provenance (POI-1): validate shape only when present, never require it.
        if "assumed" in props and not isinstance(props["assumed"], bool):
            errors.append(f"{ctx} ({fid}): assumed must be a boolean, got {props['assumed']!r}")
        if "confidence" in props:
            conf = props["confidence"]
            if not isinstance(conf, str) or conf not in CONFIDENCE_VALUES:
                errors.append(f"{ctx} ({fid}): confidence must be one of {sorted(CONFIDENCE_VALUES)}, got {conf!r}")
        if "assumed_fields" in props:
            fields_ = props["assumed_fields"]
            if not isinstance(fields_, list) or not all(isinstance(x, str) for x in fields_):
                errors.append(f"{ctx} ({fid}): assumed_fields must be a list of strings")
        if "source" in props:
            src = props["source"]
            if not isinstance(src, list) or not src or not all(isinstance(x, str) and x for x in src):
                errors.append(f"{ctx} ({fid}): source must be a non-empty list of non-empty strings")
        if props.get("assumed") is True and not props.get("assumed_fields"):
            errors.append(f"{ctx} ({fid}): assumed=true requires a non-empty assumed_fields list")

        if kind == "stage":
            st = props.get("stage")
            if not isinstance(st, str) or st not in valid_stage_set:
                errors.append(
                    f"{ctx} ({fid}): stage {st!r} must match one of widget-seed stages {sorted(valid_stage_set)}"
                )
            else:
                covered_stages.add(st)
        elif "stage" in props and props["stage"] is not None:
            errors.append(f"{ctx} ({fid}): 'stage' property is only allowed when kind == 'stage'")

        geom = feat.get("geometry")
        if not isinstance(geom, dict):
            errors.append(f"{ctx} ({fid}): missing geometry")
            continue

        gtype = geom.get("type")
        allowed_gtypes = ALLOWED_GEOM_BY_KIND[kind]
        if gtype not in allowed_gtypes:
            errors.append(f"{ctx} ({fid}): kind={kind!r} does not allow geometry {gtype!r} (allowed: {sorted(allowed_gtypes)})")
            continue

        coords = geom.get("coordinates")
        if gtype == "Point":
            _check_coord_pair(coords, f"{ctx} ({fid})", errors)
        elif gtype == "LineString":
            if not isinstance(coords, list) or len(coords) < 2:
                errors.append(f"{ctx} ({fid}): LineString must have >= 2 positions")
            else:
                for p in coords:
                    _check_coord_pair(p, f"{ctx} ({fid})", errors)
        elif gtype == "Polygon":
            if not isinstance(coords, list) or len(coords) < 1:
                errors.append(f"{ctx} ({fid}): Polygon must have >= 1 linear ring")
            else:
                for r_idx, ring in enumerate(coords):
                    if not isinstance(ring, list) or len(ring) < 4:
                        errors.append(f"{ctx} ({fid}): ring[{r_idx}] must have >= 4 positions")
                        continue
                    if ring[0] != ring[-1]:
                        errors.append(f"{ctx} ({fid}): ring[{r_idx}] is not closed ({ring[0]} != {ring[-1]})")
                    for p in ring:
                        _check_coord_pair(p, f"{ctx} ({fid}) ring[{r_idx}]", errors)

    missing_stages = valid_stage_set - covered_stages
    if missing_stages:
        errors.append(f"missing stage features for widget-seed stages: {sorted(missing_stages)}")

    return errors


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Build or verify MAP-v1 fixtures/map/nibiru.geojson.")
    parser.add_argument("--check", action="store_true", help="Regenerate in memory, compare, and validate.")
    parser.add_argument("--osm", type=Path, default=DEFAULT_OSM_PATH)
    parser.add_argument("--corrections", type=Path, default=DEFAULT_CORRECTIONS_PATH)
    parser.add_argument("--widget-seed", type=Path, default=DEFAULT_WIDGET_SEED_PATH)
    parser.add_argument("--output", type=Path, default=DEFAULT_OUTPUT_PATH)
    args = parser.parse_args(argv)

    osm_doc = json.loads(args.osm.read_text(encoding="utf-8"))
    corrections_doc = json.loads(args.corrections.read_text(encoding="utf-8"))
    widget_stages = load_widget_seed_stages(args.widget_seed)

    built_doc = build_map_document(osm_doc, corrections_doc)
    built_bytes = serialize_map(built_doc)

    errors = validate_map_v1(built_doc, widget_stages, raw_size_bytes=len(built_bytes))
    if errors:
        print("FAIL: MAP-v1 validation errors:", file=sys.stderr)
        for err in errors[:20]:
            print(f"  - {err}", file=sys.stderr)
        return 1

    if args.check:
        if not args.output.exists():
            print(f"FAIL: missing output file {args.output}", file=sys.stderr)
            return 1
        actual_bytes = args.output.read_bytes()
        if actual_bytes != built_bytes:
            print(
                f"FAIL: {args.output} differs from regenerated output "
                f"(actual={len(actual_bytes)}B, expected={len(built_bytes)}B). "
                f"Run: python3 tools/map/build_map.py",
                file=sys.stderr,
            )
            return 1
        print(
            f"OK: {args.output.name} valid MAP-v1 & deterministic byte-match "
            f"({len(built_doc['features'])} features, {len(built_bytes)} bytes <= {MAX_GEOJSON_BYTES} bytes)."
        )
        return 0

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_bytes(built_bytes)
    print(
        f"Wrote {args.output} ({len(built_doc['features'])} features, {len(built_bytes)} bytes)."
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
