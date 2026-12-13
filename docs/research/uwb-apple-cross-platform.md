# Research Report: Apple Nearby Interaction & Android–iPhone UWB Compatibility (`77c13d02`)

**Status:** Research-only report (no code, BLE protocol, dependencies, entitlements, or app behavior modified).
**Task:** `77c13d02` (iOS & cross-platform half of UWB localization research; feeds final synthesis `ca95ed54` alongside Android report `5c4cc215` / `docs/research/uwb-android.md`).
**Scope:** Apple `NearbyInteraction` framework, iPhone U1/U2 hardware & OS limits, direct Android–iPhone UWB interoperability evidence, accessory/bridge options, iOS `CoreMotion` IMU fusion limits, and concrete test hardware.

---

## 1. Executive Verdict

1. **Direct iPhone ↔ Android phone-to-phone UWB ranging is NOT supported** for ordinary third-party iOS (`NearbyInteraction`) and Android (`androidx.core.uwb` / `android.ranging`) apps. Shared IEEE 802.15.4z / FiRa PHY silicon does **not** grant application-level interoperability because Apple's `NINearbyPeerConfiguration` only accepts opaque Apple-generated `NIDiscoveryToken` objects, and `NINearbyAccessoryConfiguration` requires Apple's MFi-licensed **Nearby Interaction Accessory Protocol** over BLE — which Android phones do not implement.
2. **iPhone ↔ iPhone UWB works cleanly** via `NINearbyPeerConfiguration` (foreground-only by default; iOS 18.4+ adds Live Activity background ranging), delivering ~10–15 m range on U1 (iPhone 11–14) and up to ~60 m line-of-sight Extended Distance Measurement on U2 (iPhone 15–16, excluding iPhone 16e).
3. **Cross-platform UWB is only possible via a dedicated UWB hardware accessory/bridge** (e.g., Qorvo DWM3001C / NXP Trimension SR150 + BLE MCU running dual-stack firmware: Apple NI Accessory Protocol for iOS + FiRa UCI for Android). That solves **phone-to-tag / phone-to-beacon** localization, not phone-to-phone friend finding without extra hardware.
4. **iOS IMU fusion (`CoreMotion`)** is valuable for **60 Hz arrow orientation smoothing** between valid ranging updates (100–500 ms), but **cannot** measure peer distance or maintain stable position (accelerometer double-integration error grows quadratically as `½ · b · t²`).
5. **LinkUp recommendation:** Treat UWB as an **optional iPhone-to-iPhone precision tier** only if desired later; for cross-platform iPhone ↔ Android friend localization, use **opt-in direct AEAD-encrypted GPS sharing** (`docs/notes/friend-location-sharing.md`, `LOW-1`) outdoors + **BLE RSSI warmer/colder fallback** at close range / indoors.

---

## 2. Apple Nearby Interaction APIs, Hardware & OS Requirements

### 2.1 Core Framework Surface (`import NearbyInteraction`)

| API / Symbol | Min iOS | Role & Behavior |
| --- | --- | --- |
| `NISession` / `NISessionDelegate` | iOS 14.0 | Manages a UWB ranging session; exposes local `discoveryToken: NIDiscoveryToken?` and static `deviceCapabilities: NIDeviceCapability`. |
| `NIDiscoveryToken` | iOS 14.0 | Opaque, ephemeral per-session token (`NSSecureCoding`); must be serialized (`NSKeyedArchiver`) and exchanged **out-of-band** (e.g., BLE, Multipeer Connectivity, or network) before calling `session.run(config)`. Rotates on every new `NISession`. |
| `NINearbyPeerConfiguration` | iOS 14.0 | **Apple-device-to-Apple-device** peer ranging (iPhone ↔ iPhone, iPhone ↔ Apple Watch). Initialized solely with another Apple device's `NIDiscoveryToken`. |
| `NINearbyAccessoryConfiguration` | iOS 15.0 | **iPhone-to-third-party-UWB-accessory** ranging. Initialized with `AccessoryConfigurationData` read over BLE per Apple's Nearby Interaction Accessory Protocol (MFi). |
| `NINearbyObject` | iOS 14.0 | Delivered via `session(_:didUpdate:)`. Exposes `distance: Float?` (meters), `direction: simd_float3?` (unit 3D vector in device frame; `nil` when out of antenna FOV or obstructed), `horizontalAngle: Float?` (iOS 16+), and `verticalDirectionEstimate` (iOS 16+). |
| `isCameraAssistanceEnabled` | iOS 16.0 | Opt-in ARKit visual-inertial fusion (`NINearbyPeerConfiguration` & `NINearbyAccessoryConfiguration`). Expands direction-finding beyond the narrow rear UWB antenna FOV and stabilizes azimuth/elevation while moving. Requires camera permission (`NSCameraUsageDescription`). |
| `NIDeviceCapability` | iOS 16.0 / 17.0 | Runtime feature flags: `supportsPreciseDistanceMeasurement`, `supportsDirectionMeasurement`, `supportsCameraAssistance` (iOS 16+), and `supportsExtendedDistanceMeasurement` (iOS 17+). |
| `isExtendedDistanceMeasurementEnabled` | iOS 17.0 | Unlocks U2 long-range ranging when **both** local `NISession.deviceCapabilities` and peer `NIDiscoveryToken.deviceCapabilities` report `supportsExtendedDistanceMeasurement == true`. |

