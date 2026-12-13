# CAL-4 Calibration plan (bench + festival)

Status: plan and tooling ready; **no measurements yet**. Physical runs are done by the humans / teodor with real devices.
Background: `docs/research/crowd-calibration.md` §4, §6, §7 and §10 (branch `docs/crowd-calibration-research`).

The goal is to replace the UNCALIBRATED priors with measured values. Each value is fitted by `tools/calibrate.py` from logs that DEBUG builds write every 15 s.

## 1. What gets calibrated

| Constant | Prior today | Fitted from | Where it lives |
|---|---|---|---|
| `a`, detectable advertisers per person | 0.6 (range 0.35–1.0) | count sessions (§4.3) | `core/signal/windowed_hll.mjs` `CAL1_CONSTANTS.aPrior/aMin/aMax`; `ios/LinkUp/Signal/WindowedCrowd.swift` `CrowdModelConstants.cal1`; `android/.../signal/WindowedHll.kt` |
| `N_static`, infrastructure floor | 0 | static floor (§4.2, §5.3) | same three files (`nStatic`) |
| `p_det` | 0.9 | not fitted: taken as given (labels `p_det`), `a` absorbs the error | same three files |
| RSSI at 1 m (txPower) per tx→rx platform pair | −59 dBm, both | bench RSSI (§4.1) | `core/signal/kalman.mjs`, `SignalBridge.swift`, `RssiKalmanFilter.kt` |
| Path-loss exponent `n` | 2.2 | bench RSSI (§4.1) | same |
| Pocket / body offset | not modelled | bench RSSI (§4.1) | documentation only for now |
| Proximity band thresholds (Very close / Nearby / Far) | 2 / 10 m on distance; research proposes −62 / −78 dBm | bench RSSI (§4.1) | CAL-2/CAL-3 band work |
| Close-ring thresholds for crowd levels 1–4 | 24 / 60 / 90 / 120 (research prior) | density squares (§4.4) | CAL-3 (close-ring estimator) |

When a fit is in, update the constant in **all three** implementations in one change, regenerate the parity vectors (`node core/signal/gen_windowed.mjs`), and record the fit report in this file (§8).

## 2. Logging mode (DEBUG builds only)

- **iOS:** Debug builds write `Documents/cal-v1.jsonl`, one line per finished 15 s bucket. The code is `#if DEBUG` in `AppState.swift` and the debug-only `DeveloperView.swift`, so Release builds don't contain it.
  - Export from **Radar → Settings → Developer → Calibration (debug) → Export calibration log** (AirDrop / Files). **Clear calibration log** empties it.
  - The file stops growing at 5 MB, which is about 3 days of continuous logging.
- **Android:** debug builds write the same record format with `os: "android"` to `files/logs/cal-v1.jsonl`
  (`android/.../signal/CalibrationRecorder.kt`, wired in `LinkUpBleService` only when `BuildConfig.DEBUG`).
  Export/clear from **Developer → CAL-4 Calibration Log** (export shares the file through
  `LinkUpLogFileProvider`; the same 5 MB append-only cap as iOS). `tools/calibrate.py` already accepts both
  platforms, so one labels file fits the Android and the iOS logs.
- Logging only covers time when the app is **in the foreground with the screen on**. The crowd count only runs then (CAL-1 foreground accounting), and `fg_sec` shows how much of each window was really scanned.

### 2.1 Record format (`cal_window`, v1)

```json
{"v":1,"kind":"cal_window","os":"ios","model":"iPhone15,2","dev":"a1a1a1a1a1a1a1a1",
 "bucket_start_ms":1797064800000,"ts_ms":1797064815000,
 "n_window":123.45,"close_ring_n":7,"close_ring_dbm":-70,"fg_sec":118.0,
 "bucket_devices":40,"dropped_devices":0,
 "peers":[{"id":"b2b2b2b2b2b2b2b2","rssi_p75":-61,"n":9}]}
```

