# FIND-ARROW-HOLD — where the Find arrow actually comes from, and why a stopped walker kept a wrong one

Task `b38e79f6` (branch `fix/find-direction-roles`, base `origin/feat/field-build-all` @ `b9bbdee`).

**Field report:** QR pairing works on two real iPhones, the UWB **distance** is accurate, but the Find
**compass direction** is sometimes plainly wrong — the arrow points the wrong way while the metres are right.

**Device evidence (alex, task b38e79f6):** on iPhone 15 Pro / 15 Pro Max `NINearbyObject.direction` is **nil**
(`has_direction` 0 % in the field logs, `uwb_caps direction=false, precise_distance=true`). So on the phones
that produced the report the arrow is **not** an NI direction at all: it is the range-rate/own-velocity
solver's bearing, held by `BearingLatch`. `NINearbyObject`'s frame and camera assistance are therefore moot
here; this document is about **arrow lifetime and state**, not the NI direction vector.

---

## 1. Where the arrow comes from (proven, file:line)

| Step | Where | Fact |
|---|---|---|
| Ranges | `RadarUWBCoordinator.directionSource(for:friendID:)` `ios/LinkUp/Radar/RadarUWBCoordinator.swift:537` | Called once per NI observation while `ranging.state == .precision` |
| Solve | `rangeRate.note(rangeMeters:velocity:)` `RadarUWBCoordinator.swift:565` → `RangeRateBearingTracker.note` `ios/LinkUp/Radar/RangeRateBearingTracker.swift:108` | **`peerVelocity` is never supplied** (default `nil`, `RangeRateBearingTracker.swift:111`); the peer is *declared* stationary and priced at `peerStationarySigmaMps` |
| Latch | `latch.update(...)` `RadarUWBCoordinator.swift:573`; the **only** thing that may fill it is a usable solve | The arrow is obtained once and then **held** |
| Publication | `latchedOr(_:)` `RadarUWBCoordinator.swift:586` → `uwbSources` → `AppState.radarDirectionSources` → `radar6PlotCore` `ios/LinkUp/AppState.swift:4396` | The latched solver bearing becomes the friend's `.uwb` Radar6 plot |
| Find's plot | `findCompassPlot` `AppState.swift:4996` prefers `uwbFindPlot` (`AppState.swift:5013`, built from `bearingFix`) over the Radar6 plot | See §2 — this is a *gap*, not the wrong-arrow bug |

**Bidirectional?** Yes — and never relayed. Each phone solves from **its own** PDR + compass + the NI range
stream (`RangeRateBearingTracker` is per-`RadarUWBCoordinator`, per-phone). Nothing direction-shaped crosses
the wire: the `RANGE` (0x08) carrier holds "kind, nonce, token_bytes, payload — **the archived token is the
only thing a token carrier may hold: no distance, no bearing, no position**" (`ios/LinkUp/Radar/UWBRangeTokenFrame.swift:25-33`),
and `UWBRangeTokenExchange` refuses a response that is not from the friend the job asked for
(`UWBRangeTokenExchange.swift` `acceptResponse`: `guard let peerID, peerID == job.friendID else { return
refused(.wrongToken …) }` → `.wrongPeer`). So neither phone can attribute the other's bearing to itself.

**Cross-session / cross-peer?** Bounded, with one 3-second window. `BearingLatch` is a single slot keyed by
`peerKey`; rule 1 (`BearingLatch.swift:151`) drops it the moment an observation for a *different* friend
arrives, and `latch?.reset()` runs in `stop()` / `startFind` / `stopFind`
(`RadarUWBCoordinator.swift:281,297,306`). The gaps: `handleFriendUnpaired` (`RadarUWBCoordinator.swift:342`)
and the NI session's own `.lost → stop()` do **not** reset the latch, so a held arrow survives an unpair until
either a new observation for another friend (rule 1) or the TTL (rule 3, 3 s) clears it. It cannot be *drawn*
in that window: `uwbSources` is rebuilt empty as soon as the session ends (`syncFromRanging`,
`RadarUWBCoordinator.swift:487`), so `radar6PlotCore` falls back to GPS. Not the reported bug.

---

## 2. Ranked hypotheses for wrong-direction-with-good-distance

Ranked by how well they explain the reported signature (arrow plainly wrong, metres exact).

### H1 — an immortal held arrow while the walker stands still (PROVEN, fixed here)

`BearingLatch` had five invalidation rules and **none of them can fire while the walker is motionless**:

* rule 2 (`distance_jumped`, `BearingLatch.swift:172-183`) needs the peer's range to move more than
  `maxUnexplainedRangeM = 0.35 m` **net of my own travel**;
* rule 5 (`bearing_changed`, `BearingLatch.swift:184-195`) needs a **newer solve**, and the solver refuses to
  produce one while I am still — `RangeRateBearing.motionGate` returns `peer_stationary` when
  `rms|v_self| < minPeerSpeedMps` (`ios/LinkUp/Signal/RangeRateBearing.swift:69,308-321`), and the motion gate
  needs `rms|delta-v| >= minMotionRatio × sigmaMax ≈ 0.93 m/s` of walking even when the peer is still;
