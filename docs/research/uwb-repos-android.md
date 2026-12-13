# UWB-REPOS-ANDROID — five repos read from source, and three decisions

**Task:** `f1b68604` (UWB-RESEARCH-ANDROID). **Docs only** — no app code, no manifest, no dependency, no merge.
**Base:** `origin/main` `bc763f3`. Every repo below was cloned and read on this host; SHA and date are the commit
that was cloned. Platform pages were fetched on 2026-12-13 (their own "last updated" stamps are quoted).

**Read first:** [`RANGING-SOURCES.md`](RANGING-SOURCES.md) (`docs/ranging-sources-rulings`, `ea8b27f`) — the
per-pair capability matrix, the UWB accuracy caveats, the motion-triangulation recipe and the interop tiers live
there. This document **extends** it in the places marked §0.2 and does not re-derive anything it already settles.

---

## 0. Summary — three verdicts up front

| # | Question | Verdict | Evidence |
| --- | --- | --- | --- |
| **1** | `androidx.core.uwb` (FiRa/Jetpack) or `android.ranging` (API 36)? | **Both, in that order, and neither is a fleet-wide answer.** Jetpack UWB is the only layer that works on API 31–35 and is still actively developed (1.1.0-alpha03, 2026-10-07). `android.ranging` is the only layer that gives a **distance uncertainty**, **BLE Channel Sounding**, **NAN-RTT** and **peer motion state** — but it demands **API 36+ on *both* devices**, so it can never be the only path. Our A36 (API 37, no UWB) must degrade to *NAN-RTT distance + walked bearing* or *RSSI bound*, and today it can only do that through `android.ranging` (API 36+), not Jetpack. | §4 |
| **2** | Does `projectuniverse/uwb-indoor-positioning` confirm, contradict or ignore our straight-walk mirror ambiguity? | **It ignores it — because it contains no multilateration at all.** There is no solver, no residual, no anchor set: a keyword sweep over all Kotlin sources for *multilater, trilater, least squares, residual, jacobian, gauss* returns **zero matches** (the exact command is in §8). Its "positioning" is one anchor's **polar fix** — `heading = (180 + azimuth + anchorBearing) % 360; pos = computeOffset(anchor, distance, heading)` — i.e. it buys the bearing from UWB AoA silicon and needs **no baseline**. Its own *Known issues* section then states the same half-plane ambiguity we measured, as a user-instruction ("responders must not move past the anchor", "same compass bearing as the anchor"). So: **contradicts nothing, confirms the hazard in prose, ignores it in code.** | §5 |
| **3** | Can an Android UWB device be the **responder to an Apple initiator**? | **Not as a phone. Only as an MFi/vendor-sanctioned accessory — and the deciding API is not Android's, it is Apple's.** Android exposes `DEVICE_ROLE_RESPONDER` and responds to any peer that speaks the public AOSP Ranging OOB spec (Android/FiRa peers, documented packet-by-packet). Apple's side requires the peer's `UWBConfigData` to come **"from the UWB middleware"** (NI-AP spec R2 §3.4.4) and the accessory to integrate "an approved UWB-interoperable solution" (§2.1) — an interface Android's public UWB stack does not expose to an app. Google documents the **mirror** direction (Android *initiator* ↔ iOS responder, custom OOB, Apple-NI-matching parameters). | §6 |

**One sentence for the product:** the repos prove the *mechanics* are three functions long and the *honesty* is the
whole job; the platform docs prove the honest part got better in 2026 (distance σ on API 36.1, software AoA via
ARCore on `androidx.core.uwb` 1.1.0-alpha03, motion state on API 37) — and none of it crosses to iOS.

### 0.1 What I could not verify on this host

No Android device, no UWB hardware, no Apple hardware, no Xcode, no Android SDK. So: **no ranging was performed**;
no repo was built; no APK installed. Every number tagged `[S]` is read from source, `[D]` from a vendor page,
`[R]` reproduced on this host (node 22.23.4 / python 3 + `pdftotext`), `[U]` is a claim I could not check, and
`[T3]` is third-party. The two hardware facts I was given and did **not** re-measure are what §4 is anchored on:
**RZCY2204JKZ (`SM-A366B`, API 37) reports `android.hardware.wifi.aware` but not `android.hardware.wifi.rtt`, and
`android.hardware.uwb` is absent**; the fleet also holds an **S24 Ultra** (UWB present).

### 0.2 What this document adds to RANGING-SOURCES (so it is not a repeat)

| New here | Why it matters |
| --- | --- |
| `androidx.core.uwb` **1.0.0 stable (2026-05-06)** and **1.1.0-alpha03 (2026-10-07)** with **sensor fusion = software AoA from ARCore odometry** | RANGING-SOURCES §3.4 concludes "walk to get a bearing". Google now ships a *vendor* version of that idea, with camera permission. §4 |
| `android.ranging` specifics: `hasDistanceStandardDeviation()` (API 36.1), `getRangingDataExtras()` + `onMotionReceived()` (API 37), DL-TDoA (API 37), **non-UWB data goes to the initiator only**, **no 1-to-many for default OOB** | Changes what we may *display* (a real σ!) and who gets to see it. §3.2, §4 |
| The **public AOSP Ranging OOB spec** (v1 for API 36, v3 for 37, with a PDL implementation) | The first machine-readable statement of what a non-Android peer must implement to range with Android. §6 |
| Apple's **NI Accessory Protocol spec R2** read directly (§2.1, §2.3, §3.4.4, §3.5.1) + Apple's chipset-vendor statement | Converts RANGING-SOURCES' "documented on ONE side only" into a specific, citable reason. §6 |
| A falsification of the task's premise about repo #4 (no multilateration) + a quantified bearing-mismatch error table | §5 |
| Fresh `[R]` numbers from **both** versions of our own simulator | §5.3 |

---

## 1. Method

- Cloned `--depth 1` into `~/.cache/uwbrepos-android/`, read every `.kt`/`.java` that touches UWB, plus
  `build.gradle*`, `libs.versions.toml`, `AndroidManifest.xml`, `README*`, `LICENSE*`, `NOTICE`, `docs/`.
- Licence and activity: the root licence file, the SPDX/release sheet where present, and the last commit date.
- Platform: `developer.android.com` (ranging guide, UWB guide, `core-uwb` release notes, `RangingSession`
  reference), `source.android.com` (OOB spec v1 and v3), `developer.apple.com` (NI framework, NI-AP spec).
  Apple's HTML is JS-rendered, so the docs JSON (`/tutorials/data/...json`) was used; the NI-AP PDF was retrieved
  from the copy Qorvo hosts, because **Apple's own spec URL redirects to a sign-in** (§6.2).
- Our own code: `tools/ranging/motion_bearing_sim.mjs` at `e9200d5` (as-is) and at `39d7fbb` (corrected), both run.

---

## 2. The five repos, from source

### 2.1 `nxp-uwb/UWBJetpackExample` — the reference implementation everyone forks

| | |
| --- | --- |
| SHA / activity | `b537e18cf23e49c93d4fc395c6b6a01319fdf0af`, **2026-02-10** — maintained |
| Licence | **Apache-2.0**, clean: `LICENSE.txt`, plus `SCR.txt` ("Release Version 1.2, Outgoing License: Apache-2.0") |
| Stack | Java, `androidx.core.uwb:uwb:1.0.0-alpha10`, `uwb-rxjava3:1.0.0-alpha06`; 7 source files |
| Demonstrates | an Android phone ranging to NXP's **SR150/SR040 "UWBIOT" accessory** (MK UWB Kit / QPP profile) over **BLE OOB** with MK-UWB-Kit GATT UUIDs |

