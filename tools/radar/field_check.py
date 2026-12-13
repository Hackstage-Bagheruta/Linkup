#!/usr/bin/env python3
"""RADAR-FIELD-1 (task b0c52740): aggregate-only LOG-v1 analyser for the radar field check.

Reads the LOG-v1 JSONL exports taken during `docs/ops/RADAR-FIELD-CHECK.md` and prints **only**
aggregate pass/fail per criterion. It never prints device ids, peer addresses, message ids, file
paths or coordinates: `dev` / `peer` / `src` / `dst` / `msg_id` are used as opaque grouping keys in
memory and are never rendered, and no `detail` value is echoed verbatim (only bucket labels and
counts that the tool itself derives).

Logic is ported, not re-derived, from:

* CAL-2 RSSI chain -- 2 s p75 prefilter + dt-scaled Kalman (Q 0.8 dB^2/s, R 25 dB^2):
  `core/signal/cal2_rssi.mjs`, `core/signal/kalman.mjs`. This is the chain the research report's
  `flap.py` replayed to count the -65 dBm "flap" (threshold crossing) rates.
* LOC-FAR rule -- Kalman RSSI > -65 dBm (strict), RSSI age <= 10 s, GPS distance > 10 m, and the
  -65/-72 dBm hysteresis variant of the same rule: `docs/spec/LOC-FUSE.md` §8,
  `core/radar/radar.mjs` (`strongRssiOverridesGps`).
* `radar_plot` LOG-v1 buckets: `core/radar/radar.mjs` (`RADAR_PLOT_LOG`, `meterBucket`,
  `rssiBucket`).
* Turn-360 body-turn estimator and its filter-lag model: `core/radar/rssi_est.mjs`
  (`estimateBearingFromTurn`: 12 x 30 deg sector medians + cardioid least squares) and the research
  report's `turnlag.py` (14 dB cardioid body loss, sigma 4 dB, 12 s turn, per-trial estimate).

Pass criteria come from `docs/research/radar-precision-2026-12-13.md` §4 ("Field verification
protocol"), verbatim.

Three of the six criteria (FC-3, FC-4, FC-5) cannot be measured from LOG-v1 as it exists today and
are reported as `MANUAL` with the reason (see `MANUAL_ROWS`), never as PASS. Do not add an invented
log field to make a row go green: file the log change instead. FC-2 is graded from
`radar_plot.detail.bearing` (on main since 65e0fb4, LOC-FUSE section 8) and stays `NO_DATA` with the
reason when the key is absent or inconsistent, which is not the same as PASS.

Usage:
    python3 tools/radar/field_check.py --segment side=0-120 --segment 5m=120-240 logs/*.jsonl
    python3 tools/radar/field_check.py --json --segment side=12:04:00-12:06:00 phone-a.jsonl

Segment bounds are either seconds from the log's first record (`0-120`) or the local wall-clock
times the operator noted at each position (`12:04:00-12:06:00`, same timezone as this machine).

Exit codes:
    0  every log-checkable criterion PASS (manual rows still need the screenshots)
    1  at least one criterion FAIL
    2  invalid arguments, unreadable file, or malformed LOG-v1 JSONL
    3  inconclusive: a criterion had no data in scope (nothing is reported as PASS)
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
import sys
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

# ---------------------------------------------------------------------------------------------
# Constants -- ports of the shipped sources. Change them here only if the source changes.
# ---------------------------------------------------------------------------------------------

# core/signal/cal2_rssi.mjs CAL2_CONSTANTS
CAL2 = {
    "process_noise_q_per_sec": 0.8,
    "measurement_noise_r": 25.0,
    "min_dt_sec": 0.05,
    "prefilter_window_sec": 2.0,
    "prefilter_quantile": 0.75,
    "timeout_sec": 30.0,
    "rx_offset_dbm": 0.0,
    "min_valid_rssi_dbm": -127.0,
    "max_valid_rssi_dbm": 20.0,
}

# core/radar/radar.mjs RADAR6.closeRssiDbm / closeRssiMaxAgeSec + the -72 dBm hysteresis exit
# from docs/research/radar-precision-2026-12-13.md RC7 (flap.py's hysteresis variant).
LOC_FAR = {
    "close_rssi_dbm": -65.0,
    "close_rssi_max_age_sec": 10.0,
    "close_rssi_min_gps_m": 10.0,
    "hysteresis_exit_dbm": -72.0,
}

# core/radar/radar.mjs RADAR_PLOT_LOG
METER_BOUNDS = [2.0, 5.0, 10.0, 20.0, 50.0, 100.0, 250.0]
METER_LABELS = ["le2", "le5", "le10", "le20", "le50", "le100", "le250", "gt250"]
RSSI_BOUNDS = [-55.0, -65.0, -75.0]
RSSI_LABELS = ["gt55", "gt65", "gt75", "le75"]

# Research §4 pass criteria.
MIN_OVERRIDE_COVERAGE = 0.95
MAX_FLIPS_PER_HOUR = 2.0
TURN_TOLERANCE_DEG = 30.0

# core/radar/rssi_est.mjs RSSI_EST (body-turn subset) + the research turnlag.py simulation.
TURN = {
    "tx_power_dbm": -59.0,
    "sector_count": 12,
    "min_samples": 8,
    "min_coverage_deg": 240.0,
    "min_contrast_db": 4.0,
    "min_spread_deg": 30.0,
    "max_spread_deg": 60.0,
    "body_loss_db": 14.0,
    "noise_sigma_db": 4.0,
    "turn_sec": 12.0,
    "long_turn_sec": 20.0,
    "trials": 120,
    "seed": 20261213,
}

DEFAULT_TURN_SEC = 12.0  # iOS findTurnDurationSec

MANUAL_ROWS: Dict[str, str] = {
    "FC-3": (
        "Neither the drawn ring radius nor the zoom range is logged, so 'label equals the drawn "
        "ring within one ring' is a screenshot judgement (iOS ring/point scale, RC2). Log gap "
        "filed as task 7364ffd4 (LOG-RADAR-FIELDS)."
    ),
    "FC-4": (
        "LOG-v1 has no turn-capture event (heading/RSSI pairs stay in RAM), so the Turn 360 cone "
        "error cannot be measured from the log; the advisory below models the filter lag only. "
        "Log gap filed as task 7364ffd4 (LOG-RADAR-FIELDS)."
    ),
    "FC-5": (
        "radar_plot logs no own/peer accuracy bucket and no truth bearing, so 'arrow within "
        "+/-30 deg at 40 m with GPS accuracy <= 10 m' cannot be read back (F6 proposes the "
        "accuracy buckets). Judge from the outdoor screenshot. Log gap filed as task "
        "7364ffd4 (LOG-RADAR-FIELDS)."
    ),
}


class LogParseError(ValueError):
    """Malformed LOG-v1 JSONL input."""


# ---------------------------------------------------------------------------------------------
# LOG-v1 loading
# ---------------------------------------------------------------------------------------------


def load_jsonl(paths: Sequence[Path]) -> List[Dict[str, Any]]:
    """Load and validate LOG-v1 records from one or more JSONL exports."""
    records: List[Dict[str, Any]] = []
    for path in paths:
        try:
            raw = path.read_text(encoding="utf-8")
        except OSError as exc:
            raise FileNotFoundError(f"cannot read {path.name}: {exc.strerror or exc}") from exc
        for lineno, line in enumerate(raw.splitlines(), start=1):
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError as exc:
                raise LogParseError(f"{path.name}:{lineno}: not JSON ({exc.msg})") from exc
            if not isinstance(rec, dict):
                raise LogParseError(f"{path.name}:{lineno}: record is not a JSON object")
            if rec.get("v") != 1:
                raise LogParseError(f"{path.name}:{lineno}: expected LOG-v1 record with v=1")
            if not isinstance(rec.get("ts_ms"), (int, float)):
                raise LogParseError(f"{path.name}:{lineno}: missing numeric ts_ms")
            if not isinstance(rec.get("ev"), str):
                raise LogParseError(f"{path.name}:{lineno}: missing ev")
            if rec.get("detail") is not None and not isinstance(rec["detail"], dict):
                raise LogParseError(f"{path.name}:{lineno}: detail is not an object")
            records.append(rec)
    records.sort(key=lambda r: r["ts_ms"])
    return records


# ---------------------------------------------------------------------------------------------
# CAL-2 RSSI chain (ports of core/signal/kalman.mjs + core/signal/cal2_rssi.mjs)
# ---------------------------------------------------------------------------------------------


def p75_of_sorted(sorted_asc: Sequence[float]) -> float:
    """Nearest-rank 75th percentile: idx = floor((3n - 1) / 4)."""
    n = len(sorted_asc)
    if n == 0:
        raise ValueError("p75_of_sorted requires at least 1 sample")
    return sorted_asc[(3 * n - 1) // 4]


class P75Prefilter:
    """Rolling 2 s 75th-percentile prefilter (RssiP75Prefilter)."""

    def __init__(self, window_sec: float = CAL2["prefilter_window_sec"]) -> None:
        self.window_sec = window_sec
        self.samples: List[Tuple[float, float]] = []

    def reset(self) -> None:
        self.samples = []

    def push(self, rssi_dbm: float, t_sec: float) -> float:
        cutoff = t_sec - self.window_sec
        self.samples = [s for s in self.samples if cutoff <= s[0] <= t_sec]
        self.samples.append((t_sec, rssi_dbm))
        return p75_of_sorted(sorted(s[1] for s in self.samples))


class RssiKalman:
    """1D scalar Kalman filter (RssiKalmanFilter)."""

    def __init__(self, process_noise_q: float, measurement_noise_r: float) -> None:
        self.q = process_noise_q
        self.r = measurement_noise_r
        self.x: Optional[float] = None
        self.p: Optional[float] = None
        self.sample_count = 0

    def reset(self) -> None:
        self.x = None
        self.p = None
        self.sample_count = 0

    def update(self, rssi_dbm: float, dt_sec: Optional[float]) -> float:
        if not CAL2["min_valid_rssi_dbm"] <= rssi_dbm <= CAL2["max_valid_rssi_dbm"]:
            raise ValueError(f"rssi_dbm out of range: {rssi_dbm}")
        if dt_sec is not None and not dt_sec > 0:
            raise ValueError(f"dt_sec must be None or > 0: {dt_sec}")
        if self.x is None:
            self.x = rssi_dbm
            self.p = self.r
        else:
            q_eff = self.q * dt_sec if dt_sec is not None else self.q
            p_pred = self.p + q_eff
            k = p_pred / (p_pred + self.r)
            self.x = self.x + k * (rssi_dbm - self.x)
            self.p = (1.0 - k) * p_pred
        self.sample_count += 1
        return self.x


class Cal2Tracker:
    """Per-peer CAL-2 pipeline: offset -> p75 prefilter -> Kalman (Cal2RssiTracker without UI)."""

    def __init__(self) -> None:
        self.prefilter = P75Prefilter()
        self.kalman = RssiKalman(CAL2["process_noise_q_per_sec"], CAL2["measurement_noise_r"])
        self.last_seen_sec: Optional[float] = None

    def reset(self) -> None:
        self.prefilter.reset()
        self.kalman.reset()
        self.last_seen_sec = None

    def update(self, raw_rssi_dbm: float, t_sec: float) -> float:
        clamped = max(
            CAL2["min_valid_rssi_dbm"],
            min(CAL2["max_valid_rssi_dbm"], raw_rssi_dbm + CAL2["rx_offset_dbm"]),
        )
        if self.last_seen_sec is not None and t_sec - self.last_seen_sec > CAL2["timeout_sec"]:
            self.prefilter.reset()
            self.kalman.reset()
        prefiltered = self.prefilter.push(clamped, t_sec)
        if self.last_seen_sec is not None and t_sec > self.last_seen_sec:
            dt_sec = max(CAL2["min_dt_sec"], t_sec - self.last_seen_sec)
        else:
            dt_sec = CAL2["min_dt_sec"] if self.kalman.sample_count > 0 else None
        filtered = self.kalman.update(prefiltered, dt_sec)
        self.last_seen_sec = t_sec
        return filtered


def count_threshold_flips(
    series: Sequence[float],
    enter_dbm: float = LOC_FAR["close_rssi_dbm"],
    exit_dbm: Optional[float] = None,
) -> int:
    """Count state transitions of the LOC-FAR test over a Kalman RSSI series.

    `exit_dbm is None` is the strict rule (state = rssi > enter). Otherwise the state enters
    above `enter_dbm` and leaves only below `exit_dbm` (the -65/-72 dBm hysteresis variant).
    """
    state: Optional[bool] = None
    flips = 0
    for value in series:
        if exit_dbm is None:
            new_state = value > enter_dbm
            if state is not None and new_state != state:
                flips += 1
            state = new_state
            continue
        if state is None:
            state = value > enter_dbm
        elif state:
            if value < exit_dbm:
                state = False
                flips += 1
        elif value > enter_dbm:
            state = True
            flips += 1
    return flips


# ---------------------------------------------------------------------------------------------
# Turn-360 body-turn estimator + lag model (ports of core/radar/rssi_est.mjs / turnlag.py)
# ---------------------------------------------------------------------------------------------


def _normalize_deg(deg: float) -> float:
    out = math.fmod(deg, 360.0)
    if out < 0:
        out += 360.0
    return out


def _signed_deg(deg: float) -> float:
    """Map to (-180, 180]."""
    out = _normalize_deg(deg)
    return out - 360.0 if out > 180.0 else out


def _solve3x3(mat: Sequence[Sequence[float]], rhs: Sequence[float]) -> Optional[List[float]]:
    a = [list(row) + [rhs[i]] for i, row in enumerate(mat)]
    for col in range(3):
        pivot = max(range(col, 3), key=lambda r: abs(a[r][col]))
        if abs(a[pivot][col]) < 1e-10:
            return None
        if pivot != col:
            a[col], a[pivot] = a[pivot], a[col]
        for r in range(3):
            if r == col:
                continue
            factor = a[r][col] / a[col][col]
            for c in range(col, 4):
                a[r][c] -= factor * a[col][c]
    return [a[i][3] / a[i][i] for i in range(3)]


def estimate_bearing_from_turn(
    samples: Sequence[Tuple[float, float]],
    min_samples: int = TURN["min_samples"],
    min_coverage_deg: float = TURN["min_coverage_deg"],
    min_contrast_db: float = TURN["min_contrast_db"],
) -> Optional[Dict[str, float]]:
    """`estimateBearingFromTurn`: sector medians + cardioid least squares -> {bearing, spread}."""
    clean = [(_normalize_deg(h), r) for h, r in samples if math.isfinite(h) and math.isfinite(r)]
    if len(clean) < min_samples:
        return None
    sector_width = 360.0 / TURN["sector_count"]
    buckets: List[List[float]] = [[] for _ in range(TURN["sector_count"])]
    for heading, rssi in clean:
        buckets[min(TURN["sector_count"] - 1, int(heading // sector_width))].append(rssi)
    sectors = [
        (math.radians((i + 0.5) * sector_width), statistics.median(buckets[i]))
        for i in range(TURN["sector_count"])
        if buckets[i]
    ]
    coverage_deg = len(sectors) * sector_width
    if coverage_deg < min_coverage_deg or len(sectors) < 4:
        return None
    rssi_values = [s[1] for s in sectors]
    contrast_db = max(rssi_values) - min(rssi_values)
    if contrast_db < min_contrast_db:
        return None

    m = len(sectors)
    sum_c = sum_s = sum_cc = sum_ss = sum_cs = sum_r = sum_rc = sum_rs = 0.0
    for rad, rssi in sectors:
        c, s = math.cos(rad), math.sin(rad)
        sum_c += c
        sum_s += s
        sum_cc += c * c
        sum_ss += s * s
        sum_cs += c * s
        sum_r += rssi
        sum_rc += rssi * c
        sum_rs += rssi * s
    sol = _solve3x3(
        [[m, sum_c, sum_s], [sum_c, sum_cc, sum_cs], [sum_s, sum_cs, sum_ss]],
        [sum_r, sum_rc, sum_rs],
    )
    if sol is None:
        return None
    a0, c_coef, s_coef = sol
    amp = math.hypot(c_coef, s_coef)
    if not math.isfinite(amp) or amp < min_contrast_db * 0.25:
        return None
    bearing_deg = _normalize_deg(math.degrees(math.atan2(s_coef, c_coef)))
    sq_err = 0.0
    for rad, rssi in sectors:
        pred = a0 + c_coef * math.cos(rad) + s_coef * math.sin(rad)
        sq_err += (rssi - pred) ** 2
    res_rms = math.sqrt(sq_err / m)
    snr = amp / max(1.0, res_rms)
    spread = TURN["min_spread_deg"] + (
        (TURN["max_spread_deg"] - TURN["min_spread_deg"]) / (1.0 + max(0.0, snr - 0.5))
    )
    return {
        "bearing_deg": bearing_deg,
        "spread_deg": min(TURN["max_spread_deg"], max(TURN["min_spread_deg"], spread)),
        "samples": float(len(clean)),
        "coverage_deg": coverage_deg,
        "contrast_db": contrast_db,
    }


def simulate_turn_error(
    advert_hz: float,
    turn_sec: float = DEFAULT_TURN_SEC,
    direction: int = 1,
    filtered: bool = True,
    trials: int = TURN["trials"],
    seed: int = TURN["seed"],
    noise_sigma_db: float = TURN["noise_sigma_db"],
) -> Optional[Dict[str, float]]:
    """`turnlag.py`: body-turn bearing error for raw vs CAL-2-filtered samples.

    Model: the friend's true bearing is 0 deg; the finder's heading sweeps 0..360 deg over
    `turn_sec` at constant rate `direction`; body attenuation is a 14 dB cardioid around the
    heading (`rssi = tx - loss/2 * (1 - cos(heading - truth))`), plus Gaussian noise. The error is
    `estimate - truth`, so the sign follows the rotation direction exactly as in the report.
    """
    rng = random.Random(seed)
    rate = 360.0 / turn_sec
    errors: List[float] = []
    for _ in range(trials):
        tracker = Cal2Tracker()
        samples: List[Tuple[float, float]] = []
        count = max(int(turn_sec * advert_hz), 1)
        for i in range(count):
            # Advert times jittered inside the turn window (uniform inter-arrival).
            t = turn_sec * (i + rng.random()) / count
            heading = _normalize_deg(direction * rate * t)
            rel = math.radians(_signed_deg(0.0 - heading))
            true_rssi = TURN["tx_power_dbm"] - (TURN["body_loss_db"] / 2.0) * (1.0 - math.cos(rel))
            observed = true_rssi + rng.gauss(0.0, noise_sigma_db)
            value = tracker.update(observed, t) if filtered else observed
            samples.append((heading, value))
        est = estimate_bearing_from_turn(samples)
        if est is None:
            continue
        errors.append(_signed_deg(est["bearing_deg"] - 0.0))
    if not errors:
        return None
    return {
        "trials": float(len(errors)),
        "mean_deg": statistics.fmean(errors),
        "median_abs_deg": statistics.median(abs(e) for e in errors),
    }


# ---------------------------------------------------------------------------------------------
# Segments
# ---------------------------------------------------------------------------------------------


@dataclass(frozen=True)
class Segment:
    label: str
    start_ms: float
    end_ms: float


def _parse_bound_clock(token: str, base_ms: float) -> float:
    parts = token.split(":")
    if len(parts) not in (2, 3):
        raise ValueError(f"bad clock time {token!r}")
    try:
        nums = [int(p) for p in parts]
    except ValueError as exc:
        raise ValueError(f"bad clock time {token!r}") from exc
    if len(nums) == 2:
        hour, minute, second = 0, nums[0], nums[1]
    else:
        hour, minute, second = nums
    if not (0 <= hour < 24 and 0 <= minute < 60 and 0 <= second < 60):
        raise ValueError(f"bad clock time {token!r}")
    base = datetime.fromtimestamp(base_ms / 1000.0)
    stamp = base.replace(hour=hour, minute=minute, second=second, microsecond=0)
    # The run may straddle local midnight; keep the bound closest to the log start.
    if stamp < base - timedelta(hours=12):
        stamp += timedelta(days=1)
    return stamp.timestamp() * 1000.0


def parse_segment(spec: str, base_ms: float) -> Segment:
    if "=" not in spec:
        raise ValueError(f"segment {spec!r} must be LABEL=START-END")
    label, _, bounds = spec.partition("=")
    label = label.strip().lower()
    if not label:
        raise ValueError(f"segment {spec!r} has an empty label")
    if "-" not in bounds:
        raise ValueError(f"segment {spec!r} must be LABEL=START-END")
    start_token, _, end_token = bounds.rpartition("-")
    if not start_token:
        raise ValueError(f"segment {spec!r} is missing a start bound")

    def bound(token: str) -> float:
        token = token.strip()
        if ":" in token:
            return _parse_bound_clock(token, base_ms)
        return base_ms + float(token) * 1000.0

    start_ms = bound(start_token)
    end_ms = bound(end_token)
    if end_ms <= start_ms:
        raise ValueError(f"segment {spec!r} ends before it starts")
    return Segment(label=label, start_ms=start_ms, end_ms=end_ms)


# ---------------------------------------------------------------------------------------------
# Analysis
# ---------------------------------------------------------------------------------------------

PASS = "PASS"
FAIL = "FAIL"
MANUAL = "MANUAL"
NO_DATA = "NO-DATA"


@dataclass
class Row:
    row_id: str
    criterion: str
    status: str
    aggregate: str
    note: str = ""

    def to_dict(self) -> Dict[str, str]:
        out = {
            "id": self.row_id,
            "criterion": self.criterion,
            "status": self.status,
            "aggregate": self.aggregate,
        }
        if self.note:
            out["why"] = self.note
        return out


@dataclass
class RadarPlot:
    ts_ms: float
    peer_key: str
    label: str
    override: bool
    halo_b: str
    dist_b: str
    rssi_b: str
    #: `detail.bearing` when it is a real JSON boolean: whether the phone drew a direction.
    bearing: Optional[bool] = None
    #: Whether the key was present at all (a non-boolean value is logged but not gradeable).
    bearing_logged: bool = False

    @property
    def signature(self) -> Tuple[str, bool]:
        return (self.label, self.override)


@dataclass
class Scope:
    plots: List[RadarPlot] = field(default_factory=list)
    peer_seen: List[Tuple[float, str, float]] = field(default_factory=list)  # ts_ms, peer, rssi

    def plots_in(self, segment: Optional[Segment]) -> List[RadarPlot]:
        if segment is None:
            return list(self.plots)
        return [p for p in self.plots if segment.start_ms <= p.ts_ms <= segment.end_ms]

    def peer_seen_in(self, segment: Optional[Segment]) -> List[Tuple[float, str, float]]:
        if segment is None:
            return list(self.peer_seen)
        return [s for s in self.peer_seen if segment.start_ms <= s[0] <= segment.end_ms]


def build_scope(records: Iterable[Dict[str, Any]], segments: Sequence[Segment]) -> Scope:
    scope = Scope()
    for rec in records:
        if segments and not any(s.start_ms <= rec["ts_ms"] <= s.end_ms for s in segments):
            continue
        detail = rec.get("detail") or {}
        if rec["ev"] == "radar_plot":
            scope.plots.append(
                RadarPlot(
                    ts_ms=float(rec["ts_ms"]),
                    peer_key=str(rec.get("peer") or ""),
                    label=str(detail.get("label") or "unknown"),
                    override=detail.get("rssi_override") is True,
                    halo_b=str(detail.get("halo_b") or "none"),
                    dist_b=str(detail.get("gps_dist_b") or "none"),
                    rssi_b=str(detail.get("rssi_b") or "none"),
                    bearing=detail.get("bearing") if isinstance(detail.get("bearing"), bool) else None,
                    bearing_logged="bearing" in detail,
                )
            )
        elif rec["ev"] == "peer_seen":
            rssi = detail.get("rssi")
            if isinstance(rssi, (int, float)):
                scope.peer_seen.append((float(rec["ts_ms"]), str(rec.get("peer") or ""), float(rssi)))
    return scope


def _bucket_bounds(label: str, bounds: Sequence[float]) -> Optional[Tuple[float, float]]:
    """(lower, upper) edges of a metre bucket; 'none'/unknown -> None."""
    if label not in METER_LABELS:
        return None
    idx = METER_LABELS.index(label)
    lower = 0.0 if idx == 0 else bounds[idx - 1]
    upper = math.inf if idx >= len(bounds) else bounds[idx]
    return lower, upper


def _pct(value: float) -> str:
    return f"{100.0 * value:.1f}%"


def _peer_count(values: Iterable[str]) -> int:
    return len({v for v in values if v})


def criterion_override(plots: Sequence[RadarPlot]) -> Row:
    """FC-1: indoors side by side, rssi_override/contradicted >= 95 % of radar_plot ticks."""
    criterion = "Indoors side by side: rssi_override/contradicted >= 95% of radar_plot ticks"
    if not plots:
        return Row("FC-1", criterion, NO_DATA, "no radar_plot tick in the side-by-side segment")
    ticks = len(plots)
    override = sum(1 for p in plots if p.override)
    contradicted_only = sum(
        1
        for p in plots
        if not p.override and p.rssi_b in {"gt55", "gt65", "gt75"} and p.dist_b in {"gt50", "gt100", "gt250"}
    )
    coverage = override / ticks
    status = PASS if coverage >= MIN_OVERRIDE_COVERAGE else FAIL
    aggregate = (
        f"{ticks} ticks · override {_pct(coverage)} (need >= {_pct(MIN_OVERRIDE_COVERAGE)}) · "
        f"strong-RSSI+far-GPS but no override {_pct(contradicted_only / ticks)} · "
        f"{_peer_count(p.peer_key for p in plots)} peer(s)"
    )
    return Row("FC-1", criterion, status, aggregate)


def criterion_bearing_hidden(plots: Sequence[RadarPlot]) -> Row:
    """FC-2: indoors, no bearing is drawn.

    Graded from `radar_plot.detail.bearing`, the boolean `core/radar/radar.mjs`
    `radarPlotLogDetail` emits from `Plot.bearingKnown` (LOC-FUSE §8; the key has been on main
    since 65e0fb4, RADAR-PRECISION). The flag says whether the phone drew a direction, so
    "no bearing shown indoors" is readable straight from the log: every in-scope tick must say
    false. A log that never carries the key is not a FAIL — it predates the flag (or comes from a
    build without it), so it stays ungreadable and says so instead of guessing.
    """
    criterion = "Indoors: no bearing is shown"
    if not plots:
        return Row("FC-2", criterion, NO_DATA, "no radar_plot tick in the side-by-side segment")
    logged = [p for p in plots if p.bearing_logged]
    graded = [p for p in plots if p.bearing is not None]
    if not logged:
        return Row(
            "FC-2",
            criterion,
            NO_DATA,
            f"detail.bearing absent on all {len(plots)} radar_plot tick(s): the log predates the "
            "bearing flag (on main since 65e0fb4, LOC-FUSE \u00a78) or came from a build without "
            "RADAR-PRECISION, so 'no bearing shown' cannot be read back - judge from the screenshot",
        )
    if not graded:
        return Row(
            "FC-2",
            criterion,
            NO_DATA,
            f"detail.bearing is not a boolean on any of the {len(logged)} tick(s) carrying it "
            "(expected true/false), so the flag is not gradeable",
        )
    if len(graded) != len(plots):
        return Row(
            "FC-2",
            criterion,
            NO_DATA,
            f"detail.bearing present on only {len(graded)}/{len(plots)} tick(s): the flag is not "
            "logged consistently, so 'no bearing shown' cannot be read back from this log",
        )
    shown = sum(1 for p in graded if p.bearing is True)
    hidden = len(graded) - shown
    status = FAIL if shown else PASS
    aggregate = (
        f"{len(graded)} ticks \u00b7 bearing shown {shown} \u00b7 hidden {hidden} "
        f"({_pct(hidden / len(graded))}) \u00b7 {_peer_count(p.peer_key for p in graded)} peer(s)"
    )
    note = (
        ""
        if status == PASS
        else "a direction was drawn indoors: the F2 bearing path must report bearing_known=false "
        "inside (plotR6 / Plot.bearingKnown)"
    )
    return Row("FC-2", criterion, status, aggregate, note)


def criterion_flips(plots: Sequence[RadarPlot]) -> Row:
    """FC-6: LOC-FAR state flips <= 2/h while standing still (radar_plot detail changes)."""
    criterion = "Standing still: LOC-FAR state flips <= 2/h"
    if not plots:
        return Row("FC-6", criterion, NO_DATA, "no radar_plot tick in the side-by-side segment")
    by_peer: Dict[str, List[RadarPlot]] = {}
    for plot in plots:
        by_peer.setdefault(plot.peer_key, []).append(plot)
    worst_rate = 0.0
    worst_flips = 0
    rates: List[float] = []
    graded = 0
    for series in by_peer.values():
        series.sort(key=lambda p: p.ts_ms)
        span_h = (series[-1].ts_ms - series[0].ts_ms) / 3_600_000.0
        if span_h <= 0:
            continue
        flips = sum(
            1 for prev, cur in zip(series, series[1:]) if prev.signature != cur.signature
        )
        rate = flips / span_h
        rates.append(rate)
        graded += 1
        if rate > worst_rate:
            worst_rate, worst_flips = rate, flips
    if graded == 0:
        return Row("FC-6", criterion, NO_DATA, "no peer has two or more radar_plot ticks to compare")
    status = PASS if worst_rate <= MAX_FLIPS_PER_HOUR else FAIL
    aggregate = (
        f"worst {worst_flips} flips in {_span_text(plots)} = {worst_rate:.1f}/h "
        f"(need <= {MAX_FLIPS_PER_HOUR:.1f}/h) · mean {statistics.fmean(rates):.1f}/h · "
        f"{graded} peer(s)"
    )
    return Row("FC-6", criterion, status, aggregate)


def _span_text(plots: Sequence[RadarPlot]) -> str:
    if not plots:
        return "0 s"
    span_s = (max(p.ts_ms for p in plots) - min(p.ts_ms for p in plots)) / 1000.0
    return f"{span_s:.0f} s"


def advisory_label_rule(plots: Sequence[RadarPlot]) -> Row:
    """Label kind vs the logged buckets (r6Label rule). Not the ring-position criterion."""
    decidable = violated = skipped = 0
    for plot in plots:
        if plot.override:
            continue
        dist = _bucket_bounds(plot.dist_b, METER_BOUNDS)
        halo = _bucket_bounds(plot.halo_b, METER_BOUNDS)
        if dist is None or halo is None:
            skipped += 1
            continue
        dist_lo, dist_hi = dist
        halo_lo, halo_hi = halo
        decidable += 1
        if plot.label == "exact" and not (dist_lo > 2.0 * halo_hi):
            violated += 1
        elif plot.label == "approx" and (dist_hi <= halo_lo or dist_lo > 2.0 * halo_hi):
            violated += 1
        elif plot.label == "close" and dist_lo > halo_hi:
            violated += 1
    if decidable == 0:
        return Row(
            "ADV-LABEL",
            "Advisory: label kind consistent with logged buckets (r6Label rule)",
            NO_DATA,
            f"nothing decidable: {skipped} tick(s) skipped (override or 'none' bucket)",
        )
    aggregate = (
        f"{violated}/{decidable} ticks break r6Label ({_pct(violated / decidable)}) · "
        f"{skipped} not decidable"
    )
    return Row(
        "ADV-LABEL",
        "Advisory: label kind consistent with logged buckets (r6Label rule)",
        PASS if violated == 0 else FAIL,
        aggregate,
        "advisory only: the ring-position criterion FC-3 is a screenshot judgement",
    )


def advisory_flap_mechanism(peer_seen: Sequence[Tuple[float, str, float]]) -> Row:
    """CAL-2 replay of peer_seen RSSI, the report's flap.py: -65 dBm crossing rates."""
    criterion = "Advisory: CAL-2 -65 dBm crossings per hour (flap.py replay)"
    by_peer: Dict[str, List[Tuple[float, float]]] = {}
    for ts_ms, peer, rssi in peer_seen:
        by_peer.setdefault(peer, []).append((ts_ms, rssi))
    strict_rates: List[float] = []
    hysteresis_rates: List[float] = []
    for samples in by_peer.values():
        samples.sort()
        span_h = (samples[-1][0] - samples[0][0]) / 3_600_000.0
        if span_h <= 0:
            continue
        tracker = Cal2Tracker()
        series = [tracker.update(rssi, ts_ms / 1000.0) for ts_ms, rssi in samples]
        strict_rates.append(count_threshold_flips(series) / span_h)
        hysteresis_rates.append(
            count_threshold_flips(series, exit_dbm=LOC_FAR["hysteresis_exit_dbm"]) / span_h
        )
    if not strict_rates:
        return Row("ADV-CAL2", criterion, NO_DATA, "no peer_seen RSSI series long enough")
    return Row(
        "ADV-CAL2",
        criterion,
        PASS,
        f"worst strict {max(strict_rates):.1f}/h · worst -65/-72 dBm hysteresis "
        f"{max(hysteresis_rates):.1f}/h · {len(strict_rates)} peer(s)",
        "advisory: the fps the RSSI bound has to absorb; FC-6 grades the state actually logged",
    )


