# FIND-COMPASS — one friend at a time, an arrow only when we know the direction

Task **877f0fd0**. User decision 2026-12-13 (human lead, "method 2"): the multi-friend radar goes away. The Radar
tab becomes a **list of friends with honest distance labels** and a **Find** button per friend; Find shows **one
big compass arrow** toward that friend, relative to the phone heading. Everything in this document is core-side
and testable; the screens are FIND-COMPASS-IOS (a72003be) and FIND-COMPASS-ANDROID (31b604f0).

## 1. Why

Several friend markers on one radar ring at 10 m read as noise, and indoors the ring cannot be precise anyway.
One friend + one arrow is answerable: either we know the direction or we say we do not.

The rule the whole feature exists to protect:

> **The arrow is shown only when the bearing is known.** Otherwise the screen says *Look around* and falls back to
> the existing FIND-WARMTH warmer/colder (RSSI trend). Never an invented arrow.

## 2. The gate (F2 / LOC-FUSE §9)

`bearingKnown` is already computed by the r6 plot (`core/radar/radar.mjs` `plotR6`, `RADAR-PRECISION-1`
5151407c). It is `true` only when **all** of:

| condition | constant | source |
|---|---|---|
| distance `d > 2u`, `u = sqrt(own_acc² + peer_acc²)` | — | radar.mjs `plotR6` |
| both smoothed accuracies ≤ 20 m | `RADAR6.bearingMaxAccuracyM` | radar.mjs |
| the RSSI does not contradict the GPS | `RADAR6.rssiBound*` (F1) | radar.mjs |
| the compass is usable | `RADAR6.compassMaxAccuracyDeg` = 45 | radar.mjs `compassOk` |

FIND-COMPASS adds one more input the plot does not carry: **the current heading**. An arrow needs a heading even
when the bearing is known, so the screen state requires `headingDeg` finite and the compass usable at the moment
of drawing.

## 3. API — `core/radar/compass.mjs` (pure, no coordinates, no wire change)

```js
findCompassState({ plot, headingDeg, headingAccuracyDeg, prevState, now }) ->
  { mode: 'arrow' | 'look_around' | 'no_data', arrowDeg: number|null, label: string|null,
    precisionM: number|null, state }         // pass `state` back as `prevState` next tick
```

- `plot` — the r6 plot for the **selected** friend (`plotR6` / `plotR6Fused`), or `null`.
- `headingDeg` — heading from **true north** (F9), degrees; `null` when unknown.
- `headingAccuracyDeg` — compass accuracy in degrees; `null` counts as usable (the F2 rule).
- `now` — local seconds, used only by the hysteresis.
- `state` — `newCompassState()` to start; the returned `state` must be threaded (RAM only, per selected friend).

### Modes

| mode | when | UI |
|---|---|---|
| `arrow` | bearing known **and** heading usable, after the enter hysteresis | big arrow at `arrowDeg`, plus `label` and `precisionM` |
| `look_around` | we have a friend but no usable bearing (close, poor accuracy, bad compass, contradicted GPS, list row with a distance, or the hold expired) | "Look around" + FIND-WARMTH warmer/colder; `label` still shown honestly |
| `no_data` | no plot at all, or a list row whose distance is unknown | nothing to point at; never latched |

### Fields

- `arrowDeg` = `normalizeDegrees(plot.bearingDeg − headingDeg)` in `[0, 360)`, **only** in `arrow` mode; `null`
  otherwise. While the hysteresis holds, it is the last angle that was actually known — never recomputed from a
  bad heading.
- `label` = the plot's own label verbatim (F3: `40 m` / `~8 m` / `close by` / `Nearby, no direction (~25 m)`).
  The compass does **not** re-derive labels; the r6 rule and the FIND-WARMTH bands own them.
- `precisionM` = `plot.haloM` for a point (`u`, the uncertainty the label refuses to print as a distance, F3);
  `null` for a list row, which has no geometry.

### Return contract — **[RULED]**, closed and frozen

A Swift or Kotlin port must **map** this, not invent around it: the field names, the enum spellings and the
nullability are the contract. Everything below is pinned by `compass_vectors.json` and replayed by
`core/radar/compass.test.mjs`.

| field | type | present | frozen value set / rule |
|---|---|---|---|
| `mode` | string enum | always | **exactly** `"arrow"` · `"look_around"` · `"no_data"` — snake_case, no other spelling, no `"unknown"`/`"idle"`/`"waiting"`. The port switch must be exhaustive over these three |
| `arrowDeg` | number \| null | `number` **iff** `mode === "arrow"`; `null` otherwise | `[0, 360)`, degrees **clockwise from straight ahead** (0 = the friend is in front of the phone): `normalizeDegrees(plot.bearingDeg − headingDeg)`. Never negative, never 360 |
| `label` | string \| null | `string` whenever a plot exists; `null` only when `plot` is `null` | copied **verbatim** from `plot.label` — `"40 m"` · `"~8 m"` · `"close by"` · `"Nearby, no direction (~25 m)"`. The compass never formats, rounds or re-derives a label (F3 owns them) |
| `precisionM` | number \| null | `number` for a point, `null` for a list row or no plot | `= plot.haloM`, unrounded, the same `u` the label refuses to print as a distance (F3) |
| `state` | object | always | RAM-only, never persisted, never on the wire. Thread it back as `prevState` next tick; selecting a different friend resets it to `newCompassState()` |

