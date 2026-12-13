# FIND-DISTANCE-TRUTH — Find consumes the UWB distance the way the spike does

**Task `727cf0a4`.** Branch `feat/find-distance-truth`, off `origin/feat/field-build-all` (`7ef200e`, which contains
`33586da`). **No wire change, no spec vector change, no heading work.**

The human lead's ruling: the DEBUG UWB spike sheet's distance meter was *exceptionally accurate* and **is the distance
truth**. Find's distance is therefore the thing under suspicion, and this change makes Find consume UWB distance the
same way the spike does — and makes any remaining divergence impossible or visible.

---

## 1. What was already the same (not touched)

Read, not assumed: both paths take `NINearbyObject.distance` raw with no filtering or smoothing
(`UWBSpikeSession.record(sample:)` vs `NearbyInteractionPeerRanging.session(_:didUpdate:)`), and both run
`NINearbyPeerConfiguration(peerToken:)` against a hand-exchanged token. **The measurement was never the difference**,
so nothing in the ranging math changed here.

## 2. The five differences, and what each became

| # | Difference (audited) | Change |
|---|---|---|
| 1 | NI config could diverge: the spike set `config.isCameraAssistanceEnabled` through `UWBSessionGate.cameraAssistanceEnabled(…)` and logged it; `NearbyInteractionPeerRanging.run` never set it and took the platform default silently | The Find adapter now computes the value through **the same helper**, with the same v1 ruling constant (`v1RulingAllowsCamera: false`), assigns it to `config.isCameraAssistanceEnabled`, and reports it as `PrecisionRangingEvent.configured(cameraAssistance:)`. `PrecisionRanging` keeps it and `AppState` logs it as the `uwb_config` event with `path: "find"` — so the one accuracy-affecting setting can no longer differ invisibly |
| 2 | Find never showed the number: `FindCompass.distanceText` renders bands only (`right here` ≤ 2 m / `nearby` ≤ 10 m / `same area` ≤ 25 m) from `distance ± halo`, so a good 2.34 m range printed as a word | `UWBFindDistance.copy` gives the measured copy — **metres, one decimal, no sigma** (`~2.3 m`) — carried on `FindCompass.PlotInput.measuredText` → `Output.measuredText`, shown next to the band wording in `FindFriendView` (`find.measuredDistance`). The band copy is untouched: it is the frozen FIND-COMPASS/#9044 text the vector replay pins |
| 3 | `UWBFindFeed.plot` set `rssiOverride: true` on a **measured** UWB row; the flag means "this distance came from RSSI" and `FindCompass` reads it to refuse the arrow hold, so a real UWB fix lost its hold | The flag now comes from `DistanceProvenance` (`uwb`/`gps` → `false`, `rssi` → `true`), and the hold rule itself is the tested `UWBFindDistance.canHoldArrow(isPoint:headingUsable:distanceCameFromRSSI:)` that `FindCompass.step` calls. A measured UWB point keeps its hold; an RSSI bound still does not |
| 4 | `PrecisionRanging.estimate(for:)` returned nil once a sample was older than `freshness = 2 s`, so a momentary gap blanked the distance **and** the arrow while the spike kept the last sample | `freshness` is renamed `staleAfter` (a label, not an expiry), and `PrecisionSample` carries `observation + ageSeconds`. `lastSample(for:)` never expires the measurement; `estimate(for:)` stays the fresh-only view the radar needs. The expiry task no longer deletes the fix — it only marks the session quiet. Find prints `~2.3 m · 6 s old` instead of nothing, and refuses only the *bearing* once stale |
| 5 | In the field runs the Find session never started at all (zero `0x08` frames, task `e97f4f81`) | **Not attempted here.** Nothing in this change assumes Find has a live fix; the new copy only appears when one exists |

## 3. The copy rules (human lead, 2026-12-14)

- User copy carries the measured distance in **metres only, one decimal**, e.g. `~2.3 m`, with the existing band
  wording next to it. **No `+/-`, no sigma, no wedge numbers, no degrees.**
- The tilde is kept because it is the product-shaped UWB copy the repo already ships (`UWB-FINDING` §6.6 rule 1 /
  FIND-COMPASS F3, `UWBSpikeFinding.label`) — the same function the spike's product row uses, which is what the
  parity test pins. Say the word and it drops.
- The two-decimal figure (`2.34 m`) stays where it belongs: the spike's `Distance (raw)` tape-check row.
- The sigma stays where it is useful: `UWBBearingSigma` feeding `FindCompass.maxWedgeDeg` (does an arrow get drawn at
  all), and the DEBUG-only Find line (`find.measuredDebug`) that prints halo + wedge for a bug report.
- **The pre-existing #9044 sigma copy is gone from Find** (human lead ruling, 2026-12-14): the `Precision: ±N m` line
  (`find.precision`) and the `arrow ±N°` line (`find.wedge`), plus the `Radar6Wording.findPrecision`/`findWedge`
  helpers that produced them, are removed. The ±σ *wedge shape* behind the needle stays — it is a picture, not a
  number — and the internal wedge gate is unchanged. `Radar6UITests` now asserts both identifiers are absent.
