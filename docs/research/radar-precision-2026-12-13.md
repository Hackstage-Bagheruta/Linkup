# Radar / friend-location precision: root causes and ranked fixes

Research only. No repo edits. Code references are to `origin/main` at **77f7bd9** (13 Dec 2026). That commit already contains LOC-FAR core and iOS: `4ba5391 Merge fix/loc-far-indoor @ d02b923`. The Android half of LOC-FAR is `1f19060` on `origin/fix/loc-far-indoor` and is not merged yet. Line numbers move quickly on main; search by symbol if a line has shifted.

Evidence from the Halo iPhone log (`halo-logs/ania-linkup-events.jsonl`). Only aggregates are given here; no ids or contents are reproduced.
- The log covers 273 min. It has 8424 `peer_seen` events (iOS logs at most 1 Hz per peer) and 730 received `LOC` frames from 3 friends.
- **The friends' positions were arriving.** Median gap between LOC frames per friend was 2.4 s, 4.4 s and 4.9 s. 90–99 % of gaps were ≤ 45 s, the peer-fix TTL. So the radar was drawing **GPS points**, not the RSSI list.
- **The BLE signal said "next to you".** Raw RSSI medians for the 3 friends were −48, −55 and −59 dBm. I re-ran the logged samples through CAL-2 (p75 + Kalman, `/private/tmp/claude-501/s/790493776174/scratchpad/radar-research/flap.py`). The Kalman RSSI was above −65 dBm 75 %, 86 % and 91 % of the time, and above −75 dBm 92–98 % of the time.
- The log has no coordinates and no `radar_plot` events, because those were added later in LOC-FAR. So **which label the user actually saw cannot be proven from the log.** The code paths that can print "25 m" are listed below.

---

## 1. Root causes

### RC1: The "close by" label prints the uncertainty radius, not a distance, and the drawing does not show it (proven by code; most likely source of symptom 2)

- `core/radar/radar.mjs:490-494` `r6Label` and `ios/LinkUp/Signal/Radar6.swift:145-149` `label(distanceM:haloM:)` work like this:
  - when `d ≤ u`, the label is `close by (~u m)`;
  - `u = sqrt(own_acc² + peer_acc²)`, the halo radius (`Radar6.swift` `uncertaintyM`).
- The point itself is drawn at `d` (`RadarView.swift` `r6PointView`, `Radar6.screenRadius`). The zoom range is picked from `d` only (`Radar6.pickRangeM`, `RadarView.swift:195`), never from `u`.
- The halo that would show `u` is drawn at opacity **0.08** for `.closeBy` (`RadarView.swift:212`). It is clipped to the scope (`:211`) and centred on the point, not on me.
- **Numeric example.** Both phones get a similar Wi-Fi fix with 18 m accuracy, d = 4 m:
  - u = sqrt(18² + 18²) = **25.5 m**, so the label reads **"close by (~25 m)"**;
  - range = 25 m;
  - the dot sits at 4/25 × 132 pt = 21 pt from the centre, inside the "8m" ring.
  - The user reads "25 m" next to a dot that the rings place at about 4 m. That matches the report exactly.
- The friend card repeats it: "Precision: ±25 m" (`FindFriendView.swift` `cardPrecision`). Find mode shows the same `plot.label` (`FindFriendView.swift:123,137`).
- **LOC-FAR does not touch this case.** Its override needs a GPS distance > 10 m (`radar.mjs` `strongRssiOverridesGps`, `Radar6.swift` `strongRssiOverridesGps`). Side-by-side phones with the same Wi-Fi fix have d < 10 m, so the halo label stays.

### RC2: iOS rings and points use different scales (proven by code; iOS only)

- In `RadarView.swift:388`, ring *k* is a circle of diameter `size × f`, so its radius is `radius × f`. The labels say `rangeM × f` (`:421-424`).
- Points and halos are scaled to `maxPlotRadius = radius − 18` (`:379`).
- With the 300 pt scope, radius is 150 and maxPlotRadius is 132:
  - a friend at exactly the range (e.g. "25 m") is drawn at 132 pt, while the "25m" ring is at 150 pt;
  - every point sits **12 % closer** than the rings say;
  - so a "25 m" label shows a dot at about 22 m on the ring scale.
