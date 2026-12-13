# IOS-UWB-SPIKE — two iPhones, one debug build, distance live, an arrow only when the OS measured one

**Task `89220f17`.** Branch `feat/ios-uwb-spike-89220f17`, off `origin/main` @ `6b6f976`. **Debug-only. No wire
change. Nothing merged.**

This is the rig the human lead runs on hardware to answer three questions in one sitting:

1. Do two iPhones range at all (`NISession` running, distance live)?
2. Does the OS hand us a **direction**, or only a distance?
3. Does the screen stay honest when it does not — no arrow, "direction unknown", never a guess?

It exists because `docs/spec/UWB-FINDING.md` §5.1 field check A is the thing that decides whether
`§2.1` row 1 is `arrow`-capable or distance-only, and **only two phones can answer it**. Spec references:
`docs/spec/UWB-FINDING.md` (rules), `docs/research/uwb-repos-ios.md` (what the five mined sources actually
do), `docs/spec/UWB-CAPABILITY.md`, `docs/spec/FIND-COMPASS.md` (modes frozen).

---

## 1. What this rig is, and the four things it refuses

| Refusal | Why, with the citation |
|---|---|
| **No `RANGE 0x08` frame is ever sent** | `UWB-FINDING` §3.2: `0x08` is "Other → drop" in every shipped build; §3.3 is an unanswered yes/no; §3.4 keeps `RANGE` out of scope. The spike implements no frame, no key, no `session_id`, no sequence counter. The token never touches the LinkUp wire. |
| **No arrow without a measured direction** | `UWB-FINDING` REQ-C. `UWBSpikeFinding.declare` returns `arrowDeg` only from an OS-measured angle that is finite and ≤ 5 s old (FIND-COMPASS `arrowExitSec`); every other case is `look_around` + `… · direction unknown`. |
| **No two-decimal metre figure in product copy** | `UWB-FINDING` §6.6 rule 1 / `uwb-repos-ios.md` §7.2 B7: Apple's sample and all four mined repos print `Distance %.2f m`; we are not entitled to it. The product-shaped label is `~3.2 m` or `Close by`. The **raw** two-decimal number does exist on this screen, labelled `Distance (raw)`, because a tape check needs it — that is a measurement instrument, not attendee copy. |
| **No camera assistance in the v1 session** | Appendix R Q2 / `uwb-repos-ios.md` §7.1 V14, §7.3 D14. `isCameraAssistanceEnabled` is **off** by default and only an explicit operator toggle (`Camera assist control run`) turns it on, for the §5.1 A/B control that separates "the radio measured an angle" from "the camera bought one". When it is on, the screen says so in red. |

Two further limits, stated rather than implied:

- **iPhone↔iPhone only.** An iPhone can never range an Android phone (`uwb-repos-ios.md` §6.2 — no source
  does it, and the one that tried stops at the token). This screen never offers that pair and has no
  cross-platform arrow. The gate refuses a peer token that cannot measure distance.
- **Debug builds only.** Every file that can exchange a token is inside `#if DEBUG`; `tools/release_leak_sweep.py`
  passes on this branch (11 PASS / 0 FAIL). In a release build the code does not exist.

---

## 2. How the token gets across (out of band, by hand)

`NIDiscoveryToken` is serialised exactly one way — `NSKeyedArchiver.archivedData(withRootObject:requiringSecureCoding:)`,
decoded with `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from:)` (`uwb-repos-ios.md`
§7.1 V1/V2, three independent sources). Then `UWBSpikeTokenCodec` renders the bytes two ways:

| Form | Shape | Use |
|---|---|---|
| QR | `linkup://uwb-spike?v=1&c=<base64url>&k=<fnv1a32 hex>` | drawn by `QRCodeImage` (the same renderer as the attendee pairing code), read by the **existing** `QRScannerView` |
| Typed | `UWB1-XXXX-XXXX-…-XXXXXXXX` (Crockford base32, 4-char groups, checksum last) | read off the screen and typed, when the camera cannot see the other screen |

Both carry a checksum, both refuse mutations rather than repairing them: a single flipped character, a dropped
group, a wrong scheme/host/version, a non-alphabet character, a non-canonical base64url payload and an
**oversized token** are all refusals (`UWBSpikeTokenCodec.CodecError`). A typo can never quietly become a
session against the wrong peer.

