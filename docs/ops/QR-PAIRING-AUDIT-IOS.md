# QR pairing audit — iOS (`QR-PAIRING-AUDIT-IOS`)

Independent parallel check of the iOS QR pairing path. Read-only on the product code:
this branch contains **findings + tests**, no change to the pairing implementation
(alex-claude owns that fix, on his own branch).

* Branch: `qr-audit-ios`
* Revision **R1** measured at `b6531f2` (main at the time). Scope: iOS only. BLE wire format,
  Android product code and `core/` are inspected, not modified.
* Revision **R2** re-measured after `fix/qr-pairing` (`e990254`) landed on main and my branch
  merged `origin/main@5f5b49a`. **Read §8 first: it carries the current status of every finding
  below and supersedes the ranking in §2 wherever the two disagree.** §1–§7 are kept verbatim so
  the record of what was true at `b6531f2` stays auditable.

---

## 0. Method, and what is *not* in this document

**Measured** (I ran it, output quoted):

* Every `file:line` reference below was read from the tree at `b6531f2`.
* The differential replay in §4/§7 is executed by
  `node tools/qr-audit/qr-audit.mjs` and `node --test tools/qr-audit/qr-pairing.test.mjs`
  (108 assertions, all passing — output quoted in §6.2).
* Source-level facts (e.g. "no camera scanner exists in the iOS target") are asserted by
  machine-checked guards in `tools/qr-audit/qr-pairing.test.mjs` (`Guard F-…` tests), so
  they cannot silently rot.

**Not measured — stated plainly:**

1. **No Swift was compiled or executed by me.** This audit host is Linux:
   `swift`, `swiftc`, `xcodebuild`, `xcodegen`, `kotlinc`, `gradle` are all absent
   (`command -v` output in §7.1). The audit therefore cannot run
   `ios/LinkUpTests/QRPairingAuditTests.swift`, which I added; it will first compile in
   CI job `ios` (`.github/workflows/ci.yml:39-58`, `xcodebuild … test` on `macos-latest`).
   Treat that file as *unverified-by-execution*.
2. **The codec replay is a transcription, not the app.** `tools/qr-audit/ios_qr.mjs` and
   `android_qr.mjs` are line-by-line ports of the two codecs, each branch citing the
   source line it mirrors. To make the transcription trustworthy, the test suite
   reproduces expectations that are already committed in both native suites
   (`BLEFixturesTests.swift:126-150`, `ProtocolEdgeCasesTest.kt:205-225,450-457`,
   `StrictnessAndWidgetStoreTest.kt:60-67`). Conclusions are about **code paths**;
   camera, Vision/AVFoundation, UIKit rendering and CoreBluetooth timing are outside them.
3. **Anything needing a real iPhone or Xcode is untested**: camera behaviour, permission
   prompts, QR image scannability, foreground/background transitions, BLE actualities.
   Each failure mode below says which side of that line it sits on.
4. **Gradle was not run** (one Java lane is held by another agent). Nothing here needs it.

Severity scale: **Blocker** = feature cannot meet the SPEC/demo script as written;
**High** = silent wrong behaviour a user will hit; **Medium** = wrong but recoverable or
needs a non-standard payload; **Low** = contract hygiene.

---

## 1. The pairing path, end to end

### 1.1 What iOS emits (QR generation)

`ios/LinkUp/Protocol/IdentityCodec.swift:182-194`:

```swift
case let .pair(userId, displayName):
    let truncated = PeerIdentity.truncateDisplayName(displayName)
    let encodedName = Self.rfc3986PercentEncode(truncated)
    return "linkup://pair?v=1&id=\(userId.hexString)&n=\(encodedName)"
```

* Payload format is the SPEC §8.1 URI (`docs/SPEC.md:233-237`). The version token is the
  **query parameter `v=1`** — there is no version *byte* in a QR payload. The only
  version byte in the project is the BLE frame header (`BLEConstants.swift:32`,
  `public static let version: UInt8 = 0x01`). Do not conflate them when reviewing a fix:
  a QR `v=2` is rejected by `IdentityCodec.swift:214-218`; the frame byte is a different
  contract.
* `id` is 16 lowercase hex chars (`hexString`, `IdentityCodec.swift:26-35`).
* `n` is strict RFC 3986 percent-encoding (`:277-291`) — space is `%20`, never `+`.
* **Consequence worth keeping:** because *every* byte outside `A-Za-z0-9-._~` is escaped,
  the QR *content string* is pure ASCII even for `Ana Ștefan` or `🎵`. So the classic
  cross-platform QR charset/ECI trap (CoreImage without an ECI segment vs ZXing) does not
  bite here. Verified by the encode vectors `qr-enc-03` / §7.3. Any producer that forgets
  to percent-encode re-opens it — see F-07.
* Rendered by CoreImage in `ios/LinkUp/Views/MessagesView.swift:357-366`
  (`CIFilter.qrCodeGenerator()`, `correctionLevel = "M"`, 8× scale) and shown in the
  pairing sheet at `MessagesView.swift:258-282`, with the URI text below it (`:270`) and a
  "Copy Pairing URI" button (`:272-281`).
* The payload is computed at `AppState.swift:418-419` (`ownPairingURI`) from `displayName`,
  which `updateDisplayName` trims and clamps to 32 bytes (`AppState.swift:124-132`).

### 1.2 What iOS accepts inbound (QR parsing)

**There is no QR scanner on iOS.** `grep -rn "AVCapture\|AVFoundation\|DataScanner\|VNDetectBarcodes\|CIDetector" ios/`
returns nothing; the only camera-adjacent artefact is the unused
`NSCameraUsageDescription` in `ios/project.yml:27`. The test
`Guard F-01: iOS has no camera/barcode *scanner* anywhere in the app sources` enforces this.

Inbound therefore has exactly two entry points:

1. **Paste/type** — `QRPairingSheet`, `MessagesView.swift:302-338`: a `TextField`
   (`:303`, autocapitalization and autocorrect disabled at `:305-306`), a **Paste** button
   that only fills the field from `UIPasteboard` (`:309-313`), and **Import URI**
   (`:318-336`) which calls `AppState.handleURIString`.
2. **Deep link** — `LinkUpApp.swift:29-31` `.onOpenURL { appState.handleIncomingURL(url) }`
   using the `linkup` scheme registered at `ios/project.yml:30-34`.

Both funnel into `AppState.handleURIString` (`AppState.swift:428-452`):
trim whitespace/newlines around the whole string (`:432`) → `QRPayload.decodeURI` (`:434`)
→ on `.pair` call `addOrUpdateFriend` (`:437`); on `.org` `keyStore.addKey` (`:441`).

`QRPayload.decodeURI` (`IdentityCodec.swift:196-271`) is strict: `linkup://` scheme
(`:199-202`), a `?` must exist (`:205-208`), `v` must be present and exactly `"1"`
(`:214-218`), `id` exactly 16 lowercase hex and not all-`00`/all-`FF` (`:222-230`),
`n` non-empty, valid percent-encoding, ≤ 32 UTF-8 bytes (`:232-238`),
`kid` all-ASCII-digits ≤ 255, `pk` 64 lowercase hex, `l` non-empty (`:241-263`).

### 1.3 The mutual-add path (LOW-2)

SPEC §8.1 (`docs/SPEC.md:237`): "Pairing is mutual: each phone scans the other's QR (or one
scans and the demo pre-pairs the reverse)."

