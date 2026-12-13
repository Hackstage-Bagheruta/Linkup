# FIND-DIRECTION-TELEMETRY — one record per obtained Find arrow, and the mirror twin it beat

**Task `b38f79f6`.** Branch `feat/find-direction-telemetry`, off `origin/feat/field-build-all` @ `b9bbdee`.
**Debug-only. No wire change. No behaviour change. Nothing merged.**

The field report this answers: *QR pairing works, the UWB **distance** is accurate, and the Find compass
**direction** is sometimes plainly wrong — the arrow points the wrong way while the metres are right.*

This document has four parts, in the order a reader needs them:

1. **What the captured evidence already says** — the numbers already on disk, quoted, and what they can and cannot prove.
2. **Ranked hypotheses** for wrong-direction-with-good-distance, each tied to a `file:line` and to the signature it predicts.
3. **The instrumentation** — one DEBUG-only `find_bearing` record per obtained arrow, and how to read it with the triage tool.
4. **What was proven here and what still needs a phone.**

---

## 1. The evidence already captured, and what it can and cannot prove

### 1.1 There is no native direction on our phones. The arrow is OURS.

This is the single most important fact in the file, and it was measured, not assumed:

> `uwb_sample N` / `distance min p50 p90 max` / `direction x/y has_direction=true` — **`direction 0/N` is the
> expected iPhone 15 Pro result: Find derives its own bearing from motion + compass**, and the plan copy says so.
> — `docs/ops/IOS-UWB-SPIKE.md:609`

> `uwb_caps` on our iPhone 15 Pro logs `precise_distance=true, direction=false, camera_assistance=true`: without
> camera assistance a Nearby Interaction session gives a peer DISTANCE in centimetres and NO arrow.
> — `ios/LinkUp/Radar/RangeRateBearingTracker.swift:10-13` (and `ios/LinkUp/Signal/RangeRateBearing.swift:10-13`)

So on the phones in the field: `NINearbyObject.direction` is `nil` on every sample, `has_direction` is 0 %, and the
arrow the user sees is produced by `RangeRateBearing` — the **own-velocity solver** — from the range *rate* and the
walker's pedometer/heading velocity, gated by `BearingLatch` and prompted by `TurnGuidance` ("turn left or right
until the arrow appears", `ios/LinkUp/Signal/TurnGuidance.swift:227`).

**What this proves:** any hypothesis about the *native* NI projection (`UWBFindAzimuth`, the pitch model, the
`minHorizontalProjection` guard) is **unreachable** on these phones. **What it cannot prove:** that the pitch work
was wasted — a future phone or a camera-assisted session would land on that path, and `find_bearing.source` exists
to say which path produced an arrow.

### 1.2 Direction errors of measured size, from the repo's own numbers

| Where | Number | Quote |
|---|---|---|
| `docs/ops/RADAR-FIELD-CHECK.md:167` | **±60°, sign depends on turn direction** | "the RC6 signature: +~60° one way, −~60° the other" — a *turn-dependent* error, not a constant offset |
| `docs/ops/RADAR-FIELD-CHECK.md:264` | **+72° filtered vs +1° raw** | "ADV-TURN … cw 12 s: filtered +72° / raw +1°" — a *filtering* error: the smoothed heading lagged a 12 s turn by 71° |
| `docs/ops/RADAR-FIELD-CHECK.md:170` | **≈ +6°** | "`CompassSensorTracker` azimuth is magnetic while the GPS bearing is true north (≈ +6°" — a constant *declination* offset |
| `ios/LinkUp/Signal/BearingLatch.swift:250-255` | **54.5° behind a ±2.0° cone** | "a measured 54.5° of true error behind a ±2.0° cone" — the latch **held** a bearing 54.5° wrong |
| `ios/LinkUp/Signal/BearingLatch.swift:22` | **56° at a 2 m standoff** | "3 m of travel swings the true bearing by `atan(3 / 2)` = 56°" — *hold* drift as a function of standoff |
| `ios/LinkUp/Signal/BearingLatch.swift:85-91` | **48°** | "the old bare 1.5 m threshold … let the arrow sit 48 deg wrong" — a *moving peer* the range alone could not see |
| commit `7bac333` (bearing error budget) | **26.9° / 14.2° / 5.8° at 1 / 2 / 5 m, sign flip < 1.5 m** | the 45° pitch constant, priced: *distance-dependent, intermittent, invisible in the range* |
| `docs/ops/IOS-UWB-SPIKE.md:232` | **12 of 769 plots (1.6 %)** | "`radar_plot` reported `bearing: true` in only 12 of 769 plots" — how rare a direction was before UWB |

