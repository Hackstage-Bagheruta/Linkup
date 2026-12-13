# RANGING-FUSION — a crowd of phones ranging every pair, and the four things it cannot tell you

**Task:** `29064dc5` (research + a pure-JS solver; no app code, no wire change, no UI).
**Question it answers:** three or more Android phones ranging every pair — NAN-RTT today, BLE Channel Sounding on
API 36+ — place each other better than a walk; what happens when one pair contradicts the other two; whether a
fourth range can replace compass handedness; and what a single iPhone in an Android crowd can honestly contribute.

**Sibling documents, read first and not contradicted here:** `RANGING-SOURCES.md` (§3.4 motion triangulation and
the mirror, §3.4(c) the three-phone triangle, §4 the RSSI bound, §5 the source hierarchy) and `UWB-FINDING.md`
(§1.2 fusion arithmetic, §1.3 the constant block, §2.3 the `WALK_BEARING` gate, §6 REQ-A..REQ-D). Both merged in
`6b6f976`. Where this document disagrees with either, it says so in the sentence where it happens.

**Code:** `core/ranging/fusion.mjs` (the solver, pure and dependency-free), `core/ranging/fusion_sim.mjs` (the
seeded simulation that produces every `[S]` number below), `core/ranging/gen_ranging.mjs` and
`core/ranging/traces/ranging_vectors.json` (the pinned vectors), `core/ranging/ranging.test.mjs` (34 tests).

---

## 0. The four answers, in five lines each, and the numbers they rest on

**1. Do three or more phones ranging every pair place each other better than a walk?**
For the *map*, yes and it is the only source there is: a walk gives one bearing and no shape, a crowd gives every
pairwise distance and the shape they enclose. For the *arrow*, no — not without a second datum, and at NAN-RTT's
vendor-claimed σ of 2 m the crowd is *worse* than a walk: a 10 m triangle's bearing σ is 16.2° and the arrow gate
is 10°, so it draws nothing, while an L-shaped 5+5 m walk at the same σ draws at 13.2° median. On BLE CS
(σ ≈ 0.15 m) it flips decisively: the same 3 m triangle is 2.9° median, 100 % arrow-grade. **The crowd is a map
that needs one measured direction to become a picture; the walk is a direction and never a map.**

**2. What happens when one pair contradicts the other two?**
Three phones: the ranges stop being a triangle, the product refuses, and **no pair is blamed** — `a` too long,
`b` too short and `c` too short are three equally good stories against one observation. Detection is exact
(σ-free) and late: the rule fires only when the error is large enough to make some *triangle* impossible, which at
10 m spacing means +8 m caught 30 % of the time and +20 m 100 % [S] — a crowd detects a range wrong by about its
own size, and no tuning makes that smaller. Four or more phones gain real redundancy (2, 4, 7, 154 constraints at
N = 4, 5, 6, 20) and still blame nobody; naming a culprit was implemented, measured at 6 % named / 6 % *wrong* on
five phones, and removed. At NAN-RTT σ a crowd also refuses 17–52 % of *clean* data on noise alone, so it cannot
audit itself either way.

**3. Can a fourth range replace compass handedness?**
No, and not for want of engineering: a reflection is an isometry, so a point set and its mirror image have the
same distance matrix, and the mirror of a solved crowd fits every edge to **0.000000 m** at N = 3, 4, 5, 8, 12 and
even at 20 phones / 190 ranges [S]. The fourth range is not useless — it adds redundancy and sharpens
contradiction detection (the same +4 m error is invisible at three phones, a 4.31 m planarity residual at four and
6.65 m at eight) — but handedness comes from a *signed turn, a second bearing, or an absolute anchor*, never from
another distance.

**4. What can a single iPhone in an Android crowd honestly contribute?**
Geometrically, nothing: no public API ranges an iPhone against an Android phone (no iOS peer RTT, no iOS BLE CS,
and Apple has documented no phone-to-phone NAN), so the range graph is not a graph with a missing edge — it is two
islands, and no solver can cross an island boundary. What it may honestly show is what `iPhone ↔ Android` already
had: an RSSI **bound** indoors and "direction unknown" (REQ-B, REQ-C), plus GPS geometry outdoors only when
`d > 2u`. The only bridge is a shared absolute frame (both ends GPS-resolved), which at festival spacing means
`d > 20 m` for a 10 m fix — a field, not a crowd.

The one number to remember, and it is arithmetic rather than a measurement: **a crowd's bearing accuracy scales as
`σ_r / baseline`.** 16.2° at 2 m ranging over a 10 m baseline; 8.1° over 20 m; 1.2° at 0.15 m ranging over 10 m.
Everything else in this document is a consequence of that ratio and of which gauge is pinned.

### 0.1 Provenance — what is simulated, what is cited, what is not measured at all

Notation used throughout:

| Tag | Meaning | Where it comes from |
|---|---|---|
| **[S]** | **Simulated here.** Gaussian range error on a declared σ, seeded LCG, one fixed geometry per cell | `core/ranging/fusion_sim.mjs`, seed `20260818`, 400 trials per cell; regenerate with `node core/ranging/fusion_sim.mjs` |
| **[R]** | **Reproduced on this host** from a tool that already exists | `tools/ranging/motion_bearing_sim.mjs` (node 22.23.4), `core/signal/cal2_rssi.mjs` |
| **[C]** | **Cited**, not observed | `RANGING-SOURCES.md` §2–§5, `UWB-FINDING.md` §1.3, vendor claims as marked there |
| **[D]** | Declared prior, awaiting a device | `nanRttSigmaM` 2.0, `bleCsSigmaM` 0.15, `uwbSigmaM` 0.3 |

**Nothing in this document is a device measurement.** There is no phone, no radio and no SDK on this host. Every
σ in the tables is a *prior*: 2.0 m is the conservative end of a vendor-claimed 1–2 m band for NAN-RTT
(`UWB-FINDING` §1.3), 0.15 m is vendor-claimed for BLE CS, 0.3 m is the LOS prior for UWB. The 0.15/0.3/1.0/2.0
columns exist so a reader can see where the conclusions flip, and the *shape* of each answer is the transferable
claim — the digits are a function of a σ nobody has measured on our hardware yet (§7).

---

## 1. Q1 — do three or more phones place each other better than a walk?

### 1.1 The law that decides it, stated once

A set of pairwise ranges is invariant under **every isometry of the plane**: translation, rotation and reflection
all preserve distances exactly. So a crowd of ranges never determines a configuration outright. It determines it
*up to the isometries that fix the points you already know*, and what you are allowed to draw follows from which
points those are:

| What is known | What survives | What you may draw |
|---|---|---|
| the finder, stationary (one point) | rotations about it **and** every reflection through it | the shape and every distance; **no bearing at all** |
| the finder walked a straight line | the reflection through that line | the shadow's-worth of ambiguity `motion_bearing_sim.mjs` already refuses on |
| the finder walked an L | nothing | everything, once a handedness reference exists |
| a peer moved, with its own compass | the **rotation** only — a known displacement is a vector, and a reflection across its own line fixes a vector | one peer's step does **not** break the mirror (§3.3); a peer's known *position* does |
| one measured bearing (UWB AoA, or a solved walk) | the reflection through the measured line | the rotation is pinned; **the mirror is not**; the measured peer's own arrow *is* |
| a signed turn, a second bearing, or absolute anchors | nothing | arrows |

Two consequences, and the rest of this document is their accounting:

1. **Rotation and handedness are two separate datums.** A single measured direction pins the rotation and leaves
   the reflection free: the triangle's shape is now placed, but its mirror twin fits the same ranges exactly. This
   is why `solvePeer` returns `bearing_datum_missing` and `handedness_missing` as *different* reasons rather than
   one `no_direction`.
2. **One arrow survives an unknown handedness, and it is the measured one.** A reflection fixes every point on
   the mirror line, so the peer whose bearing was measured keeps its arrow while the rest of the crowd refuses
   (`R4b`). The crowd's honest output is therefore *granular*, not all-or-nothing.

The module also refuses on a third ground the earlier documents do not name: a triangle can be **real and still
undetermined**. Noise does not only blur an answer, it can delete the question — when the third phone sits closer
to the baseline than its own ranging σ, the circles graze and there is no shape to draw (`minAltitudeSigmas`).

### 1.2 The crowd, measured [S]

Equilateral triangle, finder at the origin, one peer on `+x`, the third at 60°, 400 trials per cell, seed
20260818. `datum` is the thing that is usually missing in the field. "Arrow" means the fusion declared a bearing
(`directionKnown: true`); "wrong arrow" means it declared one that was more than 20° off — **the only error that
costs a user anything.**

| σ_r | side | datum | triangle exists | arrow drawn | median err | p90 | **wrong arrow** | declared σ |
|---|---|---|---|---|---|---|---|---|
| 0.15 m | 3 m | none | 100 % | **0 %** | — | — | — | 4.09° |
| 0.15 m | 3 m | bearing only | 100 % | **0 %** | — | — | — | 60.01° |
| 0.15 m | 3 m | **both** | 100 % | **100 %** | **2.85°** | 6.36° | **0 %** | 4.09° |
| 0.15 m | 10 m | both | 100 % | 100 % | 0.84° | 1.92° | 0 % | 1.22° |
| 0.3 m | 3 m | both | 100 % | 92 % | 5.36° | 11.14° | 0.8 % | 8.40° |
| 0.3 m | 10 m | both | 100 % | 100 % | 1.70° | 3.85° | 0 % | 2.44° |
| 1.0 m | 3 m | both | 18 % | **0 %** | — | — | — | 34.9° |
| 1.0 m | 4 m | both | 58 % | **0 %** | — | — | — | 23.7° |
| 1.0 m | 10 m | both | 100 % | 92 % | 5.36° | 11.14° | 0.8 % | 8.40° |
| 2.0 m | 3 m | both | 1 % | **0 %** | — | — | — | 46.5° |
| 2.0 m | 4 m | both | 3 % | **0 %** | — | — | — | 48.2° |
| 2.0 m | **10 m** | both | 87 % | **0 %** | — | — | — | **18.6°** |
| 2.0 m | 10 m | none | 87 % | 0 % | — | — | — | 18.6° |

