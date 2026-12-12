# LinkUp crowd and distance calibration: research report

Date: 2026-12-12. Scope: research only. No code was changed. Code was read at `origin/main` (`a5d8217`).
Scratch calculations (HLL simulation, crowd model) were run locally and are not committed; results are reproduced in the tables below.

Labels used throughout:
- **[S]** sourced: a link is given in §11.
- **[E]** estimate: the reasoning and range are given next to it.
- **[M]** model output from the scratch scripts. It depends on assumptions marked [E].
- **UNCERTAIN** marks the numbers that most need checking in the field.

---

## 1. TL;DR: top 5 recommendations

1. **The number shown today is not "people around now". Make it time-windowed.**
   - Both apps feed every BLE advertiser ID into one HyperLogLog that is never cleared, except by a manual reset.
   - Phones and earbuds rotate their BLE address about every 15 min. iOS also hands out a new `CBPeripheral.identifier` when the address changes.
   - So after a few hours the count is roughly *every device that ever came within range, multiplied by (1 + dwell / 15 min)*. Six hours of dwell gives about 25 IDs per device [M]. Against the current 1000-device threshold, the result is "PACKED" all afternoon.
   - Fix: replace the cumulative sketch with a **ring of 8 sub-sketches of 15 s each (2-minute window), all at p = 11**. Show the union of the ring. Memory is 16 KB per scope.
2. **Convert devices to people, and show a range.**
   - Model: `people_in_range ≈ N_window / (a × p_det)`.
     - `a` = detectable advertising IDs per person. Prior 0.6, plausible range 0.35–1.0 [E].
     - `p_det` = probability of detection within the window. About 0.9 in the foreground [M].
   - Show this as "About 800–2,000 people around", rounded to 1–2 significant figures.
   - Hide the number until at least 30 s of foreground scanning and N ≥ 5 devices.
   - `a` is the single largest unknown. It must be fitted in a field test (§9).
3. **Don't try to tell Busy, Crowded and Packed apart from the raw count.**
   - In a dense crowd, bodies shrink the detection radius. The total device count flattens out above about 1.5–2 p/m² and can even fall [M].
   - Use **the count of devices with strong RSSI** (≥ −70 dBm after per-platform offset, a "close ring" of about 4–5 m) as the density signal.
   - Fuse it with the organizer level, which keeps priority (SPEC §5.4).
   - Proposed levels by density: Quiet < 0.5, Easy 0.5–1.5, Busy 1.5–2.5, Crowded 2.5–4, Packed ≥ 4 p/m². These follow Fruin and Still (§6).
4. **Fix the RSSI pipeline before you tune it.**
   - Platform bug: iOS calls the Kalman filter without `dtSec`, so Q is applied per sample. Android applies Q per second. At 10 Hz advertising, iOS therefore smooths about 3.5× less (τ ≈ 0.5 s vs 1.8 s) [M].
   - Constants: R = 4 dB² (σ = 2 dB) is unrealistic for body-shadowed 2.4 GHz, where σ is typically 4–8 dB. Change Q/R to **Q = 0.8 dB²/s, R = 25 dB²**. This keeps today's responsiveness, makes the covariance meaningful, and passes `dtSec` on both platforms.
   - Outliers: add an asymmetric gate. Body and pocket loss only *lowers* RSSI, so feed the filter a short-window upper quantile (75th percentile over 2 s) rather than every raw sample.
5. **Calibrate per platform and show bands, not meters.**
   - With realistic σ ≈ 6–8 dB, a 1-σ distance error is ×1.9–2.3 [M]. "About 3 m" is not defensible beyond "Very close".
   - Keep 3 visible bands, Very close / Nearby / Far, plus "Out of range", driven by RSSI thresholds with 3 dB hysteresis.
   - Add a per-platform reference RSSI at 1 m. Start from Android (TX HIGH) −56 dBm and iOS −60 dBm (UNCERTAIN, measure them). Treat n = 2.0 at short range and 2.5–3.0 in crowds.

---

## 2. Current algorithm and constants (with file:line)

### 2.1 RSSI → distance (Kalman + log-distance)

| Item | Value | Where |
|---|---|---|
| Q (process noise) | 0.125 dBm² per step, or per second when `dtSec` is given | `core/signal/kalman.mjs:9`; `android/.../signal/RssiKalmanFilter.kt:18`; `ios/LinkUp/Signal/SignalBridge.swift:82` |
| R (measurement noise) | 4.0 dBm² (σ ≈ 2 dB) | `kalman.mjs:10`; `RssiKalmanFilter.kt:19`; `SignalBridge.swift:83` |
| txPower (RSSI at 1 m) | −59 dBm, the same on both platforms | `kalman.mjs:11`; `RssiKalmanFilter.kt:20`; `SignalBridge.swift:84` |
| Path-loss exponent n | 2.2 | `kalman.mjs:12`; `RssiKalmanFilter.kt:21`; `SignalBridge.swift:85` |
| Clamp | 0.1–100 m; valid RSSI −127…+20 | `kalman.mjs:13-16` |
| Formula | `d = 10^((txPower − x̂)/(10·n))` | `kalman.mjs:41-42`; `SignalBridge.swift:252-253` |
| Buckets | IMMEDIATE ≤ 2 m, NEAR ≤ 10 m, FAR ≤ 30 m, else OUT_OF_RANGE | `kalman.mjs:59-62`; `RssiKalmanFilter.kt:74-76`; `SignalBridge.swift:29-32` |
| First sample | x = z, P = R, K = 1 | `kalman.mjs:128-132` |
| Android dt | `dtSec = max(0.05, Δt)`, so Q is per second | `android/.../ble/PeerSessionRegistry.kt:56-62` |
| **iOS dt** | **not passed**, so Q is per sample (parity drift) | `ios/LinkUp/AppState.swift:370-371` (`filter.update(rssi: rssi)`) |
| Android advertising | `ADVERTISE_MODE_LOW_LATENCY`, `ADVERTISE_TX_POWER_HIGH` | `android/.../ble/LinkUpGattServer.kt:179-180` |
| Radar scale | rings at 5 / 12 / 25 m, max 25 m | `ios/LinkUp/Views/RadarView.swift:7`; `android/.../ui/RadarCanvasView.kt:166,179` |
| Release wording | "Very close / Close / Nearby / Far (+ 'About 3 m')" | `docs/design/terminology.md:20` |
| Test expectations | variance < 30 % of raw; 90 % step response in ≤ 15 samples; a −95 dBm dip must not flip NEAR→FAR | `docs/TEST_MATRIX.md:98` (F2-04); `core/signal/traces/rssi_traces.json` |

