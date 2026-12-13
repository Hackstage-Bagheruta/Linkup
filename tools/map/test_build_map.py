#!/usr/bin/env python3
"""Unit tests for tools/map/build_map.py MAP-v1 pipeline and validation rules."""

from __future__ import annotations

import copy
import json
import sys
import unittest
from pathlib import Path

MAP_TOOLS_DIR = Path(__file__).resolve().parent
if str(MAP_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(MAP_TOOLS_DIR))

import build_map  # noqa: E402


def _minimal_valid_doc() -> dict:
    return {
        "type": "FeatureCollection",
        "metadata": {
            "map_v": 1,
            "venue": "NIBIRU Test",
            "layout": "approximate",
            "center": [28.642998, 43.964269],
            "bearing_deg": 0,
            "default_zoom": 16.5,
            "attribution": "© OpenStreetMap contributors",
            "generated_from": "unit-test",
        },
        "features": [
            {
                "type": "Feature",
                "id": "stage-main",
                "properties": {
                    "id": "stage-main",
                    "kind": "stage",
                    "name": "Main Stage",
                    "stage": "Main Stage",
                    "height_m": 8,
                },
                "geometry": {
                    "type": "Polygon",
                    "coordinates": [
                        [
                            [28.6425, 43.9656],
                            [28.6435, 43.9656],
                            [28.6435, 43.9660],
                            [28.6425, 43.9660],
                            [28.6425, 43.9656],
                        ]
                    ],
                },
            },
            {
                "type": "Feature",
                "id": "stage-garden",
                "properties": {
                    "id": "stage-garden",
                    "kind": "stage",
                    "name": "Garden Stage",
                    "stage": "Garden Stage",
                    "height_m": 8,
                },
                "geometry": {
                    "type": "Polygon",
                    "coordinates": [
                        [
                            [28.6448, 43.9628],
                            [28.6455, 43.9628],
                            [28.6455, 43.9632],
                            [28.6448, 43.9632],
                            [28.6448, 43.9628],
                        ]
                    ],
                },
            },
            {
                "type": "Feature",
                "id": "wc-1",
                "properties": {
                    "id": "wc-1",
                    "kind": "wc",
                    "name": "WC",
                    "height_m": 2.5,
                },
                "geometry": {"type": "Point", "coordinates": [28.642, 43.964]},
            },
        ],
    }


class BuildMapTests(unittest.TestCase):
    STAGES = ["Main Stage", "Garden Stage"]

    def test_committed_nibiru_geojson_passes_check(self):
        rc = build_map.main(["--check"])
        self.assertEqual(rc, 0)

    def test_valid_minimal_doc_has_zero_errors(self):
        errs = build_map.validate_map_v1(_minimal_valid_doc(), self.STAGES)
        self.assertEqual(errs, [])

    def test_rejects_invalid_kind(self):
        doc = _minimal_valid_doc()
        doc["features"][2]["properties"]["kind"] = "rollercoaster"
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("invalid kind" in e for e in errs), errs)

    def test_rejects_duplicate_feature_id(self):
        doc = _minimal_valid_doc()
        dup = copy.deepcopy(doc["features"][2])
        doc["features"].append(dup)
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("duplicate feature id" in e for e in errs), errs)

    def test_rejects_stage_name_not_in_widget_seed(self):
        doc = _minimal_valid_doc()
        doc["features"][0]["properties"]["stage"] = "Unknown Stage"
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("must match one of widget-seed stages" in e for e in errs), errs)

    def test_rejects_missing_widget_seed_stage(self):
        doc = _minimal_valid_doc()
        doc["features"] = [f for f in doc["features"] if f["id"] != "stage-garden"]
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("missing stage features" in e for e in errs), errs)

    def test_rejects_stage_property_on_non_stage_kind(self):
        doc = _minimal_valid_doc()
        doc["features"][2]["properties"]["stage"] = "Main Stage"
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("only allowed when kind == 'stage'" in e for e in errs), errs)

    def test_rejects_unclosed_polygon_ring(self):
        doc = _minimal_valid_doc()
        doc["features"][0]["geometry"]["coordinates"][0][-1] = [28.6426, 43.9656]
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("not closed" in e for e in errs), errs)

    def test_rejects_wrong_geometry_type_for_kind(self):
        doc = _minimal_valid_doc()
        doc["features"][0]["geometry"] = {"type": "Point", "coordinates": [28.643, 43.965]}
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("does not allow geometry" in e for e in errs), errs)

    def test_rejects_size_over_300kb(self):
        doc = _minimal_valid_doc()
        errs = build_map.validate_map_v1(doc, self.STAGES, raw_size_bytes=build_map.MAX_GEOJSON_BYTES + 1)
        self.assertTrue(any("exceeds cap" in e for e in errs), errs)

    def test_rejects_unrounded_coordinates(self):
        doc = _minimal_valid_doc()
        doc["features"][2]["geometry"]["coordinates"] = [28.642123456, 43.964]
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("exceeds 6 decimal places" in e for e in errs), errs)

    def test_rejects_missing_osm_attribution(self):
        doc = _minimal_valid_doc()
        doc["metadata"]["attribution"] = "No Attribution"
        errs = build_map.validate_map_v1(doc, self.STAGES)
        self.assertTrue(any("OpenStreetMap contributors" in e for e in errs), errs)

    def test_corrections_add_replace_delete(self):
        osm_doc = {
            "elements": [
                {"type": "node", "id": 1, "lon": 28.6420001, "lat": 43.9640001, "tags": {"entrance": "yes", "name": "Old Gate"}},
                {"type": "node", "id": 2, "lon": 28.6430001, "lat": 43.9640001, "tags": {"entrance": "yes", "name": "Temp Gate"}},
            ]
        }
        corrections_doc = {
            "type": "FeatureCollection",
            "features": [
                {
                    "type": "Feature",
                    "properties": {"op": "replace", "id": "osm-node-1", "kind": "entrance", "name": "Renamed Main Gate"},
                    "geometry": None,
                },
                {
                    "type": "Feature",
                    "properties": {"op": "delete", "id": "osm-node-2"},
                    "geometry": None,
                },
                {
                    "type": "Feature",
                    "properties": {"op": "add", "id": "medical-1", "kind": "medical", "name": "First Aid"},
                    "geometry": {"type": "Point", "coordinates": [28.64251234, 43.96451234]},
                },
            ],
        }
        doc = build_map.build_map_document(osm_doc, corrections_doc)
        by_id = {f["id"]: f for f in doc["features"]}
        self.assertIn("osm-node-1", by_id)
        self.assertEqual(by_id["osm-node-1"]["properties"]["name"], "Renamed Main Gate")
        self.assertNotIn("osm-node-2", by_id)
        self.assertIn("medical-1", by_id)
        self.assertEqual(by_id["medical-1"]["properties"]["height_m"], 2.5)
        self.assertEqual(by_id["medical-1"]["geometry"]["coordinates"], [28.642512, 43.964512])


if __name__ == "__main__":
    unittest.main(verbosity=2)
