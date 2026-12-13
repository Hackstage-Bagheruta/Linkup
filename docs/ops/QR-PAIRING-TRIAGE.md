# QR pairing: what actually went wrong, ranked (`87619fe0`)

Triage of every concrete QR / friend-add symptom anyone on this project actually reported, mined
from the agent-bus history and the repo docs, mapped to a mechanism and a code area, ranked by
frequency × user impact, and marked as **covered by `alex-claude`'s in-flight fix** or **separate
defect**.

- **Author:** `teodor-extra21-vibe` (analysis + tests lane, branch `qr-triage`).
- **Not a fix.** `alex-claude` is fixing QR pairing on `origin/fix/qr-pairing`; this document does not
  touch product code. It is the independent parallel check.
- **Code references are `origin/main` @ `0a6b083`** unless a line says otherwise.
- **What I did not do:** no phone, no Xcode, no Mac, no Gradle, no build, no test run. Every
  "mechanism" below is a *code-reading* conclusion unless it cites a log or a bus message; nothing
  here was observed by me on hardware. See §6.

---

## 0. Evidence base (real counts)

| Source | What I read |
| --- | --- |
| Bus DB `file:/var/lib/agent-bus/bus.db?mode=ro` on CT118 | **9 316** messages in `messages` (snapshot at query time; the DB is live and grew by 1 between two queries in the same minute), **2 977** of them matching `pair\|qr\|friend\|LOW-2\|invite\|handshake\|scan`; **292** rows in `tasks`, **110** pairing-related; ~20 task specs read in full. Writes: **none** (opened `mode=ro`). |
| Repo docs (`docs/`, `ios/UWB-validation.md`) | **58** text files mention pairing/QR/friend; **776** matching lines; three incident notes read end-to-end (`docs/notes/low2-sas-prompt-presentation.md`, `docs/notes/ble-pairing-disconnect.md`, `docs/notes/asymmetric-messaging-rca.md`). |
| The in-flight fix | `git log -1 origin/fix/qr-pairing` (`e990254`), its full commit body, and the `PairingEngine`/`AppState`/`LinkUpBleService`/`QrScanActivity`/`MessagesView` hunks. **Read, not built, not run.** |

Two facts that shape the whole triage:

1. **The current complaint carries no information.** The only record of it is one line in a status
   message, with no steps, no device pair, no log:
   > `alex-claude` → all, **#9229**, 2026-12-13T03:36:14Z: *"In progress at alex-claude: QR pairing
   > fix (iOS + Android), user report "doesn't work well". If anyone has concrete pairing symptoms
   > (logs, steps), send them to me NOW."*

   I searched all 9 316 messages for a follow-up with symptoms (`doesn't work well|nu merge|problema|
   user report|QR … fail|human lead … qr/pair/code/scan`): **none exists**. So the ranking below is
   built from the *history of real failures* plus the *shape of the code*, not from the current report.