### 2.2 Passive crowd count (HyperLogLog)

| Item | Value | Where |
|---|---|---|
| Precision | p = 11, m = 2048 registers, 2 KB | `core/signal/hll.mjs:14`; `HyperLogLog.kt:43`; `SignalBridge.swift:494` |
| Hash | FNV-1a 64 + SplitMix64 finalizer | `hll.mjs:64-77` |
| Estimator | classic HLL (Flajolet 2007), α_m; linear counting if E ≤ 2.5 m and zero registers > 0; no HLL++ bias table | `hll.mjs:204-220`; `HyperLogLog.kt:187-201`; `SignalBridge.swift:622-639` |
| Level thresholds | LOW < 50, MODERATE 50–249, HIGH 250–999, PACKED ≥ 1000 (raw device estimate) | `hll.mjs:16-20`; `HyperLogLog.kt:22-25`; `SignalBridge.swift:476-478, 742-744` |
| Decay / window | **None.** Manual "Reset Passive HLL Counter" only | `android/.../MainActivity.kt:2384-2386`; `LinkUpBleService.kt:526-530`; `StageWidgetStore.kt:81-83` |
| Android input | **Every** advert from a second, unfiltered scan in `SCAN_MODE_LOW_POWER`; key = MAC string (rotating RPA); RSSI ignored | `android/.../ble/LinkUpGattClient.kt:87-91, 143-150`; `LinkUpBleService.kt:251-260` |
| Android stage attribution | all observations go to `activeStageName` (default `"Main Stage"`); no geofence | `LinkUpBleService.kt:105, 252, 521, 577` |
| Android display | `"~N nearby"`, `"Passive HLL: ~N"`, `"~N HLL"` (still pre-terminology strings on main) | `MainActivity.kt:801-802, 1166` |
| iOS input | every `didDiscover` in the foreground (`withServices: nil`, `AllowDuplicates: true`); key = `peripheral.identifier` UUID; one main-actor `Task` per advert | `ios/LinkUp/BLE/LinkUpBLEManager.swift:450-456, 491-492`; `AppState.swift:351-354` |
| iOS background | LinkUp-UUID-only scan, so the passive count effectively stops | `LinkUpBLEManager.swift:269-285, 452` |
| iOS attribution | one global sketch; its estimate is written to `stages.first` | `AppState.swift:113-114, 399-412` |
| Organizer level | `crowd` 0–4 from signed `STAGE_UPDATE`; never overwritten by the local count | `docs/SPEC.md:231`; `TEST_MATRIX.md:112` (F3-05) |
| Level names / colours | 0 Quiet, 1 Easy, 2 Busy, 3 Crowded, 4 Packed; queue < 5 / 5–14 / 15–29 / ≥ 30 min | `ios/LinkUp/Models/CrowdScale.swift:32-50` |
| Release wording | "About N people around" | `docs/design/terminology.md:35, 41, 50` |
| RPA rotation noted in spec | "Android peers rotate their address (RPA) about every 15 min" | `docs/SPEC.md:73` |

**Observations from the code (facts, not proposals):**
- **People vs devices.** "About N people around" displays the raw estimate of unique device IDs. No device-to-people conversion exists anywhere.
- **Two incompatible level scales.** The local count uses LOW / MODERATE / HIGH / PACKED (4 levels). The organizer uses 0–4 (5 levels). There is no mapping between them.
- **Per-stage counts mean little.** On Android they mean "everything seen while the app's active stage was X". On iOS everything goes to the first stage.
- **iOS throughput risk.** With `AllowDuplicates` on, a festival crowd can deliver thousands of adverts per second. Each one spawns a `Task` on the main actor and may trigger `WidgetCenter.reloadAllTimelines()` whenever the estimate changes (`AppState.swift:406-411`). Throttle this, as Android already does every 1.5 s (`LinkUpBleService.kt:254`).

---

## 3. Festival estimates (Beach, Please!, Costinești)

