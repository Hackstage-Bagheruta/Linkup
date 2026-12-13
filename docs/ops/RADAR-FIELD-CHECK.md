# RADAR-FIELD (b0c52740) — 2-iPhone radar precision field check

Field protocol for the radar **after** RADAR-PRECISION-1 (task `5151407c`). The source of the pass
criteria is `docs/research/radar-precision-2026-12-13.md` §4 ("Field verification protocol"); the
criteria are quoted verbatim in §3 below and are not re-invented here. Everything else in this file
is procedure: what to do, what to look at, what to record, and — when a criterion fails — which code
path that implicates.

Two iPhones, ~20 minutes, no Airplane Mode (this test needs GPS on both phones as well as BLE).
The run is done by the human lead with a second person, and is graded by
`tools/radar/field_check.py` (aggregate pass/fail only) plus the screenshots listed per step.

Status: protocol + analyser ready. The field run itself needs the two phones and has not been done
from a workstation.

Grading short form: **FC-1 … FC-6** are the criteria, in the order of §3.
`LOG` means `tools/radar/field_check.py` grades it from the exported LOG-v1 JSONL;
`SCREENSHOT` means a human reads it off the screenshots.

| ID | Criterion (short) | Graded by | Threshold |
|---|---|---|---|
| FC-1 | Indoors side by side: `rssi_override`/contradicted share of `radar_plot` ticks | LOG | ≥ 95 % |
| FC-2 | No bearing shown indoors | LOG (`radar_plot.detail.bearing`) | every tick `false` |
| FC-3 | Label equals the drawn ring position | SCREENSHOT | within one ring |
| FC-4 | Turn 360 cone vs true bearing, both directions | SCREENSHOT | within ±30° |
| FC-5 | Outdoors 40 m, GPS accuracy ≤ 10 m: arrow vs true bearing | SCREENSHOT | within ±30° |
| FC-6 | LOC-FAR state flips while standing still | LOG | ≤ 2 per hour |

## 0. What you need

- **Two iPhones** on the **RADAR-PRECISION-1 build** (`5151407c`), same build number. Debug or
  Release both work; note which one you ran.
- A **tape measure** (or pre-marked floor 5 / 10 / 20 m) and an **outdoor 40 m line** (paced or
  taped).
- A **hall** for the indoor positions (Sala Halo was the venue where the bug was reported) and an
  open-sky spot outdoors for the 40 m leg.
- The phone's own **compass** (iOS Compass app) to write down the true bearing in step 4.
- A place to fill in the record sheet in §7 — clock times, label strings, ring numbers, bearings.

## 1. Preconditions (2 min)

1. Both phones: **Bluetooth ON**, **Location "While Using" + Precise Location ON**, Low Power Mode
   **OFF**, auto-lock 5 min, brightness up.
2. Both phones: LinkUp open, **Radar** tab (bottom bar) in the foreground. Keep both screens awake
   for the whole run — iOS stops the radar work in the background.
3. Confirm the build can actually log the proof: after the run, the analyser row `FC-1` shows a tick
   count. If it reports `NO-DATA`, the export contains no `radar_plot` event, which means the build
   predates LOC-FAR (`4ba5391`) — stop and report that instead of grading.
4. Note the **run start clock time** from phone A's status bar. Every position window in §5 is given
   in the same local clock, because the analyser converts wall-clock segment bounds against the
   log's own first timestamp.

Nothing here needs Airplane Mode. If a phone has no BLE permission or the friend never appears on
the Radar tab, that is Gate 2 discovery (`F2-03`), not radar precision — stop and file it separately.

## 2. Timeline (~19 min)

| When | Step | Position | Budget |
|---|---|---|---|
| T+0 | 1 | setup, both on the Radar tab | 3 min |
| T+3 | 2 | side by side, 30 cm, indoor | 2 min |
| T+5 | 3 | 5 m apart, indoor | 2 min |
| T+7 | 4 | 10 m apart, indoor + Turn 360 both ways | 3 min |
| T+10 | 5 | 20 m apart, indoor | 2 min |
| T+12 | 6 | 40 m apart, outdoors | 4 min |
| T+16 | 7 | export both logs, run the analyser | 3 min |