`state` is opaque to the UI but **not** to the port, because a port round-trips it between ticks. Its fields are
frozen too:

| `state` field | type | meaning |
|---|---|---|
| `mode` | `"arrow"` \| `"look_around"` \| `"no_data"` | the mode that was reported last tick; `mode` and `state.mode` agree in every vector |
| `knownStreak` | integer ≥ 0 | consecutive usable-bearing ticks (drives `arrowEnterTicks`); reset to 0 by `look_around` and `no_data` |
| `lastKnownAt` | number \| null | local seconds of the last usable-bearing tick, `null` when none is held |
| `lastBearingDeg` | number \| null | the **absolute** bearing (degrees from true north) of the last usable-bearing tick, `null` when nothing is held. Never the drawn angle — see REQ-4 |

Constants (`COMPASS`, exported and read by the generator as well — the port copies the numbers, never recomputes
them): `arrowEnterTicks = 2`, `arrowExitSec = 5`, `maxHeadingAccuracyDeg = RADAR6.compassMaxAccuracyDeg` (45).
`COMPASS_MODE` is `{ arrow: "arrow", lookAround: "look_around", noData: "no_data" }` — the key names are internal,
**the string values are the contract**.

## 3a. Honest distance copy and the ±sigma wedge (#9044, human lead approved 2026-12-13)

LIVE Find only — a PIN-1 pin keeps its own rule (arrow always outside 3 m, PIN-1 §5 v1.1).

- `distanceText(plot)` replaces the "close by" halo label for a GPS point:
  `d > 2u` → `"~N m"` (a measurement); `u > 25` → `"distance uncertain"`; otherwise bands on the **upper bound**
  `d + u`: `≤ 2` `"right here"`, `≤ 10` `"nearby"`, `≤ 25` `"same area"`, else `"distance uncertain"`. The UI pairs
  `"distance uncertain"` with the FIND-WARMTH level. A list row (BLE only) keeps its RSSI label (F3).
- `wedgeDeg(plot)` = `atan(u / d)` in degrees, 0.1° half away from zero. The arrow is drawn as a wedge of ±that
  angle and labelled `"±N°"`; the F2 gate additionally requires `wedgeDeg ≤ 25` (`maxWedgeDeg`), so a wedge wider
  than 25° is "Look around". `findCompassState` returns `distanceText` and `wedgeDeg` (null without an arrow).
- Precision UWB at 2–10 m indoors is same-platform only (iPhone↔iPhone, UWB Android↔Android); iPhone↔Android
  keeps the BLE/GPS bands.
- Vectors: group `bands` (`text`: distanceText + wedgeDeg per plot; `ticks`: findCompassState). `cases` and
  `sequences` gained `distanceText`/`wedgeDeg` in `expected`; their old fields are unchanged.

## 4. Hysteresis — the arrow must not flicker

A bearing sitting on the F2 boundary would flip arrow ↔ look_around every tick (the same flicker
`contradictEnterTicks`/`contradictExitSec` stops for the RSSI bound, and the aperture Schmitt trigger stops for
RADAR-WALK-1).

- **Enter**: `arrowEnterTicks = 2` consecutive ticks with a usable bearing. The first good tick still says
  *Look around* — one tick is not evidence.
- **Exit**: only after `arrowExitSec = 5` s without a usable bearing; the last known bearing is held meanwhile and
  re-projected onto the current heading (REQ-4), so one bad tick does not blank the needle.
### The three refusals — normative, not illustrative **[RULED]**

"The arrow is held for 5 s" is where a port will accidentally hold a *junk* bearing. Each refusal below is a
requirement with the vector ids that pin it, so a port can check itself against the file instead of inferring the
rule from case names. A port that holds the angle in any of these three is **wrong even if its arrow looks
right** — and it will look right, because the held angle came from a real bearing a moment earlier.

**REQ-1 — a missing or bad compass goes to `look_around` immediately, with no hold.**
`headingDeg` not finite, or `headingAccuracyDeg` outside `0..45`, means the angle cannot be computed, so a held
angle would draw a needle for a direction the phone is no longer facing. The compass gate lives *inside* the
hover: `canHold` requires `headingOk`. Vectors: `heading_missing_no_arrow`, `compass_46_deg_not_usable`,
`compass_exactly_45_deg_usable` (inclusive boundary — 45 is usable, 46 is not), `r6_bad_compass_plot_is_look_around`,
and sequence `compass_degrading_mid_find` where tick 2 (compass 60°) must be `look_around` even though tick 1 was
`arrow`.

