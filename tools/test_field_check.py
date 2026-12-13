#!/usr/bin/env python3
"""Self-tests for `tools/radar/field_check.py` (RADAR-FIELD-1, task b0c52740).

The point of these tests is that the analyser cannot quietly always-pass:

* a synthetic log built to pass the three log-checkable criteria must exit 0 with FC-1/FC-2/FC-6
  PASS,
* a synthetic log built to fail them must exit 1 with FC-1 and FC-6 FAIL, and a log with a drawn
  bearing indoors must turn FC-2 FAIL (the row is graded, not assumed),
* FC-2 reports NO-DATA -- never PASS -- when `detail.bearing` is absent, non-boolean or only
  partially logged, because an older build is not evidence that no bearing was drawn,
* a log with no `radar_plot` at all must exit 3 (inconclusive), never 0,
* no rendered output may contain a device id, peer address or coordinate,
* the ported CAL-2 flap counter and the turn-lag model must still show the effects the research
  report measured (threshold flapping and the rotation-direction bias).

Run: python3 -m unittest tools/test_field_check.py
"""

from __future__ import annotations

import io
import json
import sys
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import radar.field_check as fc  # noqa: E402

DEV_A = "aaaaaaaaaaaaaaa1"
DEV_B = "bbbbbbbbbbbbbbb2"
PEER_FROM_A = DEV_B
PEER_FROM_B = DEV_A
SECRET_LAT = 44.426812
SECRET_LON = 26.102534


def rec(ts_ms, ev, peer=None, detail=None, dev=DEV_A, os_name="ios"):
    """One LOG-v1 record (all 12 keys, explicit nulls, like the phone writers)."""
    return {
        "v": 1,
        "ts_ms": ts_ms,
        "dev": dev,
        "os": os_name,
        "ev": ev,
        "msg_id": None,
        "type": None,
        "hop": None,
        "src": None,
        "dst": None,
        "peer": peer,
        "detail": detail or {},
    }


def radar_plot(ts_ms, peer, **detail):
    base = {
        "halo_b": "le20",
        "gps_dist_b": "gt250",
        "rssi_b": "gt65",
        "label": "close",
        "rssi_override": True,
        # `Plot.bearingKnown` -> LOG-v1 detail.bearing (core/radar/radar.mjs, LOC-FUSE section 8).
        # False is the indoors-correct value: no direction drawn.
        "bearing": False,
    }
    base.update(detail)
    return rec(ts_ms, "radar_plot", peer=peer, detail=base)


T0 = 1_797_120_000_000  # epoch ms of the first record of every synthetic run


def triangle_rssi(second):
    """-50 -> -80 -> -50 dBm drift with a 120 s period (the RC7 near-threshold pattern).

    A per-advert square wave would be absorbed by the 2 s p75 + Kalman chain, which is exactly what
    CAL-2 is for; the flapping the report counted comes from a slow drift through the threshold.
    """
    phase = second % 120
    return -50.0 - 30.0 * (phase / 60.0 if phase <= 60 else (120 - phase) / 60.0)
SIDE_TICKS_MS = [T0 + s * 1000 for s in range(0, 121, 15)]  # 9 ticks over 120 s


def passing_log():
    """Side by side: every tick overridden, nothing flaps; stable 1 Hz RSSI near -52 dBm."""
    records = []
    for peer in (PEER_FROM_A, PEER_FROM_B):
        for ts in SIDE_TICKS_MS:
            records.append(radar_plot(ts, peer))
        for second in range(0, 121):
            jitter = (-1, 0, 1, 0)[second % 4]
            records.append(rec(T0 + second * 1000, "peer_seen", peer=peer, detail={"rssi": -52 + jitter}))
    # Outdoor 40 m leg: exact label, 20-50 m bucket, weak RSSI.
    for second in range(0, 61, 15):
        records.append(
            radar_plot(
                T0 + 300_000 + second * 1000,
                PEER_FROM_A,
                halo_b="le5",
                gps_dist_b="le50",
                rssi_b="le75",
                label="exact",
                rssi_override=False,
            )
        )
    return records


