# Android UWB APIs, Hardware, Permissions, Cross-OS Interop & IMU Sensor Fusion

> **Task:** `5c4cc215` (Research-only — zero code, manifest, dependency, or protocol changes)  
> **Scope:** Android platform feasibility for optional peer-to-peer Ultra-Wideband (UWB) ranging, primary evidence on direct Android <-> iPhone UWB interoperability, and Android IMU fusion limits for radar smoothing. Feeds synthesis task `ca95ed54`.  
> **Baseline repo context:** `Linkup/android` currently targets `minSdk = 26`, `targetSdk = 35`, pure offline BLE GATT (`LinkUpBleService`, `foregroundServiceType="connectedDevice"`), and existing `CompassSensorTracker.kt`.

---

## 1. Executive Verdict for LinkUp

| Dimension | Android Reality | Implication for LinkUp |
|---|---|---|
| **Android-to-Android UWB** | **Supported** on UWB-equipped flagships (API 31+ via Jetpack `androidx.core.uwb`; API 36+ via unified `android.ranging.RangingManager`). Accuracy ~10–30 cm distance + AoA azimuth (where multi-antenna hardware exists). | Viable **optional enhancement** on supported Android flagship pairs, bootstrapped over LinkUp's existing BLE GATT link as the Out-of-Band (OOB) channel. |
| **Android <-> iPhone Direct UWB** | **NO official phone-to-phone path.** Shared IEEE 802.15.4z PHY does **not** yield OS-level interop. Apple `NINearbyPeerConfiguration` is closed Apple-to-Apple; `NINearbyAccessoryConfiguration` targets certified/embedded accessories, not ordinary third-party Android phones. | **Must NOT rely on UWB for cross-OS localization.** BLE RSSI + opt-in encrypted GPS (`a56a4791` / `LOW-1`) must remain the universal primary path. |
| **Hardware Coverage** | **Flagship-only (~10–20% of Android fleet).** Base Galaxy S24 (`SM-S921B`, Phone D) and Galaxy A36 (`SM-A366B`, Phone A) **do NOT have UWB chips**. | Must treat UWB as strictly optional (`required="false"`) with graceful fallback; requires acquiring two UWB-equipped Android flagships for live testing. |
| **IMU Fusion (`Accel+Gyro+Mag`)** | **Useful ONLY for smoothing / 1–3 s delta-yaw bridging** between valid UWB AoA fixes (`TYPE_GAME_ROTATION_VECTOR` / `TYPE_ROTATION_VECTOR`). | **Cannot** measure distance/range to a peer or track dead-reckoning position beyond a few seconds due to quadratic accelerometer drift and unknown peer movement. |

---

## 2. Android UWB APIs & Library Choices

Android exposes UWB to third-party (non-privileged) apps through **two public layers** (the low-level `android.uwb.UwbManager` system API introduced in Android 12/13 is `@SystemApi` and **not callable by normal Play/sideloaded apps**):

| API Layer | Artifact / Package | Min API Level | Status & Role | Key Classes / Capabilities |
|---|---|---|---|---|
| **Jetpack UWB** | `androidx.core.uwb:uwb` (`1.0.0-alpha08+` / `1.1.0-alpha*`) | **API 31 (Android 12)** | Primary public third-party API for Android 12–15; wraps vendor/Mainline UWB HAL (FiRa UCI) via Google Play Services / platform binder. | `UwbManager.createInstance(ctx)`, `UwbControllerSessionScope`, `UwbControleeSessionScope`, `RangingParameters`, `RangingCapabilities`, `RangingResult.RangingResultPosition` (`distance`, `azimuth`, `elevation`). |
| **Platform Ranging Module** | `android.ranging` + `android.ranging.uwb` | **API 36 (Android 16)** | Unified multi-radio ranging API (UWB, BLE Channel Sounding, Wi-Fi NAN RTT, BLE RSSI, plus Wi-Fi Proximity in Android 17 / API 37). Supports built-in OOB (`RANGING_SESSION_OOB`) or raw/custom OOB (`RANGING_SESSION_RAW`). | `RangingManager`, `RangingCapabilitiesCallback`, `RangingPreference`, `UwbRangingParams.Builder`, `UwbComplexChannel`, `UwbRangingCapabilities`. |
| **System UWB API** | `android.uwb.*` (`@SystemApi`) | API 31+ (Mainline module in API 33+) | **Privileged / OEM / platform apps only** (requires signature/privileged permissions such as `UWB_PRIVILEGED`). Not usable by LinkUp. | Direct FiRa UCI / CCC session control. |

