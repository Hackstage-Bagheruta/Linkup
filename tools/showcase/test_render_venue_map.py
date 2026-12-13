#!/usr/bin/env python3
"""Tests for tools/showcase/render_venue_map.py.

Two jobs: prove the generated SVG is current, and prove it cannot silently
drift from the app palette or from the organizer-desk projection it is supposed
to match.
"""

from __future__ import annotations

import json
import re
import sys
import unittest
import xml.etree.ElementTree as ElementTree
from pathlib import Path

SHOWCASE_TOOLS_DIR = Path(__file__).resolve().parent
if str(SHOWCASE_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(SHOWCASE_TOOLS_DIR))

import render_venue_map  # noqa: E402

REPO_ROOT = render_venue_map.REPO_ROOT
SHOWCASE_HTML = REPO_ROOT / "judges-showcase" / "index.html"
DESK_JS = REPO_ROOT / "organizer-web" / "app.js"
DESK_DOMAIN_JS = REPO_ROOT / "organizer-web" / "domain.js"
DESK_HTML = REPO_ROOT / "organizer-web" / "index.html"
KOTLIN_PALETTE = REPO_ROOT / "android" / "app" / "src" / "main" / "java" / "org" / "linkup" / "app" / "map" / "MapPalette.kt"
SWIFT_PALETTE = REPO_ROOT / "ios" / "LinkUp" / "Map" / "FestivalMapData.swift"
SVG_NS = "{http://www.w3.org/2000/svg}"


# Kotlin spells the area color as AREA_DARK_HEX because it is theme dependent.
KOTLIN_KIND_ALIASES = {"area": "area_dark"}


def kotlin_palette() -> dict:
    text = KOTLIN_PALETTE.read_text(encoding="utf-8")
    return {name.lower(): value for name, value in re.findall(r'const val ([A-Z_]+)_HEX = "(#[0-9A-Fa-f]{6})"', text)}


def swift_palette() -> dict:
    text = SWIFT_PALETTE.read_text(encoding="utf-8")
    return {kind.lower(): value for kind, value in re.findall(r'case \.(\w+): return "(#[0-9A-Fa-f]{6})"', text)}


class PaletteParityTest(unittest.TestCase):
    def test_every_kind_matches_the_android_palette(self):
        kotlin = kotlin_palette()
        for kind, hex_value in render_venue_map.PALETTE.items():
            name = KOTLIN_KIND_ALIASES.get(kind, kind)
            self.assertTrue(name in kotlin, f"{name} missing from {KOTLIN_PALETTE.name}")
            self.assertEqual(kotlin[name], hex_value, f"palette drift for {kind}")

    def test_every_kind_matches_the_ios_palette(self):
        swift = swift_palette()
        for kind, hex_value in render_venue_map.PALETTE.items():
            self.assertTrue(kind in swift, f"{kind} missing from {SWIFT_PALETTE.name}")
            self.assertEqual(swift[kind], hex_value, f"palette drift for {kind}")

    def test_background_matches_the_app_background(self):
        self.assertEqual(kotlin_palette()["bg_dark"], render_venue_map.BACKGROUND_HEX)

    def test_offscreen_kinds_are_covered(self):
        self.assertEqual(set(render_venue_map.PALETTE), set(render_venue_map.DRAW_ORDER))


def fixture_bbox() -> dict:
    """The lon/lat extent of the committed map fixture — the box `mapProjection()` derives."""
    fixture = json.loads(render_venue_map.FIXTURE_PATH.read_text(encoding="utf-8"))

    def walk(coords) -> list:
        if not coords:
            return []
        if isinstance(coords[0], (int, float)):
            return [tuple(coords)]
        out = []
        for item in coords:
            out.extend(walk(item))
        return out

    points = []
    for feature in fixture.get("features", []):
        points.extend(walk((feature.get("geometry") or {}).get("coordinates")))
    if not points:
        raise AssertionError("fixtures/map/nibiru.geojson has no coordinates")
    lons = [point[0] for point in points]
    lats = [point[1] for point in points]
    return {"minX": min(lons), "maxX": max(lons), "minY": min(lats), "maxY": max(lats)}


