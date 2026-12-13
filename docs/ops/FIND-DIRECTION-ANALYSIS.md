# FIND-DIRECTION-ANALYSIS — why the Find arrow points the wrong way while the metres are right

Branch `docs/find-direction-analysis` (base `origin/feat/field-build-all` @ `b9bbdee`). Analysis task for the
field report: **QR pairing works, the UWB distance is accurate, the Find arrow is sometimes plainly wrong.**

* Distance truth: `docs/ops/IOS-UWB-SPIKE.md` (the spike meter). Direction is NOT the OS's — measured fact,
  iPhone 15 Pro / 15 Pro Max: `NINearbyObject.direction` is `nil` (`has_direction` 0 %, `uwb_caps direction=false`).
* The arrow is therefore **our own** range-rate solver: UWB range + the phone's own velocity + the compass.
* Nothing here was measured on a phone. Every number below is produced by driving the **real** solver
  (`ios/LinkUp/Signal/RangeRateBearing.swift`, the port that replays `core/ranging/velocity_bearing_vectors.json`
  1:1) in the exact live configuration, with `node tools/ranging/find_direction_analysis.mjs` and with the
  pure-lane tests `ios/LinkUpTests/FindDirectionAnalysisTests.swift` (`tools/ios/uwb_spike_pure_tests.sh`).
  Where a claim needs a phone, §10 says so instead of guessing.

---

## 0. The answer in ten lines

1. The solver is *good* when its inputs are true: a 90° turn with a still friend and a live velocity solves to
   **1.3° median** error (harness T4 control). The maths is not the problem.
2. Every wrong-arrow mechanism found is an **input** error, and all of them share one property: the solver's σ
   is fitted to the *residual scatter*, so a systematically wrong input is transferred into the bearing **at
   full strength while σ stays 4–13°** — the ≤25° wedge gate passes, the mirror check passes, nothing refuses.
3. **#1 — the friend is walking** while the solver declares them stationary (`peerVel == nil`,
   `RangeRateBearingTracker.swift:16`): a friend walking toward you at 1.3 m/s = the ordinary mutual find →
   **108° median error, σ 5.9°, accepted 100 % of the time**. Distance untouched.
4. **#2 — the phone is not pointing along the walk** (β): PDR velocity direction = the *device heading*
   (`OwnVelocityEstimator.estimate`, PDR branch) → **arrow error = −β exactly** (proved, §2.3): 30° off-walk
   = a 30° wrong arrow inside a ±0.14° wedge; 90° and 180° classes are β = 90° / 180°.
5. **#3 — the stop transient**: `OwnVelocitySource` republishes every 0.5 s and only reports stationary after
   1.5 s without a step, so for ~2 s *after you stop* the solver is told "walking" while every range is
   constant → **55° median error, σ 13°, 90 % accepted** in the windows that span the stop — and the Find copy
   tells you to stop and read the arrow there.
6. **#4 — the latch freezes the result**: while both phones are still **no rule can ever fire** (§6.3), so a
   poisoned bearing from #1–#3 stays on screen indefinitely at its original ±σ; the friend walking *around* a
   still user changes the truth by 26.7°/s at 3 m and the arrow never notices.
7. Two declared-but-unpriced assumptions make it worse: `bodyOffsetAllowanceDeg = 10°` (the "phone ≈ walk"
   assumption) never reaches the wedge, and `OwnVelocity.sigmaMps` (≈0.31 m/s for a PDR walk) is **discarded**,
   with `0.08` hardcoded in its place (`RadarUWBCoordinator.swift:556` + `RangeRateBearingTracker.swift:76`) —
   the motion gate is 0.93 m/s where the honest PDR σ (0.31) would make it 1.29 m/s.
8. Ruled out: axis/azimuth convention bugs, role inversion, the NI 45°-pitch model (dead path), constant
   compass bias (cancels — same stream in and out), "no data rendered as north" (`headingAccuracyDegrees`
   starts at −1), and the 0.5 s staircase alone (9° median, real but not "plainly wrong").
9. Signature key for the field: *persistent ~100°+ while the friend moves* → #1; *error follows how you hold
   the phone, worst when you aim it at the friend* → #2; *appears/changes in the second after you stop* → #3;
   *arrow stops following reality but the wedge stays thin* → #4.
10. Minimal fix set (§9, **not applied on this branch**): put the peer velocity on the wire (designed, not
    wired), price β and the PDR σ into the wedge, feed the solver a live velocity, and give the held arrow a
    time budget the same way it already has a travel budget.

---

## 1. What the arrow actually is — the pipeline, end to end

```
NINearbyObject.distance (~10 Hz)
  → PrecisionRanging.estimate(for:)                    fresh < 2 s   (UWBFindDistance.staleAfterSeconds = 2)
  → RadarUWBCoordinator.directionSource(for:)          Radar/UWBCoordinator.swift:537
      UWBDirectionMath.directionSource(...)  →  .uwb(NaN, distance)   direction == nil on our phones
      own velocity:  ownVelocityProvider()  →  AppState.ownVelocity  (published every 0.5 s)
                      or PedometerVelocitySource.speedMps × headingDegrees   (:559–563)
      rangeRate.note(rangeMeters:velocity:)            (:565)  → RangeRateBearingTracker (window 3, 25 samples)
      RangeRateBearing.solve(...)                      →  bearing + σ  or  a named refusal
      BearingLatch.update(...)                         →  held: a world bearing + baselines (range, own travel, time)
      latchedOr(native) → .uwb(held.bearingDeg, distance)
  → Radar6.plotUWB(bearingDeg:distance:bearingSigmaDeg:)   halo = d · tan σ, σ = latch σ + own-travel growth
  → FindCompass.step(plot:headingDeg:headingAccuracyDeg:)  →  mode .arrow
  → FindCompass.liveArrowDeg / screen(...)                →  Screen.arrow(deg)
  → FindFriendView: Image("location.north.fill").shortestArcRotation(angle)   clockwise, 0 = top edge
```

The drawn angle is, in one line (`FindCompass.swift:176` and `:211`):

```swift
let arrowDeg = RadarDirectionMath.normalizeDegrees(plot.bearingDeg - heading)   // live
return RadarDirectionMath.normalizeDegrees(bearing - h)                          // held, re-projected
```

