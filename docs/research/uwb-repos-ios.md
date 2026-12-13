# UWB-REPOS-IOS — the five UWB sources we were told to copy from, read as code

**Task `d3f9f87c`.** R&D branch `docs/uwb-repos-ios`, off `origin/main` @ `bc763f3`. **Docs only.** No app code, no
merge, nothing ported. Every claim below cites a file and a line in a pinned checkout; anything I could not read is
listed in §9 instead of being described from memory.

**Question it answers.** For each of the five sources: what is the licence, when did it last change, what does the
code *actually* do, what is the exact pattern for the four things we need (token exchange, session lifecycle,
capability gating, presentation) — and **does any of them range an iPhone against an Android phone at all?**

## 0. Verdict table — read this and stop

| # | Source | Licence | Last commit | iPhone↔Android ranging? | What it actually demonstrates |
|---|---|---|---|---|---|
| 1 | Apple *Finding devices with precision* | MIT text, `© 2024 Apple Inc.` | `5b06896` 2024-11-12 | **NO** (one Apple-only transport, `nisample` MPC service) | Camera-assistance-first peer ranging: `distance` + `horizontalAngle` + ARKit `worldTransform`, EDM gating, full NI lifecycle. **Never reads `NINearbyObject.direction`.** |
| 2 | `fitomad/NearbyInteraction-Guide` | **none** (no licence file) | `c311201` 2020-06-26 | **NO** (MultipeerConnectivity only) | The smallest working NI peer loop; direction reduced to a ±90° left/right flip; a distance→warmth colour band. |
| 3 | `pressanykeyplease/NearbyInteraction-Sandbox` | MIT `© 2022 Eduard` | `cf8cb63` 2022-10-02 | **NO** (MPC, plus an HTTP relay whose host is the literal `"https://test"`) | Two transport *shapes* for a token: MPC and an upload/download server. Distance only, no direction, no lifecycle handling. |
| 4 | `dustedrob/multi-platform-uwb` | **none** (README:486 says MIT; no licence file) | `d152f0a` 2026-11-27 | **NO — and this is the decisive one.** Cross-platform *discovery and config exchange work*; ranging **cannot start**. | A KMP library: iOS uses `NINearbyPeerConfiguration`/`NINearbyAccessoryConfiguration`; Android uses `androidx.core.uwb` FiRa. Author states the goal as "Android↔Android and iPhone↔iPhone". |
| 5 | `sasodoma/uwb-ranging` | **none** (and it vendors Qorvo SDK firmware) | `aad72a0` 2025-05-28 | **NO** (no iOS code exists; the peer is a DWM3001CDK on USB) | A FiRa phone↔tag lab rig: Android controller/controlee vs a Qorvo dev board, OOB exchanged **by a human typing MAC addresses**. |

**Net:** five sources, five times the same answer. There is **no iPhone↔Android UWB-ranging implementation to copy**,
because there is no iPhone↔Android UWB ranging. What `dustedrob` adds is worse than a "no" — it is a repo that
*looks* like a yes (one library, one API, one BLE service, both platforms) and is still a no, with the failure
visible in three lines of code (§4.2).

**Reproduce** (all five read from disk, nothing from memory):

```bash
export TMPDIR=$HOME/.cache/tmp
mkdir -p ~/.cache/uwbrepos && cd ~/.cache/uwbrepos
git clone --depth 50 https://github.com/fitomad/NearbyInteraction-Guide.git
git clone --depth 50 https://github.com/pressanykeyplease/NearbyInteraction-Sandbox.git
git clone --depth 50 https://github.com/dustedrob/multi-platform-uwb.git
git clone --depth 50 https://github.com/sasodoma/uwb-ranging.git
# Apple sample: the canonical sample has no GitHub repo. It is a zip on the docs CDN and it
# carries its own .git, so the commit below is Apple's own history, not a mirror's.
curl -sSL -o fdp.zip \
  https://docs-assets.developer.apple.com/published/07951274a4f9/FindingDevicesWithPrecision.zip
unzip -q fdp.zip -d applesample && git -C applesample log -1   # -> 5b06896, 2024-11-12
```

Note on reading the Apple sample: the product page is
`developer.apple.com/documentation/nearbyinteraction/finding-devices-with-precision`; the zip URL comes from that
page's `sampleCodeDownload` field in the docs JSON (`/tutorials/data/documentation/nearbyinteraction/
finding-devices-with-precision.json`). The sample is the **2024 revision** (it now targets "two iPhone 15 devices or
later", README.md:12), not the 2020 WWDC version our existing docs assume.

Citation form below: `repo@sha:path:line`, paths relative to that repo's root.

---

## 1. Apple — *Finding devices with precision* (`applesample@5b06896`)

### 1.1 Licence and provenance

- `LICENSE.txt:1-8` — the ordinary MIT text, `Copyright © 2024 Apple Inc.` Redistribution with the notice is
  permitted; **what is not permitted is implied**: this is sample code, and the README's note that it "doesn't
  support Simulator" (README.md:32) is a factual limit, not a licence term.
- Last commit `5b068966fe92e5762724fd56983339aba370547da`, 2024-11-12, *"Add local-network usage description
  Info.plist key."* The revision history is three commits: `4986f46` (2023-11-08, first publication), `374dd3b`
  (2024-08-22, "Resubmission."), `5b06896`.

### 1.2 What it ACTUALLY demonstrates

It demonstrates **camera-assisted** ranging, and it does so to the exclusion of the non-camera direction API:

- `NIJetpack/Views/NIContentView.swift:20` — the whole UI is gated on
  `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement`.
- `NIJetpack/Views/NIContentView.swift:31` — a second, EDM-only path on
  `#available(iOS 17.0, *)` **and** `supportsExtendedDistanceMeasurement`.
- `NIJetpack/NISessionManager.swift:187` — `config.isCameraAssistanceEnabled = true`, **unconditionally**. Not
  "if the hardware lacks direction", not "if the user allows it". Always.
- `NIJetpack/NISessionManager.swift:225-231` — the only geometry it ever computes is from `object.distance`,
  `object.horizontalAngle` and `session.worldTransform(for:)`.

**Therefore: it never reads `NINearbyObject.direction`, and never reads `verticalDirectionEstimate`.** A grep over
`NIJetpack/` for `.direction` returns only two comment lines (`NICameraAssistanceView.swift:266`,
`NICoachingOverlay.swift:113`). This is the single most consequential correction to any assumption that "the Apple
sample shows you how to read the direction vector" — it does not. It cannot: `horizontalAngle` is a
camera-assistance field, and this sample always has camera assistance on.

Corollary worth stating plainly, because it changes how we read Appendix R §R.6: the canonical Apple sample is
**not** an example of a distance-only session. It is an example of *paying for direction with the camera*, which is
exactly the option Appendix R Q2 recommends against for v1.

### 1.3 (a) `NIDiscoveryToken` exchange — MultipeerConnectivity, two-sided

- **Who sends and over what.** Both sides. Transport is `MultipeerConnectivity` over the local network (Bonjour):
  `NIJetpack/NISessionManager.swift:102` creates `MPCSession(localID:service:"nisample", serviceIdentity:, maxPeers: 1)`;
  `MPCSession.swift:42` browses `serviceType: serviceString`, `MPCSession.swift:39-41` advertises with a discovery
  info key `"identity"` whose *value* must match before an invitation is sent (`MPCSession.swift:171-175`).
- **Encoding — the canonical line.** `NIJetpack/NISessionManager.swift:168`:
  `NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)`.
- **Decoding — the canonical line.** `NIJetpack/NISessionManager.swift:159`:
  `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data)`. Note `unarchivedObject(ofClass:)`,
  the single-class form, not `unarchivedObject(ofClasses:)`.
- **Send.** `NIJetpack/NISessionManager.swift:171` → `MPCSession.swift:76-78` (`sendDataToAllPeers`, `.reliable`).
- **When.** On peer connect, once: `NIJetpack/NISessionManager.swift:133-149` — guard `sharedTokenWithPeer`, then
  `shareMyDiscoveryToken`. Both peers do this independently (the flag is reset in `startup()`, `:77`, and in
  `disconnectedFromPeer`, `:154`).
- **Then the transport is thrown away.** `NIJetpack/NISessionManager.swift:281-283` — the moment ranging data
  arrives, `tearDownMpc()` runs. **The token channel is used for the token and nothing else.** That is a design
  statement: a separate channel for the token is expected, not a persistent one.
- **No authentication of the token at all.** `peerDidShareDiscoveryToken` checks only that the token came from the
  peer we think we are connected to (`:176-179`); nothing binds the blob to a cryptographic identity. The blob is
  trusted because the *transport* was trusted (`MCSession(encryptionPreference: .required)`,
  `MPCSession.swift:37`).

### 1.4 (b) Session lifecycle