**What it is actually good for:** it is the cleanest published statement of the *phone-side* call sequence, and it
is the only repo here that treats the peer as a **non-phone IoT device** — which is the case our §6 cares about.

Call sequence, from `managers/UwbManagerImpl.java` ([S], line refs are that file):

```
if (packageManager.hasSystemFeature("android.hardware.uwb"))            // L80: the only capability check
    uwbManager = UwbManager.createInstance(context);

// MainActivity L471: gate the screen on
//   checkSelfPermission(Manifest.permission.UWB_RANGING) == PERMISSION_GRANTED

role    = selectUwbDeviceRangingRole(peer.supportedRoles)   // L241: bit0 -> controlee, bit1 -> controller
profile = selectUwbProfileId(peer.supportedProfileIds)      // L233: testBit(CONFIG_UNICAST_DS_TWR), else 0

controlee: UwbManagerRx.controleeSessionScopeSingle(uwbManager).blockingGet().getLocalAddress()   // L113
controller: UwbManagerRx.controllerSessionScopeSingle(uwbManager).blockingGet().getLocalAddress() // L118

sessionId = new Random().nextInt(); subSessionId = new Random().nextInt();
complexChannel = new UwbComplexChannel(UWB_CHANNEL, UWB_PREAMBLE_INDEX);
sessionKey = hex "0807010203040506"          // static STS; "SessionKey is used to match Vendor ID in
                                             // UWB Device firmware" (their comment)
params = new RangingParameters(profile, sessionId, subSessionId, sessionKey, subSessionKeyInfo,
                               complexChannel, List.of(new UwbDevice(new UwbAddress(peerMac))),
                               RANGING_UPDATE_RATE_AUTOMATIC);
flow = UwbClientSessionScopeRx.rangingResultsFlowable(scope, params)   // L164/L169
flow.delay(199, TimeUnit.MILLISECONDS).subscribeWith(new DisposableSubscriber<>() { ... request(1) ... });
```

**Two things to learn and one to refuse.** Learn: the OOB parameter set is exactly *address + channel + preamble +
session id + 8-byte static-STS key*, and the controller's `uwbComplexChannel` is authoritative. Refuse: it never
queries `RangingCapabilities` — no `isAzimuthalAngleSupported`, no `isElevationAngleSupported`, no distance flag
(grep: zero hits) — and the `delay(199 ms)` before each result is unexplained. An app that copies this will draw
an angle on a phone that has no AoA. Also note the peer is trusted to *declare* its role and profile; a friend's
phone is not a vetted NXP accessory.

Current head has **no** `RangingSample.java` and no Apple/NI code at all (grep `apple|ios` → only `BluetoothProfile`),
which is why repo 2.3's copies of older NXP files matter.

### 2.2 `ajayvamsee/Uwb-Library` — a 2023 repackaging; read it as a cautionary case

| | |
| --- | --- |
| SHA / activity | `499de19357cad0529607976d3c35fdcf99865036`, **2023-06-09** — dead for 3½ years |
| Licence | **none at the root** — no `LICENSE`, no `NOTICE`, no `README`. Published to JitPack as `com.ajay.uwb.library.wave-glide:uwb:1.0` |
| Stack | `com.android.library`, `compileSdk 33`, `minSdk 31`, `androidx.core.uwb:uwb:1.0.0-alpha04`, 21 source files |
| Demonstrates | the NXP MK UWB Kit flow again, behind a `WaveGlide` façade with BLE discovery, `UwbRangingController`, `OoBTlvHelper` and a ranging view |

**The licence finding is the reason to mention it.** `diff` of
`UWBJetpackExample/source/.../UwbDeviceConfigData.java` against
`Uwb-Library/uwb/src/main/java/com/example/uwb/oob/model/UwbDeviceConfigData.java` shows the file's
`Copyright 2022 NXP … Apache License 2.0` header **deleted**, the package renamed, and a
`Created by Ajay Vamsee on 5/30/2023` comment added; `grep -ri "copyright\|NXP"` over all its sources returns
**nothing** ([S]). Apache-2.0 §4 requires retained notices, so vendoring this AAR would import a compliance defect
into our own Apache-2.0 tree. It is also API-frozen at `alpha04`: `PREFERRED_UWB_PROFILE_ID =
RangingParameters.UWB_CONFIG_ID_1`, `clientSessionScope`, `rangingResultsFlowable`, `CONFIG_ID_1/2/3` — names that
**no longer exist** in 1.0.0 (`CONFIG_*` since alpha05, `.execute()` removed, `RangingParameters` gained
`subSessionId`/`subSessionKeyInfo` in alpha06). It cannot build against the stable library.

Capability handling: `hasSystemFeature("android.hardware.uwb")` (L105) and a `getRangingCapabilities()` that opens a
client scope in a raw `Thread` and hands the result to a listener — **to log it** (L360-378). Nothing branches on the
flags. Verdict for us: **do not use, do not copy**; it is useful only as evidence of how much of the ecosystem's
"UWB library" code is 2022 NXP sample code with the notices filed off.

### 2.3 `Sakuranda/DIY-UWB-Module` — the hardware one, and the best evidence on antennas/AoA

| | |
| --- | --- |
| SHA / activity | `02fca7583b2614823ecdbbf88d5c2bf49ed2c9ef`, **2026-03-25** — active |
| Licence | **mixed, and it says so**: repo glue Apache-2.0; bundled `NXP_Android_UWBJetpackExample-main/` Apache-2.0; bundled `Qorvo_Apple_Nearby_Interaction_v1.3/` under Qorvo source headers + a bundled *Qorvo Software License Agreement.pdf* (use restricted to Qorvo ICs). README: "the repository should not be presented as a uniformly Apache-licensed project" |
| Stack | **ESP32-S3 + Qorvo DW3220**, BLE OOB over Nordic UART Service; firmware split into `apple_ni_adapter` and `fira_responder_adapter`; Android app = a snapshot of NXP's example; iOS app = Qorvo's NI accessory sample |
| Demonstrates | one accessory speaking **two** OOB dialects: Apple's NI Accessory Protocol to an iPhone, AOSP/FiRa to an Android phone |

**What it proves about antennas and AoA** ([S], `docs/hardware-guide/DW3220-Hardware-Guide.md` §1.1–1.2 and
`docs/development-guide/DW3220-Development-Guide.md` Q1):

- `DW3210` = **single antenna**, ranging only, no angle. `DW3220` = **dual antenna, PDoA** (phase-difference
  angle-of-arrival) and is the one to use "for applications needing a direction indication".
- Vendor figures in the guide: **±10 cm**, up to **100 m LOS** (guide recommends < 30 m), channel 5/9, SPI ≤ 36 MHz.
  Antenna delay calibration is listed as a *prerequisite* for accuracy and as **outstanding work** in this repo.
- PDoA is a *two-antenna baseline inside the module*. The angle exists because of hardware spacing measured in
  millimetres — not because of anything an app does. That is the whole reason a phone without a second UWB antenna
  can never get an angle from UWB alone (§4), and it is why our walked-baseline recipe (§5.4) uses a *human* baseline
  instead.

**What it proves about cross-platform** — the README's own headline, which is the cleanest statement I found anywhere
([S]):

> "Due to proprietary protocol restrictions imposed by Apple on the iPhone, this project currently does not support
> cross-platform connectivity. On the iPhone side, you can utilize Qorvo Nearby Interaction to connect with DIY UWB
> modules."

