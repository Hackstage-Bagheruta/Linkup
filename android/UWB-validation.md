# Android Radar precision ranging

The Android adapter is isolated from LinkUp's Radar until physical validation and a secure consent and settings exchange are approved. Bluetooth discovery and RSSI proximity continue to power the existing app. The platform-local `androidPrecisionRanging` factory defaults to disabled, so the app does not open a ranging session or prompt for a permission. The optional UWB manifest feature does not exclude other phones.

For an approved integration, bind each request to an explicitly selected, still-paired friend and collect it during the visible Radar lifecycle. Cancel when Radar leaves the foreground or the friend changes or is removed. Use `canRequestPermission` to decide whether to request `android.permission.UWB_RANGING` after the user's action and start only after the permission is granted. Feed valid samples into the selected friend's display and use ordinary BLE proximity when the callback supplies null. Device-relative azimuth can be absent, and it is separate from compass heading. Never use a missing angle, stale sample, or BLE RSSI to plot precise map coordinates.

The transport boundary must authenticate the selected paired identity, confirm explicit consent and compatible mode at both endpoints, assign opposite controller and controlee roles, and bind the local and peer settings to one short-lived session. It must use a confidential exchange for the fresh 128-bit P-STS key, reject replay, and avoid reusing parameters. The adapter verifies its local role, peer identity, mode, age, capabilities, and addresses before ranging. The prototype supports only the Android Jetpack provisioned unicast mode on capable Android 14+ devices. An unsupported profile, unavailable UWB radio, missing permission, or failed exchange leaves BLE active. The controller discards samples after two seconds, ends sessions after 30 seconds, and falls back when the radio reports disconnect.

The pinned Jetpack version is `1.0.0-alpha10` because its AAR supports the project's compile SDK 35 and AGP 8.7.3. The stable `1.0.0` AAR requires compile SDK 36 and AGP 8.9.1. Revisit the dependency during an approved toolchain update. See the [Android ranging guide](https://developer.android.com/develop/connectivity/uwb) and [Jetpack UWB release notes](https://developer.android.com/jetpack/androidx/releases/core-uwb).

## Physical validation

Verify runtime capabilities and record model, regional SKU, OS build, country, distance, direction availability, and roles on both devices.

| Pair and OS to test | Checks |
| --- | --- |
| Pixel 8 Pro on Android 14 (API 34) and Pixel 9 Pro on Android 15 (API 35), both with provisioned unicast advertised by Jetpack | Pairwise P-STS ranging with both role assignments. Try permission denied and revoked, Bluetooth-only fallback, out-of-range, return to foreground, and peer consent denied. |
| Pixel 9 Pro and Galaxy S24 Ultra, both on Android 16 (API 36), with UWB and provisioned unicast confirmed | Mixed-vendor ranging, missing azimuth, stale readings, obstruction, and unavailable region or disabled radio. |
| Galaxy A36 SM-A366B or base Galaxy S24 SM-S921B and a supported Pixel; include any API 31–33 UWB handset if available | BLE-only discovery and proximity, no UWB permission prompt, and graceful capability fallback. |
| A confirmed API 36+ UWB Android handset and iPhone 15 or 16 on iOS 18 or later | BLE fallback for LinkUp. Any future custom OOB attempt first needs successful sample runs on both actual devices plus a review of consent, key exchange, and static STS security. |

No physical test results are recorded here. Native Apple Nearby Interaction tokens and Android Jetpack ranging parameters cannot be used interchangeably, and Android API 36+ accessory-compatible mode is outside this adapter.