def advisory_turn_lag(peer_seen: Sequence[Tuple[float, str, float]]) -> Row:
    """turnlag.py at the advert rate this log actually shows (peer_seen is 1 Hz-throttled)."""
    criterion = "Advisory: modelled Turn-360 lag bias at this log's advert rate"
    gaps: List[float] = []
    by_peer: Dict[str, List[float]] = {}
    for ts_ms, peer, _rssi in peer_seen:
        by_peer.setdefault(peer, []).append(ts_ms)
    for stamps in by_peer.values():
        stamps.sort()
        gaps.extend((b - a) / 1000.0 for a, b in zip(stamps, stamps[1:]) if b > a)
    if not gaps:
        return Row("ADV-TURN", criterion, NO_DATA, "no peer_seen gaps to estimate an advert rate")
    median_gap = statistics.median(gaps)
    advert_hz = 1.0 / median_gap if median_gap > 0 else 0.0
    advert_hz = min(max(advert_hz, 0.2), 20.0)
    parts: List[str] = []
    for direction, word in ((1, "cw"), (-1, "ccw")):
        raw = simulate_turn_error(advert_hz, DEFAULT_TURN_SEC, direction, filtered=False)
        filt = simulate_turn_error(advert_hz, DEFAULT_TURN_SEC, direction, filtered=True)
        if raw is None or filt is None:
            continue
        parts.append(
            f"{word} 12 s: filtered {filt['mean_deg']:+.0f}° / raw {raw['mean_deg']:+.0f}° "
            f"(median |err| {filt['median_abs_deg']:.0f}° / {raw['median_abs_deg']:.0f}°)"
        )
    if not parts:
        return Row("ADV-TURN", criterion, NO_DATA, "turn model produced no estimate")
    return Row(
        "ADV-TURN",
        criterion,
        PASS,
        f"~{advert_hz:.1f} Hz (peer_seen is 1 Hz-throttled, so a lower bound) · " + " · ".join(parts),
        f"advisory: {TURN['trials']} trials, {TURN['body_loss_db']:.0f} dB cardioid, "
        f"sigma {TURN['noise_sigma_db']:.0f} dB; tolerance is +/-{TURN_TOLERANCE_DEG:.0f}°",
    )


