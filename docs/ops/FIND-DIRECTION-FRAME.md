# FIND-DIRECTION-FRAME — where the Find arrow's direction actually comes from, and the geometry it cannot resolve

Task **b38e79f6** (dirframe). Branch `fix/find-direction-frame`, base `origin/feat/field-build-all` @ `b9bbdee`.
Symptom under audit: *QR pairing works on two real iPhones and the UWB DISTANCE is accurate, but the Find compass
DIRECTION is sometimes plainly wrong — the arrow points the wrong way while the metres are right.*

## 0. The evidence that decides the subject

The Find arrow on our phones does **not** come from `NINearbyObject.direction`. The field log record is
`uwb_caps` (`docs/spec/UWB-DIRECTION.md:13`):

```
precise_distance=true  direction=false  camera_assistance=true  extended_distance=true
```

and `has_direction` is **0 %** in the field logs on iPhone 15 Pro / 15 Pro Max. Everything the phone draws as a
direction is therefore produced by **our own-velocity solver** — `RangeRateBearing`
(`ios/LinkUp/Signal/RangeRateBearing.swift`), fed by `RadarUWBCoordinator.directionSource`
(`ios/LinkUp/Radar/RadarUWBCoordinator.swift:543`) through `RangeRateBearingTracker.note`
(`ios/LinkUp/Radar/RangeRateBearingTracker.swift:109`):

```
rho_dot_k = r_hat_k . (v_peer_k - v_self_k)
```

with `v_peer = 0` **declared**, because no peer velocity goes on the wire. Distance is the radio's centimetres;
direction is *derived from the change of that distance while I walk*. That asymmetry is exactly why the two can
disagree: a wrong direction is a solver failure, not a ranging failure.

The audit of the Nearby Interaction frame itself (device vs world, camera assistance, pitch, heading
orientation) is recorded in §3 because it was asked for — but on these devices it is **moot** for the Find arrow:
`NINearbyObject.direction` is `nil`, `UWBFindAzimuth` never runs, and `UWBFindFeed.plot` returns a distance-only
plot (`bearingDeg: .nan, bearingKnown: false`).

## 1. The frame, checked and pinned (pure test table)

`FindBearingFrameTests` (`ios/LinkUpTests/FindBearingFrameTests.swift`, runs in `tools/ios/uwb_spike_pure_tests.sh`)
pins the conventions the solver assumes, with synthetic geometry — a peer that stands still at a known bearing and
range, a walker at a known velocity:

| Test | What it pins |
|---|---|
| `testBearingOfVectorIsClockwiseFromNorth` | `x` is EAST, `y` is NORTH, `bearingOfVector` = `atan2(x, y)`: `(0,1)→0`, `(1,0)→90`, `(0,-1)→180`, `(-1,0)→270`. An `atan2(y, x)` "fix" would turn every arrow 90 deg. |
| `testApproachIsNegativeRangeRateAndRecedeIsPositive` | `rho_dot` is `d(rho)/dt`, negative on approach. An inverted sign answers the mirror image — the classic "arrow backwards, distance perfect". |
| `testRotatingTheScenarioRotatesTheBearing` | rotating the whole scenario by 40 deg rotates the recovered bearing by 40 deg, not −40: this is what distinguishes a correct east/north frame from a mirrored one. |
| `testStraightWalkResolvesThePeerOnTheWalkAxis` | the only two bearings a straight walk resolves: on the walk axis and exactly behind it. |

## 2. The two proven defects

### 2.1 The reflection twin the mirror gate cannot see — **the cause of the wrong arrow** (fixed)

`solveNearField` (`ios/LinkUp/Signal/RangeRateBearing.swift:498-511`) compares the winner against the best rival
basin **more than `mirrorSeparationDeg` = 45 deg away**:

```swift
while a < 360.0 {
    if abs(wrap180(a - theta)) > mirrorSeparationDeg {
        let cost = nearFieldCost(pairs, a, bound: runnerCost)
```