### 1.3 What this evidence can and cannot prove

**Can prove.** Direction errors of 45–72° have been observed and recorded, they are **not** one constant number,
they appear at standoff distances of 1–5 m, and they are *asymmetric in the turn direction* (+60 one way, −60 the
other; +72 filtered vs +1 raw). A constant offset (declination, a swapped axis, an inverted role) does **not** fit
a sign that follows the turn; a filter-lag and a mirror-pick do.

**Cannot prove — and this is the honest gap this branch exists to close:**

* No captured record names **which of two possible bearings** the solver drew. Until now the log could say "an arrow
  was drawn at 137°" and never "and the other candidate was 43°, 94° away, for 9 % more cost". Every hypothesis
  below that involves *choosing between two answers* was unobservable in the field log.
* No captured record carries **both the magnetic and the true heading** in the same line, so the declination skew
  could only ever be inferred by comparing two different readings.
* The spike's `uwb_sample` records the raw distance and `has_direction`, never the *drawn arrow* — and `arrow_obtained`
  (`ios/LinkUp/Logging/EventLogger.swift:644-658`) carries only `bearing`, `sigma`, `travel_cm`, pinned by
  `GuidedTurnLogTests`.
* Whether the offsets were stable per pair or random: the ±60°/RC6 and +72°/ADV-TURN numbers are from **modelled
  replays and single observations**, not from a population of arrows. That is a property of a *set* of arrows, and
  no set of arrows with their inputs has ever been captured.

---

## 2. Ranked hypotheses

Ranked by (a) reachability on an iPhone 15 Pro, where there is no native direction, and (b) how well the captured
signature fits. Each names the signature it predicts, which is exactly what `find_bearing` is built to read.

### H1 — The solver picked the wrong MIRROR basin. (Ranked first: reachable, fits the signature, and unobservable until now)

The range rate is a projection: `rho_dot = r_hat · delta_v` (`ios/LinkUp/Signal/RangeRateBearing.swift:16-18`).
That equation is **mirror-symmetric about the walk direction** — two bearings, one on each side of the path, fit the
same `rho_dot` sequence. The solver knows this and refuses when the two costs are close:

```swift
if abs(wrap180(rival - theta)) > mirrorSeparationDeg {
    if rivalCost - cost1 <= ambiguousCostRatio * cost1 + 1e-12 {
        return BearingEstimate(verdict: .refuse, reason: "mirror_ambiguous", ...)
```

— `ios/LinkUp/Signal/RangeRateBearing.swift:477-480` on the base (`b9bbdee`), and the runner-up `rival` was **discarded**
on every path. Two consequences, both quotable:

* `mirrorSeparationDeg = 45` (`:66`) and `ambiguousCostRatio = 1.1` (`:67`) — but the comparison is on the
  **difference** against `1.1 × cost1`, so the band really reaches `rivalCost <= 2.1 × chosenCost`. The constant's
  name reads like a cost ratio and the code uses it as a difference ratio. That is pre-existing in **both** the Swift
  port and the JS twin (`core/ranging/velocity_bearing.mjs:576`, word for word), and this branch deliberately does
  not "fix" it — it makes it measurable instead.
* A drawn arrow therefore needs only a cost margin **above 1.1**, which the red proof measures as a *narrow* window
  (below, §4.2: a 5° walked curve at 2 cm range noise draws at a margin of 1.15, i.e. the twin costs 2.15× — a
  decision made on 15 %).

**Signature it predicts:** errors near the *separation* between the two candidates, so ~45–180° (here `sep` is
typically 100–140°); **intermittent** (the margin depends on the walked curve and the noise, so the same pair is
right one minute and wrong the next); **independent of distance** (a mirror is a direction choice, not a range
error); and the drawn arrow **flips sign with the walk heading**, which matches the RC6 "+60 one way, −60 the
other" signature. Crucially the *distance stays perfect*, because the range is a different measurement that the
mirror does not touch.