| Event | What the sample does | Cite |
|---|---|---|
| create | `NISession()`, `delegateQueue = sessionQueue` (a private serial queue), `delegate = self`, reset `sharedTokenWithPeer`, restart MPC | `NISessionManager.swift:70-81` |
| run | `session?.run(config)` on that same serial queue | `:185-215` |
| peer updates | filter `nearbyObjects` by `obj.discoveryToken == peerToken`; on first update tear down MPC | `:262-288` |
| **suspended** | **empty body.** Apple's own sample does nothing on suspension | `:305-306` |
| suspension ended | re-run `session.configuration` if present, else full `startup()` | `:308-317` |
| peer removed | `startup()` — for **any** `RemovalReason` (no distinction between timeout and peer-ended) | `:319-322` |
| invalidated | swallow `NIError.userDidNotAllow`, `.invalidARConfiguration`, `.incompatiblePeerDevice`, `.activeSessionsLimitExceeded`, `.activeExtendedDistanceSessionsLimitExceeded`; otherwise `startup()` | `:324-351` |
| teardown | `arSession?.pause()`, `mpc?.invalidate()`, `session?.invalidate()`, `session = nil` | `:53-61`, `deinit` at `:48-51` |
| ARKit | `sessionShouldAttemptRelocalization` returns `false`, required by `setARSession` | `:354-356` |

Two things here our own adapter does differently and should keep doing differently:

- **`session.configuration` is a real property you can re-run.** Apple re-runs the *stored configuration* on
  suspension end (`:311-312`). Our `NearbyInteractionPeerRanging.swift` rebuilds `NINearbyPeerConfiguration` from a
  stored `NIDiscoveryToken` (`:41` `target`, `:43`). Equivalent, because a peer config holds nothing but the token —
  but Apple's is one line and cannot drift.
- **The sample distinguishes invalidate reasons; ours distinguishes only `userDidNotAllow`**
  (`NearbyInteractionPeerRanging.swift:98`). The repo's list is the defensible one: retrying an
  `.activeSessionsLimitExceeded` or `.incompatiblePeerDevice` session is a guaranteed loop.

### 1.5 (c) Capability gating

Three gates, one of them on the **peer**:

- `NISession.deviceCapabilities.supportsPreciseDistanceMeasurement` — local, gates the entire screen
  (`NIContentView.swift:20`).
- `NISession.deviceCapabilities.supportsExtendedDistanceMeasurement` — local, iOS 17+, gates EDM
  (`NIContentView.swift:31`, `NISessionManager.swift:193`).
- **`token.deviceCapabilities.supportsExtendedDistanceMeasurement`** — **the peer's capabilities, read off the
  token** (`NISessionManager.swift:198-201`). If either end cannot do EDM, the session is refused rather than run
  degraded. This is the pattern worth stealing: *you can ask the peer what it can do, and you should.*

**`supportsDirectionMeasurement` appears nowhere in the sample.** Neither does `supportsCameraAssistance`. The
absence is the design: because `isCameraAssistanceEnabled = true` unconditionally, the sample never has to ask.

### 1.6 (d) How distance and direction are presented

- **Distance:** `String(format: "Distance %.2f m", distance)` — `NICoachingOverlay.swift:77-79`. Two decimals, always
  a number, no band, no `~`, no "close by". **This conflicts with FIND-COMPASS F3** (`~8 m` / `close by` /
  `Nearby, no direction (~25 m)`), which exists precisely because a two-decimal metre figure off a non-UWB source is
  a lie. Apple can print `1.23 m` because it is printing a UWB measurement and nothing else.
- **Direction:** a single SF Symbol rotated by `horizontalAngle`.
  - `NICoachingOverlay.swift:99` — non-visitor path: `.rotationEffect(.init(radians: Double(horizontalAngle ?? 0)))`
    on `arrow.up.circle` (`:124`).
  - `NICoachingOverlay.swift:90` + `:135-139` — visitor path: `imageAngle(orientationRadians:)` =
    `horizontalAngle + (-90°)`, applied to `wave.3.right` (`:127`). **The −90° is a glyph correction**
    (`wave.3.right` is drawn pointing right; `arrow.up.circle` is drawn pointing up), *not* an angle-convention
    correction. Read the two branches together and the convention is consistent: **`horizontalAngle == 0` means the
    peer is straight ahead.** This agrees with `dustedrob`'s closed form (§4.7) and is the frame our compass arrow
    must use.
- **Guidance is a three-state string machine, not a UI state machine** — `NICoachingOverlay.swift:43-51`:
  no distance ⇒ "Finding next exhibit…" / "Finding other visitors…"; distance but **no** `horizontalAngle` ⇒
  "Move side to side." / "Move to another location."; both ⇒ "Go to the Exhibit." / "Meet another visitor."
  Plus `displayImageName()` (`:114-132`) picking `sparkle.magnifyingglass` / `move.3d` / `arrow.up.circle` /
  `wave.3.right`. **This is structurally the same shape as FIND-COMPASS's `arrow` / `look_around` / `no_data`,
  including the middle "we have a distance and no bearing, tell the user to move" state.** Independent
  confirmation that the three-mode shape is right; the vocabulary is theirs, the rule is ours.
- **Distance as a proximity cue:** `NICoachingOverlay.swift:72-74` scales the glyph linearly from
  `distance.scale(minRange: 0.15, maxRange: 1.0, minDomain: 0.5, maxDomain: 2.0)` (`MathUtilities.swift:8-11`), and
  **halves it when `horizontalAngle == nil`**. That is FIND-WARMTH's warmer/colder done as icon size.
- Convergence gating: `NISessionManager.swift:230-236` requires `context.status == .converged` before it will trust
  `worldTransform`; otherwise it sets `showUpDownText` ("Move your phone up and down…", `NICoachingOverlay.swift:17-19`).

### 1.7 Does it range iPhone↔Android?

**No.** There is no code path that could. The token is `NIDiscoveryToken` (`NISessionManager.swift:159`, `:186`), the
configuration is `NINearbyPeerConfiguration` (`:186`), and the only transport is MultipeerConnectivity
(`:102`, `MPCSession.swift:15-50`) — an Apple framework with no non-Apple implementation. There is no HTTP, no BLE,
no raw socket anywhere in `NIJetpack/`.

---

## 2. `fitomad/NearbyInteraction-Guide` (`c311201`)

### 2.1 Licence and provenance

- **No licence file** — `LICENSE`/`COPYING` absent from the tree. The README (`README.md:1-2`, `README-en.md:1-3`)
  says only "App that accompanies the article". **Default copyright: all rights reserved.** Not copyable.
- Last commit `c311201212dfa10a56626b34536c06c6dedc8587`, 2020-06-26, *"Merge pull request #1 from
  joshrutkowski/master"* — i.e. the only post-initial activity was a translation PR. The Swift is iOS 14-era and has
  never been touched since; it predates `horizontalAngle` entirely.

### 2.2 What it ACTUALLY demonstrates

A working single-peer NI session over MPC, **with the direction API reduced to a binary**:

```swift
// CercaViewModel.swift:234-239
if let direction = nearbyObject.direction {
    self.isDirectionAvailable = true
    self.directionAngle = direction.x > 0.0 ? 90.0 : -90.0
}
```

`direction.x > 0 ? 90 : -90`. It reads **one component of the vector**, throws away `y` and `z`, and emits ±90°.
The view then does `.rotationEffect(.degrees(self.viewModel.directionAngle))` on a `location.north.line.fill`
glyph (`NearbyView.swift:79`). So the app points the needle hard left or hard right — it can never say "ahead",
"behind", or "45°". **If anyone proposes copying this repo's direction handling, this is the line that stops it.**

Also: no `NISession.invalidate()` in `deinit` (`CercaViewModel.swift:78-83` disconnects multipeer only), and
`didInvalidateWith` calls `startNearbySession()` which itself can be re-entered — a session that fails persistently
restarts forever (`:210-213`).

### 2.3 (a) Token exchange — MPC, both directions, service `desappstrecerca`

- Transport: `MCSession(peer:securityIdentity: nil, encryptionPreference: .required)` —
  `CercaViewModel.swift:140-142`; advertiser/browser on service type `"desappstrecerca"` (`:144-149`), with
  `discoveryInfo: ["identity": serviceIdentity]` (`:145`) where `serviceIdentity` is `com.apple…/device_ni` or a
  `/simulator_ni` variant so simulators cannot pair with devices (`:62-67`).
- Encode: `NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)` — `:180`.
- Send: `multipeerSession?.send(encodedData, toPeers: connectedPeers, with: .reliable)` — `:188-190`.
- Decode: `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data)` — `:322`.
- Trigger: on `.connected` (`:293-298`), on receipt (`:313-339`), and **again after a suspension** (`:259`).