def advisory_outdoor(plots: Sequence[RadarPlot]) -> Row:
    """Bucket distribution in the 40 m outdoor segment (no accuracy, no truth bearing)."""
    criterion = "Advisory: outdoor 40 m bucket mix"
    if not plots:
        return Row("ADV-OUT", criterion, NO_DATA, "no radar_plot tick in the outdoor segment")
    ticks = len(plots)
    exact = sum(1 for p in plots if p.label == "exact")
    near_40 = sum(1 for p in plots if p.dist_b in {"le50"})
    weak_rssi = sum(1 for p in plots if p.rssi_b in {"le75", "none"})
    return Row(
        "ADV-OUT",
        criterion,
        PASS,
        f"{ticks} ticks · label exact {_pct(exact / ticks)} · gps_dist_b le50 {_pct(near_40 / ticks)} · "
        f"rssi_b le75/none {_pct(weak_rssi / ticks)}",
        "advisory: with accuracy buckets and a bearing flag absent, only the mix is readable",
    )


@dataclass
class Report:
    rows: List[Row]
    files: int
    records: int
    peers: int
    timeline: str

    def to_dict(self) -> Dict[str, Any]:
        graded = [r for r in self.graded_rows if r.status in (PASS, FAIL)]
        return {
            "files": self.files,
            "records": self.records,
            "peers": self.peers,
            "timeline": self.timeline,
            "graded_criteria": len(graded),
            "all_graded_passed": all(r.status == PASS for r in graded),
            "rows": [r.to_dict() for r in self.rows],
        }

    @property
    def graded_rows(self) -> List[Row]:
        """Only the FC-* criteria are graded; ADV-* rows are evidence, never a verdict."""
        return [r for r in self.rows if r.row_id.startswith("FC-")]

    @property
    def exit_code(self) -> int:
        graded = self.graded_rows
        if any(r.status == FAIL for r in graded):
            return 1
        if any(r.status == NO_DATA for r in graded):
            return 3
        return 0