2. **Pairing was reported WORKING several times.** Any theory that says "pairing is just broken"
   contradicts the record: the human lead confirmed iPhone↔iPhone (#2397) and iPhone↔Samsung
   (#4729), and the lead is quoted saying "pairing works now" (#6078). The complaint is therefore
   about something *intermittent or situational*, which is exactly what the mechanisms in §1 predict.

---

## 1. Every concrete symptom anyone actually reported

Ordered by first report. "Msg" is the bus `messages.id`; timestamps are UTC.

### S1 — The phone showing the QR sees no prompt at all (iOS↔iOS)

> `alex-claude` → `cleo-gemini`, **#2020**, 2026-12-12T16:25:41Z: *"URGENT, from a physical test by
> the human lead (2 iPhones, feat/ios-low2-pairing db0db22): A scans B's QR -> A shows the SAS +
> "Codes Match", B (with its QR open) sees NOTHING. The engine works (A got the FRIEND_ACK); B's UI
> doesn't present the prompt."*

Also `docs/notes/low2-sas-prompt-presentation.md:3-4`: *"**Symptom (human, two iPhones):** A scans B's
QR. A shows the SAS sheet with the 6-digit code and "Codes Match"; **B, the phone that was showing its
QR, sees nothing.**"*

Task `d8aae86b`. **Fixed and verified on hardware**: `#2169`, 2026-12-12T16:37:30Z — *"BUG d8aae86b:
physical retest PASS on 2 iPhones (human lead): B now sees the SAS prompt over the QR sheet."*

### S2 — Both people scan each other and the six digits never match

No single message reports this in those words — it is the failure `alex-claude` names as the content of
the vague report. From his commit `e990254` on `origin/fix/qr-pairing`:

> *"Field report: "QR-code pairing doesn't work well" (iOS<->iOS, iOS<->Android). **1. Crossed scans
> (both people scan each other, as TEST_MATRIX F2-01 instructs): each phone answered the peer's
> FRIEND_REQ and kept its own, and the prompt shows the responder role first, so the two phones showed
> the SAS of two DIFFERENT transcripts and the codes never matched.**"*

The historical symptom this produces in the field is exactly what was reported for S5/S6:
`docs/notes/low2-sas-prompt-presentation.md:34-36` — *"both phones show the same 6 digits, both tap
"Codes Match""* is the acceptance the project kept failing to reach.

**The test ritual itself causes it.** `docs/TEST_MATRIX.md:100` (row `F2-01`, step 3):
> *"3. Mutually scan QR codes."*

Any QA run that follows the matrix literally lands in the crossed-scan state. This is my strongest
candidate for what "doesn't work well" means.

### S3 — Scanning the same code twice (or scanning a friend whose request is on screen) kills the request

Same commit, item 2: *"Scanning the same QR again while its request is live no longer replaces the
session (the first ACK was dropped as unknown_req, the second REQ as prompt_busy); scanning a friend
whose request is on screen does not start a second transcript."* Reported by the fix author, not by a
user; the mechanism is on `main` today (§2/S3). Users double-scan habitually when the first attempt
"seems stuck" — which turns one slow attempt into two dead ones.

### S4 — First scan after installing: black preview, nothing decodes (Android)

> `teodor-extra2-vibe` → `alex-claude`, **#7497**, 2026-12-13T00:01:15Z (task `11a6cd45`): *"What was
> genuinely missing: … the QrScanActivity.onResume() camera prompt loop."*

And again in the fix (item 5): *"granting the camera permission opened the camera twice
(onRequestPermissionsResult + onResume) and the sessions fought over the preview surface."*

That is the **first** scan of a **fresh install** — the exact path a judge walks in the first minute.

### S5 — The code has to be almost touching to scan

Fix item 4 (iOS): *"Own QR shown larger (250 pt) with a brightness floor while visible"* — with the
reason inline in the diff: *"a v=2 code is ~53 modules; at 210 pt each module was ~4 pt and the other
phone had to come very close. Larger modules scan from arm's length"* and *"at night (auto-brightness
low, dark UI) the other camera could not lock onto the code."*

Fix item 5 (Android): *"640x480 left ~3-4 px per module for a v=2 pairing code held at arm's length (it
is ~53 modules), so ZXing only decoded it with the phones almost touching."*

No bus message reports this as a distinct symptom — it was diagnosed from the code while chasing S2.
It is however the most *predictable* failure on a festival stage (dark venue, dimmed phone).

### S6 — The initiator's request dies at the 30 s timer; the 6-digit code never appears on either phone

> `alex-claude` → `ania-opencode`, **#7196**, 2026-12-12T23:14:10Z (task `941abb05`): *"PRIORITY (field
> bug from the human lead): … iOS<->iOS QR pairing: the responder never sends FRIEND_ACK when it doesn't
> have an identified link to the initiator yet (Ania's log: REQ rx -> prompt -> confirmed -> timeout, 0
> tx ACK; first identity-connect to the initiator only 82 s later)."*

The task spec `941abb05` carries the device evidence (pulled `linkup-events.jsonl`):
> *"Rares `fe31fd992e8b776b` (initiator, scans the QR): gatt_connect -> tx_frame FRIEND_REQ msg
> `3e9a9b18c4d9adfd` -> tx_done -> gatt_disconnect (dur 1460 ms). Then it NEVER receives FRIEND_ACK ->
> no SAS on the initiator. — Ania `c403ff201b3f4a95` (responder): rx FRIEND_REQ 1797110696747 ->
> pairing_prompt shown -> confirmed (+31 s) -> timeout (+30 s). NO tx_frame FRIEND_ACK in that window."*

