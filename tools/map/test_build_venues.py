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
        self.assertEqual(relocated["metadata"]["layout"], "schematic")
        halo_entry = next(v for v in venues["venues"] if v["id"] == "halo")
        self.assertFalse(halo_entry["is_placeholder_location"])
        self.assertAlmostEqual(halo_entry["center"][0], 23.591423, places=6)
        self.assertAlmostEqual(halo_entry["center"][1], 46.771210, places=6)

    def test_zero_http_urls_in_venues_and_halo(self) -> None:
        for p in (bv.HALO_GEOJSON_PATH, bv.VENUES_JSON_PATH):
            txt = p.read_text(encoding="utf-8")
            self.assertNotIn("http://", txt)
            self.assertNotIn("https://", txt)


if __name__ == "__main__":
    unittest.main()
