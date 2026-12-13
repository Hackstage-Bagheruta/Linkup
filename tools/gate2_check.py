#!/usr/bin/env python3
"""Gate 2 LOG-v1 JSONL log analyzer for LinkUp TEST_MATRIX verification.

Pure Python 3 standard library, zero external dependencies.

Usage:
    python3 tools/gate2_check.py phone_a.jsonl phone_b.jsonl phone_c.jsonl
    python3 tools/gate2_check.py path/to/logs_dir/
    python3 tools/gate2_check.py --json --max-skew-ms 5000 *.jsonl

LOG-v1 schema (one UTF-8 JSON object per line):
    {
      "v": 1,
      "ts_ms": <unix ms>,
      "dev": "<own user_id 16 hex>",
      "os": "android" | "ios",
      "ev": "<event>",
      "msg_id": "<16 hex|null>",
      "type": "MSG|RECEIPT|BCAST|null",
      "hop": <int|null>,
      "src": "<16 hex|null>",
      "dst": "<16 hex|null>",
      "peer": "<16 hex|null>",
      "detail": {...}
    }
"""

from __future__ import annotations

import argparse
import json
import os
import sys
from collections import defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Dict, Iterable, List, Optional, Sequence, Tuple

PROTOCOL_MAX_HOPS_CEILING = 2
DEFAULT_MAX_RELAY_LATENCY_MS = 10_000
DEFAULT_MAX_DISCOVERY_LATENCY_MS = 5_000
DEFAULT_MAX_CLOCK_SKEW_MS = 5_000


def _norm_hex(val: Any) -> Optional[str]:
    if val is None:
        return None
    if not isinstance(val, str):
        return str(val).strip().lower()
    s = val.strip().lower()
    return s if s else None


def _norm_type(val: Any) -> Optional[str]:
    if val is None:
        return None
    s = str(val).strip().upper()
    return s if s else None


def _norm_int(val: Any) -> Optional[int]:
    if val is None or isinstance(val, bool):
        return None
    if isinstance(val, int):
        return val
    return None


@dataclass(frozen=True)
class LogRecord:
    source_file: str
    line_no: int
    v: int
    ts_ms: int
    dev: str
    os_name: str
    ev: str
    msg_id: Optional[str]
    frame_type: Optional[str]
    hop: Optional[int]
    src: Optional[str]
    dst: Optional[str]
    peer: Optional[str]
    detail: Dict[str, Any]

    @property
    def loc(self) -> str:
        return f"{os.path.basename(self.source_file)}:{self.line_no}"

    @property
    def hop_trace(self) -> List[str]:
        raw = self.detail.get("hop_trace")
        if not isinstance(raw, list):
            return []
        out: List[str] = []
        for item in raw:
            norm = _norm_hex(item)
            if norm is not None:
                out.append(norm)
        return out


@dataclass
class CheckResult:
    row_id: str
    title: str
    passed: bool
    evidence: List[str] = field(default_factory=list)

    @property
    def status(self) -> str:
        return "PASS" if self.passed else "FAIL"

    def to_dict(self) -> Dict[str, Any]:
        return {
            "row_id": self.row_id,
            "title": self.title,
            "status": self.status,
            "passed": self.passed,
            "evidence": self.evidence,
        }


class LogParseError(ValueError):
    """Raised when a LOG-v1 JSONL file contains invalid JSON or missing core fields."""


def parse_jsonl_lines(lines: Iterable[str], source_name: str = "<memory>") -> List[LogRecord]:
    records: List[LogRecord] = []
    for line_no, raw_line in enumerate(lines, start=1):
        stripped = raw_line.strip()
        if not stripped:
            continue
        try:
            obj = json.loads(stripped)
        except json.JSONDecodeError as exc:
            raise LogParseError(f"{source_name}:{line_no}: invalid JSON: {exc}") from exc

        if not isinstance(obj, dict):
            raise LogParseError(f"{source_name}:{line_no}: expected JSON object")

        v = obj.get("v")
        if v != 1:
            raise LogParseError(f"{source_name}:{line_no}: unsupported LOG version v={v!r} (expected 1)")

        ts_ms = _norm_int(obj.get("ts_ms"))
        if ts_ms is None:
            raise LogParseError(f"{source_name}:{line_no}: missing or non-integer ts_ms")

        dev = _norm_hex(obj.get("dev"))
        if not dev:
            raise LogParseError(f"{source_name}:{line_no}: missing dev")

        ev = obj.get("ev")
        if not isinstance(ev, str) or not ev.strip():
            raise LogParseError(f"{source_name}:{line_no}: missing ev")

        detail = obj.get("detail")
        if detail is None:
            detail = {}
        elif not isinstance(detail, dict):
            raise LogParseError(f"{source_name}:{line_no}: detail must be an object")

        records.append(
            LogRecord(
                source_file=source_name,
                line_no=line_no,
                v=v,
                ts_ms=ts_ms,
                dev=dev,
                os_name=str(obj.get("os") or "unknown").strip().lower(),
                ev=ev.strip(),
                msg_id=_norm_hex(obj.get("msg_id")),
                frame_type=_norm_type(obj.get("type")),
                hop=_norm_int(obj.get("hop")),
                src=_norm_hex(obj.get("src")),
                dst=_norm_hex(obj.get("dst")),
                peer=_norm_hex(obj.get("peer")),
                detail=detail,
            )
        )
    return records


