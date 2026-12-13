#!/usr/bin/env python3
"""Tests for tools/showcase/render_venue_map.py.

Two jobs: prove the generated SVGs are current and identical, and prove they
cannot silently drift from the app palette or from the report map projection
they are supposed to match.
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
WEB_DEMO_HTML = REPO_ROOT / "web-demo" / "index.html"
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


class ProjectionParityTest(unittest.TestCase):
    """The report pins are placed with project() in the demo, so the bounds must agree."""

    def test_bounds_and_canvas_match_the_web_demo(self):
        html = WEB_DEMO_HTML.read_text(encoding="utf-8")
        bounds_line = re.search(r"const bounds = \{ minX: ([\d.]+), maxX: ([\d.]+), minY: ([\d.]+), maxY: ([\d.]+) \};", html)
        self.assertIsNotNone(bounds_line, "projection bounds line not found in web-demo/index.html")
        min_x, max_x, min_y, max_y = (float(value) for value in bounds_line.groups())
        self.assertEqual(
            {"minX": min_x, "maxX": max_x, "minY": min_y, "maxY": max_y},
            render_venue_map.BOUNDS,
        )
        self.assertTrue(f"const pad = {render_venue_map.PAD_X};" in html, "horizontal pad drift")
        self.assertTrue(f"const y = {render_venue_map.TOP_Y} +" in html, "top margin drift")
        self.assertTrue(f"* {render_venue_map.MAP_HEIGHT};" in html, "vertical span drift")
        width, height = render_venue_map.CANVAS_WIDTH, render_venue_map.CANVAS_HEIGHT
        self.assertTrue(f'viewBox="0 0 {width} {height}"' in html, "canvas size drift")
        self.assertTrue(f"({width} - pad * 2)" in html, "horizontal span drift")


class GeneratedAssetTest(unittest.TestCase):
    def test_committed_copies_are_current(self):
        expected = render_venue_map.build().encode("utf-8")
        for path in render_venue_map.OUTPUT_PATHS:
            self.assertTrue(path.exists(), f"{path} is missing")
            self.assertEqual(path.read_bytes(), expected, f"{path} is stale; re-run tools/showcase/render_venue_map.py")

    def test_the_two_copies_are_byte_identical(self):
        first, second = (path.read_bytes() for path in render_venue_map.OUTPUT_PATHS)
        self.assertEqual(first, second)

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

    def test_web_demo_uses_the_generated_map(self):
        html = WEB_DEMO_HTML.read_text(encoding="utf-8")
        self.assertTrue('href="assets/venue-map.svg"' in html, "web demo does not use the generated map")
        self.assertTrue((WEB_DEMO_HTML.parent / "assets" / "venue-map.svg").exists())

    def test_no_official_poster_anywhere(self):
        for page in (SHOWCASE_HTML, WEB_DEMO_HTML):
            text = page.read_text(encoding="utf-8")
            self.assertNotIn("nibiru-map", text, f"{page.name} still references the official poster")
            self.assertNotIn("data:image/jpeg;base64", text, f"{page.name} still embeds the poster as a data URI")
        self.assertFalse(
            (REPO_ROOT / "judges-showcase" / "assets" / "nibiru-map.jpg").exists(),
            "the official poster file must not be in the tree",
        )

    def test_pages_load_no_remote_assets(self):
        for page in (SHOWCASE_HTML, WEB_DEMO_HTML):
            text = page.read_text(encoding="utf-8")
            self.assertIsNone(re.search(r'(src|href)="https?://', text), f"{page.name} loads a remote asset")


if __name__ == "__main__":
    unittest.main(verbosity=2)
