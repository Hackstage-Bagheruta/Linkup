# ANDROID-UWB-SPIKE — two Android phones, one debug build, distance live, an arrow only when the OS measured one

**Task `e05cecdc`.** Branch `feat/android-uwb-spike`, off `origin/main` @ `eb7581e`. **Debug-only. No wire
change. No new dependency. Nothing merged.** The Android half of `docs/ops/IOS-UWB-SPIKE.md` (task
`89220f17`); shared rules are `core/uwb/uwb.mjs` + `core/uwb/traces/uwb_vectors.json`, and the pair MUST-NOT
is `docs/ops/UWB-FIELD-TEST.md` §2.

Same three questions, so the iPhone numbers have an Android counterpart:

1. Do two UWB Samsungs range at all (`androidx.core.uwb` session running, distance live)?
2. Does the OS hand us a **direction**, or only a distance?
3. Does the screen stay honest when it does not — no arrow, "direction unknown", never a guess?

---

## 1. The five things this rig refuses

| Refusal | Why, with the citation |
|---|---|
| **No LinkUp wire frame** | `UWB-FINDING` §3.2–§3.4: `RANGE 0x08` is parked. This branch implements no frame, no key, no `session_id` field, no sequence counter. The session identifier travels by camera and by a human, never over the protocol. |
| **No arrow without a measured direction** | `UWB-FINDING` REQ-C. `UwbSpikeFinding.declare` yields `arrowDeg` only from an OS-reported azimuth that is finite and no older than `FindCompass.ARROW_EXIT_SEC` (5 s, taken from the shipped constant). Every other case is `look_around` + `… · direction unknown`. |
| **No Apple token, ever** | An `NIDiscoveryToken` in `c` is refused **by name** (`ios_discovery_token`) inside `UwbSpikePayloadCodec` — the only door — and checked *before* the checksum and the size rule, because an Apple archive satisfies our FNV-1a. An Android↔iPhone session is therefore unreachable, which is what `UWB-FIELD-TEST.md` §2 demands. |
| **No two-decimal product copy** | `UWB-FINDING` §6.6 rule 1. The product-shaped label is `~3.2 m` / `Close by`; the **raw** two-decimal figure exists on this screen labelled `Distance (raw)` because a tape check needs it. |
| **Never in a release build** | Every file that can open a session is in `src/debug/`; the manifest entry is in `src/debug/AndroidManifest.xml`; the only entry point is `DeveloperTools`, whose `src/release/` stub reports `IS_AVAILABLE = false` and whose `openUwbSpikeScreen` is a no-op. Proven by `UwbSpikeReleaseRouteAbsentTest` and by the APK check in §5. |

---

## 2. How the session identifier gets across

Android has no `NIDiscoveryToken` and cannot read one, so the payload carries a **16-byte session
identifier** in the same URI shape the iOS twin uses:

```
linkup://uwb-spike?v=1&c=<base64url 16-byte id>&k=<fnv1a32 hex>
```

* The shipped `QrPayloadCodec` refuses the host `uwb-spike` on purpose, so a spike code can never be read as
  a pairing or organizer code; only the debug screen looks at it.
* The QR is drawn with the existing `QrCodeRenderer` and read with the **existing** `QrScanActivity`, which
  already returns any scanned text in `EXTRA_QR_URI`. No scanner change.
* `UwbSpikeSessionPlanFactory.derive` then turns the two identifiers into everything `RangingParameters`
  needs, **symmetrically**: `sessionId` (positive, non-zero), two 8-byte UWB addresses, a 16-byte
  `sessionKeyInfo`, and the controller/controlee role from the stable order of the two identifiers. Neither
  phone is privileged. `UwbSpikeSessionPlanTest` proves both sides of one pair derive mirrored plans.
* This is a *bootstrap*, not a security primitive: what authenticates the exchange is a human standing next
  to you. That is exactly why it cannot ship, and why the package lives in `src/debug/`.

### 2.1 Every refusal, by name

| Refusal (`wire`) | Cause |
|---|---|
| `empty` | nothing scanned, nothing typed |
| `typo` | checksum mismatch |
| `truncated` | no `://`, no `?`, dangling `&`, a pair without `=`, duplicate key, or `v`/`c`/`k` missing |
| `wrong_scheme` / `wrong_host` / `wrong_version` | an older build's code, or a future one |
| `unexpected_parameter` | an unknown query key — never silently ignored |
| `not_base64url` / `non_canonical` | `c` is not a canonical base64url payload |
| `ios_discovery_token` | **MUST-NOT**: an Apple `NIDiscoveryToken` (bplist magic, or the class name) |
| `too_large` | payload beyond the 1200-byte carrier shape rule |
| `bad_session_id` | decodes cleanly but is not a 16-byte Android identifier |
| `peer_is_self` | both QRs are the same code (session plan) |