But a walk at constant velocity makes the cost **exactly symmetric about the walk axis**: the twin of `theta` is
`2 · axis − theta`, and the two minima are `2 · |theta − axis|` apart. So the twin moves **into** the 45 deg
window exactly when the peer is near the walk axis — the most common Find geometry of all ("my friend is roughly
ahead of me, I walk towards them"). There it was never compared, and the solver returned **one side as a confident
bearing**.

Measured on the synthetic table (stationary peer at 4 m, straight walk at 1.4 m/s, exact ranges, 10 Hz):

| True bearing | Shipped answer | Error | Sigma the wedge claimed |
|---|---|---|---|
| 10 deg (friend slightly right of my walk) | **342.8 deg** | **−27.2 deg** | ~1 deg |
| 190 | 173.0 | −17.0 | ~1 deg |
| 195 | 169.4 | −25.6 | ~1 deg |
| 200 | 165.9 | −34.1 | ~1 deg |
| 205 | 162.3 | −42.7 | ~1 deg |
| 210 (friend behind-left) | **158.7 deg** | **−51.3 deg** | ~1 deg |
| 355 | 8.7 | +13.7 | ~1 deg |

A friend 10 deg to your right was drawn 27 deg to your **left**, inside a ±1 deg wedge, next to a distance in
centimetres. That is the reported symptom, in one line.

**The fix** (`RangeRateBearing.swift:541-571`, same rule in `core/ranging/velocity_bearing.mjs`): the reflection
`2 · axis − theta` is now compared explicitly, with a new constant `mirrorTwinFloorDeg = 10` — inside that band the
twin is the same answer (10 deg of separation is at most 5 deg of side ambiguity, well inside the ±25 deg wedge
`FindCompass` draws), beyond it the honest verdict is the existing `mirror_ambiguous` refusal. The twin check runs
*after* the sigma gate, so a merely noisy window still reports `uncertain`.

**Consequence, on the record:** a perfectly straight walk now answers only the walk axis and its exact reverse
(`testOnlyTheWalkAxisIsResolvableOnAStraightWalk`); everything else says "keep walking", and the same bearings
resolve as soon as the walk curves — `testCurvedWalkResolvesWhatTheStraightWalkRefuses` (150/165/210 deg on a
60 deg arc: ok, ≤ 12 deg error). That is what the Find "curve your path" copy is for. If the product would rather
keep the arrow and widen the wedge to cover the ambiguity, that is a `sigmaDeg` change on top of this rule, not a
different rule — decision for the human lead, not smuggled in here.

**The vector contract** (`core/ranging/traces/velocity_bearing_vectors.json`, regenerated with
`node core/ranging/gen_velocity_bearing.mjs`) moved three cases, all in the honest direction:

| Case | Before | After |
|---|---|---|
| `uwb-crossing` (truth 123.5) | ok **146.8**, sigma 2.6 (23.3 deg wrong) | `mirror_ambiguous` |
| `ble-cs-crossing` (truth 123.5) | ok **148.2**, sigma 5.6 (24.7 deg wrong) | `mirror_ambiguous` |
| `uwb-radial-close` (truth 0) | ok 350.2, sigma 8.2 (9.8 deg wrong) | `mirror_ambiguous` |

Two of those were confident lies in the fixture; one was an honest-within-sigma answer that this rule now trades
for a refusal (see the consequence above). `node --test core/ranging/velocity_bearing.test.mjs` is green (11/11),
including its "arrow-grade" assertions (median error ≤ 5 deg, none > 20 deg on turned walks).

### 2.2 One range sample per observation, not per call (fixed)

`RadarUWBCoordinator.syncFromRanging()` runs on every Nearby Interaction observation **and** on every compass
heading callback (`updateHeading`) **and** on every gravity tick (`updateAttitude`) — all three re-reading the same
`PrecisionRanging` sample. `RangeRateBearingTracker.note` stamped each append with `clock()` *at the call*, so a
re-read appended a second copy of the same `rho` at a later instant. A duplicated `rho` is a **zero-slope sample**
in the 3-sample window, and a zero slope says "the range is not changing" — which is a different bearing.

Measured (same synthetic walk, one append per call at NI 10 Hz + heading 3 Hz + gravity 2 Hz, window capped at 25
samples as the tracker caps it):

| True bearing | One sample per observation | One sample per call (old) |
|---|---|---|
| 0 | ok 0.0 (err 0.0) | ok 8.0 (err +8.0) |
| 180 | ok 180.0 (err 0.0) | ok 158.4 (**err −21.6**) |

With §2.1 applied the corrupted window refuses instead of lying (`mirror_ambiguous`); with §2.2 applied the
honest window comes back. **The fix:** `note(rangeMeters:velocity:peerVelocity:ageSeconds:at:)` stamps the sample
with the **observation's** instant (`RangeRateBearing.sampleTime(now:ageSeconds:)`, pinned by
`testOneObservationIsOneRangeSample`), and `syncFromRanging` now reads `ranging.lastSample(for:)` so it has the age
to pass in. Re-reads of one observation are then the same instant, and the tracker's existing `t > last.t` dedupe
drops them.

`RadarUWBCoordinator` and `RangeRateBearingTracker` import UIKit/CoreMotion, so this fix is `swiftc -parse`-checked
on this host only; the arithmetic it depends on is pure and tested, and the tracker's own behaviour needs a device
run (§4).