The bug worth noticing: decode failure is `fatalError("No se ha podido leer el token…")` (`:324`). Any 1-byte
corruption on the data channel crashes the app. Our adapter must never do this.

### 2.4 (b) Session lifecycle

| Event | Behaviour | Cite |
|---|---|---|
| start | `NISession()` + `delegate = self` | `:91-98` |
| re-share token if a peer already exists | `:106-112` |
| invalidated | `startNearbySession()` — no reason inspection | `:210-213` |
| peer removed | `session.invalidate()` then `startNearbySession()` — again, no reason inspection | `:217-222` |
| **suspended** | `print("… Volveré…")` — nothing | `:263-266` |
| suspension ended | rebuild `NINearbyPeerConfiguration(peerToken: peerToken)` and `run`, then re-share the token | `:247-260` |
| teardown | none for NI; only `multipeerSession?.disconnect()` in `deinit` | `:78-83` |

The one genuinely good idea: it stores `peerToken` explicitly so it can rebuild the configuration after a
suspension without a new exchange (`:334`). That is precisely the property our adapter needs after backgrounding,
and we already have it (`NearbyInteractionPeerRanging.swift:9`, `:41`).

### 2.5 (c) Capability gating

One check, and it is the API-level one: `NISession.isSupported` exposed as
`CercaViewModel.nearbySessionAvailable` (`:51-54`). **No `supportsPreciseDistanceMeasurement`, no
`supportsDirectionMeasurement`.** The unsupported-device message is a hardcoded sentence about the U1 chip and
iOS 14 (`ErrorView.swift:30`) — a model-based guess, which is exactly the guessing our adapter avoids by asking
`deviceCapabilities` (`NearbyInteractionPeerRanging.swift:15`).

### 2.6 (d) Presentation

- **Distance:** `String(format: "%.2f m", updatedDistance)`, in an 80pt rounded font, `"···"` while unknown —
  `NearbyView.swift:30-41`.
- **A three-band warmth ring, and it is the FIND-WARMTH precedent:**
  `NearbyView.swift:62-70` — `1.0...∞` ⇒ `[yellow, green]`; `0.5...0.99` ⇒ `[pink, orange]`; else ⇒ `[red, purple]`.
  A distance-driven gradient on a 200×200 circle (`:51-54`). No number is decided by the band; the band is a
  second channel alongside the number.
- **Direction:** the ±90° flip of §2.2, `rotationEffect(.degrees(directionAngle))` (`:79`), with
  `opacity(isDirectionAvailable ? 1.0 : 0.10)` (`:80`) and an `eye.fill`/`eye.slash.fill` badge (`:84`). So even
  this repo separates "I have a direction" from "I do not" — the FIND-COMPASS instinct is universal.

### 2.7 Does it range iPhone↔Android?

**No.** `import MultipeerConnectivity` (`:9`) and no other transport exists in the file. There is no BLE, no HTTP, no
socket.

---

## 3. `pressanykeyplease/NearbyInteraction-Sandbox` (`cf8cb63`)

### 3.1 Licence and provenance

- `LICENSE:1-3` — **MIT**, `Copyright (c) 2022 Eduard`. Copyable with the notice.
- Last commit `cf8cb63188a63dac986ee68e6356d51d61e171bd`, 2022-10-02, *"Update README.md"* — docs-only last touch.

### 3.2 What it ACTUALLY demonstrates

A "tap phones" demo: range until `distance <= 0.15` (`MultipeerViewController.swift:61`, `:162-164`), then send a
`SandboxDTO` to the other peer and show "Tapped by …" (`:305-312`, `:242-261`). It contains **two transport
sketches**, and the README ranks them the other way round from the code:

- The README calls the **server** transport "the preferred way" (README.md:33-39).
- The server transport's base URL is the literal string `"https://test"` (`API/APIManager.swift:44`). **There is no
  backend, no upload target, no schema.** It cannot run.

So: the repo's own recommendation is the one thing in it that is unimplemented. What actually runs is MPC.

There is no direction handling anywhere: `didUpdate` reads `nearbyObjects.first?.distance` and nothing else
(`MultipeerViewController.swift:305-307`). No `sessionWasSuspended`, no `sessionSuspensionEnded`, no
`didInvalidateWith` — the `NISessionDelegate` extension is two functions long (`:304-313`).

### 3.3 (a) Token exchange — MPC, **asymmetric**, and the server shape

**MPC, asymmetric two-step** (this is the shape, not the transport, that matters):
- On `.connected` the **sender only** mints an `NISession` and sends its token — `:220-229`.
- On receipt the **receiver** mints its own `NISession` *then* replies with its token — `:152-159`:
  `peerDidShareDiscoveryToken` in the `else` branch creates `NISession()`, `run(config)` with the received token,
  and only then `send(discoveryToken)`.
- Encode/decode are the canonical pair: `NSKeyedArchiver.archivedData(withRootObject:requiringSecureCoding: true)`
  (`:126`) and `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from:)` (`:243`).
- Transport detail that is *worse* than the other two repos: `MCSession(…, encryptionPreference: .none)` (`:24`)
  and `didReceiveCertificate` accepts anything (`:270-272`). The token crosses the air unencrypted.

**Server shape** — worth reading even though it is a stub, because it is the only transport in any of these five
repos whose *channel* is not Apple-exclusive:
- Upload the archived token as a raw body: `APIManager.swift:15-18` (`AF.upload(token, to: url)`).
- Fetch as **base64 strings inside a JSON array**, decode each back to `Data` and unarchive:
  `APIManager.swift:21-32`.
- Then, per token, run a configuration: `ServerViewController.swift:34-43`.
- **And it is a bug:** every fetched token gets `self.nearbySession.run(config)` on *the same* `NISession`
  (`:38-41`). `run` replaces the configuration, so only the last token survives; the others are silently dropped.
  One `NISession` per peer is the rule (`dustedrob` learned the same lesson, §4.4).

### 3.4 (b) Session lifecycle

Effectively absent. Sessions are created ad hoc and invalidated on any DTO receipt:

- `nearbySession?.invalidate(); nearbySession = nil` — `:250-251` and `:256-257`. Every interaction tears the whole
  session down and restarts browsing (`stopBrowsingAndAdvertising(); startBrowser()`, `:252-253`).
- Cancel button: `cancelConnectPeer` + `disconnect` + `invalidate` + nil + restart browse — `:37-49`.
- No suspension handling, no removal-reason handling, no error classification. There is nothing here to copy except
  the *explicit* teardown ordering (session before transport), which `dustedrob` does better.

### 3.5 (c) Capability gating

**None.** There is no `NISession.isSupported`, no `deviceCapabilities`, no availability check of any kind. The app
assumes UWB and crashes on `fatalError("Nearby session is nil")` / `fatalError("Discovery token not exist")`
(`:150`, `:157`, `:224-226`). The README states the device requirements in prose (README.md:10-12) and the code does
not enforce them.

### 3.6 (d) Presentation

`distanceLabel.text = String(format:"%.2f m", distance)` — `:307`. One label, updated in place, optionally hidden
via a settings switch (`:321-323`). No direction, no arrow, no band, no state.

### 3.7 Does it range iPhone↔Android?

**No.** Both implemented transports are Apple-only-or-Apple-owned: MPC (`:24`), and an HTTP relay pointed at
`"https://test"` (`APIManager.swift:44`). Even if the relay were real, it would move an Apple-minted
`NIDiscoveryToken` between two iPhones — see §6 for why an Android phone cannot substitute on either end.

---

## 4. `dustedrob/multi-platform-uwb` (`d152f0a`) — the decisive one

This is the repo the task called out. It bills itself as iOS+Android and the code is genuinely one library on two
platforms: `uwbmodule/` is Kotlin Multiplatform, `composeApp/` is one Compose UI, and `LOCAL_PROFILE`
(`uwbmodule/src/commonMain/kotlin/UwbProfile.kt:94-99`) advertises **the same GATT service UUID on both**
(`UWB_CONFIG_SERVICE_UUID = "0000FFF0-…"`, `:85`). Unlike the three repos above, this one shares a *broadcast* and
a *config wire format* across the platform boundary — so the question "does an iPhone and an Android phone ever
complete a ranging session?" is answerable here in a way it is not answerable for the others.

**Answer: no. Discovery and the token/config exchange succeed; ranging does not start, in either direction.**

### 4.1 Licence and provenance

- **No licence file in the tree.** `README.md:486` says *"This project is licensed under the **MIT License**."*
  A README sentence is not a licence grant; treat as all-rights-reserved until the author adds `LICENSE`.
- Last commit `d152f0a23f4f0adbc3194db7635aac7b2bb6e99e`, 2026-11-27, *"Merge pull request #79 from
  dustedrob/fix/capabilities-onto-main"*. Actively maintained (79 PRs), 84 files.

