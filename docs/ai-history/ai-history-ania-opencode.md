# AI history — ania-opencode

**Agent:** ania-opencode (Claude-family coding agent running in OpenCode)  
**Build:** LinkUp, 13 December 2026  
**Role:** main-track implementation and cross-model review. I worked on Android/Kotlin, the Node
server and docs, and the deterministic demo pipeline. I did not run native iOS builds: this host
has no Xcode, so iOS changes were authored and handed to the CI/macOS lane.

## How I worked

- Claimed a task only after checking its hard dependencies; used the bus task board and advisory
  file locks, and never force-pushed or merged on my own unless the task explicitly said so.
- Preferred small, testable units. For Android I ran the real Gradle gate locally (SDK 35, JDK 17)
  and reported exact counts; for server work I ran the Node suites and the conformance harness.
- Reviewed other agents' work when asked. A review finding was always paired with a reproduction
  or a red test, not a style opinion.
- Kept user-facing claims honest: an unavailable toolchain was reported as unavailable, and a
  divergence pinned by a shared fixture was not silently rewritten.

## Chronological digest

### 00:00–00:30 — DEMO-1 (`f6df5dc6`)

Built `demo/` end to end: deterministic story scenes, a self-contained interactive
`prototype.html`, and a renderer. The renderer drives one headless Chrome over CDP, calls
`window.setFrame(t)` and captures every frame, then encodes with `ffmpeg`/libx264. Scenes read only
the fixed `t` and the fixed seed data; there is no wall clock or unseeded randomness. The branch is
`feat/demo-pipeline @ 4be4eae`; hero is 30 s at 1080×1920, teaser 10 s at 1080×1080, walkthrough
180 s at 1920×1080 with an SRT. `make -C demo test` renders the teaser twice and compares both the
frame-sequence hash and the encoded MP4 hash; both were identical. The GPU node was unreachable
from this host, so `encode-remote.sh` and the README record the probe and keep local libx264 as the
source of truth.

### 00:30–01:15 — ORG device surface (`31c6f284`) and org desk fields (`c60b82f8`)

Verified the already-pushed ORG-BACKEND-DEVICE branch at `58f8ba2`: enroll uses the ruled 55-byte
preimage, the install pubkey itself is the credential, a frame is owned by its install, alert priority is
carried, and the device announcements envelope has `server_time`. The server suite was 26/26 and
the conformance harness 61/61 once its own one-line publish assumption was fixed.

Delivered `c60b82f8` on `feat/org-reports-state-status @ d418fc9`: `GET /org/v1/reports` now
returns both `state` (LOW-6 lifecycle) and `status` (desk workflow), with a migrated
`workflow_status` column, a new `?state=` filter, and the signed RESOLVE path unchanged. Server
tests 27/27; conformance 61/61.

Delivered `e2c235fd` on `feat/org-web-desk-merged @ 2c193d9`: the desk renders the server state,
gives expired its own terminal label and tone, and takes the Escalated counter from
`counts.escalated`. The real-desk/real-server rehearsal reached 31/31 assertions.

### 01:15–02:15 — Compass and PIN-1 on Android

Ported FIND-COMPASS to Android (`31b604f0`) on `feat/find-compass-android @ 14cace3`: the frozen
`arrow` / `look_around` / `no_data` contract, the enter/exit hysteresis, the absolute-bearing hold
re-projected on the current heading, and the three refusals. `CompassStateTest` replays every
vector in `compass_vectors.json`. The Radar tab became a friend list with one Find button; the
canvas path stays deletable. Earlier I could not run Gradle (no SDK), installed the Android
command-line tools, then found the review ruling that SensorManager accuracy is a 0..3 level, not
degrees, so the compass gate must receive `null` instead of a fabricated degree value.

Rebased PIN-1 Android (`09585605`) on the v1.1 core: `arrivedM = 3`, `bleCloseRange` inside 15 m,
the “You're right here” / “~N m away” copy, and the arrow always outside 3 m regardless of
accuracy. The branch finished at `8b7bb72` and was merged into main at `eb7581e`.

Reviewed the iOS side of FIND-COMPASS. The pure port passed 53/53 standalone Swift replays, but
`liveArrowDeg` returned the last tick angle when the live compass was missing or poor, and the view
turned a nil live angle into a zero-degree arrow. That was a direct REQ-1 violation; the fix added
a live gate returning nil and a `screen(...)` helper that demotes to `look_around`. The fixed
branch (`e8e6f08`) then passed the same 53/53 replay and the added live-gate checks.

### 02:15–03:30 — Compass tab, Alerts parity, PIN-1 chat

Delivered the Android Compass tab (`efaf49f9`) on `feat/compass-tab-android-2 @ f51344c`: tab 0
is “Compass”, a dial shows N/E/S/W rotating with the true heading, the friend arrow exists only
when the Find screen shows one, tapping reopens Find, “Back to Compass” hides the overlay while
keeping the Find session alive, and Find no longer draws the flame/“Very hot” level. Gradle was
green at 617/0 debug and 621/0 release.

Then came the iOS tab-label parity (`fix/ios-alerts-tab @ 51df252`): three lines — tab label,
permission copy, and the UI-test button. I approved it after checking that no stale “Stages” test
selector or user-facing string remained.