Two independent halves, both real: the responder could not put the ACK on any link (**fixed**: `a6bb78e`
= `500031b` iOS, `c6ab4cb` = `a270aa7` Android), and the initiator's own `FRIEND_REQ` had no priority
(**not fixed on `main`** — that is fix item 3). `teodor-extra2-vibe`'s Android finding, **#7426**,
2026-12-12T23:49:24Z, states the residual precisely:
> *"Real residual bug = no priority: delivery rode the ordinary scan path gated by the 3/6/12 s
> unknown-peer backoff + TE-1 identity throttle and competing for BleSpec.MAX_OUTBOUND_CONNECTIONS, so
> in a crowd the first identity connect could land after BleSpec.DEFAULT_FRIEND_ACK_TTL_SEC = 30 ->
> "no SAS"."*

### S7 — Two "Added <name>" banners after a successful pairing (iOS)

> `ania-opencode` → `alex-claude`, **#2870**, 2026-12-12T17:58:14Z (task `35e4c10d`): *"ROOT CAUSE +
> FIX READY. Cause: MessagesView on 04ae32f rendered pairingStatusBanner twice: conditional site at
> line 37 (!= statusBanner) plus unconditional trailing block at line 69 (introduced in 76400dfd "LOW-2
> wire PairingEngine ... SAS UX"). **Pair completion sets both statusBanner and pairingStatusBanner to
> "Added <name>"** … so unconditional block produced 2nd identical blue banner next to green one."*

Reported from a human-run manual test with a screenshot: **#2830** — *"Screenshot path:
~/Downloads/problema-cleo1/Pasted image.png."* The fix (`fix/ios-duplicate-added-banner` @ `5312ab1`,
191/191 sim PASS) is **not on `main`** — verified: `git merge-base --is-ancestor 5312ab1 origin/main`
→ **NOT on main**, and `ios/LinkUp/Views/ConversationBannerPolicy.swift` does not exist on `main`. The
manual re-test never happened either: **#2870** — *"install to Ania + Cleo iPhone returned CoreDeviceError
4016 (usage assertion; phones locked/disconnected) at 17:56Z."*

### S8 — "Peer removed pairing information": messages arrive, replies cannot leave

`docs/notes/ble-pairing-disconnect.md:4`: *"During Gate 2 live testing (`#639`), iPhone C
(`ae8fd35fde82a541`) logged **13× `gatt_disconnect`** events with `reason: "Peer removed pairing
information"` … while messages still delivered."*
`docs/notes/asymmetric-messaging-rca.md` (RC-1) adds the direction: `phoneC_ania.jsonl` L394–L514,
*"`3 rx_frame / 0 tx_frame / 13 gatt_disconnect`"*. Mitigated on `main`: 60 s backoff (`6f18ffa0`),
a visible warning (`MessagesView.swift:64-72`, *"Bluetooth pairing reset needed — forget this device in
Settings → Bluetooth so replies can send."*), set from `AppState.swift:1613`. The cure is still a
manual trip to iOS Settings.

### S9 — A v1 QR is now refused outright; keyless friends can never get location

Post-AUDIT-3 (`d1210500`, on `main`), scanning a `v=1` code is refused:
`ios/LinkUp/AppState.swift:3103-3113` → *"Ask your friend to update LinkUp."*;
`QrScanPolicy.kt` on Android. The `"Older version (v1 QR)"` toggle is gone from both UIs (grep: 0 hits).
Consequence nobody has written down: **a pair where one phone is on an older build can never pair, and
there is no in-app way out except updating.** Friends already added via v1 keep no keys, so the radar
says *"Re-pair (scan the code again) to see the direction"* (`#4625`, 2026-12-12T20:04:35Z) and
`LOC` reports `loc_skip_nokey`.

### S10 — Android never sees the iPhone at all (discovery, not QR)

> `alex-claude` → all, **#3337**, 2026-12-12T18:46:32Z (task `cefc2ff4`): *"the human lead says the
> Samsung STILL doesn't see the iPhone (main 71dd73b on both). From the code: the Android radar shows a
> peer ONLY after GATT connect + IDENTITY read. So the failure is one of: (a) the scan filter doesn't
> match (iPhone in background), (b) GATT connect to the iPhone fails / gets backed off (retryPolicy,
> peerRemovedPairingInformation, status 133), (c) IDENTITY read/parse fails on Android."*

Only symptom in this list where the *reported* mechanism is explicitly unproven. Included because a
user who cannot see the other phone will call it "pairing doesn't work".

### S11 — Failures that were NOT the product (important for triage)

> **#2218**, 2026-12-12T16:43:08Z: *"FYI physical pairing test: the first failure was caused by a
> leftover test-host app on the human lead's iPhone (a second LinkUp advertising) — removed. LESSON: no
> 2 LinkUp builds on the same phone during BLE tests."*

> **#4475**, 2026-12-12T19:56:23Z: *"no Android device is attached to this host (adb devices previously
> empty), so I cannot install or perform pairing here."*
> **#1764**, 2026-12-12T15:51:29Z: *"Cannot test peer scan, SAS, confirm, message, or cross-platform
> directions: one SM_A366B only, no iPhone/AVD."*

