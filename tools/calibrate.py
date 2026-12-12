#!/usr/bin/env python3
"""CAL-4 calibration fitter (stdlib only).

Reads `cal-v1.jsonl` logs (one `cal_window` record per 15 s bucket, written by DEBUG builds) and a
labels file describing what was true during each test segment, then fits the UNCALIBRATED constants:

  * RSSI -> distance per (tx platform, rx platform): txPower@1m, path-loss n, sigma, placement offsets
  * proximity band thresholds (Very close / Nearby / Far) on raw RSSI p75
  * N_static (infrastructure floor) and a (detectable advertisers per person)
  * close-ring thresholds for crowd levels 1..4 from density segments
  * festival acceptance: local level within +-1 of the ground-truth level >= 85 % of the time

Usage:
  python3 tools/calibrate.py --labels labels.json log1.jsonl [log2.jsonl ...] [--json report.json]
  python3 tools/calibrate.py --synthesize OUT_DIR [--seed 4]   # writes a synthetic log + labels
  python3 tools/calibrate.py --check-samples                   # samples in tools/samples are up to date

See docs/CALIBRATION_PLAN.md for the protocol and the labels format.
"""

from __future__ import annotations

import argparse
import json
import math
import random
import statistics
import sys
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Sequence, Tuple

WINDOW_MS = 120_000
BUCKET_MS = 15_000
DEFAULT_P_DET = 0.9
LEVEL_DENSITY_BOUNDS = (0.5, 1.5, 2.5, 4.0)  # p/m2: Quiet | Easy | Busy | Crowded | Packed
BAND_DISTANCE_BOUNDS = (2.0, 10.0)  # m: Very close <= 2 < Nearby <= 10 < Far
PROPOSED_BAND_THRESHOLDS = (-62, -78)
BAND_ACCURACY_TARGET = 0.80
BAND_GROSS_ERROR_MAX = 0.05
LEVEL_WITHIN_ONE_TARGET = 0.85
A_PRIOR_RANGE = (0.35, 1.0)

SAMPLES_DIR = Path(__file__).resolve().parent / "samples"
SAMPLE_LOG = "cal_synthetic.jsonl"
SAMPLE_LABELS = "cal_synthetic_labels.json"
SAMPLE_SEED = 4


class CalError(ValueError):
    pass


# ---------------------------------------------------------------------------------------------
# Parsing


def p75(samples: Sequence[int]) -> Optional[int]:
    """Nearest-rank 75th percentile, identical to CalibrationRecorder.p75 (iOS)."""
    if not samples:
        return None
    ordered = sorted(samples)
    rank = math.ceil(0.75 * len(ordered))
    return ordered[max(0, rank - 1)]


REQUIRED_KEYS = ("v", "kind", "os", "dev", "bucket_start_ms", "ts_ms", "n_window", "close_ring_n", "fg_sec", "peers")


def load_records(paths: Iterable[Path]) -> List[dict]:
    records: List[dict] = []
    for path in paths:
        with open(path, "r", encoding="utf-8") as fh:
            for line_no, raw in enumerate(fh, 1):
                raw = raw.strip()
                if not raw:
                    continue
                try:
                    obj = json.loads(raw)
                except json.JSONDecodeError as exc:
                    raise CalError(f"{path}:{line_no}: invalid JSON ({exc.msg})") from None
                if obj.get("kind") != "cal_window":
                    continue  # tolerate other record kinds in the same file
                missing = [k for k in REQUIRED_KEYS if k not in obj]
                if missing:
                    raise CalError(f"{path}:{line_no}: missing {', '.join(missing)}")
                if obj["v"] != 1:
                    raise CalError(f"{path}:{line_no}: unsupported v={obj['v']}")
                obj["os"] = str(obj["os"]).lower()
                records.append(obj)
    records.sort(key=lambda r: (r["dev"], r["ts_ms"]))
    return records


# Fields each segment type needs on top of type/start_ms/end_ms (ania review of ae35906).
SEGMENT_FIELDS = {
    "rssi": ("tx_id", "distance_m"),
    "static": (),
    "count": ("people",),
    "density": ("density",),
    "level": ("level",),
}


