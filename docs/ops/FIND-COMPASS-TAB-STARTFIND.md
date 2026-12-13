# FIND-COMPASS-TAB-STARTFIND — the Compass tab, turn guidance, and a Find session with no ranging

Task `b38e79f6`, bus 10124. Branch `fix/compass-tab-startfind`. Base `origin/feat/field-build-all` @ `6caaee5`.

**Field fact (09:03–09:06 on deab131, Rares + Alex):** the opener's token retry worked (`request → timedOut → a
new request every ~9 s, 20+ attempts, no dead token sent`) but there was **no ranging**, because the responder
(Rares) had **0 `find_gate` records since 08:50** while still writing `prompt_state_changed` at 08:53–08:58.

Alex's reading: "the COMPASS TAB shows the guidance but never starts UWB — only `RadarView.openFind` /
`findFromPin` call `startFind`."

---

## 1. Verdict: the reading is half right — and the half that is right is a real hole

### 1a. "Turn guidance shown WITHOUT startFind" — **refuted**, with the exact call path

Turn guidance **cannot** exist without a Find session:

* the only view that renders it is `FindFriendView.swift:168`
  (`if pinFind == nil, let guidance = appState.findGuidedPrompt(friend: friend, now: now)`);
* `findGuidedPrompt(friend:now:)` (`AppState.swift:4736`) starts with `guard findFriendId != nil else { return nil }`;
* `prompt_state_changed` itself is written only from `logFindTurn` (`AppState.swift:4628`), which also starts with
  `guard findFriendId != nil else { return }` — as does `noteFindTurnSample` (`AppState.swift:4616`);
* `findFriendId` has exactly two writers: `findFriendId = friendId` inside `startFind` (`AppState.swift:4840`) and
  `findFriendId = nil` inside `stopFind` (`AppState.swift:4918`);
* every path into the Find screen goes through `startFind`: the friend card's Find button and the friend row
  (`RadarView.swift:88`, `:308` → `openFind` → `:372` `appState.startFind(id)`) and a pin card
  (`PinViews.swift:195` → `findFromPin` → `AppState.swift:4996`).

So `prompt_state_changed` on Rares at 08:53–08:58 **proves** a Find session was open. The Compass dial
(`CompassDialView.swift:63`) is only a Find surface at all when one is (`makeModel` guards `appState.findFriendId`),
and its tap only *reveals* it (`RadarView.swift:19-21`: `findMinimized = false`). It does not create a Find out of
nothing, and it is not a surface that shows guidance without `startFind`.

### 1b. "…so Rares never started UWB" — **the same trace, read correctly, is a hole**

`find_gate` is written **once per start attempt**, refusal or success (`PrecisionRanging.record`,
`PrecisionRanging.swift:368-380`, reached from `start(friendID:ignoringFlag:)` at `:442`/`:449`). So "0 `find_gate`
since 08:50, `prompt_state_changed` at 08:53–08:58" means: **the Find session's one and only NI start attempt
happened before 08:50 and was never repeated.** Nothing in the app ever repeats it:

* `AppState.startFind` → `Task { await uwbCoordinator.startFind(for:) }` (`AppState.swift:4865-4868`) runs **once
  per session**; it is the only caller of `RadarUWBCoordinator.startFind` (`RadarUWBCoordinator.swift:301`);
* a session that dies runs `PrecisionRanging.stop()` (`handle(.lost)`, `PrecisionRanging.swift:534-535` →
  `finish(in: .bluetooth)`, `:511-512`) and nothing retries;
* the 1 s tick (`AppState.radar6CountTick`) steps the turn machine, the warmth and the compass, and never touches the
  ranging start;
* the Compass dial's tap and the Find screen's `onAppear` (`FindFriendView.swift:135-137`) never reach the coordinator.

A gate refusal at the open moment is exactly the state a phone is in when Find is tapped while the app is still
launching or coming back from the background (`ni_unavailable_state`, `PrecisionRanging.swift:170-176`). The result
is the trace: a Find session open for minutes, guidance ticking, a `find_gate` record from before the window, no
ranging — and **no local `NISession`, so no token to answer the opener's `RANGE` requests with** (the exchange defers
with `noLocalTokenYet` and refuses `staleToken`; the opener sees `timedOut` and retries every ~9 s, forever).

### 1c. What the Compass tab *does* show without a session, and how a user reads it

With no UWB row at all, `findCompassPlot` (`AppState.swift:4996-5026`) falls to the next source: the friend's r6 plot
(`friend.plot`) — a GPS/fused bearing and distance (`Radar6.swift:249-250`) — or, with no plot, the Bluetooth-only
list row (`FindCompass.PlotInput.list`, `FindCompass.swift:99-102`), whose copy is `close by` / `~8 m`
(`Radar6.listLabel`). That is what the Compass tab's friend rows print too (`Radar6Wording.cardDistance`).

Would a user read it as UWB? Yes, plausibly: the Find screen prints the r6 label *and* the band wording next to the
arrow-shaped guidance, and nothing on the screen says "no radio behind this". This is the exact inverse of the
FIND-DIRECTION-UI hole (task `b38e79f6`, docs/ops/FIND-DIRECTION-UI.md §2 H2): there a *distance-only UWB row*
shadowed the plot that could point; here *no UWB row at all* leaves a GPS/RSSI number that the screen presents with
the same confidence as a measured one. Same seam, opposite direction — and the same fix discipline applies: the
screen must be able to get the radio, and the log must say when it cannot.

---

## 2. The fix

Every Find surface now asks one seam, rate-bounded by one pure rule:

| Piece | Where | What |
|---|---|---|
| The rule | `ios/LinkUp/Signal/FindRangingKeepalive.swift` (new, Foundation-only) | `shouldAttempt(findOpen:paired:session:lastAttemptAt:now:)`: yes only while the session has **no** NI session (`.none`), at most once per `retryIntervalSec = 5` — chosen to land inside the opener's ~9 s token cycle. A live/negotiating session and a **peer denial** never ask; a closed Find or an unpaired friend never asks. |
| The seam | `RadarUWBCoordinator.ensureFindRanging(for:)` (`RadarUWBCoordinator.swift:348-355`) | refuses for an unpaired friend and for anything but `state == .bluetooth`, then re-enters **the same consent + gate path as `RadarView.openFind`**: `setConsent(true)` + `ranging.start(ignoringFlag: true)` → one `find_gate` record per attempt. |
| The app layer | `AppState.ensureFindRanging(now:)` (`AppState.swift:4898-4922`) | applies the rule, stamps `findRangingAttemptAt`, and drives the seam. `startFind` stamps attempt #1; `publishFindClosed` clears the clock. |
| Surface 1 | `AppState.radar6CountTick` (`AppState.swift:4604-4606`) | the 1 s tick calls `ensureFindRanging` while Find is open — including while the Find screen is minimised behind the Compass dial and while the tab is backgrounded (the tick's own guard is `isRadarVisible || findFriendId != nil`). |
| Surface 2 | `CompassDialView`'s tap (`RadarView.swift:18-27`) | opening the Compass tab's Find surface re-enters the same path the Find button uses, instead of only revealing the screen. |
| Surface 3 | `FindFriendView.onAppear` (`FindFriendView.swift:90-98`) | the Find surface asks for its session when it appears. |

Leaving Find still means `stopFind()`, unchanged: the X (`FindFriendView.swift:134`), the cover's dismiss binding
(`RadarView.swift:95-96`) and `handleFriendUnpaired` (`AppState.swift:3418`). Minimising ("Back to Compass") keeps
the session by design, and now keeps it *ranging*.

One bonus defect found and fixed on the way: the base's `RadarUWBCoordinator.swift:675` did not compile in any DEBUG
configuration — `let outcome = rangeRate?.outcome`, where `rangeRate` was already unwrapped by the
`guard let rangeRate` above it. Optional chaining on a non-optional is a build error; the block is inside `#if DEBUG`,
so a Release build never sees it and no Xcode exists on this host. Fixed to `rangeRate.outcome`.