def expand_input_paths(inputs: Sequence[str]) -> List[Path]:
    paths: List[Path] = []
    for item in inputs:
        p = Path(item)
        if p.is_dir():
            paths.extend(sorted(p.glob("*.jsonl")))
        else:
            paths.append(p)
    return paths


def load_jsonl_files(paths: Sequence[Path]) -> List[LogRecord]:
    all_records: List[LogRecord] = []
    for path in paths:
        if not path.exists():
            raise FileNotFoundError(f"Log file not found: {path}")
        with path.open("r", encoding="utf-8") as fh:
            all_records.extend(parse_jsonl_lines(fh, source_name=str(path)))
    all_records.sort(key=lambda r: (r.ts_ms, r.source_file, r.line_no))
    return all_records


def _check_f1_01(records: List[LogRecord]) -> CheckResult:
    """F1-01: Direct 0-hop MSG deliver."""
    direct_delivers: List[LogRecord] = []
    for r in records:
        if r.ev != "deliver":
            continue
        if r.frame_type not in (None, "MSG"):
            continue
        if len(r.hop_trace) == 0 and (r.hop is None or r.hop == 0):
            if r.src is None or r.src != r.dev:
                direct_delivers.append(r)

    if not direct_delivers:
        return CheckResult(
            row_id="F1-01",
            title="Direct 0-hop MSG deliver",
            passed=False,
            evidence=["No direct (hop=0, hop_trace=[]) MSG deliver event found."],
        )

    evidence = [
        f"direct deliver msg={r.msg_id} src={r.src} -> dst={r.dev} ({r.os_name}) @ {r.ts_ms} ({r.loc})"
        for r in direct_delivers[:3]
    ]
    if len(direct_delivers) > 3:
        evidence.append(f"... +{len(direct_delivers) - 3} more direct deliver(s)")
    return CheckResult(
        row_id="F1-01",
        title="Direct 0-hop MSG deliver",
        passed=True,
        evidence=evidence,
    )


def _check_f1_02(records: List[LogRecord], max_relay_latency_ms: int) -> CheckResult:
    """F1-02: A->B->C deliver with hop_trace len 1 and latency <= 10 s from first tx_frame."""
    first_tx_by_msg: Dict[str, LogRecord] = {}
    for r in records:
        if r.ev == "tx_frame" and r.msg_id:
            prev = first_tx_by_msg.get(r.msg_id)
            if prev is None or r.ts_ms < prev.ts_ms:
                first_tx_by_msg[r.msg_id] = r

    relayed_delivers = [
        r
        for r in records
        if r.ev == "deliver"
        and r.frame_type in (None, "MSG")
        and len(r.hop_trace) == 1
        and (r.hop is None or r.hop == 1)
    ]

    if not relayed_delivers:
        return CheckResult(
            row_id="F1-02",
            title="1-hop relay A->B->C deliver (hop_trace len 1, latency <= 10 s)",
            passed=False,
            evidence=["No MSG deliver event with hop_trace length == 1 found."],
        )

    passing_ev: List[str] = []
    failing_ev: List[str] = []
    for d in relayed_delivers:
        tx = first_tx_by_msg.get(d.msg_id or "")
        if tx is None:
            failing_ev.append(
                f"deliver msg={d.msg_id} hop_trace={d.hop_trace} ({d.loc}) has no matching first tx_frame"
            )
            continue
        latency_ms = d.ts_ms - tx.ts_ms
        if -DEFAULT_MAX_CLOCK_SKEW_MS <= latency_ms <= max_relay_latency_ms:
            passing_ev.append(
                f"msg={d.msg_id} {d.src} -> [{d.hop_trace[0]}] -> {d.dev} "
                f"latency={latency_ms}ms <= {max_relay_latency_ms}ms "
                f"(tx@{tx.loc} -> deliver@{d.loc})"
            )
        else:
            failing_ev.append(
                f"msg={d.msg_id} {d.src} -> [{d.hop_trace[0]}] -> {d.dev} "
                f"latency={latency_ms}ms outside [-{DEFAULT_MAX_CLOCK_SKEW_MS}, {max_relay_latency_ms}]ms "
                f"(tx@{tx.loc} -> deliver@{d.loc})"
            )

    if passing_ev:
        return CheckResult(
            row_id="F1-02",
            title="1-hop relay A->B->C deliver (hop_trace len 1, latency <= 10 s)",
            passed=True,
            evidence=passing_ev[:3],
        )
    return CheckResult(
        row_id="F1-02",
        title="1-hop relay A->B->C deliver (hop_trace len 1, latency <= 10 s)",
        passed=False,
        evidence=failing_ev[:5],
    )