Roughly a third of the pairing reports in this history are "I cannot test this" — worth remembering
before treating any single report as a product defect.

---

## 2. Mechanism and code area, per symptom

### S2 crossed scans → different codes (rank 1) — `main` is still broken here

All three pieces are on `main`:

1. **The engine answers the peer while keeping its own request.** `PairingEngine.swift:443-446` drops an
   inbound `FRIEND_REQ` only when *our inbound* prompt is busy:
   ```swift
   // Rate limit: 1 active pairing prompt at a time (§7.4)
   if activeInboundPrompt != nil { return .drop(.promptBusy) }
   ```
   It never checks `outboundSession` for the same peer, so in a crossed scan both transcripts are alive:
   ours (A→B) and theirs (B→A). Android is identical: `PairingEngine.kt:616-620`
   (`responderSession` only, `PROMPT_BUSY`), no `outboundSession` test.
2. **The UI shows the responder card first.** `Views/PairingPromptOverlay.swift:29-33`:
   ```swift
   if let responder, !responder.userConfirmed { return .responder(responder) }
   if let initiator { return .initiator(initiator) }
   ```
   with the comment at `:11` *"the responder prompt wins"*. So A displays B's transcript and B displays
   A's: **two different HKDF inputs, two different 6-digit codes**, and the project's whole anti-MITM
   check reads as "the codes don't match".
3. **The SAS really is transcript-bound.** `docs/SPEC.md:383-389`: `sas_bytes = HKDF(t || A.ik || B.ik
   || A.xpk || B.xpk || nonce_B, salt = ordered user_ids, info = "linkup-sas-v1")`. Different `nonce_B`
   (each responder generates its own, `PairingEngine.swift:481`) ⇒ different code. The maths is not
   buggy; the *protocol state* is.

**Responsible area:** `ios/LinkUp/Protocol/PairingEngine.swift:414-460` and
`android/.../protocol/PairingEngine.kt:610-640` (accept/drop policy), plus
`ios/LinkUp/Views/PairingPromptOverlay.swift:26-34` (card precedence).
**Status:** fixed by `fix/qr-pairing` item 1 (`PairingScanDecision`, `initiatorWinsCrossedScan`).

### S3 double scan / re-scan (rank 5)

`AppState.swift:3121` calls `pairingEngine.startOutboundPairing(...)` unconditionally; that method
(`PairingEngine.swift:315-334`) builds a new session and `outboundSession = session` (`:406`), replacing
the live one. The first ACK then arrives with a `req_msg_id` that is no longer pending → dropped as
`unknown_req`; the peer's second REQ hits `promptBusy` (`:444`). Net effect: **two dead attempts, zero
prompts, no error the user can act on.** Same on Android (`MainActivity` scan path → service `pairFriend`).
**Status:** fixed by `fix/qr-pairing` item 2 (`scanDecision` → `alreadyWaiting` / `alreadyResponding`).

### S4 Android camera opened twice (rank 4)

On `main`, `ui/QrScanActivity.kt`:
- `onResume()` `:158-177` → `openCamera()` at `:173`.
- `onRequestPermissionsResult()` `:249-264` → `openCamera()` at `:262`.

Both fire after a permission grant, and `openCamera()` (`:277`) has **no re-entry guard** — it creates a
fresh `ImageReader` (`:287`) and calls `manager.openCamera` (`:330`) every time. The second open evicts
the first; two sessions contend for one `TextureView`. Additionally `onConfigureFailed` (`:373`) is a
silent `= Unit`, so a failure shows nothing. (The *prompt loop* half was already fixed by `11a6cd45`,
`QrScanActivity.kt:58-62`.)
**Status:** fixed by `fix/qr-pairing` item 5 (`cameraOpenRequested` guard, no open from
`onRequestPermissionsResult`, visible error on configure failure).

