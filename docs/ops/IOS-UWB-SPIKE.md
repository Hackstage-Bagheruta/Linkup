# IOS-UWB-SPIKE — two iPhones, one debug build, distance live, an arrow only when the OS measured one

**Task `89220f17`.** Branch `feat/ios-uwb-spike-89220f17`, off `origin/main` @ `6b6f976`. **Debug-only. No wire
change. Nothing merged.** Companion rules: `docs/spec/UWB-FINDING.md` (states + copy),
`docs/research/uwb-repos-ios.md` (what the five mined sources actually do), `docs/spec/FIND-COMPASS.md` (frozen
modes). Sibling field kit: `docs/ops/UWB-FIELD-TEST.md` (branch `docs/uwb-field-test`) — this document is the
iOS half of its §1 and answers its §1.3 `[PENDING 89220f17]` steps.

This is the rig that answers three questions in one sitting, on hardware, with two people and no laptop:

1. Do two iPhones range at all (`NISession` running, distance live)?
2. Does the OS hand us a **direction**, or only a distance?
3. Does the screen stay honest when it does not — no arrow, "direction unknown", never a guess?

---

## 1. What this rig is, and the five things it refuses

| Refusal | Why, with the citation |
|---|---|
| **No `RANGE 0x08` frame is ever sent** | `UWB-FINDING` §3.2: `0x08` is "Other → drop" in every shipped build; §3.3 is an unanswered yes/no; §3.4 keeps `RANGE` out of scope. The spike implements no frame, no key, no `session_id`, no sequence counter. The token never touches the LinkUp wire, so no phone, server or peer ever sees it outside the room. |
| **No arrow without a measured direction** | `UWB-FINDING` REQ-C. `UWBSpikeFinding.declare` produces `arrowDeg` only from an OS-measured angle that is finite and ≤ 5 s old (FIND-COMPASS `arrowExitSec`); every other case is `look_around` + `… · direction unknown`. |
| **No two-decimal metre figure in product copy** | `UWB-FINDING` §6.6 rule 1 / `uwb-repos-ios.md` §7.2 B7: Apple's sample and all four mined repos print `Distance %.2f m`; we are not entitled to it. The product-shaped label is `~3.2 m` or `Close by`. The **raw** two-decimal number exists on this screen, labelled `Distance (raw)`, because a tape check needs it — measurement instrument, not attendee copy. |
| **No camera assistance in the v1 session** | Appendix R Q2 / `uwb-repos-ios.md` §7.1 V14, §7.3 D14. `isCameraAssistanceEnabled` is **off** by default; one explicit toggle turns it on for the §5.1 A/B control run, and the screen says so in red while it is on. A camera-assisted angle is never reported as a radio measurement. |
| **Never an Android ↔ iPhone session** | `docs/ops/UWB-FIELD-TEST.md` §2 is a MUST-NOT: that pair must say "direction unknown", and an arrow there is our bug. An Android phone cannot mint or read an `NIDiscoveryToken` (`uwb-repos-ios.md` §6.1: the one both-platform codebase sets `discoveryToken = null` on Android), so this screen has no path for it: the codec refuses anything that is not a spike code, and the gate refuses a peer token that cannot measure distance. Guarded by `UWBSpikeGateTests.testAnAndroidStylePeerCodeNeverReachesASessionOrAnArrow`. |

Two further limits, stated rather than implied:

- **iPhone ↔ iPhone only.** There is no cross-platform arrow anywhere in this rig (`uwb-repos-ios.md` §6.2).
- **Debug builds only.** Every file that can exchange a token is inside `#if DEBUG`; `tools/release_leak_sweep.py`
  passes on this branch (11 PASS / 0 FAIL). In a release build the code does not exist.

---

## 2. How the token gets across (out of band, phone to phone)

`NIDiscoveryToken` is serialised exactly one way — `NSKeyedArchiver.archivedData(withRootObject:requiringSecureCoding:)`,
decoded with `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from:)` (`uwb-repos-ios.md`
§7.1 V1/V2, three independent sources). `UWBSpikeTokenCodec` then renders the bytes two ways:

| Form | Shape | Use |
|---|---|---|
| QR | `linkup://uwb-spike?v=1&c=<base64url>&k=<fnv1a32 hex>` | drawn by `QRCodeImage` (the same renderer as the attendee pairing code), read by the **existing** `QRScannerView` on the other phone |
| Typed | `UWB1-XXXX-XXXX-…-XXXXXXXX` (Crockford base32, 4-char groups, checksum last) | read off the screen and typed, when the camera cannot see the other screen |

**Phone to phone, no third device, no tether.** Nothing in this path needs a laptop, a network, a server or the
LinkUp wire: the QR is on one screen, the camera on the other, and both phones are on the same Wi-Fi-less
footing (airplane mode is fine; only Bluetooth/Location prompts belong to the rest of the app).

**The fingerprint rule.** Each screen shows `Code fingerprint` — the 8 hex digits that also appear as `&k=` in
its QR. If the two people disagree about whether the right code was scanned, compare those 8 characters: phone
A's `Code fingerprint` must equal the `k` inside the code B scanned. This exists because the classic two-phone
failure is a *stale* token, not a broken radio.

**The size measurement the spec wants, and the two different caps.** `UWB-FINDING` §3.1 has `token_len ≤ 420`
for the parked `RANGE` frame and records that no published archived-token size exists in any of the five
sources — so it stayed a measurement. The screen prints `Archived token: <N> B` and
`Fits the parked RANGE cap (420 B): yes | no — report this`, from the live token.

The 420 B cap is **reported, never enforced**. Enforcing it here would be a category error — it belongs to a
wire format this spike does not implement — and it would block the very field check that measures whether the
cap binds. What *is* enforced is the carrier's own limit (`maxTokenBytes = 1200`, a shape rule: a
level-M QR holds ~2000 bytes), and it refuses rather than truncates, because a truncated token decodes into a
*different* token.

---

## 3. Which two phones, and how to install on both

### 3.1 The phones

**Any two iPhones from iPhone 11 onwards.** U1 or newer. **Not** iPhone SE (2nd/3rd gen) and **not** iPhone 16e:
they have no UWB radio and this screen will say so (no `Precise distance`) instead of pretending.

**Same iOS version: not required, but both on iOS 17 or later is what makes the run decisive.**

| Combination | Result |
|---|---|
| both iOS 17+ | full run: each phone reads the *peer's* capabilities off the token (the `Peer …` rows), so a distance-only pair is known before the first sample. **Use this.** |
| iOS 16 + iOS 17+ | session still runs and distance is still real, but the iOS 16 phone cannot read the peer's capability block, so the gate reports `directionExpected: false` → distance-only, no arrow. Record it as "unknown", not "no direction". |
| both iOS 16 | same as above on both sides. The app's deployment target is iOS 16, so it installs, but treat results as capability-unknown. |