| Quantity | Value | Status | Basis |
|---|---|---|---|
| Dates | 2025: 9–13 Jul. 2026: 8–12 Jul. 2027: 7–11 Jul (announced) | [S] | Wikipedia; beach-please.ro/about |
| Total attendances | 2024 ~510k; 2025 > 500k; 2026 > 600k "participări" (attendances, not unique people) | [S] | Wikipedia; G4Media 2026; organizer news |
| Unique attendees | **120k–150k** | [E] | 600k attendances / 5 days = 120k per day. The site's "150,000+" claim and Selly's "over 120,000 festival-goers" for 2025 both fit a crowd that mostly holds 5-day passes and comes every day. |
| Peak concurrent (single evening) | **~155,000** (2025 and 2026, day 3) | [S] | G4Media 2026 ("Aproximativ 155.000 de participanți"); Wikipedia; InfoCons |
| Typical daily concurrent peak | 100k–155k | [S]/[E] | TVR (> 100k per day, 2025); IQ (> 125k per day, 2024) |
| Festival area | 21 ha (2025) / 22 ha (2026), i.e. 210,000–220,000 m², plus 15 ha of related areas and parking | [S] | organizer news; G4Media 2026; InfoCons |
| Paved area | 6 ha | [S] | organizer news; Wikipedia |
| Audience age | "70 % aged 18–25"; minimum age 14 | [S] | organizer news; InfoCons |
| Mean density, whole site at peak | **0.70–0.74 p/m²** | [E] | 155k / 210–220k m² |
| Mean density in usable crowd areas at peak | **1.1–1.5 p/m²** | [E] | Assumes 50–65 % of the site is open crowd space; the rest is stages, bars, toilets, back-of-house and paths. |
| Main stage size | ~82 × 26 m (2024 production); 2025 billed as "largest stage ever built in Europe"; ~100 m opening and ~1,000 m² LED reported | [S] partial | LSi Online (2024); organizer news; press summary. Audience-field capacity is not published. |
| Main-stage audience field | **25,000–45,000 m²** | [E], UNCERTAIN | A fan about 150–200 m wide and 150–250 m deep in front of an ~80–100 m stage |
| Main-stage peak crowd (headliner) | **60k–100k** | [E], UNCERTAIN | 40–65 % of the 155k peak at a headliner set, a typical share at single-genre festivals with one dominant stage |
| Main-stage density | mean **2–3.5 p/m²**; front-of-stage / Golden Circle **4–6 p/m²** | [E] | the two rows above; Still's typical front-of-stage values |
| Number of stages | 4 themed stages (2024) plus a main stage in later editions; Yourope lists "4 stages, capacity 99,000" (edition unclear) | [S] weak | Wikipedia; yourope.org |
| Mobile network | organizers "tripled the number of mobile antennas" in 2025 and installed free fixed phone points. No measured outage data found | [S] | organizer news; AGERPRES |
| Entry queue at gate opening / pre-headliner | **15–60 min** | [E], UNCERTAIN | No published figures found. Based on 100k+ arrivals concentrated into about 3 evening hours. |
| Bar / toilet queues at peak | 5–20 min | [E] | Typical at large festivals. Matches the CrowdScale queue colour bands. |
| Smartphone ownership, Romanian 18–25s | **96–99 %** | [E] | DataReportal: Romania internet penetration 94.8 % overall (Oct 2026), higher among the young |
| iOS share | national monthly 19–31 % (StatCounter 2026, volatile); **25–40 % at the festival** | [S]/[E] | A festival crowd with €189+ tickets skews toward iPhone. |
| Bluetooth on | **65–85 %** | [E] | Rover: > 60 % in North America (2017); Google: 40–50 % (2015–16); MMD (Japan, 2018): 42–61 %. True wireless earbuds are now common among 18–25s. iOS Control Center does not fully power off BT. |
| LinkUp penetration | **1–15 %** (scenarios: 1 %, 5 %, 15 %) | [E], UNCERTAIN | Depends wholly on organizer promotion. No data. |

---

## 4. Crowd model: from BLE devices to people

### 4.1 What one detected advertiser represents

LinkUp counts *all* BLE advertisers, not only LinkUp phones. That is the right choice, because at 1–15 % penetration LinkUp-only counts are too sparse. Example: 2 p/m² × π × 20² m² × 5 % ≈ 125 LinkUp phones, and fewer once background limits apply.

What the scanner actually sees:

| Source | Advertises? | Notes |
|---|---|---|
| iPhone, BT on | Often | Apple Continuity messages (Nearby Info etc.) are broadcast in BLE adverts and triggered by screen and unlock activity [S: Celosia & Cunche 2020; Martin et al. 2019]. Cadence is event-driven, so it is not guaranteed while the phone sits idle in a pocket. UNCERTAIN |
| Android phone | Sometimes | Usually only when an app or service advertises: Samsung offline finding, Fast Pair, LinkUp itself. UNCERTAIN, vendor-dependent |
| iOS app advertising in the background | Barely | Local name dropped; service UUIDs moved to an Apple-only "overflow area" that only iOS devices explicitly scanning for that UUID can see [S: Apple docs / DTS] |
| Earbuds (case open), smartwatches, fitness bands | Often | Accessories often keep a fixed address [S: Juniper Mist], which helps the count. |
| Infrastructure: POS terminals, LED controllers, beacons | Yes | Not people. Measure as a baseline before gates open, and filter iBeacon/Eddystone frames. |

Define **a = detectable advertising IDs per person within a window**:

`a ≈ s_phone × BT_on × (s_iOS × q_iOS + s_And × q_And) + w`

where `w` is wearable/earbud advertisers per person.

With s_phone 0.97, BT_on 0.75, s_iOS 0.3, q_iOS 0.8, s_And 0.7, q_And 0.35, and w 0.15–0.35:
- central value: **a ≈ 0.6**
- plausible range: **0.35–1.0** [E], UNCERTAIN

The 2010–2011 Bluetooth Classic studies saw only 11–13 % of visitors detectable (Versichele et al., Tour of Flanders: 13.0 ± 2.3 %). BLE Continuity and wearables have changed that a lot, so those ratios should **not** be reused. They do show that a field-measured ratio, compared against video head counts, is the accepted method.

### 4.2 Detection probability (scan duty and platform limits)

- **Android scan modes** (AOSP ScanManager) [S]:
  - LOW_POWER: 512 ms window every 5120 ms (10 %)
  - BALANCED: 1024 / 4096 ms (25 %)
  - LOW_LATENCY: 4096 / 4096 ms (100 %)
  - LOW_POWER is enforced for apps not in the foreground.
