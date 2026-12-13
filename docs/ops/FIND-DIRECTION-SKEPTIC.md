# FIND-DIRECTION-SKEPTIC — adversarial second opinion on "the arrow points the wrong way while the metres are right"

**Role:** the skeptic. Four other workers are on this bug with hypotheses (a) solver algebra / 180° mirror
from turn sign, (b) heading mapping (magnetic vs true, axis, portrait), (c) arrow staleness after the user
stops, (d) UI geometry (short arc, double rotation). This document argues against each, then looks for one
shared cause across the four live field failures.

**Branch:** `docs/find-direction-skeptic`, off `origin/feat/field-build-all` @ `b9bbdee`. **Docs only — no
product code changed on this branch.** Every claim below is either a citation (`file:line`), or a number
produced by running the real product source in the pure lane on this host (§9, pasted verbatim).

**Method.** Read the whole direction path (`FindCompass`, `Radar6`, `RadarDirectionMath`, `UWBFindBearing`,
`RangeRateBearing`, `RangeRateBearingTracker`, `BearingLatch`, `RadarUWBCoordinator`, `PrecisionRanging`,
`NearbyInteractionPeerRanging`, `AppState`'s Find wiring, `CompassDialView`, `FindFriendView`,
`ShortestArc`), then attacked the two things that could still be wrong after reading: the solver's
*published* accuracy contract (`core/ranging/traces/velocity_bearing_vectors.json`, replayed through the
unmodified `RangeRateBearing.swift`), and the shape of its cost function around the answer it gives.

Two corrections to the brief before anything else, because they change where the bug can live:

- `ios/LinkUp/Signal/UWBFindFeed.swift`, `UWBSessionGate.swift` and `UWBBearingSigma.swift` **do not exist
  as files**. `UWBFindFeed` and `UWBFindAzimuth`/`UWBBearingSigma` live in
  `ios/LinkUp/Radar/UWBFindBearing.swift`; `UWBSessionGate` lives in
  `ios/LinkUp/Radar/UWBSpikeFinding.swift:50`; `NearbyInteractionPeerRanging.swift` and
  `UWBRangeTokenExchange.swift` are in `ios/LinkUp/Radar/`, not `ios/LinkUp/BLE/`. Any worker citing the
  paths in the brief is citing files they did not open.
- The prior direction findings the brief names ("halo sigma, tangential turn-and-stop, latch staleness")
  are **not** in `docs/ops/` as documents. What is actually there: `docs/ops/FIND-DISTANCE-TRUTH.md`
  (distance honesty), `docs/ops/FIND-CLOSE-BUTTON.md` (the X hang), `docs/ops/REVIEW-pair-ack-stale-bond.md`
  (the stale-bond backoff), `docs/ops/IOS-UWB-SPIKE.md` (the distance rig), `docs/spec/UWB-DIRECTION.md`
  (the solver spec) and `docs/demo/DEMO-SCRIPT.md` ("0 false locks at 90°").

---

## 0. Verdict in ten lines

1. **On the demo phones there is no native direction at all** (`docs/spec/UWB-DIRECTION.md:9-14`,
   `direction=false`), so hypotheses about the azimuth projection's frame, axis and pitch are arguing
   about code that **never runs in the field**.
2. The arrow the field saw is the **range-rate solver** (`RadarUWBCoordinator.swift:537-586`), and it is
   **on by default in Debug builds** (`RangeRateBearingTracker.swift:36-40`) — the demo build is Debug.
3. That solver's own golden vectors pin, as *expected output*, a bearing **23.36° wrong with a ±2.62°
   sigma** (`uwb-crossing`) and one **24.75° wrong with ±5.55°** (`ble-cs-crossing`), both on geometry the
   fixture itself flags `bimodal: true`.
4. The JS test suite says out loud that drawing these would be "reading a coin rather than a result"
   (`core/ranging/velocity_bearing.test.mjs:82-94`); the Swift port has **no such guardrail**.
5. Mechanism, measured on the real cost function: the wrong basin has the **lower** cost, and it sits
   **23° from the winner — inside the 45° exclusion** of the mirror gate (`RangeRateBearing.swift:465,477`),
   so the gate never compares it.
6. Lowering `mirrorSeparationDeg` to **20°** flips both coin-flips to honest `mirror_ambiguous` refusals
   **with zero regressions** on the pinned good cases (§6). The knob is not monotone: 10° over-tightens,
   5° makes the wrong answers come back.
7. Hypothesis **(a)** is substantively right and specifically wrong: not "180° from turn sign" (the exact
   symmetry *is* refused) but **wrong-basin selection with a 4.5-8.9× under-reported sigma**. Rank 1.
8. Hypothesis **(c)** is real but is an **amplifier, not a cause**: the latch's TTL measures range
   *arrival*, never bearing age (`BearingLatch.swift:163-170`), so once the walker stops, a wrong bearing
   is **immortal**. It turns a transient 23° error into a persistent "plainly wrong" arrow. Rank 2.