def _check_f1_03(records: List[LogRecord]) -> CheckResult:
    """F1-03: No frame relayed with hop > max_hops (protocol ceiling max_hops <= 2)."""
    violations: List[str] = []
    checked = 0
    for r in records:
        if r.ev not in ("relay_enqueue", "tx_frame", "deliver"):
            continue
        if r.hop is None and not r.hop_trace:
            continue
        checked += 1

        raw_max = _norm_int(r.detail.get("max_hops"))
        effective_max = (
            min(raw_max, PROTOCOL_MAX_HOPS_CEILING)
            if raw_max is not None
            else PROTOCOL_MAX_HOPS_CEILING
        )

        if raw_max is not None and raw_max > PROTOCOL_MAX_HOPS_CEILING:
            violations.append(
                f"{r.ev} msg={r.msg_id} dev={r.dev} max_hops={raw_max} > protocol ceiling {PROTOCOL_MAX_HOPS_CEILING} ({r.loc})"
            )
        if r.hop is not None and r.hop > effective_max:
            violations.append(
                f"{r.ev} msg={r.msg_id} dev={r.dev} hop={r.hop} > max_hops={effective_max} ({r.loc})"
            )
        if len(r.hop_trace) > effective_max:
            violations.append(
                f"{r.ev} msg={r.msg_id} dev={r.dev} len(hop_trace)={len(r.hop_trace)} > max_hops={effective_max} ({r.loc})"
            )

    if violations:
        return CheckResult(
            row_id="F1-03",
            title="No frame relayed with hop > max_hops",
            passed=False,
            evidence=violations[:5],
        )
    return CheckResult(
        row_id="F1-03",
        title="No frame relayed with hop > max_hops",
        passed=True,
        evidence=[f"0 hop-limit violations across {checked} frame events (max_hops ceiling={PROTOCOL_MAX_HOPS_CEILING})."],
    )


def _check_f1_05(records: List[LogRecord]) -> CheckResult:
    """F1-05: receipt_rx at origin and queue pruned (no post-receipt re-tx, queue_pruned != false)."""
    # Track MSG transmissions per (origin_dev, msg_id)
    msg_txs_by_dev_msg: Dict[Tuple[str, str], List[LogRecord]] = defaultdict(list)
    for r in records:
        if r.ev == "tx_frame" and r.msg_id and r.frame_type in (None, "MSG"):
            msg_txs_by_dev_msg[(r.dev, r.msg_id)].append(r)

    receipt_events = [r for r in records if r.ev == "receipt_rx"]
    if not receipt_events:
        return CheckResult(
            row_id="F1-05",
            title="receipt_rx at origin and queue pruned",
            passed=False,
            evidence=["No receipt_rx event found in logs."],
        )

    valid_receipts: List[str] = []
    violations: List[str] = []

    for r in receipt_events:
        acked_msg = _norm_hex(r.detail.get("acked_msg_id")) or r.msg_id
        # Verify origin: either receipt dst == dev, or dev previously sent a MSG with acked_msg
        prior_txs = [
            tx for tx in msg_txs_by_dev_msg.get((r.dev, acked_msg or ""), [])
            if tx.ts_ms <= r.ts_ms
        ]
        is_origin = bool(prior_txs) or (r.dst is not None and r.dst == r.dev)
        if not is_origin:
            violations.append(
                f"receipt_rx msg={acked_msg} on dev={r.dev} is not origin (dst={r.dst}, no prior MSG tx) ({r.loc})"
            )
            continue

        # Explicit queue_pruned / pruned flag check if emitted by app
        pruned_flag = r.detail.get("queue_pruned", r.detail.get("pruned"))
        if pruned_flag is False:
            violations.append(
                f"receipt_rx msg={acked_msg} on dev={r.dev} explicitly reported queue_pruned=false ({r.loc})"
            )
            continue

        # Ensure origin does not retransmit the acked MSG after receipt_rx
        post_txs = [
            tx for tx in msg_txs_by_dev_msg.get((r.dev, acked_msg or ""), [])
            if tx.ts_ms > r.ts_ms
        ]
        if post_txs:
            violations.append(
                f"queue NOT pruned: dev={r.dev} sent tx_frame for msg={acked_msg} at {post_txs[0].ts_ms} "
                f"after receipt_rx at {r.ts_ms} ({post_txs[0].loc})"
            )
            continue

        valid_receipts.append(
            f"receipt_rx at origin dev={r.dev} acked_msg={acked_msg} @ {r.ts_ms} "
            f"(pruned={pruned_flag if pruned_flag is not None else 'verified_no_retx'}, {r.loc})"
        )

    if violations:
        return CheckResult(
            row_id="F1-05",
            title="receipt_rx at origin and queue pruned",
            passed=False,
            evidence=violations[:5],
        )
    return CheckResult(
        row_id="F1-05",
        title="receipt_rx at origin and queue pruned",
        passed=True,
        evidence=valid_receipts[:3],
    )