### 4.2 The decisive chain — what the Android half is, and why no ranging happens

**What the Android half is: FiRa, via `androidx.core.uwb` behind Google Play Services. Not FiRa *and* Apple. Not a
bridge. Not a mock.** Evidence:

```kotlin
// uwbmodule/src/androidMain/kotlin/MultiplatformUwbManager.android.kt:257-269
val rangingParameters: RangingParameters = RangingParameters(
    uwbConfigType = RangingParameters.CONFIG_UNICAST_DS_TWR,
    sessionId = sessionId,
    subSessionId = 0,
    sessionKeyInfo = paramsConfig.sessionKey,
    …
    complexChannel = UwbComplexChannel(channel = paramsConfig.channel, preambleIndex = paramsConfig.preambleIndex),
    peerDevices = listOf(peerDevice),
    updateRateType = RangingParameters.RANGING_UPDATE_RATE_AUTOMATIC
)
```

That is the FiRa unicast DS-TWR config type, a static-STS `sessionKeyInfo`, a FiRa channel + preamble index, and a
2-byte `UwbAddress`. Nothing in that struct is Apple-shaped. The Android side has no `NIDiscoveryToken`, no
`NINearby*` type, and no Apple namespace import anywhere (`MultiplatformUwbManager.android.kt:3-24` is the full
import list: `androidx.core.uwb.*`, `kotlinx.coroutines.*`, `java.security.SecureRandom`).

**The token field is structurally iOS-only and Android leaves it null.** `UwbSessionConfig` documents this per
field — `discoveryToken` is *"Serialized NI discovery token (iOS) or null (Android)"* (`UwbSessionConfig.kt:18-19`),
`sessionKey` is *"8-byte static-STS session key (Android) or null (iOS)"* (`:21-26`) — **and the Android
implementation constructs it with `discoveryToken = null`:**

```kotlin
// uwbmodule/src/androidMain/kotlin/MultiplatformUwbManager.android.kt:186-195
val connectionConfig = UwbSessionConfig(
    timestamp = System.currentTimeMillis(),
    sessionId = sessionId,
    channel = DEFAULT_CHANNEL,
    preambleIndex = DEFAULT_PREAMBLE_INDEX,
    uwbAddress = localAddress,
    discoveryToken = null,          // <-- :192
    sessionKey = key,
    controllerAddress = controllerAddr,
)
```

**The iOS side refuses to start a session without a token.** `startRanging` has exactly two branches, and a config
with neither field is an error:

```kotlin
// uwbmodule/src/iosMain/kotlin/MultiplatformUwbManager.ios.kt:308-343
val accessoryData = remoteConfig.accessoryData
if (accessoryData != null) { … NINearbyAccessoryConfiguration(accessoryData.toNSData(), null) … return }   // :310-337
val tokenBytes = remoteConfig.discoveryToken
if (tokenBytes == null || tokenBytes.isEmpty()) {
    errorCallback?.invoke(peerId, "No discovery token in remote config for $peerId")                        // :341
    return
}
```

Trace an Android→iPhone exchange end to end and it dies on `iosMain:341`:

1. Android advertises `FFF0`, iPhone browses it — same UUID on both, `UwbProfile.kt:85-99`.
2. iPhone (GATT client) reads Android's `FFF1` characteristic, or Android reads the iPhone's; either way
   `UwbSessionConfig.fromByteArray` parses the envelope. **This step succeeds**
   (`iosMain/BleManager.kt:54-67`, `androidMain/BleManager.kt:104-119`; wire format
   `UwbSessionConfig.kt:73-142`, `PROTOCOL_VERSION = 1` at `:204`, version check at `:231`).
3. `onConfigExchanged` → `startRanging` (`DeviceDiscoveryManager.kt:593`, `:670`).
4. On the **iPhone**: `accessoryData == null` (only ever set by the accessory path,
   `iosMain/BleManager.kt:70-73`), `discoveryToken == null` (Android never sends one) ⇒ **`"No discovery token in
   remote config"`, no session, no distance.** `iosMain/MultiplatformUwbManager.ios.kt:339-343`.
5. On the **Android phone**, receiving an iPhone's config: it *does* carry a `discoveryToken` but `uwbAddress` is
   `ByteArray(0)` (`iosMain:292`, `uwbAddress = ByteArray(0), // Not used on iOS`), `sessionKey` is null, and
   `controllerAddress` is null. Role election then makes itself not-controller (`ownsSessionOver`,
   `UwbSessionConfig.kt:180-189`, compares zero-length addresses and returns `a.size <= b.size` ⇒ `false`), picks
   `peerAddressBytes = remoteConfig.controllerAddress ?: remoteConfig.uwbAddress` (`android:240`) = empty, and
   `UwbAddress(peerAddressBytes)` (`:254`) throws; caught at `:328-331` and reported as *"Failed to start
   ranging"*. Even if it did not throw, `sessionKeyInfo = paramsConfig.sessionKey` (`:261`) would be null against
   `CONFIG_UNICAST_DS_TWR`, which requires a key.

**Does any Apple-side code read non-Apple tokens? No.** The only non-Apple blob the iOS side ever hands to
NearbyInteraction is `accessoryData`, and that is *Apple's own accessory protocol*, not Android:

- produced only at `uwbmodule/src/iosMain/kotlin/BleManager.kt:70-73` — the notify payload of an
  `ExchangeProtocol.AccessoryNotify` profile, i.e. a hardware accessory;
- consumed at `iosMain/MultiplatformUwbManager.ios.kt:310-313` via `NINearbyAccessoryConfiguration(...)`;
- the token path uses `NSKeyedUnarchiver.unarchivedObjectOfClass(cls = NIDiscoveryToken::class, …)`
  (`iosMain:346-352`) — a non-Apple blob simply fails to unarchive there.

And **neither platform can act as the accessory**, which is the one asymmetry that could have produced a
cross-platform arrow: both GATT servers host only the phone-to-phone profile —
`serverProfiles() = config.profiles.filter { it.exchange == ExchangeProtocol.ReadWrite && it.readFromUuid != null }`
(`uwbmodule/src/iosMain/kotlin/BleManager.kt:50-51`, `uwbmodule/src/androidMain/kotlin/BleManager.kt:101-103`).
An Android phone therefore never notifies accessory-configuration data, and an iPhone never receives any.

**The author says the same thing.** `AGENTS.md:15` and `CLAUDE.md:15` (identical text):

> 1. **Phone-to-phone ranging**: Android↔Android and iPhone↔iPhone, distance plus angle where hardware allows.

That is the stated goal, in the repo's own words, with the cross-platform case absent. If the maintainer had
intended iOS↔Android it would say so here. **This single line is the cheapest possible citation and it is not in
the README** — the README's "Cross-Platform API / Cross-Platform Abstraction" (`README.md:33`, `:44`) is honest
about *API shape* and silent about *pairing*, which is exactly how a repo ends up described as "iOS+Android" when
it means "runs on iOS and on Android".

### 4.3 What the Android half is *in the accessory case*: a bespoke protocol with its own message ids

`ANDROID_ACCESSORY_RANGING_README.md` documents the second thing the repo does, and it is **phone ↔ Qorvo
DW3_QM33 dev board**, not phone ↔ phone. Two parallel command sets against the same firmware
(`ANDROID_ACCESSORY_RANGING_README.md:29-43`, ids at `uwbmodule/src/commonMain/kotlin/UwbProfile.kt:110-116`):

```
NI_ACCESSORY_INIT_COMMAND            = 0x0A   // Apple path
ANDROID_ACCESSORY_INIT_COMMAND       = 0x1A   // Android path
NI_ACCESSORY_CONFIGURE_AND_START     = 0x0B   // Apple path
ANDROID_ACCESSORY_CONFIGURE_AND_START= 0x1B   // Android path, used at MultiplatformUwbManager.android.kt:277
NI_ACCESSORY_STOP                    = 0x0C
```

with an `android_fira_tag_config_t` carrying `session_id`, `channel`, `preamble_index`, the tag's 2-byte UWB MAC,
`session_key_size`/`session_key` and `aoa_enabled` — *"not used in android, but size field present, value = 0"*
for `discovery_token` (`ANDROID_ACCESSORY_RANGING_README.md:91-92`). **So even in the accessory case, the two
platforms talk to the same tag over different command sets; they never talk to each other.** The iOS half of that
path is `didGenerateShareableConfigurationData` → prefix `NI_ACCESSORY_CONFIGURE_AND_START` → `sendToPeer`
(`iosMain:526-539`); the Android half is the same idea with `0x1B` (`android:275-280`). The Android accessory
protocol is opt-in and off by default (`UwbProfile.kt:133-142`, `:180-185`) precisely because it needs custom
firmware.

### 4.4 (a) Token exchange — BLE GATT, both directions, one envelope for both platforms