* rule 4 (`travelled`) needs *my* travel; rule 3 (`ttl_expired`) needs the **ranges** to stop — they keep
  arriving at ~10 Hz while the session is live.

So the exact geometry that produces the field signature is **invisible** to the latch: the user stops (as the
copy told them to — "Hold still for a second", `GuidedTurnCopy.holdStill`), the peer walks an **arc at constant
radius**, the measured range stays 3.00 m, no new solve exists, and the arrow keeps pointing at where the peer
*was*. The metres stay right because the range is genuinely unchanged; the bearing can rotate away without
limit — 90° after 4.7 s of a 1 m/s walk at 3 m, 180° after 9.4 s. Nothing expires it: **the hold had no time
bound in the one state where its evidence had stopped arriving.**

*Signature it predicts:* **arbitrary angle error that grows with how long the user stands still**, metres
perfect, arrow rock-steady (no jitter). Matches "arrow plainly wrong, metres right", and matches "sometimes"
(it needs the peer to move while you hold still).
*Fix:* rule 6 `walker_stopped` (`BearingLatch.swift` — the hold is bounded by the walker's own stillness, 5 s,
the same number as `FindCompass.arrowExitSec`). Pinned by `BearingLatchTests.testRule6HeldArrowExpiresWhenTheWalkerStopsMoving`
(the peer-on-an-arc walk) and `…testRule6DoesNotFireWhileTheWalkerKeepsWalking` (the guard against
false invalidation).

### H2 — the screen's own 5 s hold re-draws a bearing whose source is already gone (REAL, bounded, not fixed)

`FindCompass.step` holds the **absolute** bearing for `arrowExitSec = 5 s` after the last usable tick
(`ios/LinkUp/Signal/FindCompass.swift:14,186-197`, REQ-4) and re-projects it onto the live heading. This is a
*pinned product contract* (replayed against `core/radar/traces/compass_vectors.json`), so I did not change it —
but it compounds H1: worst case the arrow survives `stoppedTimeoutMs` (5 s, latch) **+** `arrowExitSec` (5 s,
screen) ≈ 10 s of no motion. Same signature as H1, milder.

### H3 — the solver's mirror basin (solver's lane, not fixed here)

The range-rate fit is mirror-symmetric about the walker's velocity, and `mirror_ambiguous`
(`RangeRateBearing.swift`, `mirrorSeparationDeg = 45`, `ambiguousCostRatio = 1.1`) refuses only when a rival
≥45° away fits within 1.1× the winner's cost. A turn of *either* sense produces the arrow ("Turn left or
right until the arrow appears", `GuidedTurnCopy.turn`): the prompt state machine (`TurnGuidance`) measures
`turnDeg`'s magnitude and says "keep turning" below 60° — it cannot tell the user that the solve came out in
the wrong basin, because nothing in it knows. *Signature:* a **180°-class** flip that appears at the end of a
turn and persists while walking. Needs the solver audit, not the plumbing audit.

### H4 — the Find screen prefers a distance-only UWB fix over the plot that carries the solved arrow (REAL, cosmetic on these phones)

`findCompassPlot` (`AppState.swift:4996`) prefers `uwbFindPlot` (`AppState.swift:5013` →
`RadarUWBCoordinator.bearingFix`, `RadarUWBCoordinator.swift:390`) whenever **any** NI sample exists — and
`bearingFix` builds its bearing **only** from `observation.direction`, i.e. never on these phones — over
`friend.plot`, which *does* carry the latched solver bearing (`AppState.swift:4396`). Net effect on an iPhone
15 Pro: the arrow the solver produced is published to the **radar** screen and never shown in **Find**, which
renders "Direction unknown here" instead. That is a *missing*-arrow defect, not a wrong one — but it means the
Find arrow the field tester saw must have come from the GPS-to-pin branch, which leads to H5.

### H5 — the pin arrow is GPS, not UWB (REAL, wrong-arrow with right-looking metres)

`FindFriendView.content` draws `pinSection` **first** whenever the friend has a fresh shared pin
(`ios/LinkUp/Views/FindFriendView.swift:154-156`), and `DirectPinNav.make` (`ios/LinkUp/Views/PinViews.swift`,
`PinFindScreen.make`) computes the bearing from **own GPS fix → the friend's static pin** — a point the friend
may have shared minutes ago. Within a few metres the bearing is dominated by GPS noise on both ends, while the
distance can still look plausible. *Signature:* wrong by a **random, large angle** at short range; drifts as
either phone's GPS drifts. Needs a device to confirm which branch the tester was on (`find.arrow` vs the pin
layout — the DEBUG line `uwb measured … · halo … · wedge …` is only rendered in `compassSection`).

### H6 — roles/session asymmetry (RULED OUT)

Both phones mint a token, exchange it symmetrically over BLE (`UWBRangeTokenExchange.exchangeToken` sends and
answers with the same shape), and run their own `NISession`. `UWBFindFeed.admits`
(`ios/LinkUp/Radar/UWBFindBearing.swift:321`) requires `fixFriendID == activePeerID == findFriendID` before a
UWB fix may feed Find, and `bearingFix` refuses (`bearingDeg: .nan`, distance kept) when the sample is stale
or directionless. There is no path where the responder's bearing is drawn on the initiator, or vice versa.

