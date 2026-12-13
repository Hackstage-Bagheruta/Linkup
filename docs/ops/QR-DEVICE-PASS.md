# QR-DEVICE-PASS — the 10-minute two-phone pairing pass, and what is already proven in code

Task `46ddc776` (P0). Branch `fix/qr-device-pass`, based on `origin/feat/field-build-all` @ `7ef200e`.

This file has two jobs:

1. **A runbook.** Nine steps, both phones in hand, ~10 minutes, every step naming the exact screen,
   the expected result, and the defect it pins. Nothing in it needs a laptop, a cable or the network.
2. **A verdict record.** What is already proven by pure code/tests that came from *this* branch, what
   still needs two physical phones, and which known divergences are **still live** so a human is not
   surprised by them.

Do not merge `feat/ios-low2-pairing` (`db0db22`) to get this pass: it is 748 commits behind with
add/add conflicts, and nothing here depends on it.

---

## 0. Setup (60 s, once)

| | Android | iOS |
|---|---|---|
| Build | `android/app` from this branch (`assembleDebug`) | this branch, Xcode on a Mac (not buildable on Linux) |
| Permissions | Bluetooth ON, Camera allow, Location allow | Bluetooth ON, Camera allow |
| Pre-state | no friends paired (delete old pairs first) | same |
| Both phones | Airplane mode **ON**, then Bluetooth **ON** | same |

Airplane mode + Bluetooth is deliberate: it proves pairing does not need the network. If a step only
works with Wi-Fi on, that is a finding, not a flake.

Two phones minimum. Best coverage is **Android ↔ iPhone** (crossed platforms), then **Android ↔
Android**. The iOS-only rows of §4 can only be checked from an iPhone.

---

## 1. The runbook

Screen names are the literal labels in the app.