Read three things off it.

**A crowd with no measured direction never draws anything.** The `none` row is 0 % at every σ and every side, and
that is not caution — §1.1 says the rotation gauge is free, so there is no bearing to report. This is the state
the product is in by default on a phone without AoA, and it is why the walk is still the entry ticket even when
five phones are ranging.

**A measured bearing is not enough either.** `bearing only` is 0 % everywhere, because on an equilateral the two
mirror branches are 120° apart and the module folds that separation into the declared σ: `max(σ_fit, 120°/2)` =
60°, which fails the 10° gate. The mirror is not a small error you average away; it is half the answer.

**At NAN-RTT σ the crowd cannot point, and at BLE-CS σ it can.** 2 m ranging over a 10 m baseline is 16.2°
declared, above the 10° arrow gate, so a *fully datumed* crowd of NAN-RTT phones still refuses. At 0.15 m over
3 m it is 2.85° median with a 0 % wrong-arrow rate.

The scaling is exact and worth carrying: **σ_bearing ∝ σ_r / baseline** [S], verified by the scale-invariant
duplicate rows (0.3 m over 3 m gives the same 8.4° as 1.0 m over 10 m — `ranging.test.mjs` asserts it).

| σ_r | 3 m | 4 m | 10 m | 20 m |
|---|---|---|---|---|
| 0.15 m | 4.05° | 3.04° | 1.22° | 0.61° |
| 0.3 m | 8.10° | 6.08° | 2.43° | 1.22° |
| 1.0 m | 27.0° | 20.3° | 8.10° | 4.05° |
| 2.0 m | 54.0° | 40.5° | **16.2°** | **8.10°** |

The arrow gate is 10°, so **at NAN-RTT σ a crowd needs a baseline of ~17 m** to point, and **at BLE-CS σ 3 m is
enough**. That ratio — not N, not a cleverer solver — is what decides whether a crowd can draw an arrow.

### 1.3 Against the walk, on the same σ [R]

`tools/ranging/motion_bearing_sim.mjs`, re-run on this host at node 22.23.4, peer at (2, 4) m, 0.7 m steps, 400
trials, seed 12345 (this reproduces `UWB-FINDING` §5.3 exactly, which is the cross-check that the two documents
are measuring the same thing):

| σ_r | walk | median err | p90 | resolved ≤ ±20° | refused |
|---|---|---|---|---|---|
| 0.5 m | L 5+5 | 3.0° | 7.9° | 98 % | 0 % |
| 1.0 m | L 5+5 | 6.5° | 22.7° | 86 % | 1 % |
| 2.0 m | **L 5+5** | **13.2°** | 31.0° | 68 % | 12 % |
| 2.0 m | L 8+8 | 4.7° | 16.0° | 95 % | 0 % |
| 2.0 m | straight 12 m | 14.3° | 15.4° | 100 % | **98 %** |

**So the walk beats the crowd for the arrow at NAN-RTT σ** — 13.2° median from 10 m of walking versus a crowd that
refuses outright at the same σ — and the crowd beats the walk for everything the walk cannot do:

| | one walk (L 5+5) | three phones ranging every pair |
|---|---|---|
| What you get | one bearing, ±13.2° at σ 2 m | every pairwise distance, the shape, and *independently-verifiable* consistency |
| What it costs | 10 m of deliberate walking, per pair | no motion at all |
| What it needs | a turn ≥ 60° and legs ≥ 4 m | one measured direction from anywhere (a walk, or one AoA pair) |
| Refuses when | the walk is straight (98 % at 12 m) | no rotation datum (100 %), no handedness (100 %), a contradiction, a thin triangle |
| Scales to N phones | no — one walk = one pair | yes — one datum places the whole crowd at once |

That last row is the real result of Q1, and it is a *product* statement rather than a geometry one: **one walk
serves the whole crowd.** Today's gate asks a user to walk for each pair; with a crowd, a single L-walk (or one
UWB AoA pair) pins the rotation for every phone at once, and the remaining phones' arrows come from ranges
already in hand. What it does not remove is the handedness requirement: the same turn that pins the rotation is
what breaks the mirror, which is why the walk recipe and not "more phones" is the answer.

---

## 2. Q2 — one pair contradicts the other two

### 2.1 Three phones: exact, and deliberately uninformative

Three ranges are three sides. They are a triangle or they are not, and that test needs no σ:

```
slack = min(a+b-c, a+c-b, b+c-a);  slack <= 0  ->  no triangle exists  ->  refuse
```

When `slack ≤ 0` the circles do not meet and there is nothing to draw. The refusal is **exact**, so a port cannot
tune it away, and `ranging.test.mjs` runs `(1, 1, 5)` at σ = 0, 0.15, 2 and 10 to prove the answer does not depend
on the σ at all (`R1`). The boundary is included: `3 + 4 = 7` is collinear, and collinear is unusable (`R1b`).

What it does **not** do is name a pair. From `a+b < c` alone, all three of "a is too long", "b is too short" and
"c is too short" are equally good explanations, and the module returns all three pairs as suspects and
`resolved: false` (`R5`). This is the single most important refusal in the crowd path, because the tempting
alternative is to drop the pair that does not fit and draw the other two — which is basin-picking with a delete
key, and the caller cannot know it deleted the right one.

### 2.2 Four or more: what the exact rule catches, and what it invents [S]

Five phones on a circle at 10 m spacing, one pair inflated by `delta`, 300 trials per cell, seed 424242.
"Caught" means the crowd refused because some triple is not a triangle — the exact rule, so **the same numbers
hold for any σ except through the noise:**

| σ_r | N | +0 m | +2 m | +4 m | +6 m | +8 m | +12 m | +20 m |
|---|---|---|---|---|---|---|---|---|
| 0.15 m | 3 | 0 % | 0 % | 0 % | 0 % | 0 % | **100 %** | 100 % |
| 0.15 m | 4 | 0 % | 0 % | 0 % | 0 % | 0 % | 0 % | **100 %** |
| 0.15 m | 5 | 0 % | 0 % | 0 % | 0 % | 0 % | 0 % | **100 %** |
| 2.0 m | 3 | 0 % | 2 % | 5 % | 12 % | **30 %** | 66 % | 100 % |
| 2.0 m | 4 | **17 %** | 9 % | 8 % | 9 % | 15 % | 50 % | 99 % |
| 2.0 m | 5 | **52 %** | 41 % | 36 % | 35 % | 36 % | 43 % | 95 % |

Three findings, and the first is the one that matters.

**With no noise the row is zero and stays zero until the error is enormous.** The triangle inequality is exact, so
a bad pair is invisible to it until it is big enough to make some *triangle* impossible — at 10 m spacing that is
+12 m on an equilateral and +20 m on a square, because a square's other sides (10, 14.14) are more forgiving than
three equal ones. **The threshold is a property of the constellation's shape, not a constant, and no tuning makes
it smaller.** So a crowd does not detect a wrong range; it detects a range that is wrong by about the size of the
crowd itself.

**σ does not change what is caught; it changes how often a clean crowd is refused.** At σ 0.15 m the +0 m column is
0 % at every N. At σ 2 m it is 17 % at four phones and **52 % at five**, because a crowd contains near-collinear
triples (three consecutive phones on a 10 m circle are 10, 10, 19 — a slack under 1 m against a 3.46 m noise
scale) and noise breaks them. That is the rule being exact on data that genuinely is not a triangle, so the
refusal is *correct* and *useless*: the user is told to move apart, and moving apart is what they were doing.

**Either way the crowd does not know which pair.** Detection is exact but unattributable, and at NAN-RTT σ it is
also both insensitive (+8 m caught 15–36 % of the time) and noisy (17–52 % false refusal on clean data). The
honest reading is that **a NAN-RTT crowd cannot audit itself**, and the BLE-CS crowd can only audit gross errors —
which is a second reason, independent of §1.2, to treat the crowd as a *map* and not as a self-checking
instrument.

**The redundancy is real, and the planarity test is not usable.** N phones carry `N(N−1)/2 − (2N−4)` redundant
constraints — 1, 2, 4, 7, 154 at N = 3, 4, 5, 6, 20 (`R10`) — and the right branch-free way to spend them is the
double-centred Gram matrix of squared distances, which must be PSD of rank 2 (`gramConsistency`). It is
implemented, reported on every verdict, and **deliberately not a gate**, because measured on this host it fires on
*clean* crowds:

| σ_r | N | +0 m | +8 m | +20 m |
|---|---|---|---|---|
| 0.15 m | 4 | **93 %** | 100 % | 100 % |
| 0.15 m | 5 | **100 %** | 100 % | 100 % |
| 2.0 m | 4 | 15 % | 7 % | 96 % |
| 2.0 m | 5 | 60 % | 84 % | 100 % |

A statistic that fires 93–100 % of the time on clean data has no specificity, and at σ 2 m its response is not even
monotone in the error (15 % → 7 % as the error grows from 0 to 8 m), because the residual's noise floor is larger
than one bad pair's signal. Gating on it would refuse quiet crowds for no reason. It stays as a diagnostic so this
table is checkable rather than asserted (`the planarity diagnostic is reported and is NOT the gate`).