- Android draws rings and points with the same `maxR` (`RadarCanvasView.kt:360-378`), so it has no such mismatch. Android's halo is not clipped (`:381`).

### RC3: RSSI distance is not the source of "25 m" (proven by computation)

The CAL-2 constants are all UNCALIBRATED priors (`core/signal/cal2_rssi.mjs:32-41`; Swift `Cal2Rssi.swift:15-29`):
- tx at 1 m: Android −56, iOS −60;
- rx offsets: 0;
- n = 2.0 in the IMMEDIATE band, 2.7 otherwise.

iOS builds `Cal2RssiTracker()` with **its default, which is the Android tx power −56** (`AppState.swift:1675`, `Cal2Rssi.swift:114`), even for iPhone-to-iPhone links.

| Kalman RSSI | CAL-2 on iOS (tx −56) | kalman.mjs default (−59, n 2.2) | rssi_est (−59, n 2.4) | Conservative upper bound (−59, n 1.6, +6 dB) |
|---|---|---|---|---|
| −40 | 0.16 m | 0.14 | 0.16 | 0.2 m |
| −48 | 0.40 m | 0.32 | 0.35 | 0.5 m |
| −59 | 1.41 m | 1.00 | 1.00 | 2.4 m |
| −65 (IMMEDIATE) / −65.1 (NEAR) | **2.82 m / 2.17 m** | 1.87 | 1.78 | 5.6 m |
| −73 | 4.26 m | 4.33 | 3.83 | 17.8 m |
| −75 | 5.05 m | 5.34 | 4.64 | 23.7 m |
| −85 | 11.9 m | 15.2 | 12.1 | 100 m |
| −90 | 18.2 m | 25.7 | 19.6 | 205 m |

- At the logged RSSI, every model says 0.4–1.4 m. The "25 m" therefore comes from GPS (RC1, RC2 or RC4), not from RSSI.
- Side defect: the band-dependent exponent makes the distance jump **backwards** when the band changes, from 2.82 m to 2.17 m at −65 dB. It also depends on hysteresis history (`cal2_rssi.mjs:191-196`).
- How realistic are these numbers?
  - Indoors the log-distance model has σ ≈ 4–8 dB, so a single −59 dBm reading means roughly 0.5–4 m, not "1.4 m".
  - A body or pocket in the path costs a further 10–20 dB. That is the repo's own assumption in `rssi_est.mjs` header and CALIBRATION_PLAN §1, and it has not been measured.
  - Showing "~1 m" overstates precision. The bound column is the honest one to use for *contradiction tests*.

### RC4: Indoors a confident-but-wrong own/peer fix is plotted as truth (hypothesis; consistent with the log; this is LOC-FAR's premise)

- LOC frames flowed while BLE was strong, so any far drawing must be a GPS distance.
- Nothing on iOS gates fix quality:
  - every fix with `horizontalAccuracy > 0` is accepted (`AppState.handleLocationFix`, around `:2258`);
  - `desiredAccuracy` is NearestTenMeters except in Find (`AppState.swift:22,71,109`);
  - there is no indoor detection.