At every position **do not touch the phones beyond the screenshot**: a hand on the phone changes the
RSSI, and a phone in a pocket adds 10–20 dB of body loss (RC3).

## 3. Pass criteria (verbatim from §4 of the research report)

> - indoors, `radar_plot` shows `rssi_override:true` (or the F1 contradicted state) ≥ 95 % of ticks
>   when side by side;                                                          → **FC-1**
> - no bearing is shown indoors;                                                → **FC-2**
> - labels equal the drawn ring position within one ring;                      → **FC-3**
> - the turn-360 cone is within ±30° of the true bearing in both directions;   → **FC-4**
> - outdoors, 40 m apart with GPS accuracy ≤ 10 m, the arrow is within ±30°.   → **FC-5**

FC-6 is F1's own field check in the same document (§3, F1): *"Count flips per hour from `radar_plot`
changes; the target is fewer than 2 per hour while standing together."*

A run passes when **every** criterion above passes. A criterion that the log cannot answer is not a
pass — see §6.

## 4. Steps

Each step is: **Do** → **Look at** → **Record** → **If it fails** (which code path is suspect).
Screenshot names are by position, never by device.

### Step 1 — setup (3 min)

- **Do:** both phones on the Radar tab, side by side on a table, B's phone paired/added as a friend
  on A (and A on B). Note the clock time.
- **Look at:** the other person appears on the Radar tab within ~15 s.
- **Record:** run start clock time; both phone models; both build numbers; indoor venue name.
- **If it fails** (friend never appears): BLE discovery or pairing, not radar precision. Stop, file
  against Gate 2 / PARITY, and do not grade any FC row.

### Step 2 — side by side, 2 minutes (indoor)

- **Do:** both phones flat on the same table, 30 cm apart, Radar tab open on both. Stand still for
  2 min. Note the start and end clock time.