class ProjectionParityTest(unittest.TestCase):
    """The desk draws its report pins by projecting this same fixture, so the boxes must agree."""

    def test_bounds_and_canvas_match_the_organizer_desk(self):
        # The desk no longer carries a literal `const bounds = {...}` to grep for: since 5be1f4b it
        # derives the box from the feature geometry inside mapProjection() (organizer-web/domain.js).
        # So the bounds invariant is asserted where it now lives — the projection frame must equal the
        # committed fixture's extent, exactly. This is the part that must never drift.
        js = DESK_JS.read_text(encoding="utf-8")
        self.assertIn("mapProjection(features", js, "the desk stopped projecting the fixtures it draws")
        self.assertEqual(
            fixture_bbox(),
            render_venue_map.BOUNDS,
            "projection bounds drift vs fixtures/map/nibiru.geojson",
        )

        # These are the showcase renderer's own canvas constants now (the desk gets its vertical
        # framing from mapProjection's centring, not from named literals), so assert they are
        # self-consistent instead of grepping app.js for text that no longer exists.
        self.assertEqual(
            render_venue_map.PAD_X_TOTAL,
            render_venue_map.PAD_X * 2,
            "PAD_X_TOTAL must stay derived from PAD_X, never a second literal",
        )
        self.assertLessEqual(
            render_venue_map.TOP_Y + render_venue_map.MAP_HEIGHT,
            render_venue_map.CANVAS_HEIGHT,
            "the map must fit inside the canvas vertically",
        )
        self.assertLess(
            render_venue_map.PAD_X_TOTAL,
            render_venue_map.CANVAS_WIDTH,
            "the pad must leave a positive horizontal span",
        )

    def test_pad_matches_the_desk_call_site_and_not_the_library_default(self):
        # THE RULE (task 31957869): the desk's CALL SITE is the truth. app.js passes `padding`
        # explicitly; domain.js keeps a different number as the library default for other callers.
        # The shipped map is drawn with the call-site value, so the generated art must use it too —
        # and the library default must NOT be moved to match (it is intentional, and not ours to move).
        # Both numbers are pinned, so neither can drift alone or in lockstep.
        js = DESK_JS.read_text(encoding="utf-8")
        call = re.search(r"mapProjection\(features,\s*\{[^}]*padding:\s*(\d+)", js)
        self.assertIsNotNone(
            call,
            "mapProjection call with an explicit padding not found in organizer-web/app.js",
        )
        desk_padding = int(call.group(1))
        self.assertEqual(desk_padding, 44, "the desk's call-site padding moved; confirm the art follows it")

        domain = DESK_DOMAIN_JS.read_text(encoding="utf-8")
        default = re.search(r"export function mapProjection\([^)]*padding = (\d+)", domain)
        self.assertIsNotNone(
            default,
            "mapProjection's library default not found in organizer-web/domain.js",
        )
        self.assertEqual(int(default.group(1)), 36, "mapProjection's library default changed; it is intentional")
        self.assertNotEqual(
            desk_padding,
            int(default.group(1)),
            "call site and library default are meant to differ; collapsing them hides the product choice",
        )

        self.assertEqual(
            render_venue_map.PAD_X,
            desk_padding,
            "render_venue_map.PAD_X must equal the desk's call-site padding, not the library default",
        )

    def test_canvas_matches_the_desk_page(self):
        html = DESK_HTML.read_text(encoding="utf-8")
        width, height = render_venue_map.CANVAS_WIDTH, render_venue_map.CANVAS_HEIGHT
        self.assertTrue(f'viewBox="0 0 {width} {height}"' in html, "canvas size drift")


class GeneratedAssetTest(unittest.TestCase):
    def test_committed_copy_is_current(self):
        expected = render_venue_map.build().encode("utf-8")
        for path in render_venue_map.OUTPUT_PATHS:
            self.assertTrue(path.exists(), f"{path} is missing")
            self.assertEqual(path.read_bytes(), expected, f"{path} is stale; re-run tools/showcase/render_venue_map.py")

    def test_check_mode_passes_on_the_committed_tree(self):
        self.assertEqual(render_venue_map.main(["--check"]), 0)

    def test_svg_is_well_formed_and_under_the_cap(self):
        path = render_venue_map.OUTPUT_PATHS[0]
        self.assertLess(path.stat().st_size, render_venue_map.MAX_SVG_BYTES)
        root = ElementTree.fromstring(path.read_text(encoding="utf-8"))
        self.assertEqual(root.tag, f"{SVG_NS}svg")
        self.assertIsNotNone(root.find(f"{SVG_NS}title"))
        self.assertIsNotNone(root.find(f"{SVG_NS}desc"))

    def test_every_fixture_feature_is_drawn(self):
        fixture = json.loads(render_venue_map.FIXTURE_PATH.read_text(encoding="utf-8"))
        root = ElementTree.fromstring(render_venue_map.build())
        polygons = sum(1 for f in fixture["features"] if f["geometry"]["type"] == "Polygon")
        lines = sum(1 for f in fixture["features"] if f["geometry"]["type"] == "LineString")
        points = sum(1 for f in fixture["features"] if f["geometry"]["type"] == "Point")
        self.assertEqual(len(root.findall(f"{SVG_NS}polygon")), polygons)
        self.assertEqual(len(root.findall(f"{SVG_NS}polyline")), lines)
        self.assertEqual(len(root.findall(f"{SVG_NS}circle")), points)

    def test_svg_has_no_remote_reference_and_carries_attribution(self):
        svg = render_venue_map.build()
        self.assertNotIn("href=", svg)
        self.assertNotIn("<image", svg)
        self.assertEqual(svg.count("http://"), 1)  # the SVG namespace only
        self.assertIn("OpenStreetMap contributors", svg)
        self.assertIn("ODbL", svg)

    def test_render_is_deterministic(self):
        self.assertEqual(render_venue_map.build(), render_venue_map.build())


class PageWiringTest(unittest.TestCase):
    def test_showcase_page_uses_the_generated_map(self):
        html = SHOWCASE_HTML.read_text(encoding="utf-8")
        self.assertTrue('src="assets/venue-map.svg"' in html, "showcase page does not use the generated map")
        self.assertTrue((SHOWCASE_HTML.parent / "assets" / "venue-map.svg").exists())

    def test_no_official_poster_anywhere(self):
        text = SHOWCASE_HTML.read_text(encoding="utf-8")
        self.assertNotIn("nibiru-map", text, "showcase page still references the official poster")
        self.assertNotIn("data:image/jpeg;base64", text, "showcase page still embeds a poster data URI")
        self.assertFalse(
            (REPO_ROOT / "judges-showcase" / "assets" / "nibiru-map.jpg").exists(),
            "the official poster file must not be in the tree",
        )
        for page in REPO_ROOT.glob("judges-showcase/**/*"):
            if page.suffix in {".html", ".css", ".md"}:
                body = page.read_text(encoding="utf-8")
                self.assertNotIn("nibiru-map", body, f"{page.name} still references the official poster")

    def test_pages_load_no_remote_assets(self):
        text = SHOWCASE_HTML.read_text(encoding="utf-8")
        self.assertIsNone(re.search(r'(src|href)="https?://', text), "showcase page loads a remote asset")


if __name__ == "__main__":
    unittest.main(verbosity=2)