def _check_f1_07(records: List[LogRecord]) -> CheckResult:
    """F1-07: No duplicate tx_frame of same msg_id to same peer."""
    seen: Dict[Tuple[str, str, str], LogRecord] = {}
    duplicates: List[str] = []
    checked = 0

    for r in records:
        if r.ev != "tx_frame":
            continue
        if not r.msg_id or not r.peer:
            continue
        checked += 1
        key = (r.dev, r.msg_id, r.peer)
        if key in seen:
            first = seen[key]
            duplicates.append(
                f"duplicate tx_frame dev={r.dev} msg={r.msg_id} peer={r.peer}: "
                f"first@{first.ts_ms}({first.loc}), dup@{r.ts_ms}({r.loc})"
            )
        else:
            seen[key] = r

    if duplicates:
        return CheckResult(
            row_id="F1-07",
            title="No duplicate tx_frame of same msg_id to same peer",
            passed=False,
            evidence=duplicates[:5],
        )
    if checked == 0:
        return CheckResult(
            row_id="F1-07",
            title="No duplicate tx_frame of same msg_id to same peer",
            passed=False,
            evidence=["No tx_frame events with msg_id and peer found."],
        )
    return CheckResult(
        row_id="F1-07",
        title="No duplicate tx_frame of same msg_id to same peer",
        passed=True,
        evidence=[f"0 duplicate (dev, msg_id, peer) tx_frame events across {checked} transmissions."],
    )


def _check_f1_08(records: List[LogRecord]) -> CheckResult:
    """F1-08: No deliver/relay loop (src == dev, duplicate relay in hop_trace, or dev in prior hops)."""
    violations: List[str] = []
    checked = 0

    for r in records:
        if r.ev not in ("deliver", "relay_enqueue"):
            continue
        checked += 1
        if r.src is not None and r.src == r.dev:
            violations.append(
                f"loop/self-{r.ev}: dev={r.dev} == src={r.src} msg={r.msg_id} ({r.loc})"
            )
        ht = r.hop_trace
        if len(set(ht)) < len(ht):
            violations.append(
                f"loop {r.ev}: dev={r.dev} already in hop_trace={ht} (duplicate relay) msg={r.msg_id} ({r.loc})"
            )
        elif r.ev == "deliver":
            if r.dev in ht:
                violations.append(
                    f"loop deliver: dev={r.dev} already in hop_trace={ht} msg={r.msg_id} ({r.loc})"
                )
        else:
            # Android relay_enqueue logs the post-append outbound frame where
            # hop == len(hop_trace) and hop_trace[-1] == dev (single valid append).
            is_valid_post_append = (
                len(ht) >= 1
                and ht[-1] == r.dev
                and r.dev not in ht[:-1]
                and (r.hop is None or r.hop == len(ht))
            )
            if r.dev in ht and not is_valid_post_append:
                violations.append(
                    f"loop relay_enqueue: dev={r.dev} already in hop_trace={ht} msg={r.msg_id} ({r.loc})"
                )

    if violations:
        return CheckResult(
            row_id="F1-08",
            title="No deliver/relay where src==dev or dev in hop_trace",
            passed=False,
            evidence=violations[:5],
        )
    return CheckResult(
        row_id="F1-08",
        title="No deliver/relay where src==dev or dev in hop_trace",
        passed=True,
        evidence=[f"0 self-deliver/loop violations across {checked} deliver/relay_enqueue events."],
    )


