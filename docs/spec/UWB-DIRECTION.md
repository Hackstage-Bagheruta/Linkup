# UWB-DIRECTION — a bearing from UWB range plus both phones' velocity

Task **563ada23** (UWB-DIRECTION-ALGO). Builds on the VELOCITY-BEARING study (task 5cfdeabf,
`tools/ranging/velocity_bearing_sim.mjs`).

## 1. Why this exists

UWB gives an excellent peer **range** and range-rate. It gives a native **direction** only while a
Nearby Interaction session is actually running, and on our phones not even then: `uwb_caps` on an
iPhone 15 Pro (A17, `main` 0501d93) logs

```
precise_distance=true  direction=false  camera_assistance=true  extended_distance=true
```

so a UWB session without camera assistance measures a peer's distance in centimetres and produces **no
arrow**. Camera assistance costs the camera, the light and the user's patience, and it degrades exactly
where a festival is crowded.

But if both phones know their own velocity, the peer's **range rate** is a bearing:

```
rho_dot_k  =  r_hat_k . (v_peer_k - v_self_k)                                            (1)
```

`rho_dot` is differenced from the range stream; both velocities are local measurements. One equation per
sample in the single unknown bearing. Nothing new goes on the wire for this: the peer's velocity is
optional (§6).

## 2. The geometry is the algorithm

Equation (1) as written is the **near-field** model: `r_hat_k` is different at every sample because the
peer's bearing really does rotate across a 1–5 m window — tens of degrees for two people converging.

The naive form holds **one** `r_hat` for the whole window (the far-field / short-walk approximation, and
the shape of the original "share the velocity vector" proposal). It is a 2×2 closed-form least squares,
easy to port, and **useless here**: the published study measures it at **0% within 20°** at 1–5 m even on
perfect data, because a constant `r_hat` bias of 3–5 m is not a small error — it is the error.

The implementation (`core/ranging/velocity_bearing.mjs`, `solveNearField`) therefore:

1. hypothesises the bearing **at the middle sample** of the window, since that is the instant the window
   is least uncertain about;
2. rebuilds the peer's whole track outward from that hypothesis — forward with `w = delta-v + v_self`,
   backward with the same relation in reverse — and snaps each reconstruction onto the measured range at
   its own sample, so range error stays radial and the range rate is the only thing setting the angle;
3. grid-searches the cost (0.5° over a full turn, branch-and-bound so the answer is bit-identical to the
   exhaustive search) and then refines inside the winning cell by ternary search.

The reported σ comes from the **curvature of the cost at the minimum**, fitted as a least-squares
quadratic over the cost at ±1, ±2, ±3°, not from a three-point second difference: `C(θ±1°) − 2C(θ)` is a
difference of three noisy numbers divided by `h² = 3·10⁻⁴`, which amplifies the noise by ~3000 and
under-reports σ by ~3× — in the direction that draws a confident wrong arrow.

## 3. The error budget is set by ranging, not by bytes

From the study's table T7 (L-shaped walk, perfect velocity, only ranging noisy):

| ranging σ | near-field median error |
|---|---|
| 0 m | 2.8° |
| 0.35 m | 3.7° |
| 1.0 m | 6.6° |
| 2.0 m | collapse (8% resolve) |

UWB ranging indoors is **centimetres** on a clear line of sight. It is comfortably inside this window,
which is the whole reason this algorithm is worth wiring: the limiting factor is not the maths, and it
is not the phone.

## 4. The refusal set

A bearing that cannot be trusted must never be drawn. Every entry point returns `verdict` `ok` or
`refuse` **plus a reason**, and on `refuse` no bearing and no σ — there is no third state. In gate order:

| reason | when | why it is not optional |
|---|---|---|
| `velocity_uncertainty_unknown` | a pair has no positive `sigmaDv` | without a declared uncertainty the estimator cannot tell signal from noise, and its own error bars would be fiction |
| `peer_stationary` | both parties' rms speed < `minPeerSpeedMps` (0.15 m/s) | nothing moved, so nothing was observed |
| `co_walking` | both moved, but rms \|Δv\| < `cowalkSpeedRatio` (0.25) × their own speed | side by side at the same pace: an "am I moving?" check passes and the window is still flat |
| `motion_too_small` | rms \|Δv\| < `minMotionRatio` (3) × declared velocity σ | the relative motion is inside its own error bar |
| `too_few_pairs` | fewer than `minPairs` (6) usable pairs | |
| `mirror_ambiguous` | a second bearing ≥ `mirrorSeparationDeg` (45°) away fits within `ambiguousCostRatio` (1.1) | §5.1 — the twin is real, not a numerical artefact |
| `uncertain` | reported 1σ > `maxSigmaDeg` (25°) | the same 25° wedge gate the Find screen already uses |
| `ranging_too_coarse` | declared ranging σ > `maxRangingSigmaM` (1.0 m) | past T7's collapse point |
| `clock_offset_unbounded` | no bound declared on the inter-phone offset, or a bound > 50 ms | see below |
| `clock_offset_exceeded` | the declared offset itself is outside 50 ms | |
| `bad_window` | even slope window, or fewer than 3 samples | |