9. Hypothesis **(b)** is **dead as a primary cause**: the heading cancels exactly
   (`AppState.swift:1371-1374` vs `RadarUWBCoordinator.swift:426`/`FindCompass.swift:176`), and the
   projection it would break never executes. Rank 3, over-claimed.
10. Hypothesis **(d)** is **dead** and the most over-claimed of the four: the dial rotates by `−heading`
    and the arrow by the *relative* bearing — consistent, no double rotation (`CompassDialView.swift:117-122`)
    — and `ShortestArc` is animation-only by its own contract (`ShortestArc.swift:26-28`). Rank 4.

**The one change I would make first** is §6: `mirrorSeparationDeg` 45° → 20°, so the near-mirror is either
refused or priced. **What would falsify my argument** is §7.

---

## 1. The fact that reframes the whole question

Every hypothesis except (a) assumes the arrow is a *measured direction* that was then mishandled — mis-
projected, mis-headed, held too long, or mis-rotated. On the phones in the field there is no measured
direction to mishandle:

```
docs/spec/UWB-DIRECTION.md:9-14
  precise_distance=true  direction=false  camera_assistance=true  extended_distance=true
```

`NISession.deviceCapabilities.supportsDirectionMeasurement` is `false` on our phones, and camera
assistance is ruled off in the Find path by a constant
(`ios/LinkUp/Radar/NearbyInteractionPeerRanging.swift:80-88`, `v1RulingAllowsCamera: false`). So
`object.direction` is `nil` on every update (`NearbyInteractionPeerRanging.swift:121-123`), which means:

- `UWBFindAzimuth.relativeDegrees` — the projection whose pitch, axis and frame hypotheses (b) and the
  pitch model are about — **never runs**. It is behind
  `guard … let direction = observation.direction …` at `RadarUWBCoordinator.swift:411-414`.
- The arrow comes from the fallback: `RadarUWBCoordinator.directionSource(for:)`
  (`RadarUWBCoordinator.swift:537-586`), which feeds the peer range and the walker's own velocity to
  `RangeRateBearingTracker`, latches what it recovers (`BearingLatch`), and publishes it as
  `.uwb(bearingDegrees:distanceMeters:)`.
- That fallback is **on by default in the demo build**: `RangeRateBearingPolicy.unsetDefault == true` under
  `#if DEBUG` (`RangeRateBearingTracker.swift:30-43`), and the demo builds are Debug
  (`docs/demo/DEMO-SCRIPT.md:74,113`). `linkup.radar2Uwb.v1` is not required for Find
  (`docs/ops/IOS-UWB-SPIKE.md:477`).

So the question is not "how was a good direction rendered wrongly". It is **"how good is the direction the
solver recovers, and does the screen know when it is bad"**.

One further consequence, stated as a reading and testable in the field: with no native direction, the
Find screen's own UWB branch cannot point at all. `bearingFix` returns `bearingDeg: .nan`
(`RadarUWBCoordinator.swift:403-407`), `UWBFindFeed.plot` then returns `bearingKnown: false`
(`UWBFindBearing.swift:352-357`), and `findCompassPlot` prefers that distance-only UWB plot over the GPS
one (`AppState.swift:5003-5009`, `UWBFindSource.preferred`, `UWBFindDistance.swift:118-123`) — so Find shows
"Direction unknown here". The latched bearing reaches the screen through a **different** door:
`radar6PlotCore`'s UWB branch (`AppState.swift:4396-4400`) → `Radar6.plotUWB`, which does not set
`bearingKnown` and therefore takes its **default `true`** (`Radar6.swift:148` vs `Radar6.swift:305-317`).
That is the Radar screen's arrow. If the field report's "Find compass" arrow really is the Find sheet's,
on these phones it can only be a GPS/PIN bearing — and the wrong-answer search should move to
`Radar6.plotGPS`. **This is the single most useful thing the next field run can settle** (§8).

---

## 2. The measured defect: the fixture pins a confidently-wrong arrow

`core/ranging/traces/velocity_bearing_vectors.json` is the solver's contract: the Swift port replays it
1:1 (`ios/LinkUpTests/RangeRateBearingTests.swift:78`). Its two `bimodal: true` cases are the interesting
ones. I replayed them through the **unmodified** `ios/LinkUp/Signal/RangeRateBearing.swift` in the pure
lane (commands in §9):

```
case                bimodal  truth    verdict reason             bearing   sigma  |err|    err/sigma
uwb-l-walk-5m       false      91.24  ok                           89.77 0.97     1.47     1.5x
uwb-radial-close    false       0.00  ok                          350.21 8.24     9.79     1.2x
uwb-abeam-pass      false     127.95  refuse  mirror_ambiguous   nil     nil    -        -
uwb-crossing        true      123.47  ok                          146.83 2.62    23.36     8.9x
uwb-peer-walks      false      90.00  ok                           87.68 1.00     2.32     2.3x
ble-cs-crossing     true      123.47  ok                          148.22 5.55    24.75     4.5x
```