And its `docs/ble-oob-protocol.md` (v2.0) + `docs/development-guide` Q2: "iOS uses Apple's proprietary Nearby
Interaction Accessory Protocol, Android uses the AOSP Ranging OOB format; our firmware auto-adapts by platform
detection", with `Initialize = [0x0A, platformId]`, `0x01`=iOS / `0x02`=Android, and an error code
`0x02 = apple_stack_missing`. The iOS path also admits it is incomplete: *"the current firmware explicitly returns
`apple_stack_missing` … The missing part is the Apple/Qorvo private accessory-side implementation"*, and its own
roadmap lists "antenna delay calibration, board-level integration and air-interface validation" as unfinished, with
firmware never built (`idf.py` not available). **A dedicated accessory with vendor firmware could not achieve
iPhone↔Android; it achieved iPhone↔accessory and Android↔accessory.** That distinction is §6.

### 2.4 `projectuniverse/uwb-indoor-positioning` — no multilateration; a single-anchor polar fix

| | |
| --- | --- |
| SHA / activity | `596df919e94236f23bdc1b39e55b6c810070d1fd`, **2024-12-02** — dormant |
| Licence | **Apache-2.0**, clean: `LICENSE` + `NOTICE` ("Copyright (C) 2024 Julian Krüger") |
| Stack | Kotlin/Compose/Hilt, `minSdk 31`, `compileSdk/targetSdk 35`, `androidx.core.uwb:uwb:1.0.0-alpha09`, `play-services-nearby 19.3.0`, Maps SDK |
| Demonstrates | an "anchor" phone (controller, stationary, knows its lat/lon + compass bearing) ranging to a "responder" phone, which converts **distance + azimuth** into a coordinate |

The premise in the task ("multilateration solver … the algorithm, anchors, residuals, accuracy") **does not hold**;
§5.1 is the full falsification. What the code *is*:

```
// ResponderViewModel.kt, getPreciseLocation(distance, azimuth, anchorLat, anchorLng, anchorCompassBearing)
heading = (180.0 + azimuth + anchorCompassBearing) % 360
pos     = SphericalUtil.computeOffset(LatLng(anchorLat, anchorLng), distance.toDouble(), heading)
          → formatted to 7 decimal places
```

Anchors: exactly **one**. Residuals: **none**. Over-determination: **none**. Sentinel fields: `distance`, `azimuth`,
`elevation` are all `Float?` and the code keeps the last non-null value ("either value could be null at any time",
their comment) — no staleness bound, so a dropped angle persists forever.

Call sequence ([S], `connections/ResponderUWBConnector.kt`, `connections/AnchorUWBConnector.kt`):

```
UwbManager.createInstance(context)                                   // both roles
responder: uwbManager.controleeSessionScope()  → localAddress
anchor:    uwbManager.controllerSessionScope() → localAddress,
           sessionId = Random.nextInt(), sessionKeyInfo = Random.nextBytes(8),
           channel/preamble from controllerSessionScope.uwbComplexChannel
OOB over Nearby Connections (kotlinx.serialization):
   anchor → responder: AnchorNearbyPayload(anchorUWBSessionData, lat, lon, anchorCompassBearing)
   responder → anchor: ResponderNearbyPayload(responderLocalAddress)
params = RangingParameters(CONFIG_MULTICAST_DS_TWR, sessionId, SUB_SESSION_ID_UNSET, sessionKeyInfo,
                           subSessionKeyInfo = null, UwbComplexChannel(channel, preambleIndex),
                           peerDevices = [UwbDevice(UwbAddress(peer))],
                           updateRateType = RANGING_UPDATE_RATE_FREQUENT)
scope.prepareSession(params).collect { r -> when (r) {
    is RangingResultPosition -> position.distance/azimuth/elevation (each nullable, keep last)
    is RangingResultPeerDisconnected -> clear state + restart discovery } }
```

**Capability checks — the strictest of the five** ([S], `MainViewModel.kt`):
`hasSystemFeature("android.hardware.uwb")`, then `uwbManager.isAvailable()` polled every 1 s, then it requires
`isDistanceSupported && isAzimuthalAngleSupported && isElevationAngleSupported` and **refuses the whole feature**
otherwise. That is the correct shape for an AoA-based design and the wrong shape for ours (we must serve
distance-only phones). It also catches `UwbServiceNotAvailableException` around scope creation.

### 2.5 `timliudev/uwb-tester` — the current one; the API shape to copy

| | |
| --- | --- |
| SHA / activity | `4c05fc6a30bc422ed129c191c70c77577fdd9c61`, **2026-05-22** — most recent, most current API |
| Licence | **MIT** ("Copyright (c) 2026 TimLiu") |
| Stack | Kotlin 2.2.10, Compose BOM 2026.04.01, **`androidx.core.uwb:uwb:1.0.0` (stable)**, `compileSdk/targetSdk 36`, **`minSdk 33` in the build file** (its README says 31 — the README is wrong; 33 is what builds), Hilt, clean arch, 100 JVM tests on a side branch |
| Demonstrates | both roles, manual + QR OOB, full capability surface on screen, and a byte-reversal debug toggle for the Android-13 address bug |

This is the only repo that matches the **stable** library, and it documents three things the others get wrong:

1. **`RangingCapabilities` is read off a *controlee* scope** — "RangingCapabilities is a property on
   `UwbClientSessionScope` (not on `UwbManager` directly). We create a temporary controlee scope solely to read it —
   `prepareSession()` is never called" (`UwbManagerWrapper.kt`).
2. **Scope caching is a correctness requirement, not an optimisation**: every `controllerSessionScope()` /
   `controleeSessionScope()` call mints a **new local address**; if the OOB screen shows one scope's address and
   ranging uses another, "the session never establishes". Its repository caches the scope and clears it in `finally`
   because `UwbClientSessionScope` is single-use (a second `prepareSession` throws *"Ranging has already started"*).
3. **The three-state availability model**: *no hardware* (`hasSystemFeature` false) vs *hardware but unavailable*
   (`isAvailable()` false, or `UnsupportedOperationException` on firmware/country lock — e.g. a CHC-firmware
   Samsung) vs *no permission* (`SecurityException`). Its own device log records both a working `SM-S9180`
   (S23 Ultra, One UI 8.0, Android 16/API 36) and an `SM-N9860` (Note 20 Ultra, Android 13/API 33) that has the
   chip but reports `UWB Available = No`.

Full capability surface it exposes, which is the checklist our gate should mirror:
`isDistanceSupported`, `isAzimuthalAngleSupported`, `isElevationAngleSupported`, `minRangingInterval`,
`supportedChannels`, `supportedNtfConfigs`, `supportedConfigIds`, `supportedSlotDurations`,
`supportedRangingUpdateRates`, `isRangingIntervalReconfigureSupported`, **`isBackgroundRangingSupported`**.

Call sequence (1.0.0 shape, [S] `data/repository/UwbRepositoryImpl.kt`):