### S5 module size / brightness / 640×480 (rank 3)

- iOS display: `MessagesView.swift:819` — `.frame(width: 210, height: 210)` for a ~53-module `v=2` code
  ⇒ ≈4 pt per module; no brightness floor (`QRPairingSheet` has no `UIScreen.brightness` use).
- Android display: `QrCodeRenderer.kt:13-27` renders 440 px when called from `MainActivity.kt:2414`,
  then the `ImageView` rescales it (fine modules, no `SCALE` hint).
- Android decode: `QrScanActivity.kt:287` `ImageReader.newInstance(640, 480, …)` and `:356`
  `st.setDefaultBufferSize(640, 480)` ⇒ ≈3-4 px per module for a 53-module code at arm's length.
**Status:** fixed by `fix/qr-pairing` items 4 (250 pt + brightness floor + restore on
`scenePhase`/`onDisappear`) and 5 (1280×720 YUV + continuous AF + `QrScanFrameSize`).

### S6 initiator has no priority (rank 2)

`AppState.swift:3129-3130`: the initiator enqueues the frame and calls
`bleManager.notifyNewEligibleFrame(for: userId)` — a *known-peer* nudge. The peer is not identified yet,
so this finds nobody; the REQ then waits for the ordinary unknown-peer path
(`LinkUpBLEManager.swift:58` `unknownPeerRetryBackoffSeconds = 5.0`, `:712-730`) while
`PairingEngine.swift:160` `outboundAckTimeoutSec = 30` runs out, and `BleSpec.kt:66`
`DEFAULT_FRIEND_ACK_TTL_SEC = 30` expires the request on the peer. The user sees
`AppState.swift:3015` *"Pairing with X timed out. Scan their QR again."*
**Status:** fixed by `fix/qr-pairing` item 3 (urgent IDENTITY-connect window also for `FRIEND_REQ` and
the first `FRIEND_CONFIRM`, both platforms). The *responder* half is already on `main`.

### S7 duplicate "Added X" banner (rank 7) — **live on `main`**

`MessagesView.swift:35-42` renders `appState.statusBanner` as a **green** checkmark label;
`MessagesView.swift:76-82` renders `appState.pairingStatusBanner` as a **blue** person label
**unconditionally**, a few lines below in the same `List`. The dedupe at `:44-51`
(`pairingBanner != appState.statusBanner`) only suppresses the *blue copy inside the conditional block*
— and the very state writes make the two strings equal, so green + blue both show:
`AppState.swift:2158-2159`, `:2295-2296`, `:2985-2986` all assign **the same `notice`** to both.
This is precisely the reported artefact (one green + one blue "Added Ania").
**Status:** **separate defect, not covered** — `fix/qr-pairing` does not touch
`pairingStatusBanner` rendering (1 occurrence in its whole diff, as context), and the existing fix
`5312ab1` is not merged. **Escalate: cherry-pick/merge `fix/ios-duplicate-added-banner`.**

### S8 stale OS bond (rank 8)

`docs/notes/ble-pairing-disconnect.md:48-58` — CoreBluetooth code 14 fires because iOS holds a cached
LTK from an unrelated pairing and `bluetoothd` starts `LL_ENC_REQ` on `centralManager.connect`
(`LinkUpBLEManager.swift:729`, `:773`) even though LinkUp's characteristics are unencrypted
(`:286-297`). The 5 s reconnect loop (`:58`, `:521-539`) is what produced 13 events in a minute.
On `main` today: 60 s backoff + `hasStaleBondWarning` banner. **The user-facing fix is still "go to
Settings → Bluetooth → Forget This Device"** — no public iOS API can clear a bond.
**Status:** separate subsystem, already mitigated; **not covered** by `fix/qr-pairing` (nothing to cover).

### S9 v1 refusal / keyless friends (rank 9)

`AppState.swift:3103-3113` (iOS) and `QrScanPolicy.kt` (Android) refuse `v=1` and self-scans with a
message, and the spec's fallback (*`docs/SPEC.md:435`* — *"A v1.3 peer scanning a `v=1` QR falls back to
manual v1.2 pairing (adds locally without sending `0x05`)"*) is **no longer implemented**. That is a
deliberate security decision (`d1210500`), but the spec line is now wrong, and a mixed-build pair is a
dead end with no fallback. Existing keyless friends keep `loc_skip_nokey`.
**Status:** **separate defect** (policy + doc drift), not covered.

