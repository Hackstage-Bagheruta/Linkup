# RANGING-SOURCES — what phones can actually measure, per pair

**Task:** `b283b88c` (research + spec only; no app code, no removal, nothing ported).
**Question it answers:** the human lead's challenge (relayed by the supervisor) — UWB, Wi-Fi RTT and fusion exist
and Apple ships them for device-to-device and item finding, so what can *we* honestly draw, per hardware pair,
in an offline festival?

---

## 0. Summary — read this table and stop

| Pair | Best distance source | Best direction source | Truthful arrow, offline? | What we may draw |
| --- | --- | --- | --- | --- |
| **iPhone ↔ iPhone** (both U1/U2) | UWB peer ranging: sub-metre LOS, no vendor-published number (§2.3) | UWB `direction` / `horizontalAngle` — **nil** when out of antenna FOV or obstructed | **YES**, LOS, when a direction sample exists | arrow + distance + "precision ±u m"; degrade to "look around" when direction is nil |
| **Android ↔ Android** (UWB, angle-capable) | UWB 10–30 cm LOS | azimuth/elevation **only where `UwbRangingCapabilities` supports them** — most Android phones do not | **YES** on capable pairs only | arrow + distance; else distance + "no direction" |
| **Android ↔ Android** (no UWB, both API 36+) | BLE Channel Sounding: σ ≈ 0.15 m (vendor-claimed) | none | **NO** | distance label only, never an arrow |
| **Android ↔ Android** (Wi-Fi Aware, API 29+) | NAN-RTT peer ranging ~1–2 m (vendor-claimed), **no infrastructure** | via a **walk** (§3.4): ~90°, legs ≥4–5 m | **YES, after a walk** — never from a straight line (mirror-ambiguous, §3.4a) | distance + "walk to get a direction"; refuse when the geometry is ambiguous |
| **Any pair, outdoors** | GPS: 5–30 m, the device's own `u` | GPS geometry when `d > 2u` [R] | **YES** when `d > 2u` and `u` small | arrow with bearing σ = `atan(u/d)`; fades to "no direction" as `d` shrinks |
| **Any pair, indoors, no UWB** | BLE RSSI **upper bound** only (§4) | none | **NO — never** | "close by" / warmer-colder / Turn 360°; no distance number under 5 m, no arrow |
| **iPhone ↔ Android** | BLE RSSI bound indoors; GPS outdoors | GPS geometry only (outdoors) | **NO offline**; outdoors only via GPS geometry | see §6; this is the pair that must not get an arrow |

