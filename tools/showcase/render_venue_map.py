#!/usr/bin/env python3
"""Render the bundled MAP-v1 venue fixture to a static SVG for the judge pages.

Pure Python 3 standard library, no network, no image libraries.

Pipeline:
  fixtures/map/nibiru.geojson (MAP-v1 FeatureCollection, committed)
  -> judges-showcase/assets/venue-map.svg

The projection and the per-kind colors are the ones the app uses, so the static
picture matches what the phones draw from the same fixture:
  * colors: android/app/src/main/java/org/linkup/app/map/MapPalette.kt and
    ios/LinkUp/Map/FestivalMapData.swift (identical palette, guarded by
    tools/showcase/test_render_venue_map.py);
  * projection: the same bounds and the same formula as the report map in
    organizer-web/app.js (canvas 900x600), so the desk's report pins land on
    the right building instead of only approximately.

Why this exists: the repository must not carry the official NIBIRU 2026 poster.
Our own map is derived from data we already ship under ODbL.

Usage:
  python3 tools/showcase/render_venue_map.py            # write both SVG files
  python3 tools/showcase/render_venue_map.py --check    # verify committed files
"""

from __future__ import annotations

import argparse
import json
import sys
import xml.sax.saxutils as saxutils
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

REPO_ROOT = Path(__file__).resolve().parents[2]
FIXTURE_PATH = REPO_ROOT / "fixtures" / "map" / "nibiru.geojson"
OUTPUT_PATHS: Sequence[Path] = (
    REPO_ROOT / "judges-showcase" / "assets" / "venue-map.svg",
)

# Same canvas, bounds and horizontal pad as the report map in organizer-web/app.js.
#
# PAD_X must track the DESK'S CALL SITE, not mapProjection()'s library default:
# app.js:709 calls mapProjection(features, { width: 900, height: 600, padding: 44 }),
# while organizer-web/domain.js:915 keeps `padding = 36` as the default for callers
# that do not pass one. The shipped product is drawn with 44, so the generated art
# is drawn with 44; if the two disagree the static picture stops representing the
# product (task 31957869 — the pad sat at 36 here for ten commits after the desk
# moved to 44, and nothing caught it because this file's guard was never in CI).
# The test pins all three numbers so neither can move alone.
CANVAS_WIDTH = 900
CANVAS_HEIGHT = 600
PAD_X = 44
TOP_Y = 30
PAD_X_TOTAL = PAD_X * 2
MAP_HEIGHT = 540
BOUNDS = {"minX": 28.616575, "maxX": 28.65606, "minY": 43.951519, "maxY": 43.976042}

# Shared MAP-v1 palette (identical to MapPalette.kt / FestivalMapData.swift).
PALETTE: Dict[str, str] = {
    "stage": "#0A84FF",
    "tent": "#5E5CE6",
    "bar": "#FF9F0A",
    "food": "#FF6B35",
    "wc": "#30D158",
    "medical": "#FF453A",
    "info": "#64D2FF",
    "charging": "#FFD60A",
    "water": "#32ADE6",
    "entrance": "#34C759",
    "exit": "#FF3B30",
    "camping": "#2C6E49",
    "area": "#1E2430",
    "fence": "#8E8E93",
    "path": "#636366",
}
BACKGROUND_HEX = "#111318"
FOREGROUND_HEX = "#F2F2F7"

# Back to front: ground cover first, signature buildings last.
DRAW_ORDER: Sequence[str] = (
    "area",
    "camping",
    "tent",
    "path",
    "fence",
    "water",
    "bar",
    "food",
    "wc",
    "medical",
    "info",
    "charging",
    "entrance",
    "exit",
    "stage",
)
LINE_KINDS = {"path", "fence"}
LABEL_KINDS = {"stage", "food", "wc", "medical", "water", "info", "bar", "charging"}
KIND_LABELS = {
    "stage": "Stage",
    "food": "Food",
    "bar": "Bar",
    "wc": "WC",
    "medical": "Medical",
    "water": "Water",
}
MAX_SVG_BYTES = 160 * 1024

ATTRIBUTION = "Map data © OpenStreetMap contributors · ODbL · LinkUp MAP-v1 fixture"