```
hasSystemFeature(FEATURE_UWB) → uwbManager.isAvailable() (catch UnsupportedOperationException | SecurityException)
   → controleeSessionScope().rangingCapabilities      // flags for the UI, then discarded

scope = controllerSessionScope() or controleeSessionScope()      // cache it!
oob   = address (+ channel/preamble for the controller)          // manual paste or QR
params = RangingParameters(
    uwbConfigType = CONFIG_UNICAST_DS_TWR, sessionId = 0,        // 0 = auto-generate
    subSessionId = 0, sessionKeyInfo = 8 bytes, subSessionKeyInfo = null,
    complexChannel = UwbComplexChannel(channel, preamble),
    peerDevices = listOf(UwbDevice.createForAddress(bytes)),     // no UwbAddress wrapper in 1.0.0
    updateRateType = RANGING_UPDATE_RATE_AUTOMATIC)
flow = scope.prepareSession(params)     // suspend, returns Flow<RangingResult> (.execute() is gone)
flow.map { when (it) {
    RangingResultInitialized      -> handshake done
    RangingResultPosition         -> distance / azimuth / elevation (each nullable)
    RangingResultPeerDisconnected -> peer left
    RangingResultFailure          -> reason Int (0 UNKNOWN, 1 STOPPED_BY_REQUEST,
                                     3 STOPPED_BY_SYSTEM_POLICY — e.g. a country lock)
} }
```

Known limitations it states and we should inherit as rules: static STS is learning-only (production needs
provisioned STS / FiRa certification), 2 devices 1:1 only, no background ranging on Android 13, manual OOB (a real
app uses BLE), and — its own words — "`androidx.core.uwb` is Android-only".

### 2.6 Side-by-side

| Repo | Licence | Last commit | API era | Capability gate | Worth taking? |
| --- | --- | --- | --- | --- | --- |
| `nxp-uwb/UWBJetpackExample` | Apache-2.0 ✔ | 2026-02-10 | alpha10 | hardware feature + permission only | **yes** — OOB parameter set, IoT peer shape |
| `ajayvamsee/Uwb-Library` | **none** ✘ | 2023-06-09 | alpha04 (dead API) | logged, not branched on | **no** — and do not vendor |
| `Sakuranda/DIY-UWB-Module` | mixed ✘ (Qorvo EULA inside) | 2026-03-25 | beta01 | none in the module | **evidence only** — antenna/AoA + interop reality |
| `projectuniverse/uwb-indoor-positioning` | Apache-2.0 ✔ | 2024-12-02 | alpha09 | strictest: distance+azimuth+elevation or refuse | **the refusal shape**, not the math |
| `timliudev/uwb-tester` | MIT ✔ | 2026-05-22 | **1.0.0 stable** | full capability surface + 3-state availability | **yes** — the call sequence to copy |

---

## 3. The platform side, read directly

### 3.1 Two layers, one of them still moving

| | `androidx.core.uwb` (Jetpack) | `android.ranging` (platform) |
| --- | --- | --- |
| Since | API 31 (Android 12) [D] | **API 36 (Android 16)** [D] |
| Entry point | `UwbManager.createInstance(ctx)` → `UwbControllerSessionScope` / `UwbControleeSessionScope` | `context.getSystemService(RangingManager::class.java)` → `createRangingSession(executor, callback)` → `RangingSession.start(RangingPreference)` |
| Roles | controller / controlee | `DEVICE_ROLE_INITIATOR` / `DEVICE_ROLE_RESPONDER` / `DEVICE_ROLE_DT_TAG` (37+) |
| Permission | `android.permission.UWB_RANGING` | `android.permission.RANGING` (in `NEARBY_DEVICES_PERMISSIONS`); DL-TDoA uses `ACCESS_FINE_LOCATION` (+ `ACCESS_BACKGROUND_LOCATION` when backgrounding) |
| Result | `Flow<RangingResult>`: `Initialized` / `Position(distance, azimuth, elevation)` / `PeerDisconnected` / `Failure(reason)` | `RangingSession.Callback.onResults(peer, RangingData)`; **`hasDistanceStandardDeviation()` + `getDistanceStandardDeviationMeters()` on 36.1**; `getRangingDataExtras()` (`UwbSpecificData`/`BleSpecificData`/`WifiRttSpecificData`) and `onMotionReceived(MotionState)` on 37 |
| Release state (2026-12-13) | **1.0.0 stable 2026-05-06**; **1.1.0-alpha03 2026-10-07** | shipping; docs last updated 2026-11-19 |

Android's own developer guide still says, verbatim: **"Note: UWB is currently only available using Jetpack."**
(last updated 2026-12-10) — the platform module is newer and not yet the documented default, which is a strong hint
about how much production mileage the `android.ranging` UWB path has. Meanwhile Jetpack got the more interesting
2026 feature:

> **1.1.0-alpha02 (2026-09-09):** "Add support for odometry-based sensor fusion, which provides **software
> angle-of-arrival estimation** and adjusts range measurements for local device motion." — bug-fixed in
> **1.1.0-alpha03 (2026-10-07)** [D, release notes]

and the guide's *Sensor fusion* section explains the price and the programme ([D], guide, "last updated 2026-12-10"):

- requires **`androidx.core.uwb` 1.1.0-alpha03+**;
- "Most Android phones lack hardware support for AoA, so this feature is recommended if your app requires it";
- "relies on **ARCore** to estimate local device odometry **from the camera feed** and will run an ARCore session in
  your app's process";
- needs both `UWB_RANGING` **and** `CAMERA` runtime permission before `prepareSession(SensorFusionParameters)`,
  else `SecurityException`;
- results arrive as `SensorFusionResult.PreciseEstimate` (ARCore odometry + UWB range), `DriftingEstimate`
  (odometry only, drifts), `ImpreciseEstimate` (range only, with a `reason` such as poor lighting),
  `SensorFusionFallback` ("automatically falls back to standard UWB ranging");
- and the azimuth is in the **device frame** — "the app is responsible for correcting this angle for device
  orientation, for example, using `Display.getRotation()`".

That middle bullet is the most consequential sentence in this document for our product: **the walk-to-get-a-bearing
idea in RANGING-SOURCES §3.4 is now a vendor feature**, with a camera, a permission dialog and an ARCore
dependency. It does not change the geometry or the honesty rules; it changes who walks (§5.4).

### 3.2 What `android.ranging` says that constrains the product

Quoting the ranging guide (last updated 2026-11-19) — these are the sentences that shape §4:

- Technologies: **UWB, Bluetooth channel sounding, Wi-Fi NAN RTT, Bluetooth RSSI**, plus Wi-Fi Proximity Detection
  on API 37.
- "A **responder device responds to ranging requests from only one initiator at a time**."
- **Both** ends must be API 36+: step 1 of "Conduct a ranging session" is "Verify that all devices run Android 16
  (API level 36) and higher."
- Session types: `RANGING_SESSION_OOB` (module negotiates, "uses a standardized OOB specification"; on **36.1** an
  initiator may narrow technologies with `setRangingTechnologyFilter`) and `RANGING_SESSION_RAW` (app does its own
  OOB — the only mode that can carry Apple-shaped parameters, §6).
- Restrictions: "Third-party apps are only allowed to perform **background ranging with ultra-wideband**, and only on
  supported devices"; concurrent-session caps; system-health throttling.
- **Known limitations, verbatim:** "The Ranging module only supports delivery of ranging data to peer devices for
  ultra-wideband. **For other technologies, the Ranging module only delivers ranging data to the initiator
  device.**" Also: dynamic device addition only in raw mode and only for UWB; no one-to-many UWB for default OOB
  (multiple handles become multiple 1:1 sessions).
- `RangingSession` API: `start(RangingPreference): CancellationSignal`, `stop()`, `close()`,
  `addDeviceToRangingSession()`, `removeDeviceFromRangingSession()`, `reconfigureRangingInterval(int)` — each
  "Requires `Manifest.permission.RANGING`" [D, reference page].