def _check_f2_03(records: List[LogRecord], max_discovery_latency_ms: int) -> CheckResult:
    """F2-03: Cross-OS discovery (peer_seen or rx_frame within 5000 ms of first scan_start, both directions)."""
    os_by_dev: Dict[str, str] = {}
    first_scan_by_dev: Dict[str, LogRecord] = {}
    earliest_ev_by_dev: Dict[str, LogRecord] = {}
    discoveries_by_dev_peer: Dict[Tuple[str, str], List[LogRecord]] = defaultdict(list)

    for r in records:
        if r.os_name and r.os_name != "unknown" and r.dev not in os_by_dev:
            os_by_dev[r.dev] = r.os_name
        prev_any = earliest_ev_by_dev.get(r.dev)
        if prev_any is None or r.ts_ms < prev_any.ts_ms:
            earliest_ev_by_dev[r.dev] = r
        if r.ev == "scan_start":
            prev = first_scan_by_dev.get(r.dev)
            if prev is None or r.ts_ms < prev.ts_ms:
                first_scan_by_dev[r.dev] = r
        if r.ev in ("peer_seen", "rx_frame"):
            # Android rx_frame may log peer=null with src=<sender> on hop=0
            peer_id = r.peer or (r.src if (r.ev == "rx_frame" and (r.hop or 0) == 0) else None)
            if peer_id and peer_id != r.dev:
                discoveries_by_dev_peer[(r.dev, peer_id)].append(r)

    devs = sorted(os_by_dev.keys())
    cross_os_pairs: List[Tuple[str, str]] = []
    for i in range(len(devs)):
        for j in range(i + 1, len(devs)):
            d1, d2 = devs[i], devs[j]
            if os_by_dev[d1] != os_by_dev[d2]:
                cross_os_pairs.append((d1, d2))

    if not cross_os_pairs:
        return CheckResult(
            row_id="F2-03",
            title=f"Cross-OS BLE discovery <= {max_discovery_latency_ms} ms (both directions)",
            passed=False,
            evidence=["No cross-OS device pair (e.g., android + ios) found in logs."],
        )

    passing_evidence: List[str] = []
    failing_evidence: List[str] = []
    complete_pair_count = 0

    for d1, d2 in cross_os_pairs:
        pair_ok = True
        pair_lines: List[str] = []
        for src_dev, target_dev in ((d1, d2), (d2, d1)):
            pair_label = f"{src_dev}({os_by_dev[src_dev]}) -> {target_dev}({os_by_dev[target_dev]})"
            scan_rec = first_scan_by_dev.get(src_dev)
            unanchored = False
            if scan_rec is None:
                # Post-"Clear log" exports may lack scan_start; fall back to earliest event on src_dev
                scan_rec = earliest_ev_by_dev.get(src_dev)
                unanchored = True
            if scan_rec is None:
                pair_ok = False
                pair_lines.append(f"MISSING {pair_label}: {src_dev} has no log events")
                continue

            events = discoveries_by_dev_peer.get((src_dev, target_dev), [])
            post_scan = [e for e in events if e.ts_ms >= scan_rec.ts_ms]
            if not post_scan:
                pair_ok = False
                anchor_note = "no scan_start; earliest event" if unanchored else "scan_start"
                pair_lines.append(
                    f"MISSING {pair_label}: no peer_seen/rx_frame for {target_dev} after {anchor_note}@{scan_rec.ts_ms} ({scan_rec.loc})"
                )
                continue

            earliest = min(post_scan, key=lambda e: e.ts_ms)
            latency_ms = earliest.ts_ms - scan_rec.ts_ms
            anchor_tag = (
                f"no scan_start; unanchored latency from {scan_rec.ev}@{scan_rec.loc}"
                if unanchored
                else f"scan@{scan_rec.loc}"
            )
            if latency_ms <= max_discovery_latency_ms:
                pair_lines.append(
                    f"{pair_label}: {earliest.ev} latency={latency_ms}ms <= {max_discovery_latency_ms}ms "
                    f"({anchor_tag} -> {earliest.ev}@{earliest.loc})"
                )
            else:
                pair_ok = False
                pair_lines.append(
                    f"SLOW {pair_label}: {earliest.ev} latency={latency_ms}ms > {max_discovery_latency_ms}ms "
                    f"({anchor_tag} -> {earliest.ev}@{earliest.loc})"
                )

        if pair_ok:
            complete_pair_count += 1
            passing_evidence.extend(pair_lines)
        else:
            failing_evidence.extend(pair_lines)

    if complete_pair_count > 0:
        return CheckResult(
            row_id="F2-03",
            title=f"Cross-OS BLE discovery <= {max_discovery_latency_ms} ms (both directions)",
            passed=True,
            evidence=passing_evidence + failing_evidence,
        )
    return CheckResult(
        row_id="F2-03",
        title=f"Cross-OS BLE discovery <= {max_discovery_latency_ms} ms (both directions)",
        passed=False,
        evidence=failing_evidence + passing_evidence,
    )