Read the last column. On every honest case the reported sigma **covers** the error (1.2×-2.3×). On the two
`bimodal` cases it does not: the solver is **4.5×-8.9× more wrong than its own error bar says**. That is
the exact shape of the field symptom:

- the ranges are the *input*, so **the metres stay perfect** (σ = 0.05 m here) while the angle is off;
- the wedge drawn on screen is `atan(halo/d)` from that sigma (`FindCompass.swift:139-145`), so
  `uwb-crossing` renders as a **±2.6° razor-thin arrow pointing 23° away from the friend** — a confident,
  thin, wrong arrow, not a wide honest one;
- it is **geometry-dependent** (you have to be walking roughly across each other, `S5_crossing`), which is
  why the field sees it *sometimes* and not always;
- the verdict is `ok`, so the latch latches it (`RadarUWBCoordinator.swift:568-577`) and the arrow persists.

This is not an accident of my harness. The fixture's own `expected` block says `verdict: "ok"`,
`bearingDeg: 146.829068634`, `sigmaDeg: 2.619235119` for `uwb-crossing`. And the JS test suite states the
problem in words and then **accepts it**:

```
core/ranging/velocity_bearing.test.mjs:82-94
  // `bimodal` is declared in the fixture from velocity_bearing_sim table T2, NOT from these results: S5_crossing
  // measures near-within-20deg = 59% there (two minima 45 deg apart, so it is a coin flip), while S1/S3/S6/S8
  // resolve cleanly. Claiming arrow grade for a bimodal geometry would be reading a coin rather than a result.
  ...
  for (const c of vectors.cases.filter((x) => x.bimodal && x.expected.verdict === 'ok')) {
    assert.ok(Math.abs(wrap180(c.expected.bearingDeg - c.truthBearingDeg)) >= 20,
      `${c.id} was flagged bimodal but resolved within 20 deg — re-declare it, do not silently promote it`);
  }
```

So the project **knows** this geometry is a coin flip, **measured it at 59% within 20°**, and pinned the
coin flip as expected behaviour anyway. The Swift port replays it without even the comment: there is no
`bimodal` assertion anywhere in `ios/LinkUpTests/RangeRateBearingTests.swift` (grep: nothing). The
product consumes `verdict == .ok` and draws. The `bimodal` flag never leaves the fixture — `Result`
(`RangeRateBearing.swift:206-215`) has no field for it.

---

## 3. The mechanism: the mirror gate cannot see a twin 23° away

Why does `uwb-crossing` pass? Not because the data is uninformative — because the **wrong basin fits the
data better than the right one**, and the gate built to catch twins is looking the other way.

The cost landscape of the `uwb-crossing` window, computed with the product's own
`RangeRateBearing.nearFieldCost` (pairs built exactly as `solve(_:)` builds them; commands in §9):

```
== uwb-crossing: truth=123.47 deg, nPairs=21
   local min @  147.00 deg  cost=0.717344   |gap to truth|=  23.53 deg
   local min @  124.00 deg  cost=0.829446   |gap to truth|=   0.53 deg
   cost at TRUTH = 0.83046   best cost = 0.717344   ratio = 1.1577
   2nd basin:  124.00 deg  cost=0.829446  -> 2nd/best = 1.1563   |2nd - best| = 23.00 deg
```

The **true** bearing is a real local minimum, 0.53° from the fixture's truth. The **wrong** basin 23° away
has a *lower* cost. The grid search takes the lower one (`RangeRateBearing.swift:443-455`), which is the
correct thing for a least-squares solver to do — and then the only thing standing between that and a
confident wrong arrow is the mirror check, which is built to compare the winner against "a second bearing
at least `mirrorSeparationDeg` away":

```
ios/LinkUp/Signal/RangeRateBearing.swift
 66:    public static let mirrorSeparationDeg = 45.0
 67:    public static let ambiguousCostRatio = 1.1
465:            if abs(wrap180(a - theta)) > mirrorSeparationDeg {        // candidate twin
477:            if abs(wrap180(rival - theta)) > mirrorSeparationDeg {    // refined twin
478:                if rivalCost - cost1 <= ambiguousCostRatio * cost1 + 1e-12 {
479:                    return BearingEstimate(verdict: .refuse, reason: "mirror_ambiguous", …)
```