| # | Screen | Do | Expect | Pins |
|---|---|---|---|---|
| 1 | Android: **Conversations** toolbar → **My QR** (`MainActivity.kt:3122`, Pair & Keys sheet). iOS: **Conversations** → the pair sheet that draws your code (`MessagesView.swift:850`, `QRCodeImage`) | Show your own code on **both** phones | A scannable square QR on each, `linkup://pair?v=2…` in the paste field. No spinner, no “Bluetooth off” | Own-QR render; `v=2` is the only version generated (§8.1) |
| 2 | Android: Conversations → **Scan QR** (toolbar or empty-state CTA, `MainActivity.kt:3516-3522`). iOS: Conversations → **Scan code** (`MessagesView.swift:241`) | **Crossed scans:** A scans B, then B scans A **within 30 s**, neither confirming yet | Both phones show **“Add Friend?”** with the **same 6 digits** and the same `fp xxxxxxxx`. Different codes = fail | Crossed-scan tie-break: one transcript survives on both phones (lower `user_id` wins). Pinned purely by `QrPairingFixTest.crossedScansKeepOneTranscriptAndBothPhonesShowTheSameCode` (Android) / `testCrossedScansKeepOneTranscriptAndBothPhonesShowTheSameCode` (iOS) |
| 3 | same prompt | Tap **Codes Match** (iOS, `PairingPromptOverlay.swift:188`) / **Confirm** on the “Confirm friend: …” dialog (Android, `MainActivity.kt:4089`) on both | Both list each other under Conversations **and** Radar shows the friend. No “prompt busy” toast | SAS → `FRIEND_CONFIRM` → `RECEIPT` both ways (`Low2PairingV13Test` end-to-end cases, pure) |
| 4 | both re-scanned from scratch (delete the pair on both first) | **One-way:** only A scans B; A confirms; then B confirms | Same end state as #3. The phone that did **not** scan must still get the prompt | One-way A→B flow + out-of-order confirm hold (`pending_confirm`), pure-tested (`Low2PairingV13Test.timeoutsAndLegacyV1UpgradeWorkPerSpec`, `testEndToEndAConfirmsBeforeBOutOfOrderHoldAndReceipt`) |
| 5 | Conversations, friend already paired | **Re-scan an existing friend's QR** (no delete) | Still exactly **one** friend row; no duplicate, no second prompt that never resolves; chat history intact | `scanDecision` = `ALREADY_WAITING` / `ALREADY_RESPONDING`, so a second `FRIEND_REQ` cannot orphan the first ACK. Pinned by `scanDecisionGuardsDoubleScanAndScanningAFriendWhoIsAlreadyAddingYou` (Android) / `testScanDecisionGuardsDoubleScanAndScanningAFriendWhoIsAlreadyAddingYou` (iOS) |
| 6 | B's pair sheet | **Rotated code:** the 16-byte token has a 10-min TTL and there is **no user-facing rotate button** (`generateOrRotateQrToken` is called by the service), so leave B idle 10 min (or relaunch the sheet) and let the code change, then have A scan the new one | Still **one** friend on A, no second prompt stuck, Radar still shows B | §8.1 “re-scanning a rotated `v=2` QR updates `pk`/`ik` and resets the LOC counters” |
| 7 | Conversations, unpaired sender | **F-02:** pair A↔C, exchange one message, then **Remove friend** on A and choose **keep messages** | A shows an **“Unknown senders”** section row for C, read-only: **no composer, no send button**. The row must not silently disappear | F-02 unpaired-inbound path (`ConversationSorter`, `ConversationList.unknownSenders`; pure tests `UnknownSenderTest.kt`, `UnknownSendersTests.swift`) |
| 8 | same A, C's phone | **Deleted-friend resurrection:** with A still holding the removed C, have C open the app / send anything it has queued | C must **not** reappear as a friend on A, and no new C message may be accepted as a friend message. Re-adding requires a fresh scan | Removal wipes the paired keys (`PeerSessionRegistry.removeFriend`) and keeps the dedup set, so an old `FRIEND_REQ` replay hits `DUPLICATE`/`USED_TOKEN`; **no pure test asserts this end to end** — this step is the evidence |
| 10 | Conversations, after removing the friend in #7 | **Pair → unpair → pair again without wiping the app** (lead's regression): re-scan the same phones' codes and complete the pairing a second time, **no reinstall, no Force Stop, no cache clear** | The second pairing completes exactly like the first. If it refuses, capture three things: the QR text on the *scanned* phone before and after (does `t=` change?), the first wrong thing on screen, and the log line (`drop:...`) | **This is the reported 2nd-pairing failure.** Nothing in either engine is reset on unpair — no reset/clear API exists at all (`grep "fun reset\|fun clear" PairingEngine.kt` → empty) — so the state to suspect is: the persisted consumed-token cache (§6), a stale pairing session (`initiatorSession` / `responderSession`), or a stale QR string in the sheet |
| 9 | scanner → **Paste link** field on both phones | Paste `linkup://pair?v=2&id=a1a1a1a1a1a1a1a1&n=🎵Rave&pk=hSDwCYkwp1R0i33ctD73Wg2_Og0mOBr066SpjqqbTmo&ik=11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo&t=7VfBmVGeBzGQYP8xECmtfQ` (raw 🎵, **not** `%F0%9F%8E%B5`). Then paste `linkup://org?v=1&kid=+5&pk=d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a&l=Ops` | Phone name must read **🎵Rave** on both (not `??Rave`); the `kid=+5` code must be **refused with a visible error** on both | F-07 (Android name corruption) and F-08 (`kid` sign) — both **fixed** here, see §3. Before this branch Android showed `??Rave` and accepted key id 5 |

If a step fails, note the **step number**, the phone, and the first wrong thing on screen. Steps 1-2
and 7-8 are the ones that have never been on a real radio.

---

## 2. Verdict per case (the task's list)