def _check_f3_03(records: List[LogRecord]) -> CheckResult:
    """F3-03: Passive HLL crowd estimate > 0 on at least one device; report min/max est per device."""
    ests_by_dev: Dict[str, List[float]] = defaultdict(list)
    os_by_dev: Dict[str, str] = {}

    for r in records:
        if r.ev != "hll_estimate":
            continue
        os_by_dev[r.dev] = r.os_name
        raw_est = r.detail.get("est")
        if isinstance(raw_est, bool) or not isinstance(raw_est, (int, float)):
            continue
        ests_by_dev[r.dev].append(float(raw_est))

    if not ests_by_dev:
        return CheckResult(
            row_id="F3-03",
            title="Passive HLL crowd estimate > 0",
            passed=False,
            evidence=["No hll_estimate event with numeric detail.est found in logs."],
        )

    any_positive = False
    evidence: List[str] = []
    for dev in sorted(ests_by_dev.keys()):
        vals = ests_by_dev[dev]
        lo = min(vals)
        hi = max(vals)
        if hi > 0:
            any_positive = True
        lo_str = str(int(lo)) if lo.is_integer() else f"{lo:.2f}"
        hi_str = str(int(hi)) if hi.is_integer() else f"{hi:.2f}"
        evidence.append(
            f"dev={dev}({os_by_dev.get(dev, 'unknown')}): hll_estimate min={lo_str}, max={hi_str} ({len(vals)} sample(s))"
        )

    if not any_positive:
        return CheckResult(
            row_id="F3-03",
            title="Passive HLL crowd estimate > 0",
            passed=False,
            evidence=["No device reported hll_estimate est > 0."] + evidence,
        )
    return CheckResult(
        row_id="F3-03",
        title="Passive HLL crowd estimate > 0",
        passed=True,
        evidence=evidence,
    )


def _check_f4_03(records: List[LogRecord]) -> CheckResult:
    """F4-03: BCAST verified on 2+ devices with ok=true."""
    ok_devs_by_msg: Dict[str, Dict[str, LogRecord]] = defaultdict(dict)
    failed_verifies: List[LogRecord] = []

    for r in records:
        if r.ev != "bcast_verify":
            continue
        ok = r.detail.get("ok")
        if ok is True and r.msg_id:
            ok_devs_by_msg[r.msg_id][r.dev] = r
        elif ok is False:
            failed_verifies.append(r)

    passing_msgs = [
        (msg_id, dev_map) for msg_id, dev_map in ok_devs_by_msg.items() if len(dev_map) >= 2
    ]

    if passing_msgs:
        evidence: List[str] = []
        for msg_id, dev_map in sorted(passing_msgs)[:3]:
            devs_str = ", ".join(
                f"{dev}({rec.os_name},key={rec.detail.get('key_id')})"
                for dev, rec in sorted(dev_map.items())
            )
            evidence.append(f"BCAST msg={msg_id} verified ok=true on {len(dev_map)} devices: {devs_str}")
        if failed_verifies:
            evidence.append(f"(also observed {len(failed_verifies)} forged/rejected bcast_verify ok=false)")
        return CheckResult(
            row_id="F4-03",
            title="BCAST verified on 2+ devices with ok=true",
            passed=True,
            evidence=evidence,
        )

    evidence = []
    if not ok_devs_by_msg:
        evidence.append("No bcast_verify event with ok=true found.")
    else:
        for msg_id, dev_map in sorted(ok_devs_by_msg.items()):
            evidence.append(
                f"BCAST msg={msg_id} verified ok=true on only {len(dev_map)} device(s): {sorted(dev_map.keys())}"
            )
    if failed_verifies:
        evidence.append(
            f"Observed {len(failed_verifies)} bcast_verify ok=false event(s), e.g. {failed_verifies[0].loc}"
        )
    return CheckResult(
        row_id="F4-03",
        title="BCAST verified on 2+ devices with ok=true",
        passed=False,
        evidence=evidence[:5],
    )