### 2.2 Supported iPhone Hardware & Silicon

| Generation | UWB Silicon | Models | Practical Range & Capabilities |
| --- | --- | --- | --- |
| **Gen 1** | **Apple U1** | iPhone 11, 12, 13, 14 families (standard, mini, Plus, Pro, Pro Max) | ~10–15 m line-of-sight; distance + azimuth/direction (rear-facing FOV, improved with iOS 16+ Camera Assistance). |
| **Gen 2** | **Apple U2** | iPhone 15, 16 families (standard, Plus, Pro, Pro Max) | Up to ~60 m line-of-sight outdoors via **Extended Distance Measurement** (requires U2 on *both* ends + iOS 17+). |
| **No UWB** | **None** | **iPhone SE (2nd & 3rd gen), iPhone 16e**, iPhone XR/XS and older, all iPads | `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement == false`. Must gracefully fall back to GPS/RSSI. |

### 2.3 Session Lifecycle, Permissions & Background Limits

- **Required `Info.plist` keys:**
  - `NSNearbyInteractionUsageDescription` (mandatory; triggers first-run system permission alert for relative distance/direction sharing).
  - `NSCameraUsageDescription` (required if `isCameraAssistanceEnabled = true`; already present in LinkUp for QR scanning).
- **Peer-to-Peer (`NINearbyPeerConfiguration`) Background Limits:**
  - **Foreground-only by default:** As soon as the app enters the background, iOS suspends the `NISession` and invokes `sessionWasSuspended(_:)`. If backgrounded long enough, iOS invalidates the session (`didInvalidateWith:`) and notifies the peer with `NINearbyObject.RemovalReason.timeout`. On returning to foreground, the app must wait for `sessionSuspensionEnded(_:)` and explicitly re-call `session.run(config)`.
  - **iOS 18.4+ Live Activity exception:** Starting in iOS 18.4, an app may continue background ranging with supported peers/accessories *if* it starts an active **Live Activity** (`ActivityKit`) when transitioning to the background, keeping a visible system indicator on the Lock Screen / Dynamic Island.
- **Accessory (`NINearbyAccessoryConfiguration`) Background Support:**
  - Starting in **iOS 16**, apps declaring `UIBackgroundModes` (`nearby-interaction` + `bluetooth-central`) can range with paired MFi UWB accessories in the background (hands-free unlock / proximity triggers) using the BLE-bonded accessory protocol flow.

---

## 3. Direct Android–iPhone UWB Interoperability Analysis

### 3.1 Why Direct Phone-to-Phone Ranging Does Not Work

Both modern iPhones (U1/U2) and UWB-capable Android flagships (Pixel Pro, Samsung Galaxy Ultra/Plus) use IEEE 802.15.4z HRP-UWB physics (DS-TWR on Channels 5 / 9). **However, shared PHY standards do NOT yield app-level phone-to-phone interoperability:**

1. **`NINearbyPeerConfiguration` is closed to non-Apple peers (Vendor-Specific):**
   - `NINearbyPeerConfiguration(peerToken:)` accepts only an `NIDiscoveryToken` produced by another Apple `NISession`.
   - Apple does **not** expose raw FiRa UCI session parameters (Session ID, UWB channel, preamble code index, Static STS IV, Vendor ID, responder MAC address) to third-party iOS apps. An Android app using `androidx.core.uwb` or Android 16's `android.ranging` cannot produce a valid `NIDiscoveryToken` and cannot read Apple's internal session config.
2. **`NINearbyAccessoryConfiguration` is not a phone-to-phone bridge (Vendor-Specific, MFi):**
   - `NINearbyAccessoryConfiguration` expects a third-party accessory implementing Apple's **Nearby Interaction Accessory Protocol** over BLE GATT (exposing Apple's Accessory Configuration Data, accepting Apple's `ShareableConfigurationData` config blob dictated by the iPhone, and driving a FiRa-aligned UWB chip with Apple's exact static STS / Vendor ID parameters).
   - Android's public UWB APIs (`androidx.core.uwb`, `android.ranging`) do **not** allow an ordinary Android app to emulate an Apple MFi Nearby Interaction accessory responder or accept arbitrary Apple `ShareableConfigurationData` blobs, and Apple's Accessory Protocol specification is restricted under the MFi program for hardware accessories.