| Case | Verdict | Evidence I actually have |
|---|---|---|
| Crossed scans (each scans the other) | **PASS in code, NEEDS-HUMAN for the radio** | `QrPairingFixTest.crossedScansKeepOneTranscriptAndBothPhonesShowTheSameCode`, `…WhateverTheArrivalOrder`, `answeredSessionRefusesALateRequestEvenForTheHigherId` — executed on this host (`BUILD SUCCESSFUL`, 36 QR tests, see §5). Same cases exist in `ios/LinkUpTests/QRPairingFixTests.swift` — **not compiled here** (no Xcode) |
| One-way scan | **PASS in code, NEEDS-HUMAN** | `Low2PairingV13Test` end-to-end flows (executed); iOS `Low2PairingV13Tests` (not compiled here) |
| Re-scan of an existing friend | **PASS in code, NEEDS-HUMAN** | `scanDecisionGuardsDoubleScanAndScanningAFriendWhoIsAlreadyAddingYou` + `retiredOrCancelledRequestCanBePurgedFromTheOutbox` (executed) |
| Inbound MSG from an unpaired phone (F-02) | **PASS in code, NEEDS-HUMAN** | `UnknownSenderTest.kt` (executed in the same suite); iOS `UnknownSendersTests.swift` (not compiled here) |
| Deleted-friend resurrection | **NEEDS-HUMAN — no automated proof** | Code reading only: `LinkUpBleService.removeFriend` → `PeerSessionRegistry.removeFriend` wipes `pk`/`ik`/pairing key and keeps the §6.1 dedup set; `FriendDeletionCoordinator` is pure-tested for “keys gone, history kept/deleted” (`DeleteFriendTest.kt`, executed) but **nothing asserts that an already-queued frame cannot re-add the friend**. Step 8 is that test |
| Whitespace / astral parity (F-07 / F-08) | **F-08 PASS (fixed), F-07 PASS on Android (fixed); F-06/N-01/N-02/F-09 still FAIL on iOS** | F-07/F-08: red→green with real assertion output (§3). The rest are still pinned divergences in `fixtures/qr-v1.json` / `qr-v2.json` (§4) and are iOS-side |

**Nothing in this table is a device PASS.** Every “NEEDS-HUMAN” row is a radio/UX claim; the code
evidence above is what makes those rows worth 10 minutes instead of an afternoon.

---

## 3. Fixed on this branch (Android, pure test each)

Both are in `QrPayloadCodec.kt`, both were pinned as *divergences* in the shared fixtures, both now
have a shared verdict:

| Finding | Was | Now | Test |
|---|---|---|---|
| **F-07** raw (unescaped) non-BMP scalar in `n` | `rfc3986Decode` walked **UTF-16 code units** and re-encoded `ch.toString()` per unit, so each half of a surrogate became `?`: `n=🎵Rave` → friend name `"??Rave"`, silently, with `ok` | walks the URI's **UTF-8 bytes**, so the scalar survives; identical to iOS | `QrCodecParityTest.rawAstralNameSurvivesTheDecoder` (+ the percent-encoded and encoder round-trip controls) |
| **F-08** `linkup://org?v=1&kid=+5` | `kidStr.toIntOrNull()` accepts a leading sign → `key_id = 5` accepted | digits-only guard before the `0..255` range check (SPEC §8.2 `kid=<key_id decimal>`), like iOS | `QrCodecParityTest.orgKidWithSignIsRefused` (+ `orgKidStaysAcceptedWhenItIsDecimal`) |

Real output, before the fix:

```
QrCodecParityTest > rawAstralNameSurvivesTheDecoder FAILED
    org.junit.ComparisonFailure: expected:<[🎵]Rave> but was:<[??]Rave>
QrCodecParityTest > orgKidWithSignIsRefused FAILED
    java.lang.AssertionError: kid=+5 must be refused as a non-decimal key_id,
    got Ok(payload=OrgKey(keyId=5, publicKey=[-41, 90, -104, 1, …], label=Curator))
5 tests completed, 2 failed
```

Fixture consequence (they are a cross-platform contract, so the rows moved in the same commit):
`qr-v2-div-04` → `accepted` as `qr-v2-03-accepted-raw-astral-name` (both accept `"🎵Rave"`),
`qr-v1-div-01` → `refusals` as `qr-v1-55-org-kid-raw-plus-five` (both refuse, `invalid_kid`), both
file hashes repinned in `QrFixturesReplayTest.kt` **and** `QrFixturesReplayTests.swift`, and
`fixtures/test_qr_vectors.py` grew a `raw_input` exemption plus a “the kid-sign divergence must not
come back” assertion.

---

## 4. Still live (do not report these as regressions of this branch)

| Row | Finding | Android | iOS |
|---|---|---|---|
| `qr-v2-div-01` `n=%20` | F-06 blank name | refuse | **accepts `" "`** |
| `qr-v2-div-02` raw TAB, `qr-v2-div-03` raw LF in `n` | N-01 | refuse | **accepts `"Alex\tBob"` / `"Alex\nBob"`** |
| `qr-v1-div-02/03/04` raw space / `+` / blank org label | N-02 | refuse | **accepts** |
| `qr-v1-enc-div-01/02`, `qr-v2-enc-div-01` | F-09 name trimming on encode | trims | keeps the space |
| `qr-v1-div-05` trailing `\n` on the URI | F-09 sibling | trims the URI | keeps it in the name |

