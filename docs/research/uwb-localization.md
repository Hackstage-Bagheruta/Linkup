# UWB Peer Localization: Synthesis and BLE Fallback Recommendation (`ca95ed54`)

**Status:** Research and recommendation only. No code, BLE protocol, dependency, manifest, entitlement or
Info.plist change, and no implementation started.

**Inputs:**
- Android report `5c4cc215`: [`uwb-android.md`](uwb-android.md)
- Apple / cross-platform report `77c13d02`: [`uwb-apple-cross-platform.md`](uwb-apple-cross-platform.md)

This document only reconciles those two reports into one decision. Detailed API tables, frame
transforms and drift maths stay in the input reports. Claims below come from those reports. They
were **not re-tested on hardware**, and the documentation links were not re-checked while writing
this synthesis (see section 9).

---

## 1. Decision

1. **BLE stays the localization path that works on every phone.** The baseline for every pair of
   phones (iPhone and Android, with or without UWB) is the existing BLE RSSI proximity radar
   ("Very close / Close / Nearby / Far", always shown as an estimate). Opt-in encrypted GPS sharing
   (`LOW-1`) can be added for outdoor distances.
2. **UWB is an optional precision tier, and only for same-platform pairs.** It is used when both
   phones support the *same* proven mode and the user has granted permission:
   - iPhone ↔ iPhone: Apple Nearby Interaction (`NINearbyPeerConfiguration`).
   - Android ↔ Android: `androidx.core.uwb` (API 31+) or `android.ranging` (API 36+).
3. **iPhone ↔ Android UWB is not supported for ordinary apps. Do not build on it.**
4. **IMU (CoreMotion / Android rotation-vector sensors) is used only to smooth the arrow.** It can
   bridge 1 to 3 s gaps between real fixes. It never measures distance to a friend and never
   tracks position.
5. **Nothing here needs Airplane Mode.** LinkUp works with normal radios on. Airplane Mode only
   matters as an edge case: on many Android phones it also turns UWB off, and Android may block UWB
   until it knows the country it is in (section 5).

## 2. Standards compatibility vs. app/API interoperability

The two input reports agree on this distinction:

| Layer | iPhone (U1/U2) | UWB Android flagships | Shared? |
| --- | --- | --- | --- |
| Radio physical layer | IEEE 802.15.4z HRP-UWB, channels 5/9 | IEEE 802.15.4z HRP-UWB, channels 5/9 | **Yes** (*standards compatibility*) |
| Session setup exposed to apps | Opaque, Apple-generated `NIDiscoveryToken` (peer), or the MFi Nearby Interaction Accessory Protocol (accessories only) | FiRa UCI parameters via `androidx.core.uwb` / `android.ranging` (session id, channel, address, STS) | **No** |
| Result for a third-party app | Can range with other Apple devices or certified accessories | Can range with other UWB Android phones or FiRa accessories | **No phone-to-phone path between the two** (*no app/API interoperability*) |

Both phones share the same radio standard. That does **not** let an iOS app and an Android app
range with each other. Apple gives no way to pass FiRa parameters into a peer session, and Android
cannot create or parse an `NIDiscoveryToken`.

## 3. Compatibility matrix

| Pair | UWB ranging possible? | Mechanism | Confidence | LinkUp behaviour |
| --- | --- | --- | --- | --- |
| **iPhone ↔ iPhone** (both U1/U2: iPhone 11 and later, except SE 2/3 and 16e) | Yes, foreground only (background only with a Live Activity on iOS 18.4+) | `NINearbyPeerConfiguration`; the `NIDiscoveryToken` is exchanged over LinkUp's BLE link | High (documented Apple API) | Precise tier is optional. Distance about 10–15 m (U1), up to about 60 m line of sight (U2 on both ends + iOS 17 Extended Distance). Direction only inside the antenna field of view. |
| **Android ↔ Android** (both with `FEATURE_UWB`: e.g. Pixel 6–9 Pro, Galaxy S2x+/Ultra, Z Fold) | Yes, foreground only | `androidx.core.uwb` / `android.ranging`; FiRa parameters exchanged over BLE GATT; Controller/Controlee chosen by `user_id` order | Medium (documented API, but OEM differences in direction-of-arrival and the Airplane Mode switch; **no team device has UWB**) | Precise tier is optional; distance about 10–40 m line of sight, often 5–15 m in a dense crowd. |
| **Android ↔ iPhone** | **No** | No supported phone-to-phone path (section 2). Making an Android phone pose as an Apple NI accessory is **unverified, undocumented and unsupported**. | High that it is unsupported | BLE RSSI (+ opt-in GPS). Never try UWB. |
| **Phone ↔ UWB accessory / bridge** (e.g. Qorvo DWM3001C, NXP SR150 with both Apple NI-AP and FiRa firmware) | Yes, phone-to-tag (both OSes) | Apple NI Accessory Protocol (MFi) + FiRa UCI | Medium (vendor kits exist; not tested by us) | **Out of scope for v1** (needs extra hardware). Could be used later for stage beacons, not for finding friends. |
| **Any phone without UWB** (iPhone SE 2/3, 16e, Galaxy A-series, base S2x, non-Pro Pixels; team phones A36 and S24 base) | No | none | High | BLE RSSI (+ opt-in GPS). |
| **Fallback for all pairs** | n/a | BLE RSSI (smoothed, distance buckets) | High (already shipped) | Always available. Coarse estimate only. |