def project(lon: float, lat: float) -> Tuple[float, float]:
    """Same linear projection as the report map in organizer-web/app.js."""
    x = PAD_X + (lon - BOUNDS["minX"]) / (BOUNDS["maxX"] - BOUNDS["minX"]) * (CANVAS_WIDTH - PAD_X_TOTAL)
    y = TOP_Y + (BOUNDS["maxY"] - lat) / (BOUNDS["maxY"] - BOUNDS["minY"]) * MAP_HEIGHT
    return (round(x, 2), round(y, 2))


def coords_of(geometry: dict) -> List[Tuple[float, float]]:
    kind = geometry.get("type")
    if kind == "Point":
        return [project(*geometry["coordinates"])]
    if kind == "LineString":
        return [project(*c) for c in geometry["coordinates"]]
    if kind == "Polygon":
        return [project(*c) for ring in geometry["coordinates"] for c in ring]
    return []


def centroid(points: Sequence[Tuple[float, float]]) -> Tuple[float, float]:
    n = len(points)
    return (round(sum(p[0] for p in points) / n, 2), round(sum(p[1] for p in points) / n, 2))


def render_feature(feature: dict) -> str:
    properties = feature.get("properties") or {}
    kind = properties.get("kind") or ""
    geometry = feature.get("geometry") or {}
    color = PALETTE.get(kind, PALETTE["area"])
    points = coords_of(geometry)
    if not points:
        return ""
    shape = ""
    if geometry.get("type") == "Polygon":
        ring = " ".join(f"{x},{y}" for x, y in points)
        shape = (
            f'<polygon points="{ring}" fill="{color}" fill-opacity="0.72" '
            f'stroke="{color}" stroke-opacity="0.95" stroke-width="1"/>'
        )
    elif geometry.get("type") == "LineString":
        ring = " ".join(f"{x},{y}" for x, y in points)
        width = 2.2 if kind == "path" else 1.4
        opacity = 0.55 if kind == "path" else 0.7
        shape = (
            f'<polyline points="{ring}" fill="none" stroke="{color}" '
            f'stroke-opacity="{opacity}" stroke-width="{width}" stroke-linecap="round"/>'
        )
    elif geometry.get("type") == "Point":
        cx, cy = points[0]
        shape = f'<circle cx="{cx}" cy="{cy}" r="3.4" fill="{color}" fill-opacity="0.9"/>'
    if not shape:
        return ""
    return shape


LABEL_PRIORITY: Sequence[str] = ("stage", "medical", "info", "wc", "water", "food", "charging", "bar")
LABEL_FONT_SIZE = 11
LABEL_WIDTH_PER_CHAR = 6.1
LEGEND_KINDS: Sequence[str] = ("stage", "food", "bar", "wc", "medical", "water")


def label_features(features: Sequence[dict]) -> List[str]:
    """Place labels greedily, skipping any that would overlap one already placed."""
    candidates = sorted(
        (f for f in features
         if ((f.get("properties") or {}).get("kind") or "") in LABEL_KINDS
         and (f.get("properties") or {}).get("name")),
        key=lambda f: LABEL_PRIORITY.index(((f.get("properties") or {}).get("kind"))),
    )
    placed: List[Tuple[float, float, float, float]] = []
    out: List[str] = []
    for feature in candidates:
        properties = feature["properties"]
        kind = properties["kind"]
        points = coords_of(feature["geometry"])
        if not points:
            continue
        cx, cy = centroid(points)
        text = saxutils.escape(str(properties["name"]))
        width = len(str(properties["name"])) * LABEL_WIDTH_PER_CHAR
        height = LABEL_FONT_SIZE + 2
        offsets = ((6, -4), (6, 11), (6, -19), (-width - 6, -4), (-width - 6, 11), (6, 26))
        for dx, dy in offsets:
            box = (cx + dx, cy + dy - height, cx + dx + width, cy + dy)
            if any(box[0] < p[2] and p[0] < box[2] and box[1] < p[3] and p[1] < box[3] for p in placed):
                continue
            placed.append(box)
            weight = "750" if kind == "stage" else "600"
            out.append(
                f'<text x="{round(cx + dx, 2)}" y="{round(cy + dy, 2)}" font-size="{LABEL_FONT_SIZE}" '
                f'font-weight="{weight}" fill="{FOREGROUND_HEX}" stroke="{BACKGROUND_HEX}" stroke-width="3" '
                f'paint-order="stroke" stroke-linejoin="round">{text}</text>'
            )
            break
    return out