def _check_f4_04(records: List[LogRecord]) -> CheckResult:
    """F4-04: msg_id delivered at most once per device."""
    seen: Dict[Tuple[str, str], LogRecord] = {}
    duplicates: List[str] = []
    deliver_count = 0

    for r in records:
        if r.ev != "deliver" or not r.msg_id:
            continue
        deliver_count += 1
        key = (r.dev, r.msg_id)
        if key in seen:
            first = seen[key]
            duplicates.append(
                f"duplicate deliver dev={r.dev} msg={r.msg_id}: "
                f"first@{first.ts_ms}({first.loc}), dup@{r.ts_ms}({r.loc})"
            )
        else:
            seen[key] = r

    if duplicates:
        return CheckResult(
            row_id="F4-04",
            title="msg_id delivered at most once per device",
            passed=False,
            evidence=duplicates[:5],
        )
    if deliver_count == 0:
        return CheckResult(
            row_id="F4-04",
            title="msg_id delivered at most once per device",
            passed=False,
            evidence=["No deliver events with msg_id found."],
        )
    return CheckResult(
        row_id="F4-04",
        title="msg_id delivered at most once per device",
        passed=True,
        evidence=[f"0 duplicate deliveries across {deliver_count} deliver events."],
    )


def _check_clock_skew(records: List[LogRecord], max_skew_ms: int) -> CheckResult:
    """CLOCK-SKEW: Max ts_ms delta between devices for same msg_id rx/tx."""
    tx_by_msg: Dict[str, List[LogRecord]] = defaultdict(list)
    rx_by_msg: Dict[str, List[LogRecord]] = defaultdict(list)

    for r in records:
        if not r.msg_id:
            continue
        if r.ev in ("tx_frame", "tx_done"):
            tx_by_msg[r.msg_id].append(r)
        elif r.ev in ("rx_frame", "deliver", "bcast_verify", "receipt_rx"):
            rx_by_msg[r.msg_id].append(r)

    max_abs_delta_ms: Optional[int] = None
    worst_desc: Optional[str] = None
    worst_neg_skew_ms = 0
    worst_neg_desc: Optional[str] = None
    pair_count = 0
    skipped_tx = 0

    for msg_id, txs in tx_by_msg.items():
        rxs = rx_by_msg.get(msg_id)
        if not rxs:
            continue
        # Pair each tx with the rx of the SAME hop on a directly linked device
        # (tx.peer == rx.dev or rx.peer == tx.dev), choosing the rx closest in
        # time. A relayed re-send of the same msg_id at another hop is a
        # different frame and must not be compared (issue #782: hop=1 tx was
        # paired with the earlier hop=0 rx, reporting a -1174 s false skew).
        pairs: List[Tuple[LogRecord, LogRecord]] = []
        for tx in txs:
            best: Optional[LogRecord] = None
            for rx in rxs:
                if tx.dev == rx.dev:
                    continue
                if tx.hop is not None and rx.hop is not None and tx.hop != rx.hop:
                    continue
                # Direct link, with no contradiction: each side's peer (when
                # logged) must name the other device, and at least one must.
                if tx.peer and tx.peer != rx.dev:
                    continue
                if rx.peer and rx.peer != tx.dev:
                    continue
                if not tx.peer and not rx.peer:
                    continue
                if best is None or abs(rx.ts_ms - tx.ts_ms) < abs(best.ts_ms - tx.ts_ms):
                    best = rx
            if best is None:
                skipped_tx += 1
            else:
                pairs.append((tx, best))

        for tx, rx in pairs:
            pair_count += 1
            signed_delta = rx.ts_ms - tx.ts_ms
            abs_delta = abs(signed_delta)
            if max_abs_delta_ms is None or abs_delta > max_abs_delta_ms:
                max_abs_delta_ms = abs_delta
                worst_desc = (
                    f"msg={msg_id} tx({tx.dev}@{tx.ts_ms},{tx.loc}) -> "
                    f"rx({rx.dev}@{rx.ts_ms},{rx.loc}) delta={signed_delta:+d}ms"
                )
            if signed_delta < worst_neg_skew_ms:
                worst_neg_skew_ms = signed_delta
                worst_neg_desc = (
                    f"causal inversion (rx < tx): msg={msg_id} "
                    f"tx({tx.dev}@{tx.ts_ms}) vs rx({rx.dev}@{rx.ts_ms}) skew={signed_delta}ms"
                )

    if max_abs_delta_ms is None:
        return CheckResult(
            row_id="CLOCK-SKEW",
            title=f"Clock skew report (max cross-device rx/tx delta <= {max_skew_ms} ms)",
            passed=True,
            evidence=[
                "No cross-device tx/rx msg_id pairs observed to measure clock skew."
                + (f" ({skipped_tx} tx event(s) had no same-hop direct-link rx)" if skipped_tx else "")
            ],
        )

    evidence = [
        f"max |rx - tx| delta = {max_abs_delta_ms} ms ({max_abs_delta_ms / 1000.0:.3f} s) "
        f"across {pair_count} cross-device pair(s) (limit {max_skew_ms} ms)",
        f"worst pair: {worst_desc}",
    ]
    if skipped_tx:
        evidence.append(f"skipped {skipped_tx} tx event(s) with no same-hop direct-link rx")
    if worst_neg_desc:
        evidence.append(worst_neg_desc)

    passed = max_abs_delta_ms <= max_skew_ms
    return CheckResult(
        row_id="CLOCK-SKEW",
        title=f"Clock skew report (max cross-device rx/tx delta <= {max_skew_ms} ms)",
        passed=passed,
        evidence=evidence,
    )