so **arrow = (world bearing of the friend) − (the device heading the compass reports)**. Everything the
pipeline does is honest *given* two quantities it is told: the friend's range, and the phone's own velocity
vector. The rest of this document is about how wrong those two can be, and what the pipeline can and cannot
see about it.

### 1.1 What the solver measures, assumes, and does when the assumption fails

`RangeRateBearing.solve` fits one unknown — the friend's bearing at the middle sample — to the window's
range rates, using the near-field model (`RangeRateBearing.swift:346`):

```
rho_dot_k = r_hat_k · (v_peer_k − v_self_k)                    (1)
```

* It **measures**: `rho_dot` by a centred 3-sample least-squares slope of the range stream (`windowedRangeRate`,
  `:235`), and Δv from the velocity samples.
* It **assumes**: the friend is **stationary** — `RangeRateBearingTracker.note` *has* a `peerVelocity`
  parameter (`:111`) that defaults to `nil` and is filled by nobody (`RadarUWBCoordinator.swift:565` passes
  only the range and the own velocity), so `peerVel == nil` and the peer is declared `(0,0)` with σ = 0.3 m/s
  (`peerStationarySigmaMps`, `RangeRateBearing.swift:157`; the declaration is charged to the motion gate only).
  It also assumes the own velocity is the *walking* velocity, and that the walker's own position track is the
  integral of that velocity (which is what a PDR phone has — `solve` integrates it, `:631–653`).
* **Which side is the friend on?** No convention: the cost is grid-searched over the full 360° at 0.5°
  (`:444–449`), refined by ternary search, and then a *second* basin is looked for outside ±45° of the winner
  (`:464–477`). If a rival fits within 10 % of the winner's cost the solve is refused as `mirror_ambiguous`
  (`:479`). The sign of the turn never enters the algebra; only the geometry does.
* **When the assumption fails** the fit does not notice: it absorbs the wrong Δv by choosing a wrong bearing
  that reproduces the observed `rho_dot` (measured in §4, T3). The only refusals that exist are about *noise*
  and *motion magnitude* (`velocity_uncertainty_unknown`, `peer_stationary`, `co_walking`, `motion_too_small`,
  `uncertain`, `mirror_ambiguous`, …) — there is no refusal for "my inputs are systematically wrong".

---

## 2. Q1 — is the bearing identifiable from own velocity v, ranges r(t) and heading?

**Setup.** The unknown is the friend's 2D position `q` relative to the walker (the window's middle sample);
the data is `n ≥ 6` pairs of (range, range-rate) plus the walker's own track `p(t)` and Δv(t). Overdetermined,
but not necessarily identifiable: the measurement is invariant under some transformations.

**Theorem (reflection).** Let `M` be a reflection (an orthogonal map with det = −1) and `c` a translation. If
`M p(t) + c = p(t)` and `M Δv(t) = Δv(t)` for every sample in the window, then the reflected peer `M q + c`
produces the same ranges (`|M q + c − p(t)| = |q − p(t)|`) and the same range rates
(`(M r̂)·(M Δv) = r̂·Δv`), so `bearing θ` and its mirror `M θ` fit equally well **at any noise level, with any
amount of walking, at any range**. The bearing is identifiable iff no such `M` exists.

**The ambiguous geometries.** `M p(t) + c = p(t)` says the walker's own track lies on the mirror line; and
`M Δv = Δv` says the relative velocity lies on it too. Both hold exactly when:

* **a straight walk with a still friend** — Δv = −v is along the walk, the track is along the walk. The mirror
  is the walk line: the twins are `θ` and `2α − θ` where α is the walking heading. Their separation is
  `2·|θ − α|`: **180° when the friend is abeam** (`|θ − α| = 90°`, the classic "which side of the path are
  they on"), shrinking to 0° when the friend is dead ahead/behind.
* a straight walk with a friend walking **parallel or anti-parallel** to the same line (Δv stays on the line);
* both still / co-walking — Δv ≈ 0, nothing is observable at all (`peer_stationary`, `co_walking`).

**Anything that breaks the collinearity breaks the ambiguity**: a turn (the walk line ceases to exist),
a change of speed alone does **not** (the track stays on the line and Δv stays on it — a speed change with no
turn is *still* mirror-ambiguous), a friend walking off-axis, or a curve. This is exactly why the Find copy
asks for a turn and why `TurnGuidance`'s 60° under-turn advisory exists (`TurnGuidance.swift:73`).

**Where the 180° mirror arises in our code, and whether we pick a side.** The cost function is *exactly*
symmetric in the collinear case — not approximately. Verified on the real cost function by
`FindDirectionAnalysisTests.testStraightWalkPastAStillPeerIsExactlyMirrorSymmetricAndRefused`
(`RangeRateBearing.nearFieldCost(pairs, θ) == nearFieldCost(pairs, −θ)` to 1e-9), and the solver's answer is
`mirror_ambiguous` in **300/300** seeded trials (harness T1). The code does **not** pick a side by convention:
the grid scan's strict `<` would favour the lower angle, but the twin is then found by the rival search and
the tie is converted into a refusal. This is the honest behaviour, and it means *the most dangerous geometry
is already handled* — with one leak:

> **The leak.** `mirrorSeparationDeg = 45` (`RangeRateBearing.swift:66`): a twin closer than 45° to the winner
> is *never even looked for* (`:465`, `if abs(wrap180(a - theta)) > mirrorSeparationDeg`). A straight walk with
> the friend ~10° off the walk axis has a twin 20° away, inside the exclusion, so it is accepted — **98.7 %
> of trials return a bearing, p90 error 33°, reported σ 9.5°** (harness T1). It takes noise to flip the winner
> (noise-free, the true basin wins the scan), which is why this is a "sometimes" defect: ~1 in 2 accepted
> answers there is the wrong twin (`e>σ = 0.48`).

**Answer to Q1.** Not identifiable for a straight walk with a (co-linear) friend — provably, at any noise
level — and our code correctly refuses it, with the 45°-exclusion leak above as the exception. Identifiable
iff the window contains a genuine change of walking direction (or an off-axis moving friend). The 180° class
of field error is *not* this (we refuse it); it comes from the mechanisms in §4.

### 2.1 The rotation lemma (used twice below)

If every velocity sample handed to the solver is rotated by δ (own track included — `solve` integrates the
position track from those same samples, `:631–653`), then the whole model world is rotated by δ about the
mid-window walker position, and the hypothesis `θ` reproduces the data exactly at `θ − δ`:

```
solve(v_rotated by δ) = solve(v) − δ        (2)
```

Numerically exact: δ = 30/60/90/180 → error 29.95/59.95/89.95/179.95 with σ unchanged at 0.14°
(`FindDirectionAnalysisTests.testAPhoneHeldOffTheWalkingDirection…`).

### 2.2 Why a constant compass error cancels (and what does not)

The PDR velocity direction is the compass's report of the device heading; the renderer subtracts the *same*
stream (`AppState.swift:139` picks `trueHeading` else `magneticHeading`; both the PDR ingest at `:1814` and
`FindCompass` read it). A constant north-reference or sensor bias therefore cancels, as
`measure/uwb-bearing-error-budget` (7bac333) proved for the native path — the same argument holds here. What
does **not** cancel:

* a bias that changes **between the solve and the render** (mixed true/magnetic epochs: the declination, a few
  degrees in Europe) — small;
* the **smoothing lag** of the render heading: `HeadingSmoother` α = 0.28 (`RadarDirection.swift:40`) is a
  lag of `dt·(1−α)/α` ≈ 0.26 s at a 10 Hz heading stream → **23° of transient at a 90°/s turn**, self-healing in
  ~0.3 s. Class: jitter while turning, not "plainly wrong".

### 2.3 The phone-vs-walk angle β — the exact algebra of the field report

Let `h` be the true device heading, `w` the true walking direction, and β = `h − w`. The PDR branch of
`OwnVelocityEstimator.estimate` (`:289`) builds

```swift
let v = Self.vector(speed: speed, bearingDeg: h.headingDeg)      // direction = the DEVICE heading
```

i.e. the solver's velocity is the true walking velocity **rotated by β**. By (2) the solved world bearing is
`B − β`; the renderer then subtracts the device heading:

```
arrow = (B − β) − h = (B − h) − β = A_true − β                    (3)
```

**The drawn arrow is wrong by exactly −β, the angle between the phone's top edge and the direction you are
walking, evaluated at the solve instant.** The compass bias cancels; β does not, because the phone's heading
and the walk are two different physical directions. β = 0 only if you walk along your phone's top edge.
The code knows this assumption exists and prices it — `OwnVelocityEstimator.bodyOffsetAllowanceDeg = 10°`
(`:80`, "allowance for the phone not pointing exactly along the walking direction") — but that price is paid
into `OwnVelocity.sigmaMps`, which the call site then throws away (§4, mechanism 5) and which the σ fit never
reads anyway. So:

* phone flat in the palm, walking along the top edge → β ≈ 0, arrow good (median 9.3° with the publish grid);
* phone vertical to *read the screen* → the top edge points at the sky and its horizontal projection is set by
  your wrist tilt — β is whatever your wrist says, and β = 90° or β = 180° are both reachable;
* phone *aimed at the friend* (what a user does when an arrow appears) → β is the friend's angle off your walk,
  which can be anything up to 180°.

This is the only mechanism in this document that can produce a **constant 90° or 180°** error, and it needs no
code bug at all — it needs only the declared assumption (`±10°`) to be false in the field.

---

## 3. Q2 — the constant-90° class: which single mistake, if any, does our code make?

The question asks for the one mistake that produces *exactly 90°*. Checked, one candidate at a time, quoting
the line that would have to be wrong:

| candidate | the code | verdict |
|---|---|---|
| azimuth vs bearing convention | `RangeRateBearing.bearingOfVector(_ ux:_ uy:) = wrap360(atan2(ux, uy))` (`:230`) — 0 = north, 90 = east, correct compass convention; the pedometer fallback `velocity = (x: speed * sin(h), y: speed * cos(h))` (`RadarUWBCoordinator.swift:563`) matches it | **ruled out** |
| heading applied to the wrong axis | `arrowDeg = normalize(bearing − heading)` (`FindCompass.swift:176`) and the held re-projection `normalize(bearing − h)` (`:211`) — the heading enters once, with the correct sign | **ruled out** |
| pedometer forward vs screen up | the renderer rotates `location.north.fill` clockwise by `arrowDeg` with 0 = up = the phone's top edge (`FindFriendView.swift:398`), and `headingDegrees` is the top-edge heading — consistent | **ruled out** (as a *code* bug; the β mechanism above is the live version of this class) |
| cross-product handedness | there is no cross product in the live path — the near-field cost is a pure dot-product fit (`nearFieldCost`, `:346`); `TurnGuidance.shortestSignedDelta` (`:161`) is used only for the *prompt*, and its sign is pinned by tests | **ruled out** |
| role inversion (self/peer swapped) | `dx: peer.x - selfVel.x, dy: peer.y - selfVel.y` (`:610–611`) — Δv points peer-minus-self, matching `ρ̇ = r̂·(v_peer − v_self)`; the peer track is rebuilt with `dx + vx = v_peer` (`:368`, `:394`) | **ruled out** |
| the NI device-frame azimuth (+x right, ±pitch, 45° assumed pitch) | `UWBDirectionMath` / `UWBBearingSigma` — measured (7bac333) to be 26.9° wrong at 1 m with sign flips, **but this path is dead on our phones**: `direction == nil` 100 % of the time, so `directionSource` returns before it | **ruled out for this symptom** (it is the explanation for the *earlier* direction findings) |

**Answer to Q2.** No single line in the live pipeline is 90°-wrong. The 90° signature, if the field really
shows a constant 90°, is produced by β = 90° in (3) — the phone held perpendicular to the walk — or by a
heading that reads the *opposite* half-plane for a vertical phone (β = 180°, which the 7bac333 harness also
flagged as a sign-flip case). Which of those is happening on a real phone is a **measurement**, not a reading:
§8, E1. Nothing else in the code can make exactly 90°.

---

## 4. The measured mechanisms (all of them: distance right, arrow wrong)

Reproduce with `node tools/ranging/find_direction_analysis.mjs` (full output in §11) and with
`tools/ios/uwb_spike_pure_tests.sh` (the deterministic versions, on the real Swift port). Configuration is the
live one: 10 Hz, window 3, 25 samples, declared self σ 0.08, peer declared still at σ 0.30, ranging σ 0.05.

The `σ` column is what Find draws as the ±wedge (`Radar6.plotUWB` → `FindCompass.wedgeDeg`); `e>σ` is the
fraction of *accepted* arrows whose true error exceeds that wedge — a calibrated estimator reads ≈ 0.32.

| # | case (friend 4 m, you walk 1.3 m/s and turn 90°, the product's own manoeuvre) | accepted | med err | p90 | σ | e>σ |
|---|---|---|---|---|---|---|
| T4 | turn, friend **still**, velocity **live** (the honest baseline) | 100 % | **1.4°** | 3.3° | 4.9° | 0.01 |
| T4 | turn, friend still, velocity on the **0.5 s publish grid** (as shipped) | 100 % | 9.3° | 12.1° | 5.5° | 0.97 |
| T2 | **β = +20°** (phone 20° off the walk) | 100 % | 29.3° | 32.1° | 5.5° | 1.00 |
| T2 | **β = +45°** | 100 % | 54.3° | 57.1° | 5.5° | 1.00 |
| T2 | **β = +90°** | 100 % | 99.3° | 102.1° | 5.5° | 1.00 |
| T2 | **β = +180°** (heading reversed) | 100 % | 170.7° | 173.1° | 5.5° | 1.00 |
| T3 | friend **drifts 0.5 m/s** | 100 % | 35.5° | 38.4° | 5.5° | 1.00 |
| T3 | friend **crosses at 1.4 m/s** | 100 % | 45.5° | 47.3° | 6.9° | 1.00 |
| T3 | friend **walks away 1.3 m/s** | 100 % | 62.4° | 64.6° | 5.7° | 1.00 |
| T3 | friend **walks toward you 1.3 m/s** (the mutual find) | 100 % | **107.9°** | 110.2° | **5.9°** | 1.00 |
| T3 | friend toward you **and** β = 30° and the 0.5 s grid | 100 % | **137.9°** | 140.2° | 5.9° | 1.00 |
| T4 | **stop at 1.6 s** (window spans the stop, 0.5 s grid + 1.5 s stationary detection) | 90.3 % | **55.7°** | 62.0° | 13.0° | 0.96 |
| T4 | stop at a **random phase** (the per-stop number) | 71.3 % | 10.7° | 37.9° (max 130.5°) | 10.1° | 0.63; 6 % accepted-and->45° |
| T4 | **pivot in place** (turn standing still, PDR believes 0.8 m/s) | **0 %** | refused `peer_stationary`/`motion_too_small` | | | honest — but no arrow at all |
| T1 | **straight walk**, friend 20° off axis | 0.7 % | 7.9° | 7.9° | 8.4° | 0.50 |
| T1 | **straight walk**, friend 10° off axis (twin 20° < the 45° mirror limit) | 98.7 % | 7.2° | **33.4°** | 9.5° | 0.48 |

Read the table as the field report:

* **the honest baseline is excellent** (1.4°) — the maths, the port and the gates are sound;
* **every corrupted input is accepted 100 % of the time** with σ ≈ 5–13°, i.e. drawn inside a ±5–13° wedge —
  `e>σ ≈ 1.00` means the wedge is fiction in exactly the cases the field complains about;
* the distance is untouched in every row, because the metres come from `PrecisionRanging`, not from the solver.

### 4.1 Mechanism 5 — the σ that was computed and then thrown away

`OwnVelocityEstimator` computes an honest per-source σ. For a PDR walk at 1.1 m/s (cadence 1.8 Hz, model step
length 0.61 m): `speedσ = √((1.1·0.15)² + 0.1²) = 0.19`, and the direction term is
`headingSigmaDeg = √(accuracy² + declination² + bodyOffset²)`, i.e. 11.2° for a true-north heading of ±5°
accuracy and 15.0° for a magnetic one, so `cross = 1.1·dirσ·π/180` = 0.22–0.29 → **σ ≈ 0.29–0.35 m/s**
(0.31 is the mid-range value the test below pins).
The call site then drops it:

```swift
// RadarUWBCoordinator.swift:554–557
let velocity: (x: Double, y: Double)
if let provider = ownVelocityProvider {
    guard let v = provider(), v.east.isFinite, v.north.isFinite else { return latchedOr(native) }
    velocity = (x: v.east, y: v.north)            // ← v.sigmaMps is discarded here
```

and `RangeRateBearingTracker.note(rangeMeters:velocity:)` takes `(x, y)` — there is no σ parameter — and
writes `selfSigmaMps = 0.08` (`RangeRateBearingTracker.swift:76`, used at `:124–126`). The motion gate is
`rms|Δv| ≥ 3 × max σ` (`RangeRateBearing.swift:62` + `motionGate`), so:

```
3 × √(0.08² + 0.30²) = 0.93 m/s   (as shipped)      3 × √(0.31² + 0.30²) = 1.29 m/s   (honest PDR)
```

Pinned by `FindDirectionAnalysisTests.testTheDeclaredSelfSigmaDecidesWhetherASlowWalkSolvesAtAll`: the *same
window* at 0.95 m/s and 1.1 m/s solves with the hardcode and refuses `motion_too_small` with the honest σ.
The hardcode is therefore not cosmetic — it is the difference between an arrow and a refusal for a slow walk,
and it is what lets a 0.5 m/s drifting friend (T3 row 1, σ declared 0.3) look like "the friend is still".

---

## 5. The structural reason: σ prices noise, never a wrong model

`solveNearField` reports `σ = √(2·σ²_resid / curvature)` where `σ²_resid = cost/(n−1)`
(`RangeRateBearing.swift:498–502`). That is a *residual scatter* estimate. A systematically wrong input is not
scatter — it is a change of frame (β, eq. 2) or a wrong force (a walking friend, eq. 1 with the wrong Δv) —
and the fit absorbs it by choosing a different, self-consistent geometry whose residuals are just as small.
Hence every row of §4 with `e>σ = 1.00`. Nothing downstream can rescue this: `FindCompass`'s ≤25° wedge gate,
the `mirror_ambiguous` check, the motion gates and the latch all consume that σ. **Until the declared
input uncertainties (the PDR σ, the body-offset allowance, the peer-stationary σ) are added to the wedge, a
confidently wrong arrow is the *expected* output of this pipeline whenever an input assumption fails.**

---

## 6. Q3 — staleness, quantified: how wrong is an arrow solved at time T?

The latch holds the *world* bearing, so the arrow's error grows only through **relative** motion since T —
either yours or the friend's. `BearingLatch` prices exactly one of the two.

### 6.1 Your own motion — bounded, honestly

A held bearing is a direction **from a point**; walking `s` metres changes the true bearing by
`atan(s/ρ)` at standoff ρ. Rule 4 bounds it (`BearingLatch.swift:226`):

```swift
public static func travelBudgetM(standoffM: Double?) -> Double {
    guard let standoffM, standoffM.isFinite, standoffM > 0 else { return maxTravelM }
    let budget = tan(maxHoldErrorDeg * Double.pi / 180) * standoffM
    return min(maxTravelM, budget)
}
```

and `sigmaDeg(for:)` grows the wedge by the same `atan(travel/ρ)` (`:256–263`), so the arrow is withdrawn by
whichever fires first — both at 25°. Measured budget and the walking time it buys (1.4 m/s):

| standoff ρ | travel budget | time at 1.4 m/s | error if NOT withdrawn after 1 m / 3 m of travel |
|---|---|---|---|
| 0.5 m | 0.23 m | 0.17 s | 63.4° / 80.5° |
| 1 m | 0.47 m | 0.33 s | 45.0° / 71.6° |
| 3 m | 1.40 m | 1.00 s | 18.4° / 45.0° |
| 5 m | 2.33 m | 1.67 s | 11.4° / 31.0° |
| 10 m | 3.00 m (capped) | 2.14 s | 5.7° / 16.7° |

**Verdict: own-motion staleness is handled.** The arrow is withdrawn at ≤ 25° of worst-case error, and the
wedge says so on the way there. (The budget is worst-case — walking straight *at* the friend costs 0° — so it
is conservative, which is the right direction.)

### 6.2 The friend's motion — unbounded

The friend walking tangentially at speed `u` at constant range changes the true bearing by `atan(u·t/ρ)` and
the range by only `u²t²/2ρ`. At `u = 1.4 m/s`:

| standoff ρ | 25° of error after | 90° after | rule 2 (`maxUnexplainedRangeM = 0.35 m`) fires after |
|---|---|---|---|
| 0.5 m | **0.17 s** | 0.36 s | 0.42 s |
| 1 m | **0.33 s** | 0.71 s | 0.60 s |
| 3 m | **1.00 s** | 2.14 s | 1.03 s |
| 5 m | **1.67 s** | 3.57 s | 1.34 s |
| 10 m | **3.33 s** | 7.14 s | 1.90 s |

### 6.3 Why none of the five rules fires (the hole)

`BearingLatch.update` (`:144–219`) offers exactly five invalidations, and a moving friend around a still user
satisfies none:

1. `peer_changed` — same friend;
2. `distance_jumped` — needs `|Δρ| − own travel > 0.35 m`; tangential motion moves ρ by `u²t²/2ρ` (0.33 m at
   ρ = 3 m, t = 1 s) *and* the test is net of your own travel, so any walking of yours masks it further;
3. `ttl_expired` — keyed to **ranges stopping** (`:168`), and ranges keep arriving;
4. `travelled` — keyed to **your** travel, and you are still (the product tells you to be);
5. `bearing_changed` — needs a *fresh solve that disagrees*; while you are still, Δv = 0 and every solve
   refuses `motion_too_small` / `peer_stationary`, so no disagreement ever arrives.

Pinned by `FindDirectionAnalysisTests.testTheLatchHoldsWhileTheUserIsStillAndThePeerWalksAroundThem`: 30 s of
constant ranges at 3 m with `travelM` frozen → no invalidation, the arrow still held, and
`sigmaDeg(for:)` **still ±4°**. The friend can be 90° away by then (2.14 s at 1.4 m/s).

**Should the arrow be withdrawn? Yes — by a time budget the same shape as the travel budget.** The physics is
identical to rule 4 with the *friend's* motion in place of yours, and the code already contains the right
constant: the solve declared the friend stationary at σ = 0.3 m/s (`peerStationarySigmaMps`). Treating a
possibly-moving friend the way rule 4 treats a walking user gives

```
σ_hold(t) = σ_solve + atan(v_declared · (t − t_solve) / ρ),   v_declared = 0.3 m/s
withdraw when σ_hold > 25°  ⇔  t − t_solve > tan(25°)·ρ / 0.3 = 1.55·ρ  seconds
```

i.e. **1.6 s at 1 m, 4.7 s at 3 m, 7.8 s at 5 m** — the arrow dies of old age instead of living forever, and
it dies through the *wedge* (the same 25° gate), so no new UI state is needed. With the honest worst case
(1.4 m/s) it would be 0.33 s at 1 m — too aggressive for a product that asks you to stop and read, which is
why the declared 0.3 m/s (the assumption the arrow is *already* resting on) is the defensible number.

Note the asymmetry this fixes: today a held arrow is bounded by your *own* motion and by nothing else, while
the one thing the product cannot see (the friend's motion) is the one thing a range-only, no-peer-velocity
estimator can never re-measure while you stand still. §9.

---

## 7. Ranked verdict

| rank | cause | file:line | signature | confidence |
|---|---|---|---|---|
| **1** | **The friend is walking while the solver declares them stationary.** `peerVel == nil` (no wire frame), σ declared 0.3; the motion gate passes on your motion alone. | `RangeRateBearingTracker.swift:16` (the declaration), `:111` (`peerVelocity` defaults to nil and no call site fills it), `RangeRateBearing.swift:62` (the gate), `UWB-DIRECTION.md §5.3` (the declared limit the latch does not enforce) | persistent, large (35–108° median), correct the moment the friend stands still; the wedge stays ±6°; the *metres* never move | high (measured 100 % accepted; the mutual-find case is the common field case) |
| **2** | **β: the PDR velocity direction is the device heading, not the walking direction.** Error = −β exactly; the declared ±10° allowance never reaches the wedge. | `OwnVelocityEstimator.swift:80` (`bodyOffsetAllowanceDeg`), `estimate` PDR branch (`vector(speed:bearingDeg:)`), `RadarUWBCoordinator.swift:556` (σ dropped) | error tracks *how the phone is held*; worst when the phone is aimed at the friend; constant 90°/180° classes live here | high (proved algebraically + numerically; magnitude of β in the field is the one unmeasured number — §8 E1) |
| **3** | **The stop transient**: 0.5 s publish + 1.5 s stationary detection outlive the stop; the ranges are constant while the solver still believes you are walking. | `OwnVelocitySource.swift:14` (`publishIntervalSec = 0.5`), `OwnVelocityEstimator.swift:60` (`stationaryAfterMs = 1_500`), `RangeRateBearingTracker.swift:58` (25 samples ≈ 2.5 s) | appears in the ~2 s *after you stop* — exactly when the copy says "hold still for a second"; rule 5 then swaps a good held arrow for it | high (measured: windows spanning the stop are 90 % accepted at 55° median) |
| **4** | **The latch never ages the arrow while both are still** — no rule keys on the friend's motion, so #1–#3 are frozen on screen at their original ±σ. | `BearingLatch.swift:82` (`ttlMs` keyed to ranges *arriving*), `:92` (radial-only), `:168`, `:226` (own travel only), `:256` (wedge grows with own travel only) | arrow stops following reality while the wedge stays thin; the friend can walk around you | proven (test pins it) |
| **5** | **The declared self σ is a hardcoded 0.08** and `OwnVelocity.sigmaMps` is discarded → the motion gate is 0.93 m/s instead of 1.29 m/s, and the PDR's honest σ never prices the wedge. | `RangeRateBearingTracker.swift:76`, `:124`, `RadarUWBCoordinator.swift:554–557` | a slow walk or a drifting friend produces an arrow the honest σ would refuse | proven (test pins the verdict flip at 0.95–1.1 m/s) |
| 6 | The 0.5 s publish staircase during a turn: 9.3° median bias vs 1.4° live, σ unchanged (`e>σ = 0.97`). | `OwnVelocitySource.swift:14` | a consistent ~10° sag during/after a turn, self-healing | measured |
| 7 | The mirror leak: twins within `mirrorSeparationDeg = 45` are never tested → a straight walk with the friend ≤ ~20° off the walk axis accepts up to 38° of error at σ 9.5°. | `RangeRateBearing.swift:66`, `:465` | only on a *straight* walk with the friend nearly fore/aft — the copy's turn avoids it | measured |
| 8 | Render-heading smoothing lag (α = 0.28 → ~23° transient at 90°/s) and no age gate on the render heading: if the compass stream stops, the arrow stops following your rotation entirely. | `RadarDirection.swift:40`, `FindCompass.swift:148` (`headingUsable` checks finiteness + accuracy, never age) | turn in place: the arrow lags ~0.3 s (lag) or does not move at all (frozen stream) | derived; the frozen-stream case needs a phone (§8 E5) |

**Ruled out, with the reason:** every axis/convention/role candidate of §3 (quoted, all correct); the NI
45°-pitch azimuth error (real, measured by 7bac333, but a dead path at `has_direction` 0 %); a constant
compass/declination bias (cancels — §2.2); "no direction data rendered as north" (`headingAccuracyDegrees`
starts at −1 = unusable, `AppState.swift:228` + `FindCompass.headingUsable`); a straight walk's 180° mirror
(refused 300/300); a pivot-in-place turn (refused honestly — though that also means *no arrow at all*, which
is its own field finding).

---

## 8. Q4 — the smallest set of experiments, ranked by information per field minute

All of them need only the two phones, the DEBUG build and the tape marks from
`docs/ops/UWB-FIELD-TEST.md` / `IOS-UWB-SPIKE.md`. Together they separate #1–#4 cleanly: **#1 needs the friend
to move, #2 needs the phone to be held differently, #3 needs a stop, #4 needs time.**

| # | experiment | minutes | what it discriminates | the one number to record |
|---|---|---|---|---|
| **E1** | **Three grips, one geometry.** The friend stands on a mark at ~4 m, 90° off your path. You do the prescribed walk–turn–stop three times, holding the phone (a) flat, screen up, top edge along your walk, (b) vertical, the reading pose, (c) **aimed at the friend** the whole way. Same tape marks each time. | 3 | **β (#2) against everything else.** If (a) is right and (b)/(c) are off by a roughly constant angle that grows with how far the phone is off the walk → β. If (a) is also off → #1/#3. | the **signed** arrow error at the moment the arrow settles, per grip |
| **E2** | **Still friend vs walking friend.** Same geometry twice: pass 1 the friend stands still, pass 2 the friend walks *toward you* at normal pace while you do the same walk–turn. | 2 | **#1 (undeclared walking friend) against all.** Prediction: pass 1 ≈ a few degrees, pass 2 ≈ 90–140° off, same metres. If pass 2 is also fine, #1 is *not* the field cause and #2/#3 are. | the signed error in both passes |
| **E3** | **The stop.** Walk, turn, stop dead; keep watching the arrow for 5 s. Repeat 5× with different stop timing. | 2 | **#3 (stop transient) + #4 (freeze)**: does the arrow *change* in the ~2 s after you stop (transient replacing a good arrow, rule 5), and then never move again (freeze) while the friend, on a signal, walks 3 m to your side? | whether the arrow changed within 2 s of the stop, and the error 5 s later |
| **E4** | **The frozen compass check.** Arrow up, then rotate in place 90° without walking. | 0.5 | **#8**: does the arrow follow your rotation (it must, live), lag ~0.3 s, or not move at all (a frozen heading stream — then everything downstream is meaningless)? | does the arrow track the rotation |
| **E5** | **Mirror sanity (optional).** Walk *straight* at the friend, no turn, with the friend abeam at 3 m, then 10–20° off your path. | 1 | confirms the refusal (no arrow) and the 45°-leak prediction: abeam → `mirror_ambiguous` no arrow; 10–20° off → an arrow appears and is wrong ~1 time in 2. | arrow / no-arrow, and the error when it appears |

**The one DEBUG instrumentation that makes E1 quantitative** (three lines, none of them shipped; this
branch does not change product code):

```swift
// AppState.swift, next to applyOwnVelocity(_:now:)   — β is the one number E1 needs on the phone:
// the device heading against the GPS course while you are walking.
#if DEBUG
var debugHeadingVsCourseDeg: Double? {                    // nil unless both are fresh
    guard let g = lastLocation, g.speed > OwnVelocityEstimator.gpsMinSpeedMps,
          g.course >= 0, g.courseAccuracy >= 0, headingDegrees.isFinite else { return nil }
    return RadarDirectionMath.normalizeDegrees(headingDegrees - g.course)
}
#endif
```

plus printing it on the DEBUG Find line (`FindPathStatus.Inputs` already exists for exactly this pattern).
`OwnVelocityEstimator` already *has* both inputs — it calibrates the step length from the GPS course
(`ingest(gps:)`) — so this is a readout, not a new sensor. A second useful field: the *solved* bearing and σ
(`uwbCoordinator.latchedBearing(for:)` exists, `RadarUWBCoordinator.swift:451`) next to the arrow, so the
signed error can be computed against the friend's known mark.

---

## 9. Fix catalogue (not applied on this branch — each is one reviewable change)

Ordered by expected field impact, not by size:

1. **Put the friend's velocity on the wire** (kills #1, the top cause). The frame is designed and the
   simulator already models it: a 12-byte `PEER_VELOCITY` (`tools/ranging/velocity_bearing_sim.mjs`
   `encodePeerVelocity`, `core/ranging/velocity_msg.mjs`), and `RangeRateBearingTracker.note` already takes
   `peerVelocity: [RangeRateBearing.VelocitySample]?` (`:111`) — the parameter is *never filled* because the
   iOS call site has nothing to put in it (`RadarUWBCoordinator.swift:565`). §5.3's own sentence is the
   spec: "the recovered arrow is only good while the friend is roughly still".
2. **Age the held arrow** (kills #4, bounds #1's residue): in `BearingLatch.sigmaDeg(for:)`, add the
   time-since-solve term next to the travel term —
   `+ Self.travelGrowthDeg(standoffM: held.rangeM, travelM: vDeclared * dtSeconds)` with
   `vDeclared = peerStationarySigmaMps` (0.3 m/s, the assumption the hold already rests on). The existing
   `held.atMs` clock and the ≤25° wedge gate do the rest; no new UI state. §6.3.
3. **Price β and the PDR σ into the wedge** (makes #2/#5 honest instead of wrong): pass
   `OwnVelocity.sigmaMps` through `ownVelocityProvider` → `note(velocity:)` (add a σ to the tuple,
   `RadarUWBCoordinator.swift:554–557` + `RangeRateBearingTracker.swift:108`), and add the
   `bodyOffsetAllowanceDeg` (10°) and the residual heading accuracy to the solve's σ in quadrature, so the
   wedge is `σ_resid ⊕ σ_heading` — a rotated input then widens the wedge instead of rotating the arrow.
4. **Feed the solver a live velocity** (kills #3, halves #6): publish `OwnVelocity` on every NI sample
   (`RadarUWBCoordinator.directionSource` already runs at that rate) instead of every 0.5 s, and gate the
   solve on "the estimate is younger than ~200 ms"; 9.3° of staircase bias → 1.4° (harness T4).
5. **Test the twin inside the exclusion** (closes the 45° leak, `RangeRateBearing.swift:465`): search the
   rival over the *whole* circle and refuse only when the twin is outside `maxSigmaDeg`-worth of separation,
   rather than not looking for it at all.
6. *(optional, cheap)* Report `mirrorSeparationDeg`-scale ambiguity honestly for near-collinear windows:
   `TurnGuidance.isTurnInProgress` is already computed — a window with no rotation in it is the
   collinear case, and it could refuse before fitting.

---

## 10. What still needs a real device

Everything in §4 is measured on the solver, not on a phone. These are the numbers only a phone can give:

* **β in the field, per grip** — the magnitude of `heading − GPS course` while walking with Find open
  (E1). This is the single number that decides whether #2 is a 10° nuisance or the dominant cause, and
  whether β = 90°/180° (a vertical phone reading the opposite half-plane) actually happens — CoreMotion's
  heading for a near-vertical device is a device behaviour this analysis deliberately does not guess.
* **The real NI update rate and range noise at 1–5 m** (`uwb_sample`'s `distance_cm` series): the harness
  assumes 10 Hz and σ = 5 cm. At a lower rate the 3-sample slope is noisier in proportion
  (σ_slope = σ_ρ/(√2·dt)), which widens the honest wedge and changes the *absolute* numbers of §4
  (though not a single mechanism).
* **Whether a solve actually lands in the stop window on a real walk** (E3): the 0.5 s/1.5 s constants are
  the code's, but the *cadence* of CMPedometer on a real phone is not.
* **Whether the compass stream ever freezes** (E4) — the render heading has no age gate.
* **CLHeading.headingAccuracy in the two natural grips** — with `compassMaxAccuracyDeg = 45` (`Radar6.swift:35`)
  the arrow is drawn with a heading the OS itself says may be 44° off, and (3) turns that straight into the arrow.

---

## 11. Reproducing every number in this document

```bash
# 1. The Monte Carlo tables of §4/§6 (seeded, deterministic, ~2 s):
node tools/ranging/find_direction_analysis.mjs --trials 300

# 2. The deterministic versions of the same mechanisms, on the REAL Swift port (§ 'tests'):
export PATH=$HOME/.cache/swift-root/usr/libexec/swift/6.3.2/bin:$PATH
export LD_LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64 LIBRARY_PATH=$HOME/.cache/swift-root/usr/lib64
export TMPDIR=$HOME/.cache/tmp
tools/ios/uwb_spike_pure_tests.sh

# 3. The reference solver's own contract (unchanged by this branch):
node core/ranging/gen_velocity_bearing.mjs --check
node --test core/ranging/velocity_bearing.test.mjs
```

### 11.1 Pasted: `node tools/ranging/find_direction_analysis.mjs --trials 300`

```
FIND-DIRECTION-ANALYSIS harness — 300 trials per case, seeded, deterministic.
iOS live configuration: dt=0.1 s, window=3, 25 samples, self σ declared 0.08, peer declared still σ 0.30.
"sigma" = the σ the solver reports (the ±wedge Find draws); "e>σ" = accepted arrows whose true
error exceeds that σ (a calibrated estimator says ~0.32; 1.00 means the wedge is pure fiction).

## T1 — identifiability: a straight walk past a still friend (peer 5 m, B deg off the walk axis)
case                                                   ok   medErr p90Err maxErr sigma >45 >90 e>σ
straight, friend 90 deg off axis                      0.000       -       -       -     0.0    0    0     -   refusals={"mirror_ambiguous":300}
straight, friend 45 deg off axis                      0.000       -       -       -     0.0    0    0     -   refusals={"mirror_ambiguous":300}
straight, friend 20 deg off axis                      0.007     7.9     7.9     7.9     8.4    0    0  0.50   refusals={"mirror_ambiguous":298}
straight, friend 10 deg off axis (twin 20 deg < the 45 deg mirror limit)  0.987     7.2    33.4    38.4     9.5    0    0  0.48   refusals={"mirror_ambiguous":2,"uncertain":2}

## T2 — β: the phone is held off the walking direction (the velocity direction is rotated by β)
case                                                   ok   medErr p90Err maxErr sigma >45 >90 e>σ
90 deg turn, friend still, β = 0 (control)            1.000     9.3    12.1    15.5     5.5    0    0  0.97
90 deg turn, friend still, β = +20                    1.000    29.3    32.1    35.5     5.5    0    0  1.00
90 deg turn, friend still, β = +45                    1.000    54.3    57.1    60.5     5.5  300    0  1.00
90 deg turn, friend still, β = +90                    1.000    99.3   102.1   105.5     5.5  300  300  1.00
90 deg turn, friend still, β = +180 (heading reversed) 1.000   170.7   173.1   176.7     5.5  300  300  1.00

## T3 — the friend is walking while the solver declares them still (peerVel = nil)
case                                                   ok   medErr p90Err maxErr sigma >45 >90 e>σ
friend still (control)                                1.000     9.3    12.1    15.5     5.5    0    0  0.97
friend drifts 0.5 m/s                                 1.000    35.5    38.4    42.1     5.5    0    0  1.00
friend crosses at 1.4 m/s                             1.000    45.5    47.3    50.3     6.9  202    0  1.00
friend walks away 1.3 m/s                             1.000    62.4    64.6    66.6     5.7  300    0  1.00
friend walks TOWARD you 1.3 m/s (the mutual find)     1.000   107.9   110.2   113.2     5.9  300  300  1.00
friend walks toward you, phone +30 deg, 0.5 s publish  1.000   137.9   140.2   143.2     5.9  300  300  1.00

## T4 — the publish cadence and the stop (friend still, phone aligned)
case                                                   ok   medErr p90Err maxErr sigma >45 >90 e>σ
90 deg turn, velocity LIVE (control)                  1.000     1.4     3.3     5.9     4.9    0    0  0.01
90 deg turn, velocity on the 0.5 s publish grid       1.000     9.3    12.1    15.5     5.5    0    0  0.97
user stops at 1.6 s, velocity live (control)          1.000     2.2     5.5     9.7     7.4    0    0  0.04
user stops at 1.6 s, 0.5 s grid + 1.5 s stationary detection  0.903    55.7    62.0    67.3    13.0  250    0  0.96   refusals={"mirror_ambiguous":28,"uncertain":1}
stop at a random phase in [0.8, 2.4] s                0.713    10.7    37.9   130.5    10.1   18    2  0.63   refusals={"motion_too_small":54,"mirror_ambiguous":27,"uncertain":5}
pivot in place: true speed 0.08 m/s, PDR believes 0.8 m/s  0.000       -       -       -     0.0    0    0     -   refusals={"peer_stationary":248,"motion_too_small":52}

## T5 — staleness in degrees (closed form; see doc §6)
standoff   own travel budget (rule 4)   seconds at 1.4 m/s   peer tangential 1.4 m/s
   0.5 m       0.23 m                0.17 s        25 deg in 0.17 s
     1 m       0.47 m                0.33 s        25 deg in 0.33 s
     3 m       1.40 m                1.00 s        25 deg in 1.00 s
     5 m       2.33 m                1.67 s        25 deg in 1.67 s
    10 m       3.00 m                2.14 s        25 deg in 3.33 s
Own motion is bounded at 25 deg by BearingLatch rule 4 + the wedge growth (the same formula).
Peer motion is bounded by NOTHING: no rule keys on it while the user is still (doc §6.3).
```

### 11.2 Pasted: `tools/ios/uwb_spike_pure_tests.sh` (the deterministic mechanism tests, on the real Swift port)

```
Test Suite 'FindDirectionAnalysisTests' started at 2026-12-13 10:15:02.261
Test Case 'FindDirectionAnalysisTests.testAPhoneHeldOffTheWalkingDirectionRotatesTheBearingOneForOneAndTheSigmaDoesNotSeeIt' passed (0.007 seconds)
Test Case 'FindDirectionAnalysisTests.testASolveThatLandsInAStoppedWalkWindowIsAcceptedWrong' passed (0.004 seconds)
Test Case 'FindDirectionAnalysisTests.testAWalkingPeerIsSolvedConfidentlyWrongWhileTheModelDeclaresItStill' passed (0.002 seconds)
Test Case 'FindDirectionAnalysisTests.testStraightWalkPastAStillPeerIsExactlyMirrorSymmetricAndRefused' passed (0.002 seconds)
Test Case 'FindDirectionAnalysisTests.testTheDeclaredSelfSigmaDecidesWhetherASlowWalkSolvesAtAll' passed (0.004 seconds)
Test Case 'FindDirectionAnalysisTests.testTheLatchHoldsWhileTheUserIsStillAndThePeerWalksAroundThem' passed (0.0 seconds)
Test Suite 'FindDirectionAnalysisTests' passed at 2026-12-13 10:15:02.282
	 Executed 6 tests, with 0 failures (0 unexpected) in 0.021 (0.021) seconds
...
Test Suite 'All tests' passed at 2026-12-13 10:15:06.359
	 Executed 246 tests, with 0 failures (0 unexpected) in 4.73 (4.73) seconds
```

(246 = the 240 tests this lane ran before this branch + the 6 mechanism tests. Baseline before the change:
`Executed 240 tests, with 0 failures`.)

### 11.3 Files on this branch

| file | what it is |
|---|---|
| `docs/ops/FIND-DIRECTION-ANALYSIS.md` | this document |
| `tools/ranging/find_direction_analysis.mjs` | the measurement harness (§11.1); drives the repo's own reference solver in the iOS live configuration |
| `ios/LinkUpTests/FindDirectionAnalysisTests.swift` | the deterministic mechanism tests (§11.2), on the real `RangeRateBearing` / `BearingLatch` |
| `tools/ios/uwb_spike_pure_tests.sh` | adds `Signal/RangeRateBearing.swift` + the new test file to the pure lane (two list entries, no other change) |

No product code was changed on this branch.