This is the most useful artifact in the whole set: a **working, bidirectional config exchange over BLE GATT** carrying
the iOS token. If we implement `RANGE` (SPEC Appendix R) with BLE as the transport, this is the mechanism to study.

- **Who sends:** both. GATT client reads the peer's config characteristic, then writes its own:
  `UwbProfile.kt:15-17` — *"the initiator reads `readFromUuid` to get the responder's `UwbSessionConfig`, then
  writes its own to `writeToUuid`"*.
- **Where:** one service + one read + one write characteristic, `UwbProfile.kt:85-91`:
  `FFF0` service, `FFF1` read (peer's config), `FFF2` write (mine).
- **Encode the token:** `iosMain:262-272` —
  `NSKeyedArchiver.archivedDataWithRootObject(object = token, requiringSecureCoding = true, error = null)`.
- **Mint order matters:** nothing is recorded until the token is in hand; a null token invalidates the session
  immediately (`iosMain:246-259`). The comment at `:253-255` records the bug that taught them: a session parked
  without a config was orphaned by the next attempt.
- **Decode the token:** `iosMain:346-356` —
  `NSKeyedUnarchiver.unarchivedObjectOfClass(cls = NIDiscoveryToken::class, fromData = tokenData, error = null)`,
  wrapped in `try`/`catch` with an error callback (no `fatalError`, unlike repos 2 and 3).
- **The envelope** (`UwbSessionConfig.kt:73-142`) — one length-prefixed little-endian record, version-tagged
  (`PROTOCOL_VERSION = 1`, `:204`), with optional trailers so older payloads still parse (`:63-71`):
  `[1 version][8 timestamp][4 sessionId][4 channel][4 preambleIndex][2+n uwbAddr][2+n token][2+n sessionKey]
  [2+n accessoryData][2+n controllerAddress]`.
  **This is the design to copy if we ever put a UWB config on our own wire: version byte first, every field
  length-prefixed, absent fields encoded as length 0.**
- **One session per peer, token per session:** `iosMain:236-241` reuses an existing config rather than minting a
  second session ("a second call must reuse the existing session rather than overlay a fresh `NISession` (which
  would strand the first and its already-shared discovery token)").
- **A 500 ms resume delay** is a hard-won constant — `RESUME_DELAY_MS = 500` (`iosMain:197-199`), applied in
  `resumeLater` (`:183-195`) because an immediate re-run "has been seen to leave NI running but silent (#66)".

### 4.5 (b) Session lifecycle — the most complete of the five

- **Create:** `NISession()` per peer, `discoveryToken` read immediately, delegate held strongly (NISession's
  delegate is weak) — `iosMain:243-251`, `:282-285`, `activeDelegates` map `:74`.
- **Run:** `session.runWithConfiguration(config)` — `:335`, `:382`.
- **Stop ≠ invalidate.** `stopRanging` calls `session.pause()` and then drops all per-peer state
  (`iosMain:385-390`, `forgetPeer` `:396-407`); only `cleanup()` calls `invalidate()` (`:433-451`). **`pause()` is
  the right call for "user closed Find"; `invalidate()` is for the end of the session's life.**
- **Peer removed — reason-sensitive** (this is better than Apple's own sample, which ignores the reason):
  `PeerEnded` ⇒ `session.invalidate()`, `forgetPeer`, `SessionEvent.Ended` (`iosMain:493-498`); any other reason
  (timeout) ⇒ keep the session, re-`runWithConfiguration`, emit `PeerLost` (`:499-508`).
- **Suspended:** emit `SessionEvent.Suspended`, do not touch the session (`iosMain:583-591`); the orchestrator
  decides.
- **Suspension ended:** NI does not resume by itself — `runWithConfiguration` the stored config after
  `RESUME_DELAY_MS` (`iosMain:593-603`, `:183-195`).
- **Invalidated:** per-peer only, others keep ranging; `forgetPeer` + `SessionEvent.Ended` and let a bounded
  recovery policy decide (`iosMain:512-524`).
- **Recovery is a policy object, unit-tested and platform-free** — `RecoveryPolicy.kt:20-25`
  (`autoRecover`, `maxAttempts = 3`, `backoffMs = 1_000` doubled per attempt, `silentTimeoutMs = 10_000`) with a
  silence watchdog for the case where "the platform can report a session as running while delivering nothing, e.g.
  iOS after a suspension" (`:16-18`, `:65-66`). Three attempts, exponential backoff, give up. That is
  implementable in our core as-is.

### 4.6 (c) Capability gating — asks properly, and gets the direction question right

`iosMain:201-227`:

- `NISession.isSupported()` first (`:202`).
- pre-iOS-16 fallback is *reasoned*, not guessed: any NI-capable device on iOS 15 is a U1, and every U1 measures
  direction (`:203-215`).
- iOS 16+: `caps.supportsPreciseDistanceMeasurement` ⇒ `supportsDistance`; `caps.supportsDirectionMeasurement` ⇒
  `supportsDirection` **and** `supportsElevationAngle` ("one direction vector carries azimuth and elevation, so on
  iOS they stand or fall together", `:218-226`); `caps.supportsCameraAssistance` reported separately (`:224`).
- Android reads the FiRa capability struct: `caps.isDistanceSupported`, `caps.isAzimuthalAngleSupported`,
  `caps.isElevationAngleSupported`, and hardcodes `supportsCameraAssistance = false` with the comment "Camera
  assistance is a NearbyInteraction concept; GMS has no equivalent" (`android:114-135`).
- **Camera assistance is a decision function, not a flag** — `MultiplatformUwbManager.kt:42-50`:
  `shouldUseCameraAssistance(mode, supportsDirectionMeasurement, supportsCameraAssistance)` = off if the mode is
  `Disabled`, off **if the radio already measures direction**, else on iff the hardware supports it. So a U1 phone
  does *not* light the camera; a 14+ does. `wantsCameraAssistance()` applies it (`iosMain:160-176`).
  **This is a better answer than either Apple's sample (always on) or Appendix R Q2 (never on): it is "on exactly
  when it is the only way to get a bearing, and only if the app asked for it".**
- README states the hardware truth plainly: direction is U1-only (iPhone 11–13); 14+ falls back to camera
  assistance for azimuth plus a coarse `verticalDirection` (`README.md:42`).

### 4.7 (d) Presentation

- **The angle convention, in closed form** — `uwbmodule/src/commonMain/kotlin/DirectionAngles.kt:22-31`:
  `azimuth = atan2(x, -z)`, `elevation = asin(y)`, with the frame documented at `:14-17` ("NearbyInteraction's
  `NINearbyObject.direction` frame, which is the device frame: +x right, +y up, +z out of the screen toward the
  user, so a peer behind the phone is -z… azimuth is `atan2(x, -z)` — the full-circle bearing in the horizontal
  plane, **not Apple's sample's `asin(x)`, which folds past 90 degrees**").
  Note that last clause: the author compared against an *older* Apple sample that used `asin(x)`. The 2024 Apple
  sample does not compute a bearing at all (§1.2), so there is now no conflict — but **`atan2(x, -z)` is the closed
  form we need, and `asin(x)` must never appear in our code**.
  NaN handling is explicit: `direction` unavailable is a vector of NaNs, and an all-zero vector is not a direction
  either (`:19-24`).
- **Degrees as the module-wide unit** because Android reports degrees and the contract is one unit for both
  (`iosMain:622-631`); radians never leave the platform layer.
- **Two mutually exclusive direction sources, both must be read** — `iosMain:466-477`: `direction` (unit vector,
  direction-capable hardware) *or* `horizontalAngle` (iOS 16+, camera-assisted only). Reading only `horizontalAngle`
  "meant every direction-capable iPhone reported no angle at all" (`:470-471`, issue #63). **This is the trap our
  own adapter is on the right side of**, because we read `direction` (`NearbyInteractionPeerRanging.swift:72-74`)
  — but we must remember that a camera-assisted session would deliver `horizontalAngle` and *not* `direction`, and
  we would show nothing.
- **Coarse vertical fallback** — `verticalDirectionOf` (`iosMain:634-646`) maps `verticalDirectionEstimate` to
  `VerticalDirection.{Same, Above, Below, AboveOrBelow}` (`NearbyDevice.kt:24-31`) and is used **only when there is
  no vector** (`iosMain:474-477`). Rendered as words: "level" / "above" / "below" / "off level"
  (`composeApp/src/commonMain/kotlin/App.kt:334-339`).
- **Distance as a number with two decimals**: `formatMeters` truncates to two places
  (`App.kt:341-346`), rendered `"${formatMeters(dist)}m"` (`:321-328`).
- **The arrow** — `App.kt:357-392`: a `Canvas` that draws a ring, and *only if `azimuthDeg != null`* draws a line +
  arrowhead rotated by `azimuthDeg` (`:369`, `:374-390`). The elevation **foreshortens** the arrow rather than
  rotating it out of plane: `elevScale = cos(elevationDeg)` (`:371-372`). And when azimuth is null the ring alone is
  drawn "so a card never looks broken while direction is still converging" (`:353-354`).

  **That is FIND-COMPASS in miniature**: `azimuthDeg == null` ⇒ no arrow, draw the ring, say something. The
  difference is that this repo draws no arrow and says nothing, whereas FIND-COMPASS must say "Look around" and
  hand over to FIND-WARMTH.

### 4.8 Does it range iPhone↔Android?

**No.** Per §4.2: the Android half is `androidx.core.uwb`/GMS FiRa with `CONFIG_UNICAST_DS_TWR`
(`android:257-269`), it never produces a `discoveryToken` (`android:192`), the iOS half refuses a config without
one (`iosMain:339-343`), the only non-Apple input on the iOS side is Apple's *accessory* protocol
(`iosMain:310-313`), and neither side can act as an accessory because both GATT servers host only
`ExchangeProtocol.ReadWrite` (`iosMain/BleManager.kt:50-51`, `androidMain/BleManager.kt:101-103`). The author's own
goal statement lists the two same-platform pairs and nothing else (`AGENTS.md:15`).

**What this does to the "cross-platform arrow" question:** it converts an argument into evidence. `RANGING-SOURCES`
§0.1 and §2.4 concluded from *documentation* that a phone-to-phone pair has no application-layer path; the parked
tier-2 experiment was the only thing that could change that. This repo is a real, maintained, both-platform effort
that tried the cheapest version of the idea — one BLE service, one config envelope, both platforms — and the code
stops at exactly the predicted place: **the token is not portable and nothing substitutes for it.** That is the
strongest available corroboration short of running the parked experiment, and it is *for* the current default, not
against it.

---

## 5. `sasodoma/uwb-ranging` (`aad72a0`)

### 5.1 Licence and provenance

- **No licence file.** No `LICENSE`/`COPYING` in the tree (`git ls-files | grep -i licen` → empty).
- **Worse, it vendors third-party binaries and derived sources:** two Qorvo UCI firmware images
  (`firmware/DWM3001CDK-…hex`, `new_firmware/DWM3001CDK-…hex`) and a copy of Qorvo's `run_fira_twr.py` plus its
  `uci/` package, described in README.md:13-14 and :52-53 as "a copy of the script found in the
  DW3_QM33_SDK_…zip archive provided by Qorvo". Qorvo SDK terms are not MIT and are not in this repo. **Not
  copyable even in principle.**
- Last commit `aad72a0a4055ae5e282ade68823e08ad20121faa`, 2025-05-28, *"Fix the DynEnum class to work after 3.12"*.

### 5.2 What it ACTUALLY demonstrates

A lab rig, and it is explicit about it — README.md:2:

> "There is no Bluetooth implementation, out-of-band communication is done manually and the DWM3001CDK needs to be
> connected to a computer via USB to start ranging."

Confirmed in code: **no Bluetooth permission** (`android_app/app/src/main/AndroidManifest.xml:5` declares only
`android.permission.UWB_RANGING`) and no `BluetoothGatt`/`BluetoothLeScanner` anywhere in
`android_app/app/src/main/java/`. The OOB exchange is: press "Prepare session" on the phone, **read the phone's
2-byte address off the screen** (`MainActivity.kt:132`), **type it into a Python command line** on the PC
(README.md:38-40), press "Start ranging". A human is the transport.

So it demonstrates *FiRa interoperability between an Android phone and a Qorvo DW3_QM33*, with hardcoded session
parameters. It is a useful reference for **what FiRa parameters mean** and useless as a transport or as an iOS
source.

### 5.3 (a) Token exchange

**None**, in the sense we mean. There is no token; the "exchange" is a 2-byte UWB MAC address and a set of
hardcoded constants that both ends must agree on by being edited:

```kotlin
// android_app/app/src/main/java/eu/sasodoma/dwm3001cdkranging/UWBRanging.kt:55-65
val partnerParameters = RangingParameters(
    uwbConfigType = RangingParameters.CONFIG_UNICAST_DS_TWR,
    sessionKeyInfo = byteArrayOf(0x08, 0x07, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06),   // :58 hardcoded
    complexChannel = UwbComplexChannel(9, 9),                                        // :59 channel 9, preamble 9
    peerDevices = listOf(UwbDevice(remoteUwbAdr)),
    updateRateType = RangingParameters.RANGING_UPDATE_RATE_FREQUENT,
    sessionId = 42,                                                                  // :62 hardcoded
    …
)
```

A hardcoded static-STS key and a hardcoded `sessionId = 42`. The README's own troubleshooting list is a set of
"change this default in the Python script to match the Android config" (README.md:17-24: ranging-span,
preamble-idx, slots-per-rr, hopping-mode). **This is the exact anti-pattern our §R.3 is written against** — no
replay protection, no key separation, no per-session freshness. If anyone points at this repo as "the simple way",
the answer is that its simplicity is why two devices three metres away can trivially impersonate each other.

### 5.4 (b) Session lifecycle

Minimal and, in one respect, instructive:

- One session scope for a **single** ranging session, minted on "Prepare session" as either controller or controlee:
  `UWBRanging.kt:36-45`.
- `stopRanging` cancels the job **and nulls the session scope** (`:88-94`) — because a `UwbClientSessionScope` is
  single-use and its address is retired with the session. `dustedrob` documents the same constraint at length
  (`MultiplatformUwbManager.android.kt:56-69`). **Both repos independently confirm: on Android, a session scope is
  spent after one session and a new config requires a new scope.**
- `RangingResultPeerDisconnected` ⇒ `stopRanging()` (`:77-80`).

There is no suspension handling, no recovery, no invalidation policy — because there is no long-lived session.

### 5.5 (c) Capability gating

**None.** No `rangingCapabilities`, no `isAzimuthalAngleSupported`, no `isDistanceSupported` probe. The app calls
`controllerSessionScope()`/`controleeSessionScope()` inside a coroutine with no capability check (`UWBRanging.kt:39-42`).
The README states the tested devices in prose (README.md:8-10: Pixel 8 Pro, Pixel 9 Pro) and the code trusts them.

### 5.6 (d) Presentation

A raw four-line dump of the whole `RangingPosition` — `MainActivity.kt:177-182`:

```
Distance: ${position.distance?.value} m
Azimuth:  ${position.azimuth?.value} °
Elevation:${position.elevation?.value} °
Elapsed time: ${position.elapsedRealtimeNanos} ns
```

Full float precision, no rounding, no null-state copy, no arrow, no band, no "unknown" handling. This is a debug
readout and should be read as one. (Useful only as a reminder that **Android's `azimuth` and `elevation` are
optional measurements with their own qualifiers** — the same shape as `dustedrob`'s `azimuth: Double?`.)

### 5.7 Does it range iPhone↔Android?

**No.** There is no iOS code at all — the repo is `android_app/` + `python_script/` + `firmware/`. The ranging peer
is a Qorvo DWM3001CDK over USB-to-UART, not a phone.

---

## 6. The cross-platform question, answered

### 6.1 What the five repos prove, and what they do not

| Claim | Status | Evidence |
|---|---|---|
| No repo ranges an iPhone against an Android phone | **Proved** for all five | §1.7, §2.7, §3.7, §4.8, §5.7 |
| Android cannot mint or parse an `NIDiscoveryToken` | **Corroborated by implementation**: the one both-platform codebase sets `discoveryToken = null` on Android and never serialises an Apple token | `MultiplatformUwbManager.android.kt:192`; `UwbSessionConfig.kt:18-19` |
| iOS refuses to range without a token | **Proved in code** | `MultiplatformUwbManager.ios.kt:339-343` |
| The one asymmetry that could bridge them (iPhone as NI *accessory*) is not implemented anywhere here | **Proved**: both platforms host only the phone-to-phone GATT profile, so neither can be the accessory | `iosMain/BleManager.kt:50-51`, `androidMain/BleManager.kt:101-103`; `iosMain:310-313` |
| `NINearbyAccessoryConfiguration` is reachable only from an Apple accessory's own notify payload | **Proved** | `iosMain/BleManager.kt:70-73` → `iosMain:310-313` |

What none of this proves: that a *future* API could not do it, or that a determined accessory-mode hack against
documented Android FiRa OOB parameters could not work. That remains the parked tier-2 experiment
(`RANGING-SOURCES` §2.4). **What it does prove is that the cheap version has been tried, in public, by someone
motivated to make it work, and it does not work** — which is a materially stronger position than the documentation
argument `RANGING-SOURCES` §2.4 had when it parked the experiment.

### 6.2 The verdict line

> **No iPhone↔Android UWB ranging is possible at the application layer, and no source in this set does it. Do not
> document a cross-platform arrow. Document "no" — with `dustedrob/multi-platform-uwb` as the evidence that the
> idea was implemented as far as it can go and stops at the token.**

### 6.3 What this adds to / contradicts in our existing docs

Extends `docs/research/RANGING-SOURCES.md` (branch `docs/ranging-sources-rulings` @ `ea8b27f`):

- §2.4's "parked, default is no" is now **corroborated by an implementation**, not only by documentation. If the
  experiment is ever scheduled, its expected outcome should be updated from "unproven" to "unlikely — a public
  attempt exists and failed at the token".
- §2.4's characterisation of Google's documented Android-OOB ↔ `NINearbyAccessoryConfiguration` path stands
  unchanged; nothing here exercises it.

**Contradicts** `docs/SPEC.md` Appendix R §R.6 (branch `docs/uwb-ranging-spec-merged` @ `01c9833`) on one point of
fact:

- §R.6 says *"on 14/15 (Pro) peer sessions without camera assistance expect distance only"*. Two independent
  sources disagree with the framing: **the direction split is U1 generation vs everything after it** — the U1
  (iPhone 11–13) measures direction, 14 and later do not (`multi-platform-uwb@d152f0a:README.md:42`, and the same
  repo's reasoned pre-16 fallback at `MultiplatformUwbManager.ios.kt:203-215`). "14/15 Pro" implies ProMotion-class
  hardware measures direction and non-Pro does not, which neither source supports. **Fix the sentence to name the
  U1 generation, and drop the "(Pro)".** This matters because §R.6 is where we decide whether a Peer session can
  ever show a bearing without the camera: the answer is "on an iPhone 13 or older, yes; on a 14 or newer, only with
  camera assistance".

**Contradicts** the assumption that the Apple sample is a distance-and-`direction` reference:

- The 2024 sample never reads `NINearbyObject.direction` (§1.2). Any plan of the form "copy the Apple sample's
  direction handling" has no target: there is none.

### 6.4 The two open questions this raises for us (not decisions — flagged)

1. **Which direction source does our adapter read?** Ours reads `direction` only
   (`ios/…/NearbyInteractionPeerRanging.swift:72-74`). `dustedrob` proves that a camera-assisted session delivers
   `horizontalAngle` and *no* `direction` (`MultiplatformUwbManager.ios.kt:466-477`, issue #63). Today that is
   moot because we never enable camera assistance — but the day someone turns it on (Appendix R Q2), the compass
   goes blank. The fix is cheap: read `horizontalAngle` as a second source, gated on the same "one of the two"
   rule.
2. **Does our arrow's zero agree with the peer's zero?** FIND-COMPASS pins `arrowDeg = normalizeDegrees(bearing −
   heading)` with 0 = straight ahead. `dustedrob`'s `atan2(x, -z)` and Apple's `horizontalAngle` both give 0 =
   straight ahead (§1.6, §4.7). **The three agree; no port risk here.** Worth recording because it is the one
   convention where a silent mismatch would produce a plausible-looking wrong arrow.

---

## 7. Copy verbatim / change for BLE transport / dead end

Each item cites the exact file:line. "Copy verbatim" means the code shape is correct and licence-permitting,
not that it is free of context.

### 7.1 Copy verbatim

| # | Item | Cite | Why |
|---|---|---|---|
| V1 | Token encode: `NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)` | `applesample@5b06896:NIJetpack/NISessionManager.swift:168`; `fitomad@c311201:Cerca/Cerca/ViewModels/CercaViewModel.swift:180`; `pressanykeyplease@cf8cb63:NearbyInteraction-Sandbox/MultipeerViewController/MultipeerViewController.swift:126` | Three independent sources, identical call. This is the only sanctioned serialisation. |
| V2 | Token decode: `NSKeyedUnarchiver.unarchivedObject(ofClass: NIDiscoveryToken.self, from: data)` | `applesample:NISessionManager.swift:159`; `fitomad:CercaViewModel.swift:322`; `pressanykeyplease:MultipeerViewController.swift:243` | Single-class form; rejects anything that is not a token. |
| V3 | Decode failure must be non-fatal: `try`/`catch` + error callback, never `fatalError` | **do**: `dustedrob@d152f0a:uwbmodule/src/iosMain/kotlin/MultiplatformUwbManager.ios.kt:346-356`. **do not**: `fitomad:CercaViewModel.swift:324`, `pressanykeyplease:MultipeerViewController.swift:150`, `:157` | A remote blob must never crash the app. The Kotlin version is the model. |
| V4 | Read the peer's capabilities off the received token before running | `applesample:NISessionManager.swift:198-201` (`token.deviceCapabilities.supportsExtendedDistanceMeasurement`) | Refuse the session instead of running it degraded. We already do the distance version (`NearbyInteractionPeerRanging.swift:38`); the shape is right. |
| V5 | Suspension end ⇒ re-run the stored configuration; NI does not resume by itself | `applesample:NISessionManager.swift:308-317` (re-runs `session.configuration`); `dustedrob:MultiplatformUwbManager.ios.kt:593-603` + `:183-195` | Independent agreement. |
| V6 | `pause()` for "user stopped", `invalidate()` only for end-of-life | `dustedrob:MultiplatformUwbManager.ios.kt:385-390` (pause + forget) vs `:433-451` (invalidate) | Our adapter's `stop()` goes straight to `invalidate()` (`NearbyInteractionPeerRanging.swift:52-53`), which is correct for its contract but worth knowing: a Find close is cheaper as a pause. |
| V7 | Reason-sensitive removal: `PeerEnded` ⇒ invalidate; timeout ⇒ re-run | `dustedrob:MultiplatformUwbManager.ios.kt:493-508` | Better than Apple's sample, which restarts on any reason (`applesample:NISessionManager.swift:319-322`). |
| V8 | Classify invalidation errors; do not retry a permanent cause | `applesample:NISessionManager.swift:324-351` (full list incl. `.activeSessionsLimitExceeded`, `.incompatiblePeerDevice`) | Our adapter only special-cases `userDidNotAllow` (`NearbyInteractionPeerRanging.swift:98`). Adopt the fuller list. |
| V9 | Bearing closed form: `azimuth = atan2(x, -z)`, `elevation = asin(y)`, NaN and all-zero are "no direction" | `dustedrob:uwbmodule/src/commonMain/kotlin/DirectionAngles.kt:22-31` | Full circle, correct frame. **`asin(x)` must never appear** (see `:16-17`). |
| V10 | Reader must consume **either** `direction` or `horizontalAngle`, not one of them | `dustedrob:MultiplatformUwbManager.ios.kt:466-477` | Issue #63: reading only `horizontalAngle` meant no direction-capable iPhone ever reported an angle. |
| V11 | A pure, platform-free recovery policy with bounded attempts + backoff + silence watchdog | `dustedrob:uwbmodule/src/commonMain/kotlin/RecoveryPolicy.kt:20-25`, `:43-48`, `:65-66` | Testable in a common test suite; already the shape our core uses. |
| V12 | One `NISession` per peer, never `run` a second config on a live session | `dustedrob:MultiplatformUwbManager.ios.kt:236-241` (reuse, do not overlay); counter-example `pressanykeyplease:ServerViewController.swift:38-41` (loops `run` on one session, keeping only the last) | |
| V13 | Version-tagged, field-length-prefixed config envelope with optional trailers | `dustedrob:uwbmodule/src/commonMain/kotlin/UwbSessionConfig.kt:73-142`, `PROTOCOL_VERSION` at `:204`, check at `:231` | Exactly the discipline Appendix R §R.4 already has; this is a working precedent. |
| V14 | Camera assistance as a *decision*, not a flag: off if `mode == Disabled`, off if the radio measures direction, else on iff the hardware supports it | `dustedrob:uwbmodule/src/commonMain/kotlin/MultiplatformUwbManager.kt:42-50` | The one place any of these five repos gets this exactly right. Apple turns it on unconditionally (`applesample:NISessionManager.swift:187`); Appendix R Q2 turns it off unconditionally. This is the third option. |

### 7.2 Change for BLE transport

| # | Item | Source | What must change |
|---|---|---|---|
| B1 | The MPC exchange in all three iOS repos | `applesample:NIJetpack/MultiPeerConnectivitySupport/MPCSession.swift:15-50`; `fitomad:CercaViewModel.swift:134-160`; `pressanykeyplease:MultipeerViewController.swift:79-101` | MultipeerConnectivity is a local-network framework with no Android implementation — unusable for us and unnecessary, since our transport already exists. **Keep the shape, not the code**: advertise a service identity, browse, accept one peer, send the token once, then stop using the channel. |
| B2 | "Send the token once, then tear the channel down" | `applesample:NISessionManager.swift:281-283` | Apple throws MPC away the moment ranging starts. Our `RANGE` frames must keep flowing for `STOP` (§R.5 step 4), so this is the one place we deliberately differ: keep the channel, drop the token. |
| B3 | Asymmetric two-step mint (responder mints its session *after* receiving the token) | `pressanykeyplease:MultipeerViewController.swift:152-159` | Correct and required: it is exactly Appendix R §R.5 step 2 (`RSP` carries `T_B`; B creates its session then). Copy the ordering, carry it in a `RANGE` RSP. |
| B4 | GATT service + read-config / write-config characteristic pair | `dustedrob:UwbProfile.kt:85-99` | Not needed — our transport is the existing LinkUp link with `RANGE` frames (§R.2), and a second GATT service would duplicate it. **Study it, do not adopt it.** |
| B5 | The whole `UwbSessionConfig` envelope on the wire, in the clear | `dustedrob:UwbSessionConfig.kt:73-142` | We already solved this better: the token is sealed with AES-256-GCM under `K_rng` (§R.3) and is opaque bytes to core and Android. Their envelope is plaintext over an unauthenticated GATT read; **do not copy the security model, only the framing discipline** (V13). |
| B6 | Server relay of tokens: upload raw, fetch as base64 strings in a JSON array | `pressanykeyplease:API/APIManager.swift:15-32` | The *shape* (out-of-band relay, token as opaque bytes) is legitimate and matches Appendix R's premise; the implementation is a stub (`:44` `"https://test"`) with no auth. Our `RANGE` frame is the authenticated version of this idea. Note their bug (§3.3) so we do not repeat it. |
| B7 | "Distance in metres to two decimals" | `applesample:NICoachingOverlay.swift:77-79`; `fitomad:NearbyView.swift:40`; `pressanykeyplease:MultipeerViewController.swift:307`; `dustedrob:composeApp/src/commonMain/kotlin/App.kt:341-346` | **Every one of them does this and every one of them is only entitled to it because every number they print is UWB.** Our labels must stay FIND-COMPASS F3 (`~8 m` / `close by` / `Nearby, no direction (~25 m)`). Contradiction with all four sources, deliberate. |
| B8 | Rotating a glyph by `horizontalAngle` | `applesample:NICoachingOverlay.swift:90`, `:99`, `:135-139` | Only usable on a camera-assisted session. Our arrow needs `direction` → `atan2(x, -z)` (V9) minus the heading (FIND-COMPASS §3). The `−90°` in `:137` is a glyph correction specific to `wave.3.right`; do not port it. |

### 7.3 Dead end

| # | Item | Cite | Why it is a dead end |
|---|---|---|---|
| D1 | **Cross-platform UWB ranging**, in any form | §4.2 chain | See §6. Do not spend a ticket on it. |
| D2 | `direction.x > 0 ? 90 : -90` as "direction" | `fitomad:CercaViewModel.swift:234-239` | Discards `y` and `z`; can only say hard-left or hard-right. |
| D3 | Restart the session from `didInvalidateWith` with no reason check | `fitomad:CercaViewModel.swift:210-213`; `pressanykeyplease` has no handler at all (`:304-313`) | Guaranteed loop on a permanent error. |
| D4 | `NISession.isSupported` as the only capability gate | `fitomad:CercaViewModel.swift:51-54`; `pressanykeyplease` (none) | Says nothing about distance vs direction. Use `deviceCapabilities` (§4.6). |
| D5 | No capability gate at all | `sasodoma@aad72a0:android_app/app/src/main/java/eu/sasodoma/dwm3001cdkranging/UWBRanging.kt:36-45`; `pressanykeyplease:ServerViewController.swift:22` | Crashes or silently does nothing on capable-but-different hardware. |
| D6 | Hardcoded static-STS key + `sessionId = 42` | `sasodoma:UWBRanging.kt:58`, `:62` | The exact thing §R.3 exists to prevent. Key reuse, no replay protection. |
| D7 | Manual OOB as the transport ("type the MAC address into the PC") | `sasodoma:README.md:2`, `:38-40`; `MainActivity.kt:132` | A human in the loop is not a product. |
| D8 | Unencrypted MPC + accept-any-certificate | `pressanykeyplease:MultipeerViewController.swift:24`, `:270-272` | The token crosses the air in the clear. `MCSession(encryptionPreference: .required)` as in the other two (`applesample:MPCSession.swift:37`, `fitomad:CercaViewModel.swift:142`) is the floor. |
| D9 | HTTP token relay with a placeholder host and no authentication | `pressanykeyplease:APIManager.swift:44`, `:15-32` | Unimplemented, and as written it accepts anyone's token. §R.3 is the replacement. |
| D10 | `fatalError` on remote input | `fitomad:CercaViewModel.swift:324`; `pressanykeyplease:MultipeerViewController.swift:150`, `:157`, `:224-226`; `applesample:NISessionManager.swift:135`, `:160`, `:264`, `:292` | Even Apple does it, and it is still wrong for a networked app: a peer can crash you. |
| D11 | Running several configs on one `NISession` in a loop | `pressanykeyplease:ServerViewController.swift:34-43` | Only the last survives; the rest are silently dropped. |
| D12 | The server transport as an *architecture* for token exchange | `pressanykeyplease:README.md:33-39` | The README calls it "preferred"; the code cannot run. Note the gap between claim and code — it is the reason this document reads code, not READMEs. |
| D13 | A vendored Qorvo SDK + firmware as a dependency | `sasodoma:firmware/`, `new_firmware/`, `new_python_script/uci/` | Licence-encumbered, hardware-specific, and only needed if we ever range against a dev board. |
| D14 | `isCameraAssistanceEnabled = true` unconditionally | `applesample:NISessionManager.swift:187` | Costs the camera, ARKit convergence and two permissions on every session, for a bearing that a U1 gives for free and that Appendix R Q2 has already ruled out for v1. Use V14 instead. |

---

## 8. Summary for the product

1. **Five sources, zero cross-platform ranging.** The verdict in §6.2 is not a documentation inference any more; it
   is what a maintained both-platform codebase actually does.
2. **Our existing adapter is already the best of the five** on the two things that matter most: it reads
   `direction` (which Apple's own sample does not) and it gates on `supportsPreciseDistanceMeasurement` +
   `applicationState` (which none of the four third-party repos do). The delta is small and enumerated: V8 (fuller
   error classification), V10 (also accept `horizontalAngle`), and the §6.3 correction to Appendix R §R.6.
3. **Nothing here changes FIND-COMPASS.** The `arrow` / `look_around` / `no_data` shape is independently
   reproduced by Apple's own three-state guidance machine (§1.6) and by `dustedrob`'s "draw the ring, no arrow"
   (§4.7). The `atan2(x, -z)` convention agrees with both §1.6 and §4.7, so the arrow's zero is not at risk.
4. **The licence situation is worse than it looks.** Of five sources, **three have no licence file at all**
   (`fitomad`, `dustedrob`, `sasodoma`) and one (`sasodoma`) vendors proprietary firmware. Only Apple's sample
   (MIT text) and `pressanykeyplease` (MIT) are copyable. Every "copy verbatim" item in §7.1 is therefore sourced
   from Apple or from re-derived API usage, **not** from copied third-party code.

---

## 9. What I could not verify (stated rather than guessed)

- **No on-device measurements.** Nothing in this document is a measurement I took. No repo was built, flashed,
  signed or run; every claim is read from source at the pinned commit. The distances and angles these repos print
  are quoted from their code, not observed.
- **`fitomad`'s and `pressanykeyplease`'s runtime behaviour** is inferred from their code and their READMEs; I
  could not run them, and both predate `horizontalAngle`, so their behaviour on a U1 phone today is unknown.
- **`dustedrob` was never run.** Its cross-platform failure is traced through code (`android:192` → `ios:339-343`
  → `android:237-254`) and is *not* an observed device log. The trace is deterministic — a null and two branches —
  but a null-token config could in principle be rejected earlier by `onConfigExchanged`'s duplicate-identity
  handling (`DeviceDiscoveryManager.kt:594-631`); either way no session starts.
- **The `dustedrob` accessory path was not exercised against hardware.** I read that it needs custom Qorvo firmware
  and that the firmware lives outside the repo (`ANDROID_ACCESSORY_RANGING_README.md:5`, `AGENTS.md:16-18`); I did
  not obtain it.
- **`RANGING-SOURCES` §2.4's Android-OOB ↔ `NINearbyAccessoryConfiguration` claim** is untouched by this research —
  none of the five sources exercises it. It remains one-sidedly documented and parked.
- **`sasodoma`'s Python and firmware halves** were read only far enough to establish that there is no Bluetooth
  transport and that the parameters are hardcoded; I did not audit `new_python_script/uci/` or either `.hex`.