The true rival is **23° from the winner — inside the `> 45°` exclusion**, so line 465 never offers it and
line 477 never compares it. The gate is tuned to the *exact* mirror (`uwb-abeam-pass`, 180° apart, which it
correctly refuses) and is structurally blind to the *near*-mirror 20-30° apart that the study's own table
T2 says is the real hazard. The spec even documents the blind spot as a feature:
`docs/spec/UWB-DIRECTION.md:88` — "`mirror_ambiguous` | a second bearing ≥ `mirrorSeparationDeg` (45°) away
fits within `ambiguousCostRatio` (1.1) | §5.1 — the twin is real, not a numerical artefact".

Note also what the gate compares when it *does* fire: a **cost ratio** (`rivalCost - cost1 <= 1.1 × cost1`,
i.e. `rivalCost ≤ 2.1 × cost1`). With a clean window `cost1 ≈ 0`, so any real twin is caught; with a noisy
window the allowance grows, so the gate fires *more* — that direction is fine. The failure is purely the
45° floor.

**This is the signature that matches the field.** The team's own demo card shows they expect the mirror to
be the hazard — "`0 false locks at 90°`. A straight walk is mirror-ambiguous and must never produce an
arrow; 90° is exactly the turn that breaks the mirror" (`docs/demo/DEMO-SCRIPT.md:51-54`) — but the lock
that actually happens in the field is not the 180° one they are guarding against. It is the one 23° away
that the guard is explicitly instructed to ignore.

---

## 4. Per-hypothesis verdicts

### (a) "solver algebra / 180° mirror from turn sign" — **right in substance, mis-stated. Rank 1.**

*What would have to be true:* that the solver's algebra has a sign or convention error, so its answers are
systematically mirrored, and that the golden vectors failed to catch it.

*Is it true?* **No — and that matters.** The port is replayed 1:1 against
`core/ranging/traces/velocity_bearing_vectors.json` across 25 cases (`RangeRateBearingTests.swift:78`),
including `uwb-abeam-pass`, which is the canonical exact mirror and which the product **correctly refuses**
with `mirror_ambiguous`. A turn-sign error would mirror *every* answer, which the vectors would show as a
systematic 180° error on the good cases (`uwb-l-walk-5m` errs 1.47°). The algebra is not the bug.

*What is true instead:* the solver picks the **wrong basin on bimodal geometry and reports a sigma that is
4.5-8.9× too small** (§2), because the gate that should catch the twin excludes it (§3). This is a
*selection and honesty* defect in the solver, not an *algebra* defect — which is precisely why the 1:1
vector replay is green and why four people can read the same code and call it correct.

*Signature it predicts:* intermittent (geometry-gated), wrong by tens of degrees rather than exactly 180,
distance untouched, thin confident wedge. **Matches the field report on all four counts.**

### (b) "heading mapping (magnetic vs true, axis, portrait)" — **dead as a primary cause. Rank 3, over-claimed.**

*What would have to be true:* that the heading used to turn a device-relative azimuth into a world bearing
is wrong (magnetic vs true, wrong axis, portrait/landscape), so the arrow is rotated by a constant.

*Is it true?* **No, for two independent reasons.**

First, the heading **cancels exactly** in this pipeline:

```
ios/LinkUp/AppState.swift:1371-1374
        headingDegrees = sample.degrees
        …
        uwbCoordinator?.updateHeading(degrees: sample.degrees)      // SAME sample
ios/LinkUp/Radar/RadarUWBCoordinator.swift:426
        bearingDeg: RadarDirectionMath.normalizeDegrees(headingDegrees + relativeAzimuth)
ios/LinkUp/Signal/FindCompass.swift:176
        let arrowDeg = RadarDirectionMath.normalizeDegrees(plot.bearingDeg - heading)
```