| Field | Meaning |
|---|---|
| `n_window` | union HLL estimate of distinct advertisers over the 2-minute window (8 × 15 s) ending at `ts_ms`, read before the next bucket recycles the oldest slot |
| `close_ring_n` | distinct advertisers in the same window whose per-bucket RSSI p75 was ≥ `close_ring_dbm` (−70 dBm, raw, no offset correction yet) |
| `fg_sec` | seconds of foreground, unfiltered scanning credited inside the window (max 120) |
| `bucket_devices` | exact distinct advertisers in this 15 s bucket (capped at 4,096; the excess goes to `dropped_devices`) |
| `peers` | LinkUp peers heard in this bucket, by `user_id` (same 16-hex form as LOG-v1 `peer`), with the nearest-rank 75th-percentile raw RSSI over ≤ 16 samples, and the sample count |
| `model` | hardware identifier (`uname` machine), for later per-model offsets |

Privacy: non-LinkUp advertisers are **never written**, not even hashed. They only add to counts. LinkUp peers appear by `user_id`, as they already do in LOG-v1.

Note: `n_window` and `close_ring_n` use the observations made so far. If the app was suspended in the middle of a window, `fg_sec` drops and the analysis skips that window (§6).

## 3. Equipment and roles

- **Phones:** ≥ 6 logging phones. That means 3 iOS of different generations and 3 Android, including one Samsung (the SM-A366B) and one Pixel if available. All of them run a Debug build, with Bluetooth on and Airplane Mode on.
- **Volunteers:** for the count tests, 10–40 volunteers carrying their own phones and earbuds **in their normal state**. Don't ask them to turn Bluetooth on: `a` has to reflect real behaviour.
- **Gear:** a 30 m tape measure, floor tape, a stopwatch or phone clock synced to network time before going offline, and a labels sheet (§5).
- **Roles:** one person keeps the labels sheet (start/end times, distances, people counts); one person moves the phones.

## 4. Bench protocol (before the festival)

Do the whole bench session in **one open area away from other people** (a field or empty car park). This keeps `N_static` small and known.

### 4.1 RSSI vs distance (fits txPower, n, sigma, offsets, bands)

1. Put one **receiver** (logging, app in the foreground) on a stand at chest height.
2. Hold one **transmitter** of each platform at these distances: 1, 2, 5, 10, 20 m (and 0.5, 3, 15, 30 m if time allows). Both are LinkUp phones with the app open, so they advertise their `user_id`.
3. Use each placement for **60 s per point**:
   - `hand`: chest height, screen towards the receiver;
   - `pocket`: front trouser pocket;
   - `body`: a person standing in between, hand-held.
4. Repeat with the other receiver platform, so all 4 pairs are covered: ios→ios, ios→android, android→ios, android→android.
5. Write each point as one `rssi` segment: tx id, tx platform, distance, placement, start, end.

Acceptance (research §10.1): band classification **≥ 80 % correct** and **< 5 %** errors of two bands or more (Very close read as Far, or the reverse), over all placements.

### 4.2 Static floor

Leave the receivers logging for **10 min** with nobody else around. Write it as a `static` segment. Its median `n_window` is `N_static` for the bench site. At the festival, repeat this before the gates open.

### 4.3 Known-people counts (fits `a`)

Use a roped area (about 10 × 10 m) with the receivers in the middle and K volunteers inside: K = 10, then 20, then 40. Each K lasts **4 min**; the first 2 minutes only warm up the window. Volunteers move normally and use their phones as they like. Write each as a `count` segment with `people: K`.

`a = slope / p_det`, where `slope` is the least-squares fit through the origin of `(mean n_window − N_static)` against K.

### 4.4 Density squares (fits close-ring thresholds)

1. Tape a 5 × 5 m square with a receiver in the centre at chest height.
2. Fill it to 0.5, 1, 2, 3 and 4 p/m², which is 12, 25, 50, 75 and 100 people (fewer if the group is small: use a 3 × 3 m square, and repeat the receiver in 4 squares).
3. Hold each level for **4 min**. Write it as a `density` segment with `density` in p/m².

