# UWB-FIELD-TEST — task `8f6f8cc3` (UWB-FIELD-KIT)

Field kit for the UWB/ranging stack on `main` at merge `6b6f976` (`core/uwb` capability contract +
vectors, the multi-start motion-bearing solver with refusal rules, the gated Jetpack UWB precision
ranging adapter with 5/5 tests).

Order is deliberate: **iPhone ↔ iPhone first** (the first field test), then **Android ↔ iPhone** as a
must-not, then the **Android capability gate** the APK proves. Rules are cited from
`docs/spec/UWB-CAPABILITY.md` (capability + fallback) and `docs/spec/UWB-FINDING.md` (states + copy);
they are not re-invented here.

Build under test (Android side):

| | |
|---|---|
| APK | `app-debug.apk` (`:app:assembleDebug`, BUILD SUCCESSFUL, 39 tasks) |
| **sha256** | `1b88a5a403388ddb74f2b21cb9ce669aa7ca7efcc913650ebc69655c1251e257` |
| size | 59 461 367 bytes |
| from `main` | `6b6f976ecde536bfe407f8c5d1f15b8ded642ee2` |
| package | `org.linkup.app` versionCode 1, versionName 1.0, minSdk 26, targetSdk 35 |

iOS has no shipped binary — it is built from the same commit in Xcode (§1.2).

---

## How to test (six lines)

1. Put this same commit on **both** phones (Android: `adb install -r app-debug.apk`; iPhone: Xcode run).
2. Both phones: Bluetooth ON, Precise Location ON, LinkUp open on the **Radar** tab, screens awake.
3. Tape four marks on the floor: **0.5 m, 1 m, 3 m, 5 m** from phone A.
4. Stand phone B on each mark in turn; at each mark read the friend row, then tap its **Find** button.
5. Write down per mark in §4: does a **number** appear (and its value), does an **arrow** appear, and the **exact words**.
6. **A metre number under 5 m, or an arrow at any mark, is a FAIL** unless that pair's section says a fresh UWB session is live.

---

## 0. The one thing to know before you walk into the room

**Neither platform can start a UWB session in this commit.** Both sides are built, gated and
unit-tested; on both sides the token exchange is deliberately unwired. Verified on the branch:

| Platform | Evidence | Effect |
|---|---|---|
| Android | `MainActivity.kt:2132` passes `uwb = null` to the radar plot | no UWB fix ever reaches the screen |
| Android | `PrecisionRanging.kt` defaults `deviceValidationApproved = false`, `exchange = null` | no session can start |
| Android | `androidPrecisionRanging(context)` is **never called** from `MainActivity` | the adapter is dead code in the app |
| Android | no `UWB` / `Precise` string exists in `MainActivity.kt`, `ui/*.kt`, `strings.xml` | nothing to read even if it ran |
| iOS | `AppState.swift:813-817` builds `RadarUWBCoordinator(… exchange: nil)` | `start()` guard `let exchange` fails → returns immediately |
| iOS | `PrecisionRanging.swift:106` requires `exchange.isAvailable` | flag on is still not enough |
| iOS | `RadarUWBPolicy` flag `linkup.radar2Uwb.v1`, **default OFF** | opt-in, and still no token path |

So the honest expectation for **both** field tests is: **"direction unknown", BLE/GPS bound at best,
no arrow.** That is the correct result for this commit, not a bug to file.

Why the whole stack exists without a live path: the missing piece is the **token exchange**, and it
is tracked as its own task (`89220f17`, §1.1). Until it lands there is nothing to range with.

### 0.1 Hardware on the build host