**The clock offset is the one error this estimator cannot see.** A constant offset τ makes every
peer-velocity lookup τ early, so Δv gains a spurious `a·τ` that does not look like noise in the residuals
and does not look stale to any freshness gate — the packet looks fresh while being τ seconds wrong. So an
*undeclared* bound is a **refusal**, not a default of zero.

**A native direction is preferred only while its own σ is inside the wedge gate.** Presence is not
evidence: the FOV-edge case this task exists for is a native measurement with σ well over 25°, which is
replaced rather than drawn. `recoverBearing()` is that arbiter and reports `source` = `native`,
`velocity` or `none`.

## 5. The two provably unsolvable walks

Both are in `core/ranging/traces/velocity_bearing_vectors.json` and refuse there.

### 5.1 A straight walk past a stationary peer (`abeam-straight-walk`)

The peer stands still 5 m east; you walk 8 m north past them. Reflect the peer across the walk axis: the
path is identical, `Δv = −v_self` is identical, so **every** `r_hat_k·Δv_k` is identical. The data cannot
distinguish the two bearings, at any range, at any noise level, with any amount of walking. No amount of
algorithm fixes this — it is a symmetry of the measurement. It is reported as `mirror_ambiguous`.

A **turn** breaks it, which is the entire reason the Find copy asks for one ("take three steps" should be
a step and a turn, not three steps on a line).

### 5.2 Both standing still, or both walking together (`both-still`, `uwb-cowalk`, `uwb-both-turn`)

`Δv ≈ 0` ⇒ `rho_dot ≈ 0` for every sample. Equation (1) becomes `0 = 0`: there is no observation at all.
Standing still is the obvious sub-case (`peer_stationary`); walking side by side at the same pace is the
dangerous one, because both phones *are* moving and every naive "is the user walking?" check passes
(`co_walking`).

### 5.3 The honest limit that is not provable, only declared

With **no peer velocity on the wire**, the estimator is told the peer is stationary. That assumption costs
a declared 0.3 m/s of uncertainty, and when the friend is in fact walking this makes `Δv` wrong in a way
the residuals cannot see. The vectors pin the behaviour on one side (`neutral-but-peer-walks` refuses,
`uwb-peer-walks` with the velocity supplied resolves within 2.3°), but the general statement is:

> Without a peer velocity, the recovered arrow is only good while the friend is roughly still.

A peer velocity, when a frame carries one, drops in through `solveBearingFromRangeRate({peerVel})` with no
change to the maths — that path is already exercised by the vectors.

## 6. What is wired, and what is not

**Wired (iOS).** `ios/LinkUp/Signal/RangeRateBearing.swift` is the port; `RangeRateBearingTracker` holds
the window and `PedometerVelocitySource` derives the walker's velocity from `CMPedometer` walking distance
along the compass heading. `RadarUWBCoordinator.directionSource(for:)` is the call site: when
`UWBDirectionMath` produces a `NaN` bearing (no native direction), the peer range goes to the tracker and a
fresh recovered bearing fills the arrow in. With no recovery the source stays distance-only, which the Find
screen already renders as "look around".

Behind `linkup.uwbRangeRateBearing.v1`, **default OFF** — the `RadarUWBPolicy` pattern.

**Not wired, deliberately.**

- **No new frame.** No peer-velocity frame is defined here. (`0x05` is already `FRIEND_REQ`; the study's
  modelled 12-byte `PEER_VELOCITY` payload is used by the simulator only and is not allocated on the wire.)
- **No Android port.** `androidx.core.uwb` is a follow-up, not this task.
- **No camera assistance** — that is the opposite path and it lives in another task.

## 7. Reproducing the numbers

```sh
node core/ranging/gen_velocity_bearing.mjs --check      # 25 vectors, no drift
node --test core/ranging/velocity_bearing.test.mjs      # 11 tests, replays the vectors
node tools/check_vectors.mjs                            # 21/21 generators reproduce
node tools/ranging/velocity_bearing_sim.mjs             # the study's tables T1-T9, H1-H5
```

The vectors are **not** a sweep: each `input` was captured once from the simulator's own
`buildObservation()` (scenario, seed and noise recorded per case), so the geometry and noise are the ones
the error budget was measured on, and `truthBearingDeg` is the simulator's truth. Both the JS module and
the Swift port replay the same file, so the two implementations cannot disagree without one of them going
red.