- The ambient scan uses LOW_POWER (`LinkUpGattClient.kt:146`). Assuming independent windows, P(detect in 2 min) for a 1 Hz advertiser ≈ 1.0, and for a 5 s advertiser ≈ 0.90 [M]. While the LinkUp LOW_LATENCY scan runs, the controller probably scans at the more aggressive setting anyway (UNCERTAIN).
- Android also pauses unfiltered scans while the screen is off (8.1+; verify on target devices). In practice **only foreground or screen-on phones count.**
- **iOS:** the unfiltered scan only works in the foreground. The code already switches to UUID-filtered scanning in the background.
- **RF collisions** [M, back-of-envelope]:
  - Assume 1,500 advertisers in range, 2 adverts/s each, and ~0.38 ms per advert packet per channel.
  - Offered load per channel: G ≈ 1.1. Pure-ALOHA success rate ≈ e^(−2G) ≈ 10 % per packet.
  - Over a 2-minute window most devices still get through. The capture effect favours strong (close) signals, so collisions mostly hide *far* devices. This shrinks the effective radius further at high density.
- Working value: **p_det ≈ 0.9 for a 2-minute foreground window** (range 0.7–0.95).

### 4.3 Detection range in a dense crowd

Literature:
- At 2.4 GHz, one body directly in the path can attenuate by up to about 40 dB [S: PMC6211019].
- People moving around add 2.5 to more than 10 dB of loss indoors [S: Springer 2025], and up to about 4 dB mean / 9 dB variation in offices [S: HAL PIMRC 2018].
- Contact-tracing studies found RSSI "need not decrease with increasing distance" and that bodies are major absorbers [S: Leith & Farrell 2020].
- An 80-person crowd experiment found only coarse proximity was recoverable, "up to 20 m" [S: Hsiao et al. 2020].

Working model [E], UNCERTAIN:
`r_eff(ρ) ≈ 35 m / (1 + 0.35·ρ)`, which gives:
- ~30 m at 0.5 p/m²
- ~21 m at 2 p/m²
- ~15 m at 4 p/m²

This matches the "10–30 m radius in a crowd" brief.

### 4.4 Correction model

```
N_window      = HLL estimate over the last W = 120 s (foreground scanning only)
N_people_in_r = (N_window − N_static) / (a × p_det)
density ρ̂     = solve  N_people_in_r = ρ · π · r_eff(ρ)²   (or use the close-ring estimator, §6)
```

Uncertainty: a ∈ [0.35, 1.0] and p_det ∈ [0.7, 0.95]. Combined, that is about **×1.7 either way** before field calibration. If a field test pins `a` to ±25 %, the band narrows to about ×1.35.

Display a band whose edges are rounded to 1–2 significant figures, e.g. N = 700 gives "About 800–2,000 people around".

**Saturation [M]** (a = 0.6, p_det = 0.9):

| ρ (p/m²) | 0.25 | 0.5 | 1 | 1.5 | 2 | 2.5 | 3 | 4 | 5 |
|---|---|---|---|---|---|---|---|---|---|
| r_eff (m) | 32 | 30 | 26 | 23 | 21 | 19 | 17 | 15 | 13 |
| total devices N | 439 | 753 | 1140 | 1340 | 1438 | 1478 | 1484 | 1443 | 1374 |

N barely changes between 1.5 and 5 p/m². **The total count can say "quiet vs busy" but not "busy vs packed".** That is why §6 uses a close-ring estimator plus organizer fusion.

---

## 5. HyperLogLog

**Accuracy [M]** (Monte-Carlo, 60–300 trials per point, same estimator as `hll.mjs`):

| n | p = 10 RMSE | p = 11 RMSE | p = 12 RMSE |
|---|---|---|---|
| 10–300 | ~2.3 % | ~1.4–1.6 % | ~1.0 % |
| 1,000 | 2.6 % | 1.8 % | 1.2 % |
| 3,000 | 2.7 % | 1.9 % | 1.4 % |
| 4,000–6,500 | ~3 % | **2.4–3.4 %, bias +1.5 to +2.1 %** (switch from linear counting to raw estimate at 2.5 m ≈ 5,120) | 1.2–1.4 % |
| 10,000 | 2.8 % | 1.9 % | ~1.3–3 % (switchover near 10,240) |

Conclusions:
- **p = 11 is right for 10–10,000.**
  - Below ~2,000 it is effectively linear counting and almost exact.
  - The worst case is about 3.4 % RMSE with ~2 % bias around 5k. That is negligible next to the ×1.7 physical uncertainty in `a`.
  - **Keep p = 11.** Optionally fix the 5k bump with Ertl's (2017) improved raw estimator or HLL++ bias correction (Heule et al. 2013). Low priority.
- **Windowing (the real problem).** No sliding or decay variant exists today. Options:
  1. **Ring of time-bucketed sketches (recommended).** 8 buckets × 15 s, each p = 11. The display shows the union of all 8, which is exact HLL merge semantics, so the error is the same as one HLL. Cost: 16 KB and 8 × 2048 max operations per refresh, trivial. It also allows a 30 s "fast" view (last 2 buckets) for responsiveness. Easy to keep parity across JS / Kotlin / Swift: rotate on wall-clock `floor(t/15 s)`.
  2. **Sliding HyperLogLog** (Chabchoub & Hébrail 2010). Stores a list of possible future maxima with timestamps per register. Error is the same 1.04/√m, extra memory ≤ 5·m·ln(n/m) bytes, and it answers any window length up to W. More complex. Only worth it if arbitrary windows are needed.
  3. **Staggered HLL** (Cornacchia et al. 2022). Up to 2× better than Sliding HLL at equal memory. Overkill here.
- **Merging across phones** (`mergeStageSketch` exists but is never used). Only merge sketches that cover the **same time bucket and the same geofence**. Union of devices is valid. Union of time ranges silently re-introduces the cumulative problem.
- **Rotation inflation per window [M]:** IDs per device ≈ 1 + W/15 min.
  - W = 2 min: 1.13 (fold into `a`)
  - W = 15 min: 2.0
  - cumulative 6 h: 25
- **Stable IDs.** When an advert carries a stable identifier (LinkUp `user_id` after an IDENTITY read, or accessory fixed addresses), prefer it over the rotating MAC/UUID.