### 3.2 Comparison of Approaches (Vendor-Specific vs. Standards-Based)

| Approach | Interoperability Scope | Standard vs. Vendor-Specific | Extra Hardware | Festival Suitability for LinkUp |
| --- | --- | --- | --- | --- |
| **1. Direct iPhone ↔ iPhone (`NINearbyPeerConfiguration`)** | Apple U1/U2 ↔ Apple U1/U2 only | **Vendor-specific (Apple)** | None | High precision (< 15 m U1, < 60 m U2) for iPhone-only pairs; **0% coverage for iPhone ↔ Android** or iPhone SE/16e. |
| **2. Direct Android ↔ Android (`androidx.core.uwb` / `android.ranging`)** | UWB Android ↔ UWB Android only | **Standards-based (FiRa UCI / IEEE 802.15.4z)** | None | Fragmented Android hardware (mostly Pixel Pro / Galaxy Ultra); **0% coverage for iPhone ↔ Android**. |
| **3. Direct iPhone ↔ Android phone-to-phone** | **Not supported** | Blocked by closed Apple NI peer token vs. FiRa UCI mismatch | N/A | **Not viable.** |
| **4. Dual-stack UWB Accessory / Bridge** (e.g., Qorvo DWM3001C / NXP SR150 + nRF52 BLE MCU) | iPhone ↔ Accessory **AND** Android ↔ Accessory | **Hybrid:** Apple NI Accessory Protocol (**vendor-specific, MFi**) + FiRa UCI (**standards-based**) on shared IEEE 802.15.4z PHY | **Yes** (dedicated UWB tag/beacon per person or stage) | Viable for fixed stage beacons or festival-issued UWB wristbands/totems; impractical for bring-your-own-phone attendees. |
| **5. Opt-in Direct AEAD GPS + Compass (`LOW-1`) + BLE RSSI Fallback** | **All iPhones ↔ All Androids** (incl. non-UWB phones) | **Standards-based (GNSS + BLE GATT + X25519/AES-GCM)** | None | **Best fit for LinkUp:** works 100% offline in Airplane Mode across every iOS & Android phone at 10–100+ m outdoors, with RSSI fallback < 10 m / indoors. |

---

## 4. iOS IMU Fusion (`CoreMotion`) for Smoothing & Extrapolation

### 4.1 What IMU Fusion *Can* Do (Brief Smoothing)
Using `CMMotionManager.startDeviceMotionUpdates(using:)` (`CMDeviceMotion`), iOS fuses the 3-axis accelerometer, 3-axis gyroscope, and 3-axis magnetometer on Apple's motion coprocessor to output gravity-separated `userAcceleration`, bias-estimated `rotationRate`, and 3D `attitude` (quaternion / rotation matrix) at 50–100 Hz:
- **60 Hz UI arrow fluidity:** Between valid UWB (`~1–10 Hz`) or GPS (`~0.2–0.5 Hz`) updates, `CMDeviceMotion.attitude` smoothly rotates the on-screen direction arrow as the user turns their body/wrist, eliminating jittery step-jumps.
- **Brief angular holdover (100–500 ms):** If a UWB `direction` sample drops to `nil` for a few hundred milliseconds (e.g., brief body occlusion), integrating relative yaw change from `attitude` keeps the last known bearing pointing in the right world direction until the next valid fix arrives.

### 4.2 Coordinate Frames, Calibration & Environmental Interference
- **Device body frame (`NINearbyObject.direction` & `CMDeviceMotion`):** `+X` right across screen, `+Y` up toward top speaker, `+Z` out of screen toward user.
- **Earth reference frames (`CMAttitudeReferenceFrame`):**
  - `xMagneticNorthZVertical`: `Z` opposite gravity, `X` aligned with Magnetic North. Vulnerable to local magnetic anomalies (festival truss steel, subwoofers, power generators, phone MagSafe cases).
  - `xTrueNorthZVertical`: Adds magnetic declination via `CoreLocation` to align `X` with Geographic True North (required when computing great-circle GPS bearings).
  - `xArbitraryCorrectedZVertical`: Uses magnetometer only for long-term yaw stabilization without tying `X` to North — best for short relative-rotation deltas.
- **Calibration:** `CMDeviceMotion.magneticField.accuracy` (`uncalibrated` / `low` / `medium` / `high`) must be checked; LinkUp already implements compass hysteresis gating (`CompassGate` in `ios/LinkUp/Signal/SignalBridge.swift`) to avoid wild arrow spinning under interference.