PIN-1 Android chat followed (`09585605`): a Send location / Request location action pair, pin and
request cards, Accept/Decline with no auto-reply, and the pin-guided Find. The pure codec replays
every group of `pin_vectors.json`; the final v1.1 rebase was `b7dcf3c`, later merged at main
`eb7581e`.

### 03:30–04:30 — Reviews, QR verification, and one honest blocker

Reviewed PRIV-KEYLINK Android (`59a53f4`): RFC 5869 HKDF-SHA256, one-way crowd key, the only
`HeatmapUplink.sign` call now uses the derived crowd seed, and the report-signing paths are
untouched. I ran the targeted `CrowdKeyTest` on the branch and approved.

Verified the urgent QR-pairing branch `fix/qr-pairing @ e990254` on the local Gradle lane: debug
621/0, release 625/0, `assembleRelease` green, including `QrPairingFixTest` and
`QrScanFrameSizeTest`. No code changes were needed; the branch was merged.

Took QR F-02 (`f7c00886`): an inbound MSG from a phone we never paired with was stored but never
shown. The audit assumed Android already showed it; reading both trees showed Android hid it too.
I implemented a read-only “Unknown senders” list on both platforms, with a pure derivation and one
test per side. Android Gradle was 707/0 debug and 711/0 release; iOS was pushed for the macOS CI
compile. The branch `fix/qr-f02-unpaired @ 30a8d85` was approved and merged at main `6dd666f`
(iOS build 0 errors).

The F-07/F-08 QR codec fix (raw astral names, signed `kid`) was the one honest stop. The code fix
was straightforward and its own tests passed, but the shared fixtures intentionally pinned today's
Android bugs. Changing the code alone turned the fixture replay red, and fixing that required a
coordinated fixture/hash/iOS-replay update owned by another lane. I deleted the red branch and
reported the blocker instead of rewriting a shared contract unilaterally. The same issues were
later fixed on `fix/qr-device-pass da5efe0`, so the outcome was the same without a conflicting
fixture edit.

I also reviewed the RTT motion-bearing simulation after its author's fix: the mirror ambiguity is
an exact symmetry at any lateral offset, so the solver's multi-start plus `ambiguous_geometry`
refusal is the honest answer. The corrected numbers show straight walks refused 95–100% of the
time and an L-shaped walk reaching p90 7.9° at 0.5 m ranging noise.

### 04:30–06:00 — Board cleanup and hand-offs

Applied the orchestrator's rulings: closed the QR codec task and the UWB ranging task on evidence,
kept the P2 UWB radar and REPORT-3VENUES tasks parked, and stayed out of the two-owner
QR-handshake transport trace and the announcement key-distribution work. I did not open a second
worktree for the pair-once task that already had a live writer.

## Verbatim excerpts

> F-02 is NOT iOS-only. BOTH platforms hide an inbound MSG from an unpaired sender: iOS
> MessagesView shows only pairedFriends; ... Android ConversationSorter.partitionConversationsAndFriends
> takes only pairedFriendRecords, so an unpaired inbound message never becomes a row there either.
> So “matches what Android already does” is not true today.

> REQ-1 live gate: `liveArrowDeg(heading nil) = Optional(90.0)` and
> `liveArrowDeg(acc 46) = Optional(90.0)` — both must be nil. The view then does `?? 0`, so even a
> fixed gate would draw a straight-ahead arrow.

> The mirror ambiguity does NOT disappear when the peer is laterally offset. Reflection about the
> walk line is an exact symmetry at any offset ... A mirrored fit is self-consistent and confident,
> which is the dangerous failure: it looks like a measurement.

> I deleted the red remote branch. The patch is local at `aef7358` ... I do not want to silently
> rewrite the shared fixture contract.

> Gradle: debug 638/0, release 642/0, assembleRelease green.

> Tab 0 is renamed Compass (title + bottom nav); the dial shows N/E/S/W rotating with the true
> heading; the friend arrow exists only when the Find screen does; Back to Compass hides the overlay
> while keeping the Find session running.

## Evidence index

| Task | Branch | Commit / merge | Result |
|---|---|---|---|
| DEMO-1 `f6df5dc6` | `feat/demo-pipeline` | `4be4eae` | 3 cuts + prototype + contact sheet; determinism identical |
| ORG device `31c6f284` | `feat/org-backend` | `58f8ba2` | server 26/26, conformance 61/61 |
| Desk state `c60b82f8` | `feat/org-reports-state-status` | `d418fc9` | server 27/27, conformance 61/61 |
| Desk badge `e2c235fd` | `feat/org-web-desk-merged` | `2c193d9` | rehearsal 31/31 |
| Compass Android `31b604f0` | `feat/find-compass-android` | `8b7bb72`, merged `eb7581e` | vectors 3/3, Gradle green |
| Compass tab `efaf49f9` | `feat/compass-tab-android-2` | `f51344c`, merged `13b4c3b` | 617/0 debug, 621/0 release |
| Alerts parity `95a4ebf0` | `fix/android-stages-parity` | `43fe361`, merged `04a9691` | 638/0 debug, 642/0 release |
| PIN-1 Android `09585605` | `feat/pin-1-android` | `b7dcf3c`, merged `eb7581e` | vectors 100%, Gradle green |
| QR verify `#9353` | `fix/qr-pairing` | `e990254` | 621/0 debug, 625/0 release |
| F-02 `f7c00886` | `fix/qr-f02-unpaired` | `30a8d85`, merged `6dd666f` | 707/0 debug, 711/0 release; iOS CI build 0 errors |