**REQ-2 — an RSSI-contradicted GPS (F1) goes to `look_around` immediately, with no hold.**
`plot.rssiOverride === true` means the GPS direction is the thing we stopped trusting (LOC-FAR + F1), so it is
junk rather than noise: no hold. Vector: `r6_rssi_override_plot_is_look_around`. This is the F1/F2 distinction in
one line — F1 says the *distance* is bounded by the radio, F2 says the *direction* is therefore unknown.

**REQ-3 — a list row never holds an arrow.**
`plot.kind === "list"` has no geometry at all: `look_around` when the row carries a distance
(`list_with_distance_look_around`, `r6_no_peer_fix_is_list`), `no_data` when the distance is unknown
(`list_without_distance_no_data`). A latched angle surviving onto a list row is the exact defect the vectors
caught in the first draft of this module.

The positive half is normative too: `hold_arrow_through_one_bad_tick` (2 s, still `arrow`),
`hold_boundary_exactly_5s_still_arrow` (5 s exactly, still `arrow`, `<=` not `<`) and
`hold_expires_after_5s_look_around` (6 s, `look_around`, angle dropped). Sequence
`boundary_flicker_does_not_flip_every_tick` requires **at most one** mode change over seven alternating ticks.

**REQ-4 — what is held is the ABSOLUTE bearing, re-projected onto the CURRENT heading.** **[RULED]**
`state.lastBearingDeg` stores `plot.bearingDeg` of the last usable tick. On a held tick the reported angle is
`arrowDeg = normalizeDegrees(state.lastBearingDeg − headingDeg)` with the heading of *this* tick — never the angle
that was drawn last tick. A user looking for a friend turns the phone during those five seconds, so a stored
screen angle keeps the old orientation and points the wrong way while the compass is perfectly good: every static
vector still passes, and the needle is wrong exactly when it is being used. `canHold` already requires `headingOk`,
so the current heading is always available when this rule applies. Vectors:
`hold_heading_turned_90_deg_from_last_known` (bearing 90, heading turned to 90 → `arrowDeg` 0, was 90) and
`hold_heading_turned_180_wraps_not_negative` (held 10, heading 180 → 190, never −170); sequence
`hold_follows_the_turned_heading` (arrow 90 → 0 → 270, then `look_around` once 5 s are up).

## 5. Worked states (all pinned in the vectors)

| input | mode | why |
|---|---|---|
| far + accurate + compass 10°, 1st tick | `look_around` | enter hysteresis (1 of 2) |
| far + accurate + compass 10°, 2nd tick | `arrow` | entered |
| compass exactly 45° | `arrow` | boundary is inclusive |
| compass 46° | `look_around` | F2 limit |
| compass unknown (`null`) | `arrow` | unknown counts as usable |
| heading `null` | `look_around` | no heading, no arrow |
| close by (`d ≤ u`) | `look_around` | bearing unknowable indoors (F2) |
| `rssiOverride` (RSSI contradicts GPS) | `look_around` | GPS direction is the thing we stopped trusting |
| list row, distance 25 m | `look_around` | no geometry at all |
| list row, distance unknown | `no_data` | nothing to say |
| arrow, then 2 s without a bearing | `arrow` (held) | hysteresis |
| arrow, then exactly 5 s without | `arrow` (held) | boundary inclusive |
| arrow, then 6 s without | `look_around` | hold expired, bearing dropped |
| arrow, bearing lost, phone turned 90° | `arrow`, angle shifts by 90° | the held bearing is re-projected onto the current heading (REQ-4) |

## 6. Vectors — `core/radar/traces/compass_vectors.json`

Generated by `core/radar/gen_compass.mjs` (`--check` in CI): **27 single-tick cases** (each isolating one input of
the gate, plus 5 that build their plot with `plotR6` so the join between the r6 rule and this screen is pinned)
and **4 sequences** (enter/exit, boundary flicker, compass degrading mid-find, hold follows the turned heading)
whose ticks each carry their input and thread `state`, so a port replays the whole sequence from the file alone.

Ports replay `cases` and `sequences`; `compass.test.mjs` also holds the invariants — arrow angle is the relative
bearing or the last known bearing seen from the current heading, `arrowDeg` exists exactly in arrow mode, `no_data` clears state, the flicker
sequence flips at most once, and a fresh `prevState` cannot jump to an arrow (which is what proves the hysteresis
is read and not decoration).

## 7. Port contract

1. Build the r6 plot as today (unchanged: `radar6_vectors.json` is untouched by this task).
2. Keep **one** `state` per selected friend (RAM only, dropped when the selection changes) and call
   `findCompassState` once per radar tick — not once per view redraw, or the enter counter runs faster than the
   data.
3. Render `arrow` with the arrow rotated by `arrowDeg` (clockwise from the top = the phone's facing direction),
   `label` and `precisionM` beside it; render `look_around` with the FIND-WARMTH warmer/colder; render `no_data`
   with the list's own copy.
4. Only one friend can be Find-ed at a time; selecting another resets `state` to `newCompassState()`.

## 8. Out of scope (deliberately)

No UI in this task. No wire change. No change to `radar6_vectors.json`, the F1 bound, the F2 rule or the warmth
bands — this module consumes them and pins only its own decision. No meeting pin, no new BLE behaviour.