def load_labels(path: Path) -> dict:
    with open(path, "r", encoding="utf-8") as fh:
        labels = json.load(fh)
    if labels.get("v") != 1 or not isinstance(labels.get("segments"), list):
        raise CalError(f"{path}: expected {{\"v\": 1, \"segments\": [...]}}")
    for i, seg in enumerate(labels["segments"]):
        for key in ("type", "start_ms", "end_ms"):
            if key not in seg:
                raise CalError(f"{path}: segment {i} missing {key}")
        if seg["end_ms"] <= seg["start_ms"]:
            raise CalError(f"{path}: segment {i} has end_ms <= start_ms")
        if seg["type"] not in SEGMENT_FIELDS:
            raise CalError(f"{path}: segment {i} has unknown type {seg['type']!r}")
        for key in SEGMENT_FIELDS[seg["type"]]:
            if key not in seg:
                raise CalError(f"{path}: {seg['type']} segment {i} missing {key}")
        if seg["type"] == "level" and not (isinstance(seg["level"], int) and 0 <= seg["level"] <= 4):
            raise CalError(f"{path}: level segment {i} needs an integer level 0..4")
    return labels


def _rx_matches(seg: dict, rec: dict) -> bool:
    rx = seg.get("rx", "*")
    return rx == "*" or rx == rec["dev"]


def bucket_in(seg: dict, rec: dict) -> bool:
    """The record's own 15 s bucket lies inside the segment."""
    return _rx_matches(seg, rec) and rec["bucket_start_ms"] >= seg["start_ms"] and rec["ts_ms"] <= seg["end_ms"]


def window_in(seg: dict, rec: dict, min_fg_sec: float) -> bool:
    """The whole 2-minute window lies inside the segment and was scanned in the foreground."""
    return (
        _rx_matches(seg, rec)
        and rec["ts_ms"] - WINDOW_MS >= seg["start_ms"]
        and rec["ts_ms"] <= seg["end_ms"]
        and rec["fg_sec"] >= min_fg_sec
    )


# ---------------------------------------------------------------------------------------------
# Fits


def linear_fit(xs: Sequence[float], ys: Sequence[float]) -> Tuple[float, float, float]:
    """Least squares y = a + b x. Returns (a, b, residual sigma)."""
    n = len(xs)
    if n < 2 or len(set(xs)) < 2:
        raise CalError("need at least 2 distinct x values to fit")
    mx, my = statistics.fmean(xs), statistics.fmean(ys)
    sxx = sum((x - mx) ** 2 for x in xs)
    sxy = sum((x - mx) * (y - my) for x, y in zip(xs, ys))
    b = sxy / sxx
    a = my - b * mx
    resid = [y - (a + b * x) for x, y in zip(xs, ys)]
    sigma = math.sqrt(sum(r * r for r in resid) / max(1, n - 2))
    return a, b, sigma


def true_band(distance_m: float) -> int:
    lo, hi = BAND_DISTANCE_BOUNDS
    return 0 if distance_m <= lo else (1 if distance_m <= hi else 2)


def rssi_band(rssi: float, thresholds: Tuple[int, int]) -> int:
    near_min, far_max = thresholds  # >= near_min: Very close; < far_max: Far
    return 0 if rssi >= near_min else (1 if rssi >= far_max else 2)


