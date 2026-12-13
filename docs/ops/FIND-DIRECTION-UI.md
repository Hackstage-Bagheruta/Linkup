# FIND-DIRECTION-UI — can the Find screen itself create a wrong direction?

Task `b38e79f6`. Branch `fix/find-direction-ui-geometry`. Base `origin/feat/field-build-all` @ `b9bbdee`.

**Report under investigation:** QR pairing works on two real iPhones, the UWB **distance** is accurate (the spike
meter in `docs/ops/IOS-UWB-SPIKE.md` is distance truth), and the Find **direction** is sometimes plainly wrong — the
arrow points the wrong way while the metres are right.

**New evidence (alex, task `b38e79f6`):** iPhone 15 Pro / 15 Pro Max report `NINearbyObject.direction == nil`,
`has_direction` 0 %, `uwb_caps direction=false, precise_distance=true`. So on those phones **every** Find arrow is a
*derived* angle: either recovered by our own velocity solver (`RangeRateBearing` → `BearingLatch`, RADAR-2 /
UWB-DIRECTION-ALGO) or a GPS bearing to a shared pin (`DirectPinNav`). Nothing on either phone is an OS-measured
angle.

This document answers one question: **does the UI layer introduce the error itself?** Verdict in §1, ranked
hypotheses in §2, what was fixed in §3, what is instrumentation only in §4, how to run it in §5, device-only gaps in
§6.

---

## 1. Verdict: the screen geometry is not the culprit, and it is now pinned

The screen angle the view draws is exactly one expression, `ios/LinkUp/Signal/FindCompass.swift:176` and `:211`:

```swift
let arrowDeg = RadarDirectionMath.normalizeDegrees(plot.bearingDeg - heading)
...
return RadarDirectionMath.normalizeDegrees(bearing - h)      // liveArrowDeg, REQ-4 re-projection
```

and `normalizeDegrees` (`ios/LinkUp/Signal/RadarDirection.swift:130`) is a plain `truncatingRemainder` fold. There is
**one** subtraction, on an absolute bearing, with the same heading source the UWB world bearing was built from
(`AppState.swift:1371` sets `headingDegrees = sample.degrees`; `:1374` hands the *same* sample to
`uwbCoordinator.updateHeading(degrees:)`, so `arrow = (heading + azimuth) − heading` cancels the heading exactly as
`UWBFindBearing.swift:65` claims).

Everything the brief asked to check is now covered by a test that fails on any of the classic signatures:

| Signature the brief names | Where it would have to happen | Test that would catch it |
|---|---|---|
| constant 90° = frame/axis swap | `offset(bearing:)` / `.rotationEffect` | `testSolvedBearingRendersAtTheExactScreenAngleForEachHeading` |
| 180° = inverse or role swap | bearing ↔ reciprocal bearing | `testReciprocalBearingsDifferByExactlyHalfATurn`, `testTheSolverIsReciprocalWhenTheRolesAreSwapped` |
| 0° = "no direction data" drawn as north | placeholder/dummy plot, `bearingDeg: 0` with `bearingKnown: false` | `testInvalidDirectionShowsLookAroundAndNeverAZeroBearing`, `testNoPlotIsNoDataAndNotAnArrow` |
| drift = heading or declination | heading applied twice, or two heading sources | `testTheLiveReprojectionIsTheSameAngleAsTheTick`, `testRepeatedNorthCrossingsDoNotAccumulateError` |
| jitter = filtering | short-arc animation feeding the wrapped number | `testNorthCrossingInterpolatesInsideTheShortArc` |
| degrees vs radians | `FindWedge` / `FindTurnConeShape` / `offset(bearing:)` | the screen-angle table above (a radian leak is non-linear, so no single offset can pass it) |

Read-and-quote, with the reasons they are *not* defects:

* **Shortest arc.** Every heading- or bearing-driven glyph in the app goes through
  `ios/LinkUp/Views/ShortestArcRotation.swift:46-57`, which animates the **continuous** value from
  `ShortestArc.advance` (`Signal/ShortestArc.swift:67`), never the wrapped one. Sites: `FindFriendView.swift:395`
  (wedge), `:401` (needle), `:531` (turn cone), `CompassDialView.swift:144` (dial needle), `RadarView.swift:64`
  (north pill). The remaining raw `.rotationEffect` sites are legitimate: `CompassDialView.swift:124`
  (`Double(i) * 30 - heading`, where `heading` is the already-continuous `renderedHeading`) and
  `UWBDebugSpikeView.swift:299` (`reading.arrowDeg` is the **relative** azimuth of the spike instrument, not a
  heading-driven needle).
* **No rotation applied twice.** `CompassDialView` rotates the ticks (`:124`) and places the cardinals (`:131`,
  `:172-175`, `x = r·sin θ`, `y = −r·cos θ`) against the same continuous heading; the friend needle inside the same
  `ZStack` is rotated by the already-relative angle `deg` (`:144`), and the `ZStack` itself is never rotated. In
  `FindFriendView` the wedge and the needle are siblings in one `ZStack`, each rotated by the same `angle`, so the
  cone stays centred on the needle.
* **Wedge vs sigma.** `FindWedge` (`FindFriendView.swift:765-772`) is a sector `±halfAngleDeg` about "up"
  (`startAngle: -90 - h`, `endAngle: -90 + h`) — symmetric, so its own drawing cannot point anywhere. Its half-angle
  is `FindCompass.wedgeDeg` = `atan(halo/d)` (`FindCompass.swift:140-145`) and for a UWB plot
  `halo = d · tan σ` (`Radar/UWBFindBearing.swift:334-338`), so the wedge reads back exactly the azimuth sigma and the
  `≤ maxWedgeDeg = 25°` gate (`FindCompass.swift:18`, `:170`) means what it says. **The sigma is never user copy**:
  the only screen text that mentions it is the `#if DEBUG` line `find.measuredDebug` (`FindFriendView.swift:467-490`).