---

## 3. What the screen states before a session exists

`Settings ▸ Developer ▸ Open Developer Tools ▸ UWB spike ▸ Android to Android UWB spike`.

| Row | Source |
|---|---|
| `android.hardware.uwb` | `PackageManager.FEATURE_UWB` |
| `UwbManager.isAvailable()` | `androidx.core.uwb` (alpha10 is backed by `com.google.android.gms.nearby.uwb.UwbClient`, so Play Services must be present too) |
| `UWB_RANGING permission` | `checkSelfPermission`, with an in-screen request button |
| distance / azimuth / elevation supported | `RangingCapabilities` |
| `CONFIG_UNICAST_DS_TWR supported` | `RangingCapabilities.supportedConfigIds` — the unprovisioned config this spike uses |
| **mode / reason** | `UwbSpikeContract.negotiate`, a port of `core/uwb/uwb.mjs` (modes `android-jetpack` … `none`, reasons `ok` … `security_review`, `UWB.minAndroidApi = 31`) |
| gate | `UwbSpikeGate.decide` — distance on both ends to run, direction on both ends only to *predict* an arrow |

The peer box is printed as `peer tuple: assumed identical (same debug build)`. Android cannot put its
capability tuple in the payload without changing the shared URI shape, so the spike **states the
assumption** instead of hiding it.

---

## 4. Two-phone field steps

Interchangeable phones; "A" is whoever scans second. Order matters in two places, exactly as on iOS:
**(i) show before you scan** (one camera cannot scan and be scanned at once), **(ii) do not mint a new code
after the exchange** — the peer's plan then describes a session nobody else knows.

| # | Phone A | Phone B |
|---|---|---|
| 1 | Settings ▸ Developer ▸ UWB spike. Wait for the QR. | Same. |
| 2 | Write down: model, Android version, availability rows, `mode`/`reason`, own `k`. | Same. |
| 3 | Hold the phone up so B can see the QR. | Tap **Scan peer code** → the existing scanner → `peer code accepted, k=…`. |
| 4 | Tap **Scan peer code** at B's QR → **Use pasted code** if the field did not fill. | — |
| 5 | Tap **Start ranging**. | Tap **Start ranging**. |
| 6 | Within a few seconds `samples` climbs and `Distance (raw)` shows metres. | Same. |

Measurement pass identical to `IOS-UWB-SPIKE` §4.1: 0.5 / 1 / 3 / 5 m (+ optional 8 m), and at each mark
record `Distance (raw)`, whether an **arrow** is drawn, the label verbatim, and
**`Samples with a direction` — the decisive number**. Two honesty passes: step a body between the phones at
1 m (the arrow must go within the 5 s hold and the label must gain `· direction unknown`), and hold B
directly above A.

Backgrounding the screen stops the session by design (`UWB-FIELD-TEST.md` §1.3 step 10).

---

## 5. Verification: what ran, what did not, and why

### 5.1 Ran here (executed, not claimed)

All Gradle work went through the single allowed wrapper, one invocation at a time:

```
$ cd android && ~/.cache/linkup-gradlew ./gradlew :app:testDebugUnitTest
651 tests completed, 0 failures   (BUILD SUCCESSFUL)
   ↳ UwbSpikePayloadCodecTest          12 tests, 0 failures
   ↳ UwbSpikeContractTest              12 tests, 0 failures
   ↳ UwbSpikeSessionPlanTest            6 tests, 0 failures
   ↳ UwbSpikeDebugRoutePresentTest      4 tests, 0 failures

$ ~/.cache/linkup-gradlew ./gradlew :app:testReleaseUnitTest
625 tests completed, 0 failures   (BUILD SUCCESSFUL)
   ↳ UwbSpikeReleaseRouteAbsentTest     4 tests, 0 failures

$ ~/.cache/linkup-gradlew ./gradlew :app:assembleRelease
BUILD SUCCESSFUL in 51s
51 actionable tasks: 28 executed, 23 up-to-date

$ ~/.cache/linkup-gradlew ./gradlew :app:assembleDebug      # control APK for the artifact check
BUILD SUCCESSFUL in 17s
```

```
$ python3 tools/release_leak_sweep.py
sweep: 12 PASS, 0 FAIL, 0 SKIP
RESULT: PASS - no demo key, LogV1, test-hook or debug-default leak found
```

Counts are read from the JUnit XML in `app/build/test-results/`, not from the console summary alone. The
`A2 android-flavor-pairing` row lists every spike source as *self-contained debug-only (never referenced from
`src/main`)*, which is what "release has no route to it" means mechanically: no `src/main` symbol asks for
these types, so nothing in a release build could name them.

