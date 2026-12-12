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
            "F2-03",
            "F3-03",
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
        self.assertIn("SUMMARY: 11/11 checks PASS", table)

        # CLI JSON mode exits 0 and emits valid structured payload
        out_json = io.StringIO()
        with redirect_stdout(out_json):
            rc_json = gate2_check.main(["--json", *(str(p) for p in self.PASS_FILES)])
        self.assertEqual(rc_json, 0)
        payload = json.loads(out_json.getvalue())
        self.assertTrue(payload["all_passed"])
        self.assertEqual(len(payload["results"]), 11)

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

    def test_f1_08_android_post_append_relay_enqueue_passes_and_real_loops_fail(self):
        # Android logs post-append outbound hop_trace on relay_enqueue (hop == len(hop_trace),
        # hop_trace[-1] == dev). Valid 1-hop and 2-hop relays must PASS.
        valid_lines = [
            json.dumps({
                "v": 1, "ts_ms": 1797074979111, "dev": "339147686d1e4265", "os": "android",
                "ev": "relay_enqueue", "msg_id": "51a1ce0389ff57ac", "type": "MSG", "hop": 1,
                "src": "ae8fd35fde82a541", "dst": "93d711b39592c515", "peer": None,
                "detail": {"hop_trace": ["339147686d1e4265"], "max_hops": 2},
            }),
            json.dumps({
                "v": 1, "ts_ms": 1797074979472, "dev": "339147686d1e4265", "os": "android",
                "ev": "relay_enqueue", "msg_id": "b2db0ea89b20468a", "type": "MSG", "hop": 2,
                "src": "93d711b39592c515", "dst": "2ef649dd23442b73", "peer": None,
                "detail": {"hop_trace": ["ae8fd35fde82a541", "339147686d1e4265"], "max_hops": 2},
            }),
        ]
        by_row = {r.row_id: r for r in gate2_check.analyze_records(gate2_check.parse_jsonl_lines(valid_lines))}
        self.assertTrue(by_row["F1-08"].passed, f"Expected F1-08 PASS, got {by_row['F1-08'].evidence}")

        # Duplicate relay in post-append hop_trace must FAIL.
        dup_relay = [
            json.dumps({
                "v": 1, "ts_ms": 1797074979500, "dev": "339147686d1e4265", "os": "android",
                "ev": "relay_enqueue", "msg_id": "51a1ce0389ff57ac", "type": "MSG", "hop": 2,
                "src": "ae8fd35fde82a541", "dst": "93d711b39592c515", "peer": None,
                "detail": {"hop_trace": ["339147686d1e4265", "339147686d1e4265"], "max_hops": 2},
            })
        ]
        by_row_dup = {r.row_id: r for r in gate2_check.analyze_records(gate2_check.parse_jsonl_lines(dup_relay))}
        self.assertFalse(by_row_dup["F1-08"].passed)

        # Deliver where receiver dev is in hop_trace must still FAIL.
        deliver_loop = [
            json.dumps({
                "v": 1, "ts_ms": 1797074979600, "dev": "339147686d1e4265", "os": "android",
                "ev": "deliver", "msg_id": "51a1ce0389ff57ac", "type": "MSG", "hop": 1,
                "src": "ae8fd35fde82a541", "dst": "339147686d1e4265", "peer": None,
                "detail": {"hop_trace": ["339147686d1e4265"]},
            })
        ]
        by_row_del = {r.row_id: r for r in gate2_check.analyze_records(gate2_check.parse_jsonl_lines(deliver_loop))}
        self.assertFalse(by_row_del["F1-08"].passed)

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

    def test_clock_skew_ignores_relay_rehop_of_same_msg_id(self):
        # Regression #782: B re-sends msg at hop=1 ~1174 s after receiving it at
        # hop=0; the hop=1 tx must pair with C's hop=1 rx, not A->B's hop=0 rx.
        path = SAMPLES_DIR / "pass_clock_skew_relay_rehop.jsonl"
        records = gate2_check.load_jsonl_files([path])
        results = gate2_check.analyze_records(records)
        row = {r.row_id: r for r in results}["CLOCK-SKEW"]
        text = " ".join(row.evidence)
        self.assertTrue(row.passed, text)
        self.assertIn("max |rx - tx| delta = 349 ms", text)
        self.assertNotIn("causal inversion", text)

    def test_fail_clock_skew_and_cli_exit_code_1(self):
        path = SAMPLES_DIR / "fail_clock_skew.jsonl"
        by_row = self._run_file(path)
        self.assertFalse(by_row["CLOCK-SKEW"].passed)
        self.assertIn("8500 ms", " ".join(by_row["CLOCK-SKEW"].evidence))

        out = io.StringIO()
        with redirect_stdout(out):
            rc = gate2_check.main([str(path)])
        self.assertEqual(rc, 1)

    def test_f2_03_discovery_pass_and_fail(self):
        # Passing bidirectional cross-OS discovery (rx_frame on Android, peer_seen on iOS)
        pass_rows = self._run_file(SAMPLES_DIR / "pass_f2_03_discovery.jsonl")
        self.assertTrue(pass_rows["F2-03"].passed, pass_rows["F2-03"].evidence)
        ev_text = " ".join(pass_rows["F2-03"].evidence)
        self.assertIn("latency=1970ms", ev_text)
        self.assertIn("latency=2300ms", ev_text)

        # Failing: iOS never discovers Android -> missing direction reported
        fail_rows = self._run_file(SAMPLES_DIR / "fail_f2_03_missing_direction.jsonl")
        self.assertFalse(fail_rows["F2-03"].passed)
        fail_ev = " ".join(fail_rows["F2-03"].evidence)
        self.assertIn("MISSING ae8fd35fde82a541(ios) -> 339147686d1e4265(android)", fail_ev)

        # Failing: discovery exceeds 5000 ms
        slow_lines = [
            json.dumps({"v": 1, "ts_ms": 1000, "dev": "aaaaaaaaaaaaaaaa", "os": "android", "ev": "scan_start", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {}}),
            json.dumps({"v": 1, "ts_ms": 1000, "dev": "cccccccccccccccc", "os": "ios", "ev": "scan_start", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {}}),
            json.dumps({"v": 1, "ts_ms": 7500, "dev": "aaaaaaaaaaaaaaaa", "os": "android", "ev": "peer_seen", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": "cccccccccccccccc", "detail": {"rssi": -70}}),
            json.dumps({"v": 1, "ts_ms": 2000, "dev": "cccccccccccccccc", "os": "ios", "ev": "peer_seen", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": "aaaaaaaaaaaaaaaa", "detail": {"rssi": -68}}),
        ]
        slow_rows = {r.row_id: r for r in gate2_check.analyze_records(gate2_check.parse_jsonl_lines(slow_lines))}
        self.assertFalse(slow_rows["F2-03"].passed)
        self.assertIn("SLOW aaaaaaaaaaaaaaaa(android) -> cccccccccccccccc(ios)", " ".join(slow_rows["F2-03"].evidence))

    def test_f2_03_real_log_rx_frame_null_peer_and_no_scan_start_fallback(self):
        # Matches real Gate 2 logs (#675):
        # - Android rx_frame has hop=0, src=iOS, peer=null
        # - iOS after "Clear log" has 0 scan_start events, only peer_seen
        # - Third iOS device (B) has no discovery of A yet -> still PASS because (A, C) succeeded both ways
        real_lines = [
            json.dumps({"v": 1, "ts_ms": 1797074977072, "dev": "339147686d1e4265", "os": "android", "ev": "scan_start", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {}}),
            json.dumps({"v": 1, "ts_ms": 1797074979042, "dev": "339147686d1e4265", "os": "android", "ev": "rx_frame", "msg_id": "1111111111111111", "type": "MSG", "hop": 0, "src": "ae8fd35fde82a541", "dst": "339147686d1e4265", "peer": None, "detail": {"bytes": 42}}),
            json.dumps({"v": 1, "ts_ms": 1797074978000, "dev": "ae8fd35fde82a541", "os": "ios", "ev": "peer_seen", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": "339147686d1e4265", "detail": {"rssi": -59}}),
            json.dumps({"v": 1, "ts_ms": 1797074978100, "dev": "93d711b39592c515", "os": "ios", "ev": "hll_estimate", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {"stage": "Main Stage", "est": 6}}),
        ]
        rows = {r.row_id: r for r in gate2_check.analyze_records(gate2_check.parse_jsonl_lines(real_lines))}
        self.assertTrue(rows["F2-03"].passed, rows["F2-03"].evidence)
        ev_text = " ".join(rows["F2-03"].evidence)
        self.assertIn("latency=1970ms", ev_text)
        self.assertIn("no scan_start; unanchored latency", ev_text)
        self.assertIn("MISSING", ev_text)  # B still reported transparently in evidence

    def test_f3_03_hll_pass_and_fail(self):
        pass_rows = self._run_file(SAMPLES_DIR / "pass_f3_03_hll.jsonl")
        self.assertTrue(pass_rows["F3-03"].passed, pass_rows["F3-03"].evidence)
        ev_text = " ".join(pass_rows["F3-03"].evidence)
        self.assertIn("dev=339147686d1e4265(android): hll_estimate min=4, max=19", ev_text)
        self.assertIn("dev=ae8fd35fde82a541(ios): hll_estimate min=7, max=7", ev_text)

        fail_rows = self._run_file(SAMPLES_DIR / "fail_f3_03_hll_zero.jsonl")
        self.assertFalse(fail_rows["F3-03"].passed)
        self.assertIn("No device reported hll_estimate est > 0", " ".join(fail_rows["F3-03"].evidence))

    def test_since_flag_ignores_older_events(self):
        # Older run at ts=1000 has a hop>max_hops violation and stale scan_start;
        # real run starts at ts=1797070000000.
        stale_lines = [
            json.dumps({"v": 1, "ts_ms": 1000, "dev": "aaaaaaaaaaaaaaaa", "os": "android", "ev": "scan_start", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {}}),
            json.dumps({"v": 1, "ts_ms": 1000, "dev": "cccccccccccccccc", "os": "ios", "ev": "scan_start", "msg_id": None, "type": None, "hop": None, "src": None, "dst": None, "peer": None, "detail": {}}),
            json.dumps({"v": 1, "ts_ms": 2000, "dev": "dddddddddddddddd", "os": "android", "ev": "relay_enqueue", "msg_id": "9999999999999991", "type": "MSG", "hop": 4, "src": "aaaaaaaaaaaaaaaa", "dst": "eeeeeeeeeeeeeeee", "peer": "bbbbbbbbbbbbbbbb", "detail": {"max_hops": 2}}),
        ]
        combined = gate2_check.parse_jsonl_lines(stale_lines) + gate2_check.load_jsonl_files(self.PASS_FILES)

        # Without since_ms: F1-03 fails (hop=4) and F2-03 fails (stale scan_start at ts=1000)
        without_since = {r.row_id: r for r in gate2_check.analyze_records(combined)}
        self.assertFalse(without_since["F1-03"].passed)
        self.assertFalse(without_since["F2-03"].passed)

        # With since_ms=1797070000000: all 11 checks pass!
        with_since = {r.row_id: r for r in gate2_check.analyze_records(combined, since_ms=1797070000000)}
        for row_id, res in with_since.items():
            self.assertTrue(res.passed, f"Expected {row_id} PASS with --since, got {res.evidence}")

        # CLI --since test
        out_json = io.StringIO()
        with redirect_stdout(out_json):
            rc = gate2_check.main(["--json", "--since", "1797070000000", *(str(p) for p in self.PASS_FILES)])
        self.assertEqual(rc, 0)
        payload = json.loads(out_json.getvalue())
        self.assertEqual(payload["since_ms"], 1797070000000)
        self.assertTrue(payload["all_passed"])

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