The tool fits `close_ring_n = c0 + c1·ρ` and evaluates it at the level boundaries 0.5 / 1.5 / 2.5 / 4 p/m². That gives the thresholds for Easy / Busy / Crowded / Packed.

## 5. Festival protocol

1. **Probes:** 8–12 staff or volunteer phones on Debug builds, kept in the foreground (screen-on and a power bank). Placement:
   - 2 per stage area (front of stage and mid-field);
   - 2 roaming;
   - 2 at the entrance queue.
2. **Ground truth:**
   - **Video head counts:** an organizer CCTV camera over marked 5 × 5 m reference cells; count people per m² every 10 minutes.
   - **The organizer's own 0–4 level.**
   - Each 10-minute interval becomes one `level` segment with `rx` set to the probe in that area, `level` 0–4 and `source` (`cctv` or `organizer`).
3. **Static floor:** probes on site for 30 min before the gates open, written as a `static` segment.
4. **Acceptance (research §10.2):** the local level (close-ring thresholds) is **within ±1 of the video level ≥ 85 %** of the windows.
5. **Privacy:** only aggregate counts leave the camera system, with the organizer's approval. Phones never export raw addresses (§2.1).

## 6. Labels file

A JSON file written by whoever runs the session (one per session, or merged):

```json
{"v": 1, "p_det": 0.9, "segments": [
  {"type": "rssi", "rx": "*", "tx_id": "d4d4d4d4d4d4d4d4", "tx_platform": "android",
   "distance_m": 5, "placement": "hand", "start_ms": 1797064800000, "end_ms": 1797064860000},
  {"type": "static",  "rx": "*", "start_ms": 0, "end_ms": 0},
  {"type": "count",   "rx": "*", "people": 20, "start_ms": 0, "end_ms": 0},
  {"type": "density", "rx": "a1a1a1a1a1a1a1a1", "density": 2.0, "start_ms": 0, "end_ms": 0},
  {"type": "level",   "rx": "a1a1a1a1a1a1a1a1", "level": 3, "source": "cctv", "start_ms": 0, "end_ms": 0}
]}
```

Matching rules:
- `rx` is a logging phone's `dev`, or `"*"` for all phones.
- `rssi` segments use every 15 s bucket that lies inside the segment.
- `static`, `count`, `density` and `level` segments use only windows that lie **entirely inside** the segment, with `fg_sec ≥ 108` (90 %, `--min-fg-sec`).
- Times are Unix ms. Use the phone clock: Settings → General → Date & Time, synced before going offline.

## 7. Running the analysis

```bash
python3 tools/calibrate.py --labels session-labels.json phone1-cal-v1.jsonl phone2-cal-v1.jsonl --json report.json
# optional: score the festival with fixed thresholds instead of the fitted ones
python3 tools/calibrate.py --labels fest.json probes/*.jsonl --level-thresholds 24,60,90,120
```

Worked example with synthetic data (known truth in `synthetic_truth`):

```bash
python3 tools/calibrate.py --labels tools/samples/cal_synthetic_labels.json tools/samples/cal_synthetic.jsonl
python3 -m unittest tools/test_calibrate.py
```

The fitter recovers the synthetic truth: txPower within ±3 dB, n within ±0.35, a ≈ 0.65 vs 0.62, close-ring thresholds within ±8, and festival within ±1 level at 100 %.

## 8. Results

_Empty until the first bench session. Paste the `tools/calibrate.py` summary here with the date, the phones (models) and the place._

## 9. Known limits

- Close-ring uses **raw** RSSI. Per-platform rx offsets from §4.1 should be applied before the close-ring threshold once they are known (CAL-3).
- `p_det` is not separable from `a` with these tests. The plan reports `a` at the assumed `p_det`, so the product `a·p_det`, which is what the count uses, is still correct.
- The linear close-ring model is a first approximation. The research expects saturation above about 4 p/m², so check the `means` in the report and add a 5 p/m² square if possible.
- Results apply to the phones and crowd measured. Re-check `a` at each festival, because the device mix changes.