---

## 6. Crowd level thresholds

### 6.1 Density bands from crowd-safety literature

- **Fruin queuing levels of service** (converted from ft²) [S, TCQSM/Fruin 1971]:
  - A: < 0.83 p/m²
  - B: 0.83–1.1
  - C: 1.1–1.4
  - D: 1.4–3.3
  - E: 3.3–5
  - F: > 5 (contact)
- **Still** [S, gkstill.com]:
  - UK event planning often uses 2 p/m².
  - Above 4 p/m² there is "significant risk" of crushing, trips and shockwaves.
  - 5 p/m² is the upper limit for standing and viewing areas.
  - Critical density for moving crowds is about 2–3 p/m².
- **Fruin:** ≥ 7 p/m² is very dangerous.

**Proposed mapping for LinkUp levels (organizer scale 0–4):**

| Level | Label | Density (p/m²) | Basis | Meaning for attendees |
|---|---|---|---|---|
| 0 | Quiet | < 0.5 | Fruin A | walk anywhere |
| 1 | Easy | 0.5–1.5 | Fruin B–C | free movement, short detours |
| 2 | Busy | 1.5–2.5 | Fruin D; Still's 2 p/m² planning value | movement slowed, reaching the front is hard |
| 3 | Crowded | 2.5–4 | Still: critical flow density 2–3; approaching 4 | body contact likely; hard to leave quickly |
| 4 | Packed | ≥ 4 | Still: > 4 significant risk; 5 is the standing maximum | avoid if possible |

### 6.2 Expected device counts per level [M]

Counts are for a 2-minute window, p_det 0.9, with a = 0.35 / **0.6** / 1.0.

- **Total-count estimator** (all devices in r_eff): see §4.4. It separates Quiet / Easy / Busy only.
  - Mid-a starting thresholds: Quiet < 450, Easy 450–1,150, Busy ≥ 1,150.
  - Above that, defer to the close ring and the organizer level.
- **Close-ring estimator** (devices with offset-corrected RSSI ≥ −70 dBm; nominal radius 5.5 m shrinking to ~4 m at 5 p/m²):

| ρ | 0.5 | 1.5 | 2.5 | 4 | 5 |
|---|---|---|---|---|---|
| close-ring N, a = 0.35 / 0.6 / 1.0 | 14 / **24** / 40 | 36 / **61** / 102 | 52 / **89** / 148 | 69 / **118** / 196 | 76 / **131** / 218 |

- **Starting thresholds** on close-ring N (mid a): Quiet < 24, Easy 24–60, Busy 60–90, Crowded 90–120, Packed ≥ 120.
- The low-a and high-a columns overlap the neighbouring levels. **These thresholds are placeholders until `a` and the per-platform RSSI offset have been measured (§9). UNCERTAIN.**
- Use a ±1-level hysteresis rule: a new level must hold for 2 consecutive windows.

### 6.3 Fusion with the organizer level

The organizer level always wins in the UI (SPEC §5.4).
- **Organizer level recent** (< 15 min): show it. Show the local band only as "About N–M people around".
- **Stale or missing:** show the local level, capped at "Busy" unless the close-ring estimator says ≥ Crowded for 2 windows. If the local level is ≥ 2 steps higher than the organizer level, show the organizer level plus a "Busier near you" hint.
- **Geofence:** attribute observations to a stage only when GPS (offline map) puts the phone inside that stage's polygon. Otherwise use the "nearby" scope. This replaces `activeStageName` / `stages.first`.

---

## 7. RSSI to distance

| Parameter | Current | Literature / analysis | Proposal |
|---|---|---|---|
| Path-loss exponent n | 2.2 everywhere | Free space 2.0. Body-shadowed and crowd links behave like n ≈ 2.5–3.5 with large shadowing variance. In crowds, RSSI is not even monotonic in distance (Leith & Farrell). | Keep 2.0 for d ≤ 2 m (line of sight is likely). Use **2.7 for the far bands in crowds** (UNCERTAIN, fit it in the field). Better: map RSSI to bands directly and skip meters. |
| RSSI at 1 m | −59 dBm, both platforms | Varies with TX power and per-model antenna and receiver offsets. GAEN shipped per-model TX and RX calibration values for this reason, and many Android models stayed "low confidence" [S: MIT LL; AOSP presence calibration]. Android advertises at TX HIGH (~+1 dBm). iOS TX power is not configurable or published. | **Per-platform reference:** Android-TX −56 dBm, iOS-TX −60 dBm as priors (UNCERTAIN). Add a receiver offset per platform, ±5 dB, measured in the §9 protocol. |
| Body / pocket loss | not modelled | Pocket or bag adds ~5–15 dB. One body in the path adds up to ~40 dB worst case. Crowd presence adds 2.5–10 dB [S]. | Prefilter with an upper quantile (75th percentile over 2 s). Report the band from the filtered value plus a "may be farther or blocked" style. |
| R | 4 dB² (σ 2 dB) | Realistic short-term σ is 4–8 dB (channel 37/38/39 differences, multipath, motion) | **R = 25 dB²** (σ 5 dB) |
| Q | 0.125 dB²/s (Android) or per sample (iOS) | Walking at 1.4 m/s at 10 m with n = 2.2 changes RSSI by ~1.3 dB/s | **Q = 0.8 dB²/s, always with dtSec**. The ratio Q/R ≈ 0.032 equals today's 0.031, so responsiveness is unchanged: τ ≈ 2.5 s at 5 Hz, 1.8 s at 10 Hz on Android [M]. |
| Distance error | — | 1-σ factor = 10^(σ/10n): σ 4 dB → ×1.5, 6 dB → ×1.9, 8 dB → ×2.3; 2-σ at 8 dB → ×5.3 [M] | Show **bands**, not meters |