- A mark/sample older than `staleAfter` (2 s) keeps its number and gains ` · N s old`. The boundary is
  `age >= staleAfter`, identical to the rule `estimate(for:)` has always applied, so "old" in the copy and "not
  fresh" in the ranging layer cannot drift.

## 4. What lands in the field log

New additive LOG-v1 event (Gate 2 ignores an `ev` it does not grade; booleans only, no token, no coordinates):

| `ev` | `detail` |
|---|---|
| `uwb_config` | `camera_assistance` (bool), `path` (`find`) — written once per configured Find session |

Read it next to `uwb_caps` (the hardware answer, once per launch) and `radar_plot`'s `bearing` flag: together they
say what the radio was asked to do and whether the arrow was allowed.

## 5. Verification

Executed on this host (Fedora, Swift **6.3.2**, no Xcode), `tools/ios/uwb_spike_pure_tests.sh`:

```
Test Suite 'All tests' passed — Executed 197 tests, with 0 failures (0 unexpected)
   ↳ Testing Library Version: 6.3.2 · x86_64-unknown-linux-gnu
```

That lane compiles the **real** `FindCompass`, `UWBFindFeed` (`UWBFindBearing.swift`), `PrecisionRanging`,
`UWBFindDistance` and `EventLogger` (three transcribed stubs, named in the script), so the new file
`ios/LinkUpTests/UWBFindDistanceParityTests.swift` (21 cases) asserts:

- **parity**: `2.34 m` renders `~2.3 m` through the spike's `UWBSpikeFinding.label` **and** through Find's
  `UWBFindDistance.copy`, driven from the same `Float` the OS delivers; eleven distances, both sides equal; under a
  metre both say `Close by`; the two-decimal figure is only the spike's instrument row;
- the copy never contains `±`, `+/-`, `°`, "sigma" or "halo", at any distance and age;
- a stale sample keeps `~2.3 m` and gains ` · 6 s old`; the session's `PrecisionSample.isStale` and the copy's
  `isStale` agree at every boundary;
- **`rssiOverride` is `false` on a measured UWB row** and `true` only for `DistanceProvenance.rssi`; end-to-end
  through the real `FindCompass.step`, a held arrow survives a lost bearing for a UWB row and does not for an RSSI row;
- **UWB > GPS > RSSI** (`UWBFindSource.preferred`) for every combination, including "nothing to draw";
- the sigma still feeds the internal wedge (`UWBFindFeed.haloMeters`, and a 90° sigma still exceeds
  `FindCompass.maxWedgeDeg`).

`swiftc -parse` passes on all twelve touched/new files. `tools/release_leak_sweep.py`: **11 PASS, 0 FAIL, 1 SKIP**
(A7: no release APK on this host).

### Not compiled here (device/Mac only)

- `ios/LinkUp/Views/FindFriendView.swift` — SwiftUI does not exist on Linux. **Parse-checked, not compiled**: the new
  `measuredDistanceText` / `measuredDebugLine` views and their three call sites have never been typechecked against
  the real SwiftUI API.
- `ios/LinkUp/Radar/NearbyInteractionPeerRanging.swift` — `NearbyInteraction` does not exist on Linux. Its new
  `NISession.deviceCapabilities` read, the `UWBSessionGate` call and the `events?(.configured(…))` line are
  parse-checked only, and the whole adapter is untested on hardware here.
- `ios/LinkUp/AppState.swift` and `ios/LinkUp/Radar/RadarUWBCoordinator.swift` — parsed only (they pull UIKit/Core
  Location/CoreMotion). The `uwb_config` log wiring, the `findCompassPlot` source order and the new `bearingFix`
  freshness split are compiled for the first time by the Mac/CI build.
- No device run, so **no real UWB distance has been compared against a tape** on this branch, and the field finding
  behind item 5 (Find's session never started) is unchanged: task `e97f4f81`.

## 6. Rulings applied, and what is still open

1. **Sigma copy removed from Find** (ruling, 2026-12-14): `find.precision` and `find.wedge` are gone, with the two
   `Radar6Wording` helpers that produced them and the UI-test assertion that expected them. The ±σ *wedge shape* and
   the internal gate stay; the numbers are DEBUG-only now.
2. **The tilde stays** (ruling, 2026-12-14): `~2.3 m` is a measurement, not a claim to the centimetre, and it is the
   string the parity test pins. The spike keeps its two-decimal `Distance (raw)` instrument row.
3. **Item 5 is the real blocker** for the field number: until Find's NI session starts (`e97f4f81`), the new copy has
   nothing to print and Find keeps showing GPS/RSSI. This change makes that state *honest* (no measured copy, no
   invented number), not fixed.