def legend(features: Sequence[dict]) -> str:
    """Compact key for the kinds a judge is most likely to look for, bottom-left."""
    present = [k for k in LEGEND_KINDS if any(((f.get("properties") or {}).get("kind")) == k for f in features)]
    if not present:
        return ""
    x0, y0 = 14, CANVAS_HEIGHT - 150
    rows = []
    for index, kind in enumerate(present):
        y = y0 + index * 17
        rows.append(
            f'<rect x="{x0}" y="{y - 8}" width="9" height="9" rx="2" fill="{PALETTE[kind]}"/>'
            f'<text x="{x0 + 15}" y="{y}" font-size="11" fill="{FOREGROUND_HEX}">{KIND_LABELS[kind]}</text>'
        )
    return "  <g>" + "".join(rows) + "</g>"

def render(fixture: dict) -> str:
    features = [f for f in fixture.get("features") or [] if (f.get("geometry") or {}).get("type")]
    ordered: List[dict] = []
    for kind in DRAW_ORDER:
        ordered.extend(f for f in features if ((f.get("properties") or {}).get("kind") or "") == kind)
    known = {id(f) for f in ordered}
    ordered.extend(f for f in features if id(f) not in known)

    shapes = [render_feature(f) for f in ordered]
    body = "\n".join("    " + shape for shape in shapes if shape)
    labels = "\n".join("    " + label for label in label_features(ordered))
    polygons = sum(1 for f in ordered if f["geometry"]["type"] == "Polygon")
    lines = sum(1 for f in ordered if f["geometry"]["type"] == "LineString")
    points = sum(1 for f in ordered if f["geometry"]["type"] == "Point")

    return f"""<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {CANVAS_WIDTH} {CANVAS_HEIGHT}" width="{CANVAS_WIDTH}" height="{CANVAS_HEIGHT}" role="img" aria-labelledby="venue-map-title venue-map-desc">
  <title id="venue-map-title">LinkUp offline festival map</title>
  <desc id="venue-map-desc">Rendered from fixtures/map/nibiru.geojson, the same venue data the app draws in 2D and 3D: {polygons} areas and buildings, {lines} paths, {points} point features.</desc>
  <!-- Generated by tools/showcase/render_venue_map.py from fixtures/map/nibiru.geojson. Do not edit by hand. -->
  <rect x="0" y="0" width="{CANVAS_WIDTH}" height="{CANVAS_HEIGHT}" fill="{BACKGROUND_HEX}"/>
{body}
{labels}
{legend(features)}
  <text x="14" y="{CANVAS_HEIGHT - 12}" font-size="10" fill="{FOREGROUND_HEX}" fill-opacity="0.75" stroke="{BACKGROUND_HEX}" stroke-width="2.5" paint-order="stroke">{saxutils.escape(ATTRIBUTION)}</text>
</svg>
"""


def build(fixture_path: Path = FIXTURE_PATH) -> str:
    fixture = json.loads(fixture_path.read_text(encoding="utf-8"))
    svg = render(fixture)
    size = len(svg.encode("utf-8"))
    if size > MAX_SVG_BYTES:
        raise SystemExit(f"rendered SVG is {size} bytes, over the {MAX_SVG_BYTES} byte cap")
    if "http://" in svg.replace('xmlns="http://www.w3.org/2000/svg"', ""):
        raise SystemExit("rendered SVG contains an http reference")
    return svg


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Render fixtures/map/nibiru.geojson to a static SVG.")
    parser.add_argument("--check", action="store_true", help="compare against the committed SVGs instead of writing")
    parser.add_argument("--out", type=Path, action="append", help="write only to these paths (default: both judge pages)")
    args = parser.parse_args(argv)

    svg = build().encode("utf-8")
    targets = args.out or list(OUTPUT_PATHS)

    if args.check:
        failures = []
        for path in targets:
            if not path.exists():
                failures.append(f"{path.relative_to(REPO_ROOT)}: missing")
            elif path.read_bytes() != svg:
                failures.append(f"{path.relative_to(REPO_ROOT)}: stale, re-run without --check")
        for path in failures:
            print(f"FAIL {path}", file=sys.stderr)
        if failures:
            return 1
        print(f"ok: {len(targets)} file(s) up to date, {len(svg)} bytes")
        return 0

    for path in targets:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(svg)
        print(f"wrote {path.relative_to(REPO_ROOT)} ({len(svg)} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