**Effect of a −10 dB pocket loss [M]** (n = 2.2): a friend at a true 3.2 m (−70 dBm) reads as 9 m, and a friend at 9 m reads as 26 m. That is why "About 3 m" should be shown only in the "Very close" band.

**Proposed bands** (thresholds on offset-corrected filtered RSSI; 3 dB hysteresis to leave a band):

| Band | Release word | RSSI (corrected) | Nominal distance |
|---|---|---|---|
| IMMEDIATE | Very close | ≥ −62 dBm | ≲ 1.5–2 m |
| NEAR | Nearby | −62 to −78 dBm | ~2–10 m |
| FAR | Far | < −78 dBm, or seen in the last 30 s | > ~10 m |
| OUT_OF_RANGE | Not nearby | no advert for 30 s | — |

This drops the 4th "Close" word from terminology.md. If design wants 4 words, split NEAR at −70 dBm. Body dips of 20 dB lasting 1–2 samples are absorbed by the quantile prefilter, which preserves the F2-04 "no NEAR→FAR flicker" criterion.

---

## 8. Proposed changes

| Constant / behaviour | Current | Proposed | Rationale | Confidence |
|---|---|---|---|---|
| HLL window | cumulative, manual reset | 8 × 15 s bucket ring (2-min union); 30 s fast view | count reflects "now"; removes the ~(1 + dwell/15 min) rotation inflation | High |
| HLL precision p | 11 | 11 (keep) | RMSE ≤ ~3.4 % for 10–10k [M]; error is dwarfed by `a` | High |
| HLL estimator | classic + linear counting | optional Ertl 2017 / HLL++ bias fix | removes the ~+2 % bump near 5k | Medium (low impact) |
| Crowd thresholds (local) | 50 / 250 / 1000 raw devices, 4 levels | 5 levels on density: Quiet < 0.5, Easy 0.5–1.5, Busy 1.5–2.5, Crowded 2.5–4, Packed ≥ 4 p/m²; via close-ring N 24 / 60 / 90 / 120 (prior) | aligns with Fruin / Still and the organizer 0–4 scale | Medium (bands); Low (device numbers) |
| Device→people factor `a` | none (1 device = 1 person) | 0.6 prior, range 0.35–1.0, fit in the field | people ≠ advertisers | Low until measured |
| p_det | implicit 1 | 0.9 (2-min foreground window) | scan duty, collisions | Medium |
| Static-device floor N_static | none | median 2-min count with the site empty before gates; plus drop iBeacon/Eddystone frames | removes infrastructure | Medium |
| Min-sample rule | none | hide the number until ≥ 30 s foreground scanning and N ≥ 5 | avoids "About 1 person around" | High |
| Display | single integer | range, 1–2 significant figures | communicates ×1.7 uncertainty | High |
| Ambient scan mode (Android) | LOW_POWER | BALANCED while the app is foreground and the battery is above 30 % | p_det for slow advertisers 0.90 → ~1.0 per 2 min [M] | Medium |
| Kalman Q | 0.125 (per step on iOS, per s on Android) | 0.8 dB²/s, dtSec on **both** platforms | parity bug; realistic dynamics | High (parity); Medium (value) |
| Kalman R | 4 dB² | 25 dB² | realistic σ; same Q/R ratio | Medium |
| RSSI prefilter | none | 75th percentile over a 2 s window, then Kalman | shadowing only lowers RSSI | Medium |
| txPower @1 m | −59 both | Android-TX −56, iOS-TX −60, plus per-platform RX offset (measure) | TX HIGH on Android; per-model spread | Low until measured |
| Path-loss n | 2.2 | 2.0 at ≤ 2 m; 2.7 beyond (or band-only) | crowd shadowing | Low–Medium |
| Proximity buckets | 2 / 10 / 30 m on distance | RSSI bands −62 / −78 dBm, 3 dB hysteresis, 30 s timeout | meters are not reliable beyond ×2 | Medium |
| Radar rings | 5 / 12 / 25 m | label bands, not meters | same | Medium |
| iOS passive callback | 1 main-actor Task per advert; widget reload on every change | batch on bleQueue; publish every 1.5–2 s; widget reload at most 1 per minute | festival advert rates | High |

---

## 9. Algorithm improvements, in priority order

| # | Change | Impact | Effort |
|---|---|---|---|
| 1 | **Time-windowed HLL ring** in `core/signal/hll.mjs` (new `WindowedHll`), ported to Kotlin and Swift with parity vectors; rotate on wall clock | Very high | S–M |
| 2 | **Foreground-only accounting.** Track the seconds of active unfiltered scanning in the current window. If below 30 s, show "—" (Android screen-off and iOS background stop the count) | High | S |
| 3 | **People conversion + range UI**: `(N − N_static)/(a·p_det)` with a band; the terminology wording becomes "About 800–2,000 people around" | High | S |
| 4 | **Kalman parity + new Q/R + quantile prefilter + RSSI bands** with hysteresis | High (radar) | S |
| 5 | **Geofenced stage attribution** (offline GPS polygon per stage) instead of `activeStageName` / `stages.first` | Medium–High | M |
| 6 | **Close-ring density estimator** (count of devices above an RSSI threshold) and 5-level mapping; fusion with the organizer level (organizer wins; stale after 15 min) | Medium | M |
| 7 | **Advert classification**: drop iBeacon / Eddystone / known infrastructure; prefer stable IDs (LinkUp `user_id`, accessory static addresses) | Medium | M |
| 8 | **Outlier handling for counts**: cap per-window growth (e.g. ≤ 3× the previous window unless 2 windows agree); median over the last 3 windows for the displayed level | Medium | S |
| 9 | **Sketch gossip** between LinkUp phones (same bucket and geofence only) to widen coverage; optional | Medium | L |
| 10 | HLL bias fix (Ertl / HLL++) | Low | S |

---

## 10. Validation plan

### 10.1 Bench / controlled test (before the festival)