## 4. Runtime capability negotiation (recommended)

UWB starts only when **every** condition below holds. Otherwise the pair stays on BLE.

1. **Same platform:** both peers advertise the same UWB mode (`apple-ni-peer` or `fira-unicast`).
   Never mix the two.
2. **Hardware present and enabled on both ends:**
   - iOS: `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement`; direction and
     extended distance are optional extras.
   - Android: API ≥ 31, `FEATURE_UWB`, the `UwbManager` / `RangingManager` reports UWB available,
     and the UWB switch is on.
3. **Permission granted on both ends**, asked only when the user opens the precise finder for a
   friend:
   - iOS: `NSNearbyInteractionUsageDescription`.
   - Android: `UWB_RANGING` (API 31–35) or `RANGING` (API 36+).
4. **Paired friends only, and both in the foreground** with the finder screen open. Stop on
   background or after a 2–5 min timeout.
5. **Session details are exchanged over the existing BLE link between paired friends:** the Apple
   token, or the FiRa channel/address/session key with the Controller chosen by `user_id`. This
   would be a **future protocol addition and needs its own spec task**. It is not part of this
   research.
6. **Any failure → fall back to BLE straight away:** an exception, invalidation, permission denial,
   a country-code/regulatory block, or no fix for 3–5 s. Retry with backoff; never block the UI.

## 5. Known limits

- **Hardware:**
  - About 10–20% of Android phones have UWB (flagships only).
  - Most iPhones since the iPhone 11 have UWB, except SE 2/3 and 16e.
  - Direction-of-arrival only works inside about ±45–60° of the antenna boresight.
- **OS / background:**
  - iOS peer sessions pause in the background (iOS 18.4+ allows it with a Live Activity).
  - Android UWB is meant for foreground use. Background ranging needs both
    `isBackgroundRangingSupported` and a foreground service, and OEMs may still throttle it.
- **Crowd / physics:** 6.5–8 GHz signals are heavily absorbed by bodies (about 10–25 dB per torso).
  In a dense crowd, readings bounce off people, so distances read high and direction can be wrong.
- **Region:**
  - Channel 9 is the safest default worldwide. Channel 5 is restricted in Japan outdoors and not
    allowed in China.
  - Some countries disable UWB in firmware.
  - Android may refuse to transmit UWB until it has a regulatory country code. This can happen on a
    phone booted fresh in Airplane Mode.
- **Airplane Mode:** on many Android phones it also turns UWB off. LinkUp does not need Airplane
  Mode, so this only affects users who choose it.
- **Battery:** active UWB ranging uses about 50–150 mW, far more than BLE scanning. Foreground use
  only, with a timeout.
- **Privacy / security:** only range with paired friends. A future Android implementation should
  prefer provisioned-STS FiRa configurations (keys derived from the pairing secret) to block
  distance spoofing.

## 6. UI states: coarse vs. precise vs. stale

| State | When | What the user sees |
| --- | --- | --- |
| **Coarse (BLE)** | Default for every pair; any fallback | Distance bucket from RSSI ("Very close / Close / Nearby / Far", "About N m"). No precise arrow; a compass arrow only if opt-in GPS gives a bearing. |
| **Precise (UWB)** | Fresh fix (< 1 s) from a same-platform UWB session | "About N m" with a finer number, plus a direction arrow when direction is available. IMU only smooths the arrow's rotation. |
| **Precise, direction lost** | Distance valid, direction `nil` / outside the antenna's view | Distance only, with a hint to "Point the top of your phone around". |
| **Stale** | No UWB fix for 1–3 s | Last value dimmed / "updating…". The arrow is held using IMU yaw deltas only. |
| **Expired → coarse** | No UWB fix for more than 3–5 s, or the session ended | Back to the BLE bucket. Never keep showing an old precise number. |
| **Unavailable** | Different platforms, no hardware, permission denied, region-blocked | Coarse only. Optionally one line: "Precise finding works between two supported phones of the same kind." |

