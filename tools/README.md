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

`FC-1` (`rssi_override` coverage side by side ≥ 95 %) and `FC-6` (LOC-FAR state flips ≤ 2/h) are graded from `radar_plot`; `FC-2`…`FC-5` are reported `MANUAL` because LOG-v1 carries no bearing flag, ring/zoom geometry, turn capture or accuracy bucket (filed as `7364ffd4`). Exit codes: `0` pass, `1` fail, `2` bad input, `3` inconclusive (no data for a graded criterion).

## ORG Device→Desk Roundtrip (`e2e/org_device_roundtrip.mjs`, task `3b35e633`)

The seam nobody tested: a device-originated LOW-6 report crossing the real `/device/v1` routes and
then being read back from the real desk surface with a real desk session. Zero dependencies, Node ≥ 22.

```bash
node tools/e2e/org_device_roundtrip.mjs --local                  # boots server/org here, provisions its own desk user
node tools/e2e/org_device_roundtrip.mjs --base=<url> --device-only   # live device half only (enroll needs no credential)
node tools/e2e/org_device_roundtrip.mjs --base=https://linkup.zuik.us.to --desk-secret=<desk password>
node tools/e2e/org_device_roundtrip.mjs --base=https://linkup.zuik.us.to --desk-token=<org/v1 bearer>
```

It enrolls a synthetic Ed25519 install (the RULED 56-byte preimage), posts a signed LOW-6 REPORT
frame with that install's bearer, posts a duplicate (never a 409) and a foreign-bearer frame (403
`frame_not_owned`), adds a second device's VOTE, reads the report back from
`GET /device/v1/reports/active` including the exact `frames[]` bytes, logs into the desk, finds the
row, PATCHes it `resolved`, and asserts the device observes `status:"resolved"` plus the signed
RESOLVE frame. Exit codes: `0` every assertion held, `1` a failed assertion, `2` the walk could not
finish (no desk credential, origin unreachable).

`--local` is the reproducible CI shape; the live run needs a desk credential that lives on the origin
(scrypt `org_users` row or the `ORG_DESK_TOKEN` bootstrap bearer), which is why the desk leg exits `2`
rather than pretending. `--resolve=<report_id>` closes a report an earlier credential-less run left
active.

There is no default target: a run names its origin (`--base=`, or `$ORG_E2E_BASE`) or boots one
(`--local`). It writes a real report — default `--category=4`, fire_smoke — wherever it points, and a
report whose desk leg did not run stays ACTIVE, so a default origin is a fabricated fire on that desk.
`tools/org_device_roundtrip_guard.test.mjs` keeps it that way.

## UWB field report (`uwb/uwb_sample_report.mjs`)

Turns the `linkup-events.jsonl` files pulled from the two iPhones of the UWB spike into the per-mark table the field
check is graded from (`docs/ops/UWB-FIELD-RUNBOOK.md` §3). It reads the additive LOG-v1 `uwb_sample` event
(`detail = {distance_cm, has_direction, age_ms}`) and prints, per phone and per tape mark: sample count,
`distance_cm` p10 / median / p90, a robust `sigma = (p90 - p10) / 2.5632`, the count and share of samples the OS
measured a direction for, and `age_ms` median/max.

```bash
# the field command: no flags, the marks are the > 10 s gaps between uwb_sample records
node tools/uwb/uwb_sample_report.mjs phoneA.jsonl phoneB.jsonl

# four marks attributed by ts_ms (--mark LABEL or --mark LABEL=START..END; offsets are required)
node tools/uwb/uwb_sample_report.mjs \
  --mark "0.5 m=2026-12-13T10:00:00Z..2026-12-13T10:00:20Z" \
  --mark "1 m=2026-12-13T10:01:00Z..2026-12-13T10:01:20Z" \
  phoneA.jsonl phoneB.jsonl

node tools/uwb/uwb_sample_report.mjs --mark "3 m" phoneA-3m.jsonl phoneB-3m.jsonl   # one mark per pull
node tools/uwb/uwb_sample_report.mjs --marks marks.json --json phoneA.jsonl phoneB.jsonl
node --test tools/uwb/uwb_sample_report.test.mjs
```

Exit codes: `0` every graded mark (default `0.5,1,3`) has samples and at least one with a direction, `1` readable but
not a pass, `2` no evidence can be produced (bad arguments, unreadable file, the same `dev` in two files). It refuses
to invent numbers: a mark with no samples prints words, `distance_cm = -1` (no finite distance) is counted and
excluded from the quantiles rather than averaged in as 0, and samples outside every mark window are reported as a
hole. Synthetic fixtures, one file per phone: `tools/uwb/samples/` (good run, all-zero-direction run, a gap, and the
same phone pulled twice).