## 3. Ranked hypotheses — the full list, with the signature each predicts and what the audit found

| # | Hypothesis | Where | Signature it predicts | Verdict |
|---|---|---|---|---|
| 1 | **Mirror twin inside the 45 deg window** (§2.1) | `RangeRateBearing.swift:498-511` | arrow wrong by 15-50 deg in a *narrow* band of bearings, near the walk axis and near its reverse; wedge stays ~1 deg; distance perfect | **PROVEN, fixed.** Reproduced on the synthetic table; red test output in §5. |
| 2 | **One range sample per call** (§2.2) | `RangeRateBearingTracker.swift:109-126` / `RadarUWBCoordinator.swift:513` | up to ~22 deg error wherever heading/gravity callbacks interleave NI observations (i.e. always, during Find); intermittent | **PROVEN, fixed.** Simulation numbers above; call site parse-checked, needs a device run. |
| 3 | Peer is not actually stationary (the declared `v_peer = 0`) | `RangeRateBearing.swift:664-668` (`peerVel: nil → neutral`), `RangeRateBearingTracker.swift` `peerStationarySigmaMps: 0.3` | a *walking* friend: residuals grow; the honest outcome is a refusal, not an arrow | **Designed in, not a bug** — the declaration is charged to the motion gate; the vector `neutral-but-peer-walks` pins the refusal. If a field run shows confident wrong arrows while the friend walks, the charge (0.3 m/s) is the number to raise. |
| 4 | Solver's own model bias on a straight walk | the centred 3-sample slope in `windowedRangeRate` | a *systematic* few-degrees error (measured 3-9 deg) in the resolved band, growing with standoff and walk speed | Present, not a wrong-arrow defect: it is inside the ±25 deg wedge and priced by `sigmaDeg`. Not fixed here. |
| 5 | Magnetic vs true north | `AppState.swift:139` (`trueHeading >= 0 ? trueHeading : magneticHeading`), `OwnVelocityEstimator.swift:78,241` | **constant** offset = declination (~3-15 deg in Europe), not "sometimes plainly wrong" | Partly mitigated, **not** fixed: the PDR branch charges a 10 deg declination allowance into `sigmaMps` (`magneticDeclinationAllowanceDeg`), so a magnetic-only heading widens the wedge instead of shifting the arrow; the GPS branch uses `location.course` (true) and needs no correction. The two frames are never mixed in one sample. A constant offset here cannot produce the reported 27-51 deg wrong-way arrows. |
| 6 | `headingOrientation` / interface orientation | never set anywhere in `ios/` (grep: no occurrence); `ios/project.yml:59-60` is portrait-only | constant ±90/180 deg offset if the reported orientation disagreed with the held orientation | **Cleared.** CoreLocation's default is portrait and the app is portrait-only; the projection from a device frame to a bearing does not pass through an interface orientation anywhere in the Find path. |
| 7 | Camera assistance changing the direction's frame between spike and Find | `NearbyInteractionPeerRanging.swift:80-92`, `UWBSpikeSession.swift:260` | spike-vs-Find disagreement in the *direction* only | **Moot on these devices and cleared by construction:** `UWBSessionGate.cameraAssistanceEnabled` returns `false` whenever both phones measure direction (`UWBSpikeFinding.swift:75-81`), and when they do not, Find hard-codes `v1RulingAllowsCamera: false` — so the two paths agree by the same decision function. With `direction = nil` there is no native angle to disagree about in either. |
| 8 | NI device frame / azimuth extraction (`atan2` order, axis mapping, pitch) | `UWBFindBearing.swift:28-60,177-244` | constant 90/180 deg, or tilt-dependent error | **Moot on these devices** (direction is `nil`), and the math was checked: the projection `forward = cos(p)·y − sin(p)·z`, `right = x`, `atan2(x, forward)` is self-consistent for the assumed frame (+x right, +y top edge, −z back camera), and the measured-attitude path reduces to the assumed one at ideal gravity (`RadarUWBPitchTests`). Whether Apple's actual frame matches that assumption needs a device with a U1/U2 *and* `supportsDirectionMeasurement = true` — see §4. |
| 9 | Heading used twice (bearing + arrow) | `RadarUWBCoordinator.swift:85` (`headingDegrees + relativeAzimuth`), `FindCompass.swift:176` (`plot.bearingDeg - heading`) | errors would cancel; only *jitter* from the compass, not a stable wrong direction | **Cleared by algebra, and pinned by test:** the arrow is `bearing − heading` with the same heading stream on both sides, so declination, `headingOrientation`, smoothing lag and compass bias cancel identically; only the *rate* of heading change matters (a stale heading between the solve and the draw shows as jitter). `testRotatingTheScenarioRotatesTheBearing` covers the frame side. |
| 10 | The latch holding a stale arrow | `BearingLatch.swift` (rules 1-5), `RadarUWBCoordinator.swift:580-587` | arrow correct at the start of a hold, drifting as the walker moves (`atan(travel / standoff)`) | **Already fixed by task 194edba9** (travel budget `atan(25 deg)·standoff`, sigma grows with travel, five invalidation rules). Re-checked: no change needed. |
| 11 | Filtering jitter | `HeadingSmoother` (`AppState.swift:1370-1374`), `gravitySmoothing` 0.85 | jitter, not a stable wrong direction | Not a defect for this symptom. |