* **Radar plot rotation.** The r6 canvas that used to carry dots is gone (`RadarView.swift:132`: "the multi-friend
  radar canvas is gone"); only the north pill rotates (`:60-64`), by `-normalize180(heading)`, whose wrap is repaired
  by `ShortestArcRotation`.

So: **no UI-layer defect that produces a wrong direction was found in the geometry**, and §2 lists the places the
arrow can still be wrong while the model value is right — which is where the field error is.

---

## 2. Ranked hypotheses for "wrong direction, right distance"

Each row: what the user sees, the code, and the signature it predicts. Quotes are verbatim.

### H1 (proven, fixed) — a *held* solved angle was drawn with the sample's age, forever

`ios/LinkUp/Radar/RadarUWBCoordinator.swift:390` built the Find fix with **one** age:

```swift
let fix = UWBFindFix(bearingDeg: .nan, distanceM: meters, bearingSigmaDeg: sigma, ageSeconds: sample.ageSeconds)
```

`ageSeconds` is the age of the last Nearby Interaction **range** — which keeps arriving at ~10 Hz while the angle is
only being *held*. `BearingLatch` holds on purpose (a flickering arrow is a broken screen), and every one of its
invalidation rules is satisfied by a walker who stopped next to a stationary peer: ranges arrive (rule 3), the range
does not change (rule 2), no travel (rule 4), and the solver keeps refusing with `peer_stationary` so there is no
newer solve to disagree with (rule 5). `BearingLatch.sigmaDeg` (`:268`) grows the wedge with **travel**, not with
**time**, so a stopped walker got a frozen wedge *and* a frozen needle *and* no age anywhere on screen — only
`FindCompass.arrowExitSec` (`:14`) stood between the user and an arrow pointing at where the friend used to be, and
that window is measured on *ticks that produced a usable bearing*, which a held bearing always does.

**Predicted signature:** not a fixed offset. The arrow is *right* for the first seconds and then stays right while it
becomes wrong — "sometimes plainly wrong", worst when the friend moves away or the user stands still. Distance fine
throughout.

**Fix:** the fix now carries two ages (`UWBFindFix.bearingAgeSeconds`, `Radar/UWBFindBearing.swift:301`) and
`UWBFindFeed.plot` withdraws the *bearing* past `FindArrowTruth.solvedHoldMaxAgeSec` while the *distance* keeps its
own `staleAfter` window (`UWBFindBearing.swift:363-389`). Red proof: `tools/ios/find_direction_red_proof.sh`.

### H2 (proven, fixed) — a distance-only UWB row hid the plot that could point

`AppState.findCompassPlot` (`AppState.swift:4996-5011`) used the FIND-DISTANCE-TRUTH order for a *direction*
decision:

```swift
let preferred = UWBFindSource.preferred(uwb: uwb != nil, gps: gps != nil, rssi: friend.rssiDistanceM != nil)
if preferred == .uwb { return uwb }
```

`uwb != nil` means "a UWB plot exists", not "it can point". On these phones `direction == nil` makes
`bearingFix` return a distance-only `UWBFindFix`, `UWBFindFeed.plot` marks it `bearingKnown: false`, and Find said
*Direction unknown here* while `RadarUWBCoordinator.latchedOr` (`:623-628`) had already solved a bearing for the same
friend from the same radio into `radarDirectionSources` → `Radar6.Plot` → `friend.plot`.

**Predicted signature:** no arrow where the radar row shows a bearing — and, in the other direction of the same bug,
the arrow appearing/disappearing as `ranging.lastSample` comes and goes (the UWB plot exists only once a sample does).

**Fix:** `UWBFindFeed.choose(uwb:gps:rssi:)` (`UWBFindBearing.swift:410-433`): a source that can point beats one
that cannot; the frozen `UWB > GPS > RSSI` order still decides the *number* when nothing can point, and the measured
copy (`~2.3 m`) is carried across when the bearing comes from the other plot.

### H3 (unproven — DEBUG only) — a pin arrow outranks the UWB arrow, and it bypasses the compass gate

`FindFriendView.swift:154-160` is a priority chain, not a merge:

```swift
if let pinFind {
    pinSection(pinFind, friend: friend, pairedFriend: pairedFriend, now: now)
} else if liveArrowShown(friend: friend) {
```

So a friend with a **fresh pin** (TTL window, `PinLink.status`) is drawn from GPS geometry to that pin
(`AppState.swift:4956-4973` → `PinViews.swift:82-118` → `PinFindScreen.make`), and the UWB/solved bearing is never
rendered. Two consequences that both look like "the arrow is wrong":

1. a pin is a *static* coordinate from when the friend tapped "Send location"; a friend who walked 30 m makes the
   arrow point at a place they are not;
2. `DirectPinNav.make` (`PinViews.swift:113-117`) only checks `headingDeg.isFinite`, while `PinFindScreen.make`
   (`:53-60`) is the one that consults `FindCompass.headingUsable` — so the pin arrow is drawn with an unusable
   compass (accuracy up to 90°) that the FIND-COMPASS F2 rule would refuse.

**Predicted signature:** a large, steady error (tens of degrees) that tracks the friend's stale position rather than
the phone's heading; `pinned` in the DEBUG line after this change.

**Why not fixed here:** the precedence is a product decision (PIN-1 vs FIND-COMPASS), not a geometry bug, and the pin
distances shown in that branch are GPS distances — so the "metres are right" half of the report does not match this
branch. Instrumented instead: `FindArrowTruth.Origin.pinned` exists, and the DEBUG line now names which arrow is on
screen.

### H4 (unproven — model, not UI) — a mirror-ambiguous solve is drawn as certainty

`RangeRateBearing` refuses `mirror_ambiguous` only when a second basin at least `mirrorSeparationDeg = 45°` away fits
the data within `ambiguousCostRatio = 1.1` (`Signal/RangeRateBearing.swift:39-40`, `:465-480`). A rival 20–40° away
passes as `.ok`, and the sigma that gates the wedge is a curvature estimate around **one** basin
(`:496-510`), so it does not widen when a near-tie twin exists. Add `BearingLatch`'s "a held bearing is never replaced
while it is still valid" (`BearingLatch.swift` rule order) and a first solve that landed on the mirror stays on screen
until travel/TTL drop it.

**Predicted signature:** wrong by roughly the mirror separation (20–45°) for as long as the hold lasts, on a
straight walk — the canonical case the solver's own comment names.

**Why not fixed here:** changing the sigma would change the pinned `velocity_bearing_vectors.json` contract. The honest
UI lever is the wedge, which is why H1's age bound matters: an ambiguous angle now has a bounded lifetime.

### H5 (ruled out) — placeholder / zero-bearing plot inputs, degrees-vs-radians, double-applied rotation

No path constructs a `FindCompass.PlotInput` with a *finite* placeholder bearing: `UWBFindFeed.plot` uses `.nan` +
`bearingKnown: false` for every refusal (`UWBFindBearing.swift:383-388`), `PlotInput.list` is `.list` with a `NaN`
bearing (`FindCompass.swift:99-102`), and `FindCompass.step` requires `plot.bearingKnown` (`:170`). All rotations in
the Find path are `.degrees(...)`; the only radians in the lane are `CompassDialView.offset(bearing:)`
(`:172-175`) and `FindWedge`, both converted once and both covered by the screen-angle table.

---

## 3. What changed (files)

| File | Change |
|---|---|
| `ios/LinkUp/Signal/FindArrowTruth.swift` | **new** — `Origin` (`measured`/`solved`/`pinned`), `solvedHoldMaxAgeSec = 5` (= `FindCompass.arrowExitSec`, pinned by a test), `bearingUsable(ageSeconds:)`, `ageText`, `arrowText` |
| `ios/LinkUp/Radar/UWBFindBearing.swift` | `UWBFindFix.bearingAgeSeconds` + `.bearingOrigin`; `plot(...bearingAgeSeconds:)` withdraws a stale **bearing** independently of the distance; `choose(uwb:gps:rssi:)` (direction preference) |
| `ios/LinkUp/Radar/RadarUWBCoordinator.swift` | `bearingFix` hands over the **held** solve (with the hold's age) when NI reports no direction; measured angles carry `origin: .measured`; `latchedBearingAgeSec(for:)` |
| `ios/LinkUp/Signal/BearingLatch.swift` | `heldAgeSec(nowMs:)` — the age of the *angle*, not of the last range |
| `ios/LinkUp/AppState.swift` | `findCompassPlot` → `UWBFindFeed.choose`; `uwbFindPlot` passes the bearing age; DEBUG accessors for the origin/age |
| `ios/LinkUp/Signal/FindPathStatus.swift` | the DEBUG Find-path line's `arrow` segment now reads `held solved 4.2 s` (`FindArrowTruth.arrowText`) |
| `ios/LinkUp/Views/FindFriendView.swift` | DEBUG `find.measuredDebug` line gains `· angle held solved 4.2 s` — **sigma still DEBUG-only, still not user copy** |
| `ios/LinkUpTests/FindDirectionUITruthTests.swift` | **new** — 15 tests (§5) |
| `tools/ios/find_direction_ui_geometry_tests.sh` | **new** — pure lane for this suite + `swiftc -parse` of the six un-compilable files |
| `tools/ios/find_direction_red_proof.sh` | **new** — old-vs-new compiled proof (§5) |
| `tools/ios/uwb_spike_pure_tests.sh` | adds `FindArrowTruth.swift` to the sandbox (`UWBFindBearing` reads it) |

---

## 4. Instrumentation only (no behaviour change)

* The DEBUG Find-path line names the arrow's **origin** and **age** (`FindPathStatus`), which is the one field the
  15 Pro report could not supply: `direction=false` means every arrow on those phones was `solved`, and nothing said
  so. A field run now reads `arrow held solved 4.2 s` and settles H1/H3/H4 from a log.
* The DEBUG Find row prints the same pair next to the halo/wedge, and the sigma stays where the lead put it.

---

## 5. Running it (Linux, no Xcode)

```
export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64 LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export TMPDIR=$HOME/.cache/tmp

tools/ios/find_direction_ui_geometry_tests.sh   # 15 tests + parse of the 6 un-compilable files
tools/ios/find_direction_red_proof.sh           # old exit 1 / new exit 0
tools/ios/uwb_spike_pure_tests.sh               # the existing 240-case lane, still green
python3 tools/release_leak_sweep.py
```

The suite (`ios/LinkUpTests/FindDirectionUITruthTests.swift`):

1. `testSolvedBearingRendersAtTheExactScreenAngleForEachHeading` — bearing 100° against headings 0/45/90/180/270/359/1
   → 100/55/10/280/190/101/99 degrees, hand-written expected values.
2. `testTheLiveReprojectionIsTheSameAngleAsTheTick` — REQ-4 re-projection agrees with the tick.
3. `testAnUnusableHeadingProducesNoAngleAtAll`, `testInvalidDirectionShowsLookAroundAndNeverAZeroBearing`,
   `testNoPlotIsNoDataAndNotAnArrow` — no direction ⇒ `look_around` / `no_data`, never a zero-bearing arrow, and the
   distance survives.
4. `testNorthCrossingInterpolatesInsideTheShortArc` — `359 → 1` is `+2`, and 41 interpolated frames never leave the
   forward 2° (a `-358` sweep goes negative on the first frame and is caught), plus `testRepeatedNorthCrossings…`.
5. `testReciprocalBearingsDifferByExactlyHalfATurn` — 200 random position pairs × random headings, A→B vs B→A
   exactly 180° apart on screen; `testTheSolverIsReciprocalWhenTheRolesAreSwapped` — the same for the solver itself
   (walker-moving vs peer-moving).
6. `testAHeldSolvedArrowIsWithdrawnWhenItsSolveAgesOut` — the real `BearingLatch` driven for 6 s of unchanged range
   and no travel: the latch still holds (documented), the screen must not.
7. `testTheSolvedHoldWindowIsTheCompassExitWindowAndIsExclusive`, `testTheSampleAgeCallShapeStillDrawsAMeasuredArrow`,
   `testADistanceOnlyUwbRowDoesNotHideAPlotThatCanPoint`, `testWhenNothingPointsTheDistanceOrderStillDecides`,
   `testTheDebugArrowTextNamesTheOriginAndTheAge`.

---

## 6. What still needs a real device (and cannot be settled here)

| Question | Why this host cannot answer | What settles it |
|---|---|---|
| Does `.rotationEffect(+361°)` render where the identity says? | SwiftUI does not exist on Linux; `ShortestArcRotation` is `swiftc -parse`d only | two iPhones: turn slowly through north with Find open and watch for a spin |
| Is the solved arrow *correct* on a 15 Pro (not merely honest)? | `RangeRateBearing` needs real NI ranges, real `CMPedometer` speed and a real heading | the field walk: turn ≥60°, stop, read the DEBUG line (`arrow held solved N s`) and compare with the friend's actual position |
| How often is the solve mirror-ambiguous in practice (H4)? | needs device data; the model refuses only ≥45° twins | `arrow_invalidated reason=…` plus `find gate` counters in `linkup-events.jsonl` |
| Does a pin arrow shadow the UWB arrow in the demo flow (H3)? | depends on whether the friend shared a pin | with the DEBUG line: `pinned` vs `solved` on the same Find screen |
| Which of H1's two clocks matches reality — 5 s hold vs 0.5 s sample? | `ProcessInfo.systemUptime` on a device under thermal load | a timed obstruction run, as `docs/ops/IOS-UWB-SPIKE.md` §5 already prescribes |
| Is the wedge wide enough for a solved angle? | the sigma model is a pitch-sensitivity model, not a solver-error model; `BearingLatch.sigmaDeg` adds travel drift only | a straight-line walk of 20 m with the arrow held: compare `±wedge` against the observed error |