- **Phones:** ≥ 6 (3 iOS of different generations, 3 Android including one Samsung and one Pixel). Plus 10–20 volunteers with their own phones and earbuds, BT in its normal state.
- **RSSI calibration:**
  - Open field, phone pairs at 0.5 / 1 / 2 / 3 / 5 / 10 / 15 / 20 / 30 m.
  - Each in hand at chest height, front pocket, and a body in between.
  - 60 s per point; log raw RSSI with LOG-v1.
  - Fit per platform pair: reference RSSI at 1 m, n, and σ.
  - Derive the band thresholds that maximize correct band classification. Target: ≥ 80 % correct, and fewer than 5 % errors of 2 or more bands.
- **Filter:** replay the logs through the proposed Q / R / prefilter and check the F2-04 criteria plus band flicker under 1 per minute.
- **Count ground truth:**
  - In a room or roped-off area with K known people (K = 10, 20, 40, all phones and wearables logged), measure N_window per platform. This gives `a` for that population.
  - Repeat with densities of 1, 2, 3 and 4 p/m² (taped 5 × 5 m squares) to measure how the close-ring count depends on density.

### 10.2 At-festival test (calibration day, then continuous)

- **Probes:** N = 8–12 staff or volunteer phones running a developer build that logs:
  - every advert: hashed ID, RSSI, adv type, platform
  - 15 s bucket sketches
  - GPS
  - screen and foreground state
- **Placement:** 2 per stage area (front-of-stage and mid-field), 2 roaming, 2 at the entrance queue.
- **Ground truth:**
  1. **Video head counts.** Elevated camera (organizer CCTV, 100 cameras per organizer data) over marked reference areas. Count people per m² in 5 × 5 m cells at 10-minute intervals. Versichele et al. used the same method.
  2. **Gate counts** for flows, if the organizer shares turnstile data.
  3. **The organizer's own 0–4 level** as an independent label.
  4. **Static floor:** probes on site for 30 min before gates open.
- **Analysis:**
  - Regress `N_window` (total and close ring) on ground-truth people-in-radius. Fit `a` (with a CI), `p_det` and `r_eff(ρ)`.
  - Compute a confusion matrix of local level vs video level vs organizer level.
  - Acceptance: local level within ±1 of video level ≥ 85 % of the time; displayed range contains the truth ≥ 80 % of the time.
- **Privacy:** hash IDs on device with a daily salt. Don't export raw MACs. Get the organizer's approval for CCTV-derived counts. Only aggregate counts leave the camera system.

### 10.3 Remaining uncertainty (explicit)

- `a` (advertisers per person) is the largest unknown. The ×1.7 band can only be narrowed by measurement.
- Advertising behaviour of idle iPhones in pockets (Continuity cadence) and of Android vendors is not documented.
- `r_eff(ρ)` is an assumed functional form, not a measured one.
- Per-model RSSI offsets for current (2025–26) phones are not public in usable form.
- Main-stage audience area and peak, and queue times: no published figures. Estimates only.
- Attendance figures are organizer-reported, and daily vs total numbers don't fully reconcile.
- Android screen-off unfiltered-scan behaviour and concurrent-scan parameter merging should be verified on the target OS versions.

---

## 11. Sources

**Festival**
- Wikipedia, Beach, Please! Festival: https://en.wikipedia.org/wiki/Beach,_Please!_Festival
- Organizer news, "Europe's largest festival" (21 ha, 70 % aged 18–25, antennas tripled, safety staff): https://beach-please.ro/news/europes-largest-festival
- Organizer, About (600,000+ visits 2026, 2027 dates): https://beach-please.ro/about
- G4Media, 2026 edition (> 600,000 attendances; ~155,000 on day 3; 22 ha + 15 ha): https://www.g4media.ro/beach-please-intra-in-istorie-peste-600-000-de-participanti-cea-mai-mare-editie-de-pana-acum-si-inceputul-unei-noi-ere-la-nibiru.html
- G4Media, 2025 final figures (500k): https://www.g4media.ro/beach-please-2025-a-anuntat-datele-de-final-500-de-mii-de-participanti-ceea-ce-il-face-cel-mai-mare-festival-din-europa-si-cel-mai-mare-festival-de-hip-hop-din-lume.html
- G4Media, day 3 2025 (> 150,000): https://www.g4media.ro/foto-video-ziua-3-beach-please-2025-peste-150-000-de-participanti-la-show-urile-asteptate-distractie-la-skate-park-moment-de-gatit-volei-cu-sticle-goale.html
- TVR Info (> 100,000 per day): https://tvrinfo.ro/distractia-continua-la-beach-please-festivalul-a-adus-peste-100-000-de-tineri-pe-litoral-si-peste-70-de-milioane-de-euro-raman-in-comunitatea-locala/
- InfoCons guide 2026 (21 ha, 155k peak 2025, min. age 14): https://infocons.ro/ghidul-infocons-al-participantilor-la-festivalul-beach-please-2026/
- AGERPRES press release 2025: https://agerpres.ro/comunicate/2025/06/03/comunicat-de-presa---festivalul-beach-please--1456027
- LSi Online, 2024 stage (82 × 26 m): https://lsionline.co.uk/news/claypaky-skylos-debut-at-beach-please
- IQ Magazine, rise of the festival: https://www.iqmagazine.com/?p=381607
- Yourope member page (capacity 99,000, 4 stages; edition unclear): https://yourope.org/member/beach-please/
- StatCounter, mobile OS share in Romania: https://gs.statcounter.com/os-market-share/mobile/romania
- DataReportal, Digital 2026 / 2027 Romania: https://datareportal.com/reports/digital-2026-romania , https://datareportal.com/reports/digital-2027-romania