### 2.3 Naming the culprit: implemented, measured, removed [S]

Attribution was the obvious next step, so it was built the careful way — hold each edge out, place the
constellation from the rest, and blame the edge the rest cannot predict — and then measured at five phones with
one pair off by 8 m:

| | value |
|---|---|
| trials in which a pair was named | 6 % |
| of those, named correctly | 6 % → 0 % correct |
| of those, named **wrongly** | **6 %** |

A least-squares residual cannot do this either: a +8 m error is *absorbed* into a distorted triangle and shows up
as a 2.2 m worst fitted residual. And leave-one-out prediction is branch-dependent — removing one edge from a
four-phone complete graph leaves a hinged shape whose last node may sit on either side, so a *good* pair gets
blamed in the reflection 100 % of the time. The honest output is therefore "one of these ranges is wrong, walk
again" and never "pair (A,B) is bad", and the frozen reason enum has no `pair_contradicts_resolved` member because
nothing can emit one (`REQ-D`, and the enum test asserts the absence).

---

## 3. Q3 — can a fourth range replace compass handedness?

### 3.1 No, and it is a theorem, not a limitation

A reflection is an isometry. Its distance matrix is the same matrix, entry for entry. So for any configuration of
phones and any N, the mirrored configuration fits every measured range exactly — there is no residual to be small,
because there is no residual at all. `mirrorCheck` reflects the solved constellation and re-measures all edges:

| N phones | ranges | redundancy | worst residual | **mirror residual delta** | handedness from ranges |
|---|---|---|---|---|---|
| 3 | 3 | 1 | 0 m | **0 m** | false |
| 4 | 6 | 2 | 0 m | **0 m** | false |
| 5 | 10 | 4 | 0 m | **0 m** | false |
| 8 | 28 | 16 | 0 m | **0 m** | false |
| 12 | 66 | 46 | 0 m | **0 m** | false |
| 20 | 190 | 154 | 0.000001 m | **0 m** | false |

The `0.000001 m` at N = 20 is floating-point noise in the placement, not physics; the *delta* is exactly 0, and
`R6` pins it (with a 1e-5 tolerance so a future platform change cannot turn a proof into a flake). A fourth
phone adds an edge, a constraint and a consistency test, and the mirror still fits it. **The handedness hole is
the same size at N = 3 and N = 20.**

This is worth separating from the *near*-miss that makes the question reasonable in the first place: three
phones ranging every pair *do* determine the triangle's shape (up to mirror), which is more than a walk gets from
one pair. So a crowd gives you the geometry and withholds the chirality — an asymmetry that feels like a bug and
is a fact about isometries.

### 3.2 What the fourth range does buy [S]

The same single bad pair, measured as a planarity residual with the noise switched off (a sensitivity curve, not
a detection rate), spacing 10 m:

| N | redundancy | +0 m | +1 m | +2 m | +4 m | +8 m | +16 m |
|---|---|---|---|---|---|---|---|
| 3 | 1 | 0 m | 0 m | 0 m | 0 m | 0 m | 6.78 m |
| 4 | 2 | 0 m | 2.23 m | 3.13 m | 4.31 m | 5.56 m | 6.63 m |
| 5 | 4 | 0 m | 2.73 m | 3.92 m | 5.65 m | 8.00 m | 8.20 m |
| 6 | 7 | 0 m | 2.95 m | 4.25 m | 6.23 m | 9.27 m | 13.19 m |
| 8 | 16 | 0.000001 m | 3.12 m | 4.51 m | 6.65 m | 10.12 m | 15.95 m |

The fourth phone makes the same error *louder* — that is redundancy doing what redundancy does — and at N = 3 the
residual is 0 until the triangle becomes literally unrealisable, because three points are always planar: the
three-phone test is the triangle inequality (a boundary) and there is nothing else to spend. So: four phones buy
detection and conditioning; they buy **no** chirality, which is the row that says `handednessResolvedByRanges:
false` in §3.1's table at every N.

### 3.3 What actually replaces compass handedness — computed, not argued

The question is exactly "is there one line through the finder that hosts every datum", because a reflection
across a line `L` fixes a **point** iff the point lies on `L`, and fixes a **vector** iff the vector is parallel to
`L`. `gaugeAmbiguity()` computes that; the table below is its output, not prose [S] and pinned by `R11`:

| What is known (besides the finder's own position) | Rotation | Handedness | Surviving isometry |
|---|---|---|---|
| nothing | **free** | **free** | rotations about the finder, and every reflection through it |
| one measured bearing / one peer's compass step | pinned | **free** | the reflection across that direction's line |
| two **parallel** directions | pinned | **free** | still that one reflection |
| two **non-parallel** directions | pinned | pinned | identity only |
| one peer's known **position** (GPS-resolved) | pinned | **free** | the reflection across the line through that peer |
| two **collinear** known positions | pinned | **free** | same line, still survives |
| two **non-collinear** known positions | pinned | pinned | identity only |
| a known position **on** the known direction's line | pinned | pinned | identity only — the position fixes the direction too |

**A correction, recorded rather than quietly applied.** An earlier draft of this document (and of the module
header) said that one peer's compass-tracked step breaks the finder's mirror. It does not, and the isometry says
so plainly: a displacement is a *vector*, and the reflection across the line through that vector fixes it
identically. Worked numerically — finder at the origin, peers at (10, 6) and (4, 9), one peer with a known
displacement of (1, 2) — the fully reflected world reproduces **all six ranges and the known displacement**, while
moving the second peer's bearing from **66.04° to 60.83°**. Two compatible worlds, one set of measurements. That
is a peer's *position* away from breaking the mirror, not its motion, and `gaugeAmbiguity` plus `R11` now compute
and pin it instead of an argument in a comment.

**And a compass cannot replace handedness at all**, which is the question as asked. A compass reports where north
is *in the phone's own body frame*; the reflection is a question about where the **peers** are, and body-frame
north is invariant under it. What the compass does is let a datum be *expressed* in world terms — which is why
`absolute_anchors` needs it, and why a compass is still the thing that makes an L-walk's result screen-usable.

The practical ranking follows from the table: **a signed L-walk is the cheapest handedness datum** (one turn,
legs ≥ 4 m, works with the radios we already ship), a second non-parallel measured bearing is the most accurate,
and absolute anchors are the only one that needs no motion at all but fail at crowd distances (§4.2).

---

## 4. Q4 — a single iPhone in an Android crowd

### 4.1 The range graph is disconnected, and that is the whole answer

`canRange` is a table, not an opinion, and there is no row joining an iPhone to an Android phone:

| from | can range | why |
|---|---|---|
| `android_nan` | `android_nan` | Wi-Fi Aware/NAN peer ranging, API 29+ both ends [C] |
| `android_cs` | `android_cs`, `android_nan` | BLE Channel Sounding, API 36+ both ends, no iOS equivalent [C] |
| `android_uwb` | `android_*` | UWB where both ends support it (§2 of `RANGING-SOURCES`) |
| `iphone_uwb` | `iphone_uwb` | `NINearbyPeerConfiguration`, iPhone 11+ [C] |
| `iphone_ble` | **nothing** | iOS exposes no peer RTT, no BLE CS, and no phone-to-phone NAN [C] |

So the iPhone is not a node with a missing edge — it is a **separate connected component**. `components()` on a
three-Android crew plus an iPhone returns `[['F','P','Q'], ['I']]`, and the per-node verdict for the iPhone is
`distanceM: null`, `directionKnown: false`, reason `no_edge` or `disconnected_island` (`R8`). No solver can cross
an island boundary; the honest UI is not "no data yet", it is "this phone cannot measure you".

### 4.2 What it may show, and what it may contribute

**Maybe, about itself:** an RSSI **bound** ("close by", never a number under 5 m and never an arrow — REQ-B, REQ-C
and the `rssiNumberMinM` rule), a warmth trend from the user's own motion, and GPS geometry outdoors when
`d > 2u` with both accuracies inside `bearingMaxAccuracyM` 20 m (S2 in `UWB-FINDING`).

**Can contribute to the Android crowd: nothing geometric, and one real thing non-geometrically.** If the iPhone is
the finder, it can be handed the crowd's *solved* constellation over the uplink — ranges are numbers, and numbers
travel — plus the sender's compass heading and its rotation datum. That is enough to draw the crowd's shape in
world terms. What it is *not* enough to do is place the iPhone **on** that picture: without an edge, the iPhone
does not know where it sits relative to the crowd, and inventing an origin would be the most confident lie in this
whole area. So the honest product sentence is: **the iPhone can show you the crowd's map, and cannot show you
where you are on it.**

**What would bridge it:** a shared absolute frame, i.e. both ends GPS-resolved. That is the `d > 2u` rule, and at
festival spacing it fails arithmetically — a 10 m GPS accuracy needs `d > 20 m` between the two phones, and an
accuracy above 20 m disqualifies the source entirely. Outdoors, at field distances, the bridge exists; in a
crowd it does not. The parked tier-2 iPhone↔Android UWB experiment (`RANGING-SOURCES` §0.1, §2.4) remains the
single thing that would change this, and it is still parked rather than scheduled.

### 4.3 The Android crowd without the iPhone

Unaffected. `drawableArrows` is computed per component, and the iPhone's presence neither helps nor blocks it
(`R8b` asserts exactly that: 2 arrows with the island present, 2 without). This matters because the tempting
"include every phone you can hear" design would degrade the Android answer — an RSSI-bound node in a trilateration
either contributes nothing (correct) or drags the fit (if someone lets it in).

---

## 5. The rules, and the vector that fails if someone deletes each one

Non-negotiable in the task: an ambiguous or self-contradicted fix refuses. Each rule below names the test that
goes red when it is removed — not a comment, not an intention.

| # | Rule | Refusal | Vector that fails if the rule is deleted |
|---|---|---|---|
| **R1** | No drawn triangle when the ranges cannot be the sides of any triangle | `ranges_contradict` | `R1: ranges that cannot be the sides of any triangle are refused, at any sigma` — runs `(1,1,5)` at σ = 0, 0.15, 2, 10 and asserts `bearingDeg === null` even with a full datum (`R1c`) |
| **R1b** | The boundary is not a triangle (`a+b=c`) | `ranges_contradict` | `R1b: the boundary is not a triangle` — `(3,4,7)` |
| **R2** | A triangle thinner than its own noise has no determined shape | `degenerate_geometry` | `R2` — `(3,3,3)` at σ 2 m refuses *and* at σ 0.15 m is admitted, so it is a σ rule and not a size rule; `R2b` proves it is the altitude and not the perimeter |
| **R3** | No rotation datum ⇒ no bearing, anywhere in the crowd | `bearing_datum_missing` | `R3` — every node in a 3-phone crowd has `directionKnown: false`, a null bearing, and a reason; distances survive |
| **R4** | Handedness is a separate datum and is refused separately | `handedness_missing` | `R4` — rotation-only datum refuses with the mirror separation (120°) named as the cause |
| **R4b** | The **measured** peer keeps its arrow while the others refuse | `handedness_missing` (others) | `R4b` — exactly 1 arrow in a 3-phone crowd, on the datum peer, passed through untouched |
| **R4c** | Both branches are returned; neither is "the" answer | — | `R4c` — asserts the branches differ and sum to 0 mod 360 (a real reflection) |
| **R5** | A contradiction is detected and **no pair is blamed**, at any N | `pair_contradicts_unresolved` | `R5` (3 phones: 3 suspects) + `R5` (5 phones: still `resolved: false`) + `R5b` (no vector anywhere claims a culprit) |
| **R5c** | A contradiction refuses every arrow but keeps every distance | inherit | `R5c` — a full datum does not override a contradiction |
| **R6** | No number of ranges buys handedness | — | `R6` — 20 phones / 190 ranges: mirror delta 0, redundancy 154, `handednessResolvedByRanges: false`; `R6b` at N = 3,4,5,8,12 |
| **R6c** | A fourth phone is not useless (it sharpens detection) | — | `R6c` — the same +4 m error is louder at 5 phones than at 3 |
| **R7** | An RSSI bound is not a range, structurally | `RangeError` | `R7` — `normalizeEdge({source:'rssi'})` throws; `rssi` is absent from `EDGE_SOURCES`; `R7b` proves every accepted edge carries a σ |
| **R8** | The iPhone is a separate island, not a missing edge | `no_edge` / `disconnected_island` | `R8` — the `canRange` table; `R8b` — null distance, null arrow, 2 components, Android island unaffected; `R8c` — the iPhone *finder* case |
| **R9** | Staleness inflates σ, it never freezes it | `degenerate_geometry` / past the gate | `R9` — a 20 s old 1 m range becomes 28 m and stops being an arrow |
| **R10** | Redundancy is `N(N−1)/2 − (2N−4)` | — | `R10` — pinned for N = 2..20, plus the `RangeError` on N < 2 |
| **R11** | The surviving isometry is computed from the datums, not assumed | — | `R11` — `gaugeAmbiguity` over the eight rows of §3.3, including the peer-displacement correction |
| **REQ-D** | Every output names a frozen source and reason | — | `REQ-D` sweeps every reason in the vector file for enum membership and asserts every refusal names one; `REQ-D2` makes an invented datum or source a hard throw |

Two structural notes a reviewer should hold this to. The first is that **the reason enum contains no value nothing
emits** — `pair_contradicts_resolved` was removed along with the code that produced it, and a test asserts it stays
gone; an unused enum member is a promise the code does not keep. The second is that the *crowd-level* rules are
checks on the whole edge set, not per-triangle: a crowd cannot quietly draw the two triangles that happen to close
and ignore the one that does not (`R5c`).

---

## 6. What is simulated, what is cited, and what is not measured

**Simulated [S]:** every percentage, median, p90 and residual in §1.2, §1.3 (the crowd columns), §2.2, §3.1, §3.2.
Gaussian range error on the declared σ, seeded LCG, fixed geometry per cell, 300–400 trials per cell. The geometry
is a parameter of every table: a peer at another offset gives another number, so the *shape* of each answer
transfers and the digits do not (this is the same caveat `UWB-FINDING` §5.3 attaches to its own table).

**Reproduced [R]:** the walk numbers in §1.3 (from `tools/ranging/motion_bearing_sim.mjs`, which reproduces
§5.3 exactly); the RSSI bound and CAL-2 factors quoted in the Q1/Q4 reasoning are inherited from
`RANGING-SOURCES` §4 and not recomputed here.

**Cited [C]:** every API capability claim — NAN-RTT availability and version floors, BLE CS on API 36+ with no iOS
equivalent, the absence of iOS peer RTT and phone-to-phone NAN, UWB AoA being absent on most Android phones. These
are `RANGING-SOURCES` §2–§3 and `UWB-FINDING` §2.4, which carry their own provenance; this document adds no new
vendor claim.

**Not measured, and not implied:** no NAN-RTT, BLE CS, UWB or GPS observation exists behind any number here. The
σ priors (2.0 / 0.15 / 0.3 m) are the conservative ends of vendor bands and are the single largest lever on every
conclusion: §1.2's arrow column flips entirely between 2.0 m and 0.15 m. Until `25b91a96` reports a measured
NAN-RTT σ, "a NAN-RTT crowd cannot point" is a statement about a *prior*, and it is labelled as one.

---

## 7. What would change these answers

| If this were measured / shipped | Effect on the four answers |
|---|---|
| A measured NAN-RTT σ materially below 2 m | §1.2's arrow rows move: at σ ≤ 1.2 m a 10 m crowd triangle becomes arrow-grade, and Q1's "the walk wins" reverses for the arrow too |
| iOS gaining peer ranging (RTT, BLE CS, or documented phone-to-phone NAN) | Q4 changes from "two islands" to "one graph with a bad edge" — the iPhone becomes a node, and handedness/rotation questions apply to it normally |
| Android AoA on mainstream phones | the walk stops being the only datum; a crowd would then pin rotation from a single pair, and Q1's cost argument collapses |
| A camera/ARCore odometry fusion (`androidx.core.uwb` 1.1.0-alpha03) | the walk becomes optional — vendor does the walking maths; same output, new dependency (already out of scope for v1, `UWB-FINDING` §2.3) |
| A field test at real spacing with 4–5 phones | settles §2.2's false-refusal rate and whether a crowd is a usable product at NAN-RTT σ at all: the 52 % clean-refusal at five phones is a prediction, and if it holds, five-phone NAN-RTT crowds should not be shipped |

---

## 8. Verification appendix — the commands, and what came out

All `[S]` and `[R]` numbers come from this host, node 22.23.4, branch `feat/ranging-fusion-29064dc5`:

```
$ node core/ranging/fusion_sim.mjs                 # every [S] table in this document
$ node tools/ranging/motion_bearing_sim.mjs        # the [R] walk numbers (§1.3), reproduces UWB-FINDING §5.3
$ node --test core/ranging/ranging.test.mjs        # 34 tests, all pass
$ node core/ranging/gen_ranging.mjs --check        # vectors current
$ node tools/check_vectors.mjs                     # 21/21 generators reproduce their committed vectors
$ node --test tools/vector_dependency.test.mjs     # the ranging generator's probe bites
```

Selected outputs, verbatim:

```
$ node tools/ranging/motion_bearing_sim.mjs
| 2.0 | L: 5 m + 5 m | 13.2 deg | 31.0 deg | 68% | 12% |
| 2.0 | straight 12 m | 14.3 deg | 15.4 deg | 100% | 98% |

$ node --test core/ranging/ranging.test.mjs
# tests 34
# pass 34
# fail 0

$ node tools/check_vectors.mjs --quiet
21/21 generators reproduce their committed vectors
```

**One pre-existing failure on `main`, found while wiring this in and deliberately not fixed here** (it belongs to
another task and is outside this task's scope; reported so nobody reads it as this branch's):

```
$ node --test tools/vector_dependency.test.mjs   # on origin/main after the rebase, clean checkout
not ok 1 - every core/*/gen_*.mjs has a dependency probe
    generators with no probe: core/uwb/gen_uwb.mjs
```

A second red I hit earlier, the "invisible red" list in `core/vectors.test.mjs` (`core/uwb/uwb.test.mjs` and
`tools/ranging/motion_bearing_sim.test.mjs` were on disk but named by no CI `run:` step), **was fixed on `main` by
`8c9db26` while this branch was in progress** — that test is green here, 6/6.

This branch's own wiring is green: `core/ranging/ranging.test.mjs` is named by a `run:` step in
`.github/workflows/ci.yml`, and `core/ranging/gen_ranging.mjs` has a dependency probe in
`tools/vector_dependency.test.mjs` that bites (`core/ranging/gen_ranging.mjs -> traces/ranging_vectors.json`).

---

## 9. What this document does not authorise

No app code, no UI, no wire change, and no port. `core/ranging/` is a pure solver with vectors, in the same shape
as `core/uwb/` and `core/signal/`, and nothing reads it yet. The `WALK_BEARING` gate stays **closed by default**
(`UWB-FINDING` §2.3); this document adds the crowd's answers to the case for opening it, and adds a second reason
to keep it closed on NAN-RTT at 2 m: the crowd refuses at that σ rather than drawing.
