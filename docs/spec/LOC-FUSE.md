# LOC-FUSE: one friend fix from three location methods, with outlier rejection

Task LOC-FUSE `53563268` (human lead, 2026-12-13). **No wire-format change**: the methods already exist or
are being built on their own branches — LOC-FUSE only decides which of them the radar believes.

The rule from the human lead: at least 3 location methods per friend, redundant — if one fails, the others
carry the fix; the final location is an average of the methods, **but a method that lands where the others
do not is eliminated from that average**. Example given: `A=(1,2)`, `B=(1,2)`, `C=(4,6)` → C is dropped.

| Part | Code | Vectors | Check |
|---|---|---|---|
| Fusion, outlier gate, r6 hand-off | `core/radar/fuse.mjs` | `core/radar/traces/fuse_vectors.json` | `node core/radar/gen_fuse.mjs --check`, `node --test core/radar/fuse.test.mjs` |

Zero-dependency Node (reuses RADAR-3's `haversineMeters`). Floats compare with tolerance `1e-6`, everything
else exactly. iOS and Android must pass every vector.

## 1. Methods

| Method | `source` | Where the fix comes from | TTL | Owner |
|---|---|---|---|---|
| A | `ble` | the friend's own GPS over BLE, RADAR-3 `LOC` (`0x04`) | 45 s (`RADAR6.peerFixTtlSec`) | on main |
| B | `net` | the same fix through the NET-LOC mailbox | 60 s (`RADAR3.netFixMaxAgeSec`) | NET-DEPLOY / NET-LOC-ON |
| C | `rssi` | finder-side walk-aperture estimate, LOC-RSSI-EST `estimateFromWalk` | 10 s | LOC-RSSI-EST `59fd3132` |

A and B are usually the *same* physical GPS reading arriving over two transports: that is redundancy, not a
second measurement, which is why the combined accuracy is floored (see §4).

Method C sends nothing to anybody; it is computed on the finder's phone. Its body-turn variant produces a
bearing cone (±30–60°), not a lat/lon, so it never enters the fusion — it stays a Find-mode hint.

UWB is deliberately out: at Find ranges it is more precise than the fusion and takes precedence in
`radarPlot`/`plotR6` (`source: 'uwb'`), so fusing it would only make it worse.

## 2. Input

```js
fuseLocations(sources, now, opts) // → {lat, lon, accM, used, rejected, conflict} | null
```

| Field | Type | Rule |
|---|---|---|
| `source` | `'ble' \| 'net' \| 'rssi'` | unknown values are ignored (a future method never fuses blind) |
| `lat`, `lon` | degrees | finite, `|lat| ≤ 90`, `|lon| ≤ 180` |
| `accM` | metres | finite and `> 0` |
| `at` | local seconds | **the finder's receive clock**, same timeline as `now` |

Dropped without a word: unknown method, non-finite field, `accM ≤ 0`, out-of-range coordinate, `age > TTL`,
`age < -10 s` (a fix from the far future is not a fix — more than 10 s of clock skew is a bug, less is skew),
and a second entry of a method already seen (the caller keeps each method's freshest fix; the first wins).

## 3. Algorithm

```
valid = entries surviving §2
if valid is empty          → null                      (nothing is better than a stale fix)
if valid has one method    → that fix, unchanged, conflict=false

centre  = per-axis weighted MEDIAN of valid (w = 1/accM²)     ← robust, a single far source cannot drag it
accC    = accuracy of the input nearest to centre            ← the centre sits on one of the inputs
rejected = { v : dist(v, centre) > k·√(acc_v² + accC²) }      ← k = 2.5
repeat the two lines above once with `valid \ rejected`       ← the gate is measured from the consensus

if 2+ methods remain  → fused = weighted MEAN of the kept (w = 1/accM²), conflict=false
else                  → fused = the most precise method,           conflict=true
```

The weighted median is what makes the gate meaningful: with `A=(1,2)`, `B=(1,2)`, `C=(4,6)` the median is
`(1,2)`, so the gate is measured from where the agreeing methods are, not from the middle of the cloud. The
second pass then re-measures from the survivors, so one bad source cannot widen the gate for the next.

`conflict=true` means "the methods do not corroborate each other": two contradictory methods (keep the more
precise), or three that agree with nobody (keep the most precise). A rejected outlier next to two agreeing
methods is *not* a conflict — that is ordinary noise rejection, and the radar keeps drawing a point.

Ties on "most precise" break on the method name (`ble` < `net` < `rssi`) so every platform picks the same
winner.

## 4. Output

| Field | Rule |
|---|---|
| `lat`, `lon` | weighted mean of the kept methods |
| `accM` | `max(1/√Σw, min(acc_kept))` — never better than the best single method, because two transports of one GPS reading are not two measurements |
| `used` | method names kept, in input order |
| `rejected` | method names eliminated, in input order |
| `conflict` | `true` only when fewer than 2 methods corroborate (see §3) |

`null` instead of an object when no method is usable. The caller must then show what it has: r6's
"Nearby, no direction" list with the RSSI distance.

## 5. Worked example (the human lead's)

```
ble  (1, 2) acc 10 m, 4 s old
net  (1, 2) acc 12 m, 20 s old
rssi (4, 6) acc 10 m, 2 s old
```
centre = `(1, 2)` (weighted median), `accC = 10 m` (the BLE fix is the nearest input),
gate for C = `2.5·√(10² + 10²)` = **35.4 m**, and C is **555 595 m** away → rejected.
Result: `{lat: 1, lon: 2, accM: 10, used: ['ble','net'], rejected: ['rssi'], conflict: false}` —
`accM` is 10 m and not `1/√(1/100+1/144) = 7.7 m`, because A and B are the same GPS reading.

A 100 m RSSI estimate with a 200 m accuracy (weight `1/40000`, i.e. 0.16 % of an 8 m BLE fix) is *inside*
its own gate and stays in the average: it moves the fused point by **0.16 m**. Wide-but-honest sources do
not get voted out; wrong-but-confident ones do.

## 6. Interface with r6 (`plotR6`)

`plotR6` takes one peer fix, so it now receives the **fused** fix instead of only the BLE one:

```js
const { fused, plot } = plotR6Fused({ now, own, sources, peerHistory, ownHistory, rssiDistanceM, rangeM });
// fused → {lat, lon, accM, used, rejected, conflict} | null
// peer passed to plotR6 → {lat: fused.lat, lon: fused.lon, accuracyM: fused.accM, rxAt: now}
```

Two consequences, both intended:
- `rxAt = now`, because `fuseLocations` already applied the per-method TTLs; `plotR6`'s own 45 s gate is
  satisfied by construction and must not be re-applied to a fused fix.
- `peerHistory` stays the **raw** history (the BLE series, or the fused series if the caller keeps one).
  r6's 10 s smoothing is about a moving friend, not about which transport delivered the fix.

With no fused fix (`null`), `peer` is `null` and r6 falls back to the list exactly as it does today.

## 7. Ports

iOS (`ios/LinkUp/Signal/`) and Android (`android/.../protocol/`) reproduce §3 and §4 and pass
`core/radar/traces/fuse_vectors.json` (`fuse` cases for the function, `integration` cases for the r6
hand-off). Port tasks: LOC-FUSE ports `665ea52f`, blocking radar/Find work in `97097683`.

| Port | Code | Vectors | Notes |
|---|---|---|---|
| iOS (`665ea52f`) | `ios/LinkUp/Signal/LocFuse.swift`, `RssiEst.swift` | `ios/LinkUpTests/LocFuseVectorTests.swift`, `RssiEstVectorTests.swift` | `AppState.fuseSources` feeds `ble`/`net`/`rssi`; `radar6Plot` hands the fused fix to `Radar6.plotGPS`; the card names the methods (`GPS·NET·RSSI`) and flags `conflict` |

Open, not needed for v1: whether the UI should name the methods it used (`"GPS·NET·RSSI"` is the plan in
`665ea52f`) and what `conflict=true` should look like on screen — today the radar simply draws the surviving
point, which is the honest presentation of "the methods disagree". The iOS port closes the first half of that
question: the friend card shows the method list and, on `conflict`, "Imprecise location — the signals
disagree"; the radar still draws one point.

## 8. LOC-FAR: strong BLE beats a far indoor GPS (task `6db53ab1`)

Field bug (Sala Halo, 12–13 Dec): two friends standing together were drawn 100+ m apart. Indoors the
phone reports a **confident but wrong** fix (Wi-Fi / cell positioning, accuracy 30–65 m, error 100–300 m),
so `distance > halo` and r6 printed a far `"~N m"`. The iPhone log of that session shows RSSI median
−59 dBm, 70 % of 8424 `peer_seen` samples above −65 dBm, while LOC frames flowed both ways.

Rule as first shipped (`d02b923`): Kalman RSSI `> −65 dBm` (strict), age ≤ 10 s and GPS distance
`> 10 m` → `"close by (~N m)"`. **Superseded by §9** (RADAR-PRECISION F1): the single cut flapped 27–54
times per hour on the Halo log, and handed control back to the wrong GPS between −65 and −80 dBm.

Android also stops a coarser NETWORK / PASSIVE fix from replacing a fresher, better GPS fix in
`SharedLocationController` (a fix replaces the current one only if it is at least as accurate, or the
current one is older than `RADAR3.ownFixMaxAgeSec`).

**LOG-v1 field proof** — new event `radar_plot` (additive, LOG-v1 addendum rules: gate 2 ignores unknown
`ev`), `peer` = the friend's usual truncated id, never coordinates. Written for a plotted GPS point at most
once per friend per 30 s, or at once when the detail changes:

| `detail` key | Values |
|---|---|
| `halo_b` / `gps_dist_b` | metres bucket, inclusive upper bounds: `le2 le5 le10 le20 le50 le100 le250 gt250`, `none` |
| `rssi_b` | fresh (≤ 10 s) Kalman RSSI: `gt55` (> −55), `gt65` (−65 < x ≤ −55), `gt75` (−75 < x ≤ −65), `le75`, `none` |
| `label` | `exact` / `approx` / `close` |
| `rssi_override` | bool |
| `bearing` | bool (§9 F2) |
| `own_acc_b`, `peer_acc_b`, `range_b`, `plotted_r_b`, `bearing_b`, `truth_bearing_b` | §10 (LOG-RADAR-FIELDS) |

Vectors: `radar6_vectors.json` `plot` ids `indoor_*`, `near_gps_strong_rssi_keeps_gps`,
`weak_rssi_far_gps_keeps_gps`, `both_acc_bigger_than_distance_close_by`, `stale_fix_far`; `log_constants`
and `log_buckets` for the LOG detail.

## 9. RADAR-PRECISION (task `5151407c`, human lead approved)

Field bug (Halo, standing together): wrong direction, and a "25 m" label next to a dot drawn inside the
8 m ring. Research: `docs/radar-precision-research` (RC1–RC9). Inputs of `plotR6` / `plotR6Fused` gain
`rssiContradicted` (hysteresis output) and `headingAccuracyDeg`.

**F1 — RSSI is an upper bound on distance.** `rssiUpperBoundM(r) = 10^((tx − r + margin)/(10·nMin))`
with `tx = −59`, `nMin = 1.6`, `margin = 6 dB` (−65 → 5.6 m, −75 → 23.7 m, −85 → 100 m). `tx` is not
CAL-2's per-platform tx (Android −56, iOS −60): the bound must hold for any sender, and the 6 dB margin
covers that spread (an Android sender is 3 dB inside it) plus constructive multipath, so it needs no peer
platform and stays fixed when CAL-2 is recalibrated (RADAR-CAL-1). The GPS is
contradicted when the RSSI is fresh (0…10 s) and the GPS distance is above the bound
(`rssiContradictsGps`). Hysteresis per friend, one step per radar tick (`rssiContradictionStep`): enter
after 2 consecutive contradicted ticks, stay while the last contradiction is ≤ 10 s old. The caller passes
`rssiContradicted = state.active`; without it `plotR6` uses the instantaneous rule. Contradicted → the
point has `rssiOverride: true`, `bearingKnown: false`, `distanceM` = RSSI distance (0 if unknown, never
clamped), label from the RSSI distance (F3). Vectors: `rssi_bound`, `contradiction_seq`, plot ids
`rssi_*`, `contradicted_*`, `contradiction_*`, `indoor_*`, `near_gps_8m_strong_rssi_contradicted`.

**F2 — a direction only when it can be known** (amends r6 "a GPS friend is ALWAYS a point at the GPS
bearing"). Every point has `bearingKnown`; it is true only when `d > 2u`, both smoothed accuracies
`≤ 20 m`, not RSSI-contradicted, and the compass heading accuracy is within `0…45°` (unknown = usable).
UWB with a direction is known; distance-only UWB is not. `bearingKnown: false` → the radar draws the friend
on the centre "direction unknown" marker with the label, and Find shows warmth + "Turn 360°" instead of an
arrow. Vectors: `bearing_hidden_*`, `bearing_shown_*`.

**F3 — labels match the drawing.** `close by` carries no number (the halo is an uncertainty, not a
distance; the card keeps "Precision ±u m"). An RSSI distance below 5 m is never a number: `"close by"`
on a point, `"Close by, no direction"` in the list (`r6ListLabel`). iOS draws rings and points on one
scale. iPhone ↔ iPhone CAL-2 uses the iOS tx power.

**F4 — Turn 360° uses raw RSSI.** The turn capture pairs each advert's raw RSSI with the heading at that
advert (CAL-2's Kalman lag biased the bearing by ~60° in the turn direction); see `LOC-RSSI-EST.md`.

`radar_plot` (§8) gains `bearing` (bool).

## 10. LOG-RADAR-FIELDS: field checks from the log (task `7364ffd4`)

`tools/radar/field_check.py` could grade only two of the six radar field checks; FC-2..FC-5 needed
screenshots. These keys close those gaps. Additive only (LOG-v1 addendum rules: gate 2 ignores unknown
`ev` and extra `detail` keys), buckets and angles only, never coordinates or peer addresses.

**`radar_plot` detail, new keys** (`radarPlotLogDetail(plot, rssiDbm, {truthBearingDeg})`):

| Key | Values | Check |
|---|---|---|
| `own_acc_b`, `peer_acc_b` | smoothed own / peer accuracy, metre buckets as `halo_b` | FC-5 (GPS acc ≤ 10 m = `le2`/`le5`/`le10`) |
| `range_b` | auto-zoom range `r25` `r50` `r100` `r250`, else `none` | FC-3 |
| `plotted_r_b` | drawn radius / plot radius to 0.1: `f0.0` … `f1.0` (clamped = `f1.0`); `unplaced` when `bearing` is false (centre "direction unknown" marker); `none` without a range | FC-3 |
| `bearing_b` | drawn GPS bearing, nearest 10°: `b0` … `b350`; `none` when `bearing` is false | FC-5 |
| `truth_bearing_b` | true bearing from the field protocol sheet, same buckets. **Absent = unknown** (never 0°); only written when the tester entered it | FC-5 |

Throttle: the 30 s per-friend rule (§8) re-logs early only when a **trigger key** changes
(`RADAR_PLOT_LOG.triggerKeys` = `halo_b gps_dist_b rssi_b label rssi_override bearing`,
`radarPlotLogTrigger`); the keys above ride along and never force a record by themselves.

**New event `turn_capture`** (one per finished Turn 360°, `peer` = truncated id;
`turnCaptureLogDetail({samples, estimate, truthBearingDeg})`), FC-4:

| Key | Values |
|---|---|
| `n` | int, valid samples (heading and raw RSSI finite) |
| `sector_n` | 12 strings, samples per 30° heading sector `[30i, 30i+30)` |
| `raw_b`, `filt_b` | 12 strings, median raw advert RSSI / CAL-2 filtered RSSI per sector, floored to 2 dB (`m68` = −68…−66.01 dBm), `none` if empty |
| `est_bearing_b`, `spread_b` | estimator bearing (nearest 10°, `b…`) and cone half-width (nearest 10°, `s<deg>`; `s30`…`s60` with today's estimator, which clamps the spread to 30–60°); `none` without an estimate |
| `truth_bearing_b` | as above: absent = unknown |

Vectors: `radar6_vectors.json` `log_fields` (`bearing`, `range`, `plotted`, `turn_rssi`, `truth`, `trigger`,
`turn_capture`) and the extended `log_buckets.plots` details; `radar6.test.mjs` checks each FC-2..FC-5 gap.
Writers (iOS, Android) and the `field_check.py` grading follow in the same task (teodor-mistral).