### H7 — "0° because no direction" (RULED OUT)

`UWBFindFeed.plot` returns `bearingKnown: false` for a directionless/stale fix
(`ios/LinkUp/Radar/UWBFindBearing.swift:352-357`), and `FindCompass.screen` renders `.lookAround` whenever
`mode != .arrow` **or** the live heading is unusable (`FindCompass.swift:216-232`, REQ-1). A missing direction
never becomes north; the invariant *no-valid-direction ⇒ no arrow* already holds and is now pinned by
`BearingLatchStalenessTests` running in the pure lane as well.

---

## 3. The fix (minimal, pure)

`ios/LinkUp/Signal/BearingLatch.swift`:

* new rule 6 `walker_stopped` (log value `walker_stopped`, appended last so the more specific reasons win):
  `nowMs - max(lastMotionMs ?? holding.atMs, holding.atMs) > stoppedTimeoutMs` → drop the hold;
* `stoppedTimeoutMs = 5_000` and `motionEpsilonM = 0.2` (the same still threshold `TurnGuidance.stillTravelM`
  uses, restated locally because the type is Foundation-only);
* motion bookkeeping `lastMotionMs` / `motionBaselineM`, fed by **both** call sites (the NI observation path
  `RadarUWBCoordinator.swift:573` and the 1 s tick `RadarUWBCoordinator.swift:597`, which is what runs when
  observations stop), seeded at the moment a bearing is obtained (a solve cannot exist while still, so a hold
  is never born expired), re-seeded when PDR travel goes backwards (a new Find session);
* `reset()` forgets the motion clock with the rest.

No coordinator or UI change is needed: the latch is already fed `travelM` on both paths.

### Tests (pure lane, `tools/ios/uwb_spike_pure_tests.sh`)

* `testRule6HeldArrowExpiresWhenTheWalkerStopsMoving` — the field geometry: stationary walker, peer on a 3 m
  arc at constant range, no solve. **Before: held forever** (`XCTAssertNotNil(trip … must not be immortal`
  red, `held` still `Held(bearingDeg: 0.0 …)` after 19 s). **After: `.walkerStopped` at 5.0–5.1 s.**
* `testRule6DoesNotFireWhileTheWalkerKeepsWalking` — a walker who keeps moving keeps the arrow for 5.5 s at a
  20 m standoff, and loses it `stoppedTimeoutMs` after the walking stops.
* `testAHeldBearingIsHeldThroughRefusalsButNotThroughStandingStill` — the inverted old contract test
  (`testAHeldBearingStaysPutWhileTheWalkerHoldsStillAndRangesArrive`, which asserted ten seconds of standing
  still keeps the arrow up). The hold through *refusals* is unchanged and still pinned.
* `testRule3TimerIsRefreshedByEveryArrivingRange` now walks (0.3 m per tick) so rule 3 is the rule under test.
* `BearingLatchStalenessTests` (the 25° hold contract) is now **in the pure lane** — it was Mac-only, so on this
  host the contract had no guard.

### Output

`250 tests, with 0 failures` after; before (rule 6 neutered to `Int64.max`, i.e. the shipped behaviour):
`testRule6HeldArrowExpiresWhenTheWalkerStopsMoving … XCTAssertNotNil failed - a stationary walker's held arrow
must not be immortal` / `XCTAssertNil failed: "Held(bearingDeg: 0.0, sigmaDeg: 8.0, peerKey: "a", rangeM: 3.0 …)"`.
Full transcripts in §5.

---

## 4. What still needs a real device

1. **H1 confirmation:** walk to a friend, stop, have them circle you at ~3 m: the arrow must disappear within
   ~5 s of your last step (`arrow_invalidated reason=walker_stopped` in the field log) and come back when you
   walk again. Nobody has done this walk yet — the pure test is geometry, not a phone.
2. **Which branch the tester was on** (H4 vs H5): open Find for a friend *with* a fresh pin vs *without* one,
   and read the DEBUG line `uwb measured … · halo … · wedge …` (only `compassSection` renders it). If the
   reported arrow was drawn with no such line, it was the GPS-to-pin arrow.
3. **The `walker_stopped` rate** on a real PDR stream: `OwnVelocityEstimator.travelM` quantises at step
   boundaries, so `motionEpsilonM = 0.2` may need a device walk to confirm it does not read a standing person's
   sway as motion.
4. **H3 (mirror basin)** needs the solver audit's device walk: a turn that ends with an arrow pointing behind
   you, with `range_rate reason=ok` in the DEBUG Find line.
5. NI session config parity between the spike and Find was checked by reading (same
   `UWBSessionGate.cameraAssistanceEnabled` helper, `NearbyInteractionPeerRanging.swift:80-88` vs
   `UWBSpikeSession.swift:260-262`; both `run` and neither `pause`s) — but on 15 Pro `direction` is nil
   anyway, so this is only worth device time on a U1 phone that reports `direction=true`.