- **Look at** (screenshot A at ~1 min `p2-side-a-1min.png`, at ~2 min `p2-side-a-2min.png`, and B
  once `p2-side-b.png`):
  - the label text next to the friend (on the dot and in the friend row underneath — they must
    agree; on today's iOS they can differ, RC9);
  - where the dot sits: dead centre, on a ring, between rings, or on the rim; which ring number it
    is inside;
  - whether any arrow / direction marker / off-centre dot appears at all;
  - whether the faint halo is visible around the dot.
- **Record:** for each screenshot — exact label string, ring the dot sits inside, bearing shown
  (yes/no), halo visible (yes/no). Plus the position window clock times.
- **If it fails:**
  - **FC-1 below 95 %** → the RSSI bound path: `core/radar/radar.mjs` (`strongRssiOverridesGps`
    pre-F1; `rssiContradictsGps` + `rssiUpperBoundM` + the hysteresis helper once F1 has landed),
    iOS `ios/LinkUp/Signal/Radar6.swift`, Android
    `android/app/src/main/java/org/linkup/app/protocol/Radar6Model.kt`. Read the analyser's second
    number first: if *strong-RSSI+far-GPS but no override* is high, the rule missed a case it
    should catch (RC7 — no hysteresis, binary −65 dBm). If instead `rssi_b` is `le75`, the RSSI
    itself was weak: suspect the RSSI input (CAL-2 priors and the iOS `txPower` −56/−60 mismatch,
    RC3) or actual body loss, not the rule.
  - **bearing visible indoors** → FC-2: F2 is not in the build (`plotR6` / `Plot.bearingKnown`,
    `RadarView.r6PointView`, `FindFriendView` arrow). Expected FAIL on a pre-F2 build.
  - **FC-6 above 2/h** → the LOC-FAR state itself is flapping: no hysteresis (RC7) in
    `strongRssiOverridesGps`. Cross-check the advisory row `ADV-CAL2`: if that is ~0/h while FC-6 is
    high, the flapping is in the log throttle (`AppState.radarPlotLog`, `LinkUpBleService
    .radarPlotLogState`) or in the RSSI series, not in the rule.
  - **"close by (~25 m)" while touching** → the halo printed as a distance (RC1 / F3a):
    `r6Label` in `core/radar/radar.mjs`, `Radar6.label(distanceM:haloM:)` on iOS,
    `Radar6Model.labelKind` on Android.

### Step 3 — 5 m apart (indoor)

- **Do:** mark 5 m from A. B stands on the mark, phone held at chest height (not a pocket), still,
  for 90 s.
- **Look at:** screenshot A at 30 s and 90 s (`p3-5m-a-early.png`, `p3-5m-a-late.png`). Same four
  things as step 2, plus: did the label or dot move **while B stood still**?
- **Record:** label string at 30 s and at 90 s, ring of the dot, bearing shown, halo visible, and
  whether anything changed between the two shots.
- **If it fails:**
  - label says `~5 m` or `5 m` but the dot sits noticeably nearer/further than the ring labelled
    5 m → ring/point scale mismatch (RC2): `ios/LinkUp/Views/RadarView.swift:379-424` drawing rings
    at `radius` and points at `maxPlotRadius`. Android (`RadarCanvasView`) uses one `maxR` and cannot
    produce this — an iOS-only failure points straight at that constant.
  - dot on the rim while B is 5 m away → the zoom range is chosen from the GPS distance only
    (`Radar6.pickRangeM`) or the override replaced the distance with the RSSI one.
  - label jumps between "close by" and a far number while B stands still → same as FC-6 above.

### Step 4 — 10 m apart + Turn 360° both directions (indoor)

- **Do:**
  1. B stands on the 10 m mark, still, chest height. A takes one radar screenshot `p4-10m-a.png`.
  2. With the Compass app on A, write down the **true bearing** of B (nearest 10° is plenty).
  3. A opens **Find** on the friend (tap the friend row), holds the phone against the chest, taps
     **"Turn 360° to find the direction"**, and rotates once, slowly, ~12 s, **clockwise**; wait for
     the cone; screenshot `p4-turn-cw.png`.
  4. Repeat **counter-clockwise**; screenshot `p4-turn-ccw.png`.
- **Look at:** whether a cone/direction appears at all; the cone's centre angle against the true
  bearing you wrote down; the cone width.
- **Record:** true bearing and how it was obtained; cone centre for CW and for CCW; cone width;
  within ±30° for each direction (yes/no).
- **If it fails:**
  - CW error ≈ −(CCW error) — mirrored — → filter lag, i.e. F4 not landed: iOS
    `AppState.radarRecordRssiSample` (it pairs the heading with the *Kalman* value, RC6), Android
    `LinkUpBleService.addRadar6TurnSample` fed from the 1 s snapshot in `MainActivity.kt:364-370`.
    This is the RC6 signature: +~60° one way, −~60° the other.
  - The same-signed error in both directions → the heading source: `HeadingSmoother.isReliable` is
    computed but unread, no `locationManagerShouldDisplayHeadingCalibration`, and on Android
    `CompassSensorTracker` azimuth is magnetic while the GPS bearing is true north (≈ +6° in
    Bucharest, RC5/RC9).
  - No cone at all → `estimateBearingFromTurn` refused the capture (needs ≥ 8 samples, ≥ 240°
    coverage, ≥ 4 dB sector contrast — `core/radar/rssi_est.mjs`): the turn was too fast or the
    signal too flat, so repeat this step before calling it a failure.

### Step 5 — 20 m apart (indoor)

- **Do:** B on the 20 m mark, still, chest height, 2 min.
- **Look at:** `p5-20m-a.png` — label, ring of the dot, bearing shown, and the faint halo: is it
  visible, and is it roughly as big as the label's uncertainty?
- **Record:** label string, ring of the dot, bearing shown, halo visible and roughly its size in
  rings.
- **If it fails:**
  - any bearing/direction at 20 m indoors → FC-2 again (F2 missing): indoors no direction is
    knowable when `d ≤ 2u` or the accuracies are poor.
  - halo invisible or clipped → F3(c): `RadarView.swift:211-212` draws the close-by halo at opacity
    0.08 and clips it to the scope. Cosmetic, but it is what makes the label's number honest.
  - label far while the phones are 20 m apart → same as FC-1: the RSSI bound should contradict a
    100 m+ GPS at −75 dBm (the bound still rules out > 24 m at −75 dBm).

### Step 6 — 40 m apart (outdoors)

- **Do:** go outside, open sky. A stands still. B walks to the 40 m mark and stands still. Wait for
  A's friend card "Precision" line to show a good fix (≤ 10 m) before grading — a worse fix does not
  fail the criterion, it means the step must be repeated where the sky view is better.
- **Look at:** `p6-40m-a-1min.png`, `p6-40m-a-2min.png`, `p6-40m-b.png`. Does a direction appear at
  all outdoors (F2's gate must not hide a *knowable* direction), where the arrow points against the
  bearing you recorded with the compass, and the label.
- **Record:** label string, bearing shown (yes/no), arrow direction vs true bearing (±30°
  yes/no), the friend card "Precision" text and whether its accuracy was ≤ 10 m.
- **If it fails:**
  - no arrow despite a good fix → F2's accuracy gate too strict, or `bearingKnown` false because the
    halo is still larger than the distance: `AppState.handleLocationFix` accepts every fix with
    `horizontalAccuracy > 0` and nothing gates fix quality (RC4), so the halo can stay huge outdoors
    too.
  - arrow wrong by a roughly **constant** offset → compass: `RadarDirection` / `CompassSensorTracker`
    declination, `HeadingSmoother.isReliable`.
  - arrow wrong by a varying amount, or the dot jumps → the GPS fix itself; re-measure and do not
    grade this criterion from a bad fix.
  - arrow right but the label far (or vice versa) → ring scale again (RC2), not the bearing.

### Step 7 — export and analyse (3 min)

- **Do:** on each phone: Developer screen → **Export log (.jsonl)**. Save as `phone-a.jsonl` and
  `phone-b.jsonl`. Then, on the workstation, with the clock times from your record sheet:

```bash
python3 tools/radar/field_check.py \
  --segment side=12:04:00-12:06:00 \
  --segment 5m=12:06:00-12:08:00 \
  --segment 10m=12:08:00-12:11:00 \
  --segment 20m=12:11:00-12:13:00 \
  --segment 40m=12:16:00-12:18:00 \
  phone-a.jsonl phone-b.jsonl
```

Segment bounds are either local clock times (as above) or seconds from the log's first record
(`side=0-120`). The labels containing `side` and `out`/`40` select the graded/advisory windows; the
other labels only limit the window.

- **Look at:** the table. `FC-1`, `FC-2` and `FC-6` are graded; `FC-3`…`FC-5` are `MANUAL` (they
  come from your screenshots); `ADV-*` rows are evidence, never a verdict.
- **Record:** paste the whole output into §7. Attach **only the analyser output** to the bus — never
  the raw JSONL, which contains device ids and pairing material.
- **If it fails:** exit `1` = a graded criterion failed (see the step-level mapping above for which
  criterion points at which path); exit `3` = the log had no data for a graded criterion (check the
  segment clock times and that the build writes `radar_plot`); exit `2` = bad arguments or a
  malformed export.

## 5. What the analyser prints, and what it refuses to print

`tools/radar/field_check.py` reads a LOG-v1 JSONL export and prints **aggregates only**: it never
prints device ids, peer addresses, message ids, file paths or coordinates (device/peer ids are used
as opaque grouping keys in memory only, and `detail` values are never echoed — only bucket labels
and counts it derives itself).

Exit codes: `0` every log-checkable criterion passed · `1` at least one failed · `2` bad arguments
or malformed JSONL · `3` inconclusive, a graded criterion had no data (nothing is ever reported as
PASS without data).

Logic is ported, not re-derived: CAL-2 (`core/signal/cal2_rssi.mjs`, `core/signal/kalman.mjs`) for
the RSSI series, the −65/−72 dBm crossing counter from the report's `flap.py`, the
`radar_plot` buckets from `core/radar/radar.mjs` (`RADAR_PLOT_LOG`), and the body-turn estimator plus
its 14 dB cardioid lag model from `core/radar/rssi_est.mjs` / `turnlag.py`.

Shape of the output (synthetic pass fixture, `python3 -m unittest tools/test_field_check.py`):

```
FC-1       Indoors side by side: rssi_override/contradicted >= 95% of radar_plot ticks  PASS  18 ticks · override 100.0% (need >= 95.0%) · strong-RSSI+far-GPS but no override 0.0% · 2 peer(s)
FC-2       Indoors: no bearing is shown                                   PASS  18 ticks · bearing shown 0 · hidden 18 (100.0%) · 2 peer(s)
…
FC-6       Standing still: LOC-FAR state flips <= 2/h                     PASS   worst 0 flips in 120 s = 0.0/h (need <= 2.0/h) · mean 0.0/h · 2 peer(s)
ADV-CAL2   Advisory: CAL-2 -65 dBm crossings per hour (flap.py replay)    PASS   worst strict 0.0/h · worst -65/-72 dBm hysteresis 0.0/h · 2 peer(s)
ADV-TURN   Advisory: modelled Turn-360 lag bias at this log's advert rate PASS   ~1.0 Hz (peer_seen is 1 Hz-throttled, so a lower bound) · cw 12 s: filtered +72° / raw +1° …
```

## 6. What LOG-v1 cannot answer today (filed, not faked)

Three of the six criteria are not readable from a LOG-v1 export as it exists today. Rather than
invent a field, they are graded by the screenshots above and the log gap is filed as task
**`7364ffd4` (LOG-RADAR-FIELDS)**. FC-2 used to be on this list and is not any more:
`radar_plot.detail.bearing` carries `Plot.bearingKnown` and has been in LOG-v1 since `65e0fb4`
(RADAR-PRECISION), documented in `docs/spec/LOC-FUSE.md` §8, so the analyser grades it.

| ID | Why the log cannot answer it |
|---|---|
| FC-3 | Neither the drawn ring radius nor the chosen zoom range is logged, so "label equals the drawn ring" is a geometry claim only the screen can settle. |
| FC-4 | Turn-360 captures heading/RSSI pairs in RAM; LOG-v1 has no turn event. The `ADV-TURN` row models the filter lag for this log's advert rate, which is evidence, not a measurement of the cone error. |
| FC-5 | No own/peer accuracy bucket and no truth bearing are logged (F6 proposes the accuracy buckets). |

Two build caveats that change how a row reads:

- On a build **without F1**, `rssi_override` is the binary −65 dBm LOC-FAR rule with no hysteresis,
  so a high *strong-RSSI+far-GPS but no override* share is the expected RC7 gap, not a wiring bug.
- `FC-1` grades the `rssi_override` key. If RADAR-PRECISION-1 renames it, the row reads 0 % and the
  fix belongs in the analyser and its vectors — never add a fallback key that can silently pass.
- `FC-2` grades `detail.bearing`, boolean-only. A log with **no** `bearing` key on a tick, or a
  non-boolean value, is `NO_DATA` with the reason printed — never `PASS`: an older build is not
  evidence that no bearing was drawn.
- `radar_plot` is throttled to one record per friend per 30 s *unless the detail changes* (LOC-FUSE
  §8), so a 2-minute position yields ≳ 4 ticks per friend and the flip count is a state count, not a
  sample rate.

## 7. Record sheet

| Field | Value |
|---|---|
| Run date / operator / second person | |
| Build (both phones), Debug/Release | |
| Venue indoor / outdoor spot | |
| Run start clock time (phone A) | |
| Step 2 side by side: label, ring, bearing?, halo?, clock window | |
| Step 3 5 m: label at 30 s / 90 s, ring, changed? | |
| Step 4 10 m: true bearing, cone CW, cone CCW, width, pass? | |
| Step 5 20 m: label, ring, bearing?, halo size | |
| Step 6 40 m: label, arrow vs truth, Precision line | |
| Analyser exit code and full output | |

## 8. Outcome

| Criterion | Verdict | Evidence |
|---|---|---|
| FC-1 override/contradicted ≥ 95 % | | analyser `FC-1` |
| FC-2 no bearing indoors | | analyser `FC-2` (+ screenshots §4 steps 2–5 if `NO_DATA`) |
| FC-3 label vs ring | | screenshots §4 steps 3, 5 |
| FC-4 turn 360 within ±30° both ways | | screenshots §4 step 4 |
| FC-5 40 m arrow within ±30° (acc ≤ 10 m) | | screenshots §4 step 6 |
| FC-6 flips ≤ 2/h standing still | | analyser `FC-6` |

A failed criterion becomes its own fix task referencing the code path named in that step; the three
still-unmeasurable ones (FC-3, FC-4, FC-5) stay open against `7364ffd4` until the log carries the
fields.