### Compatibility with LinkUp (`minSdk = 26`, `targetSdk = 35`)
- LinkUp supports Android 8.0+ (`minSdk = 26`). Any future optional UWB integration **must**:
  1. Declare `<uses-feature android:name="android.hardware.uwb" android:required="false" />` so non-UWB phones are not excluded from install.
  2. Gate all UWB calls behind `Build.VERSION.SDK_INT >= Build.VERSION_CODES.S` (API 31) AND runtime `packageManager.hasSystemFeature(PackageManager.FEATURE_UWB)` AND `UwbManager` availability flow checks.
  3. On API 36+ (Android 16/17), `android.ranging.RangingManager` becomes available as the long-term unified replacement; `androidx.core.uwb` remains required to cover Android 12–15 devices (including flagship Pixel 6–9 Pro / Galaxy S22–S25 Ultra devices not yet on API 36).
- **Capabilities vary by handset:** Apps must inspect `RangingCapabilities` at runtime (`isDistanceSupported`, `isAzimuthalAngleSupported`, `isElevationAngleSupported`, `isBackgroundRangingSupported`, supported channels & config IDs). Not every UWB Android phone supports elevation AoA, and AoA field-of-view/accuracy degrades sharply outside the antenna boresight cone (typically ±45°–60°).

---

## 3. Hardware & Chipset Availability + Concrete Test Devices

Unlike Apple (which shipped U1/U2 across nearly every iPhone since iPhone 11), Android UWB is **strictly limited to select flagship Plus/Ultra/Pro/Fold SKUs** using FiRa-compliant chipsets (primarily **NXP Trimension SR1xx/SR2xx** and **Qorvo DW3xxx / QM35xxx**).

### Current LinkUp Fleet Check (Important)
- **Phone A — Samsung Galaxy A36 (`SM-A366B`, Android 15):** **NO UWB hardware.**
- **Phone D — Samsung Galaxy S24 base (`SM-S921B`, Android 17):** **NO UWB hardware** (Samsung omits UWB on base S21/S22/S23/S24/S25/S26 models).
- **Consequence:** None of the team's currently attached Android devices can run live UWB hardware tests.

### Concrete UWB-Equipped Android Test Devices
| Family | UWB-Equipped Models (Distance + AoA) | Models WITHOUT UWB (Common Traps) |
|---|---|---|
| **Samsung Galaxy S** | S21+/Ultra, S22+/Ultra, S23+/Ultra, **S24+ / S24 Ultra**, **S25+ / S25 Ultra / S25 Edge**, S26+/Ultra | Base S21, S22, S23, **S24**, **S25**, S26; all FE models; all Galaxy A-series (incl. **A36**) |
| **Samsung Galaxy Z** | Z Fold 2 / 3 / 4 / 5 / 6 / 7 (Flip series generally lacks UWB on older gens; verify per SKU via `FEATURE_UWB`) | Galaxy Z Flip 3 / 4 / 5 / 6 (varies/absent on most Flip SKUs — never assume) |
| **Google Pixel** | **Pixel 6 Pro**, **Pixel 7 Pro**, **Pixel 8 Pro**, **Pixel 9 Pro / 9 Pro XL / 9 Pro Fold** (and newer Pro/Fold) | Pixel 6 / 6a, 7 / 7a, 8 / 8a, 9 / 9a (all non-Pro / "a" models lack UWB) |
| **Motorola** | Edge 50 Ultra, select Razr Ultra/Plus flagships | Non-Ultra Edge / Moto G series |