The initiator-only data rule is the one that decides *who sees the arrow*: on a NAN-RTT or BLE-CS pair **the
responder is blind**. A bidirectional festival product therefore has to either run two sessions in opposite roles
(both devices initiating in turn — plausible but undocumented as a supported pattern, and it collides with the
one-initiator-per-responder rule) or accept one-way ranging. That is a real design constraint the repos do not
surface, and RANGING-SOURCES does not either.

### 3.3 The public OOB spec — what a non-Android peer must implement

`source.android.com/docs/core/connect/ranging-oob-spec` (v1, for API 36) and `…-v3` (v3, "Android 17 introduces
version 3") [D]. Both say plainly: *"The main goal of this page is to enable non-Android device providers to
implement this specification so that their devices can be compatible with ranging with Android devices"*, and there
is a **PDL implementation on GitHub** that compiles to C++/Rust/Java.

- Messages: `Ranging Capability Request (0x0)`, `Ranging Capability Response (0x1)`, `Ranging Configuration (0x2)`,
  `Ranging Configuration Response (0x3, optional)`, `Stop Ranging (0x6)`, `Stop Ranging Response (0x7, optional)`.
- Two channel styles: **connection-based** (BLE GATT — the initiator asks for capabilities first) and
  **advertisement-based** (the *responder* advertises its capability and the initiator reacts). A responder
  therefore has a defined job in both.
- UWB config IDs: "the responder device sends a list of all config IDs that it supports … the initiator selects
  one"; config IDs are documented in `UwbRangingParams`; the table also shows session-key layout —
  *"If S-STS is used then the first two bytes are VENDOR ID and the following six bytes are STATIC STS IV."*
- Per-technology: "In UWB, **both** devices are required to call the UWB start and stop ranging API explicitly. In
  contrast, for CS, only the initiator device is required to start CS ranging"; BLE CS additionally requires an
  existing **bond**; and the initiator must re-request capabilities after every session because "the UWB address can
  rotate as soon as the current ranging session ends".
- v3 adds a **Motion Notification** message (advertiser → initiator) and a motion-support field in the configuration.

This is the first place where the roles in §3.2 stop being API names and become a wire protocol. It also contains no
mention of Apple, MFi, iOS or any vendor-specific parameter — which is exactly the gap §6 is about.

---

## 4. DECISION 1 — `androidx.core.uwb` vs `android.ranging`, against our actual devices

### 4.1 The decision table

Judged against the fleet as verified on hardware (A36: **API 37 = Android 17**, `wifi.aware` yes, `wifi.rtt` no,
`uwb` no; S24 Ultra: UWB yes) and against our app (`android/app/build.gradle.kts`: `compileSdk 35`, `minSdk 26`,
`targetSdk 35`).

| Criterion | `androidx.core.uwb` | `android.ranging` | Which wins for us |
| --- | --- | --- | --- |
| Works on **API 26–30** (our `minSdk`) | no (31+) | no (36+) | **neither** — the gate is runtime, always |
| Works on **API 31–35** devices | **yes** | **no** | Jetpack |
| Works on API 36/37 with no UWB (our **A36**) | no UWB → `UwbServiceNotAvailableException`; nothing to offer | **yes** — NAN-RTT / BLE-CS / BLE-RSSI depending on capability | `android.ranging` — *this is the only reason it is in the plan at all* |
| Works on API 36/37 with UWB (**S24 Ultra**) | yes | yes | either |
| Requires the **peer** to be API 36+ | no | **yes** | Jetpack — a mixed fleet cannot use `android.ranging` UWB |
| Distance **uncertainty** to display | none (only `RangingCapabilities`, not per-sample σ) | **`getDistanceStandardDeviationMeters()` on 36.1+** | `android.ranging` — this is the first API that lets us print an honest "±u" |
| Bearing on a **distance-only** phone | no hardware AoA → no angle (unless 1.1.0-alpha03 sensor fusion, ARCore + CAMERA) | no angle on non-UWB techs | Jetpack-with-sensor-fusion / our walked baseline (§5.4) |
| Background ranging | `isBackgroundRangingSupported` per device; not on Pixel 6/7 Pro, Pixel Fold, Samsung ≤13, Samsung CN ≤14 [D] | UWB only, and third-party apps only, on supported devices | tie — both restrictive, order the work as foreground-only |
| Peer **motion state** | none | `onMotionReceived` (`MOTION_SLIGHT/MODERATE/LARGE`) on 37 | `android.ranging` — directly useful for "is the friend walking away?" |
| Peer gets data at all | yes for UWB (both ends) | **UWB only**; other techs → initiator only | Jetpack for the symmetric case |
| Documented status 2026-12 | "UWB is currently only available using Jetpack" [D] | newer, thinner docs, QPR-gated features | Jetpack as the UWB default |
| Implementation cost | `Flow` + one coroutine, ~120 lines (2.5) | callback + executor + `CancellationSignal` + per-technology configs | Jetpack is cheaper for UWB; `android.ranging` is the *only* way to NAN/CS |

### 4.2 The ruling

1. **UWB ranging: use `androidx.core.uwb`, pinned to 1.0.0 stable.** It is the only layer that covers API 31–35,
   the only one whose docs call it the supported path, and the only one that gives both phones their own
   measurement. Gate it on `hasSystemFeature("android.hardware.uwb")` → `isAvailable()` (catching
   `UnsupportedOperationException` and `SecurityException` as three distinct user-visible states, per 2.5) →
   `RangingCapabilities` read from a temporary **controlee** scope. Copy no NXP/`Uwb-Library` code; copy the
   *shape* of `uwb-tester`'s repository (cached scope, single-use, cleared in `finally`).
2. **Sensor fusion (`prepareSession(SensorFusionParameters)`) is a separate, later decision, not part of the
   ranging ticket.** It is `1.1.0-alpha*` only, it adds an **ARCore + CAMERA** dependency and permission to a
   festival app, and it runs an AR session in our process. Its *value* is the same bearing we can obtain by asking a
   user to walk 5 m with no new permission. Recommendation: **implement the walked baseline first** (§5.4),
   and treat sensor fusion as the fallback for the user who will not walk — behind a flag, evaluated on the S24
   Ultra.
3. **`android.ranging` is scoped to exactly one job on this fleet: the non-UWB Android pair.** On the A36 it is the
   only API that can give a *distance* at all (NAN-RTT if the peer has NAN, BLE CS if both are BT 6.0, else BLE
   RSSI ranging). It must be treated as a **separate transport capability**, not a replacement for the UWB path,
   because: (a) both ends must be API 36+; (b) non-UWB data reaches the **initiator only** (§3.2); (c) a
   non-UWB device never gets angles. Its `getDistanceStandardDeviationMeters()` is the one thing worth building
   the plumbing for immediately, because a real σ is what makes our whole "distance bound, never an arrow" story
   printable instead of asserted.
4. **What a non-UWB device must degrade to — in order, with the refusal rule attached:**
   `android.ranging` NAN-RTT distance (initiator side) → walked baseline L ≥ 5 m for a bearing (§5.4) →
   "distance, no direction, walk to find" → BLE RSSI **bound** only (never a number under 5 m, per
   RANGING-SOURCES §4) → "close by / warmer-colder". On a device without `wifi.aware`, step 1 disappears and the
   app starts at step 2/3. **Never**: an arrow from RSSI, an arrow from a straight walk, or a stale angle.
5. **`minSdk` stays 26.** Nothing here justifies raising it: both layers are runtime-gated feature paths, and the
   radar's fallback is already the universal BLE path. Raising `minSdk` to 31 to "simplify" would delete most of the
   fleet to serve a flagship feature.

### 4.3 Where this leaves the S24 Ultra ↔ A36 pair

An S24 Ultra cannot UWB-range to an A36 — the A36 has no UWB radio, and no API can conjure one. The pair's best
honest options are **BLE RSSI bound** (works today) and, when both ends are API 36+, **NAN-RTT distance + walked
bearing**, with the caveat that only the initiator sees the number. This is why §4.2(4) is ordered the way it is:
for the A36 the UWB table row is simply a "no", and the product question is not "which UWB API" but "which
non-UWB measurement do we ship".

---

## 5. DECISION 2 — what `projectuniverse/uwb-indoor-positioning` actually proves

### 5.1 The premise is false: there is no multilateration in it

The task asked for "the algorithm, anchors, residuals, and what accuracy it reports". Verified absence ([S]):

```
$ grep -riE "multilater|trilater|least.?squares|residual|jacobian|gauss|accuracy" --include=*.kt app/src
(no matches)
$ find . -name '*.kt' | wc -l   → 39 source files, none of them a solver
```

What exists instead is one function, quoted in full in §2.4: a **polar-to-geodetic projection** around a single
anchor using the peer's `azimuth`. The repo's own README is honest about the architecture ("instead of requiring
three UWB anchors, this app requires just one … using the distance and azimuth between the anchor and responder"),
and the interesting claim is the accuracy sentence: *"the accuracy of the app's calculated coordinates is within a
few centimeters."* That is **a restatement of the chip's ranging accuracy, not a measurement**: no test, no trial
count, no residual, no ground-truth comparison, no error distribution anywhere in the repo [S]. It is the same
category as the "10–30 cm" claim that RANGING-SOURCES §2.3 already declined to treat as a measured number.

So the answer to "what does the multilateration pattern look like here" is: **there is none, and the difference
matters** — a solver *can* say something about its own fit quality (that is what residuals are for, and it is why
RANGING-SOURCES §3.4(c) can demand a refusal when three ranges fail the triangle inequality); a polar fix cannot,
because it consumes exactly as many measurements as it has unknowns (2 = 2). It is **structurally incapable of
self-diagnosis**. Every confidence signal in that UI has to come from somewhere else.

### 5.2 Mirror / reflection ambiguity: ignored in code, admitted in prose

Two different geometric problems get conflated in the README, and both are worth naming precisely:

1. **The half-plane problem (their `Known issues`).** Android's UWB `azimuth` arrives in **(−90°, 90°]**: it is an
   *angle to the peer within the antenna's front half-space*, not a compass bearing. Their `heading = 180 + azimuth +
   anchorBearing` therefore assumes (a) the responder is in front of the anchor's antenna, and (b) the responder's
   compass bearing equals the anchor's. The README states the consequence itself: with a 0° anchor, *two responders
   both at compass 270° — one in front, one off to the side — both receive azimuth 90°, "and there is no way to
   distinguish their actual angles relative to the anchor."* That is **the same failure mode as our straight-walk
   mirror**: two geometrically distinct positions producing one identical measurement, resolved only by an external
   reference (there, the responder's own compass; here, a turned walk).
2. **The mirror problem (ours).** A sequence of ranges along a line fits the peer and its reflection about that line
   equally well. Their code never confronts it because **it never uses motion** — there is no sequence, no fit, no
   basin to fall into.

So the verdict the task asks for: **the repo ignores the mirror ambiguity, and does not contradict it.** It does
something more useful than either: it publishes, as user-facing prerequisites, the exact workarounds that our
§3.4 rules exist to avoid — *"it is important that responders do not move past the anchor device"*, *"the responders
must have the same compass bearing as the anchor"*, anchor *"placed upright onto a wall"*. Those three sentences are
a "hand me the right side" contract, the same shape as the `first.px + 0.25 * first.d` initialisation that
RANGING-SOURCES §3.4(a) caught in our own first solver. **A constraint in a README is not a fix in the solver.**

And the cost is quantifiable, which their "few centimetres" claim hides. A bearing mismatch of Δ rotates the
reported offset by Δ, so the coordinate error is the chord `2·d·sin(Δ/2)` [R, arithmetic]:

| distance | Δ 0.5° | Δ 1° | Δ 2° | Δ 5° | Δ 10° | Δ 30° |
| --- | --- | --- | --- | --- | --- | --- |
| 1 m | 0.01 | 0.02 | 0.03 | 0.09 | 0.17 | 0.52 |
| 3 m | 0.03 | 0.05 | 0.10 | 0.26 | 0.52 | 1.55 |
| 5 m | 0.04 | 0.09 | 0.17 | 0.44 | 0.87 | 2.59 |
| 10 m | 0.09 | 0.17 | 0.35 | 0.87 | 1.74 | 5.18 |
| 20 m | 0.17 | 0.35 | 0.70 | 1.74 | 3.49 | 10.35 |

*(metres; `2·d·sin(Δ/2)`)*. A phone compass is routinely 5–15° off indoors near steel and bodies, so at 10 m the
compass term alone is **0.9–2.6 m** — one to two orders of magnitude larger than the decimetre UWB precision the
README advertises. **The accuracy claim is dominated by a term the repo does not measure.** That is the single most
transferable lesson from this repo, and it applies to us the moment we multiply a range by a phone-compass heading.

### 5.3 The baseline-to-noise ratio it *needs* — none, because it does not triangulate

The task asked for "the baseline-to-noise ratio it needs". It needs **no baseline at all**: the angle comes from
two UWB antennas a few millimetres apart inside the phone (PDoA — see §2.3 on the DW3220's dual antenna), and the
"baseline" that matters there is the **antenna spacing and its calibration**, not walking distance. That is the exact
trade the repo makes:

| | `projectuniverse` (AoA-based) | our recipe (motion-based) |
| --- | --- | --- |
| Where the angle comes from | UWB PDoA hardware | a walked baseline + compass |
| Baseline needed | none (millimetres, inside the chip) | **≥ 4–5 m legs, two legs at ~90°** |
| Hardware requirement | distance **+ azimuth + elevation** (it refuses otherwise) | distance only |
| Devices it can serve | few (most Android phones have no AoA) | any phone with any range source |
| Self-diagnosis | impossible (2 equations, 2 unknowns) | possible and mandatory (residuals + refusal) |
| Failure mode | silently wrong past the anchor's half-plane; wrong under compass mismatch | refuses, or asks for a turn |

Noise requirement, restated from RANGING-SOURCES §3.4 with the numbers we reproduce below: a **single leg** needs
`b ≳ 5·σ_r` to give a ~10° bearing, and a **turned walk** is what removes the mirror at the same σ. In baseline
terms: σ_r 1 m wants legs ≥ 5 m; σ_r 2 m wants legs ≥ 8 m (at 5 m legs, 12 % of trials stay ambiguous even after
the turn — see the table below). Their design needs neither, and pays for it with a hardware tier.

### 5.4 Our own numbers, both versions, re-run on this host today [R]

`tools/ranging/motion_bearing_sim.mjs`, peer at (2, 4) m, 0.7 m steps, 400 trials/cell, seeded LCG, fabricated
Gaussian range noise. **Original `e9200d5`** (initialised at `first.px + 0.25 * first.d`):

```
| sigma | walk | median | p90  | within +/-20 deg |
| 1.0   |  5 m | 10.3°  | 24.7°| 83%   |
| 1.0   | 12 m |  1.7°  |  4.6°| 100%  |
```

**Corrected `39d7fbb`** (multi-start on both sides of the walk line; refuses when a second, distinct basin explains
the data within 5 % SSR):

```
| sigma | walk           | median  | p90    | within 20 deg | ambiguous (refused) |
| 0.5   | straight 5 m   | -       | -      | 0%            | 100% |
| 1.0   | straight 5 m   | 81.0°   | 131.0° | 0%            | 99%  |
| 1.0   | straight 12 m  | -       | -      | 0%            | 100% |
| 0.5   | L: 5 m + 5 m   | 3.0°    | 7.9°   | 98%           | 0%   |
| 1.0   | L: 5 m + 5 m   | 6.5°    | 22.7°  | 86%           | 1%   |
| 2.0   | L: 5 m + 5 m   | 13.2°   | 31.0°  | 68%           | 12%  |
| 1.0   | L: 8 m + 8 m   | 2.0°    | 5.0°   | 100%          | 0%   |
```

Read together: **the straight walk is not merely inaccurate, it is undecidable** — the corrected solver refuses
95–100 % of straight walks, which is the honest output and the one our UI must be able to show. The original
version's 10.3°/24.7° at 5 m are *conditional on being handed the correct side*, exactly as RANGING-SOURCES §3.4(a)
diagnosed. **An L-shaped walk is the minimum viable geometry, and "ambiguous" is a first-class state.**

### 5.5 The rule this repo earns

> **Never multiply a range by a heading you have not validated, and never present a position fix that had exactly as
> many measurements as unknowns.** Their polar fix fails both halves: the heading is the *phone compass* (unvalidated,
> and simultaneously the dominant error term — §5.2 table) and 2 equations for 2 unknowns means nothing can be
> checked. Our solver must keep an over-determined fit and keep its residual, so that `ambiguous_geometry` and
> `insufficient_motion` remain expressible.

---

## 6. DECISION 3 — can an Android UWB device be the responder to an Apple initiator?

### 6.1 The short answer, in three clauses

1. **As an Android phone talking to Android/FiRa peers: yes, both roles, fully documented, with a public wire spec.**
   `DEVICE_ROLE_RESPONDER` + `OobResponderRangingConfig(deviceHandle)` (default OOB) or a raw responder config, and
   the peer must speak the AOSP Ranging OOB spec (§3.3) — capability request/response, config, start/stop.
2. **As the responder to an *Apple initiator*: not available to a phone app, and the deciding surface is Apple's, not
   Android's.** Apple's flow requires the non-Apple side to be an **accessory** whose UWB middleware supplies
   `UWBConfigData` (§6.2); Android's public UWB API has no such interface and its silicon is not on Apple's approved
   list. Android's role enum does not help, because a role is not a protocol.
3. **The direction both vendors *do* document is the mirror one:** **Android as initiator, iOS device as responder,
   over `RANGING_SESSION_RAW` with parameters that match the Apple NI Accessory Protocol** (§6.3). It is asymmetric,
   Google-side only, and unverified by us.

### 6.2 Apple's side, read from the primary document

Apple's *Nearby Interaction Accessory Protocol Specification*, **Release R2, 2022-10-03** (retrieved as a PDF; see
the caveat below) [D]:

- **Access is licensed, not public.** The document opens with a proprietary-property notice: access and use are
  "governed by the terms of the **limited license** to the Nearby Interaction Accessory Protocol Specification …
  if you have not agreed to be bound by the terms of the agreement, you may not access or use this document."
  Apple's own spec URL (`developer.apple.com/nearby-interaction/specification`) **redirects to
  `idmsa.apple.com` sign-in** — I verified the redirect on this host; I could not read Apple's original because I am
  not signed in, and I read the Qorvo-hosted copy instead. [My copy is therefore the R2 revision as distributed to a
  partner; Apple lists a newer *"Nearby Interaction with UWB Interoperability Specification (Developer Preview for
  iOS 27)"* today, which I could not open.]
- **Terminology defines a phone out of scope.** "Apple device" = iPhone/iPad/iPod/Mac; "**accessory**" = "any product
  intended to interface with a device through the means described in this specification"; "embedded application" =
  the code on the accessory.
- **§2.1 hard requirement:** "An accessory must integrate **an approved UWB-interoperable solution**. The embedded
  application on the accessory must implement the requirements as described in this document." Reference [1] is
  Apple's *Nearby Interaction with UWB FAQ*, i.e. the approved list lives with the chipset vendor.
- **§2.3 the direction of configuration:** the Apple device "set[s] the expected mode of operation on the accessory,
  as well as the mode of operation of the Apple device", by exchanging
  (1) **Accessory Configuration Data**, accessory → Apple device, and
  (2) **Apple Shareable Configuration Data**, Apple device → accessory, "contains the final configuration
  parameter selection". **The Apple device is the configurator and the ranging session starts afterwards.**
- **§3.4.4 — the sentence that decides the question:** "`UWBConfigDataLength` and `UWBConfigData` **shall be provided
  by the UWB middleware** to the embedded application through a dedicated interface. The rest of the Accessory
  Configuration Data message shall be generated by the embedded application."
- **§3.5.1:** on receipt of the Apple shareable configuration data, "the embedded application on the accessory must
  provide the configuration data contained in this message **to the UWB middleware**. UWB ranging must start on the
  accessory immediately following this".
- §4 defines an optional **BLE GATT "Nearby Interaction Service"** (`48fe3e40-0817-4bb2-8633-3073689c2dba`, with a
  Read-only, encryption-required `Accessory Configuration Data` characteristic
  `95e8d9d5-d8ef-4721-9a4e-807375f53328`), and requires the Apple device to **cross-check** that characteristic
  against the value received over the app's own data link before ranging may continue.

Apple's developer-facing page adds the same claim from the vendor angle [D]: *"Chipset vendors — Enable Apple UWB
interoperability **in your chipsets** by implementing the Nearby Interaction specification"* and *"Accessory
manufacturers — Implement the Nearby Interaction accessory protocol **with a Nearby Interaction-enabled UWB
chipset** … Contact your UWB chipset vendor to confirm feature support."*

### 6.3 Google's side, and the contradiction in role naming

The ranging guide has a section titled **"UWB interoperability with iOS devices"** [D, last updated 2026-11-19]:

> "The Ranging module supports interoperability with iOS devices using ultra-wideband (UWB). To range with an iOS
> device, you must use a **custom OOB** implementation and configure the ranging session with specific parameters that
> match the **Apple Nearby Interaction Accessory Protocol**. … When creating the `RangingPreference`, use
> `RawRangingDevice` and `UwbRangingParams`."

with the crucial fields named: `UwbRangingParams.CONFIG_UNICAST_DS_TWR`, a `sessionKeyInfo` byte array "containing the
**Vendor ID and the Static STS IV**", and a complex channel whose number and preamble index must match the iOS
device. The snippet's own comment says: *"how to create a `RangingPreference` for an **initiator** device ranging with
an **iOS responder**"* — and the sample-app section says "The Android sample app supports starting a UWB ranging
session with the iOS sample app."

**So Google documents Android-as-initiator with the iPhone on the other end; Apple documents the Apple device as the
configurator with an accessory on the other end.** Both can be true at the PHY level (the iPhone may be an "initiator"
in Apple's app-level sense and still react to a POLL train — nothing public says which), but **neither vendor
documents an Android phone acting as the accessory endpoint of an Apple session**, and that is precisely the role the
question asks about. I am not going to resolve a role contradiction that the two vendors' documents do not resolve;
what I can state is what each side requires of the *other* device, and that neither requirement is satisfiable by an
ordinary Android app.

### 6.4 The API surface that decides it

| Side | Surface | What it lets a phone app do |
| --- | --- | --- |
| Android `android.ranging` | `RangingPreference.DEVICE_ROLE_RESPONDER` + `OobResponderRangingConfig` / raw responder config; `UwbRangingParams` (session id, config id, own/dest address, complex channel, 8-byte `sessionKeyInfo`, update rate, slot duration); `RangingSession.Callback` | **be a responder — to a peer that speaks the AOSP OOB spec.** No API accepts or produces Apple-format config data |
| Android `androidx.core.uwb` | `UwbControleeSessionScope`, `RangingParameters(CONFIG_*, sessionId, subSessionId, sessionKeyInfo, complexChannel, peerDevices, updateRate)` | same: FiRa parameters only |
| Apple `NearbyInteraction` (on the iPhone) | `NINearbyAccessoryConfiguration(data:)` built from **the accessory's** config data; `NISession.run`; delegate `didGenerateShareableConfigurationData` to hand the iPhone's config back **to the accessory** | an **iPhone app** can range to an accessory. There is no `NIDiscoveryToken` an Android phone could mint (§ RANGING-SOURCES §2.4 tier 1), and no API that accepts a phone as the peer |
| Apple NI-AP spec (on the accessory) | Accessory must (a) get `UWBConfigData` **from its UWB middleware**, (b) push Apple's shareable config into that middleware, (c) be an "approved UWB-interoperable solution" | requires **middleware-level** hooks. An Android app sits above the UWB HAL/Play Services with no path to either direction of that interface |

That is the whole answer: **the blocker is a missing *interface* on Android (no middleware-level
`UWBConfigData`/shareable-config injection), not a missing radio, a missing permission or a missing library.**
No amount of app code on the Android side can manufacture it, which is why every repo in §2 that tried — including
the one with custom hardware and a vendor firmware skeleton — ended at "accessory ↔ phone", never
"phone ↔ phone".

The independent evidence from §2.3 is the clincher: **`DIY-UWB-Module` had the hardware, the vendor firmware
skeleton, the dual adapter design (`apple_ni_adapter` / `fira_responder_adapter`) and Apple's own Qorvo sample — and
its README still says cross-platform connectivity is not supported, with the iOS path returning
`apple_stack_missing`.** What it did achieve is *an accessory both phones can range to*. That is the shape of every
working cross-platform UWB deployment, and it is a tag product, not a friend-finding product.

### 6.5 Ruling for the product

- **Android↔Android UWB: keep** as the optional precision tier (RANGING-SOURCES §0 matrix, unchanged).
- **Apple-initiator ↔ Android-responder: do not design for it, do not promise it, and do not spend the parked
  experiment on *this* direction.** RANGING-SOURCES §2.4 tier 2 parks an experiment for the *documented* direction
  (Android initiator, iPhone responder, raw OOB matching Apple's parameters). If that experiment is ever run and is
  green, it unlocks a *decision about MFi/vendor risk* — not this role.
- **What would reopen it:** Apple publishing phone-as-accessory support, or an OEM shipping firmware whose
  middleware implements NI-AP and exposing it — neither is an app-level engineering task, and neither is in the
  Android 16/17 documentation.
- **Default stays**: "no cross-platform arrow offline" (RANGING-SOURCES §0.1), plus the BLE bound and the GPS
  geometry rule that already exist.

---

## 7. What would change these answers

| If this happened | Which verdict moves |
| --- | --- |
| `android.ranging` UWB became documented-in-practice on API 31–35 devices, or its docs stopped saying "UWB is only available using Jetpack" | §4.2(1) — Jetpack's coverage argument weakens |
| Google shipped per-sample σ (or equivalent) into `androidx.core.uwb` | §4.2(3) loses its main reason; we could then print "±u" without `android.ranging` |
| Sensor fusion left alpha, or a device in our fleet reported `SensorFusionResult.PreciseEstimate` in decent indoor light | §5.4 — the walked baseline becomes the *no-camera* path rather than the primary one |
| A field measurement shows a phone compass is good to ≤1° indoors in a crowd | §5.2 — a polar fix like repo #4's becomes defensible, though still not self-diagnosing |
| Apple opened the accessory path to phones, or an OEM exposed NI-AP middleware hooks | §6.4 — the only change that would make an Apple initiator talk to an Android phone |
| `adb shell pm list features` on a second-hand A36-class device turned out to report `android.hardware.wifi.rtt` | §4.2(4) ordering — the NAN/degrade path gets a second rung on that family |

---

## 8. Verification appendix — what was run on this host

```
# repos — all five cloned --depth 1, SHA + date from `git log -1 --format=%H %ci`
nxp-uwb/UWBJetpackExample        b537e18cf23e49c93d4fc395c6b6a01319fdf0af  2026-02-10
ajayvamsee/Uwb-Library           499de19357cad0529607976d3c35fdcf99865036  2023-06-09
Sakuranda/DIY-UWB-Module         02fca7583b2614823ecdbbf88d5c2bf49ed2c9ef  2026-03-25
projectuniverse/uwb-indoor-...   596df919e94236f23bdc1b39e55b6c810070d1fd  2024-12-02
timliudev/uwb-tester             4c05fc6a30bc422ed129c191c70c77577fdd9c61  2026-05-22

# the falsification in §5.1
$ grep -riE "multilater|trilater|least.?squares|residual|jacobian|gauss|accuracy" --include=*.kt app/src
  (no output)
# 2.1 capability-gate absence
$ grep -rn "getRangingCapabilities\|isAzimuthal\|isElevation\|isDistance" UWBJetpackExample/.../*.java
  (no output)
# 2.2 licence-header removal
$ diff <(head -40 NXP/.../UwbDeviceConfigData.java) <(head -40 Uwb-Library/.../UwbDeviceConfigData.java)
  → "Copyright 2022 NXP" + Apache-2.0 block deleted, package renamed, "Created by Ajay Vamsee" added
$ grep -ri "copyright\|NXP" Uwb-Library/uwb/src/main/java   (no output)

# our simulator, both versions (§5.4), node v22.23.4
$ git show e9200d5:tools/ranging/motion_bearing_sim.mjs > /tmp/orig/motion_bearing_sim.mjs && node …
$ git show 39d7fbb:tools/ranging/motion_bearing_sim.mjs > /tmp/fixed/motion_bearing_sim.mjs && node …
  → straight walk: 95-100 % "ambiguous (refused)"; L 5+5 m @ σ 0.5 → 3.0° median / 7.9° p90 / 0 % ambiguous

# §5.2 chord table
$ node -e '2*d*Math.sin(dB*Math.PI/360)'   → table printed above

# Apple, iPhone 12 API is JS-rendered → docs JSON used; NI-AP spec retrieved as PDF and pdftotext'ed
$ curl -sS .../tutorials/data/documentation/nearbyinteraction/ninearbyaccessoryconfiguration.json
$ curl -sSL https://developer.apple.com/nearby-interaction/specification
  → 301/200 to idmsa.apple.com sign-in (verified; could not read the gated original)
$ pdftotext -layout ni-ap.pdf → §1 proprietary notice, §2.1, §2.3, §3.4.4, §3.5.1, §4.2.5 quoted above
```

**Not run, not claimed:** any UWB, NAN-RTT, BLE-CS, BLE-RSSI or GPS measurement; any build of any of the five
projects; any APK install; any iOS session; any read of the MFi-gated or sign-in-gated Apple documents beyond the
partner PDF copy quoted. The two hardware facts §4 rests on were supplied by the lead's on-device check, not
re-measured here.