def fit_rssi(records: List[dict], segments: List[dict]) -> dict:
    points: List[dict] = []
    for seg in (s for s in segments if s["type"] == "rssi"):
        for rec in records:
            if not bucket_in(seg, rec):
                continue
            for peer in rec["peers"]:
                if peer["id"] == seg["tx_id"]:
                    points.append({
                        "pair": f"{seg['tx_platform']}->{rec['os']}",
                        "distance_m": float(seg["distance_m"]),
                        "placement": seg.get("placement", "hand"),
                        "rssi": peer["rssi_p75"],
                    })
    if not points:
        return {"points": 0}

    pairs: Dict[str, dict] = {}
    for pair in sorted({p["pair"] for p in points}):
        hand = [p for p in points if p["pair"] == pair and p["placement"] == "hand"]
        if len({p["distance_m"] for p in hand}) < 2:
            pairs[pair] = {"error": "need hand-held points at >= 2 distances"}
            continue
        a, b, sigma = linear_fit([math.log10(p["distance_m"]) for p in hand], [p["rssi"] for p in hand])
        n = -b / 10.0
        offsets = {}
        for placement in sorted({p["placement"] for p in points if p["pair"] == pair} - {"hand"}):
            res = [p["rssi"] - (a + b * math.log10(p["distance_m"])) for p in points
                   if p["pair"] == pair and p["placement"] == placement]
            offsets[placement] = round(statistics.fmean(res), 1)
        pairs[pair] = {
            "tx_power_1m_dbm": round(a, 1),
            "path_loss_n": round(n, 2),
            "sigma_db": round(sigma, 1),
            "points": len(hand),
            "placement_offset_db": offsets,
        }

    # Band thresholds over all placements: the bands must survive pockets and bodies.
    labelled = [(p["rssi"], true_band(p["distance_m"])) for p in points]
    best = None
    for near_min in range(-75, -44):
        for far_max in range(-100, near_min):
            ok = gross = 0
            for rssi, truth in labelled:
                band = rssi_band(rssi, (near_min, far_max))
                ok += band == truth
                gross += abs(band - truth) >= 2
            dist = abs(near_min - PROPOSED_BAND_THRESHOLDS[0]) + abs(far_max - PROPOSED_BAND_THRESHOLDS[1])
            key = (ok, -gross, -dist)
            if best is None or key > best[0]:
                best = (key, near_min, far_max, ok, gross)
    _, near_min, far_max, ok, gross = best
    total = len(labelled)

    def score(th: Tuple[int, int]) -> dict:
        bands = [(rssi_band(r, th), t) for r, t in labelled]
        return {
            "accuracy": round(sum(b == t for b, t in bands) / total, 3),
            "gross_error_rate": round(sum(abs(b - t) >= 2 for b, t in bands) / total, 3),
        }

    fitted = {"very_close_min_dbm": near_min, "far_below_dbm": far_max, **score((near_min, far_max))}
    fitted["pass"] = fitted["accuracy"] >= BAND_ACCURACY_TARGET and fitted["gross_error_rate"] < BAND_GROSS_ERROR_MAX
    return {
        "points": total,
        "pairs": pairs,
        "bands_fitted": fitted,
        "bands_proposed": {
            "very_close_min_dbm": PROPOSED_BAND_THRESHOLDS[0],
            "far_below_dbm": PROPOSED_BAND_THRESHOLDS[1],
            **score(PROPOSED_BAND_THRESHOLDS),
        },
    }


def segment_means(records: List[dict], segments: List[dict], seg_type: str, field: str, min_fg_sec: float) -> List[Tuple[dict, float, int]]:
    out = []
    for seg in (s for s in segments if s["type"] == seg_type):
        values = [rec[field] for rec in records if window_in(seg, rec, min_fg_sec)]
        if values:
            out.append((seg, statistics.fmean(values), len(values)))
    return out


def fit_static(records: List[dict], segments: List[dict], min_fg_sec: float) -> dict:
    values = [rec["n_window"] for seg in segments if seg["type"] == "static"
              for rec in records if window_in(seg, rec, min_fg_sec)]
    if not values:
        return {"n_static": 0.0, "windows": 0, "note": "no static segment; N_static assumed 0"}
    return {"n_static": round(statistics.median(values), 1), "windows": len(values)}


def fit_a(records: List[dict], segments: List[dict], n_static: float, p_det: float, min_fg_sec: float) -> dict:
    rows = segment_means(records, segments, "count", "n_window", min_fg_sec)
    if not rows:
        return {"segments": 0}
    ks = [float(seg["people"]) for seg, _, _ in rows]
    ys = [mean - n_static for _, mean, _ in rows]
    slope = sum(k * y for k, y in zip(ks, ys)) / sum(k * k for k in ks)  # through the origin
    a = slope / p_det
    per_segment = [
        {"people": seg["people"], "mean_n_window": round(mean, 1), "windows": n, "a": round((mean - n_static) / (p_det * seg["people"]), 3)}
        for seg, mean, n in rows
    ]
    spread = [row["a"] for row in per_segment]
    return {
        "a": round(a, 3),
        "p_det": p_det,
        "segments": len(rows),
        "a_min": min(spread),
        "a_max": max(spread),
        "inside_prior_range": A_PRIOR_RANGE[0] <= a <= A_PRIOR_RANGE[1],
        "per_segment": per_segment,
    }