### 4.3 Drift & Why IMU Alone Cannot Provide Peer Range or Stable Position
1. **Zero peer observability:** An IMU measures only *ego-motion* (local linear acceleration and angular velocity). It has **zero physical coupling** to another phone and can never measure distance or direction to a peer without an external RF/GNSS reference.
2. **Quadratic position error explosion (`dead reckoning` failure):** Even after CoreMotion subtracts gravity from raw accelerometer readings to produce `userAcceleration`, residual accelerometer bias and tilt-estimation error (`b ≈ 1–10 mg ≈ 0.01–0.10 m/s²`) integrate **twice** into position:
   $$\Delta p(t) = \frac{1}{2} b t^2$$
   At a modest `5 mg` (`0.05 m/s²`) residual bias, pure IMU dead reckoning drifts by **~2.5 m in 10 s**, **~22 m in 30 s**, and **~90 m in 60 s** — making standalone IMU position tracking unusable beyond ~1–2 seconds without external resets (ARKit VIO, UWB, or GPS).
3. **Gyroscope yaw drift:** Without magnetometer/ARKit correction, gyroscope bias integrates linearly (`O(t)`) into heading error over minutes.

---

## 5. Concrete iOS & Accessory Test Devices

| Category | Concrete Devices | UWB Silicon / Notes |
| --- | --- | --- |
| **iOS Gen-2 UWB (Extended Range)** | **iPhone 15 / 15 Pro / 15 Pro Max**, **iPhone 16 / 16 Pro / 16 Pro Max** (iOS 17+/18+) | Apple **U2**; supports Extended Distance Measurement (`~60 m` LOS), Camera Assistance, and iOS 18.4+ Live Activity background ranging. |
| **iOS Gen-1 UWB (Standard Range)** | **iPhone 11 / 12 / 13 / 14** families (iOS 16+) | Apple **U1**; supports `~10–15 m` LOS + Camera Assistance; no Extended Distance Measurement. |
| **iOS Non-UWB Negative-Test** | **iPhone SE (2nd/3rd gen)** or **iPhone 16e** | No UWB chip; verifies graceful fallback to GPS / RSSI without crashes. |
| **Cross-Platform UWB Accessory Dev Kits** | **Qorvo DWM3001CDK** (DW3000 + nRF52833, Qorvo Nearby Interaction / FiRa SDK), **NXP Trimension SR150 / Murata Type 2BP EVK** (MFi NI + FiRa UCI) | Dual-stack BLE OOB + IEEE 802.15.4z reference hardware capable of ranging with both iPhone (`NINearbyAccessoryConfiguration`) and UWB Android phones (`androidx.core.uwb`). |

---

## 6. Primary Sources & Official References

1. **Apple Developer Documentation — Nearby Interaction Framework:** `NISession`, `NINearbyPeerConfiguration`, `NINearbyAccessoryConfiguration`, `NIDiscoveryToken`, `NINearbyObject`, `NIDeviceCapability`, `NSNearbyInteractionUsageDescription` — https://developer.apple.com/documentation/nearbyinteraction
2. **Apple Developer Documentation — Supporting Nearby Interaction in the Background & Live Activities (iOS 16 / iOS 18.4+):** `sessionWasSuspended(_:)`, `sessionSuspensionEnded(_:)`, `nearby-interaction` background mode — https://developer.apple.com/documentation/nearbyinteraction/nisessiondelegate
3. **Apple Developer Documentation — Finding Devices with Precision (ARKit Camera Assistance & U2 Extended Distance Measurement):** `isCameraAssistanceEnabled`, `supportsExtendedDistanceMeasurement` — https://developer.apple.com/documentation/nearbyinteraction/implementing-spatial-interactions-with-third-party-accessories
4. **Apple MFi / Nearby Interaction Accessory Protocol Specification:** Overview of BLE OOB `AccessoryConfigurationData` / `ShareableConfigurationData` requirements for third-party UWB accessories — https://developer.apple.com/nearby-interaction/
5. **Android Developers — Ultra-Wideband (UWB) Communication & Ranging (`androidx.core.uwb`, FiRa UCI `CONFIG_UNICAST_DS_TWR`):** https://developer.android.com/develop/connectivity/uwb
6. **FiRa Consortium & Silicon Vendor Cross-Platform Guides:**
   - Qorvo QANI (Qorvo Apple Nearby Interaction) & DW3000/DWM3001C FiRa SDK — https://www.qorvo.com/products/d/da008164
   - NXP Trimension SR150/SR040 Apple Nearby Interaction & FiRa documentation — https://www.nxp.com/products/wireless-connectivity/ultra-wideband-uwb
7. **Apple Developer Documentation — Core Motion (`CMDeviceMotion`, `CMAttitudeReferenceFrame`, `userAcceleration`):** https://developer.apple.com/documentation/coremotion/cmdevicemotion
