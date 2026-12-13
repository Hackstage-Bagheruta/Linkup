# UWB capability contract + BLE fallback (Phase 0)

Task: `edb9c2c7` (optional UWB radar localization with BLE fallback). This document is the
platform-neutral contract shared by the iOS and Android adapters. It is **not** a BLE protocol
change and does not add a dependency; the current BLE radar stays the universal fallback.

Reference implementation and vectors:

- `core/uwb/uwb.mjs` — capability tuple, negotiation, freshness, fallback/display precedence.
- `core/uwb/gen_uwb.mjs` — writes/checks `core/uwb/traces/uwb_vectors.json`.
- `core/uwb/uwb.test.mjs` — `node --test core/uwb/uwb.test.mjs`.

Status: **Phase 0 complete (contract + reference + vectors).** The native adapters and the physical
device matrix are **not** delivered here: this machine has no Android SDK and no UWB devices, and
the research (`docs/research/uwb-localization.md`) requires vendor-sample and security decisions on
real hardware first. See §7.

## 1. Scope

UWB is an optional, foreground, pairwise enhancement for one selected friend on the radar:

- it starts only while the radar is open and the app is foreground, for a consented paired friend;
- it never feeds the map, never runs in the background, never writes to the BLE wire, and never
  replaces BLE discovery;
- when anything is unavailable, denied, interrupted, stale or unsupported, the existing BLE
  proximity/ring UI is used unchanged;
- a stale or absent UWB fix never produces a bearing. Direction comes only from a fresh observation.

This matches RADAR-3's precedence: `uwb > BLE gps > NET gps > RSSI ring`; Phase 0 covers the UWB
capability decision and the fallback below it, not location transport.

## 2. Capability tuple

Each side reports one tuple over the **existing authenticated BLE out-of-band exchange** (no new
frame):

| Field | Type | Meaning |
|---|---|---|
| `mode` | `android-jetpack` \| `apple-ni-peer` \| `ni-accessory-compatible` \| `none` | The ranging implementation this side can run |
| `apiLevel` | integer or null | Android API level (null on iOS) |
| `hardware` | boolean | Runtime feature/capability check passed |
| `permission` | `granted` \| `denied` \| `unknown` | Ranging permission state (requested only when the feature is invoked) |
| `distance` | boolean | The session can report distance |
| `direction` | boolean | The session can report direction/AoA |
| `securityApproved` | boolean | Only for `ni-accessory-compatible`: the static-STS/security review is approved |

Modes are deliberately not interchangeable: Apple peer tokens are not FiRa credentials, and the
Android↔iPhone route is the separate accessory-compatible mode (API 36+), never implicit.

## 3. Negotiation

`negotiate(local, remote, context)` returns `{useUwb, mode, reason, measurements}`. The checks run in
this order; the first failure wins and UWB stays off:

| # | Check | Reason |
|---:|---|---|
| 1 | radar open and app foreground | `foreground_only` |
| 2 | user consent (share position with this friend) | `consent` |
| 3 | authenticated OOB exchange completed | `oob` |
| 4 | both sides report `hardware` | `unsupported` |
| 5 | neither side is `none` | `unsupported` |
| 6 | both permissions `granted` | `permission` |
| 7 | same `mode` | `mode_mismatch` |
| 8 | Android Jetpack API >= 31; accessory mode API >= 36 | `unsupported` |
| 9 | accessory mode: both `securityApproved` | `security_review` |
| 10 | otherwise | `ok` |

`measurements.distance` is the AND of both sides; `measurements.direction` is the AND of both sides.
A device that can range but not find direction shows distance only. There is no automatic downgrade
from one mode to another: a mismatch falls back to BLE rather than guessing a cross-platform path.

## 4. Freshness and display precedence

`applyFix(fix, now, {maxAgeSec = 3})` accepts `{observedAt, distanceM, directionDeg|null}`:

- fresh only when `0 <= now - observedAt <= maxAgeSec`; a future timestamp is stale;
- a stale fix exposes no `directionDeg` and `showDirection = false` (never a fabricated bearing);
- a fresh fix without direction is `Precise · distance only`;
- invalid distance/direction values are rejected, not clamped.

`displayState({uwbFix, nowSec, bleSeenAgoSec, lastSeenAgoSec})`:

1. fresh UWB — `source: uwb`, `precise: true`, distance always, direction only if available;
2. BLE sighting <= 60 s — `source: ble-rssi`, `Nearby · approximate distance`, no direction;
3. a later last-seen — `source: last-seen`, `Last seen N min ago`;
4. otherwise — `Not nearby`.

`fallbackState` is the same ladder without UWB. The UI must not fill a missing UWB value from RSSI.

## 5. Security and privacy

- OOB parameters flow only inside the existing authenticated, paired BLE connection; no new frame,
  signature or BLE characteristic is introduced by this contract.
- Same-mode only. `ni-accessory-compatible` (the documented Android 16+/iOS route) uses a static
  session key in the vendor sample; it stays disabled until the security review sets
  `securityApproved` on both sides. Do not claim replay/relay protection from static STS.
- Ranging is foreground-only and scoped to the visible radar/friend flow; no background session, no
  Live Activity requirement, no map coordinates, no server.
- ARCore camera-assisted fusion is out of scope (extra camera permission and product decision).
- Capability tuples reveal only API/permission/measurement support, not identity or location.

## 6. Integration points

- iOS: `RadarUWBCoordinator`/`PrecisionRanging` supply the capability tuple and fresh fixes; the UI
  consumes `radarDirectionSources .uwb` (RADAR-3), never overwriting `.gps` or the map.
- Android: a future `RadarUwbCoordinator` (Jetpack UWB / Ranging) implements the same tuple and
  calls the same precedence; until then the reference is `core/uwb/uwb.mjs` only.
- Android capability gate (`7043b388`): `radar/RangingCapability.kt` probes this phone once
  (`Uwb` = `android.hardware.uwb` + API 31, `WifiNanRtt` = `wifi.aware` + a live RTT service + API 29,
  `BleChannelSounding` = API 36) and emits the §2 tuple unchanged; `RadarSurfacePolicy` hides the
  radar/Find surface when the set is empty and the arrow when no source measures an angle, and the
  `Radar & Find` Settings row says which of the three cases this phone is in. No code was removed:
  the gate is rendering only.
- Existing BLE radar, RSSI rings, GPS sharing and NET-LOC are unchanged. No app imports this module
  in Phase 0.

## 7. Remaining phases (why the task is not fully closed)

1. **Vendor samples:** run Google's Android Ranging sample and Apple's NI sample on physical UWB
   devices; confirm the Android↔iPhone accessory path and regional availability.
2. **Security/product decision:** approve or reject static STS, consent copy, and whether LinkUp
   supports cross-platform UWB at all.
3. **Native adapters:** iOS Nearby Interaction peer mode and Android Jetpack UWB behind the tuple,
   permission/capability gates and foreground lifecycle; then the accessory-compatible mode.
4. **Device matrix:** the pairs in `docs/research/uwb-localization.md` (Android↔Android, iPhone↔iPhone,
   Android↔iPhone, no-UWB fallback, RF/body-blocked) with exact model/SKU, OS, region, permission,
   direction availability, loss/recovery and background behavior.
5. **Acceptance:** BLE-only paths remain correct; stale UWB never shows a bearing; no map or server
   writes. The Phase 0 vectors must be replayed by both native ports.

## 8. Tests

```bash
node core/uwb/gen_uwb.mjs --check
node --test core/uwb/uwb.test.mjs
```

Vectors cover every negotiation reason, distance-only/no-measurement sessions, Android/accessory API
floors, fresh/stale/future fixes, invalid tuples, BLE/last-seen fallback and display precedence.
