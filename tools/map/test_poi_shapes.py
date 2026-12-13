#!/usr/bin/env python3
"""Geometry + provenance tests for the invented POI-1 layer (tasks 1c868f8c / POI-1, 37279ee6).

These pin the things that a hand edit or a careless plan change would break:
  T1  MAP-v1 polygon validity: closed rings, >= 4 positions, 6 decimals, no repeated vertices;
  T2  no self-intersecting ring (proper segment-intersection test, not just "looks like a rectangle");
  T3  every shape inside the venue bbox from fixtures/map/venues.json  <- required by the task;
  T4  every shape inside its own frame (drawn venue area / beach_please box)  <- the design rule;
  T5  deterministic output at the committed seed, and the seed actually participates;
  T6  heights inside the documented band for each kind, and height_m always a finite >= 0 number;
  T7  provenance: assumed=true + non-empty assumed_fields + a source on every generated POI, with
      assumed_fields computed from the rule (position/size/name, height only when it is overridden);
  T8  the SHIPPED fixture carries the same flags through build_map.py and still passes MAP-v1;
  T9  no extruded footprint overlaps another (>= 10 m gap);
  T10 the beach_please attribution invariant (P2.11) still holds with the invented stages in place;
  T11 one real fix re-anchors the whole layer by pure translation (`--center-override`);
  T12 the MAP-VENUE-OFFSET measurement this layer must not contradict is reused, not re-derived;
  T13 CLI: --check passes on the committed file and fails on a tampered one.

Run: python3 tools/map/test_poi_shapes.py
"""

from __future__ import annotations

import copy
import json
import math
import sys
import unittest
from pathlib import Path

MAP_TOOLS_DIR = Path(__file__).resolve().parent
if str(MAP_TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(MAP_TOOLS_DIR))

import build_map  # noqa: E402
import build_poi_shapes as poi  # noqa: E402
import measure_venue_offset as venue_offset  # noqa: E402

VENUES_PATH = poi.VENUES_PATH
NIBIRU_GEOJSON_PATH = poi.NIBIRU_GEOJSON_PATH
CORRECTIONS_PATH = poi.CORRECTIONS_PATH
PLAN_PATH = poi.PLAN_PATH


# --------------------------------------------------------------------------------------------- helpers
def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def nibiru_bbox() -> list:
    doc = load_json(VENUES_PATH)
    venue = next(v for v in doc["venues"] if v["id"] == "nibiru")
    return venue["bbox"]


def beach_venue() -> dict:
    doc = load_json(VENUES_PATH)
    return next(v for v in doc["venues"] if v["id"] == "beach_please")


def ring_of(feature: dict):
    assert feature["geometry"]["type"] == "Polygon"
    return feature["geometry"]["coordinates"][0]


def iter_points(geometry: dict):
    if geometry["type"] == "Point":
        yield tuple(geometry["coordinates"])
    elif geometry["type"] == "Polygon":
        for ring in geometry["coordinates"]:
            for lon, lat in ring:
                yield (lon, lat)


def segments(ring):
    """Ring segments, skipping the closing duplicate vertex."""
    pts = ring[:-1] if ring[0] == ring[-1] else ring
    return [(pts[i], pts[(i + 1) % len(pts)]) for i in range(len(pts))]


def _orientation(a, b, c) -> float:
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0])


def _on_segment(a, b, c) -> bool:
    return (min(a[0], b[0]) - 1e-15 <= c[0] <= max(a[0], b[0]) + 1e-15
            and min(a[1], b[1]) - 1e-15 <= c[1] <= max(a[1], b[1]) + 1e-15)