def find_segment(segments: Sequence[Segment], *needles: str) -> Optional[Segment]:
    for needle in needles:
        for segment in segments:
            if needle in segment.label:
                return segment
    return None


def analyse(records: Sequence[Dict[str, Any]], segments: Sequence[Segment], file_count: int) -> Report:
    scope = build_scope(records, segments)
    side = find_segment(segments, "side")
    outdoor = find_segment(segments, "out", "40")

    side_plots = scope.plots_in(side) if side else []
    side_peer_seen = scope.peer_seen_in(side) if side else []
    outdoor_plots = scope.plots_in(outdoor) if outdoor else []

    rows: List[Row] = [
        criterion_override(side_plots),
        criterion_bearing_hidden(side_plots),
        Row(
            "FC-3",
            "Label equals the drawn ring within one ring",
            MANUAL,
            "not in LOG-v1 (screenshots)",
            MANUAL_ROWS["FC-3"],
        ),
        Row(
            "FC-4",
            f"Turn 360 cone within +/-{TURN_TOLERANCE_DEG:.0f}° of truth, both directions",
            MANUAL,
            "not in LOG-v1 (no turn-capture event)",
            MANUAL_ROWS["FC-4"],
        ),
        Row(
            "FC-5",
            f"Outdoors 40 m, GPS acc <= 10 m: arrow within +/-{TURN_TOLERANCE_DEG:.0f}°",
            MANUAL,
            "not in LOG-v1 (no accuracy bucket)",
            MANUAL_ROWS["FC-5"],
        ),
        criterion_flips(side_plots),
    ]
    rows.extend(
        [
            advisory_label_rule(side_plots or scope.plots),
            advisory_flap_mechanism(side_peer_seen),
            advisory_turn_lag(side_peer_seen or scope.peer_seen),
            advisory_outdoor(outdoor_plots),
        ]
    )

    peers = _peer_count(p.peer_key for p in scope.plots) or _peer_count(s[1] for s in scope.peer_seen)
    timeline = (
        " · ".join(
            f"{s.label} +{(s.start_ms - records[0]['ts_ms']) / 1000.0:.0f}s-"
            f"+{(s.end_ms - records[0]['ts_ms']) / 1000.0:.0f}s"
            for s in segments
        )
        if segments
        else "whole log (no --segment given)"
    )
    return Report(
        rows=rows,
        files=file_count,
        records=len(records),
        peers=peers,
        timeline=timeline,
    )