### 5.2 The release proof, at artifact level

```
debug   apk dex   : 57 distinct Lorg/linkup/app/uwbspike/…; entries
release apk dex   :  0
debug   merged manifest : uwbspike.UwbSpikeActivity present
release merged manifest : 0 mentions of uwbspike / UwbSpike
```

`UwbSpikeReleaseRouteAbsentTest` asserts the same facts from inside the **release** variant:
`Class.forName` fails for the screen, the codec, the contract, the driver and the plan; `DeveloperTools`
reports `IS_AVAILABLE = false` and its `openUwbSpikeScreen` is a no-op; and no `src/main` or `src/release`
file mentions the spike. `UwbSpikeDebugRoutePresentTest` is the control, so the guard cannot pass because
of a typo in a class name.

### 5.3 Could not run here, and exactly why

* **No device run.** `androidx.core.uwb` needs a UWB phone and Play Services; there is no UWB hardware
  attached to this machine and no emulator with the `android.hardware.uwb` feature. So: nothing in this
  branch was executed on a radio. The screen, the driver, the four refusal gates and the 5 s hold are
  compiled and unit-tested; the ranging path itself is **unverified on hardware**.
* **`CONFIG_UNICAST_DS_TWR` key/channel assumptions.** The driver passes the derived `sessionKeyInfo` on
  both sides and lets only the controller supply `UwbComplexChannel` (a controlee is never told the channel
  by the OS). If the first field run shows a `sessionKeyInfo`/channel rejection, that is the line to change
  and the reason is recorded here rather than discovered later.
* **No iPhone pairing was attempted and none is possible**: `docs/ops/UWB-FIELD-TEST.md` §2 is a MUST-NOT,
  and `ios_discovery_token` makes it unreachable in code, not just in policy.

---

## 6. Files

| File | Change |
|---|---|
| `src/debug/java/org/linkup/app/uwbspike/UwbSpikePayloadCodec.kt` | new — URI codec, FNV-1a checksum, the 12 named refusals, the Apple-token detector |
| `src/debug/java/org/linkup/app/uwbspike/UwbSpikeContract.kt` | new — port of `core/uwb/uwb.mjs` (`negotiate`), the session gate, `declare` (arrow / `look_around` / `no_data`), the tally |
| `src/debug/java/org/linkup/app/uwbspike/UwbSpikeSessionPlan.kt` | new — symmetric derivation of session id, UWB addresses, key, role |
| `src/debug/java/org/linkup/app/uwbspike/UwbSpikeRanging.kt` | new — `androidx.core.uwb` availability probe + one peer-to-peer DS-TWR session |
| `src/debug/java/org/linkup/app/uwbspike/UwbSpikeActivity.kt` | new — the screen (§3, §4) |
| `src/debug/java/org/linkup/app/debug/DeveloperTools.kt` | one pill + `openUwbSpikeScreen` |
| `src/release/java/org/linkup/app/debug/DeveloperTools.kt` | matching no-op, so the release variant has no route |
| `src/debug/AndroidManifest.xml` | the activity, declared for the debug variant only |
| `src/testDebug/java/org/linkup/app/uwbspike/*.kt` | new — 34 cases (codec, contract/gate, session plan, debug-route control) |
| `src/testRelease/java/org/linkup/app/uwbspike/UwbSpikeReleaseRouteAbsentTest.kt` | new — 4 cases, the release proof |
| `docs/ops/ANDROID-UWB-SPIKE.md` | this file |

Unchanged: `androidx.core.uwb:uwb:1.0.0-alpha10` was already an `implementation` in
`android/app/build.gradle.kts` (no version catalog exists in this module, and no dependency was added);
`org.linkup.app.radar.PrecisionRanging` / `JetpackPrecisionRadio` (the parked product adapter) are
untouched; `docs/SPEC.md`, `core/ranging/*` and `QrPayloadCodec` are untouched.

## 7. Open items handed back to the lead

1. **The decisive number**: `Samples with a direction` per phone, per mark, on the two UWB Samsungs. If it
   stays 0, Android is distance-only in practice, like the iPhone may be.
2. **Play Services dependency**: alpha10's implementation is GmsClient-backed. A phone with the feature but
   without Play Services will read `UwbManager.isAvailable() = false`; the probe prints the exception text
   so that case is distinguishable from "no hardware".
3. **Peer capability is assumed, not exchanged** (§3). Extending the payload would change the shared URI
   shape the iOS twin froze; that is a spec decision, not a spike change.
4. **`RANGE 0x08` is still the lead's yes/no** (`UWB-FINDING` §3.3). This branch does not answer it and does
   not implement it; it makes the pair measurable so the answer can be made on evidence.
