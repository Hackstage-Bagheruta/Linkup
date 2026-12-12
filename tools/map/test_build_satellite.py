#!/usr/bin/env python3
"""Unit tests for tools/map/build_satellite.py (SAT-2a offline satellite asset)."""

from __future__ import annotations

import json
import shutil
import sys
import tempfile
import unittest
from pathlib import Path

MAP_TOOLS_DIR = Path(__file__).resolve().parent
if str(MAP_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(MAP_TOOLS_DIR))

import build_satellite as bs  # noqa: E402


class SatelliteAssetContractTests(unittest.TestCase):
    def test_committed_asset_passes_offline_check(self) -> None:
        errors = bs.check_assets()
        self.assertEqual(errors, [], f"Expected zero errors, got: {errors}")

    def test_bbox_matches_nibiru_geojson_plus_200m(self) -> None:
        west, south, east, north = bs.compute_geojson_bbox(bs.GEOJSON_PATH, 200.0)
        # Costinesti / Nibiru coastal bounds sanity + exact margin expansion
        self.assertGreater(west, 28.60)
        self.assertLess(east, 28.67)
        self.assertGreater(south, 43.94)
        self.assertLess(north, 43.99)
        self.assertLess(west, east)
        self.assertLess(south, north)

        meta = json.loads((bs.OUT_DIR / bs.META_FILENAME).read_text(encoding="utf-8"))
        self.assertEqual(meta["bbox"], [west, south, east, north])
        self.assertEqual(
            meta["coordinates"],
            [[west, north], [east, north], [east, south], [west, south]],
        )

    def test_web_mercator_and_utm35n_math(self) -> None:
        lon, lat = 28.642998, 43.964269  # Nibiru center
        mx, my = bs.lonlat_to_mercator(lon, lat)
        lon2, lat2 = bs.mercator_to_lonlat(mx, my)
        self.assertAlmostEqual(lon, lon2, places=9)
        self.assertAlmostEqual(lat, lat2, places=9)

        # Zone 35N (central meridian 27E): Costinesti is ~131.8 km east of 27E -> E ~ 631,800, N ~ 4,869,200
        easting, northing = bs.lonlat_to_utm(lon, lat, 35)
        self.assertTrue(631000.0 < easting < 633000.0, f"Unexpected UTM35N easting {easting}")
        self.assertTrue(4868000.0 < northing < 4871000.0, f"Unexpected UTM35N northing {northing}")

    def test_jpeg_dimension_parser(self) -> None:
        img_bytes = (bs.OUT_DIR / bs.IMAGE_FILENAME).read_bytes()
        w, h = bs.read_jpeg_dimensions(img_bytes)
        meta = json.loads((bs.OUT_DIR / bs.META_FILENAME).read_text(encoding="utf-8"))
        self.assertEqual((w, h), (meta["width"], meta["height"]))
        self.assertLessEqual(len(img_bytes), bs.MAX_IMAGE_BYTES)

        with self.assertRaises(ValueError):
            bs.read_jpeg_dimensions(b"not-a-jpeg")

    def test_rejects_tampered_hash_http_url_and_bad_attribution(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            for fname in (bs.IMAGE_FILENAME, bs.META_FILENAME, bs.ATTRIBUTION_FILENAME):
                shutil.copy2(bs.OUT_DIR / fname, tmp_dir / fname)

            self.assertEqual(bs.check_assets(out_dir=tmp_dir), [])

            meta_path = tmp_dir / bs.META_FILENAME
            meta = json.loads(meta_path.read_text(encoding="utf-8"))

            # Tampered hash + http URL + bad attribution + drifted corner + wrong scene
            bad = dict(meta)
            bad["sha256"] = "0" * 64
            bad["attribution"] = "Wrong attribution"
            bad["scene_id"] = "ESRI_WORLD_IMAGERY"
            bad["bbox"] = [meta["bbox"][0] + 0.01, *meta["bbox"][1:]]
            bad["debug_url"] = "https://example.invalid/tile.jpg"
            meta_path.write_text(json.dumps(bad), encoding="utf-8")

            errs = bs.check_assets(out_dir=tmp_dir)
            joined = "\n".join(errs)
            self.assertIn("http:// or https://", joined)
            self.assertIn("sha256 mismatch", joined)
            self.assertIn("bbox[0] drift", joined)
            self.assertIn("Copernicus Sentinel-2 L2A", joined)
            self.assertIn("attribution must be", joined)

    def test_rejects_missing_attribution_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_dir = Path(tmp)
            for fname in (bs.IMAGE_FILENAME, bs.META_FILENAME):
                shutil.copy2(bs.OUT_DIR / fname, tmp_dir / fname)
            errs = bs.check_assets(out_dir=tmp_dir)
            self.assertTrue(any("Missing attribution file" in e for e in errs))


if __name__ == "__main__":
    unittest.main()