- The halo has no stated confidence level:
  - Android documents `getAccuracy()` as a 68 % radius ([Android Location](https://developer.android.com/reference/android/location/Location#getAccuracy()));
  - Apple documents no confidence level;
  - so `d > 2u` ("exact") still fails often, and Wi-Fi fixes can be off by several times their stated accuracy.
- LocFuse cannot fix this:
  - methods A (`ble`) and B (`net`) are **the same friend GPS fix** over two transports (`fuse.mjs` header), so they always agree;
  - method C (walk aperture) runs only in Find, and it uses *my* GPS track as the aperture (`AppState.radar6RecordOwnFix` → `ownTrackForRssi`). Indoors that track's error (30–65 m) dwarfs the required 8 m aperture, so C is noise or null.
  - The fusion gives no independent check against a wrong *relative* vector. The only independent relative measurement we have is BLE RSSI (and UWB, which is inert; see RC8).

### RC5: A bearing is shown when it cannot be known (proven by code; main cause of symptom 1)

- **r6 always draws the point at the GPS bearing, even when `d ≤ u`.** See `Radar6.swift:115` ("point still at the GPS bearing") and `plotGPS`. r5's `gpsPrecision 'none'` used to hide the direction in that case (`radar.mjs` `gpsPrecision`); r6 replaced it.
  - For `d ≤ u` the bearing is uniformly random.
  - For `u < d ≤ 2u` the error half-angle is `asin(u/d)`, i.e. 30–90°.
  - When the fix is confidently wrong (RC4), the error is unbounded and shown with confidence.
- **The LOC-FAR override keeps the GPS bearing.**
  - Core: `radar.mjs:594-601` returns `bearingDeg` from the wrong fixes.
  - iOS: `Radar6.swift:191-195` does the same, and Android `1f19060` matches.
  - So after LOC-FAR the friend is a dot about 1.4 m from me in a **random direction**, with a large faint halo (u from the bad fixes).
- **Distance-only UWB also keeps the GPS bearing** (`AppState.swift:3570-3575`). Indoors that pairs a perfect distance with a garbage direction.
- **Compass quality is never a gate.**
  - `HeadingSmoother` computes `isReliable` (accuracy ≤ 45°) but nothing reads it outside `RadarDirection.swift`; it only widens the cone.
  - No `locationManagerShouldDisplayHeadingCalibration` delegate is implemented. A steel arena roof is a classic magnetometer disturber (hypothesis, not measured).
  - Android uses `TYPE_ROTATION_VECTOR` azimuth, which is **magnetic** north (`CompassSensorTracker.kt:45`), with no `GeomagneticField` declination. The GPS bearing is **true** north. In Bucharest that is a constant offset of about +6° (approximate; check against the current WMM). This is small, but it is a real Android-only bias.

### RC6: The "Turn 360°" bearing is biased by filter lag (proven by simulation; affects iOS and Android)

- iOS records `(heading now, Kalman-filtered RSSI)` pairs (`AppState.swift:1693` → `radarRecordRssiSample` → `findTurnSamples.append`, `:3452`).
- CAL-2 has a 2 s p75 window and a Kalman filter with Q 0.8 dB²/s and R 25 dB².
  - Its steady-state time constant is about 1.8 s at 10 adverts/s and about 6 s at 1 advert/s.
  - The capture lasts at most 12 s (`findTurnDurationSec`), so the user turns at about 30°/s.
- Simulation (`/private/tmp/claude-501/s/790493776174/scratchpad/radar-research/turnlag.py`): cardioid of 14 dB body loss, σ 4 dB noise, 200 trials each.

| Advert rate, turn time | Filtered RSSI (today): mean error | Raw RSSI: mean error |
|---|---|---|
| 10 Hz, 12 s | **+59°** (median \|err\| 61°) | 0° (4°) |
| 4 Hz, 12 s | **+66°** | 0° (6°) |
| 1 Hz, 12 s | **+66°** | −2° (11°) |
| 10 Hz, 24 s | +35° | 0° (2°) |

- The bias follows the direction of rotation: clockwise users get +60°, counter-clockwise users get −60°.
- Android is worse. It pairs every compass event with `findLastRssi = snap?.filteredRssiDbm`, refreshed on the 1 s Find tick (`LinkUpBleService.kt:1682`; `MainActivity.kt:364-370`, `:1887`). That adds up to 1 s of staleness and many duplicate samples.

### RC7: LOC-FAR's binary −65 dBm threshold will flicker (computed from the log; approximate because input is 1 Hz-throttled)

- The rule is Kalman RSSI > −65 (strict) and age ≤ 10 s.
- The friends' Kalman RSSI crosses −65 **27, 54 and 36 times per hour** (strict rule). Even with −65/−72 hysteresis it is 10, 32 and 24 times per hour.
- Each crossing toggles the label between "close by (~1 m)" and the far GPS "~150 m", and moves the dot from the centre to the rim.
- Below −65 the rule hands control straight back to the wrong GPS, although −70…−80 dBm still physically rules out 100+ m (bound column in the RC3 table).

### RC8: UWB exists but can never run (proven by code)

- `RadarUWBCoordinator` is built with **`exchange: nil`** (`AppState.swift:789`). `PrecisionRanging.start` requires `exchange.isAvailable` (`PrecisionRanging.swift:106`). So Find's `startFind` NI session (`RadarUWBCoordinator.startFind`) is inert on every phone.
- When it is wired, there are two further limits:
  - `NearbyInteractionPeerRanging` gates only on `supportsPreciseDistanceMeasurement` (`:15,:38`).
  - iPhone 14 and later often return `direction == nil` for peer sessions unless camera assistance (ARKit) is on. This comes from developer reports; I found no Apple statement ([forum 724997](https://developer.apple.com/forums/thread/724997), [719378](https://developer.apple.com/forums/thread/719378), [802204](https://origin-devforums.apple.com/forums/thread/802204)).
  - Expect **distance-only UWB on the 14/15 Pro devices**, which today falls back to the GPS bearing (RC5).

### RC9: Smaller defects

- **Android provider mixing.** On main the last fix wins (`SharedLocationController.kt:189-207`, `lastLocation = loc` at `:204`), so NETWORK and PASSIVE fixes of 30–60 m overwrite a 5 m GPS fix every 2 s. The repo's own vectors show that each swap triggers `smoothFixes`' jump-reset.
  - Fixed on `1f19060`, which is unmerged.
  - It still orders fixes by `loc.time`, which Android says not to use for ordering; `getElapsedRealtimeNanos()` is the recommended field ([Android Location](https://developer.android.com/reference/android/location/Location#getTime())).
- **Inconsistent screens.** On iOS the friend row under the radar shows the CAL-2 band ("Very close · About 1.5 m", `RadarView.swift:598`) while the radar label shows GPS ("~150 m" or "close by (~25 m)"). Users see two distances for the same friend.
- **The fused fix looks fresh.** `fusedPeerFix` stamps the fused fix `rxAt: now` (`fuse.mjs:153`), so a 40 s-old BLE fix is smoothed as current. The card's `ageSec` is computed separately and is correct. This is minor.
- **Calibration has never run.** `docs/CALIBRATION_PLAN.md` §results is still empty. Every radio constant is a prior.

---

## 2. Is fix/loc-far-indoor sufficient?

It is a good first step and should land, including Android `1f19060`. It fixes the "100+ m apart" headline when the RSSI is above −65 dBm and the GPS distance is above 10 m. It also adds the `radar_plot` LOG event, which we need for field proof.

**What it misses:**

| # | Gap | Symptom |
|---|---|---|
| 1 | Halo printed as a distance when d ≤ 10 m (RC1) | "25 m" while side by side |
| 2 | Keeps the GPS bearing on override; always shows a bearing (RC5) | wrong direction |
| 3 | Binary threshold, no hysteresis, falls back to the wrong GPS between −65 and −80 dBm (RC7) | far/near flicker; "far apart" 10–25 % of the time |
| 4 | iOS ring and point scale mismatch (RC2) | label vs ring inconsistent |
| 5 | Override label "close by (~1 m)" is falsely precise (RC3 σ) | trust |
| 6 | Turn-360 lag bias (RC6) | wrong direction from the fallback tool |
| 7 | UWB inert (RC8) | the best available sensor is unused |

---

## 3. Ranked fixes

Impact means against the three field symptoms. Effort: S ≤ 1 day, M 2–5 days, L more than a week.

### F1: RSSI as a physical upper bound, with hysteresis (replaces the binary LOC-FAR test). Impact: very high. Effort: S–M. Extends LOC-FAR.

- **Rule.**
  - Compute `dMaxRssi(r) = 10^((tx − r + margin)/(10·nMin))`, with tx −59, nMin 1.6 (corridor waveguide worst case), margin +6 dB for constructive multipath.
  - If the GPS distance is > dMax, the GPS is **contradicted**.
- **When contradicted:**
  - distance = RSSI band (not a number below 5 m);
  - **no bearing** (F2);
  - `rssiOverride: true`.
- **Hysteresis and hold.**
  - Enter the contradiction when it holds for 2 consecutive ticks.
  - Leave it only after 10 s without it.
  - Keep using the RSSI value while it is no more than 10 s old.
- **Coverage.** With this bound, −75 dBm still rules out anything beyond 24 m. That is 92–98 % of the friend samples in the Halo log, against 75–91 % for the −65 rule.
- **Files.**
  - Core: `core/radar/radar.mjs` (`strongRssiOverridesGps` → `rssiContradictsGps` + `rssiUpperBoundM`, plus a hysteresis state helper).
  - iOS: `ios/LinkUp/Signal/Radar6.swift`.
  - Android: `protocol/Radar6Model.kt` (after merging `1f19060`).
  - Spec: `docs/spec/LOC-FUSE.md` §8.
- **Vectors** (`radar6_vectors.json`):
  - `rssi_bound_m75_gps_150_contradicted`
  - `rssi_bound_m75_gps_20_kept`
  - `rssi_m85_gps_80_kept`
  - an enter/exit hysteresis sequence: −64, −70, −76, −70 over 15 s, checking that the state holds
  - `bound_monotonic`
- **Field check.** `radar_plot` with `rssi_override:true`, `gps_dist_b:gt50` and `rssi_b:gt75` should appear while the user screenshot shows "close by". Count flips per hour from `radar_plot` changes; the target is fewer than 2 per hour while standing together.

### F2: Show a direction only when it is knowable. Impact: very high (symptom 1). Effort: S. Additional. Product decision needed.

- **Direction is known only when all of these hold:**
  - a fresh UWB direction, **or** a GPS point with `d > 2u`;
  - not RSSI-contradicted (F1);
  - both accuracies ≤ 20 m (a proposed indoor/Wi-Fi gate, to tune);
  - compass `isReliable` (accuracy 0–45°).
- **Otherwise** the plot carries `bearingKnown:false`, and the UI does this:
  - radar: draws the friend on a "no direction" marker at the centre, e.g. a ring segment or a dot stacked on "me", with the text "close by, direction unknown";
  - Find: shows the warmth level and suggests **Turn 360°** (after F4) instead of an arrow.
- Do the same for the LOC-FAR override and for distance-only UWB (`AppState.swift:3570`).
- **Conflict with an earlier decision.** This changes the r6 rule that a GPS friend is "ALWAYS a point at the GPS bearing" (human-lead P0, `radar.mjs:378-379`). **The human lead must confirm before building.**
- **Files.**
  - Core: `radar.mjs` `plotR6`.
  - iOS: `Radar6.swift` `Plot.bearingKnown`, `RadarView.r6PointView`, `FindFriendView` (arrow only if known).
  - Android: `Radar6Model.kt`, `RadarCanvasView.drawR6`, `Radar6FindOverlay`.
- **Vectors:**
  - `bearing_hidden_d_le_u`
  - `bearing_hidden_override`
  - `bearing_hidden_acc_gt_20`
  - `bearing_shown_precise_outdoor`
- **Field check.** At Halo, standing together, no arrow or bearing dot should appear. Outdoors, with phones 40 m apart and good GPS, the arrow should still appear.

### F3: Labels that match the geometry. Impact: high (symptom 2). Effort: S. Additional.

- (a) `closeBy` label: show **"close by"** with no number, or "within ~u m" only if the halo is visibly drawn. Keep ±u in the card's Precision line.
- (b) iOS: draw rings and ring labels at `maxPlotRadius × f` (or plot at `radius`). One constant in `RadarView.swift:379-424`.
- (c) Pick the zoom range from `max(d, u)` when the label refers to u, so the halo is fully visible. Raise the close-by halo opacity from 0.08 to about 0.15.
- (d) Show RSSI distances below 5 m as band words ("next to you" / "very close"), never "~1 m".
- (e) Replace the peer-row CAL-2 text (`RadarView.swift:598`) with the same source the radar uses, or label it "Bluetooth signal: Very close".
- **Files.** Core `r6Label`, iOS `Radar6.label` / `listLabel` / `RadarView`, Android `Radar6Model.labelKind` / `RadarCanvasView`.
- **Vectors:**
  - `label_close_by_no_number`
  - `range_uses_halo_when_close`
  - an iOS UI test asserting the "25m" ring radius equals the radius of a point at 25 m.

### F4: Unbiased "Turn 360°". Impact: medium–high (it is the indoor direction tool). Effort: S. Additional.

- Record **raw** advert RSSI, or at most a 0.5 s median, together with the heading at the advert timestamp. `estimateBearingFromTurn` already does per-sector medians.
- Extend the turn to about 20 s, or until each 30° sector has 3 or more samples.
- Optionally ask for one clockwise and one counter-clockwise turn and average them, which cancels any residual lag.
- **Android:** feed per-advert samples from the scanner callback, not the 1 s snapshot.
- **Files.**
  - iOS: `AppState.radarRecordRssiSample` (pass the raw `rssi` alongside the filtered value).
  - Android: `LinkUpBleService.addRadar6TurnSample` and its feed path in `MainActivity.kt:364-370`.
  - Core: `rssi_est.mjs` doc, plus a lag-free generator in `gen_rssi_est.mjs`.
- **Vector.** A synthetic 12 s clockwise turn sampled through CAL-2 must produce |error| ≤ 15° with raw samples. The current filtered path must be shown to fail, as a regression proof.
- **Field check.** Friend stands at a known compass bearing; turn 10 times each way. The mean error and spread should be ≤ ±30°.

### F5: Wire UWB (NI token exchange over our encrypted BLE link). Impact: very high for iPhone pairs. Effort: M–L. Additional (task edb9c2c7 lineage).

- **Build:**
  - Implement `AuthenticatedRangingExchange`: an `NIDiscoveryToken` archived with `NSKeyedArchiver`, sealed with the per-friend LOC key, sent as a new frame type or a LOC extension. This needs a SPEC change and is a wire change.
  - Start it from Find (consent is already modelled).
- **Device behaviour:**
  - On U1 iPhones (11–13) expect distance plus direction.
  - On iPhone 14/15 (Pro) expect **distance only**, unless camera assistance is enabled (`isCameraAssistanceEnabled`, iOS 16+, ARKit). Camera assistance is a privacy/product decision.
  - Gate on `supportsDirectionMeasurement` and show "distance only".
- **Combining:** pair UWB distance with F4 (turn 360) or a short walk (F7) to get direction.
- **Expected accuracy.** Decimetre-level range in line of sight, which is the class of result Apple shows in Find My Precision Finding. We have not measured it; re-check on the two phones.
- Android ↔ iPhone stays unsupported for ordinary phone-to-phone use (`docs/research/uwb-apple-cross-platform.md`, `uwb-localization.md`).
- **Files.**
  - iOS: `Radar/PrecisionRanging.swift`, `NearbyInteractionPeerRanging.swift`, `AppState.swift:789`, new protocol codec.
  - Spec: `docs/SPEC.md`.
  - Core: a token-frame vector if the frame is shared.
- **Field check.** Find on two iPhones at 1/3/8 m: "Precise (UWB)" badge, distance within ±0.3 m.

### F6: Indoor / low-quality fix detection. Impact: medium. Effort: S–M. Partly overlaps LOC-FAR.

- **Heuristic (a hypothesis, to tune from LOG):** own fix accuracy ≥ 25–30 m with `speedAccuracy < 0` and `courseAccuracy < 0` on iOS, or a provider of `network`/`fused` without GNSS on Android, sustained for 20 s or more, means "positioning is approximate here".
- **What it changes:**
  - disables the bearing (F2);
  - switches labels to RSSI bands;
  - shows the existing "GPS imprecise here" hint (`Radar3Wording.gpsImpreciseHint`, already present).
- **LOG:** add `own_acc_b` and `peer_acc_b` buckets to `radar_plot`, so the next venue log proves or disproves RC4 directly.
- **Files.** iOS `HeadingMonitor` / `AppState.handleLocationFix`, Android `SharedLocationController`, core helper plus vectors.

### F7: Calibration campaign (CAL-4) and per-model RSSI. Impact: medium on distance. Effort: M.

- Use the existing `CalibrationRecorder` (`cal-v1.jsonl`) and `tools/calibrate.py`.
- **Measure:**
  - iPhone ↔ iPhone (and Android pairs) at 0.5/1/2/4/8/16 m;
  - hand / pocket / body-blocked;
  - in an arena-like hall.
- **Fit:** tx per tx→rx platform pair, n, σ, and body loss.
- **Quick part:**
  - use `txPowerIosDbm` for iOS peers where the peer platform is known;
  - make `distanceM` monotonic (one n, or a continuous blend) to remove the 2.82 → 2.17 m jump.
- **Files.** `core/signal/cal2_rssi.mjs`, `Cal2Rssi.swift`, `Cal2RssiPipeline.kt`, `cal2_rssi_vectors.json`.

### F8: Walk aperture from step counting instead of indoor GPS. Impact: medium for Find indoors. Effort: M.

- Build the own track for `RssiEst.estimateFromWalk` from `CMPedometer` / `CMDeviceMotion` on iOS and `TYPE_STEP_DETECTOR` plus rotation vector on Android, with step length about 0.7 m × the cadence model.
- Indoors the GPS track (30–65 m error) cannot support an 8 m aperture.
- With UWB (F5), the same walk trilaterates from exact ranges, which is the strongest non-camera option for 14/15 Pro.
- **Files.** `rssi_est.mjs` (track source agnostic already), iOS `AppState.radar6RecordOwnFix` path, Android `RssiEstSampleLog.addOwnTrack`.

### F9: Android compass and location hygiene. Impact: low–medium. Effort: S.

- Merge `1f19060`.
- Order fixes by `elapsedRealtimeNanos`.
- Add `GeomagneticField` declination to the heading (`CompassSensorTracker.kt:45`).
- Consider FusedLocationProvider `PRIORITY_HIGH_ACCURACY` instead of raw providers.

### F10: Low value now

- **Barometer floor difference** (CMAltimeter / TYPE_PRESSURE). Useful for stands vs floor in an arena. It needs a pressure value exchanged in LOC (a wire change) and per-device offsets.
- **Multi-peer RSSI trilateration.** RSSI σ is too large for useful geometry between 2–3 friends.
- Neither is recommended before F1–F5.

---

## 4. Quick wins vs longer work

**Can land today (S, no wire change):**
1. Merge Android `1f19060` (LOC-FAR parity and own-fix selection).
2. F3(b): iOS ring/point scale constant.
3. F3(a)/(d): no halo number in the "close by" label, and no sub-5 m RSSI numbers.
4. F4: raw RSSI for the turn capture (iOS one-liner path; Android feed path).
5. F1: continuous bound plus hysteresis (core, then ports with vectors).
6. F2: hide the bearing when unknowable, **after human-lead confirmation**, since it amends r6.

**Longer work:**
- F5 UWB token exchange (needs a SPEC change and a security review).
- F6 indoor detection plus extra LOG buckets.
- F7 CAL-4 campaign.
- F8 step-counting walk aperture.

**Field verification protocol (next venue or a large indoor hall):**
- Two iPhones on the LOC-FAR build plus F1–F4.
- Positions: side by side for 2 min, then 5 m, 10 m and 20 m apart, then 40 m outdoors.
- At each position: screenshots plus LOG export.
- Pass criteria:
  - indoors, `radar_plot` shows `rssi_override:true` (or the F1 contradicted state) ≥ 95 % of ticks when side by side;
  - no bearing is shown indoors;
  - labels equal the drawn ring position within one ring;
  - the turn-360 cone is within ±30° of the true bearing in both directions;
  - outdoors, 40 m apart with GPS accuracy ≤ 10 m, the arrow is within ±30°.

---

## Sources

- Android `Location` reference: `getAccuracy` is a 68 % radius; prefer `getElapsedRealtimeNanos` for ordering. <https://developer.android.com/reference/android/location/Location>
- Apple Developer Forums on Nearby Interaction direction on iPhone 14/15 and camera assistance:
  - <https://developer.apple.com/forums/thread/724997>
  - <https://developer.apple.com/forums/thread/719378>
  - <https://origin-devforums.apple.com/forums/thread/802204>
  - <https://developer.apple.com/forums/thread/822522>
- Apple Nearby Interaction docs: `NINearbyObject.direction` is nil when unavailable; `isCameraAssistanceEnabled`.
  - <https://developer.apple.com/documentation/nearbyinteraction/ninearbyobject/direction-4qh5w>
  - <https://developer.apple.com/documentation/nearbyinteraction/ninearbypeerconfiguration/iscameraassistanceenabled>
- In-repo prior research, which I did not re-verify: `docs/research/uwb-localization.md`, `docs/research/uwb-apple-cross-platform.md` (Android Ranging/UWB, iOS NI, interop limits) and `docs/research/crowd-calibration.md`.
- Scripts used for this report:
  - `/private/tmp/claude-501/s/790493776174/scratchpad/radar-research/flap.py`: CAL-2 replay of the log, threshold flip rates, distance table.
  - `/private/tmp/claude-501/s/790493776174/scratchpad/radar-research/turnlag.py`: turn-360 lag simulation.
