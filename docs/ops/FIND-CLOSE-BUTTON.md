# Find close ("X") does nothing / the screen hangs — mechanism, fix, and how to read it in the field

Task `aeb2124f` (`FIND-X-BUTTON-HANG`). Branch `fix/find-close-button` off `feat/field-build-all` (`052cd7f`).

**Status:** the numbers and the close-path order are proved on this host (`tools/ios/find_close_tests.sh`, 17 cases,
red-then-green). SwiftUI cannot be compiled on Linux: whether the 44 pt frame is laid out, and whether the cover
actually dismisses before the blocking teardown runs, are the Mac lane's (`ios/LinkUpUITests/FindCloseUITests.swift`)
and one tap's worth of log on a phone (§4).

## 1. What it actually is

Two mechanisms, one symptom. Both are in the code, neither is a state machine bug.

**(b) The tap misses the control.** `FindFriendView` drew the X as `Image(systemName: "xmark.circle.fill")` with
`.font(.title)` and no `.frame`, so the tappable region was the glyph box — **28 pt**, not the 44 pt the platform
asks for. A thumb that lands ~15-20 pt off the glyph centre hits nothing, and the button looks dead while it is
plainly visible. Intermittent by nature: a careful tap works, a one-handed tap in a crowd does not. The chevron
(`find.minimize`), "Turn again" and "Cancel" were the same or worse (`find.turn.*` are `.caption` text buttons,
~22 pt tall).

**(d) When the tap does land, the frame is blocked.** `AppState.stopFind()` cleared the state *and* then, inline in
the same tap handler on the main thread, ran `uwbCoordinator.stopFind(for:)` (a NearbyInteraction session
invalidation) and `ownVelocitySource.stop()` (CoreMotion). Nothing can redraw while those run, so the
`fullScreenCover` stayed on screen — "it hangs" — and because `findFriendId` was cleared *first*, the natural second
tap hit `guard let id = findFriendId else { return }` and returned **silently**. The retry was swallowed by design.

Ruled out, with evidence: **(a)** nothing tears Find down or re-arms it behind the UI — `findFriendId` is written in
exactly two places (`startFind`, `stopFind`) and no timer calls either; **(c)** the X has no `.disabled` and no flag
gate; **(e)** applies to a *different* button (see §5).

## 2. What changed

| File | Change |
| --- | --- |
| `ios/LinkUp/Views/FindChrome.swift` (**new**) | Foundation-only: the 44 pt minimum, the glyph sizes that failed it, the hit test, `FindCloseTiming.teardownDelaySeconds`, and the pin cooldown arithmetic. `FindFriendView` reads these constants, so the numbers tested are the numbers rendered. |
| `ios/LinkUp/Views/FindFriendView.swift` | `find.close` and `find.minimize`: `.frame(minWidth/minHeight: FindChromeMetrics.minTapTarget)` + `.contentShape(Rectangle())`. `find.turn.again` / `find.turn.cancel`: same minimum + hit shape. The pin button takes its disabled state and its label from `FindPinCooldown`. |
| `ios/LinkUp/AppState.swift` | `stopFind()` publishes the state synchronously (`publishFindClosed()`) and defers the blocking teardown one turn (`teardownFindSensors(for:)` after `FindCloseTiming.teardownDelaySeconds`), guarded by a `findStopGeneration` counter so a Find opened in the meantime is never torn down by the stale block. `startFind()` keeps the synchronous teardown, because the next session starts on the next line. |
| `ios/LinkUp/Logging/EventLogger.swift` | Additive LOG-v1 event `find_close` (`logFindClose`), DEBUG only. |

Nothing touches the heading source, the wire format, a spec vector, or any Android/UI-parity surface — per the
priority ladder, none of this is parity work.

## 3. The event: one tap answers "handler ran / state was / teardown undid it"

`ev: "find_close"`, detail = `phase`, `friend_present`, `turn_active`, and `elapsed_ms` on `stop_end`. No peer id, no
token, no coordinates.

| `phase` | Written when | What it tells you |
| --- | --- | --- |
| `close_tap` | the handler ran, while Find still had a friend (`friend_present: true`) | the tap **reached the action**, so a miss is a hit-area problem, not a dead control |
| `stop_begin` | the deferred teardown started | the cover had its chance to dismiss before this line |
| `stop_end` | the teardown returned; `elapsed_ms` is how long it blocked | **the freeze length**. > ~250 ms is the "hang" |
| `stop_noop` | a tap arrived with Find already closed | the swallowed retry: this line is what "the X did nothing" looked like |
| `stop_skipped` | a queued teardown belonged to a session a newer Find replaced | proves the ordering guard fired, not that teardown leaked |

## 4. Reading it off a phone (one tap, then one grep)

Pull `linkup-events.jsonl` the same way as for the UWB runbook, then:

```bash
grep '"ev":"find_close"' linkup-events.jsonl | tail -20
```

Expected for a **good** tap on Ania's phone: `close_tap` (`friend_present: true`) → `stop_begin` →
`stop_end` with `elapsed_ms`. What each bad shape means:

* `close_tap` absent, nothing else → the tap never reached the action: **hit area** (this fix, or a phone still on
  the old build). Re-tap aiming at the centre of the glyph and check the same log again.
* `close_tap` then `stop_begin` with **no** `stop_end` within a second → the teardown is long or never returns:
  **the hang**, and `elapsed_ms` (once it appears) says how bad.
* `close_tap` … then `stop_noop` (no `stop_begin` in between) → the user tapped twice because the first tap looked
  dead: that is the old build's exact signature, and on this branch it means the dismissal took longer than the
  user's patience, so re-open this file.
* `stop_skipped` → someone closed Find and immediately opened another friend; nothing leaked.
* `find_sessions` increased but zero `find_close` lines → Find was left some other way (the app was killed, or the
  cover was swapped from `RadarView`), which is a different report.

**On-stage workaround today (separate from this fix):** if the X does not close, **tap once more** — the first tap
usually closed the session and the second lands on the `stop_noop` path — and if the cover is still up, open Find on
**another friend**: `startFind()` calls `stopFind()` first, so it ends the stuck session and returns to a working
screen. A `fullScreenCover` cannot be swiped away, so there is no third gesture to try.

## 5. The secondary report ("some buttons do not work sometimes")

`find.requestLocation` really was disabled for **10 s** after a successful request, with the label changing on the
same 0.5 s `TimelineView` tick the whole screen redraws on — a window in which a tap is silently dropped. It now
counts down (`Location requested · 7s`) from `FindPinCooldown`, so a disabled button always says how long it is
disabled for. If other buttons hang, they are not covered by this task; the same one-tap method applies (log the
action, then log what it blocks).

## 6. What is still unproven here

* **Layout.** That SwiftUI lays out the 44 pt frame and accepts a tap 15 pt off the glyph centre:
  `ios/LinkUpUITests/FindCloseUITests.swift`, cases `testCloseButtonIsAtLeast44Points` and
  `testATapOffTheGlyphCentreStillCloses`.
* **Dismissal before the block.** That the cover is off screen before `stop_begin`: case `testOneTapClosesFind`, and
  on a device the `elapsed_ms` in §4.
* **The NI/CoreMotion teardown itself.** Unchanged by this branch; nothing here proves it is fast, only that it is no
  longer on the tap's own turn.

Run the Linux half with:

```bash
export TMPDIR=$HOME/.cache/tmp
export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
tools/ios/find_close_tests.sh
```