**Recommended minimum Android UWB test pair** (for any future UWB prototype):
1. **Google Pixel 8 Pro or Pixel 9 Pro** (reference AOSP/Mainline UWB stack + Qorvo/NXP UCI compliance)
2. **Samsung Galaxy S24 Ultra or S25 Ultra** (largest real-world Android UWB OEM stack, catches Samsung-specific HAL/OOB/AoA quirks)

---

## 4. Permissions, Runtime Flows & Foreground/Background Restrictions

### Manifest & Runtime Permissions
| Android Version | Required UWB Permission | Permission Group / Behavior |
|---|---|---|
| **API 31–35 (Android 12–15)** (`androidx.core.uwb`) | `android.permission.UWB_RANGING` | Dangerous runtime permission in the **`NEARBY_DEVICES`** group (no location permission required strictly for UWB itself, though BLE OOB needs `BLUETOOTH_SCAN`/`BLUETOOTH_CONNECT` on API 31+). |
| **API 36+ (Android 16+)** (`android.ranging`) | `android.permission.RANGING` | Unified runtime permission under `NEARBY_DEVICES` covering UWB, BLE Channel Sounding, Wi-Fi RTT, BLE RSSI. *(Note: UWB Downlink-TDoA in API 37+ requires `ACCESS_FINE_LOCATION` / `ACCESS_BACKGROUND_LOCATION` because DL-TDoA reveals fixed-anchor infrastructure position, not peer-to-peer distance.)* |

### Runtime Flow & Failure Modes
1. Check `Build.VERSION.SDK_INT >= 31` + `hasSystemFeature(FEATURE_UWB)`.
2. Check UWB system toggle (users can disable UWB in **Settings -> Connected devices -> Connection preferences -> Ultra-Wideband (UWB)**; on many devices, **Airplane Mode also disables UWB unless the user manually re-enables UWB in settings**, analogous to Bluetooth!).
   - **Festival Airplane-Mode Caveat:** Verify per OEM whether toggling Airplane Mode turns UWB off and whether it can be re-enabled independently like BLE. (On Pixel/Samsung, UWB often tracks Airplane Mode and must be checked via `UwbManager` availability state, which reports unavailable/disabled.)
3. Request `UWB_RANGING` (or `RANGING` on API 36+) at runtime only when user opts into precision peer finding.
4. Handle `UwbServiceNotAvailableException` / `UwbHardwareNotAvailableException` / `UwbSystemCallbackException` cleanly -> fall back immediately to BLE RSSI + opt-in GPS.

### Foreground vs. Background Restrictions
- **Foreground default:** On Android 12–16, third-party UWB ranging sessions are **intended for foreground use** (while the Radar/Finder UI is active). When the app moves to the background, Android may suspend or terminate the UWB session unless:
  1. Hardware/platform reports `RangingCapabilities.isBackgroundRangingSupported == true`, **AND**
  2. The app runs an active **Foreground Service** (Android 14+ typed FGS; `connectedDevice` covers BLE OOB + connected peer sessions, though OEM policies still throttle or pause background UWB to protect battery — UWB active ranging draws ~50–150 mW, significantly higher than BLE scanning).
- **Recommendation for LinkUp:** Keep UWB **strictly foreground-only** (active only while the user holds the Friend Finder / Radar screen open for a specific selected friend, auto-stopped in `onStop()` or after a timeout, e.g., 2–5 min). This eliminates background FGS crash risks on Android 14–17 and preserves festival battery life.

---

## 5. Session Setup, Provisioning & Out-of-Band (OOB) Negotiation