All distances stay estimates ("About …"), as `docs/design/terminology.md` requires.

## 7. Test devices needed

- **iPhone:**
  - 2× U2 (iPhone 15/16 family) for extended distance and the Live Activity background path.
  - 1× U1 (iPhone 11–14) to test mixed U1/U2 pairs.
  - 1× without UWB (SE 2/3 or 16e) as a negative test.
- **Android:**
  - 1× Pixel 8 Pro / 9 Pro (reference UWB stack) and 1× Galaxy S24 Ultra / S25 Ultra (Samsung
    implementation and quirks).
  - Current team phones (Galaxy A36, Galaxy S24 base) have **no UWB**, so they are negative tests
    only.
- **Mixed pair** (any iPhone with UWB + any Android with UWB): verifies that LinkUp correctly
  *refuses* UWB and stays on BLE.
- **Accessory kits** (Qorvo DWM3001CDK, NXP SR150 EVK): only if the stage-beacon idea is pursued
  later.

## 8. Phased implementation proposal

| Phase | Scope | Exit criteria |
| --- | --- | --- |
| **0 (now)** | Keep the BLE RSSI radar as the default; finish opt-in GPS (`LOW-1`) as planned. No UWB code. | Already in progress / unchanged. |
| **1: capability probe** | Read-only capability detection on both OSes (no ranging, no new permission prompt), shown on the Developer screen only. Report which team devices could do UWB. | A device survey from real phones. |
| **2: protocol spec** | Spec task for a capability field and session exchange over BLE between paired friends (Apple token or FiRa params, Controller rule, provisioned STS). Fixtures for both OSes. | Spec reviewed by both platform owners; no wire change shipped before approval. |
| **3: iPhone ↔ iPhone prototype** | `NINearbyPeerConfiguration` behind a debug flag, foreground only, with the UI states in section 6. | Measured accuracy and fallback on a U1/U2 pair, indoors and outdoors. |
| **4: Android ↔ Android prototype** | `androidx.core.uwb` (API 31–35), and `android.ranging` on API 36+, behind a debug flag. | Same measurements on Pixel Pro + Galaxy Ultra, including the Airplane Mode switch and the country-code check. |
| **5: release decision** | Ship the precise tier only if phases 3–4 show a clear win over BLE in crowd tests. | Product decision. Mixed pairs always stay on BLE. |
| **Later / optional** | Dual-stack UWB stage beacons (accessory path). | Separate hardware project. |

## 9. Uncertainty and primary sources

**Uncertainty:**
- No Apple or Google documentation confirms supported direct ranging between a stock Android app
  and a stock iOS app. The "Android phone emulates an Apple NI accessory" idea is unverified and
  may break or be rejected by App Review.
- Range and crowd numbers are estimates collected by the input reports, not LinkUp measurements.
- Android OEM behaviour (Airplane Mode, background, direction-of-arrival conventions) must be
  checked on each device.

**Primary sources** (as cited by the input reports; not re-checked while writing this synthesis):
- Apple Nearby Interaction: https://developer.apple.com/documentation/nearbyinteraction
  (and the `NINearbyPeerConfiguration` / `NINearbyAccessoryConfiguration` pages),
  https://developer.apple.com/nearby-interaction/
- Apple Core Motion `CMDeviceMotion`: https://developer.apple.com/documentation/coremotion/cmdevicemotion
- Android UWB guide: https://developer.android.com/develop/connectivity/uwb
- Jetpack `androidx.core.uwb`: https://developer.android.com/reference/kotlin/androidx/core/uwb/package-summary
- Android 16 ranging module: https://developer.android.com/develop/connectivity/ranging
- AOSP UWB HAL: https://source.android.com/docs/core/connect/uwb
- Android permissions `UWB_RANGING` / `RANGING`: https://developer.android.com/reference/android/Manifest.permission#UWB_RANGING
- FiRa specifications: https://www.firaconsortium.org/discover/specifications
- FCC 47 CFR Part 15 Subpart F: https://www.ecfr.gov/current/title-47/chapter-I/subchapter-A/part-15/subpart-F