def filter_records_since(
    records: Sequence[LogRecord],
    since_ms: Optional[int],
) -> List[LogRecord]:
    if since_ms is None:
        return list(records)
    return [r for r in records if r.ts_ms >= since_ms]


def analyze_records(
    records: List[LogRecord],
    *,
    max_relay_latency_ms: int = DEFAULT_MAX_RELAY_LATENCY_MS,
    max_discovery_latency_ms: int = DEFAULT_MAX_DISCOVERY_LATENCY_MS,
    max_skew_ms: int = DEFAULT_MAX_CLOCK_SKEW_MS,
    since_ms: Optional[int] = None,
) -> List[CheckResult]:
    filtered = filter_records_since(records, since_ms)
    return [
        _check_f1_01(filtered),
        _check_f1_02(filtered, max_relay_latency_ms=max_relay_latency_ms),
        _check_f1_03(filtered),
        _check_f1_05(filtered),
        _check_f1_07(filtered),
        _check_f1_08(filtered),
        _check_f2_03(filtered, max_discovery_latency_ms=max_discovery_latency_ms),
        _check_f3_03(filtered),
        _check_f4_03(filtered),
        _check_f4_04(filtered),
        _check_clock_skew(filtered, max_skew_ms=max_skew_ms),
    ]


def format_table(results: Sequence[CheckResult]) -> str:
    row_w = max(len("ROW"), *(len(r.row_id) for r in results))
    stat_w = max(len("STATUS"), *(len(r.status) for r in results))
    header = f"{'ROW':<{row_w}} | {'STATUS':<{stat_w}} | EVIDENCE"
    sep = f"{'-' * row_w}-+-{'-' * stat_w}-+{'-' * 60}"
    lines = [header, sep]
    for r in results:
        first_ev = r.evidence[0] if r.evidence else ""
        lines.append(f"{r.row_id:<{row_w}} | {r.status:<{stat_w}} | {first_ev}")
        for extra in r.evidence[1:]:
            lines.append(f"{'':<{row_w}} | {'':<{stat_w}} |   {extra}")
    passed_cnt = sum(1 for r in results if r.passed)
    lines.append(sep)
    lines.append(f"SUMMARY: {passed_cnt}/{len(results)} checks PASS")
    return "\n".join(lines)


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(
        description="Analyze LOG-v1 JSONL phone logs against LinkUp Gate 2 TEST_MATRIX checks."
    )
    parser.add_argument(
        "inputs",
        nargs="+",
        help="One or more LOG-v1 .jsonl files or directories containing .jsonl files.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Output structured JSON report instead of ASCII table.",
    )
    parser.add_argument(
        "--max-relay-latency-ms",
        type=int,
        default=DEFAULT_MAX_RELAY_LATENCY_MS,
        help=f"Maximum F1-02 1-hop relay latency in ms (default {DEFAULT_MAX_RELAY_LATENCY_MS}).",
    )
    parser.add_argument(
        "--max-skew-ms",
        type=int,
        default=DEFAULT_MAX_CLOCK_SKEW_MS,
        help=f"Maximum cross-device rx/tx clock skew delta in ms (default {DEFAULT_MAX_CLOCK_SKEW_MS}).",
    )
    parser.add_argument(
        "--since",
        type=int,
        default=None,
        dest="since_ms",
        metavar="TS_MS",
        help="Ignore log events with ts_ms < TS_MS (useful when exports include older runs).",
    )
    args = parser.parse_args(argv)

    paths = expand_input_paths(args.inputs)
    if not paths:
        print("ERROR: No .jsonl files found in inputs.", file=sys.stderr)
        return 2

    try:
        records = load_jsonl_files(paths)
    except (FileNotFoundError, LogParseError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2

    filtered_records = filter_records_since(records, args.since_ms)
    results = analyze_records(
        filtered_records,
        max_relay_latency_ms=args.max_relay_latency_ms,
        max_skew_ms=args.max_skew_ms,
    )

    if args.as_json:
        payload = {
            "files": [str(p) for p in paths],
            "since_ms": args.since_ms,
            "event_count": len(filtered_records),
            "all_passed": all(r.passed for r in results),
            "results": [r.to_dict() for r in results],
        }
        print(json.dumps(payload, indent=2))
    else:
        print(format_table(results))

    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