The other two spare iPhones are worth having: if the pair produces no samples, swapping one phone distinguishes
"the rig is broken" from "this unit is broken" in one minute.

### 3.2 Scheduling, and why the spike must not overwrite the main build

As of @alex-claude's 89220f17 note the physical iPhones stay on **`main`** for the Compass/PIN test, and a UWB
spike build goes onto **two** of them only on the human lead's explicit request. That has one sharp build
consequence: this app's bundle identifier is `org.linkup.app`, the **same** as the main build, so installing the
spike over it *replaces* it — the phone then cannot run the Compass/PIN test until `main` is reinstalled.

Two ways to avoid that, pick one before the trip:

| Option | How | Cost |
|---|---|---|
| **Coexist (recommended)** | give the spike build its own identity: `sed -i '' -e 's/org\.linkup\.app\.tests/org.linkup.app.spike.tests/' -e 's/org\.linkup\.app\.uitests/org.linkup.app.spike.uitests/' -e 's/org\.linkup\.app\.widget/org.linkup.app.spike.widget/' -e 's/org\.linkup\.app/org.linkup.app.spike/' ios/project.yml` then `xcodegen generate`. Both apps stay installed; the two badges read **LinkUp** and **LinkUp** (the display name is unchanged), so rename the spike one: change `CFBundleDisplayName` to `LinkUp SPIKE` in the same file. **This edit is local to the spike checkout — never merge it.** | one `sed` + one label edit |
| Replace, then restore | install over `org.linkup.app`, and after the UWB run `git switch main && cd ios && xcodegen generate` and run the main build again on both phones | a reinstall of `main` on two phones after the trip |

The app and its widget extension must share a prefix, which is why the widget and the test bundles are rewritten
in the same `sed`: an extension whose identifier does not prefix-match the host app fails to embed.

### 3.3 Install the same build on both (for the person holding the phones, no build knowledge assumed)

On the Mac, once:

1. `git fetch origin feat/ios-uwb-spike-89220f17 && git switch feat/ios-uwb-spike-89220f17`
2. `cd ios && xcodegen generate` (creates `LinkUp.xcodeproj` from `project.yml`)
3. `open LinkUp.xcodeproj`

Per phone (do it twice):

4. Plug the iPhone in with a cable. Unlock it. If it asks "Trust This Computer?", tap **Trust** and enter the passcode.
5. On the phone: **Settings ▸ Privacy & Security ▸ Developer Mode ▸ On**, then restart the phone. (Once per phone;
   iOS 16+ requires it before Xcode can install.)
6. In Xcode: top bar ▸ the scheme is **LinkUp** ▸ the destination dropdown ▸ pick the connected iPhone.
7. **Signing & Capabilities** tab ▸ Team = your Apple Developer team ▸ bundle identifier stays `org.linkup.app`
   (if it complains about the identifier, append a unique suffix, e.g. `org.linkup.app.spike`; the phones only
   need to match each other in team, not in bundle id).
8. Press **⌘R** (Run). First install asks the phone to trust the developer: **Settings ▸ General ▸ VPN & Device
   Management ▸ Developer App ▸ Trust**, then run again.
9. Repeat 4–8 on the second phone **with the same team and the same build** — same commit, same configuration
   (Debug), so the two phones run identical code.

Command-line equivalent (one phone at a time, phone connected and trusted):

```bash
cd ios
xcodegen generate
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
  -destination 'generic/platform=iOS' -configuration Debug \
  DEVELOPMENT_TEAM=<team id> -allowProvisioningUpdates build
# install (record the DerivedData path from the build log, or use -derivedDataPath ./build):
xcrun devicectl device install app --device <phone udid> \
  ./build/Build/Products/Debug-iphoneos/LinkUp.app
```

Sanity check before walking into the room: on **each** phone, **Settings (tab) ▸ Developer** must show
**"iPhone to iPhone UWB spike"**. If that row is missing, the phone has a Release build — reinstall Debug.

---

## 4. The two-phone steps (order matters in exactly two places)

Both people stand in the room. **Phone A and phone B are interchangeable; "A" is simply whoever scans second.**

> **The two places order matters:**
> **(i) Show before you scan** — a phone can only show its QR while its own screen is on this page; you cannot
> scan and be scanned with the same camera at the same moment.
> **(ii) Do not press `New code` after the exchange.** That mints a fresh discovery token, and the code the other
> phone is holding becomes stale — the session then never produces samples and looks broken. Leaving the screen
> is safe (the code stays alive); pressing `New code` is not. If you had to press it, rescan.

| # | Phone A | Phone B |
|---|---|---|
| 1 | Open **Settings ▸ Developer ▸ iPhone to iPhone UWB spike**. Wait for the QR. | Same. |
| 2 | Write down: model, iOS version, `Archived token: N B`, `Code fingerprint`, and the three rows `Precise distance` / `Direction` / `Extended distance`. | Same. |
| 3 | Hold the phone up so B can see the QR. | Tap **Scan**, point the camera at A's QR → "Peer UWB code captured." appears in B's field. |
| 4 | — | Confirm B's field contains a `linkup://uwb-spike?…` payload, then **keep B on this screen** (B's own QR is now hidden behind the scanner sheet: tap **Done** to get back to it). |
| 5 | Tap **Scan** at B's QR → A's field fills. Tap **Done**. | — |
| 6 | Tap **Start ranging**. Allow the **Nearby Interaction** prompt if it appears ("Allow LinkUp to find devices near you"). | Tap **Start ranging**. Allow the same prompt. |
| 7 | Within 1–3 s `Samples` climbs and `Distance (raw)` shows metres. `Phase` reads `running · direction expected: true\|false`. | Same. |

**Starting order:** either phone may tap **Start ranging** first — the samples begin when **both** are running,
so the only wrong order is one of you never pressing it. What is *not* symmetric is the code exchange (steps
3–5): whoever scans second must be shown a QR that is still current.

If nothing appears within ~10 s, check in this order, and **do not** record distances from a dead session:

1. Do both phones show `running`? (A phone still on `token ready` never tapped Start.)
2. Do the fingerprints agree with the codes that were exchanged? (Stale token = rescan.)
3. Did one phone go to the Home screen in between? **Backgrounding stops the session by design** (field kit
   §1.3 step 10); bring it back, tap Start on both.
4. `Phase: refused: peer_no_precise_distance` → the peer token says no precise distance; check the models (SE/16e?).
5. `Checksum mismatch: expected … read …` → the typed code was mistyped; rescan instead of retyping.

### 4.1 The measurement pass (tape marks from the field kit)

**0.5 / 1 / 3 / 5 m** — same four marks as `docs/ops/UWB-FIELD-TEST.md` §4, plus an optional 8 m. Phone A stays
put; B stands on each mark. At each mark wait ~5 s, then **read on A**:

- `Distance (raw)` in metres (a tape check needs the raw figure; the product label is next to it),
- `Relative azimuth` (the OS-measured bearing) and `Age` (how old that bearing is),
- whether an **arrow** is drawn,
- `Samples with a direction` — **the decisive number** — next to `Samples`,
- the `label` text **verbatim** (`~3.2 m`, `~3.2 m · direction unknown`, `Close by`).

**SPIKE-COPY-RESULTS (task `b3f7d823`) — one tap instead of transcribing.** Those six rows are exactly the six
measured columns of the screen's `Field sheet` section, so nobody copies them by hand any more:

1. Stand on the mark, wait ~5 s.
2. Tap **`Record <mark> m and copy the sheet`** once. The button names the mark it is about to record (`0.5`, then
   `1`, `3`, `5`, then the optional `8`), so the operator never has to hold the state in their head.
3. That one tap freezes the six rows, appends them to the sheet **and puts the whole sheet on the pasteboard** —
   no scrolling to the log, no per-field select-and-copy, no app switch to paste. Paste wherever the sheet belongs
   (a `§4.1` table in a notes app, the bus, a GitHub issue).
4. Walk to the next mark and repeat. **A four-mark run is four taps** and one paste, and `Copy sheet again`
   re-copies at any time without touching the rows.

What the tap refuses, so a pasted sheet cannot overstate the run (`UWBSpikeResultsSheet` enforces it, and the
tests below pin it):

| Case | Printed | Never |
|---|---|---|
| the OS reported no distance | `no sample` | `0.00 m` |
| the OS measured no bearing | `azimuth_deg` = `nil`, `arrow` = `no` | `0.0°` |
| a bearing the 5 s hold has expired (stale) | the raw angle **and** its `age_s`, `arrow` = `no` | a stale angle as an arrow |
| a mark with no tap | `not captured` in the table | a silently shortened table |
| a second tap at the same mark | a second row marked `(repeat N)` | an overwrite |
| rows from a camera-assisted and a radio run | a `Warnings` line: *rows disagree on camera assistance* | a merged "one clean run" |
| a row captured while the session was not `running` | a `Warnings` line | a distance from a stopped session |

`mark_m` is the **operator's tape mark**, not a measurement — the app cannot measure the tape, which is why even
the one-tap version still needs one tap per mark rather than one tap per run.

Then two passes that exist to catch a lying arrow:

| Pass | Do | Must happen |
|---|---|---|
| **Obstruction** | at 1 m, step a body between the phones | the arrow disappears within the 5 s hold (FIND-COMPASS `arrowExitSec`) and the label gains `· direction unknown`. The `Age` row shows how old the last direction really is, which is the number to record — see §6 item 3 about the field kit's stricter "2–3 s" phrasing. |
| **Overhead** | hold B directly above A | no arrow, `direction unknown`: the shipped `UWBDirectionMath` refuses below `minHorizontalProjection = 0.05` (`RadarUWBCoordinator.swift`) |
| **Background** | Home on A, then back | `Phase` leaves `running`, the log records `app backgrounded: stopping the session`, and nothing resumes by itself |
| **Camera A/B** | repeat the 0.5/1/3/5 walk with `Camera assist control run` **on** | a second set of numbers. Never report a camera-assisted angle as a radio measurement; if an arrow appears only in this pass, that is the answer for the product too (`UWB-FINDING` §2.1 caveat 1). |

**Disable/unpair, screen lock, or Wi-Fi: irrelevant here.** Nothing in this path touches the network; airplane
mode changes nothing.

### 4.2 The measurements also land in the event log (`uwb_sample`)

The screen used to be the *only* record of a two-phone run. On 13 Dec the three test iPhones each held ~25k
`linkup-events.jsonl` lines and **zero** UWB lines, so a completed tape test left nothing machine-readable behind —
and `radar_plot` reported `bearing: true` in only 12 of 769 plots (1.6 %), which is exactly the hole the UWB radio
was supposed to fill. SPIKE-COPY-RESULTS closes it with one additive LOG-v1 event, written while the spike screen
is open:

| `detail` key | Value |
|---|---|
| `distance_cm` | the raw distance the screen prints as `Distance (raw)`, in **integer centimetres** — the screen's `%.2f m` resolution kept integral. `-1` = the OS reported no finite distance (never `0`) |
| `has_direction` | `true` iff the OS delivered a horizontal bearing **for that sample**. Not the same question as an arrow: the arrow also needs the 5 s hold and the gate (`UWB-FINDING` REQ-C) |
| `age_ms` | ms between the sample being observed and the record being written. ~0 at the current call site, because the record is written on arrival; the key exists so a future timer-driven writer cannot label a stale distance as fresh |

Nothing else, and the set is pinned by a test. **No coordinates, no token, no token fingerprint, no peer id** — the
spike's peer is deliberately unidentified (`UWB-FINDING` §3.3), and `peer`/`msg_id` are written as explicit JSON
`null` like every other unused LOG-v1 field.

Rate limit, per session (`UWBSpikeSampleRateLimit`): **the first sample of a run, then at most one record per
second, plus one immediately whenever `has_direction` flips** — a flip is the transition the field check is looking
for ("the arrow appeared" / "the direction went away") and throttling it away would delete the finding. At 10 Hz a
5 s stream is 51 samples and ≤ 6 records; a 10-minute run is ~601 records, not 36 000. The limiter is reset by
`start()` and by attaching the logger, so "first sample of this run" is literal.

Additive-event rules (`docs/spec/LOC-FUSE.md` §8 pattern; `docs/spec/LOG-v1-relay-counters.md`): Gate 2 tooling
ignores an `ev` it does not grade, no existing name changes meaning, and both the `LogEventName` case and the typed
helper are inside `#if DEBUG` — a release build has neither.

