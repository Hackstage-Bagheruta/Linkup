# LinkUp Gate 2 Log Analyzer (`tools/`)

Pure Python 3 standard library analyzer for **LOG-v1** JSONL event logs exported from Android and iOS LinkUp phones during Gate 2 Airplane-Mode testing.

## Usage

```bash
# Grade exported logs from Phone A, Phone B, Phone C
python3 tools/gate2_check.py phone_a.jsonl phone_b.jsonl phone_c.jsonl

# Or pass a directory containing *.jsonl logs
python3 tools/gate2_check.py path/to/gate2-logs/

# Machine-readable JSON output
python3 tools/gate2_check.py --json phone_a.jsonl phone_b.jsonl phone_c.jsonl

# Ignore older runs in exported logs using --since <ts_ms>
python3 tools/gate2_check.py --since 1797074977000 phone_a.jsonl phone_b.jsonl phone_c.jsonl
```

Exit codes:
- `0` — all Gate 2 checks PASS
- `1` — one or more Gate 2 checks FAIL
- `2` — invalid arguments, missing file, or malformed LOG-v1 JSONL

## Checks Graded

| Row ID | Check | Pass Condition |
|---|---|---|
| `F1-01` | Direct 0-hop MSG deliver | ≥1 `deliver` (`type=MSG`, `hop=0`, `hop_trace=[]`, `src!=dev`) |
| `F1-02` | 1-hop relay `A→B→C` | ≥1 `deliver` (`type=MSG`, `len(hop_trace)==1`) with `deliver.ts_ms - first_tx.ts_ms <= 10000 ms` |
| `F1-03` | Hop limit enforcement | 0 `relay_enqueue`/`tx_frame`/`deliver` events with `hop > max_hops` (ceiling `2`) or `len(hop_trace) > max_hops` |
| `F1-05` | `receipt_rx` at origin & queue pruned | ≥1 `receipt_rx` at MSG origin, `queue_pruned != false`, and 0 post-receipt `tx_frame` for the acked `msg_id` |
| `F1-07` | No duplicate `tx_frame` to same peer | 0 duplicate `(dev, msg_id, peer)` `tx_frame` events |
| `F1-08` | Loop / self-deliver prevention | 0 `deliver` or `relay_enqueue` events where `src == dev` or `dev in hop_trace` |
| `F2-03` | Cross-OS BLE discovery latency | For each cross-OS pair `(X, Y)`, `X` logs `peer_seen` or `rx_frame` (`peer=Y.dev`) `<= 5000 ms` from `X`'s first `scan_start` in both directions |
| `F3-03` | Passive HLL crowd estimate | ≥1 device logs `hll_estimate` with `est > 0` (reports min/max `est` per device) |
| `F4-03` | Signed `BCAST` verified | ≥1 `BCAST` `msg_id` with `bcast_verify` `ok=true` on ≥2 distinct devices |
| `F4-04` | Dedup delivery | Every `(dev, msg_id)` delivered at most once |
| `CLOCK-SKEW` | Cross-device clock skew | Max `|rx.ts_ms - tx.ts_ms|` across devices for same `msg_id` `<= 5000 ms` (`--max-skew-ms`) |

## Running Tests

```bash
python3 tools/test_gate2_check.py
```

Synthetic LOG-v1 fixtures live in `tools/samples/` (one 3-phone passing run + one failing fixture per check).

## CAL-4 Calibration Fitter (`calibrate.py`)

Fits the crowd and RSSI constants (txPower@1m, path-loss n, band thresholds, `N_static`, `a`, close-ring level thresholds) from `cal-v1.jsonl` logs that Debug builds write every 15 s, plus a labels file. The protocol and formats are in `docs/CALIBRATION_PLAN.md`.

```bash
python3 tools/calibrate.py --labels labels.json phone1-cal-v1.jsonl phone2-cal-v1.jsonl [--json report.json]
python3 tools/calibrate.py --labels tools/samples/cal_synthetic_labels.json tools/samples/cal_synthetic.jsonl   # synthetic example
python3 tools/calibrate.py --check-samples        # synthetic samples match the generator
python3 -m unittest tools/test_calibrate.py
```

## Radar Field Check Analyser (`radar/field_check.py`)

Aggregate-only analyser for the radar field check (`docs/ops/RADAR-FIELD-CHECK.md`, task `b0c52740`). Reads LOG-v1 JSONL exports and prints pass/fail per criterion — never device ids, peer addresses or coordinates.

```bash
python3 tools/radar/field_check.py --segment side=0-120 --segment 40m=300-400 phone-a.jsonl phone-b.jsonl
python3 tools/radar/field_check.py --json --segment side=12:04:00-12:06:00 phone-a.jsonl
python3 -m unittest tools/test_field_check.py
```

`FC-1` (`rssi_override` coverage side by side ≥ 95 %), `FC-2` (`radar_plot.detail.bearing` false on every tick, `NO_DATA` when the key is absent) and `FC-6` (LOC-FAR state flips ≤ 2/h) are graded from `radar_plot`; `FC-3`…`FC-5` are reported `MANUAL` because LOG-v1 carries no ring/zoom geometry, turn capture or accuracy bucket (filed as `7364ffd4`). Exit codes: `0` pass, `1` fail, `2` bad input, `3` inconclusive (no data for a graded criterion).