def fit_close_ring(records: List[dict], segments: List[dict], min_fg_sec: float) -> dict:
    rows = segment_means(records, segments, "density", "close_ring_n", min_fg_sec)
    by_density: Dict[float, List[float]] = {}
    for seg, mean, _ in rows:
        by_density.setdefault(float(seg["density"]), []).append(mean)
    if len(by_density) < 2:
        return {"segments": len(rows), "error": "need density segments at >= 2 densities"}
    xs = sorted(by_density)
    ys = [statistics.fmean(by_density[x]) for x in xs]
    c0, c1, sigma = linear_fit(xs, ys)
    if c1 <= 0:
        return {"segments": len(rows), "error": "close-ring count does not grow with density"}
    thresholds = [int(round(c0 + c1 * b)) for b in LEVEL_DENSITY_BOUNDS]
    return {
        "segments": len(rows),
        "intercept": round(c0, 2),
        "per_p_m2": round(c1, 2),
        "sigma": round(sigma, 2),
        "means": {str(x): round(y, 1) for x, y in zip(xs, ys)},
        "level_thresholds": thresholds,
    }


def close_ring_level(close_n: float, thresholds: Sequence[int]) -> int:
    return sum(close_n >= t for t in thresholds)


def score_levels(records: List[dict], segments: List[dict], thresholds: Sequence[int], min_fg_sec: float) -> dict:
    pairs = []
    for seg in (s for s in segments if s["type"] == "level"):
        for rec in records:
            if window_in(seg, rec, min_fg_sec):
                pairs.append((close_ring_level(rec["close_ring_n"], thresholds), int(seg["level"])))
    if not pairs:
        return {"windows": 0}
    within = sum(abs(p - t) <= 1 for p, t in pairs) / len(pairs)
    exact = sum(p == t for p, t in pairs) / len(pairs)
    confusion = [[0] * 5 for _ in range(5)]
    for p, t in pairs:
        confusion[t][p] += 1
    return {
        "windows": len(pairs),
        "thresholds": list(thresholds),
        "exact": round(exact, 3),
        "within_one": round(within, 3),
        "pass": within >= LEVEL_WITHIN_ONE_TARGET,
        "confusion_truth_by_predicted": confusion,
    }


def analyse(records: List[dict], labels: dict, min_fg_sec: float = 108.0, level_thresholds: Optional[Sequence[int]] = None) -> dict:
    segments = labels["segments"]
    p_det = float(labels.get("p_det", DEFAULT_P_DET))
    static = fit_static(records, segments, min_fg_sec)
    close = fit_close_ring(records, segments, min_fg_sec)
    thresholds = level_thresholds or close.get("level_thresholds")
    report = {
        "records": len(records),
        "devices": sorted({r["dev"] for r in records}),
        "rssi": fit_rssi(records, segments),
        "static": static,
        "a": fit_a(records, segments, static["n_static"], p_det, min_fg_sec),
        "close_ring": close,
        "festival": score_levels(records, segments, thresholds, min_fg_sec) if thresholds else {"windows": 0},
    }
    return report


def summary_lines(report: dict) -> List[str]:
    out = [f"records: {report['records']} from {len(report['devices'])} device(s)"]
    rssi = report["rssi"]
    for pair, fit in rssi.get("pairs", {}).items():
        if "error" in fit:
            out.append(f"rssi {pair}: {fit['error']}")
        else:
            out.append(
                f"rssi {pair}: txPower@1m {fit['tx_power_1m_dbm']} dBm, n {fit['path_loss_n']}, sigma {fit['sigma_db']} dB,"
                f" offsets {fit['placement_offset_db']}"
            )
    if "bands_fitted" in rssi:
        b = rssi["bands_fitted"]
        p = rssi["bands_proposed"]
        out.append(
            f"bands fitted: Very close >= {b['very_close_min_dbm']}, Far < {b['far_below_dbm']} dBm;"
            f" accuracy {b['accuracy']}, gross {b['gross_error_rate']} -> {'PASS' if b['pass'] else 'FAIL'}"
            f" (proposed -62/-78: accuracy {p['accuracy']}, gross {p['gross_error_rate']})"
        )
    out.append(f"N_static: {report['static']['n_static']} ({report['static']['windows']} windows)")
    a = report["a"]
    if a.get("segments"):
        out.append(f"a: {a['a']} (per segment {a['a_min']}..{a['a_max']}, p_det {a['p_det']}, prior range {'OK' if a['inside_prior_range'] else 'OUTSIDE'})")
    c = report["close_ring"]
    if "level_thresholds" in c:
        out.append(f"close ring: {c['intercept']} + {c['per_p_m2']}/(p/m2); level thresholds {c['level_thresholds']}")
    elif "error" in c:
        out.append(f"close ring: {c['error']}")
    f = report["festival"]
    if f.get("windows"):
        out.append(f"festival: within +-1 level {f['within_one']} (exact {f['exact']}) over {f['windows']} windows -> {'PASS' if f['pass'] else 'FAIL'}")
    return out


