"""MAP-VENUE-OFFSET (task d0ee0db8): pins the numbers behind "we are inside the building but drawn outside".

What the field report says: the phones are physically inside the venue and the map draws them outside the venue
area. What these tests pin, so a future edit cannot quietly "fix" it in the wrong direction:

  1. The drawn venue area for `halo` is a SCHEMATIC rectangle, not a traced footprint: 59.9 m x 40.0 m, whose
     centroid is exactly the venue centre. Its area (2 396 m2) matches the venue's PUBLISHED indoor total
     (2 371 m2, universum.ro / Romania Insider 2025) to 1.1 %, which is why the sketch exists at all and why
     replacing it with a guessed shape would be a downgrade: the area is sourced, the shape is not.
  2. Because it is 40 m tall and centred on a public-listing pin, a person standing 25 m north of that pin -
     comfortably inside a 2 371 m2 venue - is DRAWN OUTSIDE the sketch by 5.0 m while still being admitted for
     reports, zones and venue selection. That is the reported symptom, reproduced as arithmetic.
  3. Admission is `selection_bbox` (about 1 058 m x 1 040 m), never the sketch. This is the invariant that must
     not be broken to make the drawing look right: shrinking admission to the sketch would start rejecting real
     reports from inside the building.
  4. The correction procedure is arithmetic, not a guess: a fix taken at a known point gives the offset directly,
     and two fixes at two known points give the corrected centre as their midpoint.

Run: python3 tools/map/test_measure_venue_offset.py
"""

from __future__ import annotations

import json
import math
import subprocess
import sys
import unittest
from pathlib import Path

TOOLS_MAP = Path(__file__).resolve().parent
REPO_ROOT = TOOLS_MAP.parents[1]
sys.path.insert(0, str(TOOLS_MAP))

import measure_venue_offset as mvo  # noqa: E402

VENUES = json.loads((REPO_ROOT / "fixtures" / "map" / "venues.json").read_text(encoding="utf-8"))
HALO = next(v for v in VENUES["venues"] if v["id"] == "halo")
HALO_RING = mvo.sketch_ring(HALO)

# Published provenance (see the module docstring): HALO Events Center total indoor area, and the planned
# outdoor terrace (universum.ro; Romania Insider 2025).
HALO_PUBLISHED_INDOOR_M2 = 2371.0
HALO_PUBLISHED_TERRACE_M2 = 2000.0


class SketchGeometry(unittest.TestCase):
    def test_halo_centroid_is_the_stored_centre_exactly(self):
        """No centre/polygon mismatch: the centre was derived from the rectangle, so the bug is not internal."""
        lons = [p[0] for p in HALO_RING]
        lats = [p[1] for p in HALO_RING]
        self.assertAlmostEqual((min(lons) + max(lons)) / 2, HALO["center"][0], places=9)
        self.assertAlmostEqual((min(lats) + max(lats)) / 2, HALO["center"][1], places=9)

    def test_halo_sketch_is_a_59_9_by_40_0_metre_rectangle(self):
        lons = [p[0] for p in HALO_RING]
        lats = [p[1] for p in HALO_RING]
        width = (max(lons) - min(lons)) * mvo.metres_per_deg_lon(HALO["center"][1])
        height = (max(lats) - min(lats)) * mvo.M_PER_DEG_LAT
        self.assertAlmostEqual(width, 59.9, delta=0.1)
        self.assertAlmostEqual(height, 40.0, delta=0.1)

    def test_halo_rendered_bbox_is_the_sketch_extent(self):
        """`bbox` is advertised as the rendered extent, so it must agree with the floor it draws."""
        lons = [p[0] for p in HALO_RING]
        lats = [p[1] for p in HALO_RING]
        west, south, east, north = HALO["bbox"]
        self.assertAlmostEqual(west, min(lons), places=6)
        self.assertAlmostEqual(south, min(lats), places=6)
        self.assertAlmostEqual(east, max(lons), places=6)
        self.assertAlmostEqual(north, max(lats), places=6)

    def test_sketch_area_matches_the_venues_published_indoor_area(self):
        """The area is sourced, the shape is invented: this test records which one is which."""
        area = mvo._ring_area_m2(HALO_RING)
        self.assertAlmostEqual(area, HALO_PUBLISHED_INDOOR_M2, delta=0.05 * HALO_PUBLISHED_INDOOR_M2)

    def test_the_sketch_cannot_cover_the_venues_published_extent(self):
        """Indoor + terrace is 4 371 m2 against a 2 396 m2 sketch, so parts of the venue MUST fall outside it.

        This is the structural half of the field report: it is not that the phones drifted, it is that the drawn
        shape is smaller than the venue it claims to be. It also means no centre shift can fix it alone - the
        shape has to grow or be replaced by a traced footprint.
        """
        area = mvo._ring_area_m2(HALO_RING)
        published = HALO_PUBLISHED_INDOOR_M2 + HALO_PUBLISHED_TERRACE_M2
        self.assertLess(area, published)
        self.assertLess(area / published, 0.6, "the sketch covers well under 60 % of the published venue extent")

    def test_halo_is_flagged_as_a_placeholder_location(self):
        """If this ever flips to False, somebody claimed a traced footprint for a schematic rectangle."""
        self.assertTrue(HALO["is_placeholder_location"])


