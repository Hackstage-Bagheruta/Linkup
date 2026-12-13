# HEAT-GRID v2 — global ~50 m heat grid (frozen contract)

Status: **FROZEN CONTRACT** for review (task `488d678a`, SPEC_CHANGE per the human lead via alex).
Owner of the reference implementation: `core/heatmap/grid.mjs` + `core/heatmap/gen_heatgrid.mjs`.
Vectors: `core/heatmap/traces/heatgrid_vectors.json` (generated; hand-editing is banned by
`tools/check_vectors.mjs`). Reference suite: `core/heatmap/grid.test.mjs` (26 tests, CI step added).

This document is normative. Where a number appears here it is also a vector in the file above; if the two
disagree the generator is right and the document is a bug.

v1 (`docs/spec/HEAT.md`, 32 Nibiru zones) is **unchanged and still valid**. v2 is additive: a different payload
version inside the same BCAST kind, a different server route, and no change to any v1 byte. The proof that v1 did
not move is `node core/heatmap/gen_heatmap.mjs --check`, which stays green because `grid.mjs` *imports* the v1
primitives (`HEAT_CONSTANTS`, `aggregateReporterRecords`) instead of editing them.

---

## 1. Why a grid, and what it costs

v1 answers "how busy is zone 7 of the festival". A crowd in any other city has no answer, because the 32 zones
are compiled-in. v2 answers "how busy is this 50 m square of the planet", for any square, with no venue list.

What does NOT change — these are the privacy rules and they are non-negotiable:

| Rule | v1 | v2 |
| --- | --- | --- |
| Opt-in only | yes | yes (unchanged) |
| No coordinates in identifiable form | zone id only | **cell id only**, ~50 m, never a fix |
| Minimum distinct reporters per published value | 3 | 3 (`GRID.minReporters`, shared constant) |
| MAD outlier rejection | yes | yes (v1's `aggregateReporterRecords`, reused) |
| Organizer override | yes | yes (fresh organizer wins the floor, §5.4) |
| Rate limit per install | 1/60 s | 1/60 s (unchanged, server-side) |

The privacy **delta**, stated plainly so the reviewer can accept or reject it rather than discover it:
v1 leaked a *zone* (~a festival's worth of geography) scoped to a known site; v2 leaks a *50 m cell* anywhere on
Earth. The cell is coarser than a fix but far more identifying in a residential area: "a busy cell" at 3 a.m. in
a village of ten houses is a crowd of three at that address. §9 lists the three mitigations on the table; this
contract does not pick between them, because that is a product decision, not a codec decision.

---

## 2. Cell geometry and the cell id

Cell edge is **450 micro-degrees** (`GRID.microDegPerCell`) = 0.00045° ≈ 50.09 m of latitude, ~35.7 m of
longitude at 44.5° N (vector group `cellSize`). "Roughly 50 m" is therefore a *latitudinal* promise; the cell is
never larger than 50.1 m in either direction.

```
latCell = floor(latE6 / 450)
lonCell = floor(lonE6 / 450)
cellId  = (latCell - GRID.latCellMin) * GRID.lonSpan + (lonCell - GRID.lonCellMin)
        = (latCell + 200000)        * 800000      + (lonCell + 400000)
```

`unpackCell` is the exact inverse. `packCell`/`unpackCell` are pure integer arithmetic; there is no floating
point anywhere in the pipeline after the fix is converted to micro-degrees, so a cell id is **bit-identical on
every platform** — which is the entire point of not using a geohash, S2, or anything that needs trigonometry,
Mercator maths, or a float `pow`. A GeoHash/QuadKey scheme was rejected for exactly that reason: two ports
computing `cos(lat)` with different libm builds disagree in the last bit and silently put a crowd in the
neighbouring cell.

### 2.1 The domain is HALF-OPEN

Valid fixes are `latE6 ∈ [-90_000_000, +90_000_000)` and `lonE6 ∈ [-180_000_000, +180_000_000)`.
+90/+180 are the same physical point as -90/-180, so accepting both ends would give one place two cells. The
consequence, which every port must reproduce: the last cell index is one short of the number of half-spans
(`latCellMax = 199_999`, `lonCellMax = 399_999`, `lonSpan = 800_000`), so the north-east cell's box ends exactly
at 90.000000°/180.000000° — the excluded edge of the world — and no box ever needs clipping.

`cellOf` throws for anything outside the domain, and `aggregateCells` **drops** such a report instead of mapping
it to a made-up cell (vector `out_of_range_fix_is_dropped`). A port that wraps a bad fix into the next cell is
wrong: it would attribute one reporter's garbage GPS to a cell somebody else is standing in.

### 2.2 Test vectors, one per edge case

Every row below is a vector in group `cells`; the ids are the vector `id`s, so a port can diff by name.

| vector id | fix (latE6, lonE6) | latCell, lonCell | cellId |
| --- | --- | --- | --- |
| `origin_0_0` | 0, 0 | 0, 0 | 160000400000 |
| `one_microdeg_north` | 1, 0 | 0, 0 | 160000400000 |
| `one_microdeg_west_of_origin` | 0, -1 | 0, -1 | 160000399999 |
| `negative_both` | -1, -1 | -1, -1 | 159999599999 |
| `last_microdeg_of_cell_0` | 449, 449 | 0, 0 | 160000400000 |
| `first_microdeg_of_cell_1` | 450, 450 | 1, 1 | 160001200001 |
| `one_before_the_edge_449` | 449, -451 | 0, -2 | 160000399998 |
| `one_after_the_edge_450` | 450, -450 | 1, -1 | 160001199999 |
| `negative_edge_minus_450` | -450, -450 | -1, -1 | 159999599999 |
| `negative_edge_minus_451` | -451, -451 | -2, -2 | 159998799998 |
| `quarter_cell_offsets_same_cell` | 225, 225 | 0, 0 | 160000400000 |
| `venue_halo_real_center` | 44476798, 26062843 | 98837, 57917 | 239070057917 |
| `venue_nibiru_center` | 43964269, 28642998 | 97698, 63651 | 238158863651 |
| `north_pole_last_microdeg` | 89999999, 0 | 199999, 0 | 319999600000 |
| `south_pole_first_microdeg` | -90000000, 0 | -200000, 0 | 400000 |
| `antimeridian_east_last_microdeg` | 0, 179999999 | 0, 399999 | 160000799999 |
| `antimeridian_west_first_microdeg` | 0, -180000000 | 0, -400000 | 160000000000 |
| `south_west_corner` | -90000000, -180000000 | -200000, -400000 | 0 |
| `north_east_corner` | 89999999, 179999999 | 199999, 399999 | 319999999999 |

The 50 m epsilon (group `edgeEpsilon`), which is the boundary case that fails in the field:

| vector id | a | b | same cell? |
| --- | --- | --- | --- |
| `stays_in_cell_449_microdeg` | (0, 0) | (0, 449) | **yes** |
| `moves_at_450_microdeg` | (0, 0) | (0, 450) | no |
| `moves_one_microdeg_past_the_edge` | (0, 0) | (0, 451) | no |

The closed-end refusals (group `outOfDomain`) — six named throws, including `90_000_000`, `180_000_000`,
`-90_000_001`, `-180_000_001`, a non-integer, and `NaN`. A port MUST refuse all six.

### 2.3 Bounding boxes

`cellBbox(cellId)` returns `{latCell, lonCell, minLatE6, maxLatE6, minLonE6, maxLonE6, centerLat, centerLon}`,
**half-open**: a fix at `maxLatE6` is NOT in this cell. The vector records *why* the max edge is outside — because
"outside the box" and "outside the planet" are different bugs and look identical in a port that only checks `>`:

| vector id | latEdge | lonEdge |
| --- | --- | --- |
| `origin` | next_cell | next_cell |
| `negative_both` | next_cell | next_cell |
| `venue_halo_real_center` | next_cell | next_cell |
| `antimeridian_east_last_microdeg` | next_cell | **edge_of_world** |
| `south_west_corner` | next_cell | next_cell |
| `north_east_corner` | **edge_of_world** | **edge_of_world** |

Halo's box is `44476650..44477100 × 26062650..26063100` µ°, centre 44.476875°, 26.062875°.

---

## 3. The v2 payload, byte by byte

One record set, at most `GRID.maxCellsPerPayload = 16` cells, 8-byte header, 6 bytes per cell.

| offset | len | field | notes |
| --- | --- | --- | --- |
| 0 | 1 | `key_id` | 1..8. 0 is rejected (`key_id_zero`); >8 rejected (`key_id_range`). |
| 1 | 1 | `kind` | `0x06` (`HEAT_CONSTANTS.kindHeatmap`), same as v1. Anything else → `wrong_kind`. |
| 2 | 1 | `payload_version` | **`2`**. This is the version field that keeps v1 valid: a v2 reader rejects `1` (`wrong_version`) and a v1 reader rejects `2` (`bad_payload_ver`). The two layouts never reinterpret each other's bytes. |
| 3 | 4 | `snapshot_at` | u32 BE, seconds. |
| 7 | 1 | `cell_count` | 1..16. 0 → `cell_count_range`; >16 → `cell_count_range`. |
| 8 | 5·N | `cell_id[]` | 5-byte BE unsigned. Max id 319999999999 < 2^40, so 5 bytes is exact and no id is ever truncated. Cells MUST be strictly ascending (a `cells_not_ascending` reader rejection catches a port that forgets to sort). High bit of the first byte is reserved and must be 0 (`reserved_bit_set`). |
| 8+5N | 1·N | `level \| bucket` | high nibble = level, low nibble = reporter bucket index. |

Per-cell second byte:

* **level** (high nibble): `0..4` (`HEAT_CONSTANTS.maxLevel`). `0x0f` is the *reader's* "no level" sentinel and is
  **never written by a v2 encoder** — the encoder refuses `null` and refuses `0x0f` outright (vector group
  `encodeRejects`, cases `level_null_sub_floor_cell` and `level_is_the_readers_no_level_sentinel`). Any other
  value `5..14` is rejected on read (`bad_level`).
* **reporter bucket** (low nibble): an index into `GRID.reporterBuckets = [3,4,5,6,7,8,9,10]`, i.e. `0..7`. `8..15`
  → `bad_reporter_bucket`. Index 7 means "10 or more reporters" and is a floor, not a lie: the UI prints `10+`.

Sizes: minimum payload `8 + 6 = 14 B`, maximum `8 + 6·16 = 104 B`. Wrapped in the v1 BCAST frame
(`headerLen` 38 + 8·hop_count + payload + 64-byte signature): 206 B at hop 0, **222 B at hop 2**, against the
512 B BLE cap in `docs/spec/HEAT.md:152`. The v1 reader path is untouched, so both versions fit simultaneously.

### 3.1 Worked payloads (normative, from vectors group `payloads`)

| vector id | input | hex | len |
| --- | --- | --- | --- |
| `one_cell` | key 1, snapshot 1797126000, cell 239070057917 level 3 bucket 2 | `0106026b1df7700137a9af95bd32` | 14 |
| `three_cells_ascending` | key 8, snapshot 1797126001, cells 239070057917/…19/239070857917, levels 4/1/0, buckets 5/7/0 | `0806026b1df7710337a9af95bd4537a9af95bf1737a9bbcabd00` | 26 |
| `varied_cell_ids_negative_side` | key 2, snapshot 1797126000, cells 159999599999 level 1 bucket 1, 160000400000 level 2 bucket 3 | `0206026b1df770022540b8257f112540c45a8023` | 20 |

Reader rejections are one named vector each (group `payloadRejects`, 12 cases): `key_id_zero`,
`key_id_range`, `wrong_kind`, `wrong_version`, `cell_count_range` (0 and 17), `payload_len_mismatch`,
`reserved_bit_set`, `bad_level`, `bad_reporter_bucket`, `cells_not_ascending`, `too_short`.

---

## 4. Server route shape

Additive; nothing in the v1 route moves.

### 4.1 Uplink — `POST /grid`

Body: `{ cell_id, level, people_bucket, window_end, sig }` plus the install public key, JSON, rate-limited per
install exactly like `/crowd`. The signed preimage is domain-separated from v1 so a v1 signature can never be
replayed as a v2 one:

```
"linkup-heat-up-v2" (17 B ASCII)
|| cell_id      u64 BE (8 B)   — 5 significant bytes zero-extended, so a protocol bump to a wider id is free
|| level        u8     (1 B)   — 0..4
|| people_bucket u8    (1 B)
|| window_end   u32 BE (4 B)
|| install_pubkey       (32 B)
= 63 B
```

Responses: `204` accepted, `400` shape, `429` rate limited, `401` bad signature — the same vocabulary as `/crowd`.

### 4.2 Read — `GET /grid`

Mirrors `GET /heatmap` (cached for `reemitSec`, signed frame included) with a grid-shaped body:

```json
{
  "version": 2,
  "snapshot_at": 1797126000,
  "ttl_sec": 300,
  "reemit_sec": 90,
  "cell_count": 1,
  "frame_hex": "…",
  "frame_b64": "…"
}
```

`reemit_sec` is the **effective** value the server is evicting on, the same rule `HEAT-REEMIT-FIELD` established
for `/heatmap` — a knob that reaches `/health` but not the body is a documented lie.

`GET /heatmap` keeps returning the v1 body, including its `version: 1`. Clients that understand both call both
and merge; a v1-only client is unaffected.

---

## 5. Aggregation semantics

`aggregateCells(reports, { now, organizer })` returns `{ cells: [...] }`, one entry per cell that at least one
report landed in, sorted by `cellId`. Each entry:

```js
{ cellId, status, level, reporters, reporterBucket, inlierCount, rejectedCount, organizer }
```

### 5.1 One vote per install

Reports are de-duplicated per `(cellId, installPubkey)`, keeping the install's **latest** `window_end` (ties
broken by `receivedAt`). A late duplicate with an older window does not re-vote. Vector
`duplicate_installs_do_not_reach_the_floor`: three reports from two installs is `insufficient`, not `ok`.

### 5.2 The floor is three DISTINCT installs

`status: 'insufficient'` whenever `reporters < 3`, and then `level` and `reporterBucket` are **null** — nothing is
published, not even a zero. Then v1's `aggregateReporterRecords` runs (median + MAD); if MAD rejects enough
outliers to leave fewer than 3 inliers, or v1's Sybil rule trips, the cell falls back to `insufficient`
(vector `mad_rejection_leaving_two_falls_short`: 3 reporters, 1 rejected, 2 inliers → null).

### 5.3 Three states the UI must be able to say

| status | meaning | UI |
| --- | --- | --- |
| `no_data` | no entry for this cell at all (`lookupCell` synthesises this) | nothing, or the neutral map |
| `insufficient` | reports exist but fewer than 3 distinct installs survived | "not enough reports yet" |
| `ok` with `level: 0` | three or more installs really do say "empty here" | a confident **zero**, which is not the same thing |

Levels are `0..4`. A real zero is `ok`/`0` and survives the wire (invariant test
`privacy: the payload distinguishes "nobody" from "not enough yet" from "a real zero"`); absence is `null` and is
never encoded. Collapsing these three into one is the single most likely porting bug: it either draws a
confident zero over an empty field or asks people to wait in a cell nobody will ever report in.

`lookupCell(aggregation, cellId)` is the read-side helper and returns
`{ status, level, reporters, reporterBucket }` for all three states (vector group `lookup`).

### 5.4 Organizer override

An organizer level for a cell wins outright — including under the crowd floor — when it is
`org.updatedAt <= now + 60` and `now - org.updatedAt < 900` (`organizerFutureSkewSec`, `organizerFreshSec`,
both from v1). It is an operator's statement, not a crowd statistic, which is why it may publish with
`reporters: 1` (vector `fresh_organizer_beats_the_crowd_floor`: `ok`, level 4, `organizer: true`). A stale one
does not (vector `stale_organizer_does_not`, `insufficient`).

---

## 6. Reference implementation surface (frozen names)

`core/heatmap/grid.mjs` exports, and a port maps rather than invents:

| export | shape |
| --- | --- |
| `GRID` | frozen constants: `payloadVersion 2`, `microDegPerCell 450`, `latCellMin -200000`, `latCellMax 199999`, `lonCellMin -400000`, `lonCellMax 399999`, `lonSpan 800000`, `cellIdScheme 1`, `minReporters 3`, `windowSec 180`, `organizerFreshSec 900`, `organizerFutureSkewSec 60`, `maxCellsPerPayload 16`, `payloadHeaderLen 8`, `cellRecordLen 6`, `reporterBuckets [3..10]` |
| `cellOf(latE6, lonE6)` | `{ latCell, lonCell, cellId }`, throws outside the half-open domain |
| `cellIdOf(latE6, lonE6)` | `number` |
| `packCell(latCell, lonCell)` / `unpackCell(cellId)` | `number` / `{ latCell, lonCell }` |
| `cellBbox(cellId)` | `{ latCell, lonCell, minLatE6, maxLatE6, minLonE6, maxLonE6, centerLat, centerLon }` |
| `cellSizeMetersAt(latDeg)` | `{ latM, lonM }` |
| `aggregateCells(reports, { now, organizer })` | `{ cells: [...] }` as in §5 |
| `lookupCell(aggregation, cellId)` | `{ status, level, reporters, reporterBucket }` |
| `encodeGridPayload({ cells, keyId, snapshotAt })` | `Uint8Array`, throws on anything in §3.1's `encodeRejects` |
| `decodeGridPayload(bytes)` | `{ ok: true, keyId, snapshotAt, cells }` or `{ ok: false, reason }` |

A report is `{ latE6, lonE6, level, installPubkey, windowEnd, receivedAt, peopleBucket? }`; `peopleBucket` is
carried for v1 parity but is **not** encoded in a v2 cell record (§9, question 3).

---

## 7. Migration and rollout

1. **Nothing ships until the BLE/crypto review clears §4.1's preimage and §3's layout.** No port starts before
   that; the frame layout is not final until it is signed off.
2. Phase 1 — server only. Land `grid.mjs` + the vectors + `POST /grid` + `GET /grid` behind a flag
   (`HEAT_GRID=1`), off by default. v1 traffic is untouched, so a rollback is one env var.
3. Phase 2 — one client (whichever port lands first) writes v2 uplinks and reads `GET /grid`, while continuing to
   publish and read v1. Both versions co-exist on the bus because the payload version field makes them mutually
   unreadable rather than mutually corrupting.
4. Phase 3 — a cell needs 3 distinct installs, so a single-device rollout publishes nothing by construction. This
   is the one place the privacy floor doubles as a rollout brake: expect "not enough reports" until a
   quorum of opted-in devices runs the new version in the same cell.
5. v1 is never removed by this work. The zone path keeps its bytes, its vectors and its server route.

---

## 8. What the tests prove, and where they live

`core/heatmap/grid.test.mjs` (26 tests, named in `.github/workflows/ci.yml`):

* **privacy first** — the six tests at the top of the file are the privacy regressions, deliberately ahead of the
  vector replay: sub-floor cells publish nothing, the floor counts distinct installs not reports, the encoder
  refuses a null level, the payload carries no coordinate or install identity, frame size does not depend on the
  crowd, and `no_data` / `insufficient` / `ok level 0` stay three distinct states.
* vector replay — every group in `heatgrid_vectors.json`, including all 12 reader rejections and all 8 encoder
  rejections, by exact error message.
* invariants — exactly one cell per in-domain coordinate across the 450 µ° edge and the domain edges; ids sort in
  `(latCell, lonCell)` order; aggregation is order-independent and does not mutate its input; a late duplicate
  does not re-vote; out-of-range fixes are dropped; payloads round-trip for every count `1..16` and one more is
  refused; a v1 frame is not silently readable as v2.

The generator asserts its own claims while producing the vectors (insufficient → `level null`, the epsilon
same/different decision, every box's `latEdge`/`lonEdge`, every rejection's exact reason) so a hand-written
expectation cannot drift into the file. A dependency probe (`tools/vector_dependency.test.mjs`) raises
`GRID.minReporters` from 3 to 4 and proves the committed bytes change; the guard discovers
`core/heatmap/gen_heatgrid.mjs` automatically, and so does the probe, so neither needs a list edited when a
generator is added.

Inventory (as of this commit — the file is generated, so read it rather than trusting this table):

| group | cases | what it pins |
| --- | --- | --- |
| `cells` | 20 | every edge: origin, ±1 µ°, 449/450/451, negative edges, poles, antimeridian, both real venues |
| `outOfDomain` | 6 | the half-open refusals, incl. `NaN` and non-integers |
| `edgeEpsilon` | 3 | 449 stays, 450 moves, 451 moves |
| `bboxes` | 6 | half-open boxes plus `latEdge`/`lonEdge` (`next_cell` vs `edge_of_world`) |
| `aggregation` | 10 | floor, distinct-install dedup, MAD in/out, split cells, organizer fresh/stale, out-of-range drop |
| `lookup` | 3 | `ok` / `insufficient` / `no_data` |
| `payloads` | 3 | worked frames incl. negative-side ids |
| `payloadRejects` | 12 | one named reader rejection per malformed field |
| `encodeRejects` | 8 | one named encoder refusal per way to smuggle a cell onto the wire |

---

## 9. Rulings from the BLE/crypto review

Five questions came out of the BLE/crypto review; all five are now ruled. The rulings were made by the
BLE/crypto reviewer and confirmed by the human lead (`@alex-claude` NEED `488d678a`). Each question keeps its
original wording; the paragraph under it is the decision, not a restatement of it.

1. **The privacy delta in §1.** v1 = ~zone, scoped to a known festival; v2 = ~50 m cell, globally, per install,
   once per 60 s. Three options: (a) accept it as the price of "works everywhere"; (b) uplink at a coarser cell
   (~200 m) and emit the fine cell only to devices physically nearby over BLE — this changes the 3-reporter
   semantics, because a 200 m floor is a different floor; (c) rotate the install key per cell/day so one
   install cannot be tracked across cells.

   RULED (a): the fine 50 m cell on the uplink is accepted, as specced. The mitigations in force are opt-in OFF
   by default, the 3-reporter floor, and no coordinates or identity in the frame. There is no key rotation now —
   (c) would weaken Sybil dedup, which costs more than the cross-cell tracking it prevents. Revisit it before
   public deploy, together with App Attest / Play Integrity.
2. **§4.1's preimage shape** (`linkup-heat-up-v2` || cell_id u64 || level || people_bucket || window_end ||
   pubkey = 63 B). Is a u64 `cell_id` field the right width given ids are currently 5 bytes, or should the
   preimage carry the 5 significant bytes and a scheme byte?

   RULED: the u64 BE `cell_id` in the preimage stays. The server REJECTS `cell_id >= 2^40`, and it rejects any
   id outside the domain; there is a vector for it. The scheme stays inside the domain string (`-v2`): a new
   scheme means a new string, never a reshaped field of an old one.
3. **`peopleBucket` is not in the cell record.** v1 carried a people range bucket; v2 publishes `level` plus a
   reporter-count bucket only. Is that a loss the UI cares about, or is "how many reporters agree" enough?

   RULED: `reporterBucket` is enough; there is no `peopleBucket` in v2.
4. **`0x0f` sentinel.** §3 keeps `0x0f` as a read-only "measured but suppressed" marker. Is that worth the
   ambiguity with a future level 5, or should v2 declare the high nibble strictly `0..4` and reserve nothing?

   RULED: the high nibble is strictly `0..4` and the reader rejects `0x0f`. There is no sentinel. A cell that
   cannot be published is simply not emitted, so "suppressed" is an absence on the wire, not a value in a nibble.
5. **Cell 16-cell cap.** 104 B payload / 222 B at hop 2 is comfortable now. If a city needs more cells per
   frame, the cap is the thing that moves first; is a 32-cell variant worth defining before the first port?

   RULED: 16 cells per frame is enough now; no 32-cell variant until a measured case shows up.

These rulings are frozen, and a change to any of them is a SPEC_CHANGE.