**How `find_bearing` settles it:** `cand_a_deg` (drawn) vs `cand_b_deg` (the twin), `sep_deg`, `margin_pct` and
`ambiguous`, per arrow. With `--truth`, the report prints `mirror N/M drawn arrows were FURTHER from the truth than
the candidate they beat` — a sentence that could not be written before.

### H2 — The walker's velocity vector is built from the PHONE heading, not the WALK direction. (Ranked second: reachable, produces a *doubling*)

The solver's only directional input is the walker's own velocity. With no GPS Doppler fix — indoors, which is where
the demo runs — it is built from pedometer speed along the **device heading**:

```swift
velocity = (x: speed * sin(headingRad), y: speed * cos(headingRad))   // RadarUWBCoordinator.swift:573-574
...
let v = Self.vector(speed: speed, bearingDeg: h.headingDeg)            // OwnVelocityEstimator.swift:296
```

`bodyOffsetAllowanceDeg = 10.0` (`ios/LinkUp/Signal/OwnVelocityEstimator.swift:80`) is the code's own admission that
the phone may not point along the walk. **The error doubles**: if the phone is held `ε` off the walk direction, the
recovered bearing is rotated by `−ε` *and* the arrow is drawn relative to a heading `+ε` off the walk, so the screen
error is `≈ 2ε`. Holding the phone at 30° to look at the screen while walking straight gives a **60°** arrow error —
the RC6 number again — and holding it perpendicular to the walk direction gives **180°: the arrow points exactly
backwards** while the metres are right.

**Signature it predicts:** errors that track *how the phone is held*, not where the friend is; a doubling of the
phone-vs-walk angle; a 180° inversion when the phone faces across the walk. **How `find_bearing` settles it:** the
per-arrow `hdg_*` columns against `win_turn_deg`/`curve_deg_m` show whether the walked path and the heading were
the same direction while the arrow was being solved. (It cannot prove it alone — it needs the walk to be done
deliberately twice, once holding the phone dead ahead and once at an angle. That is a two-minute field experiment.)

### H3 — The heading is magnetic, or the smoothed heading lags. (Ranked third: reachable, produces a *drift* or a *turn-time* error)

* `AppState.swift:146`: `let heading = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading`.
  `CLHeading` reports `trueHeading == -1` until it has a location fix, so **indoors the PDR velocity is magnetic**,
  and the arrow inherits the local declination (≈ +6° in `docs/ops/RADAR-FIELD-CHECK.md:170`, up to 10° is budgeted at
  `OwnVelocityEstimator.swift:78`).
* `AppState.swift:1370-1375` passes the **smoothed** heading into both the velocity and the arrow, and
  `docs/ops/RADAR-FIELD-CHECK.md:264` measured that smoothing at **+72° filtered vs +1° raw on a 12 s clockwise
  turn** — a *turn-time* error, worst exactly when the user is doing what the prompt asks ("turn left or right").

**Signature it predicts:** `drift` — a small constant offset that follows the declination; or a *transient* large
error that appears only while the user is turning and decays once they stop. **How `find_bearing` settles it:**
`hdg_mag`, `hdg_true`, `decl_deg`, `hdg_acc_deg` are in every record, so a run in which `hdg_true` is `-1` (no
declination available) is visible per arrow, and `arrow_age_ms`/`fresh` say whether the arrow was drawn from a
solve that predates the turn.

### H4 — A held arrow drifting past its own wedge. (Ranked fourth: reachable, bounded, already half-fixed)

`BearingLatch` holds a bearing across refusals on purpose, and its own doc quotes the failure: "a measured 54.5° of
true error behind a ±2.0° cone" (`ios/LinkUp/Signal/BearingLatch.swift:250-255`). The travel rule now prices the hold
as `atan(travel / standoff)` (`BearingLatch.swift:22`, 56° for 3 m at a 2 m standoff) and the wedge grows with it (`sigmaDeg(for:)`,
`BearingLatch.swift:256-263`), so the *screen* should refuse before the hold lies. This is the one hypothesis with an existing,
measured field number attached (54.5°).

