#!/usr/bin/env python3
"""Unit tests for tools/map/build_venues.py (VENUE-HALO, 923ef7dc)."""

from __future__ import annotations

import json
import sys
import unittest
from pathlib import Path

MAP_TOOLS_DIR = Path(__file__).resolve().parent
if str(MAP_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(MAP_TOOLS_DIR))

import build_venues as bv  # noqa: E402


class VenueHaloBuilderTests(unittest.TestCase):
    def test_committed_halo_and_venues_pass_check(self) -> None:
        self.assertEqual(bv.main(["--check"]), 0)

    def test_halo_geojson_contains_required_pois_and_closed_rings(self) -> None:
        doc = json.loads(bv.HALO_GEOJSON_PATH.read_text(encoding="utf-8"))
        self.assertEqual(doc["type"], "FeatureCollection")
        self.assertEqual(doc["metadata"]["map_v"], 1)
        self.assertEqual(doc["metadata"]["venue"], "Sala Halo")
        kinds = {f["properties"]["kind"] for f in doc["features"]}
        for required in ("area", "stage", "bar", "food", "tent", "entrance", "exit", "info", "wc", "medical", "water", "charging", "path", "fence"):
            self.assertIn(required, kinds, f"Expected kind '{required}' in halo.geojson")

        for f in doc["features"]:
            if f["geometry"]["type"] == "Polygon":
                ring = f["geometry"]["coordinates"][0]
                self.assertGreaterEqual(len(ring), 4)
                self.assertEqual(ring[0], ring[-1])

    def test_parametric_relocation_moves_all_features_cleanly(self) -> None:
        nibiru_doc = json.loads(bv.NIBIRU_GEOJSON_PATH.read_text(encoding="utf-8"))
        # Simulate real coordinates supplied later (e.g. Constanta / Cluj)
        relocated = bv.build_halo_geojson(center_lon=23.591423, center_lat=46.771210, is_placeholder=False)
        venues = bv.build_venues_doc(nibiru_doc, relocated, halo_placeholder=False)
        self.assertEqual(bv.validate_halo_and_venues(relocated, venues), [])
        self.assertEqual(relocated["metadata"]["layout"], "verified")
        halo_entry = next(v for v in venues["venues"] if v["id"] == "halo")
        self.assertFalse(halo_entry["is_placeholder_location"])
        self.assertAlmostEqual(halo_entry["center"][0], 23.591423, places=6)
        self.assertAlmostEqual(halo_entry["center"][1], 46.771210, places=6)

    def test_zero_http_urls_in_venues_and_halo(self) -> None:
        for p in (bv.HALO_GEOJSON_PATH, bv.VENUES_JSON_PATH):
            txt = p.read_text(encoding="utf-8")
            self.assertNotIn("http://", txt)
            self.assertNotIn("https://", txt)