UWB does **not** perform peer discovery on its own; both devices **must** exchange session parameters over an **Out-of-Band (OOB)** channel first. LinkUp already maintains direct BLE GATT sessions between paired peers, making BLE GATT the natural OOB transport.

### Required OOB Handshake (`androidx.core.uwb` / FiRa UCI)
1. **Role Assignment (`Controller` vs. `Controlee`):** Exactly one device acts as `Controller` (selects `UwbComplexChannel`, `sessionId`, `sessionKeyInfo`, ranging config) and the other acts as `Controlee`. Deterministic tie-break from LinkUp's existing 8-byte `user_id` (e.g., lexicographically higher `user_id` = Controller) avoids race conditions.
2. **Dynamic Randomized UWB Addresses:** Android randomizes `localAddress` (`UwbAddress`, 2-byte short or 8-byte extended) per session scope for privacy. **Never hardcode addresses** — each phone creates its session scope first, reads `sessionScope.localAddress`, and transmits it to the peer over BLE GATT.
3. **FiRa Configuration Profile (`uwbConfigId`):**
   - `CONFIG_UNICAST_DS_TWR` (`ID = 1`, Double-Sided Two-Way Ranging, Static STS, 240 ms default slot): simplest 1-to-1 friend finder profile.
   - `CONFIG_MULTICAST_DS_TWR` (`ID = 2`): one-to-many (1 Controller + multiple Controlees) if tracking a small group simultaneously.
   - `CONFIG_PROVISIONED_UNICAST_DS_TWR` (`ID = 4` / `5` / `6`): replaces Static STS with **128-bit Provisioned STS** (`sessionKeyInfo`) derived from a shared pairwise secret (e.g., X25519 + HKDF from `a56a4791`'s QR `&pk=` extension) to prevent distance-spoofing / unauthorized ranging.
4. **Complex Channel (`UwbComplexChannel`):** Controller chooses `(channel, preambleIndex)` — typically **Channel 9** (`7987.2 MHz`, widest worldwide regulatory support including EU/US/JP/CN) or **Channel 5** (`6489.6 MHz`, restricted in some regions), with preamble index `9–12`.
5. **Festival Crowd & Range Reality:**
   - **Line-of-sight range:** ~10–40 m (occasionally up to ~50–80 m in open air).
   - **Dense human body attenuation (100k festival crowd):** 6.5–8 GHz UWB pulses attenuate heavily through human water content (~10–25 dB per torso). In a packed crowd, non-line-of-sight (NLOS) reflections degrade both distance (positive bias) and AoA (multipath azimuth error), often dropping effective usable range to **5–15 m** unless phones are held above shoulder/head height.

---

## 6. Regional & Regulatory Variability

UWB operates as an ultra-wide-bandwidth underlay (>500 MHz per channel) overlapping sensitive aviation, satellite, and radio-astronomy bands; Android firmware enforces national rules via **country-code geofencing** (MCC/Wi-Fi country code -> HAL regulatory table):

| Region / Regulator | Governing Rule | Allowed Band / Channels | Key Operational Constraint |
|---|---|---|---|
| **EU / Romania (ETSI / ANCOM)** | ETSI EN 302 065 / ECC Decision (06)04 | **6.0 – 8.5 GHz** (Channel 5 @ 6.5 GHz, Channel 9 @ 8.0 GHz) | Outdoor handheld peer-to-peer UWB is permitted; fixed outdoor infrastructure restricted. **Channel 9** is safest global default. |
| **United States (FCC)** | 47 CFR Part 15 Subpart F | 3.1 – 10.6 GHz (Ch 5 & Ch 9) | Handheld P2P permitted; no fixed outdoor UWB infrastructure. |
| **Japan (MIC)** | MIC UWB technical regs | High band (7.25–10.25 GHz; **Ch 9**, Ch 5 restricted outdoors) | Firmware restricts Channel 5 outdoors -> default to **Channel 9**. |
| **China (MIIT / SRRC)** | MIIT Notice No. 77 (2024) | 7163 – 8812 MHz (**Ch 9** only; Ch 5 disallowed) | Strict exclusion zones near airports/radio astronomy; CMIIT certification required. |
| **Restricted / Unapproved Countries** | Local telecom bans (e.g., Russia, Indonesia, parts of LATAM/Middle East historically) | UWB disabled in firmware | Android UWB HAL disables the radio completely when country code maps to a restricted region. |

**Offline / Airplane-Mode Country-Code Risk:** Android's UWB Mainline stack requires a valid regulatory country code before enabling TX. If a device boots fresh in Airplane Mode with no cached MCC/Wi-Fi country code, the UWB HAL may refuse to start ranging (`COUNTRY_CODE_ERROR` / unavailable) until a country code is observed! Always verify `UwbManager` availability and fall back seamlessly to BLE.

---

## 7. Direct Android <-> iPhone UWB Interoperability (Primary Evidence)

> **CRITICAL DISTINCTION:** Sharing the **IEEE 802.15.4z** physical layer and belonging to the **FiRa Consortium** / **CCC** does **NOT** mean an ordinary Android app and an ordinary iOS app can range directly phone-to-phone.

### Evidence Breakdown by Mechanism

| Path | Standards Shared | Can Ordinary Android App <-> Ordinary iPhone App Range Directly? | Primary Evidence & Technical Reason |
|---|---|---|---|
| **1. Apple `NINearbyPeerConfiguration` (iPhone-to-iPhone) <-> Android `androidx.core.uwb` / `RangingManager`** | IEEE 802.15.4z PHY only | **NO (Definitive)** | Apple's `NINearbyPeerConfiguration` uses opaque, signed/encrypted `NIDiscoveryToken` blobs managed internally by iOS (`NearbyInteraction.framework`). Apple publishes **no** wire specification for peer tokens and **no** way to supply raw FiRa parameters (`sessionId`, `UwbComplexChannel`, `UwbAddress`, STS keys) into `NINearbyPeerConfiguration`. Android's `androidx.core.uwb` / `android.ranging` cannot generate or parse `NIDiscoveryToken`. |
| **2. Apple `NINearbyAccessoryConfiguration` (NI-AP) <-> Android Phone acting as "Accessory"** | IEEE 802.15.4z + FiRa UCI-aligned DS-TWR (`CONFIG_ID_1`, Ch 9) | **UNSUPPORTED / UNVERIFIED — DO NOT RELY ON THIS** | Apple's `NINearbyAccessoryConfiguration` accepts an `AccessoryConfigurationData` binary struct defined in Apple's *Nearby Interaction Accessory Protocol Specification* (intended for embedded UWB accessories like NXP/Qorvo tags, requiring a specific BLE/OOB handshake + `NISession.delegate` shareable config back to the accessory). **Key gaps & explicit uncertainties:**<br>1. **Android `androidx.core.uwb` does NOT expose all low-level NI-AP fields** (exact `uwb_config_data` framing, Apple-specific slot/timing parameters, or vendor-specific STS/sub-session options) needed to reliably emulate a certified NI-AP accessory across arbitrary Android OEMs.<br>2. **Android 16 (`android.ranging`)** mentions OOB interoperability improvements for accessories/ecosystems, and community/vendor PoCs exist between **dedicated embedded chips** (Qorvo DWM3001CDK / NXP SR150 running dual NI-AP + FiRa firmware) and phones — **NOT** as a supported, documented, production-reliable ordinary-Android-phone <-> ordinary-iPhone API.<br>3. **App Store / MFi & OS breakage risk:** Even if an undocumented byte-level hack briefly matched a specific iOS + Pixel firmware pair via `NINearbyAccessoryConfiguration`, Apple does not support phone-to-phone use of `NINearbyAccessoryConfiguration` and may break or reject it at any iOS update.<br>**Uncertainty marker:** *No primary Apple or Google official documentation confirms supported direct phone-to-phone ranging between stock Android and stock iOS third-party apps as of current Android 16/17 and iOS SDKs. Any claim otherwise must be treated as unverified until proven on physical Android + iPhone hardware and checked against Apple App Review / MFi rules.* |
| **3. CCC Digital Key (Automotive)** | CCC Digital Key 3.0 + FiRa | **N/A for P2P apps** | Works cross-platform only between a phone's Secure Element/Wallet (`CarKey` / `Android Digital Car Key` privileged APIs) and a vehicle's UWB anchors — not exposed to third-party social/festival apps. |
| **4. External Dual-Profile UWB Hardware Bridge (e.g., Qorvo DW3xxx / NXP SR1xx tag)** | Dual firmware: Apple NI-AP + FiRa | **Out of Scope for LinkUp v1** | Works by pairing a third-party UWB tag/dongle to a phone, violating LinkUp's **zero external hardware** constraint. |

### Conclusion for Cross-OS Interop
- **iPhone <-> iPhone:** Apple Nearby Interaction (`NINearbyPeerConfiguration`) works natively (to be detailed in Ania's iOS report `77c13d02`).
- **Android flagship <-> Android flagship (both with UWB):** `androidx.core.uwb` (API 31+) / `android.ranging` (API 36+) works natively over LinkUp's BLE GATT OOB link.
- **Android <-> iPhone:** **Zero supported direct UWB path.** Cross-OS friend localization **must** stay on LinkUp's BLE RSSI proximity radar + opt-in E2EE GPS bearing (`a56a4791` / `LOW-1`).

---

## 8. Android IMU Sensor Fusion for Radar Direction Smoothing & Short-Term Extrapolation

When UWB AoA updates arrive at ~2–5 Hz (or pause briefly for 1–3 s due to human-body NLOS occlusion in a festival crowd), Android's IMU sensors can **smooth the radar arrow and track the local user's own phone rotation**, keeping the arrow locked smoothly to the peer's last known direction.

### 8.1 Coordinate Frames & Transforms
Three coordinate frames must stay explicitly separated:
1. **Android Device Sensor Frame (`D`):** Right-handed, fixed to physical phone body (portrait natural orientation): `+X` right, `+Y` up along screen, `+Z` out of the screen toward the user.
2. **World East-North-Up Frame (`W`, ENU):** `+X_w` East, `+Y_w` Magnetic North (or True North after adding `android.hardware.GeomagneticField.getDeclination()`, ~+6.5°E in Romania/Costinești), `+Z_w` Up (opposite gravity).
3. **UWB Peer Measurement Frame (`U`):** Reported by `RangingResultPosition` as `(distance_m, azimuth_deg, elevation_deg)` **relative to the device's physical frame `D`** (azimuth = 0° straight ahead along device boresight, typically `+Y` or `-Z` depending on OEM antenna calibration; verify sign/zero convention per device!).

#### Transform Pipeline (Avoiding Gimbal Lock & Screen-Tilt Flips)
- **Convert UWB AoA to a world-anchored unit bearing vector** at each valid UWB fix `t_k`:
  1. Build 3D peer unit vector in device frame `v_D` from UWB `(azimuth, elevation)`.
  2. Obtain current device-to-world rotation matrix `R_{D->W}` via `SensorManager.getRotationMatrixFromVector(R, rotVec)` (3×3 matrix).
  3. Rotate into world frame: `v_W(t_k) = R_{D->W}(t_k) * v_D(t_k)`.
- **Smooth & extrapolate between UWB fixes (`t_k < t < t_{k+1}`):**
  1. Instead of relying on noisy magnetometer heading during a 0.2–3 s window, track local device rotation delta `ΔR(t_k -> t)` using **`Sensor.TYPE_GAME_ROTATION_VECTOR`** (gyroscope + accelerometer, **magnetometer-free** — immune to festival stage steel trusses, subwoofers, and power cables!).
  2. Project the anchored direction back into the current screen frame: `v_D(t) = ΔR(t_k -> t)^T * v_D(t_k)` -> render smooth 60 fps arrow azimuth without magnetic jitter!
- **Display & Upright-Tilt Remapping (`SensorManager.remapCoordinateSystem`):**
  - If extracting Euler azimuth (`getOrientation`) for a flat compass UI, you **must** remap for display rotation (`Surface.ROTATION_0/90/180/270`) AND when the user holds the phone upright/tilted (>45° pitch, looking through the top edge like a radar/AR finder), remap `(AXIS_X, AXIS_Z)` so the azimuth does not suffer a 180° gimbal flip near vertical!
  - **Gap noted in existing `CompassSensorTracker.kt` (no code edited):** LinkUp's current `CompassSensorTracker.kt` calls `getOrientation(rotMatrix, orientation)` directly without `remapCoordinateSystem(...)`, without `onAccuracyChanged` gating (`SENSOR_STATUS_UNRELIABLE`), and without `GeomagneticField` declination. Those are clean future hardening items when `LOW-1` / UWB is implemented.

### 8.2 Sensor Selection & Power Trade-Offs
| Sensor Constant | Hardware Used | Strengths | Weaknesses / Limits | Best Role |
|---|---|---|---|---|
| `Sensor.TYPE_GAME_ROTATION_VECTOR` | Accel + Gyro (**no Mag**) | Low latency, smooth 60–100 Hz, **immune to stage magnetic interference**, zero yaw jumps | Arbitrary yaw origin (not north-aligned); yaw drifts ~0.5–3°/min from gyro bias | **Best for short-window (0.1–5 s) UWB AoA bridging** and smooth arrow rotation between fixes |
| `Sensor.TYPE_ROTATION_VECTOR` | Accel + Gyro + Mag | True/Magnetic North referenced, low latency | Subject to hard/soft-iron magnetic distortion near festival stages/speakers (20–60° static heading errors!) | World-frame compass / GPS bearing arrow (`LOW-1`) when `accuracy >= MEDIUM` |
| `Sensor.TYPE_GEOMAGNETIC_ROTATION_VECTOR` | Accel + Mag (no Gyro) | Lower battery draw | Noisy, sluggish, unusable for fast smoothing | Low-power fallback only on budget phones lacking a hardware gyro |
| `Sensor.TYPE_GYROSCOPE_UNCALIBRATED` | Raw Gyro + estimated bias | Direct angular velocity `rad/s` for custom EKF | Requires manual bias estimation & quaternion integration | Unnecessary unless building a custom full EKF |

### 8.3 Calibration, Drift & Why IMU Alone Cannot Measure Peer Range or Position
1. **Calibration & Magnetic Interference:** Magnetometers require figure-8 calibration (`SensorEventListener.onAccuracyChanged` returning `SENSOR_STATUS_ACCURACY_HIGH` / `MEDIUM`). Near festival sound systems, metal barricades, or phone cases with MagSafe magnets, magnetometer bias can exceed **30–90°** with `SENSOR_STATUS_UNRELIABLE`. Always gate compass confidence on accuracy status and smooth circularly (quaternion SLERP or circular EMA).
2. **Gyroscope Bias Drift:** Smartphone MEMS gyroscopes exhibit bias instability of ~`0.01–0.05 rad/s` (~`0.5–3°/s` uncalibrated, `~0.1–0.5°/s` calibrated). Over a 2 s UWB occlusion, integrated yaw error is `<1°` (excellent!). Over 2 minutes without UWB/mag correction, yaw drifts `10–60°` (unusable).
3. **Why IMU Alone CANNOT Determine Peer Range or Maintain Reliable Position:**
   - **Zero peer observability:** An IMU only senses **ego-motion** (proper acceleration and angular rate of *this* phone). It receives **zero physical signal** from the remote friend's phone — it cannot measure initial distance, cannot detect whether the friend is standing still or walking away at 1.5 m/s, and cannot compute absolute bearing to another device.
   - **Quadratic position error (Double Integration Divergence):** Even for ego-displacement alone, consumer MEMS accelerometers have residual gravity-leakage and bias errors of `a_err ≈ 0.05 – 0.20 m/s²` (a `0.5°` tilt error leaks `g * sin(0.5°) ≈ 0.085 m/s²` into horizontal acceleration!). Integrating twice gives:
     $$\Delta p(t) = \frac{1}{2} a_{\text{err}} t^2$$
     - At `t = 5 s`: `0.6 – 2.5 m` error
     - At `t = 10 s`: `2.5 – 10 m` error
     - At `t = 30 s`: `22 – 90 m` error
     - At `t = 60 s`: `90 – 360 m` error
   - **Therefore:** IMU fusion MUST be restricted strictly to **rotational smoothing / 1–3 s angular extrapolation** of a valid UWB (or GPS) bearing, with an explicit staleness UI indicator and fallback to BLE RSSI proximity bucket once UWB fixes age past ~3–5 s.

---

## 9. Primary Official Documentation & Standards References

1. **Android Ultra-Wideband (UWB) Developer Guide:**  
   `https://developer.android.com/develop/connectivity/uwb`
2. **Jetpack `androidx.core.uwb` API Reference (`UwbManager`, `RangingParameters`, `RangingCapabilities`, `RangingResult`):**  
   `https://developer.android.com/reference/kotlin/androidx/core/uwb/package-summary`
3. **Android 16+ Unified Ranging Module (`android.ranging`, `RangingManager`, `UwbRangingParams`, `android.permission.RANGING`):**  
   `https://developer.android.com/develop/connectivity/ranging`  
   `https://developer.android.com/reference/android/ranging/RangingManager`  
   `https://developer.android.com/reference/android/ranging/uwb/UwbRangingParams`
4. **Android AOSP UWB HAL / FiRa UCI Architecture:**  
   `https://source.android.com/docs/core/connect/uwb`
5. **Android Motion & Position Sensors (`TYPE_ROTATION_VECTOR`, `TYPE_GAME_ROTATION_VECTOR`, `SensorManager.remapCoordinateSystem`, `GeomagneticField`):**  
   `https://developer.android.com/develop/sensors-and-location/sensors/sensors_position`  
   `https://developer.android.com/develop/sensors-and-location/sensors/sensors_motion`  
   `https://developer.android.com/reference/android/hardware/SensorManager`
6. **Android `UWB_RANGING` & `RANGING` Permissions + Foreground Service Types (Android 14+):**  
   `https://developer.android.com/reference/android/Manifest.permission#UWB_RANGING`  
   `https://developer.android.com/develop/background-work/services/fgs/service-types`
7. **Apple Nearby Interaction (`NINearbyPeerConfiguration` vs `NINearbyAccessoryConfiguration`):**  
   `https://developer.apple.com/documentation/nearbyinteraction/ninearbypeerconfiguration`  
   `https://developer.apple.com/documentation/nearbyinteraction/ninearbyaccessoryconfiguration`  
   `https://developer.apple.com/nearby-interaction/`
8. **Standards & Regulatory References:**  
   - **FiRa Consortium (UCI / MAC / PHY over IEEE 802.15.4z):** `https://www.firaconsortium.org/discover/specifications`
   - **EU ETSI EN 302 065 (6.0–8.5 GHz UWB):** `https://www.etsi.org/standards`
   - **US FCC 47 CFR Part 15 Subpart F (UWB):** `https://www.ecfr.gov/current/title-47/chapter-I/subchapter-A/part-15/subpart-F`