**The single number to remember:** in our own CAL-2 crowd model, **6 dB of shadowing multiplies the distance
estimate by ×1.67** (and CAL-2's own σ = 5 dB ⇒ ×1.53 per standard deviation). RSSI therefore cannot be a
distance measurement; it is a bound. Reproduced from `core/signal/cal2_rssi.mjs` — §4, §8.

### 0.1 Rulings — alex-claude (supervisor), pending human lead review

Provenance matters here: these answers came from the supervisor while the human lead's UWB park is in
force. They are recorded so the document states a default instead of asking an open question, but they are
**not** the lead's decision and any of them may be reversed at review.

| Question | Ruling | Consequence for the product |
| --- | --- | --- |
| Cross-platform arrow | **"No cross-platform arrow offline" is the DEFAULT.** The tier-2 iOS↔Android UWB experiment (§2.4) is **parked, not scheduled**: half a day, one iPhone + one UWB Android phone, and it is the single experiment that would change the verdict. | Nothing is planned around it. If it is ever run and goes green, it unlocks a *decision about MFi risk*, not an engineering ticket. |
| Wi-Fi RTT — **corrected** | **AP-based RTT leaves** the product conversation (a venue deploying surveyed 802.11mc APs is a customer buying our feature). **Device-to-device RTT stays**: Wi-Fi Aware/NAN peer ranging (`setRangingEnabled(true)`, `addWifiAwarePeer`, API 29+) is a peer distance with no infrastructure, and on the Android population without UWB it is the realistic fallback. | §3.1 is the split; §3.1b/§3.3 keep the AP dead end on record. The first ruling was too broad and this row is the correction. |
| Distance → bearing | **Allowed for R&D as a measured bearing, not an inference.** Ranges taken while walking, with a heading reference, pass F2 because the direction is measured. Requires a turn (~90°, legs ≥4–5 m); a straight line is mirror-ambiguous and must never produce an arrow. | §3.4 has the recipe, the numbers and the refusal rules (`insufficient_motion`, `ambiguous_geometry`). Android↔Android only — iOS exposes no RTT ranging (§3.2), so iPhone↔Android keeps the bound. |
| Android ↔ Android without AoA | **Ships the DISTANCE, never the arrow.** 10–30 cm UWB is a measurement, so showing it is honest; a bearing without AoA is the invention this whole thread exists to prevent. | Same rule as F2, applied to a better sensor. Already shipped: FIND-COMPASS shows `look_around` plus a distance/precision label. |
| iPhone ↔ Android indoors | **Accepted and stated in the UI.** There is no arrow with today's public APIs, and the app says so rather than degrading quietly. | The shipped strings, quoted exactly: `"Close by, no direction"` (list row, `r6ListLabel` in `core/radar/radar.mjs:714`) and `"Look around — direction unknown, follow the warmth"` (`android/.../MainActivity.kt:2054`). Already shipped, not a TODO. |

The rule underneath all of them: **a source may only be used for the quantity it actually measures.** UWB measures
distance honestly and a bearing only where the hardware reports angles; GPS measures position; RSSI bounds
distance; none of them measure a direction by inference.

---

## 1. Method, confidence tiers, and what I could not verify

Every claim below carries one of these markers:

| Marker | Meaning |
| --- | --- |
| **[R]** | **Reproduced locally** by running this repo's code on this host. Command and output in §8. Trust this most. |
| **[D]** | **Vendor documentation**, cited with URL. Read via search-engine synthesis, **not** by opening the page: this host has no browser or network fetch for me. Wording may differ from the source; the URL is the thing to check. |
| **[T3]** | Third-party (blog, repo, consortium paper). Directional evidence only. |
| **[U]** | **Unverified** — plausible, appears in secondary sources, no primary documentation I could point at. Do not build on it. |

What I could not run, and therefore do not assert: **no Xcode, no Android SDK, no iPhone, no Pixel, no UWB
hardware, no FTM access point** on this host. Every accuracy figure attributed to a vendor is *their* claim,
not my measurement. There is no measurement in this document — only one model reproduced from our own code and
arithmetic I recomputed.

Prior art this builds on (and in one place corrects): `docs/research/uwb-android.md` (`5c4cc215`),
`docs/research/uwb-apple-cross-platform.md` (`77c13d02`), `docs/research/uwb-localization.md` (`ca95ed54`).
They disagree with each other about Android↔iPhone interop; §2.4 resolves it and says which sentence was too
strong and which was too weak.

---

## 2. UWB

### 2.1 iOS — `NearbyInteraction`

| API | Since | What it gives |
| --- | --- | --- |
| `NISession`, `NIDiscoveryToken` | iOS 14 | a ranging session; the token is opaque, per-session, and must be exchanged **out of band** (BLE, Multipeer, network) before `session.run(_:)` [D] |
| `NINearbyPeerConfiguration` | iOS 14 | **Apple-device-to-Apple-device** ranging only — it consumes another Apple device's `NIDiscoveryToken` [D] |
| `NINearbyAccessoryConfiguration` | iOS 15 | iPhone ↔ third-party UWB **accessory**, per Apple's Nearby Interaction Accessory Protocol (MFi-licensed) [D] |
| `NINearbyObject.distance` | iOS 14 | metres, `Float?` — **nil** when unavailable [D] |
| `NINearbyObject.direction` | iOS 14 (3-axis vector), `horizontalAngle` iOS 16+ | unit vector in device frame; **nil when the peer is outside the UWB antenna FOV or obstructed** [D] |
| `NIDeviceCapability` | iOS 16/17 | `supportsPreciseDistanceMeasurement`, `supportsDirectionMeasurement`, `supportsExtendedDistanceMeasurement` — the flags a port must branch on rather than a model list [D] |

Hardware: U1 from iPhone 11 (distance + direction, narrow rear FOV unless camera assistance is on), U2 from
iPhone 15 (extended range, both ends required), and **no UWB** at all on iPhone SE (2nd/3rd gen) and iPhone
16e — where `supportsPreciseDistanceMeasurement == false` and any design must degrade to §4/§3 immediately.
Model list and range figures as recorded in `uwb-apple-cross-platform.md` §2.2 [T3, dated — re-verify].

Answer to "distance only or both": **both, but direction is conditional**. `distance` is the reliable half;
`direction`/`horizontalAngle` are `nil` outside the antenna cone, which in a crowd is most of the time. A port
that treats `direction != nil` as guaranteed will draw a jumpy arrow; a port that requires a *fresh non-nil*
direction and otherwise says "look around" is honest.

Practical limits worth planning around (from `77c13d02` §2.3, [D] Apple WWDC22): peer sessions are
foreground-only by default and are suspended on backgrounding; background ranging needs a Live Activity
(iOS 18.4+). A festival app that ranges only while the Find screen is open is within the documented envelope.

### 2.2 Android — `androidx.core.uwb`, then `android.ranging`

| Layer | Since | What it gives |
| --- | --- | --- |
| `androidx.core.uwb` (Jetpack, FiRa-aligned) | API 31 (Android 12) | UWB ranging sessions; `RangingCapabilities.isAzimuthalAngleSupported()` / elevation equivalents gate whether angles exist at all [D] |
| `android.ranging` (`RangingManager`) | API 35/36 (Android 15/16) | one module for **UWB + Wi-Fi NAN-RTT + BLE Channel Sounding + BLE RSSI**, `RangingData` carries distance and, where supported, angles; `android.permission.RANGING` [D] |
| `android.ranging.ble.cs` | API 36 (Android 16) | **BLE Channel Sounding** (Bluetooth 6.0): distance, σ ≈ 15 cm vendor-claimed, **both devices API 36+** [D] |
| `android.ranging.wifi.rtt` | API 35/36 | the unified wrapper over `WifiRttManager` + NAN-RTT (§3) [D] |

Device support for UWB is a **flagship subset**, not a given: Pixel 6 Pro and later Pro models, Pixel Fold,
Pixel Tablet; Galaxy Note20/S21/Z Fold 2 and later. That is a documentation summary of an
`android.hardware.uwb` feature check [D] — so the runtime gate is
`PackageManager.hasSystemFeature("android.hardware.uwb")` **plus** a capability query, never a model allowlist.

The angle question is the same as on iOS but worse: **most Android phones have no AoA hardware**, so UWB gets
you an excellent *distance* and no bearing (`uwb-android.md`, [D] Android UWB guide). Distance-only UWB is not
a direction — see the F2 rule in §5.4. This is the single most important asymmetry for our UI: an Android pair
with UWB may know "3.2 m away" and still not know which way.

### 2.3 Accuracy, LOS vs NLOS — what is actually documented

No vendor publishes a number I can cite *as a measured accuracy*: Apple's docs describe the API and the
capabilities, not a metre figure, and Android's guide gives capability flags, not an error bound. The commonly
quoted 10–30 cm for UWB ranging is an industry/chipset claim [U][T3], and it holds **only LOS**. In a festival
crowd the honest statement is:

- **LOS, both devices antenna-facing:** decimetre-class distance; direction good enough to point an arrow.
- **NLOS / body-blocked / dense multipath:** distance degrades and *direction goes to `nil`* rather than going
  wrong — which is the good failure mode, and the one our UI should mirror. Do not substitute a stale direction.
- Treat every vendor figure as a **prior to be measured on real devices in the Sala Halo-like environment**, and
  until then draw "precision ±u m" from what the API reports, not from marketing.

### 2.4 The interop question — answered, with the contradiction named

**Question:** can an iOS `NISession` range to an Android FiRa session in-app today?
**Your expectation:** no vendor-neutral cross-platform path exists.

**Verdict, in three tiers — do not collapse them:**

1. **Symmetric phone-to-phone (both phones act as "peers"): NOT possible.** Apple's
   `NINearbyPeerConfiguration` accepts only Apple-generated `NIDiscoveryToken` blobs; Apple documents no wire
   format for them; Android cannot mint or parse one; Android's `androidx.core.uwb` / `android.ranging` expose
   FiRa parameters, not Apple tokens. Shared 802.15.4z PHY grants nothing at the application layer.
   [D] `developer.apple.com/documentation/nearbyinteraction`; [T3] `arxiv.org/html/2202.02190v2` (UWB
   standards: IEEE / FiRa / Apple interoperability analysis). **Your expectation is correct here, and it is the
   case a festival product needs.**
2. **Asymmetric accessory-mode bridge (iPhone configured as the accessory endpoint, Android matching Apple's
   NI-AP parameters over raw OOB): documented on ONE side only, unverified, MFi-gated.** Android's ranging
   guide states that ranging with an iOS device requires a custom OOB implementation whose parameters match
   Apple's Nearby Interaction Accessory Protocol — `UwbRangingParams.CONFIG_UNICAST_DS_TWR`, a session-key
   blob carrying Vendor ID + static STS IV, plus matching channel and preamble index [D]
   `developer.android.com/develop/connectivity/ranging`; AOSP formalises the OOB payloads in
   `source.android.com/docs/core/connect/ranging-oob-spec-v3` (v3, Android 17) [D]. On the Apple side the
   matching API is `NINearbyAccessoryConfiguration`, which is documented **for accessories**, requires the
   MFi-licensed protocol specification, and is **not** documented for a phone-to-phone use [D]
   `apple.com/videos/play/wwdc2021/10165/`. So: Google documents how an Android phone can *talk to* an iPhone
   in accessory mode; Apple does not document an iPhone ranging with another phone in that mode; and the
   protocol specification is behind MFi. **Plausible, one-sidedly documented, not a dependency.**
3. **Accessory hardware with dual profiles (NI-AP + FiRa on one chip): documented, out of scope** — it needs a
   tag/bridge per pair, which is a different product [D] `apple.com/nearby-interaction/`.

**Adjudicating the prior docs.** `uwb-android.md` §7 says Android↔iPhone is "**Zero supported direct UWB path**
… DO NOT RELY ON THIS". `uwb-localization.md` §compat says the NI-accessory-compatible mode is "**Documented as
supported by Android Ranging API 36+ with custom OOB** … Google publishes sample apps for both ends".

Both are partially right and each overstates once:
- `uwb-android.md` **overstates the reason**: it argues Android "does not expose all low-level NI-AP fields",
  but Android's own guide documents exactly the fields needed (config ID, session key info, channel, preamble).
  Its *conclusion* ("do not rely on it") is right; its *premise* is out of date.
- `uwb-localization.md` **overstates the status**: "documented as supported" is true of Google's side and false
  of Apple's, and "Google publishes sample apps for both ends" is not something I could confirm from a primary
  page — the "both ends" samples I can find are third-party (e.g. `github.com/Cap-go/capacitor-uwb` [T3]), not
  Google's.

**What would settle it — PARKED (§0.1).** One experiment, half a day, two devices: an iPhone plus an Android
phone that both advertise UWB, implementing the documented Android raw-OOB parameter match against
`NINearbyAccessoryConfiguration`, to see whether iOS completes a session with a *phone* as the accessory
endpoint. It is not scheduled; the default is "no cross-platform arrow offline". Until that experiment is green,
treat tier 2 as unproven — and note that even if it works it is asymmetric, MFi-adjacent, and one iOS point
release from breaking. **Do not put an arrow on it.**

---

## 3. Wi-Fi RTT (802.11mc FTM) and Wi-Fi Aware (NAN)

### 3.1 Android — two different things share the letters "RTT", and only one of them is ours

The supervisor's first ruling ("Wi-Fi RTT leaves the product conversation") was **too broad**, and this is the
correction: what leaves is **AP-based** RTT. **Device-to-device** RTT stays, because it needs no infrastructure.

| | **Peer-to-peer (Wi-Fi Aware / NAN)** — IN | **AP-based (802.11mc FTM)** — OUT |
| --- | --- | --- |
| API | `WifiAwareManager` discovery → `RangingRequest.Builder.addWifiAwarePeer(PeerHandle)` (or by `MacAddress`) → `WifiRttManager.startRanging()`; the publisher must call `PublishConfig.Builder.setRangingEnabled(true)` | `RangingRequest.Builder.addAccessPoint(...)` → `WifiRttManager.startRanging()` |
| Level | **API 29 (Android 10)** for Aware-peer ranging; Wi-Fi Aware itself is API 26 | API 28 (Android 9) |
| Ranges to | **another phone** | **an AP that implements the FTM responder** |
| Infrastructure | **none** — no AP, no internet, no survey | 3+ surveyed FTM APs, a local controller (§3.3) |
| Answers | "how far is my friend" | "where am I, given a surveyed venue" |
| Status | **in scope**: the realistic non-UWB fallback on Android, and the input to §3.4 | **dead end** (§3.1b, §3.3) |
| Unified wrapper | `android.ranging.wifi.rtt` + `RttRangingCapabilities` (API 35/36) [D] | same |

Sources [D]: `developer.android.com/develop/connectivity/wifi/wifi-rtt`,
`developer.android.com/reference/android/net/wifi/aware/PublishConfig.Builder#setRangingEnabled(boolean)`,
`developer.android.com/reference/android/net/wifi/rtt/RangingRequest.Builder#addWifiAwarePeer(android.net.wifi.aware.PeerHandle)`,
`developer.android.com/reference/android/ranging/wifi/rtt/package-summary`. One caution: the widely repeated
"peer ranging from API 28" is imprecise — the Aware-peer entry points (`setRangingEnabled`,
`addWifiAwarePeer`) are **API 29**, so re-read the `@RequiresApi` before a port relies on 28.

Why peer RTT matters more than its accuracy suggests: on the large Android population with **no UWB**, it is the
only metre-class *distance* that needs nothing deployed. On its own it is still distance-only — no bearing —
which is what §3.4 is about. And it is **Android↔Android only**: iOS exposes no RTT ranging (§3.2).

### 3.1b AP-based RTT — a documented dead end

Kept as the evidence for the ruling, not as a plan. The one-line reason it is out: it asks a customer to buy
infrastructure in order to receive our feature. §3.3 is what that infrastructure would be.

### 3.2 iOS — nothing for ranging

iOS exposes no 802.11mc/FTM/RTT ranging to third-party apps. Apple's own Wi-Fi API overview (TN3111) documents
the Wi-Fi surface apps do get, and ranging is not in it [D]
`developer.apple.com/documentation/technotes/tn3111-ios-wifi-api-overview`. iOS 26 adds **Wi-Fi Aware** (NAN):
discovery, secure pairing, and a peer-to-peer **data path** with an entitlement
(`com.apple.developer.wifi-aware`), on iPhone 12 and later [D] `developer.apple.com/documentation/WiFiAware`,
`developer.apple.com/videos/play/wwdc2025/228/`. What it documents is discovery and transport; **no ranging API
is documented**, so an iPhone still cannot measure a distance over Wi-Fi. Treat "iOS 26 Wi-Fi Aware gives us
RTT" as false until a ranging API appears in the docs.

Note the asymmetry this creates: iOS and Android can now *find each other* over NAN, but only Android can
*measure* over it. Transport is not ranging.

### 3.3 What an offline festival deployment would need on the AP side — a documented dead end

**Ruled out of the product conversation (§0.1).** The list below is the evidence for that ruling, not a plan: it
is what a venue would have to buy and operate before AP-based RTT existed for us at all.

If AP-based RTT were on the table, it is infrastructure, and infrastructure at a festival means:

1. **FTM-responder capable APs** — 802.11mc (11az preferable) with the responder implemented in firmware, on
   both bands if you want 5 GHz accuracy [D].
2. **At least three APs in view of any point you want to locate in 2D**, with surveyed positions (a local site
   survey, uploaded to the app or baked into the build). Two APs give a hyperbola, not a point.
3. **A local controller with no cloud dependency** — the whole deployment must work with the internet down,
   which is the festival normal. That also means no vendor SaaS positioning service in the loop.
4. **AP-side identity only.** RTT ranges to an AP's BSSID; the phone's MAC randomization does not have to be
   defeated, which is the one privacy advantage of this source over UWB/tracking-based systems.
5. **Capacity**: NAN/FTM traffic is small, but the APs are also carrying the crowd's Wi-Fi. Budget ranging as a
   low-rate background service, not a 10 Hz stream.

Realistically: this is a venue-provided capability, not an app feature. It is worth stating in the capability
matrix because it is the only way an *iPhone* can get a metre-class indoor distance — and it needs the venue to
have built it.

### 3.4 Turning distance into bearing — motion triangulation and multi-peer multilateration

**A range is not a bearing, but a sequence of ranges taken while moving is.** Distance-over-time plus a measured
heading is a *measured* direction, not an RSSI inference, so it passes the F2 rule rather than dodging it. Three
conditions decide whether it works, and two of them are geometry.

**(a) A straight walk does not determine a bearing — it is mirror-ambiguous.** Ranges to a fixed point taken
along one line fit the true position *and its reflection about that line* equally well. Proven, not asserted: on
the crew's own sample generator with **zero** ranging noise, the fit reaches (2.000, 4.000) from a `+x` start and
(−2.000, 4.000) from a `−x` start — **both with zero residual** [R]. The ambiguity is geometric, so no amount of
averaging or walk length removes it. With noise, the mirror basin is reachable and self-consistent:

| 5 m straight walk, peer 8 m away at 45° | median bearing error | p95 | mirror solution chosen |
| --- | --- | --- | --- |
| σ_r 0.5 m | 1.6° | 44.4° | **31 % of trials** |
| σ_r 1 m | 3.6° | 45.4° | **26 %** |
| σ_r 2 m | 35.9° | 47.3° | **26 %** |

A quarter to a third of the time, a straight walk points you at the mirror image, confidently.

**The crew's simulator has this blind spot, and its own geometry proves it.** `tools/ranging/motion_bearing_sim.mjs`
(branch `feat/rtt-motion-bearing-sim`, task `25b91a96`) initialises the solver at `first.px + 0.25 * first.d`
— always the same side of the walk line — so its reported numbers are *conditional on being handed the right
side*. Its own test "zero noise: the fit is exact" passes identically on the mirror image, which is why it cannot
catch this. Solving the same samples from both sides (400 trials per cell) shows the two basins are both real and
the choice decides the answer: 4 m walk at σ_r 0.5 m gives 7.8° from the true side and **167°** from the mirrored
start. Fix is one of two things, and the second is the one this document recommends: **either** report the
ambiguity (multi-start from both sides of the claim, and refuse when both fit) **or** require the turn below.

**Both fixes are now in the simulator** (`feat/rtt-motion-bearing-sim` `39d7fbb`, 7/7): it starts from both sides
of the walk line and raises `ambiguous_geometry` when the two basins fit equally well, so a straight walk refuses
instead of returning whichever basin its old start point favoured. The L-shaped numbers in (b) below are unaffected
— a turn already breaks the mirror — and the straight-walk table above stands as the reason the refusal exists.
The remaining gap is hardware, not method: `25b91a96` still owes the measured numbers.

**(b) A turn breaks the mirror. An L-shaped walk is the minimum honest recipe.** Two legs at ~90°, 2° heading
noise, peer 8 m away, median / p95 bearing error [R]:

| σ_r | legs 1 m | legs 2 m | legs 3 m | legs 5 m | legs 10 m |
| --- | --- | --- | --- | --- | --- |
| 0.5 m | 20.9° / 52.4° | 16.7° / 43.4° | 4.1° / 11.7° | **0.4° / 1.1°** | 0.1° / 0.2° |
| 1 m | 33.8° / 83.4° | 32.7° / 71.0° | 8.0° / 25.5° | **0.9° / 2.2°** | 0.1° / 0.4° |
| 2 m | 36.8° / 121.9° | 49.0° / 105.4° | 17.9° / 87.3° | **1.7° / 4.4°** | 0.3° / 0.8° |

**Two legs of ~5 m at a right angle** is the recipe. For cross-checking against the crew's straight-line numbers
(5 m walk at σ_r 1 m → median 10.3°, p90 24.7°, 83 % within ±20°), the same walk bent into an L is an order of
magnitude better *and* stops being able to point you backwards. The analytic single-pair bound
`σ_bearing ≈ √2·σ_r / b` (16° at σ_r 1 m, b 5 m) is the pessimistic bracket: a leg gives ~7 samples that average
down, so use the analytic form for the trend and the simulation for the prediction.

**(c) Multi-peer: three phones, three pairwise ranges, one relative triangle.** Wi-Fi NAN-RTT gives every pair a
range, so three Android phones can place each other relative to the finder. Equilateral triangle, σ_r per range,
handedness taken from the compass, bearing error to the third phone [R]:

| side | σ_r 0.3 m | σ_r 1 m | σ_r 2 m |
| --- | --- | --- | --- |
| 3 m | 5.6° / 16.6° | 21.7° / 180° (12.2 % of trials: circles failed) | 93.2° / 180° (49.2 % failed) |
| 4 m | 4.2° / 12.2° | 15.0° / 63° (3.2 % failed) | 39.3° / 180° (35.2 % failed) |
| 10 m | **1.6° / 4.8°** | 5.6° / 16.6° | 11.7° / 38.5° (0.5 % failed) |

The "circles failed" column is the useful part: when three ranges cannot be the sides of any triangle, the correct
output is **a refusal** — "can't resolve, move apart" — not a drawn triangle. A usable triangle needs a baseline
of roughly **5× the ranging σ**; below that it is a guess with a drawing attached. And the reflection is inherent
here too: three pairwise ranges fix the triangle only up to a mirror, so handedness must come from the compass or
GPS/North, exactly as in (a).

**The three honesty conditions, stated once:**

1. **Non-straight motion is mandatory** (a ~90° turn; more legs are better). Straight-line motion is
   mirror-ambiguous and must never produce an arrow.
2. **Legs of ≥ 4–5 m**, walked deliberately and visibly — this is Turn-360°'s cousin: the user is told to walk,
   and told why.
3. **The reflection must be resolved by a measured heading/handedness reference** (compass, or GPS/North for the
   triangle). Without one there is no basis to pick a side — the same class of rule as F2.

**How this fails in the field, and what to do:** a crowd blocks bodies, so ranges arrive in bursts with dropouts;
a user who stops mid-sequence leaves the fit under-determined; a user who walks straight gets the mirror. Every
one of those has the same correct answer — refuse and ask for another walk — so the state machine needs
`insufficient_motion` and `ambiguous_geometry` as first-class outcomes next to FIND-COMPASS's `look_around`.

**This whole path is Android↔Android only.** iOS exposes no RTT ranging to apps (§3.2), so there is no iPhone-side
walk to triangulate: iPhone ↔ iPhone uses UWB or GPS, and iPhone ↔ Android keeps the RSSI bound indoors. Nothing
here changes the iPhone↔Android row of the matrix.

**Where this lands in the matrix, with the other 2026 additions.** Android 16's `android.ranging` unification
plus BLE Channel Sounding (`android.ranging.ble.cs`, σ ≈ 0.15 m, both devices API 36+, no iOS equivalent) means an
Android pair can go from "RSSI bound" to **centimetres without UWB**; §3.4 is what can then turn those ranges
into a bearing **using nothing those phones do not already have** — a walk and a compass. That combination is the
only cheap path in this document to an honest arrow on a non-UWB Android phone, and it is why the matrix's "no"
is defensible rather than lazy.

**Measurement before belief.** Every number above is a simulation with a Gaussian range error, not a device — mine
for (a)–(c), the crew's for the straight-line cross-check. `25b91a96` (ANDROID-RTT-PEER) exists to measure the
three things that would break them: NAN-RTT distance accuracy at 1/3/8 m on real hardware, availability on our
actual devices, and the motion-triangulation bearing error with the walk length it needs. Until then this is a
well-conditioned hypothesis with a recipe and a refusal rule, not a shipped capability.

---

## 4. BLE — what RSSI can and cannot tell you, with our own numbers

### 4.1 Reproduced from `core/signal/cal2_rssi.mjs` [R]

CAL-2 is a continuous two-slope log-distance model: `n = 2.0` up to a 1.0 m breakpoint, `n = 2.7` beyond it,
`tx = −60 dBm` (iOS peer) / `−56 dBm` (Android peer), and measurement noise `R = 25 dB²` (σ = 5 dB, "body-shadowed
2.4 GHz BLE").

| RSSI (dBm) | d, iOS tx −60 | d, Android tx −56 | distance multiplier per 6 dB |
| --- | --- | --- | --- |
| −55 | 0.56 m | 0.89 m | ×1.995 (short band) |
| −65 | 1.53 m | 2.15 m | ×1.719 (crossing the breakpoint) |
| −75 | 3.59 m | 5.05 m | **×1.668** |
| −85 | 8.43 m | 11.86 m | ×1.668 |
| −95 | 19.78 m | 27.83 m | ×1.668 |

**The number that matters: ×1.668 per 6 dB in the crowd band** (`10^(6/(10·2.7))`). Equivalently:

| Shadowing | × distance |
| --- | --- |
| 1 dB | ×1.089 |
| 3 dB | ×1.292 |
| 5 dB = CAL-2's own 1σ | ×1.532 |
| **6 dB** | **×1.668** |
| 10 dB ≈ 2σ | ×2.346 |

So one standard deviation of *our own declared* measurement noise moves a 3.6 m estimate to 5.5 m, and 6 dB of
body shadowing moves it to 6.0 m. Any UI that prints "3.6 m" from that is lying about precision it does not
have. This is why F1 exists.

### 4.2 The F1 rule, restated with the real values [R]

`rssiUpperBoundM(r) = 10^((tx − r + margin)/(10·nMin))` with `tx = −59`, `nMin = 1.6`, `margin = 6 dB`:

| RSSI | Upper bound on distance |
| --- | --- |
| −55 dBm | 1.3 m |
| −65 dBm | 5.6 m |
| **−75 dBm** | **23.7 m** |
| **−85 dBm** | **100.0 m** |
| −90 dBm | 205.4 m |

**RSSI is an upper bound, never a measurement.** A strong signal proves the peer is *close*; a weak signal
proves nothing at all (23.7 m at −75 dBm, 100 m at −85 dBm — both entirely consistent with two people standing
3 m apart in a crowd). Note also the deliberate gap between the two models: at −75 dBm CAL-2's point estimate
is **3.59 m** while the F1 bound is **23.7 m**, a factor of 6.6. The point estimate is a *label* ("close by"
under 5 m per F3, never a number); the bound is the *test* used to contradict a GPS fix. Confusing the two is
how "25 m" ended up printed next to a dot inside the 8 m ring.

### 4.3 BLE direction finding (AoA/AoD) — not reachable from a phone

Bluetooth 5.1+ defines AoA/AoD via Constant Tone Extension and IQ sampling. It requires a **multi-antenna array
and IQ access** on one end, and neither iOS nor Android exposes antenna-array control or raw IQ samples to
third-party apps [D] `bluetooth.com/learn-about-bluetooth/feature-enhancements/direction-finding/`,
`bluetooth.com/wp-content/uploads/Files/developer/RDF_Technical_Overview.pdf`. Deployments that use it put the
array on **fixed locators or tags**, not on phones.

Verdict: **no phone-to-phone BLE bearing, now or on the announced roadmap.** Any design that "uses BLE direction
finding from the phone" is either using fixed infrastructure or inventing an angle. Our Turn 360° capture
(rotate and watch RSSI) is the honest substitute: it measures a *gradient the user's own motion produces*, and
it must say so.

### 4.4 BLE Channel Sounding (Android 16) — the one genuinely new thing

`android.ranging.ble.cs` (API 36, Bluetooth 6.0) measures distance with phase-based ranging and/or RTT across
channels: **σ ≈ 15 cm vendor-claimed**, both devices on API 36+, demonstrated publicly on a Pixel 10 with Nordic
tooling [D] `developer.android.com/reference/android/ranging/ble/cs/package-summary`, [T3]
`devzone.nordicsemi.com/…/evaluating-bluetooth-channel-sounding-…-google-pixel-10`. It is **distance only** —
no bearing — and **iOS has no equivalent public API**.

Effect on the matrix: an Android↔Android pair without UWB moves from "RSSI bound only" to "centimetre-class
distance, still no direction". That is a real improvement to the *label* and no improvement at all to the
*arrow*.

---

## 5. Fusion — a source hierarchy with declared uncertainty

### 5.1 Hierarchy and declared σ

| Source | Gives | σ to declare (metres) | Status |
| --- | --- | --- | --- |
| **UWB** (NI / FiRa), LOS | distance (+ direction where available) | 0.1–0.3 | vendor/industry [U]; must be measured |
| **BLE Channel Sounding** (Android 16+) | distance | 0.15 | vendor-claimed [D] |
| **Wi-Fi NAN-RTT** (Android) | distance | 1–2 | vendor-claimed [D] |
| **Wi-Fi FTM to surveyed APs** | own position | 1–3 | vendor-claimed [D], + survey error |
| **GPS** (outdoors) | position + bearing | device-reported `u`, typically 5–30 | measured by the OS; honest because it is reported |
| **BLE RSSI** | **upper bound only** | n/a — interval, not Gaussian | our model [R]; §4 |
| **PDR** (walk track) | displacement | ~10 % of distance travelled, growing | [T3] literature; our walk spec's own aperture rule |
| **Compass heading** | heading | `headingAccuracyDeg`, 0–45° usable | OS-reported [R] F2 |

The ordering **UWB > RTT > GPS > RSSI bound > PDR** is not a preference; it follows from the σ column. RSSI
sits below GPS only as a *bound* (it may contradict a GPS fix, per F1) and never enters the average as a
measurement; PDR sits last because its error grows without bound while its short-term *change* is good.

### 5.2 Weighting: inverse variance, and why that is enough

For independent Gaussian sources, `w_i = 1/σ_i²` and the fused σ is `1/σ² = Σ 1/σ_i²`. Reproduced [R]:

| σ | weight `1/σ²` | relative to an 8 m GPS |
| --- | --- | --- |
| 0.1 m | 100 | ×6400 |
| 0.3 m (UWB) | 11.11 | **×711** |
| 1 m | 1.0 | ×64 |
| 2 m (NAN-RTT) | 0.25 | ×16 |
| 5 m | 0.04 | ×2.6 |
| 8 m (GPS) | 0.0156 | ×1 |
| 15 m | 0.0044 | ×0.3 |
| 30 m (bad GPS) | 0.0011 | ×0.1 |

Combined σ for a pair of independent sources: UWB 0.3 + GPS 8 → **0.3 m**; UWB 0.3 + NAN 2 → **0.297 m**;
NAN 1 + FTM 2 → **0.89 m**; GPS 2 + GPS 8 → 1.94 m; RSSI-as-if-5 + GPS 8 → 4.24 m.

Three rules make this safe in practice:

1. **Only Gaussian sources get a weight.** RSSI contributes *no* term to the average; it is applied as a
   one-sided test (`d_gps > rssiUpperBoundM(rssi)` ⇒ the GPS is contradicted, F1) with hysteresis.
2. **Staleness inflates σ, it does not freeze it.** `σ_eff² = σ² + (v_max · age)²` — a 5 s old UWB sample with
   walking speed 1.4 m/s is a ≥7 m source. This is why "hold the last angle" is banned.
3. **Disagreement must be visible, not averaged away.** If two sources differ by more than `3·√(σ₁²+σ₂²)`, show
   the coarser one and say "approximate" — never silently produce a confident midpoint (that is what produced
   the "two friends drawn 100 m apart" field bug).

A small EKF (state `[x, y, vx, vy]`, process noise from walking speed, measurement Jacobian per source) is the
right tool **only** once PDR is fused continuously; for the current single-shot "where is my friend" UI, the
inverse-variance combination plus the F1/F2 gates is simpler, testable, and has no tuning to hide behind.

### 5.3 What the arrow may be drawn from

A bearing exists in exactly two cases:

1. **A measured direction** — UWB `direction`/`horizontalAngle` (iOS) or UWB azimuth/elevation where the
   hardware supports it (Android), fresh, not stale.
2. **GPS geometry that resolves it** — both positions known, `d > 2u`, both accuracies ≤ 20 m, compass heading
   accuracy within 0–45° (LOC-FUSE §9 F2) [R]:

| d | u | `d > 2u` | bearing σ = `atan(u/d)` |
| --- | --- | --- | --- |
| 10 m | 5 m | fail | 26.6° |
| 30 m | 10 m | **pass** | **18.4°** |
| 40 m | 20 m | fail | 26.6° |
| 100 m | 10 m | pass | 5.7° |
| 200 m | 10 m | pass | 2.9° |

**Never from RSSI**, and never inferred from motion: an inferred bearing is exactly the "made-up arrow" the
FIND-COMPASS decision removed. Distance-only UWB is not a bearing — it is the best distance in the world and
still no arrow. Warmer/colder and Turn 360° are the honest answer there, and they must be labelled as trends
rather than directions.

---

## 6. Capability matrix, and the pairs that can never have a truthful arrow

| Pair | Distance | Direction | Arrow offline | The honest UI |
| --- | --- | --- | --- | --- |
| iPhone ↔ iPhone (U1/U2, LOS) | UWB, sub-metre | UWB direction when in FOV | **yes** | arrow + "±u m"; "look around" whenever direction is nil |
| iPhone ↔ iPhone (either without UWB: SE, 16e) | BLE bound / GPS | GPS only | no (indoor) | list label + warmth; no arrow, no metre number under 5 m |
| Android ↔ Android (UWB with angles) | UWB 10–30 cm | azimuth/elevation | **yes** | arrow + precision |
| Android ↔ Android (UWB, distance only — most phones) | UWB 10–30 cm | ✗ | **no** | "3.2 m away", no direction, warmth/Turn 360 |
| Android ↔ Android (no UWB, API 36 both) | BLE CS σ≈0.15 m | ✗ | **no** | metre-class label, no direction |
| Android ↔ Android (Wi-Fi Aware, API 29+) | NAN-RTT 1–2 m | **via a walk** (§3.4): needs a ~90° turn, legs ≥4–5 m | **yes, after the walk**; never from a straight line | distance + "walk to get a direction"; refuse on ambiguous geometry |
| Any pair outdoors | GPS 5–30 m | GPS when `d > 2u` | **yes**, geometry-dependent | arrow + bearing uncertainty; hides as `d` shrinks |
| Any pair indoors, no UWB, no venue APs | **BLE bound only** | ✗ | **NO — never** | "close by" / warmer-colder / Turn 360°, never a number the model cannot support |
| **iPhone ↔ Android** | BLE bound indoors; GPS outdoors | GPS only | **NO offline**; outdoors via GPS geometry | the pair that must never show an arrow indoors |

**Pairs that can never have a truthful arrow offline with today's public APIs:** iPhone ↔ Android (any
combination, indoors or out of GPS geometry), and any pair indoors without UWB — including two UWB phones whose
hardware reports no AoA, and including iPhone ↔ iPhone when direction is nil. In every one of those cases the
correct product answer is a distance bound plus a trend, not an arrow.

---

## 7. What would change these answers

| If this shipped | Effect |
| --- | --- |
| An iOS ranging API over Wi-Fi Aware (NAN-RTT) | iPhone ↔ Android and iPhone ↔ iPhone indoors gain metre-class **distance** without UWB — still no bearing, so §0.1's "distance, never the arrow" rule still governs |
| Apple documenting phone-to-phone NAN/`NINearbyAccessoryConfiguration` use, or a vendor-neutral UWB peer spec | the cross-platform arrow becomes possible; today it is not |
| BLE CS on iOS (`android.ranging.ble.cs` equivalent) | cross-platform centimetre distance; still no direction |
| Android AoA on mainstream phones (not just flagships) | the Android pair stops needing UWB hardware to get a bearing |
| An iPhone↔Android UWB accessory-mode field proof (§2.4 tier 2) | a *supported* asymmetric path — and a product decision about MFi risk, not an engineering one. **Parked (§0.1):** it is the only experiment on this list that is cheap enough to run and unpromising enough not to schedule |

---

## 8. Verification appendix — what was run, and what came out

All numbers marked [R] come from this host, node 22.23.4, on `research/ranging-sources` off `main` `0f641df`:

```
$ node -e '… cal2_rssi.mjs / radar.mjs …'          # the CAL-2 table and the F1 bounds in §4
-65 dBm -> 1.53 m (iOS tx -60) / 2.15 m (Android tx -56)
-75 dBm -> 3.59 m / 5.05 m ; -85 dBm -> 8.43 m / 11.86 m
per 6 dB: x1.668 (n=2.7) ; per 3 dB x1.292 ; per 5 dB (1 sigma) x1.532 ; per 10 dB x2.346
rssiUpperBoundM: -65 -> 5.6 m ; -75 -> 23.7 m ; -85 -> 100.0 m ; -90 -> 205.4 m

$ node -e '… inverse-variance weights, atan(u/d) bearing table …'
w(0.3 m) = 11.11 = 711x w(8 m);  combined 0.3 + 8 -> 0.30 m ; 1 + 2 -> 0.89 m
bearing sigma: (d 30, u 10) -> 18.4 deg (passes d > 2u) ; (10, 5) -> 26.6 deg (fails) ; (100, 10) -> 5.7 deg
```

**Simulation parameters (reproducible with any range-residual solver, no code shipped here).** For §3.4 the
estimator was Gauss-Newton on the range residuals `Σ(|p_i − T| − r_i)²`, multi-started from a grid/ring around the
first sample so that BOTH sides of the walk line are reachable; 2 000–5 000 trials per cell, seeded LCG
(`s = (1664525·s + 1013904223) mod 2³²`), Gaussian range noise, 0.7 m sampling steps, 2° heading noise where
stated. Straight-line case: peer at 45°/8 m. L-shaped case: leg 1 north, leg 2 east, both of length `L`. Triangle:
equilateral with pairwise ranges and the `+y` intersection branch (handedness from the compass). The crew's
straight-line numbers quoted for cross-check come from `tools/ranging/motion_bearing_sim.mjs`'s own default
geometry (peer at (2, 4) m).

Not run, and not claimed: any UWB, Wi-Fi RTT, BLE CS or GPS measurement. There is no device, no SDK and no
Xcode on this host; the vendor numbers in §2–§4.4 are citations, not observations.
