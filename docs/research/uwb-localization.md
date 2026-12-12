# Optional UWB peer localization with BLE fallback

**Task:** `ca95ed54`  
**Scope:** research synthesis only; no application, BLE protocol, dependency, or manifest changes.  
**Checked:** 2026-12-12. Platform and device support changes over time; runtime capability checks and physical-device validation are required.

## Recommendation

Keep BLE discovery and RSSI proximity as LinkUp's universal fallback. Treat UWB as an optional, foreground, pairwise enhancement for a selected friend, and only start it when both devices report a compatible mode, the user has granted the relevant permission, and a fresh authenticated BLE out-of-band (OOB) exchange has completed.

The older prerequisite reports concluded that ordinary Android-to-iPhone UWB was unsupported. That conclusion is now outdated: current Android documentation for the Android 16+ Ranging module explicitly documents UWB interoperability with iOS through a custom OOB flow configured to match Apple's Nearby Interaction Accessory Protocol, and provides Android/iOS sample apps. This is a supported interop route at the documented API/protocol level, but it is **not** Apple's native `NINearbyPeerConfiguration` flow, and it is not evidence that every UWB Android handset, Apple device, OS release, or LinkUp BLE handshake will interoperate. Validate the official samples on target devices before considering app adoption. [Android: Range between devices](https://developer.android.com/develop/connectivity/ranging), [Apple: Nearby Interaction](https://developer.apple.com/documentation/nearbyinteraction), [Apple: UWB Interoperability Specification](https://developer.apple.com/download/files/Nearby-Interaction-with-UWB-Interoperability-Specification-R3.pdf)

Do not treat RSSI, IMU-only extrapolation, or an expired UWB fix as map coordinates. Use IMU orientation only to smooth a short-lived display bearing anchored by a fresh UWB observation; fade or remove the arrow as the ranging data ages.

## Compatibility matrix

| Pair/mode | Feasibility | What the evidence supports | LinkUp implication |
|---|---|---|---|
| Android ↔ Android, Jetpack UWB | **Supported on capable Android 12+ devices** using `androidx.core.uwb`; exchange session parameters over a secure OOB channel such as BLE. Device and API capabilities vary. | Android UWB developer guide describes the public Jetpack API, capability detection, OOB parameter exchange, and UWB ranging. | Candidate optional mode for compatible Android pairs. Runtime-check UWB feature, capability, availability, permission, and peer compatibility. |
| iPhone ↔ iPhone, Nearby Interaction peer mode | **Supported** on compatible Apple UWB devices using `NINearbyPeerConfiguration` and exchanged `NIDiscoveryToken`s. | Apple's framework describes peer ranging with distance/direction, permission, lifecycle, and capability APIs. | Candidate optional mode; requires iOS Nearby Interaction permission and a token exchange over the existing authenticated connection. |
| Android ↔ iPhone, native peer mode | **Not the same protocol as Android↔Android or Apple's NI peer-token mode.** Apple's peer configuration consumes Apple discovery tokens; Android does not create those tokens. | Apple's `NINearbyPeerConfiguration` is documented for Apple devices. | Do not negotiate this as a common mode. |
| Android ↔ iPhone, NI accessory-compatible mode | **Documented as supported by Android Ranging API 36+ with custom OOB.** The Android app must use raw ranging parameters that match Apple's accessory protocol; the iPhone app uses Nearby Interaction accessory configuration. Google publishes sample apps for both ends. | Android docs specify the configuration ID, session-key fields, channel and preamble matching, and direct Android/iOS sample links. Apple's accessory protocol defines the data/configuration exchange. | This is the only currently documented ordinary-phone cross-platform UWB candidate found. It requires a distinct capability value and protocol path; validate supported hardware/OS combinations and security implications on real devices before product commitment. Do not equate it with generic FiRa compatibility. |
| Phone ↔ dedicated UWB accessory/bridge | **Supported when the accessory implements the corresponding Apple NI accessory protocol or Android FiRa/UWB profile.** | Apple documents NI accessory configuration and an accessory protocol; Android supports FiRa-compliant UWB peers and partner SDKs. | Could support a festival-provided tag/beacon or bridge, but requires extra hardware and is not ordinary friend-phone ranging. Keep out of initial scope. |
| Any supported phone ↔ BLE RSSI | **Broad fallback** wherever LinkUp BLE discovery works. | LinkUp already uses BLE. RSSI is noisy and does not provide precise coordinates or dependable direction. | Keep current radar proximity semantics and explicitly label estimates as approximate. |

Standards compliance alone does not establish app interoperability. Android-to-iPhone interoperability depends on the specified Nearby Interaction accessory-compatible configuration and OOB exchange. Apple's `NINearbyPeerConfiguration` token is not a generic FiRa credential. Apple also publishes a UWB interoperability specification for compatible UWB systems; that document defines a required subset/profile rather than making arbitrary UWB devices interoperable.

## Platform requirements and limitations

### Android

- Android's Jetpack UWB API is available from Android 12 (API 31) on supported devices. Check `PackageManager.hasSystemFeature("android.hardware.uwb")`, query ranging capabilities/availability, and handle session failures. The vendor/model list is incomplete and changes; do not use a model allowlist as the runtime gate. [Android UWB guide](https://developer.android.com/develop/connectivity/uwb)
- Android 16 (API 36) introduces `android.ranging`'s unified Ranging module and the public `android.permission.RANGING`. Android's current guide specifically places iOS UWB interop in **raw/custom OOB mode**. Android 12–15 Jetpack UWB support should not be assumed to provide that iOS interop path. [Ranging module guide](https://developer.android.com/develop/connectivity/ranging)
- The classic Jetpack flow uses `UWB_RANGING`; BLE scan/connect permissions remain applicable to the OOB channel according to Android version and the app's existing BLE behavior. Request ranging permission only when the user invokes a UWB feature. The unified Ranging module uses `RANGING` for peer-to-peer ranging. Reconfirm exact permission behavior against the target SDK and Android releases during implementation.
- Android documentation says a UWB session may continue at lower layers while backgrounded, but ranging reports may stop until the app returns foreground. The newer Ranging module permits background UWB only on supported devices and can restrict activity for system health/resource reasons. LinkUp should initially scope ranging to the visible Radar/friend-finding screen and stop it when that flow ends.
- AoA/direction is not uniformly available from handset antennas. The Android UWB guide notes that most Android phones lack hardware AoA support. Its Jetpack sensor-fusion option uses ARCore camera-based odometry and requires camera plus UWB permission; this is a materially larger privacy and product decision than a gyro-only UI smoother.
- Provisioned STS is supported on Android 14+ UWB devices and is more resistant to replay/relay than static STS per Android's documented comparison. The Android/iOS accessory-compatible example uses static STS IV fields. Treat its security profile as a design constraint; obtain a security review and do not claim replay/relay protection from a static session key.

### iOS

- Nearby Interaction is a public framework for compatible UWB Apple devices and accessories. The app supplies `NSNearbyInteractionUsageDescription`; users can deny authorization, so always retain BLE fallback. Query `NISession.deviceCapabilities` and token capabilities rather than assuming a model supports a requested range or direction feature. [Nearby Interaction overview](https://developer.apple.com/documentation/nearbyinteraction)
- Apple peer ranging uses ephemeral `NIDiscoveryToken` values exchanged out of band and `NINearbyPeerConfiguration`. Accessory-compatible ranging uses `NINearbyAccessoryConfiguration` and a data link to exchange accessory configuration and Apple shareable configuration data. Apple's public accessory protocol specifies BLE GATT and session setup. [Initiating and maintaining a session](https://developer.apple.com/documentation/nearbyinteraction/initiating-and-maintaining-a-session), [Accessory protocol PDF](https://developer.apple.com/download/files/Nearby-Interaction-Accessory-Protocol-Specification-R4.pdf)
- Direction may be unavailable because of device orientation, antenna field of view, or obstruction. Apple documents distance and direction availability at runtime; UI must not preserve a precise arrow when direction is unavailable.
- Peer sessions are foreground-first. Apple documents background ranging for Bluetooth LE-paired and connected peers/accessories; iOS 18.4+ also permits supported sessions to continue when the app starts a Live Activity while entering background. This is unnecessary for LinkUp's initial interactive Radar flow.
- Camera assistance can improve direction finding but requires camera access and adds an additional user-facing permission. Keep it optional and off unless a concrete UX benefit justifies the permission.

### Hardware, RF, and regional support

UWB remains limited to specific phone SKUs and can be disabled or unavailable due to device settings, OS build, country/radio rules, or system resource policy. Apple says “iPhone 11 or later” in its overview, but that is not a guarantee every later model has every capability; Android's supported-device list is also vendor/SKU-specific. Inspect runtime capability results and test the actual regional SKUs. The current LinkUp fleet identified in the Android research (Galaxy A36 `SM-A366B` and base Galaxy S24 `SM-S921B`) does not provide a valid UWB test pair; treat that fleet note as model-specific and recheck hardware details before buying devices.

Crowds, bodies, walls, phone orientation, and RF multipath can reduce range or hide angle updates. A UWB result is a measurement with uncertainty, not a guarantee of centimetre accuracy in a festival environment. Do not promise fixed ranges from lab or vendor figures. The Android Ranging module can expose distance standard deviation on API 36.1+ when available; use uncertainty data if the chosen API exposes it, and otherwise apply conservative freshness/quality rules.

## IMU/compass fusion

Accelerometer and gyroscope measurements can estimate the **local phone's rotation** between fresh UWB direction updates. A compass/magnetometer can anchor heading to magnetic north, but nearby steel structures, speakers, magnets, and calibration state can corrupt it. Correctly transform between sensor/device, display, and world coordinate frames; account for portrait/landscape rotation and reject low-quality compass readings.

For a brief display-only gap, a gyro-derived delta rotation may rotate the last valid peer bearing with the phone. This is a hypothesis to validate, not a peer-location measurement. It cannot determine peer distance, detect the peer's independent movement, or maintain a stable world position. Accelerometer-only dead reckoning drifts rapidly because bias is integrated twice. Expire the prediction quickly, mark it as stale/estimated, and fall back to BLE proximity. Do not paint extrapolated positions on a map.

Android's documented Jetpack “sensor fusion” is specifically ARCore visual odometry plus ranging/AoA; it is not a generic inertial-only feature. It requires camera and UWB permissions. Treat that as a separate optional investigation, not a default dependency for smoothing.

## Capability negotiation and UI behavior

1. Keep BLE discovery and authenticated peer identity as the entry point. User action selects one paired friend and starts a short foreground ranging session.
2. Each side reports a local capability tuple over the existing authenticated BLE OOB connection: mode (`android-jetpack`, `apple-ni-peer`, `ni-accessory-compatible`, or none), hardware/API availability, supported measurements (distance, direction), and permission status. Do not change the BLE protocol without an approved spec change; this is a proposed design only.
3. Select UWB only if both sides support the **same tested mode**, both authorize it, and session configuration can be safely exchanged. Prefer fresh per-session secrets and authenticated OOB. If the cross-platform accessory-compatible mode cannot meet LinkUp's security requirements, reject it at negotiation and use BLE.
4. On unsupported hardware, denied permission, unavailable radio, failed negotiation, or ranging timeout, continue BLE discovery and show the existing approximate proximity/radar state.
5. On a fresh valid UWB result, show a clear “more precise nearby estimate” state with a visible freshness/quality cue. If distance is available but direction is not, show distance only. Never fill missing values from RSSI or invent a compass bearing.
6. When the latest fix becomes stale, fade the UWB marker/arrow, label the last observation as stale if retained, and switch the peer to coarse BLE proximity. When no BLE packets are recent, show “last seen” rather than a location.

## Suggested real-device test matrix

| Pair | Devices to source | What it establishes |
|---|---|---|
| Android ↔ Android | Google Pixel Pro UWB pair (for example Pixel 8 Pro/9 Pro, both confirmed `FEATURE_UWB`) | Jetpack Android 12–15 baseline; UWB ranging, permission denial, capability/availability behavior. |
| Android ↔ Android, unified API | Two Android 16+ UWB devices from different OEMs, e.g. Pixel Pro plus Galaxy S24+/Ultra, subject to current API availability | Android Ranging module raw and default OOB differences, AoA variation, and vendor interoperability. |
| iPhone ↔ iPhone | Two UWB iPhones from different generations (e.g. iPhone 12 and iPhone 15/16), current supported iOS | NI peer-token setup, device capability downgrade, direction-unavailable and range behavior. |
| Android ↔ iPhone | Android 16+ UWB Pixel Pro or Galaxy Ultra/Plus plus a UWB-capable iPhone (e.g. iPhone 15/16); run Google's Android and Apple sample apps first | Exact supported Android Ranging raw mode ↔ `NINearbyAccessoryConfiguration` path; both role directions if supported; BLE OOB lifecycle; denied permission; static STS/security review; retry after loss. |
| Missing UWB | LinkUp Galaxy A36/base Galaxy S24 and an iPhone SE/16e or other verified no-UWB model | Clear BLE-only fallback and no misleading precision. |
| RF/environment | Same successful pairs in open LOS, phone pocket/body-blocked, indoor/wall-separated, busy RF/crowd-like setting, multiple orientations | Staleness, direction loss, uncertainty presentation, battery/session stop behavior. |

Record exact model/SKU, OS build, region, API, permission state, session mode, distances, direction availability, loss/recovery, and whether ranging remains active when backgrounded. A successful vendor sample does not count as LinkUp acceptance; later implementation acceptance needs app-to-app authenticated OOB and real-device tests.

## Phased follow-up proposal

1. **Verify docs and samples:** obtain the exact Android 16+ and iOS sample revisions; run the documented Android↔iPhone accessory-compatible sample on physical UWB devices. Confirm target OS and regional availability. No LinkUp protocol work yet.
2. **Security and product decision:** review the static STS profile required by the documented cross-OS example, threat model, consent UX, and whether LinkUp will support cross-platform UWB despite this limitation. If the negotiation or authenticated OOB schema changes, submit a `SPEC_CHANGE` and wait for approval.
3. **iOS-only prototype:** isolate Apple NI peer ranging behind runtime capability and permission gates; continue BLE fallback. Measure direction and stale handling on devices.
4. **Android-only prototype:** add Android Jetpack UWB behind equivalent gates and test two Android vendors. Keep it foreground-only initially.
5. **Cross-platform prototype:** only after phases 1–2 pass, implement the separate accessory-compatible mode and run the complete iOS↔Android device matrix. Do not infer this mode from generic FiRa support.
6. **Optional presentation fusion:** after UWB quality and permissions are validated, test short gyro-based direction smoothing; keep ARCore/camera fusion as a separate opt-in decision.
7. **Release gate:** preserve BLE-only operation on all unsupported/denied/failed paths; prove uncertainty, stale-state, and privacy behavior before making UWB visible in release UX.

## Primary documentation

- [Android UWB Jetpack guide](https://developer.android.com/develop/connectivity/uwb)
- [Android Ranging module guide (includes Android↔iOS example)](https://developer.android.com/develop/connectivity/ranging)
- [Android UWB API reference](https://developer.android.com/reference/kotlin/androidx/core/uwb/package-summary)
- [Apple Nearby Interaction framework](https://developer.apple.com/documentation/nearbyinteraction)
- [Apple Nearby Interaction peer configuration](https://developer.apple.com/documentation/nearbyinteraction/ninearbypeerconfiguration)
- [Apple Nearby Interaction accessory configuration](https://developer.apple.com/documentation/nearbyinteraction/ninearbyaccessoryconfiguration)
- [Apple Nearby Interaction accessory protocol, revision 4](https://developer.apple.com/download/files/Nearby-Interaction-Accessory-Protocol-Specification-R4.pdf)
- [Apple UWB Interoperability Specification, revision 3](https://developer.apple.com/download/files/Nearby-Interaction-with-UWB-Interoperability-Specification-R3.pdf)
- [Android motion sensors](https://developer.android.com/develop/sensors-and-location/sensors/sensors_motion)
- [Apple Core Motion](https://developer.apple.com/documentation/coremotion)
- [FiRa specifications](https://www.firaconsortium.org/discover/specifications)