What the code does: **there is no mutual-add handshake at all.** Pairing is a purely local
write on each phone (`AppState.swift:437` → `addOrUpdateFriend`, `:474-482`). Nothing is
transmitted, acknowledged or reconciled; the other phone learns nothing. So "mutual" is an
operational instruction to the humans, not a protocol step — and on iOS it cannot be
followed, because one of the two required scans (§1.2) is impossible. This is the root of
F-01/F-02.

### 1.4 The friend record written

`AppState.swift:474-482`:

```swift
private func addOrUpdateFriend(userId: Data, name: String) {
    if let idx = pairedFriends.firstIndex(where: { $0.id == userId }) {
        pairedFriends[idx].displayName = name      // re-pair = silent rename
    } else {
        pairedFriends.append(PairedFriend(id: userId, displayName: name, pairedAt: Date()))
    }
    seenNamesByUserId[userId] = name
    savePairedFriends()
}
```

* Record type: `PairedFriend` (`ios/LinkUp/Models/AppModels.swift:4-22`) — `id: Data` (8 B),
  `displayName`, `pairedAt`. Persisted as JSON in `UserDefaults`
  (`AppState.swift:515-526`, key `linkup.pairedFriends.v1`).
* No guard against `userId == ownUserId`; no friend-count cap; no removal path.
* Android writes the same logical record via a `Map`:
  `PeerSessionRegistry.kt:158-160` `pairedFriends[userId] = displayName`, reached from
  `LinkUpBleService.kt:275-297 importQrUri`. Same three gaps.

### 1.5 The BLE handoff that follows

Pairing itself **never touches BLE**. The only linkage is at send time:
`AppState.sendMessage` (`AppState.swift:335-368`) builds the frame
(`RelayEngine.originateMessage`, `RelayEngine.swift:272-301`) and calls
`bleManager.notifyNewEligibleFrame(for: friend.id)` (`:366`), which inserts a cooldown
bypass and calls `tryConnectKnownPeerIfNeeded` (`LinkUpBLEManager.swift:217-233`).
A peer is only connectable once it has been *discovered and its `IDENTITY` read*
(`LinkUpBLEManager.swift:408-414` fills `latestPeripheralIdByUserId`, then
`tryConnectKnownPeerIfNeeded` at `:631-640`); discovery is foreground-only
(`LinkUpBLEManager.swift:22`, `:160`).

Delivery is not required for receipt: `processDeliveredFrame` accepts an inbound MSG
regardless of pairing (`AppState.swift:274-297`).

### 1.6 Error branches and what the user sees

`describeQRError` (`AppState.swift:454-472`) maps each case to one string:

| Branch | Source line | String shown |
|---|---|---|
| no `://`, no `?`, empty query, part without `=`, key missing | `:198-210`, `:318-322` | `Invalid LinkUp URI format.` |
| scheme ≠ `linkup` | `:201` | `Unsupported URI scheme '<x>'. Expected linkup://.` |
| host ≠ `pair`/`org` | `:266` | `Unknown linkup:// action '<x>'.` |
| `v` ≠ `1` | `:217` | `Unsupported QR version v=<x>. Only v=1 is supported.` |
| `v`/`id`/`n`/`kid`/`pk`/`l` absent | `:214,222,232,241,245,252` | `Missing required QR parameter '<p>'.` |
| bad `id`/`n`/`kid`/`pk`/`l` | `:229,238,243,249,261` | `Invalid value for QR parameter '<p>'.` |

Where that string lands: **only inside the pairing sheet** (`MessagesView.swift:326`,
`feedbackMessage`). The success banner is `statusBanner` (`:437`), rendered in the Messages
list *only when the friend list is non-empty* (`MessagesView.swift:15-25`). The deep-link
path discards its `Result` (`AppState.swift:423-426`) and never shows `errorMessage`
anywhere in the UI — see F-05.

---

## 2. Failure modes, ranked by likelihood on real hardware

> **STATUS AS OF R2:** of the fourteen modes below, F-01, F-03, F-10 and F-12 are **fixed** on
> main, F-11 and F-13 **changed shape** (pair is now `v=1|v=2`), and F-02/F-06/F-07/F-08/F-09
> remain **open**. §8 is the current table; this section keeps the original reasoning.

Ranking = (probability a real iPhone user hits it) × (silentness). Each row states its own
evidence class.

---

### F-01 — **Blocker** — iOS has no QR scanner; "QR pairing" is a paste box

**Measured.** There is no capture/barcode code in the iOS target (§1.2, enforced by
`Guard F-01`), yet the feature is presented as scanning in three places:

* toolbar `Label("Pair QR", systemImage: "qrcode")` and empty-state
  `Label("Pair Friend via QR", systemImage: "qrcode")` — `MessagesView.swift:44`, `:71`;
* `NSCameraUsageDescription: LinkUp uses the camera to scan friend pairing and organizer
  key QR codes.` — `ios/project.yml:27` (declared, never triggered: no camera API exists);
* the demo script's Phone C capability list says **"QR Scanner"** and beats it on stage:
  `docs/DEMO.md:19` and `docs/DEMO.md:105` — *"`0:24`: Phone C scans Phone A's QR … `"Alex"`
  appears immediately in C's Friend List"*, where Phone C is the iPhone (`DEMO.md:7`).
  `docs/DEMO.md:51` even pre-flights "iOS Bluetooth, Location/Heading, **Camera**".

**Mechanism.** Inbound pairing requires the user to obtain the friend's `linkup://pair…`
string out-of-band (copy/paste, or type ~45 characters) — see §1.2.

**Reproduce by hand (iPhone, no build needed to predict):** Messages tab → **Pair QR** →
the sheet shows *your* QR and a text field; there is no viewfinder, no camera permission
prompt. Attempt the `0:24` demo beat as written: impossible on the iOS side.

**Test coverage.** Machine-checked source guard (`Guard F-01`, 2 assertions). Cannot be
tested further without a device.

**Why this is very likely the user's vague report.** Every other mode below is a
consequence of, or a complication on top of, "the scan I was promised does not exist".
F2-01 (`docs/TEST_MATRIX.md:95`) has never been run — the run table above it still marks
both `And ↔ iOS` direct-pairing rows `Pending` (`TEST_MATRIX.md:64-65`) — and its step 3 is
literally "Mutually scan QR codes" with "Camera permission ON" on both phones, so that row
cannot be executed as written against an iOS phone.

---

### F-02 — **High** — One-way pairing is invisible: messages arrive and are never shown

**Measured (code).** Inbound MSGs are appended to `messages` with no pairing check
(`AppState.swift:274-297`), but the Messages tab renders only `pairedFriends`
(`MessagesView.swift:27-36`) and each thread filters by friend id
(`AppState.messages(for:)`, `AppState.swift:370-375`). There is no "unknown sender" list
anywhere (`Guard F-05`).

**Mechanism.** Because iOS cannot scan (F-01), an iOS↔iOS pair needs manual typing in both
directions. Whenever one side is missing (the common case: the friend pasted your URI, you
never added theirs), the other phone receives the MSG frames, stores them, and shows
nothing at all — no row, no badge, no error. The sender, meanwhile, sees a message that
never gets a RECEIPT.