# ---------------------------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------------------------


def format_table(report: Report) -> str:
    header = (
        f"RADAR-FIELD-1 field check -- {report.files} log file(s), {report.records} record(s), "
        f"{report.peers} peer(s)\n"
        f"scope: {report.timeline}\n"
    )
    lines = [header]
    id_w = max(len(r.row_id) for r in report.rows)
    crit_w = max(len(r.criterion) for r in report.rows)
    lines.append(f"{'ID'.ljust(id_w)}  {'CRITERION'.ljust(crit_w)}  {'STATUS':<7}  AGGREGATE")
    for row in report.rows:
        crit = row.criterion if len(row.criterion) <= crit_w else row.criterion[: crit_w - 1] + "…"
        lines.append(f"{row.row_id.ljust(id_w)}  {crit.ljust(crit_w)}  {row.status:<7}  {row.aggregate}")
        if row.note:
            lines.append(f"{' ' * (id_w + crit_w + 12)}└ {row.note}")
    graded = [r for r in report.graded_rows if r.status in (PASS, FAIL)]
    failed = [r.row_id for r in report.graded_rows if r.status == FAIL]
    no_data = [r.row_id for r in report.graded_rows if r.status == NO_DATA]
    manual = [r.row_id for r in report.rows if r.status == MANUAL]
    if failed:
        verdict = (
            f"RESULT: FAIL ({', '.join(failed)}) -- {len(graded) - len(failed)} of {len(graded)} "
            f"graded criteria passed"
        )
    elif no_data:
        verdict = f"RESULT: INCONCLUSIVE, no data for {', '.join(no_data)}"
    else:
        verdict = (
            f"RESULT: PASS on every log-checkable criterion "
            f"({len(graded)}/{len(graded)} graded; {len(manual)} still need the screenshots)"
        )
    lines.append("")
    lines.append(verdict)
    if manual:
        lines.append(f"still manual (screenshots, not in LOG-v1): {', '.join(manual)}")
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Aggregate-only LOG-v1 analyser for the radar field check (RADAR-FIELD-1).",
    )
    parser.add_argument("inputs", nargs="+", help="LOG-v1 JSONL exports")
    parser.add_argument(
        "--segment",
        action="append",
        default=[],
        metavar="LABEL=START-END",
        help="position window, seconds from the log start (0-120) or local clock time "
        "(12:04:00-12:06:00). Labels 'side' and 'out'/'40' select the graded windows.",
    )
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    args = parser.parse_args(argv)

    paths = [Path(p) for p in args.inputs]
    try:
        records = load_jsonl(paths)
    except (FileNotFoundError, LogParseError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    if not records:
        print("ERROR: no LOG-v1 records found.", file=sys.stderr)
        return 2

    base_ms = float(records[0]["ts_ms"])
    try:
        segments = [parse_segment(spec, base_ms) for spec in args.segment]
    except ValueError as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    report = analyse(records, segments, file_count=len(paths))
    if args.json:
        print(json.dumps(report.to_dict(), indent=2))
    else:
        print(format_table(report))
    return report.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