**The size measurement the spec wants.** `UWB-FINDING` §3.1 has `token_len ≤ 420` for the parked `RANGE` frame
and records that no published archived-token size exists in any of the five sources — so it stayed a
measurement. This screen prints `Archived token: <N> B (RANGE cap 420 B)` from the live token, and the codec
refuses anything over the cap **without truncating** (§3.1's rule). Recording that number in §4 is one of the
two things this spike settles for free.

---

## 3. The exact two-phone steps

Hardware: **two iPhones with a U1/U2 radio** (iPhone 11 or later; **not** SE 2/3 or 16e — no UWB). Both must be
on the same build. One human per phone is easiest, but one human can do it by walking.

### 3.1 Build and install (on a Mac with Xcode)

```bash
git fetch origin feat/ios-uwb-spike-89220f17
git switch feat/ios-uwb-spike-89220f17
cd ios
xcodegen generate
# Device build for a connected phone (needs a signing team; Debug configuration):
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
  -destination 'generic/platform=iOS' \
  -configuration Debug \
  DEVELOPMENT_TEAM=<your team id> \
  -allowProvisioningUpdates build
# Install on both phones (repeat with each phone connected / chosen):
xcrun devicectl device install app --device <udid> \
  <DerivedData>/Build/Products/Debug-iphoneos/LinkUp.app
```

Checks before starting, on each phone:

1. **Settings ▸ Privacy & Security ▸ Nearby Interaction** exists and the app is listed (iOS 17+ names it
   "Nearby Interaction"; older builds fold it into the app's own switch).
2. Bluetooth and Location are allowed (the app asks for them on first run; the spike itself needs neither, but
   the app's first-run flow expects them).
3. Wi-Fi and cellular are irrelevant: **nothing in this path touches the network.**

### 3.2 Run the pair

Both phones: **Settings (tab) ▸ Developer ▸ UWB spike** (debug builds only; the row is "iPhone to iPhone UWB
spike").

1. **Phone A** — open the screen. Tap **Prepare** if the QR is not there yet (it prepares on appear).
   The QR appears, plus `Typed code (…)` and `Archived token: <N> B`. Write down:
   - `N` (archived token bytes),
   - the three capability rows at the top (`Precise distance`, `Direction`, `Extended distance`),
   - the iOS version on each phone.
2. **Phone B** — open the same screen and do the same. Note the same three numbers.
3. **Exchange codes, one direction at a time.** Two options:
   - *QR:* on phone B, tap **Scan**, point it at phone A's QR. The payload `linkup://uwb-spike?…` is captured
     into B's field ("Peer UWB code captured.").
   - *Typed:* on phone A, expand **Typed code**, read it out, type it into phone B's field.
4. **Phone B — tap Start ranging.** The system shows the **Nearby Interaction consent prompt** the first time
   ("Allow LinkUp to find devices near you"?). Allow it. B's `Phase` becomes
   `running · direction expected: true|false`.
5. **Phone B — tap Scan/Paste again with phone A's code is not needed**; instead phone A must start its own
   session against **B's** code (the token exchange is two-sided, exactly like Apple's sample: both phones need
   the other's token). So: on **phone A**, put B's code in and tap **Start ranging**, and allow the prompt.
   *Both phones must be running before either reports samples.*
6. Within 1–3 s each phone shows `Samples` climbing and `Distance (raw)` changing. Put the phones 1 m apart on
   a table, then walk one away.
7. **Watch `Samples with a direction`.** If it stays 0 while `Samples` climbs, that phone's session is
   distance-only: the screen shows `look_around`, `uwb_direction_missing` and `… · direction unknown`. That is
   a **result**, not a bug — it is the §5.1 answer for that phone.
8. If an arrow does appear, it is device-relative: `0°` = straight ahead, `90°` = to your right. It comes from
   `NINearbyObject.direction` through the shipped `UWBDirectionMath.relativeAzimuthDegrees` (no compass, no
   heading, no mirror ambiguity — nothing is inferred).

### 3.3 What each outcome means

| Observation | Meaning | Where it goes |
|---|---|---|
| `Samples` climbs, `Distance (raw)` tracks a tape within ~0.3 m | UWB peer ranging works between these two units | §5.1 `uwbSigmaM` |
| `Samples with a direction` climbs, an arrow appears | the OS measures direction with camera assistance **off** → `§2.1` row 1 is `arrow`-capable on this hardware | §5.1 decisive number |
| `Samples` climbs, `Samples with a direction` stays 0, `look_around` + `direction unknown` | distance-only, no arrow: the honest default | §2.1 row 1 is distance-only on this hardware |
| `Phase: refused: peer_no_precise_distance` | the other phone's token says it cannot measure distance (non-UWB phone, or < iOS 17 peer capability block) | record the models |
| `Phase: denied` | the NI permission was refused; the copy points at Settings | re-run after allowing |
| `Phase: stopped · invalidated: …permanent…` | `incompatiblePeerDevice` / `activeSessionsLimitExceeded` / `invalidConfiguration` — not retried on purpose (retrying a permanent cause loops) | record the code |
| `Checksum mismatch: expected … read …` | the code was mistyped or misread | retype or rescan; **do not** patch the codec |

**Do not** run the two phones in different rooms expecting a sample, and **do not** expect a sample from a
phone whose screen is off and app backgrounded — `UWB-FINDING` §3.1's envelope is foreground-only, and the rig
is for a tape measurement, not a background test.

---

## 4. Measurement sheet (§5.1 field check A)

Copy this table into the report and fill it in. `~` values are what the screen already prints.

```
Phone A: model / iOS / archived token B / Precise distance / Direction / Extended distance
Phone B: model / iOS / archived token B / Precise distance / Direction / Extended distance
Camera assistance: OFF for pass 1, ON for pass 2 (control). Note which is which per row.
```

| Distance (tape) | Pass | Samples | Samples w/ direction | NI distance (raw, m) | Δ vs tape | Arrow? | Relative azimuth vs geometric bearing |
|---|---|---|---|---|---|---|---|
| 0.5 m | off | | | | | | |
| 1 m | off | | | | | | |
| 2 m | off | | | | | | |
| 3 m | off | | | | | | |
| 5 m | off | | | | | | |
| 8 m | off | | | | | | |
| 2 m | **on** | | | | | | |
| 5 m | **on** | | | | | | |

Then, once, per phone pair:

| Record | Why it decides something |
|---|---|
| `direction != nil` rate with camera assistance **off** vs **on** | the decisive number for `§2.1` row 1: does a non-camera arrow exist at all |
| archived token size in bytes, max over ~20 sessions | settles `RANGE`'s `≤ 420` cap (`§3.1`): if it binds, the parked spec changes |
| first sample after `run` (`First sample after run`) | validates the 2 s REQ / 15 s timeout timings |
| behaviour on obstruction (body between the phones) | does a stale direction persist, or go `nil` promptly? decides whether "direction unknown" fires in time |
| behaviour on background / screen lock | validates the foreground-only envelope and `STOP` |
| `Timeouts / peer ended` counters | separates "out of range" from "peer closed" |

Use **Copy log** on either phone and paste the lines next to this table: they carry
`d=<metres> m az=<deg|nil>° via=direction|horizontalAngle` per sample and never carry the token.

---

## 5. Verification: what ran, what could not, and why

### 5.1 Ran here (executed, not claimed)

```
$ tools/ios/uwb_spike_pure_tests.sh
Test Suite 'UWBSpikeCodecTests' passed ... Executed 12 tests, with 0 failures
Test Suite 'UWBSpikeGateTests'  passed ... Executed 14 tests, with 0 failures
Test Suite 'All tests' passed      ... Executed 26 tests, with 0 failures (0 unexpected) in 0.017 s
   ↳ Testing Library Version: 6.3.2
   ↳ Target Platform: x86_64-unknown-linux-gnu
```

How: the two pure sources and the two test files are copied byte-for-byte into a throwaway SwiftPM package
named `LinkUp` (so the files' `@testable import LinkUp` needs no edit) and `swift test` runs the real XCTest
cases with Swift **6.3.2** from Fedora's `swift-lang` package. `tools/ios/uwb_spike_pure_tests.sh` reproduces it.

Source hashes at the verified revision:

```
ae0ccd7a410200fa55d179dc89242fad47a3db9be93791dface3d0984462e174  ios/LinkUp/Radar/UWBSpikeTokenCodec.swift
b90367c6405017e301dd61f0d6df16ed34dc8a8ee513bcf2bd76862c5e53fb6f  ios/LinkUp/Radar/UWBSpikeFinding.swift
9bcfa7f88aa47253c4a27dbbc3da65d5394b44e14ab4c2d53cf85a6c9dd49ed8  ios/LinkUpTests/UWBSpikeCodecTests.swift
93fd24937c9054769bc8e315df26b3f0e45242962659b15d6ccc6c9058740620  ios/LinkUpTests/UWBSpikeGateTests.swift
```

`ios/LinkUp/Radar/UWBSpikeSession.swift` was additionally **typechecked** against hand-written stubs of
`NearbyInteraction`, `UIKit` and `Combine` plus a signature-only shim for the product's `UWBDirectionMath`
(the stub is my transcription of the API surface, not the SDK). That found two real defects before review —
a main-actor `static` used as a default argument, and a missing `.unknown` case in the `didRemove` switch — both
fixed. It does **not** prove the real API matches the stub.

### 5.2 Could not run here, and exactly what is missing

| Required by the task | Status on this box | What is missing |
|---|---|---|
| `xcodebuild build-for-testing` | **NOT RUN** | This machine is Fedora Linux 45; `xcodebuild`, `xcrun` and `swiftc` (Apple's) do not exist. Xcode is macOS-only and cannot be installed here. |
| Device build (`-destination generic/platform=iOS`) | **NOT RUN** | Same, plus an Apple Developer **signing team + provisioning profile** and a paired iPhone. There is no keychain, no `DEVELOPMENT_TEAM`, and no device registered on this host. |
| The two-phone run itself | **NOT RUN** | Needs two UWB iPhones with this Debug build installed. |

Commands that produce the missing evidence, on a Mac (`ios/` directory):

```bash
xcodegen generate
# building for testing (compiles the app + both test targets, no signing needed for a simulator destination):
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -sdk iphonesimulator \
           CODE_SIGNING_ALLOWED=NO build-for-testing
# run the whole XCTest suite on a simulator:
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
           -destination 'platform=iOS Simulator,name=iPhone 15' \
           CODE_SIGNING_ALLOWED=NO test-without-building
# device build (needs a team + a connected iPhone):
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
           -destination 'generic/platform=iOS' -configuration Debug \
           DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build
```

The push of this branch also triggers the repo's `ios` CI job (`runs-on: macos-latest`, `.github/workflows/ci.yml`),
which runs `xcodegen generate`, a simulator build and `xcodebuild … test` over `LinkUpTests` — i.e. the two new
test files run on macOS there as well. That job is the first real compile of the SwiftUI + NearbyInteraction
files; the run URL is the reviewer's to read (this host has no GitHub token, so it cannot read run status).

### 5.3 What was deliberately not changed

- `NearbyInteractionPeerRanging.swift` (the product adapter) is untouched. `UWB-FINDING` §4.2 calls its
  `isAvailable` a "gate defect" because it tests only `supportsPreciseDistanceMeasurement`; **it never lies**,
  though, because `UWBDirectionMath.directionSource` emits a `NaN` bearing whenever `direction` is `nil`. The
  reporting gap is closed in the spike by `UWBSessionGate` (local **and** peer capability combined), which is
  the shape §4.2 asks for; moving the product adapter to it is a separate, reviewable change.
- `AppState.swift`, `QRPayload`, `docs/SPEC.md` §5.1 and `core/ranging/*`: untouched. No `0x08`, no new URI
  host in the shipped parser (the spike's `linkup://uwb-spike` host is refused by `QRPayload` on purpose, and
  only the DEBUG-only `spikePayloadHandler` in `QRScannerView` sees it first).
- `WRITE`-side of the app: nothing. Both new screens are reachable only from **Settings ▸ Developer**.

---

## 6. Files

| File | Change |
|---|---|
| `ios/LinkUp/Radar/UWBSpikeTokenCodec.swift` | new — token codec: URI + typed code, checksum, refusals, 420 B cap |
| `ios/LinkUp/Radar/UWBSpikeFinding.swift` | new — `UWBPeerCapabilities`, `UWBSessionGate` (local+peer gate, V14 camera decision), `UWBSpikeFinding.declare` (arrow/`look_around`/`no_data` + reason) |
| `ios/LinkUp/Radar/UWBSpikeSession.swift` | new, `#if DEBUG` — one `NISession`, V1–V12 lifecycle, sample counters, field log |
| `ios/LinkUp/Views/UWBDebugSpikeView.swift` | new, `#if DEBUG` — the screen described above |
| `ios/LinkUp/Views/QRCodeImage.swift` | new — the QR renderer extracted verbatim from `QRPairingSheet` so both codes are drawn by one path |
| `ios/LinkUp/Views/MessagesView.swift` | the pairing sheet now calls `QRCodeImage.make(from:context:)`; body unchanged |
| `ios/LinkUp/Views/QRScannerView.swift` | `#if DEBUG` `spikePayloadHandler` + an explicit `init` (private stored properties make the memberwise one file-private); `QRScannerView()` behaviour unchanged |
| `ios/LinkUp/Views/DeveloperView.swift` | one `NavigationLink` to the spike screen |
| `ios/LinkUpTests/UWBSpikeCodecTests.swift` | new — 12 cases: round trips, known-answer checksum, typo/truncation/oversize/scheme refusals |
| `ios/LinkUpTests/UWBSpikeGateTests.swift` | new — 14 cases: gate decisions, camera matrix, arrow/staleness/NaN refusals, pinned reason strings |
| `tools/ios/uwb_spike_pure_tests.sh` | new — runs the 26 cases with no Xcode (§5.1) |
| `docs/ops/IOS-UWB-SPIKE.md` | this file |

## 7. Open items this rig hands back

1. **The decisive number** — `direction != nil` with camera assistance off (§5.1). If it is 0 on both phones,
   `§2.1` row 1 is distance-only in practice and the iPhone arrow needs either the camera (ruled out for v1) or
   a walk solve (Android-only today).
2. **Archived token bytes.** If any real token exceeds 420 B, the parked `RANGE` cap binds and §3.1 changes
   before any approval.
3. **`RANGE 0x08` is still the lead's yes/no** (`UWB-FINDING` §3.3). This branch does not answer it and does
   not implement it; it makes the *pair* measurable so that answer can be made on evidence.