---

## 3. Verification (Linux, no Xcode)

```
export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64 LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export TMPDIR=$HOME/.cache/tmp

tools/ios/compass_tab_startfind_tests.sh        # 13 tests + swiftc -parse of the 4 UIKit files
tools/ios/compass_tab_startfind_red_proof.sh   # old exit 1 / new exit 0
tools/ios/uwb_spike_pure_tests.sh              # the existing lane, still green
python3 tools/release_leak_sweep.py
```

* `FindRangingKeepaliveTests` (7) — the decision per surface: tick/tap surfaces ask while a session is missing, at
  most once per 5 s; closed Find / unpaired / live / negotiating / peer-denied never ask; clock rules; the window is
  shorter than the opener's ~9 s cycle.
* `RadarUWBCoordinatorFindSurfaceTests` (6) — the REAL coordinator + REAL `PrecisionRanging` with a mock NI adapter
  and exchange: the Radar path writes exactly one `find_gate` per attempt; an unpaired friend never starts and never
  gets consent; **a session that died is re-attempted by the surfaces (2 records, `native.prepare` twice)**; a
  refused start is re-attempted once the phone is ready and keeps naming the refusal; the seam is a no-op while a
  session exists (`waiting`, `precision`); a peer denial is not retried.
* The red proof compiles the base (sliced from git at `$BASE`) and this tree and asserts the field claim — "6 s
  after the session died, with Find still open, a second `find_gate` record exists": **base = 1 record, exit 1;
  this tree = 2 records, exit 0.**

---

## 4. What only a device can settle

| Question | Why this host cannot | What settles it |
|---|---|---|
| Did Rares's 08:50 attempt refuse at the gate, or did a live session die? | needs the pre-08:50 `find_gate` record (its `refused=` value) from Rares's `linkup-events.jsonl` | grep the log for `find_gate` before 08:50; with this fix the refusal also repeats every 5 s, so the next run names it live |
| Is `retryIntervalSec = 5 s` the right rate? | it is a modelled bound, not a measurement | a run where the responder's app is backgrounded at open: the first retry should land within the opener's next ~9 s window |
| Does the retry actually restart ranging on a real 15 Pro? | needs `NISession`, CoreMotion, a real peer token | the same two-phone walk as `docs/ops/IOS-UWB-SPIKE.md` §4, reading `find_gate` count + `find_uwb_used` on both phones |
| Does the tick fire while the app is backgrounded on iOS? | no iOS here | confirm the 1 s radar tick still runs with the Find screen minimised; if not, the dial/`onAppear` surfaces are the only retry paths |
| Was the trace's responder-side silence really `noLocalTokenYet` → `stale_token`? | needs the responder's `uwb_exchange` records | grep Rares's log for `range carrier refused` / `defer` around 09:03–09:06 |