class BeachPleaseBuilderTests(unittest.TestCase):
    """REPORT-3VENUES (task 4a5e5911): the third venue, derived from our own OSM copy."""

    def setUp(self) -> None:
        self.osm = json.loads(bv.OSM_EXPORT_PATH.read_text(encoding="utf-8"))
        self.venues = json.loads(bv.VENUES_JSON_PATH.read_text(encoding="utf-8"))
        self.beach = next(v for v in self.venues["venues"] if v["id"] == "beach_please")
        self.nibiru = next(v for v in self.venues["venues"] if v["id"] == "nibiru")

    def test_selection_bbox_is_the_sand_polygon_plus_the_documented_margin(self) -> None:
        sand = bv.osm_way_ring(self.osm, bv.BEACH_PLEASE_SAND_WAY)
        self.assertEqual(self.beach["bbox"], bv.ring_bbox(sand))
        self.assertEqual(
            self.beach["selection_bbox"],
            bv.expand_bbox(bv.ring_bbox(sand), bv.BEACH_PLEASE_SELECTION_MARGIN_M),
        )
        # The center is the sand's own area centroid, not a hand-typed pair.
        self.assertEqual(self.beach["center"], bv.ring_area_centroid(sand))
        self.assertFalse(self.beach["is_placeholder_location"])

    def test_beach_please_is_nested_inside_nibiru_and_says_so(self) -> None:
        outer, inner = self.nibiru["selection_bbox"], self.beach["selection_bbox"]
        self.assertTrue(outer[0] < inner[0] and outer[1] < inner[1])
        self.assertTrue(inner[2] < outer[2] and inner[3] < outer[3])
        area = lambda b: (b[2] - b[0]) * (b[3] - b[1])  # noqa: E731
        self.assertLess(area(inner), area(outer) / 10.0, "beach_please must be the tighter box")

    def test_beach_box_never_reaches_a_nibiru_stage_footprint(self) -> None:
        nibiru_doc = json.loads(bv.NIBIRU_GEOJSON_PATH.read_text(encoding="utf-8"))
        box = self.beach["selection_bbox"]
        stage_points = [
            (lon, lat)
            for feature in nibiru_doc["features"]
            if (feature["properties"] or {}).get("kind") == "stage"
            for lon, lat in bv._iter_lonlat(feature["geometry"]["coordinates"])
        ]
        self.assertGreaterEqual(len(stage_points), 8, "expected both Nibiru stage footprints")
        inside = [p for p in stage_points if box[0] <= p[0] <= box[2] and box[1] <= p[1] <= box[3]]
        self.assertEqual(inside, [], f"beach_please box swallowed stage points: {inside}")

    def test_missing_osm_way_or_node_fails_loudly(self) -> None:
        with self.assertRaises(ValueError):
            bv.osm_way_ring(self.osm, 1)
        truncated = {"elements": [e for e in self.osm["elements"] if not (e.get("type") == "way" and e["id"] == bv.BEACH_PLEASE_SAND_WAY)]}
        with self.assertRaises(ValueError):
            bv.osm_way_ring(truncated, bv.BEACH_PLEASE_SAND_WAY)
        missing_node = {
            "elements": [
                {"type": "way", "id": bv.BEACH_PLEASE_SAND_WAY, "nodes": [1, 2, 3, 1]},
                {"type": "node", "id": 1, "lat": 43.96, "lon": 28.64},
            ]
        }
        with self.assertRaises(ValueError):
            bv.osm_way_ring(missing_node, bv.BEACH_PLEASE_SAND_WAY)

    def test_validation_rejects_a_beach_box_that_escapes_nibiru_or_eats_a_stage(self) -> None:
        nibiru_doc = json.loads(bv.NIBIRU_GEOJSON_PATH.read_text(encoding="utf-8"))
        widened = json.loads(json.dumps(self.venues))
        entry = next(v for v in widened["venues"] if v["id"] == "beach_please")
        entry["selection_bbox"] = [28.5, 43.9, 28.7, 44.0]  # escapes nibiru
        errors = bv.validate_halo_and_venues({"features": []}, widened, nibiru_doc)
        self.assertTrue(any("must stay inside nibiru" in e for e in errors), errors)

        # Derive the box from the stage that is actually in the fixture instead of hard-coding a
        # coordinate: the stage footprints are POI data (tools/map/poi_plan.json) and move when the
        # plan changes, while this assertion is about the P2.11 rule, not about where a stage sits.
        staged = json.loads(json.dumps(self.venues))
        entry = next(v for v in staged["venues"] if v["id"] == "beach_please")
        stage = next(f for f in nibiru_doc["features"] if (f.get("properties") or {}).get("kind") == "stage")
        ring = stage["geometry"]["coordinates"][0]
        pad = 2e-4  # a few metres, so the box certainly covers the whole footprint
        entry["selection_bbox"] = [
            min(p[0] for p in ring) - pad,
            min(p[1] for p in ring) - pad,
            max(p[0] for p in ring) + pad,
            max(p[1] for p in ring) + pad,
        ]
        errors = bv.validate_halo_and_venues({"features": []}, staged, nibiru_doc)
        self.assertTrue(any("must not reach the festival stages" in e for e in errors), errors)


if __name__ == "__main__":
    unittest.main()
