#!/usr/bin/env python3
"""Tests for tools/calibrate.py (CAL-4). Run: python3 -m unittest tools/test_calibrate.py"""

import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import calibrate  # noqa: E402


class P75Tests(unittest.TestCase):
    def test_matches_ios_nearest_rank(self):
        # Same cases as ios/LinkUpTests/CalibrationRecorderTests.swift testP75NearestRank.
        self.assertIsNone(calibrate.p75([]))
        self.assertEqual(calibrate.p75([-60]), -60)
        self.assertEqual(calibrate.p75([-80, -70, -60, -50]), -60)
        self.assertEqual(calibrate.p75([-90, -80, -70, -60, -50]), -60)
        self.assertEqual(calibrate.p75([-50, -90, -70]), -50)


class SyntheticRecoveryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        log_path, labels_path = calibrate.write_synthetic(Path(cls.tmp.name), seed=11)
        cls.labels = calibrate.load_labels(labels_path)
        cls.report = calibrate.analyse(calibrate.load_records([log_path]), cls.labels)
        cls.truth = cls.labels["synthetic_truth"]

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_rssi_fit_recovers_tx_power_and_n(self):
        pairs = self.report["rssi"]["pairs"]
        self.assertEqual(set(pairs), set(self.truth["tx_power_1m_dbm"]))
        for pair, fit in pairs.items():
            self.assertAlmostEqual(fit["tx_power_1m_dbm"], self.truth["tx_power_1m_dbm"][pair], delta=3.0, msg=pair)
            self.assertAlmostEqual(fit["path_loss_n"], self.truth["path_loss_n"], delta=0.35, msg=pair)
            self.assertAlmostEqual(fit["placement_offset_db"]["pocket"], self.truth["pocket_offset_db"], delta=3.0, msg=pair)

    def test_band_thresholds_meet_targets(self):
        bands = self.report["rssi"]["bands_fitted"]
        self.assertGreater(bands["very_close_min_dbm"], bands["far_below_dbm"])
        self.assertTrue(bands["pass"], bands)

    def test_static_floor_and_a(self):
        self.assertAlmostEqual(self.report["static"]["n_static"], self.truth["n_static"], delta=2.0)
        self.assertAlmostEqual(self.report["a"]["a"], self.truth["a"], delta=0.08)
        self.assertTrue(self.report["a"]["inside_prior_range"])

    def test_close_ring_thresholds_follow_density_model(self):
        close = self.report["close_ring"]
        expected = [self.truth["close_ring_intercept"] + self.truth["close_ring_per_p_m2"] * b
                    for b in calibrate.LEVEL_DENSITY_BOUNDS]
        self.assertEqual(close["level_thresholds"], sorted(close["level_thresholds"]))
        for got, want in zip(close["level_thresholds"], expected):
            self.assertAlmostEqual(got, want, delta=8)

    def test_festival_acceptance(self):
        festival = self.report["festival"]
        self.assertGreater(festival["windows"], 0)
        self.assertTrue(festival["pass"], festival)

    def test_given_bad_thresholds_fail_acceptance(self):
        records = calibrate.load_records([Path(self.tmp.name) / calibrate.SAMPLE_LOG])
        report = calibrate.analyse(records, self.labels, level_thresholds=[1000, 2000, 3000, 4000])
        self.assertFalse(report["festival"]["pass"])


class WindowSelectionTests(unittest.TestCase):
    def rec(self, ts_ms, fg=120.0, dev="d"):
        return {"dev": dev, "bucket_start_ms": ts_ms - 15_000, "ts_ms": ts_ms, "fg_sec": fg}

    def test_window_must_be_inside_segment_and_foreground(self):
        seg = {"start_ms": 0, "end_ms": 300_000, "rx": "*"}
        self.assertFalse(calibrate.window_in(seg, self.rec(105_000), 108))  # window starts before the segment
        self.assertTrue(calibrate.window_in(seg, self.rec(120_000), 108))
        self.assertFalse(calibrate.window_in(seg, self.rec(120_000, fg=60), 108))
        self.assertFalse(calibrate.window_in(seg, self.rec(315_000), 108))
        self.assertFalse(calibrate.window_in({**seg, "rx": "other"}, self.rec(120_000), 108))


class ParsingTests(unittest.TestCase):
    def test_rejects_missing_fields_and_skips_other_kinds(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "x.jsonl"
            path.write_text(json.dumps({"kind": "other"}) + "\n" + json.dumps({"v": 1, "kind": "cal_window"}) + "\n")
            with self.assertRaises(calibrate.CalError):
                calibrate.load_records([path])
            path.write_text(json.dumps({"kind": "other"}) + "\n\n")
            self.assertEqual(calibrate.load_records([path]), [])

    def test_rejects_bad_labels(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "labels.json"
            path.write_text(json.dumps({"v": 1, "segments": [{"type": "static", "start_ms": 5, "end_ms": 5}]}))
            with self.assertRaises(calibrate.CalError):
                calibrate.load_labels(path)

    def test_rejects_missing_type_fields_and_bad_level(self):
        bad = [
            {"type": "rssi", "start_ms": 0, "end_ms": 9, "distance_m": 1.0},
            {"type": "count", "start_ms": 0, "end_ms": 9},
            {"type": "density", "start_ms": 0, "end_ms": 9},
            {"type": "level", "start_ms": 0, "end_ms": 9},
            {"type": "level", "start_ms": 0, "end_ms": 9, "level": 5},
            {"type": "level", "start_ms": 0, "end_ms": 9, "level": 2.5},
            {"type": "crowd", "start_ms": 0, "end_ms": 9},
        ]
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "labels.json"
            for seg in bad:
                path.write_text(json.dumps({"v": 1, "segments": [seg]}))
                with self.assertRaises(calibrate.CalError, msg=str(seg)):
                    calibrate.load_labels(path)


class SampleTests(unittest.TestCase):
    def test_committed_samples_are_current(self):
        self.assertTrue(calibrate.check_samples(), "run: python3 tools/calibrate.py --synthesize tools/samples")

    def test_cli_on_committed_samples(self):
        samples = calibrate.SAMPLES_DIR
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "report.json"
            code = calibrate.main([
                "--labels", str(samples / calibrate.SAMPLE_LABELS), str(samples / calibrate.SAMPLE_LOG), "--json", str(out)
            ])
            self.assertEqual(code, 0)
            report = json.loads(out.read_text())
            self.assertTrue(report["festival"]["pass"])


if __name__ == "__main__":
    unittest.main()