`heading + azimuth` then `− heading` is an exact cancellation modulo 360, with the *same* heading value on
both sides. `docs/spec/UWB-DIRECTION.md`-adjacent code comments say this out loud ("the heading is provably
not the culprit (it cancels)"), and having read both call sites I agree with them. A magnetic-vs-true error
of any size cannot rotate the UWB arrow by a single degree. `AppState.swift:139` does mix
`trueHeading >= 0 ? trueHeading : magneticHeading`, but the same mixed value is handed to both consumers
(`AppState.swift:140-141`), so it still cancels.

Second, and decisively: **the code this hypothesis is about never runs in the field**, because
`object.direction` is `nil` on our phones (§1). A portrait/axis bug in `UWBFindAzimuth` is a bug in dead
code for this symptom.

*Residual truth worth keeping (two places where heading does not cancel):*
1. On the **GPS path**, the bearing is true-north from lat/lon (`Radar6.swift:250`) while the heading may
   be magnetic (`AppState.swift:139`) — a constant **declination** offset (~5° in RO), and a one-off *jump*
   of that size when `trueHeading` becomes valid mid-session. Signature: small constant bias or a single
   small jump — not "plainly wrong".
2. The **solver's own velocity input** is built from the heading
   (`RadarUWBCoordinator.swift:559-565`, `velocity = (speed·sin h, speed·cos h)`) when the velocity provider
   is nil, and there the heading is *data*, so it does **not** cancel. Unlike
   `OwnVelocityEstimator.swift:241-242`, which prices a magnetic heading at +10° of sigma, that pedometer
   fallback prices it at `selfSigmaMps = 0.08` with no declination allowance — an **unpriced systematic
   error in the solver's input**. This is real, it is in the direction of hypothesis (b), and it is the
   honest salvage of it. It is secondary only because `ownVelocityProvider` is wired in the app
   (`AppState.swift:1841`), so the fallback is not the usual path.

### (c) "arrow staleness after the user stops" — **real, but an amplifier, not a cause. Rank 2.**

*What would have to be true:* that the latch holds a bearing past the point where it still describes where
the peer is.

*Is it true?* **Yes — and more strongly than the hypothesis states.** The latch's TTL measures the wrong
thing:

```
ios/LinkUp/Signal/BearingLatch.swift:150-156   (RULE 3, ttl_expired)
            let sampleClock = lastSampleMs ?? holding.atMs
            if nowMs - sampleClock > Self.ttlMs {
```

`lastSampleMs` is refreshed by **every peer range that arrives** (`BearingLatch.swift:157-160`), and NI
delivers at ~10 Hz. So RULE 3 expires a held bearing only when the *measurement stream* stops — it never
measures the **age of the bearing**. Meanwhile, once the walker stops:

- RULE 2 (`distance_jumped`) needs an unexplained range change > 0.35 m — a stopped pair never changes
  range, so it can never fire;
- RULE 4 (`travelled`) needs the walker to move — a stopped walker never moves;
- RULE 5 (`bearing_changed`) needs a **new solve** to disagree, and with no motion the solver refuses
  (`peer_stationary` / `motion_too_small`, `RangeRateBearing.swift:308-323`) so `solve` arrives `nil`
  (`RadarUWBCoordinator.swift:572-575`) and the rule is skipped (`BearingLatch.swift:184-194`).

Net effect: **a stopped walker plus a live range stream makes the held bearing immortal.** Whatever the
solver last said — right or wrong — is the arrow, indefinitely, while the metres keep updating. The TTL
chain is also internally inconsistent in a way that makes this worse: sample freshness is 2 s
(`UWBFindDistance.swift:38`), the latch TTL is 3 s (`BearingLatch.swift:82`), and `FindCompass` then
holds the absolute bearing a further 5 s and re-projects it onto the *current* heading
(`FindCompass.swift:14,190-197`).

*Why it is not the cause:* staleness freezes whatever was solved. If the solve was right, the frozen arrow
is right (and the latch's travel-grown sigma `sigmaDeg(for:)` honestly widens the wedge,
`BearingLatch.swift:256-263`). Freezing cannot *create* a wrong direction out of a correct one — both
people stopped, so the true bearing did not change either. **What it does is convert hypothesis (a)'s
transient 23° mistake into the persistent, plainly-visible "the arrow is wrong" that a tester reports.**
A cause and an amplifier that always co-occur will look like one bug; they need different fixes.

### (d) "UI geometry (short arc, double rotation)" — **dead. Rank 4, most over-claimed.**

*What would have to be true:* that the renderer applies the heading twice, or that the shortest-arc
animation leaves the needle at the wrong resting angle.

*Is it true?* **No, on both counts.**

```
ios/LinkUp/Views/CompassDialView.swift:117-122
                    .rotationEffect(.degrees(Double(i) * 30 - heading))     // ticks/cardinals: − heading
                …
                    .shortestArcRotation(deg)                                // arrow: RELATIVE bearing
```

The dial turns its frame by `−heading` and the arrow by the relative bearing `[0,360)` clockwise from the
top. That is the standard and consistent composition; a double rotation would require the arrow to be fed
an absolute bearing, and it is not. The Find sheet's arrow is likewise fed `angle` from
`FindCompass.screen`, a relative bearing (`FindFriendView.swift:383-395`).

`ShortestArc` is animation continuity only, and says so in its own contract:

```
ios/LinkUp/Signal/ShortestArc.swift:26-28
/// It changes no heading source, no wire format, no spec vector: `RadarDirectionMath.normalizeDegrees` keeps
/// returning `[0, 360)` for everything that is *measured* or *logged*. Only the value handed to the renderer is
/// continuous.
```

`advance` adds a signed shortest delta to a continuous value; continuous − target is always a whole number
of turns, so the resting position is identical mod 360 (`ShortestArc.swift:56-72`, pinned by
`tools/ios/find_compass_shortest_arc_tests.sh`). A UI-geometry bug would also be *constant* and
reproducible in the simulator, and would corrupt every arrow equally — it cannot produce a
geometry-dependent, walking-pattern-dependent intermittent error while the distance stays right.

The specific defect this hypothesis names — the wrapped-angle full-circle spin — was already found,
documented and fixed as task `cf58ecdf` (`ShortestArc.swift:3-17`). Hypothesising it again is pointing at
a closed ticket.

---

## 5. Signature decoder (what each failure mode would look like)

| Signature | Cause class | Present in this code? |
|---|---|---|
| **Constant ~90°** | frame/axis mapping in the device→world projection | Not reachable in the field: `UWBFindAzimuth` needs `object.direction`, which is `nil` (`RadarUWBCoordinator.swift:411-414`). Were it live, it would be wrong *always*, not sometimes. |
| **Constant 180°** | inversion or role/peer swap | The exact mirror is **refused** (`uwb-abeam-pass` → `mirror_ambiguous`). A peer-swap is blocked by latch RULE 1 (`BearingLatch.swift:152-155`) and by `UWBFindFeed.admits` (`UWBFindBearing.swift:321-324`). |
| **Constant 0° (north)** | no direction rendered as north | Structurally prevented: no arrow without `bearingKnown` (`FindCompass.swift:170`), and a heading of `0` with accuracy `−1` is rejected as unusable (`FindCompass.swift:148-152`, `AppState.swift:4385-4390`). |
| **Tens of degrees, intermittent, thin wedge** | **wrong basin accepted with under-reported sigma** | **Yes — pinned in the fixture** (`uwb-crossing`: 23.36° behind ±2.62°). **This is the field symptom.** |
| **Drift / small constant bias** | heading or declination | Only on the GPS path (~5° declination, `Radar6.swift:250` vs `AppState.swift:139`); cancels on the UWB path. Not "plainly wrong". |
| **Jitter / spin** | filtering, wrap | `ShortestArc` is animation-only and cannot move the resting angle. Not this symptom. |

---

## 6. The one change, ranked above the others

**Change `RangeRateBearing.mirrorSeparationDeg` from `45.0` to `20.0`** (`RangeRateBearing.swift:66`), so
the mirror gate compares near-twins instead of only exact twins.

I did not touch product code on this branch — this is a copy of the file with the one constant changed,
rebuilt and replayed against the same fixture, in the pure lane (§9):

```
mirrorSeparationDeg = 45 (product, today)
uwb-crossing        ok      bearing=146.83 sigma=2.62   |err|=23.36 deg   err/sigma= 8.9x
ble-cs-crossing     ok      bearing=148.22 sigma=5.55   |err|=24.75 deg   err/sigma= 4.5x
uwb-l-walk-5m       ok      bearing= 89.77 sigma=0.97   |err|= 1.47 deg   err/sigma= 1.5x

mirrorSeparationDeg = 20
uwb-crossing        refuse  mirror_ambiguous
ble-cs-crossing     refuse  mirror_ambiguous
uwb-l-walk-5m       ok      bearing= 89.77 sigma=0.97   |err|= 1.47 deg          (unchanged)
uwb-radial-close    ok      bearing=350.21 sigma=8.24   |err|= 9.79 deg          (unchanged)
uwb-peer-walks      ok      bearing= 87.68 sigma=1.00   |err|= 2.32 deg          (unchanged)
uwb-abeam-pass      refuse  mirror_ambiguous                                          (unchanged)
```

At **20°** both pinned coin-flips become honest refusals and **no** currently-correct case regresses. The
screen already knows what to do with a refusal — "look around", no arrow — so the user-visible change is
*fewer arrows*, each of them true.

The knob is **not monotone**, and the sweep shows it (all runs in §9):

| `mirrorSeparationDeg` | `uwb-crossing` | `ble-cs-crossing` | `uwb-l-walk-5m` (good case) |
|---|---|---|---|
| 45 (product) | ok, 23.36° wrong | ok, 24.75° wrong | ok, 1.47° |
| 20 | refuse | refuse | ok, 1.47° |
| 15 | refuse | refuse | ok, 1.47° |
| 10 | refuse | refuse | **refuse (over-tightens)** |
| 5 | **ok, 23.36° wrong (gate degenerates)** | **ok, 24.75° wrong** | refuse |

At 10° the gate starts eating good windows (the `uwb-l-walk-5m` case has a shoulder basin 12.5° away); at 5°
the rival grid search finds the winner's own neighbourhood and the wrong answers come **back**. 20° is the
value that separates "a genuinely different basin" from "the same basin's shoulder" on the fixture we
have. It is a measurement from one fixture, not a proof — but it is falsifiable in one command.

**Honest cost, stated up front:** this flips two golden vectors. `uwb-crossing` and `ble-cs-crossing` would
need `expected.verdict: "refuse"`, `reason: "mirror_ambiguous"`, and the same edit in the JS module
(`core/ranging/velocity_bearing.mjs`) plus the spec table line (`docs/spec/UWB-DIRECTION.md:88`). That is
the point: **the fixture currently pins the bug.** Any fix that does not touch the fixture is not a fix.

Why this and not the others, in one line each:
- **Not** hypothesis (c)'s fix (add a bearing-age TTL to `BearingLatch`): worth doing, but it only shortens
  how long a wrong arrow survives; it neither creates nor removes wrong arrows, and the latch's travel and
  sigma growth already bound the honest cases.
- **Not** more instrumentation first: the defect is already measured, pinned, and reproducible on this
  host from the project's own fixture — instrumenting to find a cause we can already name delays the fix.
- **Not** hypothesis (b)'s fix (declination handling): the GPS-path offset is ~5° and the UWB path cancels;
  it cannot explain "plainly wrong". The one place it *should* be fixed is the unpriced pedometer fallback
  (`RadarUWBCoordinator.swift:559-565`) — a second-priority change, cheap to do alongside.

---

## 7. What would falsify my argument

1. **The wrong arrows are exactly 180°, or a constant offset, in the field.** Then wrong-basin selection is
   not the cause — a constant offset demands a frame/role bug, and I should re-examine
   `Radar6.plotUWB`'s `bearingKnown: true` default with a real peer swap. My sweep predicts the error is
   *tens* of degrees and varies with the walking geometry, not constant.
2. **The field phone reports `direction=true` in `uwb_caps`.** Then `UWBFindAzimuth` *is* live and
   hypothesis (b)'s frame argument becomes admissible again. The one-line check is `uwb_caps` in the
   exported `linkup-events.jsonl` (written once per launch).
3. **The wrong arrow is on the Find sheet, not the Radar dial.** As read (§1), with no native direction the
   Find sheet's UWB branch cannot point at all, so a wrong Find-sheet arrow would have to be GPS/PIN — a
   different bug in a different file (`Radar6.plotGPS`, `Radar6.swift:250-263`). The distinguishing
   observation is one DEBUG line naming the source (§8).
4. **`uwb-crossing`-shaped geometry is rare in the field.** If the field log shows the arrow is wrong during
   straight-line abeam walks rather than crossings, the exact-mirror refusal is somehow not firing on real
   data and I am wrong about which twin matters. The vectors say the opposite, but they are simulations.
5. **A real window where the solver returns `ok` with a large sigma that covers the error.** Then the
   screen was already being honest and the complaint is about *taste*, not truth. My replay shows the two
   bimodal cases report 2.62° and 5.55° against 23.36° and 24.75° of error, so on the fixture this is false.

---

## 8. What still needs a real device (and the single instrumentation that settles it)

Everything in §2-§3 is host-reproducible from the project's own fixture. What a phone must still answer:

1. **Which screen drew the wrong arrow** — the Find sheet or the Radar dial. As read, on a
   `direction=false` phone only the Radar dial can draw the latched range-rate arrow
   (`radar6PlotCore` → `plotUWB`'s `bearingKnown: true` default, `Radar6.swift:148,305-317`); the Find
   sheet's UWB branch is structurally distance-only.
2. **Which source produced it** — `uwb_native`, `uwb_latched_range_rate`, or `gps`.
3. **How big and how constant the error really is** — the discriminator between wrong-basin (varies),
   frame (constant 90/180) and declination (small constant ~5°).

**One instrumentation answers all three**: a single DEBUG event per drawn arrow, written at the moment
the needle is rendered, carrying
`source` (`uwb_native` / `uwb_latched` / `gps` / `pin`) · `bearing_deg` · `sigma_deg` (wedge source) ·
`solver_reason` (the tracker's last refusal word, already available as `rangeRateOutcome.reason`) ·
`bearing_age_ms` (age of the *bearing*, not the range) · `range_age_ms` · `latch_travel_m`. The plumbing
half exists — `onArrowObtained` / `onArrowInvalidated` (`RadarUWBCoordinator.swift:183-184`) and the
`find_close` event pattern (`docs/ops/FIND-CLOSE-BUTTON.md` §3) — what is missing is the *draw-time* line
that names the source. It is a log line, no wire change, no UI change, and it turns the next two-phone run
from four opinions into one table.

### The shared-cause argument (the second half of the brief)

The brief asks whether the four live field failures are four coincidences or one cause. The candidate
threads it names: a single "current peer session" that does not reset cleanly; timing constants larger
than the TTL they must fit inside; main-thread work on the BLE queue.

**My answer: the shared cause is "state whose lifetime is measured on the wrong clock or the wrong event,
so it outlives or outvotes the truth it was supposed to represent."** It covers three of the four, with the
same mechanism in three different files:

| # | Field failure | The hold | The truth it outlives | Citation |
|---|---|---|---|---|
| 1 | Pairing needed an app reset; the scanner never saw `FRIEND_ACK` | the stale-bond connect backoff, **60 s** | the ACK's **30 s** TTL — the hold outlives the thing it guards, and only an app reset cleared it | `docs/ops/REVIEW-pair-ack-stale-bond.md` (60 s vs `friendAckTTLSec == outboundAckTimeoutSec == 30`) |
| 3 | Arrow wrong, metres right | the latch's TTL, measured on **range arrival** (`lastSampleMs`), never on bearing age | the bearing's own validity — a stopped walker makes the hold immortal while the distance keeps updating | `BearingLatch.swift:157-170`; `UWBFindDistance.swift:38` (2 s) < `BearingLatch.swift:82` (3 s) < `FindCompass.swift:14` (5 s) |
| 4 | Close/X "hangs", then "does nothing" | `findFriendId` cleared **before** the blocking teardown ran | the retry, which then hit `guard let id = findFriendId else { return }` and was **silently swallowed** (`stop_noop`) | `docs/ops/FIND-CLOSE-BUTTON.md` §1(d) and §3 |

Note on #4: `FIND-CLOSE-BUTTON.md` opens with "**neither is a state machine bug**" and then, in the same
section, describes state being destroyed before the work that reads it, and a retry that is "swallowed by
design". That is a state-machine property, and it is the same shape as #1: the state transition happens on
the wrong event (before the teardown / after the failure) relative to the thing that needs it.

**Failure #2 (announcement delivery to an airplane-mode phone) is the one I will not force into the
pattern.** It has not been measured — that is the whole finding. What the shared cause predicts, and what
the measurement should look for, is specific: the offline phone's held frame is judged against an expiry
evaluated on a clock or event it does not share (the relay's hop bookkeeping vs the frame's own
`expiry`), exactly as the backoff outlived the ACK and the latch outlived the bearing. If the measurement
shows delivery failing for a *radio* reason (no link, no key, out of range) instead, the pattern is
3-of-4 and the shared cause stays a good description of the three, not a law.

**Which single thread, if true, would produce more than one symptom:** the timing-constant thread, because
it is the only one that is *quantitative* and therefore checkable without a phone — every instance can be
found by grepping a constant against the TTL it must fit inside. The main-thread thread (#3 candidate)
explains only #4, and the BLE transport is in fact already off-main
(`LinkUpBLEManager.swift:150`, `bleQueue`); the main-thread cost there is the *UI* side (the NI delegate is
`.main`, `NearbyInteractionPeerRanging.swift:55`, at ~10 Hz) which contributes to #4's freeze but to
nothing else on the list.

**The one instrumentation that exposes the shared cause** is the same event as above, generalised: for
every held state, log *the age of the state* alongside *the age of the measurement it represents* and *the
TTL it is judged against*. For the arrow that is `bearing_age_ms` / `range_age_ms` / `ttl_ms`; for the
pair backoff it is `backoff_age_ms` vs `ack_ttl_remaining_ms`; for the close button it already exists as
`find_close.elapsed_ms`. Three numbers per line, and a field run becomes a table of "which hold outlived
its truth".

---

## 9. Reproduction (pure lane, this host, Swift 6.3.2, no Xcode)

All numbers in §2-§3 and §6 come from these commands against the **unmodified** product file
`ios/LinkUp/Signal/RangeRateBearing.swift` (and, for §6, a copy with one constant changed). Nothing on
this branch modifies product code.

```bash
export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export TMPDIR=$HOME/.cache/tmp
cd ~/.cache/skeptic-lane            # harness: replay_main.swift, land/main.swift

# §2 — replay the fixture through the real solver
swiftc -o replay replay_main.swift RangeRateBearing.swift   # product file, unmodified
./replay <repo>/core/ranging/traces/velocity_bearing_vectors.json

# §3 — cost landscape of the bimodal window (pairs transcribed from RangeRateBearing.solve(_:))
swiftc -o land/replay land/main.swift RangeRateBearing.swift
./land/replay <repo>/core/ranging/traces/velocity_bearing_vectors.json

# §6 — one-constant sweep, on a copy (NOT product code)
sed 's/mirrorSeparationDeg = 45.0/mirrorSeparationDeg = 20.0/' RangeRateBearing.swift > rrb20.swift
swiftc -o replay20 replay_main.swift rrb20.swift
./replay20 <repo>/core/ranging/traces/velocity_bearing_vectors.json
```

Sanity checks on this branch, this host:

```
$ tools/ios/uwb_spike_pure_tests.sh
  Test Suite 'All tests' passed at 2026-12-13 10:04:46.869
     Executed 240 tests, with 0 failures (0 unexpected) in 5.203 (5.203) seconds
$ tools/release_leak_sweep.py
  (run in §10 of the branch checklist — see the final report)
```

`swiftc -parse` was used on the UIKit/NearbyInteraction-bearing files cited here
(`FindFriendView.swift`, `CompassDialView.swift`, `NearbyInteractionPeerRanging.swift`,
`RadarUWBCoordinator.swift`, `AppState.swift`), which is the strongest check available without Xcode.