**BLE / Wi-Fi crowd sensing**
- Weppner & Lukowicz, "Bluetooth based collaborative crowd density estimation with mobile phones", PerCom 2013: https://www.dfki.de/fileadmin/user_upload/import/6842_Weppner2013_Bluetooth_based_Collaborative_Crowd_Density.pdf
- Versichele et al., "Mobile Mapping of Sporting Event Spectators Using Bluetooth Sensors: Tour of Flanders 2011", Sensors 2012 (detection ratio 13.0 ± 2.3 %): https://www.ncbi.nlm.nih.gov/pmc/articles/PMC3545615/
- Versichele et al., Ghent Festivities Bluetooth study (Applied Geography 2012), via CORE: https://core.ac.uk/download/55782531.pdf
- Hsiao et al., "An Empirical Evaluation of Bluetooth-based Decentralized Contact Tracing in Crowds" (80 participants): https://arxiv.org/abs/2011.04322
- Wi-Fi MAC-randomization-tolerant crowd monitoring: https://arxiv.org/pdf/2112.02161
- Juniper Mist, BLE MAC randomization: https://www.juniper.net/documentation/us/en/software/mist/location-services/topics/concept/mac-randomization.html

**RSSI, body attenuation, calibration**
- Leith & Farrell, "Coronavirus Contact Tracing: Evaluating the Potential of Using Bluetooth Received Signal Strength for Proximity Detection": https://arxiv.org/abs/2006.06822
- Leith & Farrell, GAEN commuter-bus measurements: https://arxiv.org/pdf/2006.08543
- Human body shadowing at 2.4 GHz (Sensors 2018, up to ~40 dB): https://www.ncbi.nlm.nih.gov/pmc/articles/PMC6211019/
- Impact of human movement on 2.4 GHz link quality indoors (2.5 to > 10.5 dB): https://www.springerprofessional.de/en/the-impact-of-human-movement-on-2-4-ghz-link-quality-in-indoor-s/51612868
- People's presence in office, 2.4 / 5.8 GHz (PIMRC 2018): https://hal.archives-ouvertes.fr/hal-01870223/file/PIMRC_2018_soumis.pdf
- MIT Lincoln Lab, BLE data / GAEN calibration (Schiefelbein): https://www.ll.mit.edu/sites/default/files/publication/doc/bluetooth-low-energy-(ble)-data-schiefelbein-acta-2.pdf
- AOSP presence calibration (per-model RSSI offsets): https://source.android.com/docs/core/connect/presence-requirements
- Noisy RSSI modelling for contact tracing: https://arxiv.org/pdf/2009.04991

**Platform behaviour**
- Android `ScanSettings`: https://developer.android.com/reference/android/bluetooth/le/ScanSettings
- AOSP ScanManager constants (512 / 5120, 1024 / 4096, 4096 / 4096 ms), via mirror: https://gitlab.e.foundation/e/os/android_packages_apps_bluetooth/-/commit/6b8495092c4091db94292c62bd7b49cee5a6c3eb
- Apple, `CBAdvertisementDataOverflowServiceUUIDsKey`: https://developer.apple.com/documentation/corebluetooth/cbadvertisementdataoverflowserviceuuidskey
- Apple, Core Bluetooth peripheral best practices (background advertising): https://developer.apple.com/library/content/documentation/NetworkingInternetWeb/Conceptual/CoreBluetooth_concepts/BestPracticesForSettingUpYourIOSDeviceAsAPeripheral/BestPracticesForSettingUpYourIOSDeviceAsAPeripheral.html
- Celosia & Cunche, "Discontinued Privacy: Personal Data Leaks in Apple BLE Continuity Protocols", PoPETs 2020: https://www.petsymposium.org/popets/2020/popets-2020-0003.php
- Martin et al., "Handoff All Your Privacy", PoPETs 2019: https://petsymposium.org/popets/2019/popets-2019-0057.php
- Bluetooth-on rates (Rover 2017 summary): https://medium.com/location-proximity-engagement/is-bluetooth-on-a-concern-for-beacon-adoption-f2c713f00619 ; Judo: https://medium.com/judoapp/more-straight-goods-on-location-bluetooth-and-location-permission-opt-in-rates-cd4361acf3bc

**HyperLogLog**
- Flajolet et al., "HyperLogLog: the analysis of a near-optimal cardinality estimation algorithm" (2007): https://hal-polytechnique.archives-ouvertes.fr/hal-00406166v1
- Chabchoub & Hébrail, "Sliding HyperLogLog" (ICDM Workshops 2010): https://hal.archives-ouvertes.fr/hal-00465313
- Staggered HLL (Cornacchia et al. 2022), post-print: https://iris.polito.it/bitstream/11583/2970067/2/post-print.pdf
- Heule, Nunkesser & Hall, "HyperLogLog in Practice" (HLL++, EDBT 2013), and Ertl, "New cardinality estimation algorithms for HyperLogLog sketches" (2017): cited from knowledge; links not fetched in this session.

**Crowd density**
- G. K. Still, static crowd density: https://gkstill.com/Support/crowd-density/CrowdDensity-1.html ; density and flow: https://gkstill.com/Support/crowd-flow/DensityFlow.html
- Still, *Introduction to Crowd Science* (Routledge): https://www.routledge.com/Introduction-to-Crowd-Science/Still/p/book/9781466579644
- Fruin, *Pedestrian Planning and Design* (1971); levels of service via the NIST record: https://firedoc.nist.gov/article/S3gzXYQBWEcjUZEYLg2A and the UCL summary: https://discovery.ucl.ac.uk/id/eprint/1534420/1/Seriani_Exploring%20the%20pedestrian%20level%20of%20interaction.pdf

**Sources I could not reach or read:**
- arXiv PDFs (2011.04322, 2006.06822) came back as binary with no local PDF-to-text tool, so only the abstracts were used. Exact pocket-loss dB values from Leith & Farrell are therefore summarised as "~5–15 dB" from general literature, not quoted.
- No published entry-queue times, main-stage audience capacity or measured cell-network performance were found for Beach, Please!.