def failing_log():
    """Side by side: half the ticks not overridden and the state flapping on every tick."""
    records = []
    for index, ts in enumerate(SIDE_TICKS_MS):
        flipping = index % 2 == 0
        records.append(
            radar_plot(
                ts,
                PEER_FROM_A,
                halo_b="le100" if flipping else "le5",
                gps_dist_b="gt250" if flipping else "le20",
                rssi_b="gt65" if flipping else "le75",
                label="close" if flipping else "exact",
                rssi_override=flipping,
            )
        )
    # Slow 30 dB drift through -65 dBm: the LOC-FAR test in the RSSI itself flaps.
    for second in range(0, 241):
        records.append(
            rec(T0 + second * 1000, "peer_seen", peer=PEER_FROM_A, detail={"rssi": triangle_rssi(second)})
        )
    return records


def run_tool(records, segments=(), as_json=True, extra_files=()):
    """Write a synthetic log, run main(), return (exit_code, stdout, stderr)."""
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / "synthetic.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in records), encoding="utf-8")
        paths = [path, *extra_files]
        argv = [str(p) for p in paths]
        if as_json:
            argv.insert(0, "--json")
        for segment in segments:
            argv.extend(["--segment", segment])
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = fc.main(argv)
        return code, out.getvalue(), err.getvalue()


def rows_by_id(payload):
    return {row["id"]: row for row in json.loads(payload)["rows"]}


class PassingLogTest(unittest.TestCase):
    def test_passing_log_passes(self):
        code, out, _err = run_tool(
            passing_log(), segments=["side=0-120", "40m=300-400"]
        )
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-1"]["status"], "PASS", out)
        self.assertEqual(rows["FC-2"]["status"], "PASS", out)
        self.assertEqual(rows["FC-6"]["status"], "PASS", out)
        self.assertIn("bearing shown 0", rows["FC-2"]["aggregate"], out)
        self.assertEqual(code, 0, out)
        # The human-readable rendering carries the same verdict.
        _code, table, _err = run_tool(passing_log(), segments=["side=0-120", "40m=300-400"], as_json=False)
        self.assertIn("RESULT: PASS", table)
        self.assertIn("still manual", table)

    def test_passing_log_manual_rows_are_not_pass(self):
        _code, out, _err = run_tool(passing_log(), segments=["side=0-120", "40m=300-400"])
        rows = rows_by_id(out)
        for row_id in ("FC-3", "FC-4", "FC-5"):
            self.assertEqual(rows[row_id]["status"], "MANUAL", out)
            self.assertTrue(rows[row_id]["why"], out)
        # FC-2 left the manual set on purpose: it is graded from detail.bearing now, so a MANUAL
        # row here would mean the analyser silently reverted to the stale contract.
        self.assertNotEqual(rows["FC-2"]["status"], "MANUAL", out)