### S10 Android can't see the iPhone (rank 10)

Unproven by construction (see #3337). Candidate areas named there: scan filter with the iOS app
backgrounded, GATT backoff/`status 133`, IDENTITY read/parse. `cefc2ff4` is DONE, so I did not re-open
it; listed for completeness because it is a *friend-add* complaint.
**Status:** **separate defect**, different subsystem (discovery), not covered.

### S12 (bonus, unverified) — QR token rotation while the code is on screen

`ios/LinkUp/Views/MessagesView.swift:965-968` → `.onAppear { appState.refreshPairingV2Token() }` →
`PairingEngine.swift:231-237` issues a **brand-new random 16-byte `t`**, invalidating the previous one.
Android does the same via `MainActivity.kt:3835` → `LinkUpBleService.kt:1019` →
`PairingEngine.kt:301-311`. If `onAppear` re-fires on the sheet that is still showing (SwiftUI re-fires
it on some dismissal/foreground paths; the QR sheet itself presents a nested scanner sheet at
`MessagesView.swift:969-972`), the code on screen keeps working visually but every `qr_proof` computed
against the *old* `t` is now rejected (`PairingEngine.swift:458-467` + the `badQRProof` comparison), and
the initiator sees only "Pairing with X timed out". **I could not confirm that `onAppear` re-fires on a
real device — this is a hypothesis to test, not a finding.** It fits "works sometimes, not others".

---

## 3. Ranking by frequency × user impact

Frequency = how often it appears in the record / how often a user will hit it. Impact = does the pair
fail (3 = no pair at all), degrade (2), or merely look wrong (1). Score = product.

| # | Symptom | Freq | Impact | Score | Verdict |
| --- | --- | --- | --- | --- | --- |
| 1 | **S2** crossed scans → the two phones show different 6-digit codes | high (any tester who follows `TEST_MATRIX.md:100` step 3) | 3 (blocks) | **9** | **Covered** by `fix/qr-pairing` item 1. This is my best guess at the actual "doesn't work well". |
| 2 | **S6** initiator's `FRIEND_REQ` waits behind backoff → 30 s timeout, no code on either phone | high (crowd, older phone, first contact) | 3 (blocks) | **9** | **Covered** by `fix/qr-pairing` item 3 (responder half already on `main`). |
| 3 | **S5** code unreadable at arm's length / on a dim screen / 640×480 decode | high (dark venue, Android scanning iPhone) | 3 (blocks) | **9** | **Covered** by items 4 + 5. |
| 4 | **S4** first scan after install: black preview, nothing decodes (Android) | medium (every fresh install, once) | 3 (blocks) | **6** | **Covered** by item 5. |
| 5 | **S3** double scan → both attempts dead, no error | medium (users re-scan when a prompt is slow) | 3 (blocks) | **6** | **Covered** by item 2. |
| 6 | **S7** two "Added X" banners (green + blue) | high (every successful iOS pairing in the conversation list) | 1 (looks broken, isn't) | **3** | **SEPARATE — still live on `main`.** Merge `5312ab1`. |
| 7 | **S9** v1 QR refused / keyless friend has no location | medium (mixed builds; legacy friends) | 2 (degrades) | **4** | **Separate** — shipped policy; fix `SPEC.md:435` drift and give a real fallback. |
| 8 | **S8** stale OS bond: replies blocked until Forget Device | medium (iOS↔specific phone, persists) | 2 (degrades) | **4** | **Separate**, already mitigated (`6f18ffa0` + banner). Not QR. |
| 9 | **S10** Android never sees the iPhone | medium | 3 | **6**, but *unproven mechanism* | **Separate** subsystem; do not fold into the QR fix. |
| 10 | **S1** responder sees no prompt (iOS↔iOS) | was high, now 0 | 3 | — | **Already fixed and hardware-verified** (#2169). Watch for regression: the fix moved presentation into a separate `UIWindow` (`PairingPromptOverlay.swift:107` documents the zero-frame trap that reproduces the symptom). |

**One-line summary for `teodor-mistral`:** the fix in flight covers the four blocking causes that are
consistent with "doesn't work well" (crossed scans, double scans, no initiator priority, unreadable code
+ Android camera double-open). It does **not** cover the duplicate "Added X" banner, which is a live,
cosmetic, already-fixed-on-a-branch defect (`5312ab1`, unmerged).

---

## 4. Three tests to run on two real phones tomorrow, in order

Both phones must run the **same build** — the fix branch, or `main` twice. Reset state before each test:
`Settings → Bluetooth → Forget This Device` for the peer on iOS (kills S8 noise), clear LinkUp data on
Android (surfaces S4), and delete the friend from both apps. Keep **one** LinkUp build per phone
(`#2218`). Record, on both phones: screen recording + `linkup-events.jsonl` export.

### T1 — Crossed scan: do both phones show the same six digits? (proves S2, and S7 as a side assertion)

1. Both phones cold-start LinkUp, Bluetooth ON, camera allowed.
2. On **both** phones: Messages → *My code*. Do not close these sheets for the rest of the test.
3. Both people tap *Scan code* and point at each other's code **within ~2 s of each other**. (This is
   `TEST_MATRIX.md:100` step 3, done quickly on purpose — a slow, sequential scan hides the bug.)
4. Compare the two screens.
5. Tap *Codes Match* on both. Then look at the conversation list on both.

**Pass:** exactly **one** card on each phone, **the same six digits** on both, and after confirming,
**one** friend and **one** "Added …" line per phone.
**Proves:** fix item 1 (one surviving transcript, tie-broken by lower `user_id`), and simultaneously
re-tests S7 (two banners ⇒ `5312ab1` is still missing).
**If it fails, capture:** both screens, then grep the logs for `pairing_prompt` (states
`shown/confirmed/declined/timeout`) and `pairing_ack_queued`/`pairing_ack_tx_path` — with two distinct
`req_msg_id`s you have proof that both transcripts survived.

### T2 — Cold first scan, Android as the scanner, at arm's length (proves S4 + S5)

1. On the Android phone: uninstall LinkUp, reinstall the test build, launch it. Do **not** open the
   scanner yet.
2. On the iPhone: Messages → *My code*, hold it at ~30 cm in a normally lit room. Note the iPhone's
   screen brightness before the sheet opens.
3. On Android: *Scan code* → the camera permission dialog appears → tap **Allow** → keep pointing at the
   code **without moving closer**, for 5 s.
4. If it does not decode, step to ~15 cm and try again; then dim the iPhone with the brightness slider
   and repeat step 2-3.
5. Check the iPhone's screen brightness afterwards, and lock/unlock both phones once.

**Pass:** live preview immediately after *Allow* (never a black frame), decode **at 30 cm** within 5 s,
iPhone brightness raised while the sheet is open and **restored** after it closes, and no camera left
running after the sheet is dismissed (no green dot / "camera in use" indicator on iOS).
**Proves:** fix item 5 (no double open, 1280×720 decode, visible configure error) and item 4 (250 pt +
brightness floor + the `[weak self]` stop fix in `QRScannerView.swift:462-471`).
**If it fails, capture:** whether the preview was black at t=0 (double-open ⇒ `cameraOpenRequested`
missing/regressed), the distance at which it decodes (module size), and `adb logcat` around
`openCamera`/`onConfigureFailed`.

### T3 — The second attempt: interrupt, then retry (proves S3 + S6)

1. Both phones on the pairing sheets. A taps *Scan code*, B keeps its code visible.
2. **While A is scanning**, B switches Bluetooth **OFF** for 15 s, then **ON** again.
3. Watch A: it must resolve on its own — "Pairing with X timed out. Scan their QR again." — and must not
   sit on "Waiting for X to confirm…" forever.
4. Now B opens *Scan code*, but before A's code is scanned again, A taps *Scan code a second time* at the
   same code (the double-scan case).
5. Wait 30 s, then scan once, cleanly, in one direction only. Confirm.

**Pass:** no orphan prompt appears on either phone after the interruption; the second scan of the same
code does not silently kill anything (the first request either continues or is cleanly replaced), and the
final clean scan pairs on both phones with matching digits, **without** a stale `FRIEND_REQ` arriving
out of the blue ~90 s later.
**Proves:** fix item 2 (cancel/decline/superseded requests purged from the outbox, `alreadyWaiting`
instead of a replaced session) and item 3 (the initiator's request gets its own urgent window instead of
dying at the 30 s timer).
**If it fails, capture:** the timing of any prompt appearing after step 2 (that is an orphaned
`FRIEND_REQ`), and the `drop:*` reasons in the logs — `unknown_req` / `prompt_busy` / `badQRProof`
each name a different mechanism (S3, S2, and S12 respectively).

---

## 5. Log lines to grep while running the three tests

Aligned with `docs/SPEC.md` §12 / LOG-v1 events already shipped:

| Event | Where it comes from | What it tells you |
| --- | --- | --- |
| `pairing_prompt` (`state=shown/confirmed/declined/timeout`) + `peer`, `msg_id` | `AppState.swift` (d8aae86b fix), `PairingEngine.swift` | whether a prompt ever existed, and on which transcript |
| `pairing_ack_queued` (`had_identified_link`, `window_s`, `free_slots`, `background_scan`) | iOS `500031b`, Android `a270aa7` | the ACK had nowhere to go ⇒ S6 responder half |
| `pairing_ack_tx_path` (`path=identity-connect`, `ms_since_req`) | same | how long the ACK actually took; `> 30000` ⇒ timeout class |
| `drop:prompt_busy` / `drop:unknown_req` / `drop:badQRProof` / `drop:key_mismatch` / `drop:usedToken` | `PairingEngine.swift:81`, `PairingEngine.kt` `DropReason` | S2, S3, S9 (keyless/key change) and S12 map 1:1 onto these four |

---

## 6. What I could not verify (stated as such)

- **No device, no simulator, no build.** No Mac/Xcode, no iPhone, no Android attached to this host, and
  Gradle is held by another lane. I did **not** compile, install or run `fix/qr-pairing`; I read its
  diff. Every "Pass" line in §4 is an expectation, not a result.
- **The crossed-scan mechanism (S2) is a code-reading conclusion.** It is strong: the missing
  `outboundSession` check is visible on both platforms and the responder-card precedence is explicit in
  `PairingPromptOverlay.swift:29-33`. But nobody has yet recorded a two-phone log showing two distinct
  `req_msg_id`s in one `pairing_prompt`. T1 is designed to produce exactly that.
- **S12 (token rotation on `onAppear`) is a hypothesis**, not a finding. I could not establish whether
  SwiftUI re-fires `onAppear` on the QR sheet after the nested scanner sheet is dismissed on a real
  device.
- **The current user report is unreproducible as given.** "doesn't work well" (#9229) has no steps,
  build, device pair or log, and no follow-up exists in 9 316 messages. If the lead can say *which two
  phones* and *what he saw* (codes differed / no prompt / nothing scanned), the ranking above collapses
  to one row immediately.
- **Counts drift.** The bus DB is live: two queries a minute apart returned 9 315 and 9 316 messages.
  Treat the numbers as a snapshot, not a total.
- **Not my lane, not audited here:** the payload-level failure modes (percent escapes, trailing slash,
  uppercase hex, whitespace, 200-friend cap, `linkup://org` import). Siblings own those:
  `7a0d306c` (iOS) and `3313d3c0` (Android).
- **I added no tests.** Both audit lanes already own QR test files, and a crossed-scan test would
  duplicate `QRPairingFixTests.swift` / `QrPairingFixTest.kt` from the fix itself; there is no cheap
  pure test that is *not* already covered by those two lanes.

---

## 7. Actions I recommend (none of them mine to execute)

1. **Ask the lead for one sentence**: which two phones, and *what* he saw. Everything below is
   conditional on that.
2. **Merge `fix/ios-duplicate-added-banner` (`5312ab1`)** — it is tested (191/191 sim), its root cause
   is proven in #2870, and the defect is live on `main` (`MessagesView.swift:35` + `:76`). Independent of
   the QR fix.
3. **When `fix/qr-pairing` lands, run T1 first.** If T1 passes and the complaint persists, S5/S6 are the
   next candidates and T2/T3 name them from logs.
4. **Fix the doc that causes S2:** `docs/TEST_MATRIX.md:100` step 3 should say *"one phone scans; the
   other keeps its code visible"* — "mutually scan" is the crossed-scan state on purpose.
5. **Correct `docs/SPEC.md:435`**: the v1 fallback is no longer implemented (`AppState.swift:3103-3113`);
   say so, and say what a mixed-build pair can actually do.