## 4. What still needs a real device

1. **A walk that is deliberately straight** (Find open, friend standing ~4 m away): before this branch the arrow
   appears at ±(the twin side); after it the Find screen should say "keep walking" (`FindPathStatus` prints
   `· why mirror_ambiguous` on the DEBUG Find line) and the arrow should appear within a few metres of curved
   walking. That is the observable this fix changes on the phone.
2. **The call-site fix (§2.2)**: `RadarUWBCoordinator`/`RangeRateBearingTracker` are parse-checked only on this
   host. A device run should show the range-rate arrow appearing *more* (the re-read window no longer corrupts
   the slope) and `arrow_invalidated`/`arrow_obtained` events unchanged.
3. **The NI frame question (§3 #8)** stays open for a device that actually reports
   `NINearbyObject.direction` (`supportsDirectionMeasurement = true`, camera assistance off): a 4-posture spot
   check (peer N/E/S/W at a known heading, phone flat vs upright) is the only thing that can confirm Apple's
   axis convention against the one assumed in `UWBFindBearing.swift`.
4. `RangeRateBearingTests` (the Mac-side replay of the regenerated vectors) cannot run on this host: run it in
   Xcode before the next field build.

## 5. Test output (Linux, Swift 6.3.2, pure lane)

Before the fix (the new table against the shipped solver) — `tools/ios/uwb_spike_pure_tests.sh`:

```
Test Suite 'FindBearingFrameTests' failed at 2026-12-13 09:42:06.321
	 Executed 8 tests, with 13 failures (0 unexpected) in 0.42 (0.42) seconds
...
FindBearingFrameTests.swift:192: error: ... : XCTAssertEqual failed: ("["10 deg: drew 342.8 deg (-27.2 deg wrong)", "190 deg: drew 173.0 deg (-17.0 deg wrong)", "195 deg: drew 169.4 deg (-25.6 deg wrong)", "200 deg: drew 165.9 deg (-34.1 deg wrong)", "205 deg: drew 162.3 deg (-42.7 deg wrong)", "210 deg: drew 158.7 deg (-51.3 deg wrong)", "355 deg: drew 8.7 deg (13.7 deg wrong)"]") is not equal to ("[]") - a straight walk drew a bearing its own geometry cannot tell from the mirror
FindBearingFrameTests.swift:196: error: ... : XCTAssertGreaterThanOrEqual failed: ("54") is less than ("60") - only 54/72 straight-walk bearings refused: the twin is still being drawn as an answer
Test Suite 'All tests' failed ... Executed 248 tests, with 13 failures (0 unexpected) in 3.904 (3.904) seconds
```

After the fix:

```
Test Suite 'FindBearingFrameTests' passed at 2026-12-13 09:58:36.202
	 Executed 9 tests, with 0 failures (0 unexpected) in 0.42 (0.42) seconds
Test Suite 'All tests' passed ... Executed 249 tests, with 0 failures (0 unexpected) in 4.13 (4.13) seconds
```

JS side (the module and the regenerated vectors are the shared contract):

```
$ node --test core/ranging/velocity_bearing.test.mjs
# tests 11
# pass 11
# fail 0
```

Swift↔JS parity on the regenerated contract (throwaway harness in the pure lane's sandbox, not committed —
`RangeRateBearingTests` replays the same file on a Mac):

```
MATCH: 25 / 25        # verdict, reason, bearingDeg to 9 decimals and sigmaDeg identical to the JS module
```

`swiftc -parse` on this host for every changed file that the pure lane cannot compile:
`RadarUWBCoordinator.swift`, `RangeRateBearingTracker.swift`, `PrecisionRanging.swift`,
`UWBFindBearing.swift`, `FindCompass.swift`, `RangeRateBearing.swift`, `FindBearingFrameTests.swift`,
`RangeRateBearingTests.swift` — all `parse OK`.