class BearingCriterionTest(unittest.TestCase):
    """FC-2 (no bearing indoors) is graded from `radar_plot.detail.bearing`, never assumed."""

    def test_bearing_drawn_indoors_fails(self):
        records = passing_log()
        # One side-by-side tick where the phone drew a direction.
        records[3]["detail"]["bearing"] = True
        code, out, _err = run_tool(records, segments=["side=0-120", "40m=300-400"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-2"]["status"], "FAIL", out)
        self.assertIn("bearing shown 1", rows["FC-2"]["aggregate"], out)
        self.assertIn("bearing_known=false", rows["FC-2"]["why"], out)
        self.assertEqual(code, 1, out)

    def test_bearing_key_absent_is_no_data_not_pass(self):
        records = passing_log()
        for record in records:
            record["detail"].pop("bearing", None)
        code, out, _err = run_tool(records, segments=["side=0-120", "40m=300-400"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-2"]["status"], "NO-DATA", out)
        self.assertIn("absent on all", rows["FC-2"]["aggregate"], out)
        self.assertEqual(code, 3, out)

    def test_bearing_non_boolean_is_no_data(self):
        records = passing_log()
        for record in records:
            if "bearing" in record["detail"]:
                record["detail"]["bearing"] = "yes"
        code, out, _err = run_tool(records, segments=["side=0-120", "40m=300-400"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-2"]["status"], "NO-DATA", out)
        self.assertIn("not a boolean", rows["FC-2"]["aggregate"], out)
        self.assertEqual(code, 3, out)

    def test_bearing_logged_only_partially_is_no_data(self):
        records = passing_log()
        # Exactly one side-by-side tick lost the flag: the log is inconsistent, so it is not gradable.
        dropped = 0
        for record in records:
            if record["ev"] == "radar_plot" and record["ts_ms"] <= T0 + 120_000:
                record["detail"].pop("bearing", None)
                dropped += 1
                break
        self.assertEqual(dropped, 1)
        _code, out, _err = run_tool(records, segments=["side=0-120", "40m=300-400"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-2"]["status"], "NO-DATA", out)
        self.assertIn("only 17/18", rows["FC-2"]["aggregate"], out)


class FailingLogTest(unittest.TestCase):
    def test_failing_log_fails_both_graded_criteria(self):
        code, out, _err = run_tool(failing_log(), segments=["side=0-120"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-1"]["status"], "FAIL", out)
        self.assertEqual(rows["FC-6"]["status"], "FAIL", out)
        self.assertEqual(code, 1, out)
        # The advisory flap replay must also see the 30 dB drift through -65 dBm.
        self.assertEqual(rows["ADV-CAL2"]["status"], "PASS", out)
        self.assertGreater(_worst_rate(rows["ADV-CAL2"]["aggregate"]), 20.0, out)


def _worst_rate(aggregate):
    marker = aggregate.split("worst strict ")[1]
    return float(marker.split("/h")[0])


class NoDataTest(unittest.TestCase):
    def test_log_without_radar_plot_is_inconclusive_not_pass(self):
        records = [
            rec(T0 + second * 1000, "peer_seen", peer=PEER_FROM_A, detail={"rssi": -52})
            for second in range(0, 61)
        ]
        code, out, _err = run_tool(records, segments=["side=0-120"])
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-1"]["status"], "NO-DATA", out)
        self.assertEqual(rows["FC-2"]["status"], "NO-DATA", out)
        self.assertEqual(rows["FC-6"]["status"], "NO-DATA", out)
        self.assertEqual(code, 3, out)

    def test_log_without_side_segment_is_inconclusive(self):
        code, out, _err = run_tool(passing_log())
        rows = rows_by_id(out)
        self.assertEqual(rows["FC-1"]["status"], "NO-DATA", out)
        self.assertEqual(code, 3, out)


class RedactionTest(unittest.TestCase):
    def test_output_never_prints_ids_or_coordinates(self):
        records = passing_log()
        # Canary: a record whose detail carries coordinates must still never be echoed.
        records.append(
            rec(
                T0 + 5000,
                "peer_seen",
                peer=PEER_FROM_A,
                detail={"rssi": -52, "lat": SECRET_LAT, "lon": SECRET_LON},
            )
        )
        for as_json in (True, False):
            code, out, err = run_tool(records, segments=["side=0-120", "40m=300-400"], as_json=as_json)
            blob = out + err
            for needle in (
                DEV_A,
                DEV_B,
                DEV_A[:8],
                DEV_B[:8],
                str(SECRET_LAT),
                str(SECRET_LON),
                "lat",
                "lon",
                "synthetic.jsonl",
            ):
                self.assertNotIn(needle, blob, f"{needle!r} leaked (json={as_json})")
            self.assertIn("FC-1", out)
            self.assertIn(code, (0, 1, 3))


class InputValidationTest(unittest.TestCase):
    def test_malformed_jsonl_exits_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "broken.jsonl"
            path.write_text("{not json}\n", encoding="utf-8")
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = fc.main([str(path)])
        self.assertEqual(code, 2)
        self.assertIn("not JSON", err.getvalue())

    def test_bad_segment_exits_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "ok.jsonl"
            path.write_text(json.dumps(passing_log()[0]) + "\n", encoding="utf-8")
            out, err = io.StringIO(), io.StringIO()
            with redirect_stdout(out), redirect_stderr(err):
                code = fc.main([str(path), "--segment", "side=120-60"])
        self.assertEqual(code, 2)
        self.assertIn("ends before it starts", err.getvalue())

    def test_segment_offsets_and_clock_times_agree(self):
        offset = fc.parse_segment("side=60-120", T0)
        start_clock = fc.datetime.fromtimestamp((T0 + 60_000) / 1000.0).strftime("%H:%M:%S")
        end_clock = fc.datetime.fromtimestamp((T0 + 120_000) / 1000.0).strftime("%H:%M:%S")
        clock = fc.parse_segment(f"side={start_clock}-{end_clock}", T0)
        self.assertAlmostEqual(offset.start_ms, clock.start_ms, delta=1.0)
        self.assertAlmostEqual(offset.end_ms, clock.end_ms, delta=1.0)


class PortedLogicTest(unittest.TestCase):
    def test_p75_prefilter_matches_nearest_rank_quantile(self):
        self.assertEqual(fc.p75_of_sorted([1.0]), 1.0)
        self.assertEqual(fc.p75_of_sorted([1.0, 2.0]), 2.0)  # rejects one body dip at n = 2
        self.assertEqual(fc.p75_of_sorted([1.0, 2.0, 3.0, 4.0]), 3.0)  # floor((3n-1)/4) = 2
        with self.assertRaises(ValueError):
            fc.p75_of_sorted([])

    def test_flap_counter_counts_strict_and_hysteresis(self):
        series = [-70.0, -60.0, -70.0, -60.0, -70.0]
        self.assertEqual(fc.count_threshold_flips(series), 4)
        # -60 entries never reach -55, and -70 is not below the -72 exit: no state change.
        self.assertEqual(fc.count_threshold_flips(series, exit_dbm=-72.0), 1)
        self.assertEqual(fc.count_threshold_flips([-80.0, -80.0, -80.0]), 0)

    def test_cal2_replay_flaps_on_a_slow_drift(self):
        samples = [(T0 + i * 1000, "peer", triangle_rssi(i)) for i in range(0, 301)]
        row = fc.advisory_flap_mechanism(samples)
        self.assertEqual(row.status, "PASS")
        # 2 crossings per 120 s period = 60/h; the point is that it is nowhere near zero.
        self.assertGreater(_worst_rate(row.aggregate), 20.0, row.aggregate)

    def test_cal2_replay_is_quiet_on_steady_rssi(self):
        samples = [(T0 + i * 1000, "peer", -52.0 + (-1, 0, 1, 0)[i % 4]) for i in range(0, 121)]
        row = fc.advisory_flap_mechanism(samples)
        self.assertEqual(_worst_rate(row.aggregate), 0.0, row.aggregate)

    def test_turn_lag_model_reproduces_the_reported_bias(self):
        for direction, sign in ((1, 1.0), (-1, -1.0)):
            raw = fc.simulate_turn_error(10.0, 12.0, direction, filtered=False)
            filtered = fc.simulate_turn_error(10.0, 12.0, direction, filtered=True)
            self.assertIsNotNone(raw)
            self.assertIsNotNone(filtered)
            self.assertLess(abs(raw["mean_deg"]), 15.0, raw)
            self.assertEqual(sign * filtered["mean_deg"] > 30.0, True, filtered)
        self.assertEqual(fc.TURN["body_loss_db"], 14.0)

    def test_bearing_estimator_recovers_a_known_bearing(self):
        import math
        import random

        rng = random.Random(7)
        samples = []
        for i in range(0, 240):
            heading = i * 1.5
            rel = math.radians(fc._signed_deg(90.0 - heading))
            rssi = -59.0 - 7.0 * (1.0 - math.cos(rel)) + rng.gauss(0.0, 1.0)
            samples.append((heading, rssi))
        est = fc.estimate_bearing_from_turn(samples)
        self.assertIsNotNone(est)
        self.assertLess(abs(fc._signed_deg(est["bearing_deg"] - 90.0)), 10.0, est)


if __name__ == "__main__":
    unittest.main(verbosity=2)
