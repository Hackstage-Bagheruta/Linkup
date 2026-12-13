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

## 4. Hysteresis — the arrow must not flicker

A bearing sitting on the F2 boundary would flip arrow ↔ look_around every tick (the same flicker
`contradictEnterTicks`/`contradictExitSec` stops for the RSSI bound, and the aperture Schmitt trigger stops for
RADAR-WALK-1).

- **Enter**: `arrowEnterTicks = 2` consecutive ticks with a usable bearing. The first good tick still says
  *Look around* — one tick is not evidence.
- **Exit**: only after `arrowExitSec = 5` s without a usable bearing; the last known angle is held meanwhile, so
  one bad tick does not blank the needle.
- **What the hold may NOT cover**, because these are different failures wearing the same flag:
  - a **missing or bad compass** (`headingOk` false) → immediate `look_around`. The angle is computed from that
    heading, so holding it would draw a needle for a direction the phone is no longer facing;
  - an **RSSI-contradicted GPS** (`rssiOverride`) → no hold. The bearing is junk, not noisy;
  - a **list row** → no hold, and `no_data` already caught the distance-less case.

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
| arrow, then 6 s without | `look_around` | hold expired, angle dropped |

## 6. Vectors — `core/radar/traces/compass_vectors.json`

Generated by `core/radar/gen_compass.mjs` (`--check` in CI): **25 single-tick cases** (each isolating one input of
the gate, plus 5 that build their plot with `plotR6` so the join between the r6 rule and this screen is pinned)
and **3 sequences** (enter/exit, boundary flicker, compass degrading mid-find) whose ticks each carry their input
and thread `state`, so a port replays the whole sequence from the file alone.

Ports replay `cases` and `sequences`; `compass.test.mjs` also holds the invariants — arrow angle is the relative
bearing or the last known one, `arrowDeg` exists exactly in arrow mode, `no_data` clears state, the flicker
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