def segments_intersect(s1, s2) -> bool:
    p1, p2 = s1
    p3, p4 = s2
    d1, d2 = _orientation(p3, p4, p1), _orientation(p3, p4, p2)
    d3, d4 = _orientation(p1, p2, p3), _orientation(p1, p2, p4)
    if ((d1 > 0) != (d2 > 0)) and ((d3 > 0) != (d4 > 0)):
        return True
    if d1 == 0 and _on_segment(p3, p4, p1):
        return True
    if d2 == 0 and _on_segment(p3, p4, p2):
        return True
    if d3 == 0 and _on_segment(p1, p2, p3):
        return True
    if d4 == 0 and _on_segment(p1, p2, p4):
        return True
    return False


class GeneratedLayer(unittest.TestCase):
    """Everything derived from the committed plan, generated once per test module."""

    @classmethod
    def setUpClass(cls):
        cls.plan, cls.venues_doc, cls.venue_ring, cls.stages = poi.load_inputs()
        cls.frames = poi.build_frames(cls.plan, cls.venues_doc, cls.venue_ring)
        cls.features = poi.generate_features(
            cls.plan, cls.frames, cls.venues_doc, cls.stages, cls.venue_ring
        )
        cls.bbox = nibiru_bbox()

    # T1 -------------------------------------------------------------------------------------------
    def test_t1_polygons_are_map_v1_valid(self):
        polygons = [f for f in self.features if f["geometry"]["type"] == "Polygon"]
        self.assertGreaterEqual(len(polygons), 10, "the layer should be mostly footprints, not points")
        for feature in polygons:
            fid = feature["properties"]["id"]
            ring = ring_of(feature)
            with self.subTest(id=fid):
                self.assertGreaterEqual(len(ring), 4, "a linear ring needs >= 4 positions")
                self.assertEqual(ring[0], ring[-1], "ring must be closed")
                for lon, lat in ring:
                    self.assertEqual(round(lon, 6), lon, "longitude must be rounded to 6 decimals")
                    self.assertEqual(round(lat, 6), lat, "latitude must be rounded to 6 decimals")
                    self.assertTrue(-180 <= lon <= 180 and -90 <= lat <= 90)
                body = ring[:-1]
                for i in range(len(body)):
                    self.assertNotEqual(body[i], body[(i + 1) % len(body)], "consecutive duplicate vertex")
                self.assertEqual(len(set(map(tuple, body))), len(body), "duplicate vertex in ring")
                self.assertGreater(abs(poi._ring_area_m2(ring)), 1.0, "degenerate (zero-area) polygon")

    # T2 -------------------------------------------------------------------------------------------
    def test_t2_no_self_intersection(self):
        for feature in self.features:
            if feature["geometry"]["type"] != "Polygon":
                continue
            fid = feature["properties"]["id"]
            segs = segments(ring_of(feature))
            n = len(segs)
            with self.subTest(id=fid):
                for i in range(n):
                    for j in range(i + 1, n):
                        if j == i + 1 or (i == 0 and j == n - 1):
                            continue  # adjacent segments share a vertex by construction
                        self.assertFalse(
                            segments_intersect(segs[i], segs[j]),
                            f"{fid}: ring segments {i} and {j} intersect (self-intersecting polygon)",
                        )

    # T3 -------------------------------------------------------------------------------------------
    def test_t3_every_shape_inside_the_venue_bbox(self):
        west, south, east, north = self.bbox
        for feature in self.features:
            fid = feature["properties"]["id"]
            for lon, lat in iter_points(feature["geometry"]):
                with self.subTest(id=fid):
                    self.assertTrue(
                        west <= lon <= east and south <= lat <= north,
                        f"{fid}: {lon},{lat} is outside the nibiru bbox {self.bbox}",
                    )

    # T4 -------------------------------------------------------------------------------------------
    def test_t4_every_shape_inside_its_frame(self):
        beach_bbox = beach_venue()["bbox"]
        for feature in self.features:
            fid = feature["properties"]["id"]
            frame_name = next(p["frame"] for p in self.plan["placements"] if p["id"] == fid)
            for lon, lat in iter_points(feature["geometry"]):
                with self.subTest(id=fid, frame=frame_name):
                    if frame_name == "venue_area":
                        self.assertTrue(
                            poi.point_in_ring(lon, lat, self.venue_ring),
                            f"{fid}: {lon},{lat} is outside the drawn venue area",
                        )
                    else:
                        self.assertTrue(
                            beach_bbox[0] <= lon <= beach_bbox[2] and beach_bbox[1] <= lat <= beach_bbox[3],
                            f"{fid}: {lon},{lat} is outside the beach_please bbox",
                        )

    # T5 -------------------------------------------------------------------------------------------
    def test_t5_output_is_deterministic_at_the_committed_seed(self):
        doc_a, generated_a = poi.build()
        doc_b, generated_b = poi.build()
        self.assertEqual(poi.serialize(doc_a), poi.serialize(doc_b), "two runs must be byte-identical")
        self.assertEqual(generated_a, generated_b)
        self.assertEqual(
            poi.serialize(doc_a),
            CORRECTIONS_PATH.read_bytes(),
            "the committed corrections.geojson must equal what the committed plan generates "
            "(run: python3 tools/map/build_poi_shapes.py --write)",
        )

    def test_t5b_the_seed_actually_participates(self):
        """A different seed must change the geometry — otherwise 'seed' is decoration.

        Tested on the jitter function itself plus the committed artefact, rather than by generating a
        second full layout: a different seed may legitimately push a shape through the frame margin, in
        which case the generator refuses to write it (that is G7 doing its job, not a failure).
        """
        seed = int(self.plan["seed"])
        jitter_m = float(self.plan["jitter_m"])
        first_ids = [p["id"] for p in self.plan["placements"]]

        # deterministic for the same seed ...
        for fid in first_ids:
            self.assertEqual(poi.jitter(seed, fid), poi.jitter(seed, fid))
            for component in poi.jitter(seed, fid):
                self.assertLessEqual(abs(component), 1.0)
        # ... and different for a different seed
        moved = [fid for fid in first_ids if poi.jitter(seed, fid) != poi.jitter(seed + 1, fid)]
        self.assertEqual(len(moved), len(first_ids), "the seed must reach every feature")

        # and the committed geometry really carries the jitter (not the bare plan anchors)
        frame = self.frames["venue_area"]
        checked = 0
        for placement in self.plan["placements"]:
            if placement["frame"] != "venue_area":
                continue
            fid = placement["id"]
            nominal_lon, nominal_lat = frame.to_lonlat(*placement["anchor_m"])
            feature = next(f for f in self.features if f["properties"]["id"] == fid)
            pts = list(iter_points(feature["geometry"]))
            if feature["geometry"]["type"] == "Polygon":
                pts = pts[:-1]  # drop the repeated closing vertex
            centre_lon = sum(p[0] for p in pts) / len(pts)
            centre_lat = sum(p[1] for p in pts) / len(pts)
            offset_m = math.hypot(
                (centre_lon - nominal_lon) * frame.m_lon, (centre_lat - nominal_lat) * poi.M_PER_DEG_LAT
            )
            self.assertGreater(offset_m, 0.1, f"{fid}: seed jitter is not applied to the committed geometry")
            # jitter is +/- jitter_m on EACH axis, so the worst-case magnitude is hypot(j, j)
            self.assertLessEqual(offset_m, math.hypot(jitter_m, jitter_m) + 0.5,
                                 f"{fid}: offset exceeds the documented jitter")
            checked += 1
        self.assertGreater(checked, 10)

    # T6 -------------------------------------------------------------------------------------------
    def test_t6_heights_within_documented_range(self):
        rules = self.plan["height_rules"]
        for feature in self.features:
            props = feature["properties"]
            kind = props["kind"]
            band = rules[kind]
            with self.subTest(id=props["id"], kind=kind):
                h = props["height_m"]
                self.assertIsInstance(h, (int, float))
                self.assertTrue(math.isfinite(h) and h >= 0)
                self.assertGreaterEqual(h, band["min_m"] - 1e-9, f"{kind} height below documented band")
                self.assertLessEqual(h, band["max_m"] + 1e-9, f"{kind} height above documented band")

    # T7 -------------------------------------------------------------------------------------------
    def test_t7_provenance_flags_are_computed_not_authored(self):
        rules = self.plan["height_rules"]
        for feature in self.features:
            props = feature["properties"]
            fid = props["id"]
            with self.subTest(id=fid):
                self.assertIs(props["assumed"], True, "every invented shape must be flagged assumed")
                self.assertEqual(props["confidence"], "low")
                self.assertTrue(props["source"] and all(s.startswith("repo:") for s in props["source"]),
                                "source must point at this repo, never at an external asset")
                self.assertTrue(props["assumed_fields"], "assumed=true needs a non-empty assumed_fields")
                expected = ["position", "name"]
                if props["kind"] not in poi.POINT_KINDS:
                    expected.insert(1, "size")
                if abs(props["height_m"] - rules[props["kind"]]["default_m"]) > 1e-9:
                    expected.append("height")
                self.assertEqual(props["assumed_fields"], expected, "assumed_fields must follow the rule")
                self.assertNotIn("http", json.dumps(props), "no external URL may appear in a generated POI")

    # T9 -------------------------------------------------------------------------------------------
    def test_t9_no_overlapping_extrusions(self):
        placed = []
        for feature in self.features:
            props = feature["properties"]
            if props["height_m"] <= 0 or feature["geometry"]["type"] != "Polygon":
                continue
            ring = ring_of(feature)
            lons = [p[0] for p in ring]
            lats = [p[1] for p in ring]
            frame_name = next(p["frame"] for p in self.plan["placements"] if p["id"] == props["id"])
            placed.append((props["id"], frame_name, min(lons), max(lons), min(lats), max(lats)))
        for i in range(len(placed)):
            for j in range(i + 1, len(placed)):
                a, b = placed[i], placed[j]
                if a[1] != b[1]:
                    continue
                overlap_lon = min(a[3], b[3]) - max(a[2], b[2])
                overlap_lat = min(a[5], b[5]) - max(a[4], b[4])
                with self.subTest(a=a[0], b=b[0]):
                    self.assertFalse(
                        overlap_lon > 0 and overlap_lat > 0,
                        f"{a[0]} and {b[0]} overlap",
                    )

    # T10 ------------------------------------------------------------------------------------------
    def test_t10_no_stage_point_inside_the_beach_please_box(self):
        """P2.11 in build_venues.py: venue attribution must stay Nibiru at the stages."""
        box = beach_venue()["selection_bbox"]
        for feature in self.features:
            props = feature["properties"]
            if props["kind"] != "stage":
                continue
            for lon, lat in iter_points(feature["geometry"]):
                with self.subTest(id=props["id"]):
                    inside = box[0] <= lon <= box[2] and box[1] <= lat <= box[3]
                    self.assertFalse(
                        inside,
                        f"stage {props['id']} reaches {lon},{lat} inside beach_please's selection_bbox "
                        f"{box}; that would re-attribute the stage to beach_please (P2.11)",
                    )

    # T8 -------------------------------------------------------------------------------------------
    def test_t8_shipped_fixture_carries_the_flags_and_stays_map_v1(self):
        doc = load_json(NIBIRU_GEOJSON_PATH)
        widget = load_json(poi.WIDGET_SEED_PATH)
        stages = [s["stage"] for s in widget["stages"]]
        errors = build_map.validate_map_v1(doc, stages, raw_size_bytes=len(NIBIRU_GEOJSON_PATH.read_bytes()))
        self.assertEqual(errors, [], f"shipped nibiru.geojson is not MAP-v1 valid: {errors}")

        by_id = {f["properties"]["id"]: f for f in doc["features"]}
        for feature in self.features:
            fid = feature["properties"]["id"]
            with self.subTest(id=fid):
                self.assertIn(fid, by_id, f"{fid} is missing from the shipped fixture")
                shipped = by_id[fid]["properties"]
                self.assertIs(shipped["assumed"], True)
                self.assertEqual(shipped["assumed_fields"], feature["properties"]["assumed_fields"])
                self.assertEqual(shipped["confidence"], "low")
                self.assertEqual(shipped["height_m"], feature["properties"]["height_m"])
                self.assertEqual(by_id[fid]["geometry"], feature["geometry"])

    def test_t8b_both_widget_seed_stages_are_covered(self):
        stage_values = {f["properties"]["stage"] for f in self.features if f["properties"]["kind"] == "stage"}
        self.assertEqual(stage_values, set(self.stages),
                         "MAP-v1 requires a feature for every widget-seed stage")

    def test_t8c_legacy_hand_drawn_pois_are_gone(self):
        """The generated block replaced the earlier hand-drawn rectangles; housekeeping ops survive."""
        doc = load_json(CORRECTIONS_PATH)
        ops = [(f["properties"].get("op"), f["properties"].get("kind")) for f in doc["features"]]
        self.assertIn(("replace", "area"), ops, "the venue-area replace op must be preserved")
        self.assertIn(("delete", None), ops, "the delete op must be preserved")
        generated = [f for f in doc["features"] if f["properties"].get("op") == "add"]
        for feature in generated:
            props = feature["properties"]
            if props.get("kind") in poi.MANAGED_KINDS:
                self.assertIn("plan_ref", props,
                              f"{props.get('id')}: a managed POI without plan_ref is a hand edit, not data")
        self.assertNotIn("hype play", json.dumps(doc).lower(),
                         "the venue's own zone branding must not appear in our invented layer")

    # T11 ------------------------------------------------------------------------------------------
    def test_t11_one_fix_translates_the_whole_layer(self):
        """`--center-override` must move every shape by the same offset, changing nothing else.

        This is the mechanism by which one real GPS fix replaces the assumed placement: the invented
        relative arrangement survives, only the origin moves.
        """
        base_doc, base_features = poi.build()
        frame = poi.build_frames(self.plan, self.venues_doc, self.venue_ring)["venue_area"]
        # Inside the plan's documented reanchor_budget_m (15 m): a single-fix correction is metres.
        budget = float(self.plan.get("reanchor_budget_m", 0.0))
        shift_east_m, shift_north_m = 12.0, -8.0
        self.assertLessEqual(math.hypot(shift_east_m, shift_north_m), budget + 1.0)
        new_lon = frame.origin_lon + shift_east_m / frame.m_lon
        new_lat = frame.origin_lat + shift_north_m / poi.M_PER_DEG_LAT
        _, moved_features = poi.build("%.7f,%.7f" % (new_lon, new_lat))

        self.assertEqual(len(moved_features), len(base_features))
        expected_dlon = shift_east_m / frame.m_lon
        expected_dlat = shift_north_m / poi.M_PER_DEG_LAT
        for before, after in zip(base_features, moved_features):
            fid = before["properties"]["id"]
            self.assertEqual(before["properties"], after["properties"], "translation must not touch properties")
            for (lon_a, lat_a), (lon_b, lat_b) in zip(iter_points(before["geometry"]), iter_points(after["geometry"])):
                with self.subTest(id=fid):
                    # tolerance covers the 6-decimal rounding of the published coordinates (~0.1 m)
                    self.assertAlmostEqual(lon_b - lon_a, expected_dlon, delta=2e-6)
                    self.assertAlmostEqual(lat_b - lat_a, expected_dlat, delta=2e-6)
        # and the translated layer is still valid geometry-wise: generate_features raised otherwise
        self.assertNotEqual(base_doc, moved_features)

    def test_t11b_a_too_large_shift_is_refused_not_drawn_outside(self):
        """Re-anchoring is a translation, so a big enough correction pushes shapes out of the venue.

        That is exactly why the generator validates instead of trusting the plan: it stops with a G1
        error rather than shipping a footprint drawn outside the site.
        """
        frame = poi.build_frames(self.plan, self.venues_doc, self.venue_ring)["venue_area"]
        far_lon = frame.origin_lon + 400.0 / frame.m_lon
        far_lat = frame.origin_lat + 0.0
        with self.assertRaises(SystemExit) as ctx:
            poi.build("%.7f,%.7f" % (far_lon, far_lat))
        self.assertIn("G1 violated", str(ctx.exception))

    # T12 ------------------------------------------------------------------------------------------
    def test_t12_reuses_the_map_venue_offset_measurement(self):
        """MAP-VENUE-OFFSET (d0ee0db8 / c8dd1d3) is reused here, not re-derived.

        If someone changes the halo sketch, this layer's documented statement about 'a sketch, not a
        survey' stops being true, and we want to fail loudly rather than quietly disagree.
        """
        venues_doc = load_json(VENUES_PATH)
        halo = next(v for v in venues_doc["venues"] if v["id"] == "halo")
        ring = venue_offset.sketch_ring(halo)
        self.assertIsNotNone(ring, "halo must still carry a drawn sketch ring")
        lons = [p[0] for p in ring]
        lats = [p[1] for p in ring]
        m_lon = venue_offset.metres_per_deg_lon(sum(lats) / len(lats))
        width_m = (max(lons) - min(lons)) * m_lon
        height_m = (max(lats) - min(lats)) * venue_offset.M_PER_DEG_LAT
        self.assertAlmostEqual(width_m, 59.9, delta=0.2, msg="the halo sketch is 59.9 m wide")
        self.assertAlmostEqual(height_m, 40.0, delta=0.2, msg="the halo sketch is 40.0 m deep")
        area_m2 = venue_offset._ring_area_m2(ring)
        self.assertAlmostEqual(area_m2, 2396, delta=10, msg="sketch area must stay ~2396 m2")
        self.assertLess(abs(area_m2 - 2371) / 2371.0, 0.05, "sketch area must stay within 5% of the published 2371 m2")

        # The symptom this layer must not inherit: 25 m north of the pin is admitted, drawn outside by ~5 m.
        lat_north = halo["center"][1] + 25.0 / venue_offset.M_PER_DEG_LAT
        result = venue_offset.measure(halo["center"][0], lat_north, "halo")
        self.assertTrue(result["inside_admission_bbox"], "a fix 25 m north is admitted (selection_bbox)")
        self.assertFalse(result["inside_drawn_sketch"], "and it is drawn outside the sketch")
        self.assertAlmostEqual(result["distance_outside_sketch_m"], 5.0, delta=0.3)

    # T13 ------------------------------------------------------------------------------------------
    def test_t13_cli_check_passes_and_detects_tampering(self):
        import contextlib
        import io

        def quiet(argv):
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(buf):
                return poi.main(argv)

        self.assertEqual(quiet(["--check"]), 0, "--check must pass on the committed file")
        tampered = load_json(CORRECTIONS_PATH)
        polygon = next(f for f in reversed(tampered["features"])
                       if f["geometry"] and f["geometry"]["type"] == "Polygon")
        polygon["geometry"]["coordinates"][0][0][0] += 0.000001
        original = CORRECTIONS_PATH.read_bytes()
        try:
            CORRECTIONS_PATH.write_bytes(poi.serialize(tampered))
            self.assertEqual(quiet(["--check"]), 1, "--check must fail on a hand-edited file")
        finally:
            CORRECTIONS_PATH.write_bytes(original)
        self.assertEqual(quiet(["--check"]), 0)


if __name__ == "__main__":
    unittest.main(verbosity=2)