A human will only meet these by **pasting** a hand-made URI (step 9 shape); both apps' own encoders
percent-encode, so device-to-device scanning does not produce them. They are listed so a pasted-URI
surprise is recognised as known-and-pinned rather than new.

---

## 5. What was executed here, and what cannot be

Executed on this Linux host (no Xcode, no emulator, no radio):

```
$ flock $HOME/.cache/linkup-gradle.lock -c "./gradlew --offline :app:testDebugUnitTest \
    --tests '*QrCodecParityTest*' --tests '*QrFixturesReplayTest*' --tests '*QrPairingFixTest*' \
    --tests '*QrScanPolicyTest*' --tests '*Low2PairingV13Test*'"
BUILD SUCCESSFUL   (36 tests, see the commit message for the exact tail)
$ python3 fixtures/test_qr_vectors.py
Ran 18 tests … OK
```

**Not executed here, and therefore not claimed:** anything with a camera, a BLE radio, an Android
emulator or an iOS simulator; every `ios/LinkUpTests/*.swift` file (needs Xcode/iOS SDK —
`swiftc -parse` checks syntax only and proves no behaviour); the iOS half of every divergence row
(source reading, as `QR-FIXTURES-V2.md` §6 already says); `assembleDebug`/APK installation on a phone.

Steps 1-9 of §1 are the human half. That is the whole point of this file: the code half is done and
green, the radio half needs two phones and 10 minutes.

---

## 6. The second-pairing failure: what holds and what does not

The lead's suspect — "the consumed pairing-token cache is never cleared on unpair, so a re-pair that
reuses the same QR payload is refused as already consumed, with nothing on screen" — was checked
against both engines. It is **half true**, and the half that is false matters for where to fix it.

**Holds (no reset path exists).** There is no API on either platform that clears pairing state:
`grep -n "fun reset\|fun clear" android/…/protocol/PairingEngine.kt` is empty, `PairingReplayStore`
has only `mark*`/`is*`/`prune`, and both stores say so in their own comments —
`PairingReplayStore` ("Survives app restarts and friend deletions until expiry",
`PairingEngine.kt:9-12`) and iOS `markTokenConsumed` ("survives restarts & friend deletions",
`PairingEngine.swift:263`). `LinkUpBleService.removeFriend` (`:2371`) touches LOC/NetLoc/keys/messages
and never the pairing engine, so the engine keeps whatever it had.

**Does not hold (the cache cannot block a late re-pair).** Every consumed hash is stamped with the
*consumed token's own* expiry, and both platforms reclaim those entries:
- Android `markTokenConsumed(token, expiresAtSec, nowSec)` stores `expiresAtSec`, and `pruneLocked`
  (`PairingEngine.kt:55-60`) drops entries with `value <= nowSec`.
- iOS `markTokenConsumed` stores `expiresAt + clockSkewSec` (`PairingEngine.swift:265`), and
  `isTokenConsumed` compares against that expiry.

Both platforms also **void the active token the moment it is consumed** (iOS: `activeQRToken = nil`;
Android: `currentQrToken()` regenerates when `isTokenConsumed` is true), and Android's sheet builds the
URI fresh on every call (`LinkUpBleService.ownPairQrUri()` → `pairingEngine.currentQrToken()`), so a
re-pair more than ~10 min after the first pairing cannot hit `USED_TOKEN` from this cache.

**Therefore:** if the second pairing fails on a phone, the mechanism is one of
(a) a re-pair **inside the first token's lifetime** where the scanned phone re-offers the *same* `t`
(only possible if the sheet keeps a stale URI string — capture `t=` before/after), or
(b) a pairing **session** left behind by the unpair (`initiatorSession` → `scanDecision` returning
`ALREADY_WAITING`, or `responderSession` → `PROMPT_BUSY`), which drops the frame *silently* — the
symptom the lead describes. (b) is engine-local and pure-testable; (a) is a UI-caching bug.

**Before changing code:** the pair-once task owner is on the same mechanism. Step 10 is written to
discriminate (a) from (b) in one pair of phones; the two log/QR readings it asks for are the cheapest
way to hand this to one owner instead of two fixes that collide.