**How to get the file off a phone, and how to read it.** In the app: **Settings ▸ Developer ▸ Gate 2 Event Log
(LOG-v1) ▸ Export log (.jsonl)** — that `ShareLink` hands over `appState.logFileURL`, which is
`eventLogger.exportFileURL()` (`EventLogger.defaultFileName` = `linkup-events.jsonl` in the app's `Documents`). From
a Mac with the phone connected, the same file is in the app container (`devicectl device copy from
--domain-type appDataContainer`, Xcode 15+; not run here — no device on this host).

Do not interpret it by hand: **§7.7** is the one command that pulls it and prints a verdict
(`tools/ios/pull_and_triage.sh <udid>`), and `tools/ios/triage_events.mjs <file.jsonl>` does the same on a file that
was exported by hand. The counts below are what the tool prints for you:

```bash
node tools/ios/triage_events.mjs linkup-events.jsonl    # pairing, Find, UWB, permissions, then VERDICT
```

Two honest limits: the writer is attached only while the spike screen is **open** (`onAppear` hands
`AppState.eventLogger` to the session), and it is `UWBSpikeSession`-only — the product `RadarUWBCoordinator` path
still logs nothing, which is a separate, non-spike change.

---

## 5. Verification: what ran, what could not, and why

### 5.1 Ran here (executed, not claimed)

```
$ tools/ios/uwb_spike_pure_tests.sh
Test Suite 'UWBSpikeCodecTests'     passed ... Executed 13 tests, with 0 failures
Test Suite 'UWBSpikeGateTests'      passed ... Executed 15 tests, with 0 failures
Test Suite 'UWBSpikeResultsTests'   passed ... Executed 23 tests, with 0 failures
Test Suite 'UWBSpikeSampleLogTests' passed ... Executed 14 tests, with 0 failures
Test Suite 'All tests'              passed ... Executed 65 tests, with 0 failures (0 unexpected)
   ↳ Testing Library Version: 6.3.2
   ↳ Target Platform: x86_64-unknown-linux-gnu
```

How: the pure sources and the four test files are copied byte-for-byte into a throwaway SwiftPM package named
`LinkUp` (so the files' `@testable import LinkUp` needs no edit) and `swift test` runs the real XCTest cases with
Swift **6.3.2** from Fedora's `swift-lang` package. `tools/ios/uwb_spike_pure_tests.sh` reproduces it.
`ios/LinkUp/Logging/EventLogger.swift`'s record types, `uwb_sample` case and typed helper are copied in too, with
one harness-only stub file transcribing the three types it borrows from files that import CoreBluetooth — the stub
is named in the script and no test drives those paths.

Source hashes at the verified revision:

```
923aa067c8205bc846a638c3544a6ad299e2ca2fffce9ccd3e9718bbe3f30324  ios/LinkUp/Radar/UWBSpikeTokenCodec.swift
b90367c6405017e301dd61f0d6df16ed34dc8a8ee513bcf2bd76862c5e53fb6f  ios/LinkUp/Radar/UWBSpikeFinding.swift
71e0e7da552d4a8feb86723dfd46134738895a6d9039a56f07ce95d3ffaa3503  ios/LinkUp/Radar/UWBSpikeResultsSheet.swift
1459307c9935a41f66121dfd6d163861538267c2dee2097a8456683fe2fc822c  ios/LinkUp/Radar/UWBSpikeSampleLog.swift
8c5c8be697656a6e3bb02a31defac0a4701eb885a31ebd18534085f2d29324d0  ios/LinkUp/Logging/EventLogger.swift
```

**The two files SPIKE-COPY-RESULTS wires into are NOT compiled here.** `ios/LinkUp/Views/UWBDebugSpikeView.swift`
(the one-tap `Field sheet` section) and the additions to `ios/LinkUp/Radar/UWBSpikeSession.swift`
(`attach(eventLogger:)`, `logSampleIfDue`) were checked with **`swiftc -parse` only** — the view was
**parse-checked, not compiled**, because SwiftUI, UIKit and NearbyInteraction do not exist on Linux. So a SwiftUI
type error in that section would surface on the first Mac/CI build, not here. What *is* proven here: the pure sheet
and the event shape/limit, the record's exact JSON, and the syntax of every touched file.

`ios/LinkUp/Radar/UWBSpikeSession.swift` was additionally **typechecked** against hand-written stubs of
`NearbyInteraction`, `UIKit` and `Combine` plus a signature-only shim for the product's `UWBDirectionMath`
(the stub is my transcription of the API surface, not the SDK). That found two real defects before review — a
main-actor `static` used as a default argument, and a missing `.unknown` case in the `didRemove` switch — both
fixed. It does **not** prove the real API matches the stub.

One feature is **not** covered by that check: the `didEnterBackground` observer (`observeBackgrounding()` +
`@objc enteredBackground`), because Linux has neither Objective-C interop nor the selector-based
`NotificationCenter` API. It is byte-for-byte the same pattern as the shipped
`NearbyInteractionPeerRanging.enteredBackground`, and it was excluded from the typecheck run (1 222 characters)
rather than rewritten to fit; the rest of the file typechecks as written.

### 5.2 Could not run here, and exactly what is missing

| Required | Status on this box | What is missing |
|---|---|---|
| `xcodebuild build-for-testing` | **NOT RUN** | This machine is Fedora Linux 45; `xcodebuild`, `xcrun` and Apple's `swiftc` do not exist. Xcode is macOS-only and cannot be installed here. |
| Device build (`-destination generic/platform=iOS`) | **NOT RUN** | Same, plus an Apple Developer **signing team + provisioning profile**, a trusted iPhone and Developer Mode. There is no keychain, no `DEVELOPMENT_TEAM`, no registered device on this host. |
| The two-phone run itself | **NOT RUN** | Needs two UWB iPhones with this Debug build installed — §3.2–§3.3 and §4. |
| `UWBDebugSpikeView.swift` **compiled** | **PARSE ONLY** (`swiftc -parse`) | SwiftUI does not exist on Linux. The one-tap `Field sheet` section is syntactically checked and nothing more; the first real compile is the Mac/CI build. |
| `uwb_sample` written on hardware | **NOT RUN** | Needs a live `NISession` between two iPhones; the record shape, the JSON and the rate limit are covered by the pure suite instead. |

Commands that produce the missing evidence on a Mac (`ios/` directory):

```bash
xcodegen generate
# build-for-testing (compiles app + both test targets; no signing needed for a simulator destination):
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp -sdk iphonesimulator \
           CODE_SIGNING_ALLOWED=NO build-for-testing
# run the whole XCTest suite on a simulator:
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
           -destination 'platform=iOS Simulator,name=iPhone 15' \
           CODE_SIGNING_ALLOWED=NO test-without-building
# device build (needs a team + a trusted iPhone + Developer Mode):
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
           -destination 'generic/platform=iOS' -configuration Debug \
           DEVELOPMENT_TEAM=<team> -allowProvisioningUpdates build
```

The push of this branch also triggers the repo's `ios` CI job (`runs-on: macos-latest`, `.github/workflows/ci.yml`),
which runs `xcodegen generate`, a simulator build and `xcodebuild … test` over `LinkUpTests` — the two new test
files run there on macOS too. That job is the first real compile of the SwiftUI + NearbyInteraction files; the
run URL is the reviewer's to read (this host has no GitHub token, so it cannot read run status).

### 5.3 What was deliberately not changed

- `NearbyInteractionPeerRanging.swift` (the product adapter) is untouched. `UWB-FINDING` §4.2 calls its
  `isAvailable` a "gate defect" because it tests only `supportsPreciseDistanceMeasurement`; it never *lies*,
  though, because `UWBDirectionMath.directionSource` emits a `NaN` bearing whenever `direction` is `nil`. The
  reporting gap is closed in the spike by `UWBSessionGate` (local **and** peer capability combined) — the shape
  §4.2 asks for; moving the product adapter onto it is a separate, reviewable change.
- `AppState.swift`, `QRPayload`, `docs/SPEC.md` §5.1 and `core/ranging/*`: untouched. No `0x08`; the spike's
  `linkup://uwb-spike` host is refused by the shipped `QRPayload` on purpose, and only the DEBUG-only
  `spikePayloadHandler` in `QRScannerView` sees it first.
- Nothing attendee-facing changed: both new screens are reachable only from **Settings ▸ Developer**.

---

## 6. Files, and the open items this rig hands back

| File | Change |
|---|---|
| `ios/LinkUp/Radar/UWBSpikeTokenCodec.swift` | new — URI + typed code, FNV-1a checksum, refusals, 420 B cap |
| `ios/LinkUp/Radar/UWBSpikeFinding.swift` | new — `UWBPeerCapabilities`, `UWBSessionGate` (local+peer gate, V14 camera decision), `UWBSpikeFinding.declare` (arrow / `look_around` / `no_data` + reason) |
| `ios/LinkUp/Radar/UWBSpikeSession.swift` | new, `#if DEBUG` — one `NISession`, V1–V12 lifecycle, background stop, sample counters, field log, fingerprint |
| `ios/LinkUp/Views/UWBDebugSpikeView.swift` | new, `#if DEBUG` — the screen in §4 |
| `ios/LinkUp/Views/QRCodeImage.swift` | new — QR renderer extracted verbatim from `QRPairingSheet` so both codes are drawn by one path |
| `ios/LinkUp/Views/MessagesView.swift` | pairing sheet now calls `QRCodeImage.make(from:context:)`; body unchanged |
| `ios/LinkUp/Views/QRScannerView.swift` | `#if DEBUG` `spikePayloadHandler` + explicit `init` (private stored properties make the memberwise one file-private); `QRScannerView()` behaviour unchanged |
| `ios/LinkUp/Views/DeveloperView.swift` | one `NavigationLink` to the spike screen |
| `ios/LinkUp/Radar/UWBSpikeResultsSheet.swift` | **SPIKE-COPY-RESULTS** new, `#if DEBUG` — the one-tap field sheet: the six §4.1 rows, the refusals (`no sample`, `nil`, `not captured`), the warnings, the paste-ready Markdown |
| `ios/LinkUp/Radar/UWBSpikeSampleLog.swift` | **SPIKE-COPY-RESULTS** new, `#if DEBUG` — `uwb_sample`'s name + detail keys + centimetre conversion, and `UWBSpikeSampleRateLimit` (first sample, 1/s, every flip) |
| `ios/LinkUp/Logging/EventLogger.swift` | **SPIKE-COPY-RESULTS** additive: `#if DEBUG case uwbSample = "uwb_sample"` + `#if DEBUG logUWBSample(distanceB:hasDirection:ageMs:nowMs:)`; no existing case, record or helper changed |
| `ios/LinkUp/Radar/UWBSpikeSession.swift` | **SPIKE-COPY-RESULTS** additive instrumentation: `attach(eventLogger:)`, the `sampleLog` limiter (reset in `start()`), one `logSampleIfDue(sample)` call inside `record(sample:)`. Ranging, token and phase paths unchanged |
| `ios/LinkUp/Views/UWBDebugSpikeView.swift` | **SPIKE-COPY-RESULTS** — `Field sheet` section (`uwbSpike.recordMark` / `copySheet` / `clearSheet` / `sheetPreview`), the sheet preview, and the logger hand-off in `onAppear`. Parse-checked, not compiled (§5.1) |
| `ios/LinkUpTests/UWBSpikeCodecTests.swift` | new — 13 cases |
| `ios/LinkUpTests/UWBSpikeGateTests.swift` | new — 15 cases, including the Android MUST-NOT guard |
| `ios/LinkUpTests/UWBSpikeResultsTests.swift` | **SPIKE-COPY-RESULTS** new — 23 cases: marks, one tap per mark, repeats, the six columns, `no sample`/`nil`, the stale-bearing case, table escaping, warnings, no token in the sheet |
| `ios/LinkUpTests/UWBSpikeSampleLogTests.swift` | **SPIKE-COPY-RESULTS** new — 14 cases: the event name, the exact detail key set, the JSON line (no coordinate/token/peer), the sentinel, the 5 s and 10-minute bounds, flips, reset, backwards clock |
| `tools/ios/uwb_spike_pure_tests.sh` | new — runs the 65 cases with no Xcode (copies the four pure sources plus `EventLogger.swift`, one disclosed stub file) |
| `docs/ops/IOS-UWB-SPIKE.md` | this file |

Open items to the lead, in priority order:

1. **The decisive number** — `Samples with a direction` with camera assistance **off**, per phone, per mark.
   If it stays 0 on both phones, `UWB-FINDING` §2.1 row 1 is distance-only in practice and the iPhone arrow
   needs either the camera (ruled out for v1) or a walk solve (Android-only today).
2. **Archived token bytes.** If any real token exceeds 420 B, the parked `RANGE` cap binds and §3.1 changes
   before any approval. The screen answers this in one line, and it does not stop the exchange either way.
3. **The 5 s hold vs the field kit's "2–3 s".** This rig holds a measured bearing for 5 s, because that is
   FIND-COMPASS `arrowExitSec` — frozen, and the product's contract. `docs/ops/UWB-FIELD-TEST.md` §1.3 step 8
   asks for the arrow to go "within ~2–3 s" of an obstruction. Both can be true at once here only because the
   screen also prints `Age`: **record the measured time from obstruction to `direction unknown`** and treat the
   difference as a FIND-COMPASS change (product) rather than a spike change. If the lead wants 2 s in the spike
   for the field check, it is a one-line change to `directionHoldSec` plus two test values.
4. **`RANGE 0x08` is still the lead's yes/no** (`UWB-FINDING` §3.3). This branch does not answer it and does not
   implement it; it makes the *pair* measurable so that answer can be made on evidence.
5. **`uwb_sample` is spike-only, by design.** The product `RadarUWBCoordinator` path still logs nothing, so a normal
   attendee session will keep showing `radar_plot` without UWB detail. Moving the event to the product path is a
   non-spike change (and would have to lose its `#if DEBUG`), and it should wait for `UWB-FINDING` §2.1 row 1.
6. **The event is attached only while the spike screen is open.** If the lead wants a run logged while the tester
   watches the Radar tab instead, the session needs to outlive the screen — say the word and it is a two-line change
   in `DeveloperView`/`AppState`.

## 7. UWB-FIND-TOKEN — the token over the BLE link, and an arrow from the OS's own direction (DEBUG only)

**Task** `9f2d80e4` (human lead, 2026-12-13): *"make iPhone-to-iPhone UWB ranging actually produce a direction
inside Find"*, DEBUG-gated, no change to the shipped release path. This section is the two-phone procedure, the
carrier format, and exactly what was verified here versus what needs a Mac and two phones.

### 7.1 What already existed, and what was missing

Nothing in this repository could ever start a Nearby Interaction session from Find, and the reason was one line:

| Piece | Before this task | After |
|---|---|---|
| `RadarUWBCoordinator` (RADAR-2) | Existed: flag gate, consent, `start`/`startFind`, fresh-observation expiry, `UWB > GPS > RSSI` precedence, `uwbSources` | unchanged behaviour, plus `bearingFix(for:)` / `bearingSigmaDegrees(for:)` |
| `PrecisionRanging` | Existed: `negotiating → waiting → precision`, generation counter, 15 s reply check, freshness window | single addition: `PrecisionObservation.bearingSigmaDeg` and a `#if DEBUG` `onLocalToken` seam |
| `AuthenticatedRangingExchange` | Protocol existed, **no implementation anywhere** | `UWBRangeTokenExchange` (`#if DEBUG`) |
| `AppState` | `RadarUWBCoordinator(…, exchange: nil, …)` — `startFind()` called `ranging.start`, which hit `guard … let exchange` and returned silently. `relay_stats.find_uwb_used` therefore stayed 0 | a DEBUG build with `linkup.uwbRangeTokenExchange.v1` constructs the coordinator with a real exchange; every other build keeps `exchange: nil` |
| `RANGE 0x08` frame | **Did not exist in code.** `FrameType` has exactly `0x01…0x07`; `0x08` is "Other → drop" in `docs/SPEC.md` §5.1. Appendix R / `UWB-FINDING` §3.2 describe it as a **draft**, and §3.3 is an unanswered yes/no | a `0x08` carrier that is **not** a `LinkUpFrame` and exists only inside `#if DEBUG`: it rides the existing GATT `INBOX` write path and its `ChunkEncoder`/`ChunkReassembler`, never `RelayEngine` |
| Token handoff | Out of band, by hand: QR or a typed code between two humans (`UWBSpikeSession`, §2 above) | in band over the BLE link already between the two paired phones, DEBUG only. The QR/typed-code rig is untouched and still the fallback if the carrier misbehaves |
| Find arrow | `Radar6`/`FindCompass` already consumed `.uwb` sources and the #9044 ≤25° wedge — but a UWB plot used `haloM: 0`, i.e. an infinitely thin wedge | UWB carries an honest `±σ` derived from the NI vector, so the same ≤25° rule now gates a UWB arrow |

Nothing was deleted, and no shipped wire type, key, frame layout or `SPEC.md` §5.1 row changed: the lead's
`RANGE` decision (§3.3 of `UWB-FINDING`) is still open, and this work does not answer it.

### 7.2 The carrier, and why it is not a frame

24-byte header + payload, big-endian:

| offset | size | field |
|---|---|---|
| 0 | 1 | `0x08` — the parked RANGE byte (unknown → drop in every shipped build) |
| 1 | 1 | version `0x01` |
| 2 | 1 | kind: `0x01` request · `0x02` response |
| 3 | 1 | flags, MUST be `0x00` |
| 4 | 16 | nonce: **the request's `UUID`, byte for byte**, echoed by the responder |
| 20 | 1 | chunk index |
| 21 | 1 | chunk count |
| 22 | 2 | total token bytes |
| 24 | n | that chunk of the archived `NIDiscoveryToken` |

* A **420 B** token (the parked cap) is `444 B` with the header: one carrier, one chunk group, no extra round trip.
* A larger token is chunked at 488 B of payload per carrier; `LinkUpBLEManager`'s existing chunker then fragments
  each carrier for the negotiated MTU, and the reassembler's 512 B frame cap holds. Tokens above 4 KiB are refused.
* The token is the only payload: no distance, no bearing, no position, no `src_id` beyond the link that carried it
  (`UWB-FINDING` §3.4). It is never stored, never relayed, never re-addressed, and never logged — the debug line
  carries byte counts and refusal names only.
* No AEAD. That is the honest state of a DEBUG carrier: its authentication is the paired BLE link plus the human
  who pressed *Find* on both phones — exactly the trust model the QR handoff already had. `UWB-FINDING` §3.2's
  `K_rng` construction stays unimplemented and belongs to the release decision.

### 7.3 The two-phone start procedure

Both phones need: a **DEBUG** build (Xcode Run, not a Release archive), Bluetooth on, pairing done, both in the
same room, and the flag below. Order matters in exactly one place (step 4).

1. On **both** phones, pass the launch argument (Xcode ▸ Scheme ▸ Arguments, or `-linkup.uwbRangeTokenExchange.v1 YES`):
   `-linkup.uwbRangeTokenExchange.v1 YES`.
   It is checked in `AppState` when the coordinator is constructed, so a change needs a relaunch.
2. Phone A: Radar → tap the paired friend → **Find**. Phone B: the same friend, same way. Find is what starts NI;
   the `linkup.radar2Uwb.v1` radar toggle is *not* required for Find.
3. Watch `relay_stats` (`find_uwb_used`) or the `uwbPreciseFriendId` badge: it must go non-zero on **both** phones.
   `find_uwb_used` staying 0 means the exchange refused — read `uwbTokenExchangeLog` on the friend's Find screen
   (`range carrier refused: <reason>`), see §7.4.
4. **Do not** leave Find on one phone and expect the other to range: an NI session needs both sides. The responder
   answers with **its own live token**, and a phone that is not in Find has none — that is a `timedOut` on the
   asking side by design, not a bug.
5. Walk the tape marks exactly as §4.1 and §5.1 describe; the arrow appears only when the OS measured a direction
   *and* the ±σ wedge is ≤25°.
6. Expect `range_token_request_sent`, `range_token_response_sent`, `range_token_response_accepted` lines in the BLE
   log on each phone, in that order or the deferred one (`range_token_request_deferred` then an answer).

### 7.4 Refusals — every one of them ends without a session

| Refusal | When | What the operator sees |
|---|---|---|
| `noToken` | this phone has no token to send | `find_uwb_used` stays 0 |
| `unpairedPeer` | the friend is not paired | nothing starts |
| `wrongPeer` | a carrier arrived from, or named, a phone the transport could **name** and that is not the requested friend | `range carrier refused: wrongPeer` |
| `unknownPeer` | the transport could not name the link that delivered the carrier at all (`IDENTITY` not read yet / central id not bound). UWB-RANGE-STALE-TOKEN split this out of `wrongPeer`, which is what the field log's `wrongPeer (peer unknown)` was: not "the wrong phone", but "we do not know who this is" | `range carrier refused: unknownPeer` |
| `staleToken` | a response arrived after the window or named a dead nonce; **or** a request we could not answer while it was current (our token appeared after its `requestWindowSec`, or the token we hold was minted for another friend / is older than `localTokenMaxAgeSec`). UWB-RANGE-STALE-TOKEN: this is the word for "asked, nobody answered in time", so it is never reported as `wrongPeer` | `range carrier refused: staleToken` |
| `replayedNonce` | the same nonce arrived twice with different bytes | `range carrier refused: replayedNonce` |
| `selfToken` | the peer echoed this phone's own token (NI cannot range against itself) | `range carrier refused: selfToken` |
| `malformed` | a header that does not decode (version, kind, flags, length, chunk set) | `range carrier refused: malformed` |
| `noLocalTokenYet` | a request arrived before this phone minted its token — deferred, answered **with the token that is current when it appears**, and refused `staleToken` if that never happens inside `requestWindowSec` (10 s). Never dropped silently | `range request deferred` then `range_token_response_sent`, or `range_token_refused reason=stale_token` |
| `timedOut` | no answer inside `responseWindowSec` (8 s) | `find_uwb_used` stays 0 |
| `noTransport` | the radio is not running, so a carrier cannot be queued | `find_uwb_used` stays 0 |

### 7.5 The arrow: `±σ` from the vector, and the ≤25° rule

NI reports a distance and a direction, never an angular error. `UWBBearingSigma` derives the sigma from the
vector itself: the azimuth is computed through an *assumed* 45° phone pitch (`UWBDirectionMath`), so the sigma is
how far that azimuth moves when the assumption is off by ±10° —

    σ = max |atan2(x, cos(p±δ)·y − sin(p±δ)·z) − atan2(x, cos p·y − sin p·z)|,  δ = 10°

* peer level with the phone → σ ≈ 3° (the documented floor: NI's resolution is finite), the wedge is narrow, the
  arrow is allowed after `arrowEnterTicks = 2`;
* peer almost overhead → the horizontal projection collapses inside the band, σ = 90°, the wedge is wider than
  `FindCompass.maxWedgeDeg = 25` and Find says *Look around* — a phone cannot say which way is "that way" about
  something above your head;
* `haloM = d · tan σ`, so `FindCompass.wedgeDeg` reads back exactly the sigma, and the #9044 distance copy bands on
  the honest upper bound instead of a bare "4 m".

Find takes the UWB fix **only** when the fix belongs to the friend Find is open for *and* that friend is this
phone's live NI peer (`UWBFindFeed.admits`). Otherwise the existing GPS → fused → BLE-RSSI ladder is untouched.

### 7.6 Verification: what ran here, and what cannot

Ran in this worktree, on Linux, with Swift 6.3.2 (`tools/ios/uwb_spike_pure_tests.sh`, extended, now 100 cases):

* carrier round trip (1 B, 120 B, 420 B at the parked cap, 700 B and 1000 B chunked, out-of-order reassembly);
* nine malformed-header and chunk-set refusals, plus `badNonce`/`emptyToken`/`notACarrier`;
* every refusal path above (`noToken`, `unpairedPeer`, `wrongPeer`, `staleToken`, `replayedNonce`, `selfToken`,
  `noLocalTokenYet` + `timedOut`, `noTransport`), each one asserted to end **without** a reply;
* two phones exchanging **both** tokens over the carrier path, and the real `PrecisionRanging` reaching `.precision`
  with a fake NI adapter — versus staying `.bluetooth` with `exchange: nil` (the field bug, reproduced in a test);
* UWB-RANGE-STALE-TOKEN: the mint-then-answer race answered with the freshly announced token, a deferred request
  that loses the 10 s window refused as `staleToken` (not `noLocalTokenYet`, not `wrongPeer`), a request answered
  only with another friend's token or with an expired one refused as `staleToken`, an unattributable link refused as
  `unknownPeer`, and the `defer N`/`stale N` segments on the DEBUG Find path line;
* the ≤25° wedge rule through the real `FindCompass.step`: 40° → *Look around* with no `arrowDeg`, 6° → arrow after
  two ticks, distance-only (`NaN` bearing) → never an arrow;
* a grep-based guard (`testReleaseSourcesCarryNoTokenPath`) that every carrier/exchange symbol in
  `ios/LinkUp/**/*.swift` sits inside `#if DEBUG`, plus `testShippedFrameTypeListHasNoRangeCarrier`
  (`FrameCodec.swift` has no `0x08` and no `case range`);
* `swiftc -parse` on every touched file, and `python3 tools/release_leak_sweep.py` → 11 PASS / 0 FAIL / 1 SKIP.

**Could not run here — needs a Mac and two phones:**

| Item | Why | What would settle it |
|---|---|---|
| `xcodebuild build-for-testing` / the XCTest suite under Xcode | no Apple SDK on Linux | `xcodebuild test -scheme LinkUp -destination 'platform=iOS Simulator,name=iPhone 15'` |
| `CBPeripheralManager`/`CBCentralManager` carrier send + reassembly | CoreBluetooth | install on two iPhones, §7.3 steps 1–6 |
| a real `NISession` and a real `NIDiscoveryToken` (**archived size**, direction, `didInvalidateWith`) | NearbyInteraction | the measurement pass |
| whether `find_uwb_used` actually increments in Find | needs the above | read `relay_stats` on both phones after step 3 |
| whether the 3–8 s window is long enough on a cold radio | needs the above | a timed two-phone run; adjust `responseWindowSec` if a first attempt times out |

Two things in this section are decisions, not measurements: **σ's ±10° pitch band and the 3°/90° clamps** are a
documented model (not calibrated on a device), and **the 8 s response window** is a guess that a cold BLE connect
may invalidate. Both are single constants (`UWBBearingSigma.pitchSigmaRadians`, `responseWindowSec`) with tests
pinned around them, so a field run can move them without touching anything else.

---

### 7.7 Pulling the log and reading it in one command (LINKUP-EVENT-TRIAGE)

**The problem this closes.** Every run before this one ended the same way: the trace was pulled, then interpreted by
hand with `grep`s, and the conclusions lived in a chat message instead of in a file. Nothing turned a pulled
`linkup-events.jsonl` into a decision. Two tools now do, and they are the only ones you need.

#### The one command (Mac, phones plugged in)

```bash
xcrun devicectl list devices                     # get a UDID (or use the device name)
tools/ios/pull_and_triage.sh <udid> [<udid> ...] # pull + triage, one step
```

Options: `--build <sha>` (label the run — LOG-v1 has no build field, see below), `--out <dir>` (default
`./uwb-logs`), `--bundle <id>` (default `org.linkup.app`).

What it does per device: `xcrun devicectl device copy from --device <udid> --domain-type appDataContainer
--domain-identifier org.linkup.app --source Documents/linkup-events.jsonl --destination <udid>-<UTC stamp>.jsonl`.
Each pull is its own file, so two runs never overwrite each other, and the triage then reads **all** the pulled files
together, which is what makes the cross-phone section (§ below) possible.

It fails loudly, never quietly: no `xcrun`, no `devicectl`, no device matching the UDID, a copy that produced an
empty file, or a triage that found no pairing trace at all, each stops the command with a message saying what to do.
A "success" that pulled nothing is the exact failure this script exists to prevent.

#### No Mac: export by hand, then triage

Settings ▸ Developer ▸ Gate 2 Event Log (LOG-v1) ▸ **Export log (.jsonl)**, then

```bash
node tools/ios/triage_events.mjs <file.jsonl> [<file.jsonl> ...]
```

Node only, no dependencies, runs on Linux. Same output; only the pull is missing.

#### What the output is, and what every line means

| Line | Meaning |
|---|---|
| `build not recorded — LOG-v1 has no build field` | honest gap, not a bug: pass `--build <sha>` to label the file. The device id, the first/last `ts_ms` and the launch count (`uwb_caps` is written once per launch) *are* in the file. |
| `gatt N connect, M disconnect, K of them stale_bond` | the link layer. **Any** `stale_bond` means the OS Bluetooth bond is dead (`CBError 14`) and the phone cannot connect to that peer until someone does Settings ▸ Bluetooth ▸ Forget Device. |
| `attempt 1 peer=… started=… msg=…` then the timeline | one pairing attempt, reconstructed chronologically from `rx_frame FRIEND_REQ`, `pairing_prompt`, `pairing_ack_queued`, `pairing_ack_tx_path`, `tx_frame FRIEND_ACK`, `FRIEND_CONFIRM`, the `gatt_*` events, and the DEBUG `LINKUP-ACK` stage lines when the input holds them. Offsets are relative to the first row of the attempt. |
| `FAILED STAGE: <label>` | the one line to act on. Labels below. |
| `find_sessions N find_uwb_used M` | `M` counts Find sessions in which the Nearby Interaction session actually started. `N > 0` with `M = 0` means Find never ranged — the fault is **upstream of the radio** (gate, token exchange, or permission), so nothing about the UWB hardware can be concluded from that run. |
| `velocity_sample N by source:` | Motion & Fitness is working when this is non-zero while Find was open (`stationary` / `pdr` buckets). |
| `find_gate N, refusals: <name>=<count>` | which condition refused the NI start, with the age of each. `no_peer_token` = the peer's token never arrived; `flag_off` = the DEBUG bundle is not on. |
| `uwb_exchange N: req ans ok defer stale unknownPeer wrongPeer` | the RANGE (0x08) token exchange, counted by line class. `req` without `ans` = we asked, nobody answered; `defer` = the peer's request arrived before we had a token; `unknownPeer` = the link could not be named (IDENTITY not read yet) — **not** the same as `wrongPeer`. |
| `uwb_sample N` / `distance min p50 p90 max` / `direction x/y has_direction=true` | the spike's measured distances. `direction 0/N` is the expected iPhone 15 Pro result: Find derives its own bearing from motion + compass, and the plan copy says so. |
| `PERMISSIONS` | **inferred**, because LOG-v1 has no permission event. `ALLOWED (inferred)` = the run behaved as if granted; `NOT EVIDENCED` = no evidence either way; notifications are never observable here. |
| `PAIR TRACE` (2+ files) | the only section that can say an ACK was **written but never arrived**: it compares the responder's `tx_frame FRIEND_ACK` with the initiator's `rx_frame` for the same `msg_id`. |
| `VERDICT` | two blocks, in plain sentences: what the run proves (with the numbers above) and what it cannot. |

`FAILED STAGE` labels and the action each one implies:

| Label | What happened | What to do |
|---|---|---|
| `stale_bond+no-identified-link` | a stale OS bond killed the link **and** the ACK was queued with `had_identified_link=false`, so nothing could carry it | Settings ▸ Bluetooth ▸ Forget Device on the **initiator's** side, re-pair, run again. This is the 08:09 run. |
| `no-identified-link` | same, without a stale bond in the window: IDENTITY had not been read yet | re-run; if it repeats, the ACK path needs a pull-based route (see `docs/notes/asymmetric-messaging-rca.md` RC-3) |
| `ack-not-written` | a link existed (`had_identified_link=true`) and the ACK still never reached the transport | capture the DEBUG console (`LINKUP-ACK`) for that attempt and read which stage is missing |
| `ack-sent-unconfirmed` | the ACK left this phone | pull the **other** phone's file and read `PAIR TRACE`; this file cannot answer it |
| `ack-received-not-matched (<reason>)` | an ACK came back and did not become six digits | the reason names it (`unknown_req`, `bad_ack_proof`, `expired`, …) |
| `req-not-ack-queued (<reason>)` | the request arrived, no ACK was built | the drop reason is the story |
| `no-pairing-traffic` | nothing pairing-shaped in the file | a failed pull, or a run that never reached pairing. The tool **exits 3**, so CI and scripts cannot read it as success. |
| `ok` | `FRIEND_CONFIRM` seen on this phone | nothing |

Exit codes: `0` every file has a pairing trace, `3` at least one file has none (loud, on stderr), `1` usage or IO
error, `2` (from `pull_and_triage.sh`) no Xcode tooling.

#### The DEBUG `LINKUP-ACK` stages are not in the jsonl

`AppState.ackStageLog` prints (`ack_built` / `ack_queued` / `ack_written` / `ack_received` / `ack_matched` /
`ack_dropped reason=…`) to the **console**, not to `linkup-events.jsonl`; the durable twin in the file is
`pairing_ack_queued` (with `had_identified_link`, `transport_running`, `background_scan`, `free_slots`) and
`pairing_ack_tx_path` (with `path`). The triage reads both: pass a `xcrun devicectl device console` capture to the
same command and those stage lines join the same timeline. **This is the one instrumentation gap left** — folding the
six stages into a LOG-v1 event would remove the need for a console capture, and it is a `#if DEBUG` change with no
wire impact.

#### Verified here, and not

Ran on Linux (no Xcode, no device): `node --test tools/ios/event_triage.test.mjs` → **21/21**, covering the 08:09
stale-bond run (`stale_bond+no-identified-link`, plus the `+38s` recovery connect), a healthy pair (`ok` on both
phones, `ARRIVED` in `PAIR TRACE`), a run with zero pairing events (exit 3), a raw console capture, and
`pull_and_triage.sh` end to end with a fake `xcrun` (including "no device with that UDID" and "the copy was empty").
Also green: `node --test core/vectors.test.mjs` (the CI meta-gate that every test file on disk is named by a step).

**Not verified here — needs a Mac and one phone:** the real `devicectl device copy from` invocation (the flag set is
the one `devicectl` documents; if a future Xcode changes it, the script prints
`xcrun devicectl device copy from --help` in its failure message rather than guessing), and the USB/trust handshake
that precedes it. No part of the triage depends on the Mac: it reads a file.