**Reproduce by hand:** pair A→C only (C pastes A's URI; A never adds C). From A send
`"hi C"`. C's Messages list is unchanged; C cannot reply because C has no thread.

**Test coverage.** `Guard F-05` pins the "stored but unlisted" property. Device repro
required for the full user-visible effect.

---

### F-03 — **High** — Self-pair: pairing your own QR is the easiest thing to do on iOS

**Measured.** No self-guard at any layer:
`IdentityCodec.swift:222-238` accepts any valid `id`;
`AppState.addOrUpdateFriend` (`:474-482`) does not compare with `ownUserId`;
`RelayEngine.originateMessage` (`RelayEngine.swift:272-284`) does not reject `dst == src`.
Meanwhile `handlePeerDiscovered` *does* ignore your own id (`AppState.swift:213`), so you
never appear on your own radar.

**Mechanism.** On the iOS pairing sheet the only pairing affordance is a text field placed
directly **under your own QR code and its "Copy Pairing URI" button**
(`MessagesView.swift:258-282`). The natural self-test — "does pairing work? let me try with
this string I can see" — permanently adds *you* to your friend list. Every message sent to
that entry is queued forever: the only peer that could deliver it is yourself, which
`handlePeerDiscovered:213` excludes from discovery. The only signal is the per-bubble
glyph, which stays a grey clock and never turns into the green check
(`MessagesView.swift:179-181`); there is no error text, no reason and no timeout.

**Reproduce by hand:** Pair sheet → **Copy Pairing URI** → paste into the field →
**Import URI** → "Paired with <your own name>" appears; you are listed as your own friend
and your own messages never deliver. (Android behaves the same: `PeerSessionRegistry.kt:158-160`.)

**Test coverage.** `Pin D5` + Swift `testPinSelfPairPayloadIsAccepted`, `Guard F-04`.

---

### F-04 — **High** — Green "Paired" with Bluetooth off, and no delivery feedback

**Measured.** The pairing path performs no BLE work at all (§1.5); it writes the friend
record and returns success (`AppState.swift:437-440`). BLE state only matters later, at
`notifyNewEligibleFrame`/`tryConnectKnownPeerIfNeeded`
(`LinkUpBLEManager.swift:217-233`; the connect pass is guarded on
`centralManager.state == .poweredOn`, `:631-640`). Nothing surfaces "queued, no radio" to
the user: `sendMessage` returns `true` once the frame is encoded (`AppState.swift:335-368`).

**Mechanism.** Pair with BT off (or BT-permission denied, or app backgrounded —
discovery is foreground-only, `LinkUpBLEManager.swift:160`): the sheet shows a green
`Paired with …`, the friend row shows no distance, and messages sit undelivered — the bubble keeps the
grey clock (`MessagesView.swift:179-181`) with no error text and no timeout. Users read this as "QR pairing didn't work".

**Reproduce by hand:** Settings → Bluetooth off → paste a friend's URI → Import → green
banner → open thread → send → the bubble shows the grey clock forever, with no error and no reason.

**Test coverage.** Reasoning from code only; no device test.

---

### F-05 — **Medium-High** — A failing deep link (and a successful one) is silent

**Measured.** `.onOpenURL` (`LinkUpApp.swift:29-31`) → `handleIncomingURL`
(`AppState.swift:423-426`) ignores the returned `Result`; failures set `errorMessage`,
which is rendered **only** inside the pairing sheet (`MessagesView.swift:326`). A
*successful* deep link sets `statusBanner`, which is rendered only when
`pairedFriends` is non-empty (`MessagesView.swift:15-25`) — true after the first pair, so
success is at least visible; failure is not visible anywhere.

**Also measured:** no Associated Domains entitlement exists (`grep -n entitlements ios/`
is empty; `project.yml` has no `entitlements:` block), so an `https://` pairing link can
never open the app; only the custom `linkup://` scheme is registered
(`project.yml:30-34`). Most chat apps do not linkify a custom scheme, so in practice the
link is dead text and the user must copy-paste (§1.2).

**Inferred (not run):** a `linkup://` string whose `n=` contains a raw `%` (e.g. `n=100%`)
makes `URL(string:)` return `nil` on the receiving side, so the deep link never arrives.
The paste path is unaffected. I could not execute Foundation to confirm; treat as a
hypothesis to check with one line in a playground.

**Test coverage.** None possible without a device/simulator; listed under "not tested".

---

### F-06 — **Medium** — iOS accepts a blank display name; Android rejects it (measured divergence D1)

**Measured (§7.2, M-14/M-18).** iOS:

```swift
// IdentityCodec.swift:234-238
guard let decodedName = rfc3986PercentDecode(rawName),
      !decodedName.isEmpty,
      decodedName.utf8.count <= BLEConstants.maxDisplayNameBytes else {
    throw QRPayloadError.invalidParameter("n")
}
```

Android:

```kotlin
// QrPayloadCodec.kt:93-97
val name = rfc3986Decode(rawName)
    ?: return QrParseResult.Error("Invalid percent-encoding in 'n'")
if (name.isBlank()) {
    return QrParseResult.Error("Display name 'n' must not be empty")
}
```

`n=%20%20` → iOS stores a friend literally named `"  "`; Android raises an error. Same for
`n=%E3%80%80` (ideographic space). `StrictnessAndWidgetStoreTest.kt:64` asserts the Android
behaviour; **iOS has no equivalent test**. Effect: an empty-looking friend row, and a
cross-platform behaviour split for the same payload. Severity is medium only because the
payload is unusual (needs a hand-made QR or an over-eager encoder).

**Test coverage.** `Pin D1` (node) + Swift `testPinWhitespaceOnlyDisplayNameIsAccepted`.

---

### F-07 — **Low-Medium** — A raw (un-encoded) astral character in `n=` is corrupted to `"??"` on Android, preserved on iOS (divergence D2)

**Measured (§7.2, M-05).** iOS copies UTF-8 bytes through
(`IdentityCodec.swift:294-316`). Android walks **UTF-16 code units** and re-encodes each one
(`QrPayloadCodec.kt:162-…`):

```kotlin
val utf8 = ch.toString().toByteArray(Charsets.UTF_8)   // lone surrogate -> '?' (0x3F)
```

So `n=🎵` yields `🎵` on iOS and `??` on Android — silently, no error. Unreachable from
either app's own encoder (both percent-encode first: §1.1), reachable from a hand-edited
payload, a third-party generator, or a future encoder bug. Also the reason every QR test
vector must percent-encode non-ASCII.

**Test coverage.** `Pin D2`.

---

### F-08 — **Low** — Organizer `kid` accepts a sign on Android only (divergence D3)

**Measured (§7.2, M-49/M-52).** iOS requires an ASCII-digit-only string
(`IdentityCodec.swift:241-243`); Android uses `toIntOrNull()` (`QrPayloadCodec.kt:108`),
i.e. `Integer.parseInt` semantics, which accepts `+5` → 5 and `-0` → 0. `linkup://org?v=1&kid=+5&…`
is rejected on iOS ("Invalid value for QR parameter 'kid'.") and accepted as key 5 on
Android. Organizer keys are not the pairing path; low severity, but it is a payload both
platforms must agree on.

**Test coverage.** `Pin D3`.

---

### F-09 — **Low** — Encoding asymmetry: iOS does not trim the display name, Android does (divergence D4)

**Measured (§7.3, E-02/E-03).** iOS `encodeURI` truncates but never trims
(`IdentityCodec.swift:182-194`); Android `encodeFriendPair` does
(`QrPayloadCodec.kt:36`: `truncateUtf8AtCodePoint(displayName.trim())`). For the name
`"Alex "`: iOS emits `n=Alex%20`, Android emits `n=Alex`. Both parse fine, so this is not a
field failure — but it breaks "same input, same QR" for golden vectors and any offline
transfer of a profile. Currently unreachable through the iOS UI because
`updateDisplayName` trims first (`AppState.swift:125`); it *is* reachable for values loaded
by `loadOrCreateDisplayName` (`AppState.swift:504-513`), which truncates but does not trim.

**Test coverage.** `Pin D4` + Swift `testPinEncodeDoesNotTrimDisplayName`.

---

### F-10 — **Low** — `+` in place of `%20` is accepted as a literal plus by both platforms (divergence D6)

**Measured (§7.2, M-46).** `n=Alex+Doe` → `"Alex+Doe"` on iOS *and* Android. SPEC §8 says
space is `%20`, never `+`, and `TEST_MATRIX.md:95` lists "`+` in place of `%20`" as a
malformed input to try — but neither platform errors, both silently mangle the name. At
least the behaviour is symmetric, so a friend's name is consistently wrong rather than
half-wrong.

**Test coverage.** `Pin D6`.

---

### F-11 — **Info** — Old/new build version mismatch is handled correctly (and cannot be "fixed" in the frame codec)

`v` other than `"1"` → `unsupportedVersion` with a precise, user-visible message
(`IdentityCodec.swift:214-218`, `AppState.swift:464-465`). Measured for `v=2`, `v=01`,
`v=1.0`, `V=1` (§7.2). Android agrees on all of them. The remaining risk is procedural: a
`v` bump would require both platforms and the QR fixtures to move together — which is what
`fixtures/qr-v1.json` now makes checkable.

**Test coverage.** `Parity` rows M-29…M-33, fixtures `qr-12`…`qr-15`, Swift
`testContractVersionGate`.

---

### F-12 — **Medium** — Nothing can undo a bad pairing (no removal, no cap)

**Measured.** No `onDelete` / `swipeActions` / `unpair` / `removeFriend` anywhere in
`ios/` (`Guard F-12`). Re-importing the same `user_id` only rewrites the name
(`AppState.swift:476`). There is no friend-count cap in either platform (so the
"phone already has 200 friends" mode is *not* a crash path — it just grows a
`UserDefaults` JSON blob, `AppState.swift:515-526`).

**Mechanism.** Every bad state above (self-pair F-03, wrong-venue friend, mistyped id) is
permanent for the life of the install, and cannot be cleared by the user — only by
reinstalling. That is why this is medium rather than cosmetic: it converts each of the
other modes into an unrecoverable one in the field, and blocks QA from re-testing cleanly
without a reinstall.

**Test coverage.** `Guard F-12`.

---

### F-13 — **Info** — Different venue / different festival

The payload carries only `(user_id, name)` (`docs/SPEC.md:237`; encode template
`IdentityCodec.swift:187`). There is no venue, event, expiry or organizer binding, so a
`linkup://pair` QR works in every venue by design and the friend record never expires.
"QR for a different venue" is therefore *not* a failure mode on iOS — it is an accepted
consequence of the SPEC, and worth knowing before anyone "fixes" it by adding a field to
the payload (which would break §8.1 for both platforms).

---

### F-14 — **Info / N-A on iOS** — camera-specific modes do not exist on iOS

Since there is no camera path (F-01), all of these are **Android-side only** and cannot
occur on an iPhone:

| Mode from the brief | iOS |
|---|---|
| autofocus hunts / macro blur | N/A — no capture session |
| low light, noisy frames | N/A |
| mirrored / flipped front camera | N/A |
| scanning a screenshot or a photo of a screen | N/A (but see below) |
| camera permission denied mid-scan | N/A — `NSCameraUsageDescription` is never requested |
| Bluetooth off *mid-scan* | N/A for the scan itself; relevant at delivery (F-04) |
| app backgrounded during scan | N/A for the scan; BLE stops in background (`LinkUpBLEManager.swift:160`) |
| wrong QR in frame / multiple codes | N/A |

A **screenshot is still the practical way** to move a pairing URI between iOS phones:
the sheet renders the QR plus selectable URI text (`MessagesView.swift:258-282`), so
"AirDrop the screenshot" works on iOS today, while "scan the screen" does not.

---

## 3. Ranked summary

| # | Mode | Severity | Evidence | iOS test |
|---|---|---|---|---|
| F-01 | No QR scanner on iOS (paste-only), but UI/demo promise scanning | Blocker | measured (source + `Guard F-01`) | guard |
| F-02 | One-way pair → inbound MSGs stored but never shown | High | measured (code) | `Guard F-05` |
| F-03 | Self-pair accepted; own messages queue forever | High | measured (code) + `Pin D5` | pin |
| F-04 | Green "Paired" with BT off / no delivery feedback | High | measured (code) | — |
| F-05 | Deep-link import failure is invisible; no universal links | Med-High | measured + 1 inferred | — |
| F-06 | iOS accepts blank `n=`, Android rejects (D1) | Medium | measured replay | `Pin D1` |
| F-07 | Raw astral char in `n=` → `"??"` on Android (D2) | Low-Med | measured replay | `Pin D2` |
| F-08 | `kid=+5`/`-0` accepted on Android only (D3) | Low | measured replay | `Pin D3` |
| F-09 | iOS encode doesn't trim, Android does (D4) | Low | measured replay | `Pin D4` |
| F-10 | `+` accepted as literal plus on both (D6) | Low | measured replay | `Pin D6` |
| F-11 | `v` gate is correct; keep QR `v` distinct from frame version byte | Info | measured | fixtures |
| F-12 | No unpair / no cap | Medium | measured + `Guard F-12` | guard |
| F-13 | No venue binding (by design) | Info | SPEC §8.1 | — |
| F-14 | Camera modes N/A on iOS | Info | measured | guard |

---

## 4. Payload contract vs Android and `core/`

### 4.1 `core/` has no QR codec

`find core -type f` → `core/signal/{compass,hll,kalman,index,gen_parity}.mjs`,
`core/signal/signal.test.mjs`, two trace JSONs. The shared-format layer for QR exists only
as prose in `docs/SPEC.md:229-237` plus **two independent hand-written implementations**.
There was no shared QR fixture set either: `fixtures/ble-v1.json` has keys
`spec_version, identity_value_hex, organizer_test_key, frames, sequences, chunk_transfers`
— no QR section — even though the repo has a working cross-language fixture discipline
(`fixtures/test_vectors.py`, `fixtures/generate.py --check`, both run in CI). That gap is
the structural reason eight divergences could sit in the tree unnoticed:

* **Fixtures added by this audit:** `fixtures/qr-v1.json` — 30 decode vectors + 6 encode
  vectors, hand-declared expectations, neutral `reason` tokens, replayed by
  `tools/qr-audit/qr-pairing.test.mjs` (both codecs) and by
  `ios/LinkUpTests/QRPairingAuditTests.swift` (real Swift, in CI).

### 4.2 Agreement (the contract is mostly sound — measured, 49 of 55 decode inputs)

Canonical payloads, `%20` vs `+`, literal `%25`, encoded `=`, extra parameters, duplicate
keys (last wins, both), 32/33-byte boundaries, multi-byte percent-encoded names, padding
and newlines around the URI, missing `?`, empty query, trailing `&`, field without `=`,
uppercase scheme, single slash, unknown host, `v` gate, uppercase/short/reserved/counterfeit
`id`, missing/empty `n`, truncated escape, bare `%`, overlong UTF-8, raw `&`, and the
whole §8.2 organizer happy path all agree — see §7.2.

### 4.3 The eight asymmetries (each measured in §7.2/§7.3)

| # | Payload | iOS | Android |
|---|---|---|---|
| D1 | `n=%20%20` | ACCEPT `"  "` | REJECT `Display name 'n' must not be empty` |
| D1b | `n=%E3%80%80` | ACCEPT `"　"` | REJECT (same) |
| D2 | `n=🎵` (raw) | ACCEPT `"🎵"` | ACCEPT `"??"` ← silent corruption |
| D3 | `kid=+5` | REJECT | ACCEPT key 5 |
| D3b | `kid=-0` | REJECT | ACCEPT key 0 |
| D5 | `l=%20` (blank label) | ACCEPT `" "` | REJECT `Organizer label 'l' must not be empty` |
| D4 | encode name `"Alex "` | `n=Alex%20` | `n=Alex` |
| D4b | encode name `" Alex"` | `n=%20Alex` | `n=Alex` |

Direction of risk: **none of these makes an iOS-generated QR unparseable on Android** for
well-formed output (iOS always percent-encodes, and Android's decoder is the defensive one:
`DecodeHintType.CHARACTER_SET = "UTF-8"` at `QrScanActivity.kt:51-56`). The asymmetries are
all in *accepting sloppy input*: two of them (D1, D5) mean a payload Android rejects is
silently accepted on iOS; one (D2) means a payload iOS reads correctly is silently
corrupted on Android; two (D4) mean the same human name produces different QR text
depending on which phone generated it.

---

## 5. What alex needs (evidence-driven, not prescriptive)

1. **Decide the product question first** (F-01): add a scanner
   (`AVCaptureMetadataOutput` or `DataScannerViewController`) or make the UI/handback
   honest (`docs/DEMO.md:19,105`, `docs/TEST_MATRIX.md:95` both assume a scan on iOS
   today). Everything else is smaller than this.
2. If a scanner lands: decode with `linkup://` only, feed the **exact** string to
   `handleURIString` (it already trims, `AppState.swift:432`), and show failures where the
   user is looking — today `errorMessage` only renders inside the sheet
   (`MessagesView.swift:326`), which is the F-05 hole.
3. `addOrUpdateFriend` should reject `userId == ownUserId` (F-03) with the same visible
   error path as other rejects; `originateMessage`'s tolerance of `dst == src`
   (`RelayEngine.swift:272-284`) is what makes self-pair permanently undeliverable.
4. Align the name rules across platforms: reject blank/whitespace-only `n` on iOS
   (F-06), and consider trimming in `encodeURI` (F-09). `fixtures/qr-v1.json` +
   `tools/qr-audit/qr-pairing.test.mjs` will tell you immediately if Android disagrees.
5. Keep QR `v=1` and the BLE frame version byte (`BLEConstants.swift:32`) out of each
   other's way in the fix (F-11).
6. Consider an unpair affordance (F-12): without one, every QA pass on a paired phone
   needs a reinstall.

---

## 6. Tests delivered

### 6.1 Files

| File | What it is | Executed by me? |
|---|---|---|
| `tools/qr-audit/ios_qr.mjs` | line-by-line transcription of `IdentityCodec.swift` §8 (every branch cites its source line) | yes (via node) |
| `tools/qr-audit/android_qr.mjs` | line-by-line transcription of `QrPayloadCodec.kt` | yes |
| `tools/qr-audit/qr-audit.mjs` | differential report: 55 decode inputs + 8 encode inputs | yes |
| `tools/qr-audit/qr-pairing.test.mjs` | `node --test`, 108 assertions: transcription fidelity vs committed native tests, SPEC contract, 42-row parity matrix, 6 divergence pins, fixture replay, 6 source guards | yes |
| `fixtures/qr-v1.json` | shared golden vectors (30 decode, 6 encode) — the missing QR analogue of `ble-v1.json` | yes (replayed) |
| `ios/LinkUpTests/QRPairingAuditTests.swift` | XCTest against the **real** Swift code: fixture replay + contract + 3 pins | **no — no swiftc/xcodebuild here; first run in CI job `ios`** |

### 6.2 Real output

```
$ node --test tools/qr-audit/qr-pairing.test.mjs
# tests 108
# pass 108
# fail 0
# duration_ms 258
```

```
$ node tools/qr-audit/qr-audit.mjs | tail -3
55 inputs, 6 divergent.
8 encode inputs, 2 divergent.
TOTAL divergent inputs: 8
```

Full matrix: §7.2 / §7.3.

### 6.3 How to run

```bash
export TMPDIR=$HOME/.cache/tmp            # /tmp is full on the audit host
node --test tools/qr-audit/qr-pairing.test.mjs   # gate
node tools/qr-audit/qr-audit.mjs                 # evidence report (always exit 0)

# iOS-side (needs macOS + Xcode; this is what CI runs):
cd ios && xcodegen generate
xcodebuild -project LinkUp.xcodeproj -scheme LinkUp \
  -destination 'platform=iOS Simulator,name=iPhone 15' CODE_SIGNING_ALLOWED=NO test
```

Not wired into CI: adding `node --test tools/qr-audit/qr-pairing.test.mjs` to
`.github/workflows/ci.yml` (one line under the `fixtures` job) would make the parity gate
run on every push. I left `ci.yml` untouched to avoid colliding with other lanes.

### 6.4 Reading the node suite

* `Fidelity…` — the transcription reproduces expectations already committed in the Swift
  and Kotlin suites. This is what makes the divergence report credible.
* `Contract…` / `Fixture contract…` / `Parity…` — must stay green before and after the fix.
* `Pin D1…D6` — deliberately assert **today's wrong behaviour**; each names the finding it
  pins, so when the fix lands the failure tells you which finding to update.
* `Guard F-01…F-12` — source-level guards; if one fails, this document is stale.

---

## 7. Appendix — commands and raw output

### 7.1 Environment (why nothing Swift ran here)

```
$ for c in swift swiftc xcodebuild python3 node kotlinc java gradle xcodegen; do printf "%-10s " $c; command -v $c || echo MISSING; done
swift      MISSING
swiftc     MISSING
xcodebuild MISSING
python3    /usr/bin/python3      (3.15.2)
node       /usr/bin/node         (v22.23.4)
kotlinc    MISSING
java       /usr/bin/java
gradle     MISSING
xcodegen   MISSING
Linux zephyrus-teodor 7.3.8-300.tobor.fc45.x86_64
```

### 7.2 Decode matrix (55 inputs) — complete

```
AGREE   M-01 SPEC §8.1 example                   iOS ACCEPT "Alex!"        And ACCEPT "Alex!"
AGREE   M-02 %20 space                           iOS ACCEPT "Alex Doe!"    And ACCEPT "Alex Doe!"
AGREE   M-03 multi-byte name                     iOS ACCEPT "Ana Ștefan"   And ACCEPT "Ana Ștefan"
AGREE   M-04 raw (unencoded) BMP non-ASCII       iOS ACCEPT "Ana Ștefan"   And ACCEPT "Ana Ștefan"
DIVERGE M-05 raw (unencoded) astral emoji        iOS ACCEPT "🎵"           And ACCEPT "??"
AGREE   M-06 literal %25                         iOS ACCEPT "100%"         And ACCEPT "100%"
AGREE   M-07 encoded = in name                   iOS ACCEPT "A=B"          And ACCEPT "A=B"
AGREE   M-08 unknown extra parameter             iOS ACCEPT "Alex"         And ACCEPT "Alex"
AGREE   M-09 duplicate n (last wins)             iOS ACCEPT "Second"       And ACCEPT "Second"
AGREE   M-10 name exactly 32 bytes               iOS ACCEPT               And ACCEPT
AGREE   M-11 name 33 bytes                       iOS REJECT n             And REJECT 1..32
AGREE   M-12 8 emoji = 32 bytes                  iOS ACCEPT               And ACCEPT
AGREE   M-13 padded/newline-wrapped URI          iOS ACCEPT "Alex!"        And ACCEPT "Alex!"
DIVERGE M-14 n=%20%20                            iOS ACCEPT "  "           And REJECT blank
AGREE   M-15 n=   (raw spaces)                   iOS REJECT n             And REJECT blank
AGREE   M-16 n=Alex%20 (trailing space)          iOS ACCEPT "Alex "        And ACCEPT "Alex "
AGREE   M-17 n=Alex%0ABob                        iOS ACCEPT "Alex\nBob"    And ACCEPT "Alex\nBob"
DIVERGE M-18 n=%E3%80%80 (ideographic space)     iOS ACCEPT "　"            And REJECT blank
AGREE   M-19 linkup://pair/?…                    iOS REJECT unknown host  And REJECT unknown host
AGREE   M-20 linkup://pair (no query)            iOS REJECT invalid URI   And REJECT missing query
AGREE   M-21 linkup://pair?                      iOS REJECT invalid URI   And REJECT missing query
AGREE   M-22 trailing &                          iOS REJECT invalid URI   And REJECT malformed
AGREE   M-23 field without =                     iOS REJECT invalid URI   And REJECT malformed
AGREE   M-24 LINKUP:// (uppercase)               iOS REJECT scheme        And REJECT scheme
AGREE   M-25 linkup:/pair (single slash)         iOS REJECT invalid URI   And REJECT scheme
AGREE   M-26 linkup://?… (empty host)            iOS REJECT unknown ''    And REJECT missing query
AGREE   M-27 linkup://friend?…                   iOS REJECT unknown host  And REJECT unknown host
AGREE   M-28 name containing http://             iOS ACCEPT "http://x"     And ACCEPT "http://x"
AGREE   M-29 v=2                                 iOS REJECT version       And REJECT version
AGREE   M-30 v=01                                iOS REJECT version       And REJECT version
AGREE   M-31 v missing                           iOS REJECT missing v     And REJECT missing v
AGREE   M-32 V=1 (uppercase key)                 iOS REJECT missing v     And REJECT missing v
AGREE   M-33 v=1&v=2                             iOS REJECT version       And REJECT version
AGREE   M-34 uppercase id                        iOS REJECT id            And REJECT id
AGREE   M-35 short id                            iOS REJECT id            And REJECT id
AGREE   M-36 id=000…0                            iOS REJECT id            And REJECT reserved
AGREE   M-37 id=fff…f                            iOS REJECT id            And REJECT reserved
AGREE   M-38 non-hex id                          iOS REJECT id            And REJECT id
AGREE   M-39 missing id                          iOS REJECT missing id    And REJECT missing id
AGREE   M-40 missing n                           iOS REJECT missing n     And REJECT missing n
AGREE   M-41 n=                                  iOS REJECT n             And REJECT blank
AGREE   M-42 n=Alex%2                            iOS REJECT n             And REJECT encoding
AGREE   M-43 n=100% (bare percent)               iOS REJECT n             And REJECT encoding
AGREE   M-44 n=%C0%AF (overlong UTF-8)           iOS REJECT n             And REJECT encoding
AGREE   M-45 n=A&B (raw ampersand)               iOS REJECT invalid URI   And REJECT malformed
AGREE   M-46 n=Alex+Doe                          iOS ACCEPT "Alex+Doe"     And ACCEPT "Alex+Doe"
AGREE   M-47 own id (self pair)                  iOS ACCEPT               And ACCEPT
AGREE   M-48 §8.2 organizer example              iOS ACCEPT kid=1         And ACCEPT kid=1
DIVERGE M-49 kid=+5                              iOS REJECT kid           And ACCEPT kid=5
AGREE   M-50 kid=007                             iOS ACCEPT kid=7         And ACCEPT kid=7
AGREE   M-51 kid=256                             iOS REJECT kid           And REJECT kid
DIVERGE M-52 kid=-0                              iOS REJECT kid           And ACCEPT kid=0
DIVERGE M-53 l=%20 (blank label)                 iOS ACCEPT " "           And REJECT blank
AGREE   M-54 pk uppercase                        iOS REJECT pk            And REJECT pk
AGREE   M-55 l missing                           iOS REJECT missing l     And REJECT missing l
```

### 7.3 Encode matrix (8 inputs)

```
AGREE   E-01 "Alex!"                 both: …&n=Alex%21
DIVERGE E-02 "Alex "                 iOS:  …&n=Alex%20        And: …&n=Alex
DIVERGE E-03 " Alex"                 iOS:  …&n=%20Alex        And: …&n=Alex
AGREE   E-04 "Alex  Doe"             both: …&n=Alex%20%20Doe
AGREE   E-05 40 ASCII bytes          both: truncated to 32 bytes
AGREE   E-06 9 emoji (36 bytes)      both: 8 emoji
AGREE   E-07 "100% Alex"             both: …&n=100%25%20Alex
AGREE   E-08 "A&B=C"                 both: …&n=A%26B%3DC
```

### 7.4 Source-level greps behind the headline findings

```
$ grep -rn "AVCapture\|AVFoundation\|DataScanner\|VNDetectBarcodes\|CIDetector" ios/
(no matches)                              # F-01: no scanner

$ grep -rn "CIFilter\|CoreImage" ios/
ios/LinkUp/Views/MessagesView.swift:1:import CoreImage
ios/LinkUp/Views/MessagesView.swift:357:        let filter = CIFilter.qrCodeGenerator()   # generation only

$ grep -rn "onDelete\|swipeActions\|removeFriend\|deleteFriend\|unpair" ios/
(no matches)                              # F-12

$ grep -rn "entitlements\|associated-domains" ios/
(no matches)                              # F-05: no universal links

$ grep -rn "LOW-2\|mutual" docs/ ios/ android/ core/
docs/SPEC.md:237: … Pairing is mutual: each phone scans the other's …
ios/LinkUp/Models/AppModels.swift:3: /// A mutually paired friend stored locally
                                          # F-01/§1.3: "mutual" is prose, not protocol
```

---

## 8. Revision R2 — re-verification against main after `fix/qr-pairing`

### 8.0 Why this section exists

Revision R1 was measured at `b6531f2`. While R1 was being written, `fix/qr-pairing`
(`e990254`, merged as `719da31`) landed on main and changed the audited surface
fundamentally: it added a real iOS camera scanner, a LOW-2 pairing state machine, and a new
`linkup://pair?v=2` payload carrying key material. Leaving R1 as-is would have produced a
confidently wrong report, so every R1 claim was re-checked against
`origin/main@5f5b49a` (my branch `qr-audit-ios` = `5f5b49a` + this audit's commits).

Method is unchanged: read the code, replay the codec, run the tests. And the same hard
limit applies — **no Swift or Kotlin was compiled or executed here** (§0.1). The R1
artifacts were re-pointed at the new code rather than trusted:

| Artifact | R1 (b6531f2) | R2 (5f5b49a) |
|---|---|---|
| `tools/qr-audit/ios_qr.mjs` | v1-only codec, no app-level refusal | v1+v2 codec, base64url, own-QR + keyless-v1 refusal (`handleScannedQRURI`) |
| `tools/qr-audit/android_qr.mjs` | v1-only codec | v1+v2 codec, base64url, raw-whitespace rule, `importQrUri` decisions |
| `fixtures/qr-v1.json` | 30 decode / 6 encode, **v1 only** — blind to the new format | 41 decode / 7 encode, v1 **and** v2, org v1-only |
| `tools/qr-audit/qr-pairing.test.mjs` | 108 assertions | 132 assertions |
| `ios/LinkUpTests/QRPairingAuditTests.swift` | v1 fixture replay | v1+v2 fixture replay + R2 pins |

The fixture blindness is worth calling out as its own lesson: R1 shipped a shared QR contract
file that could not see a payload-version bump. Any change to `v` must now touch
`fixtures/qr-v1.json` in the same commit — that is what makes the file a gate instead of
decoration.

### 8.1 New contract (measured, current main)

`linkup://pair?v=2&id=<16 lowercase hex>&n=<percent-encoded name>&pk=<43 b64url>&ik=<43 b64url>&t=<22 b64url>`

* iOS encode/decode: `ios/LinkUp/Protocol/IdentityCodec.swift:243-249` (encode),
  `:282-334` (decode); `pk` = X25519 public (32 B), `ik` = Ed25519 public (32 B),
  `t` = 16 B single-use token; all unpadded base64url, **canonical** (a non-canonical
  trailing pad bit is refused: `:56-80`).
* Android: `android/…/protocol/QrPayloadCodec.kt` `encodeFriendPairV2` / `parsePair(version=2)`,
  `decodeStrictBase64Url` (same canonical rule).
* `org` stays `v=1` on both (`IdentityCodec.swift:341-343`, `QrPayloadCodec.kt:125-128`).
* App layer refuses a **v1** `pair` QR outright — it carries no LOW-2 key material, so adding
  that friend would create a keyless record: iOS `AppState.swift:3126-3136`, Android
  `QrScanPolicy.kt` + `LinkUpBleService.kt:2089`, both wording it "Ask your friend to update LinkUp."
  and "That's your own LinkUp QR code.".
* **Consequence for R1's v1 findings:** because both apps now refuse *every* v1 QR, the R1
  codec divergences in the v1 branch (blank name, raw astral char, `kid=+5`) no longer reach a
  user through a scanned v1 code — they survive only on the v2 path, which is the path that
  matters. §8.3 re-measures them there.

### 8.2 Status of the R1 findings (re-measured, with evidence at main)

| R1 | Finding | Status at main | Evidence |
|---|---|---|---|
| F-01 | No iOS QR scanner; paste-only | **FIXED** | `ios/LinkUp/Views/QRScannerView.swift:436` `AVCaptureSession`; parse delegated to `AppState.handleScannedQRURI` (`:356`); `Guard F-01` asserts it |
| F-02 | Inbound MSG from an unpaired sender is stored but never listed | **OPEN** | inbound MSG appended at `AppState.swift:2126-2145`; rows come only from paired friends (`Models/ConversationList.swift:19-26`, `MessagesView.swift:107`); at most a system notification (`notifyIncomingMessage`), no thread to open |
| F-03 | Self-pair accepted, undeliverable forever | **FIXED** | own-QR refusal `AppState.swift:3130-3136` (v1) and `:3139-3143` (v2); Android parity `LinkUpBleService.kt:2089`; wording pinned by `Guard F-03` |
| F-04 | Green "Paired" with BT off | **CHANGED → weaker** | pairing now needs BLE (FRIEND_REQ/ACK/CONFIRM), so a BT-off phone fails the handshake instead of silently writing a friend; the remaining risk is timeout UX (`PairingEngine.outboundAckTimeoutSec = 30`). Untested on a device. |
| F-05 | Deep-link import failure invisible | **PARTLY** | `QRScannerView` surfaces `QRScanError.message` in the scanner HUD; the `linkup://` deep-link path still only sets `errorMessage`. No associated-domains entitlement still (no universal links). |
| F-06 | Encoded blank display name accepted on iOS, refused on Android | **OPEN** | `IdentityCodec.swift` still `!decodedName.isEmpty`; `QrPayloadCodec.kt` `isBlank()`. Measured at v2: `B-06v2`, `B-07v2` (§8.4), pin P1/P1b |
| F-07 | Raw astral char in `n` corrupted to `??` on Android | **OPEN** | per-code-unit re-encode in `QrPayloadCodec.kt` `rfc3986Decode`; measured at v2: `B-11v2` (iOS `🎵` vs Android `??`), pin P2 |
| F-08 | `kid=+5` / `-0` accepted on Android only | **OPEN** | iOS requires ASCII digits (`IdentityCodec.swift:344-350`), Android `toIntOrNull()`; pin P3 |
| F-09 | iOS `encodeURI` does not trim, Android does | **OPEN** (now also on v2) | measured `G-02`, `G-03`, `G-10`; pin P4 |
| F-10 | `+` in place of `%20` accepted as literal | **FIXED** | both refuse a raw `+` in `n` (`IdentityCodec.swift:296-302`; `QrPayloadCodec.kt:133-135`); asserted as shared behaviour, fixture `qr-06` |
| F-11 | Version gate | **CHANGED** | `pair` accepts `v=1|v=2`, `org` only `v=1`; `v=2` without keys is `missingParameter("pk")`, not `unsupportedVersion` |
| F-12 | No unpair path | **FIXED** | `AppState.removeFriend(_:deleteMessages:)`, swipe actions + confirmation `MessagesView.swift:112,184-185,450-451`; `Guard F-12` |
| F-13 | No venue binding in the payload | **UNCHANGED** (by design) | `v=2` adds keys and a token, still no venue/event field |
| F-14 | Camera modes N/A on iOS | **OBSOLETE** | with a real scanner, autofocus/low-light/mirroring/screenshot modes now apply to iOS too — and are **untested by me** (no device, no Xcode) |

### 8.3 New findings in the v2 contract (all measured)

**N-01 — the raw-whitespace rule is stricter on Android than iOS.** iOS refuses only a raw
U+0020 and a raw `+` in `n` (`IdentityCodec.swift:296-302`: `!rawName.contains("+"), !rawName.contains(" ")`),
while Android refuses a raw `+` **or any** raw whitespace (`QrPayloadCodec.kt:133-135`:
`rawName.contains('+') || rawName.any { it.isWhitespace() }`). Measured: a raw TAB or newline
inside `n` is accepted by iOS and refused by Android (`B-04v2`, `B-05v2`). Same class of QR
produced on one platform behaves differently on the other. Pin P5.
*Severity: medium-low.* The name still renders, but a friend's row can contain a newline.

**N-02 — the rule reached the organizer branch, but only half of it.** *(Corrected in R3, §8.7:
R2 overstated this finding.)* The `org` branch **does** carry the raw `+`/U+0020 guard:
`IdentityCodec.swift:360-364` is `!rawLabel.contains("+"), !rawLabel.contains(" ")`, the same
predicate the `pair` branch applies to `n`. So `l=Main Stage` and `l=A+B` are **refused by iOS
as well** (`B-08`, `B-09` agree with Android). What genuinely differs is the same asymmetry as
N-01, now on the label: iOS refuses only U+0020 and `+`, Android refuses **any** raw whitespace
(`QrPayloadCodec.kt:188`), so a raw TAB or newline in `l` is accepted by iOS (`B-18`, `B-19`,
pin P8b). And a blank label written as `l=%20` decodes to `" "`, which passes iOS's
`!decodedLabel.isEmpty` but fails Android's blank check (`B-10`, pin P6).
*Severity: low* (organizer keys, not friend pairing), but it is the same contract — and one
predicate applied to both fields on both platforms closes N-01 and N-02 together.

**N-03 — nothing pins the v2 field set across platforms.** Both encoders emit
`pk, ik, t` in that order and both decoders are order-insensitive, but no fixture or test
asserted the field names/lengths before R2; `fixtures/qr-v1.json` (R1) was v1-only, so a
rename of `ik` would have passed CI on both platforms and only failed in the field. Now
covered by `qr-34`, `qr-35`…`qr-39`, `qr-enc-07` and `Guard R2`. Pin P7 documents that
parameter order remains unspecified.

### 8.4 Real output at main (R3, corrected)

```
$ node --test tools/qr-audit/qr-pairing.test.mjs
# tests 133
# pass 133
# fail 0        (54-row parity matrix, 41+7 fixture vectors, 9 pins, 7 guards)

$ node tools/qr-audit/qr-audit.mjs | tail -3
10 encode inputs, 3 divergent.
TOTAL divergent inputs: 11
   (61 app-level inputs, 8 divergent — header line of the same run)
```

The 11 divergent inputs, i.e. the complete open divergence surface of §8:

```
DIVERGE B-04v2  raw TAB in n (v2)            iOS ACCEPT "Alex\tBob"   And REFUSE raw whitespace   (N-01)
DIVERGE B-05v2  raw newline in n (v2)        iOS ACCEPT "Alex\nBob"   And REFUSE raw whitespace   (N-01)
DIVERGE B-06v2  encoded blank name (v2)      iOS ACCEPT "  "          And REFUSE blank name       (F-06)
DIVERGE B-07v2  encoded ideographic space    iOS ACCEPT "　"           And REFUSE blank name       (F-06)
DIVERGE B-10    blank org label              iOS ACCEPT " "           And REFUSE blank label      (N-02)
DIVERGE B-18    raw TAB in org label         iOS ACCEPT "Main\tStage" And REFUSE raw whitespace   (N-02)
DIVERGE B-19    raw newline in org label     iOS ACCEPT "Main\nStage" And REFUSE raw whitespace   (N-02)
DIVERGE B-11v2  raw astral char in n (v2)    iOS ACCEPT "🎵"          And ACCEPT "??"             (F-07)
DIVERGE G-02    v1 encode "Alex "            iOS n=Alex%20            And n=Alex                  (F-09)
DIVERGE G-03    v1 encode " Alex"            iOS n=%20Alex            And n=Alex                  (F-09)
DIVERGE G-10    v2 encode "Alex "            iOS n=Alex%20            And n=Alex                  (F-09)
```

`B-08` (raw space in the organizer label) and `B-09` (raw `+` in it) are **AGREE REFUSE**: R2
listed them as divergences because `tools/qr-audit/ios_qr.mjs` had dropped the guard that
`IdentityCodec.swift:360-364` does apply — see §8.7.

Everything else agrees, including the paths a demo actually walks: `A-01` v2 friend QR
(accept, token preserved), `A-02`/`A-04` own QR (both refuse, same words), `A-03` old-build
v1 QR (both refuse, "Ask your friend to update LinkUp."), `A-05` organizer QR (both accept),
and all 6 malformed-base64url shapes (`D-01`…`D-06`).

### 8.5 Still not tested (unchanged caveats, now with a scanner in scope)

* **No Swift/Kotlin compiled or executed here.** `ios/LinkUpTests/QRPairingAuditTests.swift`
  (R2 rewrite) and the Android `QrPairingFixTest.kt` were not run by me; CI job `ios`
  (`.github/workflows/ci.yml:39-58`) and the Android unit job are the first real executors.
* **No device, no Xcode, no camera**: the scanner's autofocus/low-light/mirroring behaviour,
  the camera-permission flow, QR print size/quiet zone, SAS prompt timing, and the BLE
  FRIEND_REQ/ACK/CONFIRM transcript under real radio conditions are all outside what I could
  measure. F-04/F-05 and the whole camera class remain device-only questions.
* **Gradle not run** (Java lane held by another agent), so the Android R2 transcription is
  validated against committed Kotlin expectations and shared fixtures, not against a build.

### 8.6 What is still worth doing (for alex / whoever lands the next pairing change)

1. Make the raw-whitespace rule identical on both sides — one predicate, applied to **both**
   `n` and `l`, on both platforms (N-01, N-02). Rejecting raw whitespace anywhere is the
   simpler contract; refusing only U+0020 invites exactly this class of drift.
2. Give iOS the blank-name check Android already has (F-06) — `isBlank` after percent-decoding.
3. Trim in `encodeURI` (F-09) so the same human name produces the same QR text on both phones.
4. Fix the per-code-unit re-encode in `QrPayloadCodec.rfc3986Decode` (F-07) — iterate code
   points, not UTF-16 units.
5. Keep `fixtures/qr-v1.json` in the same commit as any `v` change (N-03), and consider wiring
   `node --test tools/qr-audit/qr-pairing.test.mjs` into `.github/workflows/ci.yml` — one line,
   and it is the only gate that compares the two platforms against one contract.
6. F-02 is the one open user-facing hole left: an inbound message from an unpaired phone is
   stored, may notify, and has nowhere to be read.

### 8.7 R3 correction — R2 overstated N-02

R2 (`5fcbfce`) reported N-02 as "the raw-whitespace rule was never ported to the organizer
branch", with `B-08`/`B-09` as evidence that iOS accepts a raw space or `+` in `l`. That is
wrong against the same commit the rest of R2 measured. `IdentityCodec.swift:360-364` applies
exactly the same guard to `l` as to `n`:

```swift
guard !rawLabel.contains("+"),
      !rawLabel.contains(" "),
      let decodedLabel = rfc3986PercentDecode(rawLabel),
      !decodedLabel.isEmpty else {
    throw QRPayloadError.invalidParameter("l")
}
```

The source of the error was the audit harness, not the app: `tools/qr-audit/ios_qr.mjs`'s `org`
branch percent-decoded `l` and checked only for emptiness, silently omitting the guard it
transcribes correctly for `n` twenty lines above. A harness that under-checks its subject
manufactures divergences. It did, three times over: two spurious "DIVERGE" rows (`B-08`,
`B-09`) and one pin (`P8`) asserting the non-existent acceptance, which would have failed
loudly the moment anyone ran it against a real Swift build — the failure CI job `ios` would
eventually have produced.

Fixed here: `ios_qr.mjs` carries the guard; `P8` became a **guard** (both refuse); `P8b` pins
the divergence that actually exists (a raw TAB or newline in `l`, rows `B-18`/`B-19`); N-02 in
§8.3 and the §8.4 table now state the corrected finding. N-02's actionable residue is
unchanged and still worth doing: one whitespace predicate shared by `n` and `l` on both
platforms (§8.6 item 1).

Verified after the change, on this branch: `node --test tools/qr-audit/qr-pairing.test.mjs` →
`# tests 133 # pass 133 # fail 0`; `node tools/qr-audit/qr-audit.mjs` → `61 inputs, 8
divergent` + `10 encode inputs, 3 divergent` = `TOTAL divergent inputs: 11`.