class AdmissionIsNotTheSketch(unittest.TestCase):
    def test_admission_box_is_an_order_of_magnitude_larger_than_the_sketch(self):
        church = HALO["selection_bbox"]
        width = (church[2] - church[0]) * mvo.metres_per_deg_lon(HALO["center"][1])
        height = (church[3] - church[1]) * mvo.M_PER_DEG_LAT
        self.assertGreater(width, 1000.0)
        self.assertGreater(height, 1000.0)

    def test_a_fix_inside_the_building_is_admitted_even_when_the_sketch_misses_it(self):
        """The field report, as arithmetic: 25 m north of the pin is admission-IN, sketch-OUT by 5.0 m."""
        lat = HALO["center"][1] + 25.0 / mvo.M_PER_DEG_LAT
        result = mvo.measure(HALO["center"][0], lat, "halo")
        self.assertAlmostEqual(result["offset_north_m"], 25.0, delta=0.05)
        self.assertTrue(result["inside_admission_bbox"], "reports/zones must accept a fix inside the building")
        self.assertFalse(result["inside_drawn_sketch"], "and the sketch still draws it outside: the symptom")
        self.assertAlmostEqual(result["distance_outside_sketch_m"], 5.0, delta=0.1)

    def test_the_centre_is_inside_both(self):
        result = mvo.measure(HALO["center"][0], HALO["center"][1], "halo")
        self.assertTrue(result["inside_drawn_sketch"])
        self.assertTrue(result["inside_admission_bbox"])
        self.assertAlmostEqual(result["offset_distance_m"], 0.0, delta=1e-9)


class CorrectionIsArithmetic(unittest.TestCase):
    def test_a_second_known_fix_gives_the_corrected_centre_as_the_midpoint(self):
        """Two fixes at two known points: the centre is their midpoint. No guessing required."""
        lat_a = HALO["center"][1] + 10.0 / mvo.M_PER_DEG_LAT
        lat_b = HALO["center"][1] - 6.0 / mvo.M_PER_DEG_LAT
        centre_lat = (lat_a + lat_b) / 2
        _, _, distance, bearing = mvo.offset_metres(HALO["center"][0], HALO["center"][1], HALO["center"][0], centre_lat)
        self.assertAlmostEqual(distance, 2.0, delta=0.05)
        self.assertAlmostEqual(bearing, 0.0, delta=0.5)

    def test_offset_round_trips_in_all_four_quadrants(self):
        for east_m, north_m in ((30.0, 0.0), (-30.0, 0.0), (0.0, 20.0), (0.0, -20.0), (17.0, -23.0)):
            lat = HALO["center"][1] + north_m / mvo.M_PER_DEG_LAT
            lon = HALO["center"][0] + east_m / mvo.metres_per_deg_lon(HALO["center"][1])
            got_east, got_north, distance, _ = mvo.offset_metres(HALO["center"][0], HALO["center"][1], lon, lat)
            self.assertAlmostEqual(got_east, east_m, delta=0.05)
            self.assertAlmostEqual(got_north, north_m, delta=0.05)
            self.assertAlmostEqual(distance, math.hypot(east_m, north_m), delta=0.1)


class PolygonMath(unittest.TestCase):
    def test_point_in_ring_inside_and_outside(self):
        self.assertTrue(mvo.point_in_ring(HALO["center"][0], HALO["center"][1], HALO_RING))
        # 1 m beyond the east edge.
        east = max(p[0] for p in HALO_RING) + 1.0 / mvo.metres_per_deg_lon(HALO["center"][1])
        self.assertFalse(mvo.point_in_ring(east, HALO["center"][1], HALO_RING))

    def test_distance_to_ring_is_zero_on_the_boundary_and_grows_outward(self):
        east_edge = max(p[0] for p in HALO_RING)
        self.assertAlmostEqual(mvo.distance_to_ring_metres(east_edge, HALO["center"][1], HALO_RING), 0.0, delta=0.05)
        further = east_edge + 10.0 / mvo.metres_per_deg_lon(HALO["center"][1])
        self.assertAlmostEqual(mvo.distance_to_ring_metres(further, HALO["center"][1], HALO_RING), 10.0, delta=0.05)

    def test_in_bbox_is_inclusive_on_every_edge(self):
        west, south, east, north = HALO["bbox"]
        for lon, lat in ((west, south), (east, north), (west, north), (east, south)):
            self.assertTrue(mvo.in_bbox(lon, lat, HALO["bbox"]))
        self.assertFalse(mvo.in_bbox(west - 1e-9, south, HALO["bbox"]))


class CommandLine(unittest.TestCase):
    def _run(self, *args: str) -> subprocess.CompletedProcess:
        return subprocess.run(
            [sys.executable, str(TOOLS_MAP / "measure_venue_offset.py"), *args],
            capture_output=True,
            text=True,
            cwd=REPO_ROOT,
        )

    def test_json_output_for_the_reported_symptom(self):
        lat = HALO["center"][1] + 25.0 / mvo.M_PER_DEG_LAT
        done = self._run("--fix", f"{lat:.7f},{HALO['center'][0]:.7f}", "--venue", "halo", "--json")
        self.assertEqual(done.returncode, 0, done.stderr)
        payload = json.loads(done.stdout)
        self.assertEqual(payload["venue"], "halo")
        self.assertFalse(payload["inside_drawn_sketch"])
        self.assertTrue(payload["inside_admission_bbox"])
        self.assertAlmostEqual(payload["distance_outside_sketch_m"], 5.0, delta=0.1)

    def test_venue_is_selected_by_the_apps_own_rule_when_not_named(self):
        done = self._run("--lon", str(HALO["center"][0]), "--lat", str(HALO["center"][1]), "--json")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(json.loads(done.stdout)["venue"], "halo")

    def test_bad_arguments_exit_nonzero(self):
        self.assertNotEqual(self._run("--lon", "26.06").returncode, 0)
        self.assertNotEqual(self._run("--lon", "26.06", "--lat", "44.47", "--venue", "nowhere").returncode, 0)
        self.assertNotEqual(self._run("--lon", "26.06", "--lat", "44.47", "--fix", "44.4").returncode, 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