# ---------------------------------------------------------------------------------------------
# Synthetic data (for tests and as a worked example of the formats)

SYNTH_TRUTH = {
    "tx_power_1m_dbm": {"android->ios": -56.0, "ios->ios": -60.0, "android->android": -57.0, "ios->android": -61.0},
    "path_loss_n": 2.3,
    "sigma_db": 3.0,
    "pocket_offset_db": -8.0,
    "n_static": 15.0,
    "a": 0.62,
    "p_det": 0.9,
    "close_ring_intercept": 8.0,
    "close_ring_per_p_m2": 27.0,
}
SYNTH_RX = {"a1a1a1a1a1a1a1a1": "ios", "c3c3c3c3c3c3c3c3": "android"}
SYNTH_TX = {"b2b2b2b2b2b2b2b2": "ios", "d4d4d4d4d4d4d4d4": "android"}
SYNTH_T0_MS = 1_797_064_800_000


def synthesize(seed: int = SAMPLE_SEED) -> Tuple[List[dict], dict]:
    rng = random.Random(seed)
    truth = SYNTH_TRUTH
    records: List[dict] = []
    segments: List[dict] = []
    t = SYNTH_T0_MS

    def emit(start_ms: int, end_ms: int, n_window_fn, close_fn, peers_fn) -> None:
        for rx, rx_os in SYNTH_RX.items():
            for b in range((end_ms - start_ms) // BUCKET_MS):
                bs = start_ms + b * BUCKET_MS
                records.append({
                    "v": 1, "kind": "cal_window", "os": rx_os, "model": "synthetic", "dev": rx,
                    "bucket_start_ms": bs, "ts_ms": bs + BUCKET_MS,
                    "n_window": round(max(0.0, n_window_fn()), 2),
                    "close_ring_n": max(0, int(round(close_fn()))),
                    "close_ring_dbm": -70,
                    "fg_sec": 120.0,
                    "bucket_devices": 0, "dropped_devices": 0,
                    "peers": peers_fn(rx_os),
                })

    # 1. Bench RSSI: 5 distances x 2 placements, 60 s each, both tx phones at the same distance.
    for placement in ("hand", "pocket"):
        for d in (1.0, 2.0, 5.0, 10.0, 20.0):
            start, end = t, t + 60_000

            def peers(rx_os: str, d=d, placement=placement) -> List[dict]:
                out = []
                for tx, tx_os in SYNTH_TX.items():
                    mean = truth["tx_power_1m_dbm"][f"{tx_os}->{rx_os}"] - 10 * truth["path_loss_n"] * math.log10(d)
                    if placement == "pocket":
                        mean += truth["pocket_offset_db"]
                    out.append({"id": tx, "rssi_p75": int(round(mean + rng.gauss(0, truth["sigma_db"]))), "n": 30})
                return out

            emit(start, end, lambda: 3.0, lambda: 0, peers)
            for tx, tx_os in SYNTH_TX.items():
                segments.append({"type": "rssi", "rx": "*", "tx_id": tx, "tx_platform": tx_os, "distance_m": d,
                                 "placement": placement, "start_ms": start, "end_ms": end})
            t = end

    # 2. Static floor before gates open (10 min).
    start, end = t, t + 600_000
    emit(start, end, lambda: truth["n_static"] + rng.gauss(0, 1.5), lambda: rng.choice((1, 2, 2, 3)), lambda _os: [])
    segments.append({"type": "static", "rx": "*", "start_ms": start, "end_ms": end})
    t = end

    # 3. Count sessions with K known people (4 min each; the first 2 min warm the window up).
    for k in (10, 20, 40):
        start, end = t, t + 240_000
        mean = truth["n_static"] + truth["a"] * truth["p_det"] * k
        emit(start, end, lambda mean=mean: mean * (1 + rng.gauss(0, 0.05)), lambda: 0, lambda _os: [])
        segments.append({"type": "count", "rx": "*", "people": k, "start_ms": start, "end_ms": end})
        t = end

    # 4. Taped density squares (4 min each).
    for rho in (0.5, 1.0, 2.0, 3.0, 4.0):
        start, end = t, t + 240_000
        mean = truth["close_ring_intercept"] + truth["close_ring_per_p_m2"] * rho
        emit(start, end, lambda: 0.0, lambda mean=mean: mean + rng.gauss(0, 4), lambda _os: [])
        segments.append({"type": "density", "rx": "*", "density": rho, "start_ms": start, "end_ms": end})
        t = end

    # 5. Festival: 2 h of 10-minute CCTV-labelled intervals, level random walk.
    level = 1
    mid_density = (0.25, 1.0, 2.0, 3.25, 4.5)
    for _ in range(12):
        start, end = t, t + 600_000
        mean = truth["close_ring_intercept"] + truth["close_ring_per_p_m2"] * mid_density[level]
        emit(start, end, lambda: 0.0, lambda mean=mean: mean + rng.gauss(0, 10), lambda _os: [])
        segments.append({"type": "level", "rx": "*", "level": level, "source": "cctv", "start_ms": start, "end_ms": end})
        level = min(4, max(0, level + rng.choice((-1, 0, 1, 1))))
        t = end

    labels = {"v": 1, "p_det": truth["p_det"], "synthetic_truth": truth, "segments": segments}
    return records, labels


def write_synthetic(out_dir: Path, seed: int = SAMPLE_SEED) -> Tuple[Path, Path]:
    records, labels = synthesize(seed)
    out_dir.mkdir(parents=True, exist_ok=True)
    log_path = out_dir / SAMPLE_LOG
    labels_path = out_dir / SAMPLE_LABELS
    log_path.write_text("".join(json.dumps(r, sort_keys=True) + "\n" for r in records), encoding="utf-8")
    labels_path.write_text(json.dumps(labels, indent=1, sort_keys=True) + "\n", encoding="utf-8")
    return log_path, labels_path


def check_samples() -> bool:
    records, labels = synthesize(SAMPLE_SEED)
    want_log = "".join(json.dumps(r, sort_keys=True) + "\n" for r in records)
    want_labels = json.dumps(labels, indent=1, sort_keys=True) + "\n"
    have_log = (SAMPLES_DIR / SAMPLE_LOG).read_text(encoding="utf-8")
    have_labels = (SAMPLES_DIR / SAMPLE_LABELS).read_text(encoding="utf-8")
    return want_log == have_log and want_labels == have_labels


# ---------------------------------------------------------------------------------------------


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("logs", nargs="*", type=Path, help="cal-v1.jsonl files")
    parser.add_argument("--labels", type=Path, help="labels JSON (see docs/CALIBRATION_PLAN.md)")
    parser.add_argument("--json", type=Path, help="also write the full report as JSON")
    parser.add_argument("--min-fg-sec", type=float, default=108.0, help="min foreground seconds per 2-min window (default 108 = 90 %%)")
    parser.add_argument("--level-thresholds", type=str, help="comma-separated close-ring thresholds for levels 1..4 (default: fitted)")
    parser.add_argument("--synthesize", type=Path, metavar="OUT_DIR", help="write a synthetic log + labels and exit")
    parser.add_argument("--seed", type=int, default=SAMPLE_SEED)
    parser.add_argument("--check-samples", action="store_true", help="verify tools/samples/cal_synthetic* match the generator")
    args = parser.parse_args(argv)

    try:
        if args.synthesize:
            log_path, labels_path = write_synthetic(args.synthesize, args.seed)
            print(f"wrote {log_path} and {labels_path}")
            return 0
        if args.check_samples:
            ok = check_samples()
            print("samples OK" if ok else "samples STALE: run --synthesize tools/samples")
            return 0 if ok else 1
        if not args.logs or not args.labels:
            parser.error("give --labels and at least one log file")
        thresholds = [int(x) for x in args.level_thresholds.split(",")] if args.level_thresholds else None
        if thresholds is not None and len(thresholds) != 4:
            parser.error("--level-thresholds needs 4 values")
        report = analyse(load_records(args.logs), load_labels(args.labels), args.min_fg_sec, thresholds)
    except (CalError, OSError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2

    print("\n".join(summary_lines(report)))
    if args.json:
        args.json.write_text(json.dumps(report, indent=1) + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