**Signature it predicts:** error grows with the arrow's **age** and with the walker's travel, and the wedge on screen
widens at the same time; the error is bounded by `maxHoldErrorDeg = 25` (`ios/LinkUp/Signal/BearingLatch.swift:106`) once the rule fires. **How
`find_bearing` settles it:** `arrow_age_ms`, `fresh`, `travel_cm`, `travel_prompt_cm` and `distance_cm` per arrow
make "error vs age" a one-line correlation instead of an argument.

### H5 — A walking peer, declared stationary. (Ranked fifth: reachable, and the one the range cannot see)

`RangeRateBearingTracker` puts no peer velocity on the wire: "peerVel is nil and the peer is declared stationary
with `peerStationarySigmaMps`" (`ios/LinkUp/Radar/RangeRateBearingTracker.swift:15-19`). A peer who walks contributes
up to ~1.4 m/s that the solver attributes to the wrong thing, and `BearingLatch.swift:85-91` (the `maxUnexplainedRangeM` rule) quotes the measured
consequence: "let the arrow sit 48 deg wrong".

**Signature it predicts:** errors only when the *friend* moves, at constant range (a side-step moves the bearing and
barely moves the range). **How `find_bearing` settles it:** `range_rate_cms` with its sign, next to `curve_deg_m` —
a side-stepping peer shows as a bearing change the range rate cannot explain, and the latch's `distance_jumped`
invalidation should fire. (The record cannot see the peer's own motion; that needs the friend's log — pass both
phones' files.)

### Ruled out by the evidence, and why

* **A constant magnetic-vs-true offset in the live compass arrow.** Commit `7bac333` proved it cancels exactly in the
  live path: `worldBearing = heading + azimuth`, `arrow = worldBearing − heading`, both through the same
  `headingDegrees` property (`AppState.swift:146` → `FindCompass.swift:176`). 6 offsets × 4 headings × 5 azimuths
  = 0.0°. **But** that proof covers the *native* path only. On the velocity path the heading enters the *velocity
  vector*, not as a pair of cancelling terms — so H3 stays live for the arrows we actually draw.
* **The 45° pitch constant** (`UWBDirectionMath.defaultPitchRadians`, the dominant term of `7bac333`, 38.8865° red
  → 0.0000° green in `af75eda`). Unreachable: it multiplies `NINearbyObject.direction`, which is `nil` on our phones.
* **A `0°` "no direction rendered as north" error.** Nothing draws an arrow without a bearing: `FindCompass.step`
  refuses (`bearingKnown` gate, `FindCompass.swift:170`) and `UWBFindFeed.plot`
  (`ios/LinkUp/Radar/UWBFindBearing.swift:342`) returns `bearingKnown: false` for a NaN bearing. The screen says *Look around*; it does not invent north.
* **Range-rate divergence from the range step** (`7bac333`'s "a 0.2 m range step is 1.0 m/s of fake rate"). Reachable
  but it produces *refusals* (a fat sigma), not confident wrong arrows.

---

## 3. The instrumentation

### 3.1 One `find_bearing` record per obtained arrow

DEBUG only. The type, the `LogEventName` case, the logger method and both call sites are inside `#if DEBUG`, and
`FindBearingEventTests.testEveryFindBearingSymbolSitsInsideDebug` greps the whole iOS tree for the symbols outside a
`#if DEBUG` block — the same class of guard `UWBFindTokenTests.testReleaseSourcesCarryNoTokenPath` applies to the
RANGE carrier.

It fires **once per obtained arrow**, i.e. exactly when `RadarUWBCoordinator`'s latch *changes* its held bearing
(`RadarUWBCoordinator.swift:581` on the base, `:597-617` here — the same condition `arrow_obtained` fires on), bounded at 5/s so a flapping latch
cannot turn one walk into a megabyte. That is the right rate: it is the population a "the arrow pointed the wrong way"
report is about, it is a handful of records per walk, and each one can be compared against a true bearing.

| key | what it is |
|---|---|
| `bearing_deg`, `arrow_deg`, `sigma_deg` | the absolute bearing, the angle actually drawn (`bearing − heading`, wrapped), the solver's own 1σ |
| `cand_a_deg`, `cand_b_deg`, `sep_deg`, `margin_pct`, `ambiguous` | **the two candidates and the pick** — the drawn bearing, the rival basin at least 45° away, their separation, `(mirrorCost − chosenCost)/chosenCost` in percent, and whether the solver refused as `mirror_ambiguous` |
| `range_rate_cms` | the peer's range rate at the middle of the solve window, **signed** (negative = closing) |
| `travel_cm`, `travel_prompt_cm` | own travel since Find opened / since the guidance prompt last changed |
| `turn_deg`, `win_turn_deg`, `curve_deg_m` | the observed turn (signed), the heading change across the solve window, and the walked path's curvature in deg/m |
| `hdg_mag`, `hdg_true`, `decl_deg`, `hdg_acc_deg` | **both** heading references and the declination between them (`CLHeading` reports `trueHeading == -1` until it can resolve one) |
| `arrow_age_ms`, `fresh` | the age of the solve the arrow came from, and whether it is inside the tracker's 2 s freshness |
| `distance_cm`, `source`, `pairs`, `pitch` | the measured distance, `velocity` \| `native` \| `none`, the number of delta-v pairs, and the pitch model in use (only meaningful when `source = native`) |
| `walk`, `peer_open` | the Find session ordinal (1 for the first Find of the launch) and whether the arrow's peer is the friend Find is open for |

Sentinels are `-1`, never `0`, exactly like `uwb_sample.distance_cm`. **No peer id, no token, no coordinates** — the
record says `peer_open` and `walk`, which is the identity the tester already has; that is a deliberate deviation from
the task's `session_id`/`peer_id` request and it keeps `UWB-FINDING` §3.4's no-peer-identity stance and the
`release_leak_sweep.py` I1/I2 rules intact. A test pins the absence on a real serialised JSONL line.

Files: `ios/LinkUp/Signal/FindBearingEvent.swift` (new, pure, Foundation-only), the `LogEventName.findBearing` case
and `logFindBearing` in `ios/LinkUp/Logging/EventLogger.swift`, the emit site in `RadarUWBCoordinator.swift`
(`onArrowBearing`, `latchNowMsSeconds`, `sourceName`), `RangeRateBearingTracker.Outcome` (candidates, range rate,
window shape) and `RadarUWBCoordinator`'s `windowShape()`/`middleRangeRate()`, plus the wiring in `AppState`
(`lastMagneticHeadingDeg`/`lastTrueHeadingDeg` plumbed from `CLHeading`, `findWalkOrdinal`, `travelAtPromptChangeM`,
`logFindBearingEvent`).

### 3.2 Reading it: the triage tool

```bash
# no Mac needed — export the log from Settings ▸ Developer ▸ Gate 2 Event Log, then:
node tools/ios/triage_events.mjs <file.jsonl>

# with the true bearing you wrote down during the walk (per walk):
node tools/ios/triage_events.mjs --truth 1:210 --truth 2:130 <file.jsonl>

# or, on a Mac with the phones plugged in, one command:
tools/ios/pull_and_triage.sh --truth 1:210 <udid>
```

A new `FIND BEARINGS` section prints, per file: the arrow count, the source split, how many arrows carried a rival
basin, then **one block per walk** with the distances, the turn/curve/range-rate, the candidate pair `a | b | sep |
margin_pct`, both heading references and the declination, the drawn angles, and — when a `--truth` is marked for
that walk — the signed error list, the ±25° (the `FindCompass` wedge) and ±30° (the field kit's FC-4/FC-5 tolerance)
counts, and the mirror count.

The verdict sentence is ordered by what it means, not by what matched first: **MIRROR** (the pick was the wrong
basin — read `margin_pct`) outranks **CONSTANT OFFSET** (a fixed term: heading reference, frame, role) outranks
**CENTRED** (this walk's arrows were honest).

---

## 4. Verified here, and not

### 4.1 Ran on this host (Fedora Linux 45, Swift 6.3.2, no Xcode, no device)

```
$ bash tools/ios/uwb_spike_pure_tests.sh          # now 256 cases
Test Suite 'FindBearingEventTests' passed
	 Executed 16 tests, with 0 failures
Test Suite 'All tests' passed
	 Executed 256 tests, with 0 failures

$ node --test tools/ios/event_triage.test.mjs     # now 29 cases
# tests 29  # pass 29  # fail 0

$ python3 tools/release_leak_sweep.py
sweep: 11 PASS, 0 FAIL, 1 SKIP
RESULT: PASS - no demo key, LogV1, test-hook or debug-default leak found
```

Also green: `node --test core/vectors.test.mjs` (unchanged), `bash tools/ios/find_bearing_red_proof.sh` (below), and
`swiftc -parse` on `AppState.swift`, `RadarUWBCoordinator.swift`, `RangeRateBearingTracker.swift`,
`NearbyInteractionPeerRanging.swift`, `LinkUpBLEManager.swift`, `UWBRangeTokenExchange.swift`. The tracker and the
coordinator's emit block were additionally **typechecked** against hand-written stubs of `CoreMotion` and the
`RadarDirectionMath`/`Radar6` members, with and without `-DDEBUG` (the release shape compiles to nothing).

### 4.2 The red proof: `bash tools/ios/find_bearing_red_proof.sh`

Three programs, two exit codes, all against the base this branch was cut from:

```
== 1. RED: does the base solver expose the mirror candidate? ==
   FAIL (as required) — base rejects the diagnostic:
     error: 'Candidates' is not a member type of enum 'main.RangeRateBearing'
     error: value of type 'RangeRateBearing.Result' has no member 'candidates'

== 2. GREEN: does this tree expose it? ==
   PASS — the diagnostic type-checks against the shipped file.

== 3. INVARIANT: did the diagnostic move any decision? ==
   PASS - 33 scenes: verdict, reason, bearing, sigma and nPairs are
          IDENTICAL on the base and on this branch, so the candidates field is a pure observation.

RESULT: PASS - the mirror candidate was unobservable on origin/feat/field-build-all and is observable here, with no decision changed.
```

The invariant sweep is the one that matters for a telemetry task: a probe that uses **only** the pre-existing API
(`solve`, `verdict`, `reason`, `bearingDeg`, `sigmaDeg`, `nPairs`, `refusals.velocity`) is compiled against the base
file sliced out of git and against this tree, and the two outputs are diffed — 33 scenes, byte-identical.

The sweep also prices H1 with real numbers (same on both sides, so it is the base's behaviour, not this branch's):

```
noise=0.02 turn=0.0 verdict=refuse reason=mirror_ambiguous
noise=0.02 turn=4.0 verdict=refuse reason=mirror_ambiguous     margin=0.759
noise=0.02 turn=5.0 verdict=ok                                margin=1.147
noise=0.02 turn=20.0 verdict=ok                               margin=13.377
noise=0.05 turn=12.0 verdict=refuse reason=mirror_ambiguous   margin=0.938
```

Read as: with **2 cm of range noise** (optimistic for UWB), a **4° walked curve** is still refused and a **5° curve
draws an arrow whose rival costs only 2.15× as much**. The window between "refused as ambiguous" and "the twin is not
a candidate" is a few degrees of walked curve — and the friend standing still while the user turns is exactly what
the prompt asks for. `FindBearingEventTests.testFourDegreesOfCurveIsStillRefusedAndFiveDrawsAnArrow` pins that
boundary on the real solver.

### 4.3 Real parser output on the fixture

`tools/ios/fixtures/events/find-bearing-mirror-walk.jsonl` reproduces the report as a seven-arrow log: walk 1 drew
the **mirror** of the friend four times (truth 210°, drawn 32/35/30/33°, rival 167/170/165/168°, margins 9–15 %),
walk 2 came after a real turn, is centred, and had **no rival basin at all**:

```
$ node tools/ios/triage_events.mjs --truth 1:210 --truth 2:130 \
      tools/ios/fixtures/events/find-bearing-mirror-walk.jsonl

=== FIND BEARINGS — find-bearing-mirror-walk.jsonl ===
find_bearing 7 record(s) across 2 walk(s) — one per OBTAINED arrow, so this is
  the exact population a "the arrow pointed the wrong way" report is about (not per NI sample).
source      velocity 7
candidates  4/7 carried a rival basin · 0 marked mirror_ambiguous

per walk:
  walk 1   4 arrow(s)  distance 234/239/244/249 cm
    turn 55/62/68/71 deg · curve 18/20/22/23 deg/m · range_rate -38/-41/-35/-33 cm/s
    pair: a 32/35/30/33 | b 167/170/165/168 | sep 135/135/135/135 | margin_pct 12/9/15/11
    heading true - | mag 87/87/87/87 | decl - | acc 8/8/8/8
    arrow -58/-58/-58/-58 deg (bearing 32/35/30/33) · age 250/250/250/250 ms · fresh 4/4
    truth     210 deg
    vs truth  -178/-175/180/-177 deg signed (mean -87.5 · median -176.0 · |err| p90 179.4 · max 180.0)
    wedge     0/4 inside ±25° · 0/4 inside ±30°
    mirror    4/4 drawn arrows were FURTHER from the truth than the candidate they beat
  walk 2   3 arrow(s)  distance 310/314/318 cm
    turn 92/95/97 deg · curve 41/43/44 deg/m · range_rate 12/9/8 cm/s
    pair: a - | b - | sep - | margin_pct -
    heading true 128/128/128 | mag 122/122/122 | decl 6/6/6 | acc 5/5/5
    arrow 6/4/5 deg (bearing 128/132/131) · age 180/180/180 ms · fresh 3/3
    truth     130 deg
    vs truth  -2/2/1 deg signed (mean 0.3 · median 1.0 · |err| p90 2.0 · max 2.0)
    wedge     3/3 inside ±25° · 3/3 inside ±30°
    mirror    0/0 drawn arrows were FURTHER from the truth than the candidate they beat · 3 had no rival to compare
  note: walk 1: 4/4 arrows drew the wrong side of the walk: the rival candidate was closer to the true bearing, so this
        is the solver picking the wrong MIRROR BASIN (median margin 12%), not noise and not a constant offset
  note: walk 2: errors are centred (mean 0.3°, median 1.0°) and mostly inside the wedge, so this walk's arrows were
        honest; look at another walk before blaming the direction math
```

(The triage still exits 3 on this fixture — it has no pairing trace, which is the loud, correct behaviour; the
`find_bearing` section is printed before that check.)

### 4.4 Could NOT run here — needs a Mac and two phones

| Item | Why | What settles it |
|---|---|---|
| `xcodebuild build-for-testing` / the XCTest suite | no Apple SDK on Linux; `AppState`, `RadarUWBCoordinator`, `RangeRateBearingTracker` and `FindFriendView` were `swiftc -parse`d and the emit block typechecked against stubs, never compiled against UIKit/CoreMotion/NearbyInteraction | the repo's `ios` CI job (`macos-latest`) |
| One real `find_bearing` record | needs a live `NISession` between two iPhones, the DEBUG build and `-linkup.uwbRangeTokenExchange.v1` | §7.3 of `IOS-UWB-SPIKE.md`, then §3.2 above |
| **H1** confirmed or refuted on hardware | the candidate pair is now observable, but only a real walk with a marked true bearing can say which basin was the friend | one walk per §3.2, `--truth` from the compass |
| **H2** (the `2ε` doubling) | needs a human deliberately holding the phone 30° off their walk direction, twice | the same walk, once dead ahead and once angled |
| **H3** (magnetic indoors) | needs a place with no GPS fix and a known local declination | check `hdg_true == -1` and `decl_deg` per arrow |
| **H5** (a walking peer) | needs the friend to side-step at constant range, and the friend's own log to see the motion | pass **both** phones' files to the triage |
| whether `margin_pct` in the field ever lands in the 0–110 band with an arrow drawn | that is the coin-flip band; a field population is the only evidence | count `ambiguous` vs drawn arrows per walk |

**The one-number ask for the next field run:** walk to a friend, write down the true bearing with the iOS Compass
app, walk once with the phone held dead ahead and once with it angled 30°, then
`node tools/ios/triage_events.mjs --truth <deg> <file.jsonl>`. The `mirror` line and the `note:` sentences answer H1,
H2 and H3 in one pass, and every one of them was unobservable in the log before this branch.