The only attached device here is a **Samsung Galaxy A36 (SM-A366B), API 37**, and `pm list features`
reports **no `android.hardware.uwb`** — matching `UWB-FINDING.md` §5.2 ("our A36 has neither UWB nor
`wifi.rtt`"). This workstation can therefore validate exactly one cell: **Android, UWB absent → gate
closed** (§3). Every "with UWB" row needs hardware nobody has attached: a UWB Android (Pixel 8 Pro /
S24 Ultra class) and two U1-or-later iPhones.

---

## 1. iPhone ↔ iPhone — the first field test

> ### STATUS: BLOCKED on task `89220f17`
>
> `89220f17` — *IOS-UWB-SPIKE-IPHONE: iPhone-to-iPhone UWB ranging in a debug build (distance +
> direction), token via QR, no wire change* — is **OPEN and unowned** on the bus. It does not exist
> on `main`. Related: `70c69146` (UWB-SPIKE-BRIDGE) is also OPEN.
>
> **There is no UWB spike screen on `main`.** The QR codes in the app today are *pairing* codes
> (`MessagesView.swift`, `RadarView.swift` "Scan code" / "My code"), not Nearby Interaction discovery
> tokens. `NIDiscoveryToken` exists only inside `NearbyInteractionPeerRanging.swift:30-43`, and no
> screen renders it as a QR and no scanner feeds one back.
>
> §1.3 is the procedure to run **once `89220f17` lands**. §1.4 is what you can run **today**. Do not
> report §1.3 as passing before the spike exists — that would be inventing a result.

### 1.1 What is actually on `main` for iOS

| Piece | File | State |
|---|---|---|
| NI peer session, token archive/run, pause/invalidate | `Radar/NearbyInteractionPeerRanging.swift` | complete |
| session state machine, consent, freshness, modes | `Radar/PrecisionRanging.swift` | complete |
| device-frame → world bearing math, honest `nil` | `Radar/RadarUWBCoordinator.swift` (`UWBDirectionMath`) | complete, unit-tested |
| feature flag `linkup.radar2Uwb.v1` | `RadarUWBCoordinator.swift:9-16` | default **OFF** |
| token exchange provider | injected as `exchange:` | **`nil` in the app** (`AppState.swift:813-817`) |
| QR token screen + scanner | — | **absent** → `89220f17` |

The bearing math already refuses to invent an angle: `UWBDirectionMath.relativeAzimuthDegrees` returns
`nil` when the horizontal projection is `< 0.05` (peer directly overhead/underneath). That refusal is
the behaviour the field test is meant to confirm on hardware.

### 1.2 Build the iOS side (10 min, once)

1. On a Mac with Xcode, check out **`6b6f976ecde536bfe407f8c5d1f15b8ded642ee2`** — the same commit as
   the Android APK, so both phones are the same code.
2. Open `ios/LinkUp.xcodeproj`, pick a physical **UWB iPhone** (U1 or later — iPhone 11 and later,
   **not** iPhone 16e / SE, which have no UWB), set your team, run.
3. Both phones get the same build. Note both model names and iOS versions for §4.
4. Leave the UWB flag **OFF** for the baseline run (§1.4). Only enable it for §1.3.

### 1.3 The iPhone ↔ iPhone procedure — run only after `89220f17` lands

Concrete steps, standing next to the other person. Each step tagged so you can tell what the spike
must provide versus what already exists.

1. **Enable the flag on both phones** — the spike may keep its own switch; if it uses the existing
   one, launch argument `-linkup.radar2Uwb.v1 YES` or UserDefaults key `linkup.radar2Uwb.v1 = true`
   (`RadarUWBCoordinator.swift:9-16`). `[exists today]`
2. **Both phones: Radar tab, foreground, screens awake, Precise Location ON, Bluetooth ON.** Ranging
   is foreground-only; a backgrounded app must not range. `[exists today]`
3. **Phone A opens the UWB spike screen and shows its token as a QR.** `[PENDING 89220f17]` — confirm
   the actual screen name and button label on the built spike; this doc must not be trusted for
   wording that does not exist yet.
4. **Phone B scans the QR** with the spike's scanner. `[PENDING 89220f17]`
5. **Both sides start the session.** Each side must now have the *other's* token and call
   `session.run(NINearbyPeerConfiguration(peerToken:))` (`NearbyInteractionPeerRanging.swift:43`).
   `[partly exists]` — the run path exists; the wiring from a scanned token into it is the spike.
6. **Confirm a live session before measuring.** Expect a **distance figure** within ~1 s, and a
   direction only if the peer is not directly overhead/underneath. If nothing appears, stop — do not
   record distances from a dead session; file it against `89220f17` instead.
7. **Walk apart and record at 0.5 / 1 / 3 / 5 m.** Phone A stays put; phone B stands on each tape
   mark in turn. At each mark wait ~5 s, read the distance figure, note whether a **direction arrow**
   appeared or the screen said **"direction unknown"**, and write the **exact words**. Fill §4.
8. **Obstruction pass.** At the 1 m mark, step a body between the phones. Within ~2-3 s the arrow must
   vanish and the words must become "direction unknown". An arrow that persists is a **FAIL** — that
   is the "the arrow lies for a second" defect `UWB-FINDING.md` §5.1 exists to catch.
9. **Overhead pass.** Hold phone B directly above phone A. The math must return `nil` and the screen
   must say "direction unknown" — `UWBDirectionMath` refuses below `minHorizontalProjection = 0.05`.
10. **Background pass.** Home button, then back. The session must stop on background and must not
    resume by itself; NI does not auto-resume a suspended session (`uwb-repos-ios.md` V5).
11. **Camera assistance A/B** (only if you are also closing the accuracy prior): repeat step 7 with
    camera assistance **off**, then **on**. The off pass is what decides the product
    (`UWB-FINDING.md` §5.1); the on pass is the control that separates a measured angle from a
    camera-bought one. Never report a camera-assisted arrow as a radio measurement.

### 1.4 What you can run today (no spike needed)

Baseline run, ~5 minutes, and it is worth doing because it is the honest-baseline screenshot:

1. Both iPhones on the same `6b6f976` build, flag **OFF** (default).
2. Walk the same four marks: **0.5 / 1 / 3 / 5 m**.
3. Expected: **no UWB distance, no arrow, "direction unknown"** in words, BLE/GPS bound at best.
4. Then set the flag **ON** on both, repeat. Expected: **unchanged** — still no distance, still no
   arrow, because `exchange` is `nil` (`AppState.swift:813-817`) and `start()` bails at
   `PrecisionRanging.swift:106`.

If a UWB distance or an arrow **does** appear with `exchange: nil`, that is a genuine finding: report
it as a gate bypass, because the token path is supposed to be unreachable.

---

## 2. Android ↔ iPhone — a MUST-NOT section

**This pair must never show an arrow.** There is no public cross-platform ranging path, and the pair
must say **"direction unknown"** with a distance *bound* at best. An arrow here is a **bug we want
reported**, not a feature we want celebrated.

### 2.1 The evidence

`docs/research/uwb-repos-ios.md:18` on `main` grades the most serious public attempt and finds the
exchange works while the radio never starts:

> `dustedrob/multi-platform-uwb` @ `d152f0a` — "Cross-platform *discovery and config exchange work*;
> ranging **cannot start**."

and `:22`:

> "because there is no iPhone↔Android UWB ranging. What `dustedrob` adds is worse than a 'no' — it is
> a repo that [gets you to the verge]".

That is the state of the art: a KMP library wiring `NINearbyPeerConfiguration` /
`NINearbyAccessoryConfiguration` on iOS against `androidx.core.uwb` FiRa on Android, which gets the
token across and then has no way to actually range. Apple peer tokens are **not** FiRa credentials.

### 2.2 The contract refuses it, by design

| Rule | Source | Result |
|---|---|---|
| `mode_mismatch` → `useUwb: false` | `UWB-CAPABILITY.md` §3 check 7 | falls back to BLE; **no** auto-downgrade to a guessed path |
| `ni-accessory-compatible` needs API **36+** on both sides | §3 check 8 | most phones excluded today |
| accessory mode needs `securityApproved` on both | §3 check 9, `security_review` | static STS is **not** replay protection; stays off |
| no measured bearing ⇒ say so | `UWB-FINDING.md` REQ-C | `cross_platform` → `look_around` + "direction unknown" |

`UWB-FINDING.md` §6.5 maps `cross_platform` to `look_around` with
`Close by, no direction` / `<label> · direction unknown`.

### 2.3 What the screen must show

```
Friend row        Close by, no direction        (or "<name> · direction unknown")
Find overlay      Look around — direction unknown, follow the warmth
Arrow             NONE
Metre number      ONLY at >= 5 m, from BLE/GPS, and never presented as UWB precision
```

**Never**: a precision badge, a `±` figure sourced from UWB, an arrow, or a sub-5 m metre number on
this pair. `UWB-FINDING.md` §3 requirement is explicit — the app must stop advertising precision it
cannot deliver.

### 2.4 If you see an arrow on this pair

Highest-severity failure in this kit. Screenshot it, record both models and OS versions in §4, and
file it against the UWB finding path — it means a bearing was invented across a mode boundary, which
is exactly the defect class the refusal rules exist to prevent. Do **not** log it as "cross-platform
UWB works".

---

## 3. Android ↔ Android and the capability gate

The APK above exists to prove this gate — including on a phone with no UWB at all.

### 3.1 Gate absent / closed — the normal case, and the A36 case

`uses-feature-not-required` is why a no-UWB phone installs and runs normally:

```
uses-feature-not-required: name='android.hardware.uwb'     ← optional, not a filter
uses-permission:         name='android.permission.UWB_RANGING'  ← declared, never prompted at launch
```

Every denial reason, and what the tester sees (`UWB-CAPABILITY.md` §3):

| Condition | `reason` | On screen |
|---|---|---|
| radar closed or app backgrounded | `foreground_only` | BLE radar only |
| sharing with this friend off | `consent` | BLE radar only |
| no authenticated OOB exchange yet | `oob` | BLE radar only |
| either side no UWB hardware | `unsupported` | BLE radar only — **the A36** |
| either side `mode: none` | `unsupported` | BLE radar only |
| `UWB_RANGING` denied on either side | `permission` | BLE radar only; no launch prompt |
| Android vs iOS | `mode_mismatch` | BLE radar only — see §2 |
| accessory mode without sign-off | `security_review` | BLE radar only |

### 3.2 The hard rule below 5 m

BLE must **not** print a distance under 5 m (`RADAR6.rssiNumberMinM = 5`, `core/radar/radar.mjs:415`).
Shipped labels, `r6ListLabel` (`core/radar/radar.mjs:711`):

| BLE estimate | Friend row label |
|---|---|
| `< 5 m` | **`Close by, no direction`** |
| ≥ 5 m | `Nearby, no direction (~N m)` |
| no estimate | `Nearby, no direction` |

So at **0.5 m, 1 m and 3 m** — three of your four marks — the row must read exactly
`Close by, no direction`, with **no metre number**. A number there is the easiest thing in this kit
to get wrong, and it is a FAIL.

Shipped "no bearing" copy for verbatim comparison (`android/.../MainActivity.kt`):

| Where | Exact string | Line |
|---|---|---|
| friend row, no bearing | `<name> · direction unknown` | 1812 |
| friend list row | `Close by, no direction` / `Nearby, no direction` | 1928, 2026 |
| Find overlay, no bearing | `Look around — direction unknown, follow the warmth` | 2058 |
| Find overlay, no recent fix | `No recent location for this friend` | 2059 |

### 3.3 What to expect WITH UWB once the adapter is wired and approved

Target behaviour, not current behaviour (§0). Both sides UWB, API ≥ 31, permission granted, same
mode, OOB complete, radar open and foreground: all ten checks `ok`.

- a **distance in metres**, updating about once a second;
- **no arrow** on any phone whose capability query reports no azimuth — most Android UWB phones, by
  hardware, not by defect;
- **"direction unknown"** on the row unless a fresh measured bearing exists (REQ-C).

Contract labels (`core/uwb/uwb.mjs` `applyFix`): fresh + direction → `Precise · direction + distance`;
fresh distance only → `Precise · distance only`; older than 3 s → `UWB stale · BLE fallback`.

Walk out of range, body-block, background, or revoke permission: the figure and any arrow must
**disappear within ~2-3 s** and the row must fall back with "direction unknown". A figure or arrow
that persists after obstruction is a **FAIL**.

This path is unreachable in this commit; grade it `NOT RUN — adapter not connected`, never as a pass.

### 3.4 Two-phone Android steps (~15 min)

1. **Pair both phones**, both sharing position with each other; confirm each appears in the other's
   Radar friend list. An empty list is a pairing/discovery issue (`RADAR-3`), not UWB — file separately.
2. **Both on Radar tab**, foreground, screens awake, auto-lock off.
3. **Note the hardware gate**: `adb shell pm list features | grep -i uwb` → empty on the A36, present
   on a UWB phone. Record the pair.
4. **Take the four marks**: phone A fixed, phone B on 0.5 / 1 / 3 / 5 m, ~5 s settle at each.
5. **Read the row, then tap Find** and read the overlay. Record both in §4. Keep bodies out of the path.
6. **Grade**: no UWB → `Close by, no direction` at 0.5/1/3 m, no number, no arrow, overlay
   `Look around — direction unknown, follow the warmth`.
7. **Block at 1 m** with a body: precision and arrow must vanish within ~3 s.
8. **Background test**: Home, then return. Nothing may continue ranging; no session may survive.

---

## 4. The numbers to write down

One sheet per pair. Four marks, one row per mark. Write the app's **exact words** — do not paraphrase
into "about a metre", the wording is the contract.

**Run metadata**

| Field | Value |
|---|---|
| Date / time (local) | |
| Pair type | **iPhone↔iPhone** / **Android↔iPhone** / Android↔Android |
| Phone A model / OS / UWB? (y/n) | |
| Phone B model / OS / UWB? (y/n) | |
| Build | iOS `6b6f976` / Android APK `1b88a5a4…51e257` |
| UWB flag / spike present? | iOS `linkup.radar2Uwb.v1` on/off; spike `89220f17` y/n |
| Camera assistance | n/a / off / on |
| Environment | room size, crowding, obstacles |

**Per-mark record**

| Tape | Distance shown? (y/n) | Value | Δ vs tape | Arrow? (y/n) | Row: exact words | Overlay: exact words | Fresh? |
|---|---|---|---|---|---|---|---|
| **0.5 m** | | | | | | | |
| **1 m** | | | | | | | |
| **3 m** | | | | | | | |
| **5 m** | | | | | | | |

Record per mark, and state explicitly in the notes:

1. **`num_shown`** — y/n. Must be **n** at 0.5, 1, 3 m on any pair without a live UWB session.
2. **`num_value`** — the figure as printed, two decimals if it has them.
3. **`delta`** — `num_value − tape`.
4. **`arrow`** — y/n. Must be **n** on **every** Android↔iPhone mark, and on every mark today.
5. **`words`** — the row string, verbatim.
6. **`overlay`** — the Find overlay string, verbatim.
7. **`fresh`** — `fresh` if the last UWB observation is ≤ 3 s old, else `stale`
   (`UWB-CAPABILITY.md` §4); `n/a` when no session is live.
8. **`samples`** — 10 reads per mark if you have time (`UWB-FINDING.md` §5.1 asks 10 per distance).
   One read decides pass/fail; ten are what replace the σ prior.

**Provisional distance bars** — **not spec**, a starting bar derived from the 0.3 m UWB prior with
margin. Replace with the measured σ from your own samples:

| Tape | Provisional \|delta\| bar (live fresh UWB) |
|---|---|
| 0.5 m | ≤ 0.5 m |
| 1 m | ≤ 0.5 m |
| 3 m | ≤ 0.5 m |
| 5 m | ≤ 1.0 m |

When no session is live (every pair today), `delta` stays blank and the criterion is the **absence**
test: no number under 5 m, no arrow, "direction unknown" in words.

---

## 5. Pass / fail, condensed

| # | Check | Pass |
|---|---|---|
| G1 | Installs on a phone with **no** UWB | installs, launches, Radar works (§3.1) |
| G2 | No `UWB_RANGING` prompt at launch | no prompt until the feature is invoked |
| G3 | Row at 0.5 / 1 / 3 m without a live session | exactly `Close by, no direction`, **no number** |
| G4 | Arrow where no UWB session is live (any pair) | **never** |
| G5 | Arrow on Android↔iPhone | **never**; words say `direction unknown` (§2) |
| G6 | Obstructed at 1 m | precision + arrow gone within ~3 s |
| G7 | Background / lock | nothing ranges; no session survives |
| G8 | iPhone↔iPhone distance vs tape, spike present | inside the §4 bar, or record the real σ |
| G9 | Stale / overhead direction | never held; falls to `look_around` |

G1–G7 are gradeable **today** on the A36 and on two iPhones. G8 is **BLOCKED on `89220f17`**.
Android↔Android-with-UWB is **NOT RUN — adapter not connected**.

---

## 6. Where to file the result

- Gate-closed rows (§3.1), copy violations, and anything in §5 → UWB finding path with screenshot + §4 sheet.
- A shipped string that does not match §3.2 verbatim is a copy regression — cite the line numbers.
- A metre number under 5 m, an arrow on Android↔iPhone, or an arrow without a fresh fix is a
  **refusal-rule breach**: file against `core/uwb` + the finding copy map, because the rules exist
  and the screen disagreed with them.
- An iPhone↔iPhone session that never starts is **expected** until `89220f17` lands — file it as
  `BLOCKED`, not as a bug.
- Accuracy results feed `UWB-FINDING.md` §5.1/§5.2 and turn `uwbSigmaM` from a citation into an
  observation. Ten samples per mark.

---

## 7. Provenance

| | |
|---|---|
| Task | `8f6f8cc3` UWB-FIELD-KIT |
| Android build | `:app:assembleDebug`, BUILD SUCCESSFUL, 39 tasks, via `~/.cache/linkup-gradlew` (flock, whole invocation) |
| APK sha256 | `1b88a5a403388ddb74f2b21cb9ce669aa7ca7efcc913650ebc69655c1251e257` |
| APK size | 59 461 367 bytes |
| Source | `main` @ `6b6f976ecde536bfe407f8c5d1f15b8ded642ee2` |
| APK committed? | **No** — only this doc and `UWB-FIELD-KIT.sha256`. Rebuild from the SHA and it must match. |
| iPhone section | **BLOCKED** on `89220f17` (OPEN); bridge `70c69146` (OPEN) |
