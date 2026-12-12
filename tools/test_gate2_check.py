#!/usr/bin/env python3
"""Unit tests for tools/gate2_check.py and synthetic LOG-v1 samples."""

from __future__ import annotations

import io
import json
import sys
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

TOOLS_DIR = Path(__file__).resolve().parent
SAMPLES_DIR = TOOLS_DIR / "samples"
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

import gate2_check  # noqa: E402


class Gate2CheckTests(unittest.TestCase):
    PASS_FILES = [
        SAMPLES_DIR / "pass_phone_a_android.jsonl",
        SAMPLES_DIR / "pass_phone_b_android.jsonl",
        SAMPLES_DIR / "pass_phone_c_ios.jsonl",
    ]

    def _run_file(self, path: Path):
        records = gate2_check.load_jsonl_files([path])
        results = gate2_check.analyze_records(records)
        return {r.row_id: r for r in results}

    def test_passing_three_phone_run_all_checks_pass(self):
        records = gate2_check.load_jsonl_files(self.PASS_FILES)
        results = gate2_check.analyze_records(records)
        by_row = {r.row_id: r for r in results}

        expected_rows = [
            "F1-01",
            "F1-02",
            "F1-03",
            "F1-05",
            "F1-07",
            "F1-08",
            "F4-03",
            "F4-04",
            "CLOCK-SKEW",
        ]
        self.assertEqual([r.row_id for r in results], expected_rows)
        for row_id in expected_rows:
            self.assertTrue(
                by_row[row_id].passed,
                f"Expected {row_id} to PASS, got FAIL: {by_row[row_id].evidence}",
            )

        # CLI table mode exits 0
        out = io.StringIO()
        with redirect_stdout(out):
            rc = gate2_check.main([str(p) for p in self.PASS_FILES])
        self.assertEqual(rc, 0)
        table = out.getvalue()
        self.assertIn("SUMMARY: 9/9 checks PASS", table)

        # CLI JSON mode exits 0 and emits valid structured payload
        out_json = io.StringIO()
        with redirect_stdout(out_json):
            rc_json = gate2_check.main(["--json", *(str(p) for p in self.PASS_FILES)])
        self.assertEqual(rc_json, 0)
        payload = json.loads(out_json.getvalue())
        self.assertTrue(payload["all_passed"])
        self.assertEqual(len(payload["results"]), 9)

    def test_fail_f1_01_no_direct(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_01_no_direct.jsonl")
        self.assertFalse(by_row["F1-01"].passed)
        for row_id, res in by_row.items():
            if row_id != "F1-01":
                self.assertTrue(res.passed, f"Unexpected failure in {row_id}: {res.evidence}")

    def test_fail_f1_02_slow_relay(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_02_slow_relay.jsonl")
        self.assertFalse(by_row["F1-02"].passed)
        self.assertIn("14500ms", " ".join(by_row["F1-02"].evidence))

    def test_fail_f1_03_hop_exceeds_max(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_03_hop_exceeds_max.jsonl")
        self.assertFalse(by_row["F1-03"].passed)
        self.assertIn("hop=3 > max_hops=2", " ".join(by_row["F1-03"].evidence))

    def test_fail_f1_05_receipt_not_pruned(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_05_receipt_not_pruned.jsonl")
        self.assertFalse(by_row["F1-05"].passed)
        self.assertIn("queue NOT pruned", " ".join(by_row["F1-05"].evidence))

    def test_fail_f1_07_dup_tx_same_peer(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_07_dup_tx_same_peer.jsonl")
        self.assertFalse(by_row["F1-07"].passed)
        self.assertIn("duplicate tx_frame", " ".join(by_row["F1-07"].evidence))

    def test_fail_f1_08_loop_hop_trace(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f1_08_loop_hop_trace.jsonl")
        self.assertFalse(by_row["F1-08"].passed)
        self.assertIn("already in hop_trace", " ".join(by_row["F1-08"].evidence))

    def test_fail_f1_08_self_deliver(self):
        lines = [
            json.dumps(
                {
                    "v": 1,
                    "ts_ms": 1797070001000,
                    "dev": "AAAAAAAAAAAAAAAA",
                    "os": "android",
                    "ev": "deliver",
                    "msg_id": "1111111111111101",
                    "type": "MSG",
                    "hop": 0,
                    "src": "aaaaaaaaaaaaaaaa",
                    "dst": "aaaaaaaaaaaaaaaa",
                    "peer": "bbbbbbbbbbbbbbbb",
                    "detail": {"hop_trace": []},
                }
            )
        ]
        records = gate2_check.parse_jsonl_lines(lines)
        by_row = {r.row_id: r for r in gate2_check.analyze_records(records)}
        self.assertFalse(by_row["F1-08"].passed)
        self.assertIn("dev=aaaaaaaaaaaaaaaa == src=aaaaaaaaaaaaaaaa", " ".join(by_row["F1-08"].evidence))

    def test_fail_f4_03_bcast_single_device(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f4_03_bcast_single_device.jsonl")
        self.assertFalse(by_row["F4-03"].passed)
        self.assertIn("only 1 device", " ".join(by_row["F4-03"].evidence))

    def test_fail_f4_04_dup_deliver(self):
        by_row = self._run_file(SAMPLES_DIR / "fail_f4_04_dup_deliver.jsonl")
        self.assertFalse(by_row["F4-04"].passed)
        self.assertIn("duplicate deliver", " ".join(by_row["F4-04"].evidence))

    def test_fail_clock_skew_and_cli_exit_code_1(self):
        path = SAMPLES_DIR / "fail_clock_skew.jsonl"
        by_row = self._run_file(path)
        self.assertFalse(by_row["CLOCK-SKEW"].passed)
        self.assertIn("8520 ms", " ".join(by_row["CLOCK-SKEW"].evidence))

        out = io.StringIO()
        with redirect_stdout(out):
            rc = gate2_check.main([str(path)])
        self.assertEqual(rc, 1)

    def test_malformed_jsonl_returns_exit_code_2(self):
        with self.assertRaises(gate2_check.LogParseError):
            gate2_check.parse_jsonl_lines(["not json"])
        with self.assertRaises(gate2_check.LogParseError):
            gate2_check.parse_jsonl_lines(['{"v": 2, "ts_ms": 1, "dev": "a", "ev": "x"}'])

        err = io.StringIO()
        with redirect_stderr(err):
            rc = gate2_check.main([str(SAMPLES_DIR / "does_not_exist.jsonl")])
        self.assertEqual(rc, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
