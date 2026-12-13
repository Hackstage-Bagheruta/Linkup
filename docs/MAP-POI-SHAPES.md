# MAP-POI-SHAPES — the invented 3D POI layer, its shape/depth rules and its ASSUMED list (`POI-1`, `1c868f8c`)

**Nothing in this layer is surveyed.** All 20 shapes are invented. They exist so the map renders named
areas as coloured 3D extrusions instead of nothing, and so that a real fix can replace them coherently.
Every one of them is flagged `assumed: true` in the fixture itself.

## 0. The hard rule this was built under

Effective for task `1c868f8c`, from the human lead via alex-claude:

> **No festival map / poster / site asset of any kind.** No tracing over the official NIBIRU or Beach Please!
> map, no copied coordinates, no copied images, no copied text from either venue or from their
> site/socials. Do not download or embed their artwork, and do not reverse-engineer a position from a
> published plan. What you MAY use: this repo's own data (`fixtures/map/venues.json` — venue bbox and the
> `beach_please`-inside-Nibiru relation) — plus **generic, clearly invented shapes** for the named areas.

What that means concretely, and what this branch did:

| question | answer |
|---|---|
| External assets used | **0.** No file, image, page, post, PDF or coordinate from NIBIRU / Beach Please! was fetched, copied, traced or cited. |
| Coordinates from their map or site | none; positions come from a seeded invented arrangement inside our own frames |
| Text from their site | none; the only names used are ours (`fixtures/widget-seed.json` for the two stage names) plus generic words ("Food Court", "Main Bar", "First Aid") |
| Our own data used as the frame | `fixtures/map/venues.json` (venue bbox, `beach_please` relation) and the already-shipped venue area polygon in `fixtures/map/nibiru.geojson#osm-way-1366545872` |
| Enforced by a test | `test_t7_provenance_flags_are_computed_not_authored` fails if any generated feature contains a URL, and `test_t8c` fails if the venue's own zone branding appears anywhere in the layer |

`fixtures/map/venues.json`'s `beach_please` entry is honoured as the nested venue: it shares
`nibiru.geojson`, so a small cluster (`food-market-beach`, `wc-beach`) sits inside its bbox.

## 1. What ships

| file | role |
|---|---|
| `tools/map/poi_plan.json` | **the authored data**: which POIs exist, their kind/name/height, and their anchor in metres east/north of a frame origin. This is the file to edit. |
| `tools/map/build_poi_shapes.py` | deterministic generator + validator (G1–G7 below). `--write`, `--check`, `--table`, `--json`, `--center-override`. |
| `tools/map/corrections.geojson` | the generated correction features `build_map.py` merges (plus the hand-maintained `replace`/`delete` housekeeping ops, untouched) |
| `fixtures/map/nibiru.geojson` | rebuilt exactly as before (`python3 tools/map/build_map.py`), 141 features, 64,387 B ≤ 300 KB |
| `tools/map/test_poi_shapes.py` | 17 tests pinning the geometry, determinism, provenance and the app invariants |
| `docs/MAP-POI-SHAPES.md` | this document |

The shapes are **data, not drawing**: no rectangle is authored in the fixture by hand, and nothing is
hard-coded in an app. Change `poi_plan.json` (or its `seed`) and the whole layer regenerates.

## 2. Shape and depth rules

Numbers below are the rules; §3 lists which of them are invented.

**Frames.** A frame is a local east/north projection at a repo origin:
`venue_area` = vertex-mean of the drawn venue area polygon (712 × 584 m); `beach_please` = `center` of the
`beach_please` entry in `venues.json`. Anchors are metres from that origin, so the layer can be moved by
one offset (§5).

**Footprints.** `kind` decides geometry, per the frozen MAP-v1 contract:

| kind | geometry | why |
|---|---|---|
| `stage`, `tent`, `bar`, `food`, `area`, `camping` | Polygon (required) | extruded fills |
| `wc`, `medical`, `info`, `charging` | Polygon (also allowed as Point) | small extruded blocks read better than points at 3D pitch |
| `exit`, `water` | Point (**contract: Point only**) | see §6 — proposed change, not applied |
| `path`, `fence` | LineString | from OSM, unchanged |

**Extrusion height** = `properties.height_m`, the MapLibre `fill-extrusion-height` key both clients already
read. Colour is not stored: both clients colour by `kind` from their locked palette
(`MapPalette.STAGE_HEX` … on Android, `FestivalMapPalette` / `kind.hexColor` on iOS), so a shape's colour is
decided by its `kind` and nothing here can fight the palette. Opacity 0.88, base 0, pitch 55° are the apps' defaults.

**Height bands** (`poi_plan.json.height_rules`). `default_m` is the MAP-v1 default from our own contract;
the band around it is invented:

| kind | default | band enforced | used here |
|---|---:|---|---:|
| stage | 8.0 | 6.0 – 12.0 | 8.0 |
| tent | 4.0 | 3.0 – 6.0 | 4.0 |
| bar, food | 3.0 | 2.5 – 4.5 | 3.0 |
| wc, medical, info, charging | 2.5 | 2.0 – 3.5 | 2.5 |
| area | 0.0 | 0.0 – 6.0 | Backstage 4.0 (the only overridden height) |
| exit, water, entrance | 0.0 | 0.0 | 0.0 (flat markers) |

**Generator rules** (`build_poi_shapes.py` refuses to write on any violation):

| rule | check |
|---|---|
| G1 | every shape inside its frame (corners + edge samples + centre) and inside the venue bbox |
| G2 | no two extruded footprints closer than `MIN_GAP_M` = 10 m in the same frame |
| G3 | `height_m` inside the documented band for its kind |
| G4 | ids unique; `stage` values come from `fixtures/widget-seed.json`; both stages covered |
| G5 | MAP-v1 geometry type per kind (Point kinds refuse a size) |
| G6 | deterministic: same plan + seed ⇒ byte-identical file (`--check`) |
| G7 | every shape keeps `min_frame_margin_m` (30 m) inside the frame, and the committed layout keeps an extra `reanchor_budget_m` (15 m) so a measured correction cannot push it out |

**Seeded layout.** Anchors are a hand-authored table (data) plus a deterministic jitter of ≤ 4 m per axis
derived from `sha256("<seed>:<id>")`, so the arrangement is not a visible grid and the seed genuinely
participates. Committed `seed` = `20261213`, `plan_version` = 1.

## 3. The ASSUMED list — every shape, in one table

All 20 shapes are ASSUMED. `ASSUMED fields` is computed by the generator, never authored: `position`,
`size` (footprints only) and `name` always; `height` only when it differs from the MAP-V1 default.
`confidence` is `low` for all of them.

| # | id | kind | name | height_m | footprint | centre (lat, lon) | ASSUMED fields | confidence |
|---|---|---|---|---:|---|---|---|---|
| 1 | `area-backstage` | area | Backstage | 4.0 | 55 x 35 m | 43.964557, 28.643524 | `position,size,name,height` | low |
| 2 | `bar-garden` | bar | Garden Bar | 3.0 | 35 x 25 m | 43.963788, 28.641754 | `position,size,name` | low |
| 3 | `bar-main` | bar | Main Bar | 3.0 | 40 x 25 m | 43.964166, 28.641768 | `position,size,name` | low |
| 4 | `charging-hub` | charging | Charging Hub | 2.5 | 6 x 3 m | 43.963839, 28.642249 | `position,size,name` | low |
| 5 | `exit-north` | exit | Exit North | 0.0 | point | 43.965595, 28.643483 | `position,name` | low |
| 6 | `exit-south` | exit | Exit South | 0.0 | point | 43.963272, 28.643137 | `position,name` | low |
| 7 | `food-court` | food | Food Court | 3.0 | 50 x 30 m | 43.964169, 28.644970 | `position,size,name` | low |
| 8 | `food-market` | food | Food Market | 3.0 | 40 x 25 m | 43.964182, 28.644279 | `position,size,name` | low |
| 9 | `food-market-beach` | food | Food Market (beach_please frame) | 3.0 | 30 x 20 m | 43.961547, 28.647043 | `position,size,name` | low |
| 10 | `info-desk` | info | Info Desk | 2.5 | 9 x 6 m | 43.963604, 28.643266 | `position,size,name` | low |
| 11 | `medical-first-aid` | medical | First Aid | 2.5 | 12 x 6 m | 43.963374, 28.642698 | `position,size,name` | low |
| 12 | `stage-garden` | stage | Garden Stage | 8.0 | 30 x 20 m | 43.964911, 28.645648 | `position,size,name` | low |
| 13 | `stage-main` | stage | Main Stage | 8.0 | 60 x 40 m | 43.964114, 28.643361 | `position,size,name` | low |
| 14 | `tent-hospitality` | tent | Hospitality Tent | 4.0 | 30 x 20 m | 43.964516, 28.645357 | `position,size,name` | low |
| 15 | `water-north` | water | Water Point North | 0.0 | point | 43.964308, 28.642702 | `position,name` | low |
| 16 | `water-south` | water | Water Point South | 0.0 | point | 43.963180, 28.644911 | `position,name` | low |
| 17 | `wc-beach` | wc | WC (beach_please frame) | 2.5 | 15 x 6 m | 43.961407, 28.648722 | `position,size,name` | low |
| 18 | `wc-central` | wc | WC Central | 2.5 | 18 x 6 m | 43.964809, 28.644209 | `position,size,name` | low |
| 19 | `wc-north` | wc | WC North | 2.5 | 18 x 6 m | 43.964786, 28.642489 | `position,size,name` | low |
| 20 | `wc-south` | wc | WC South | 2.5 | 18 x 6 m | 43.963326, 28.643038 | `position,size,name` | low |

**20 shapes, 20 ASSUMED** (16 extruded polygons + 4 flat points). Regenerate this table with
`python3 tools/map/build_poi_shapes.py --table`.

What is *not* invented in the shipped fixture: the venue area, gardens, paths, fences, buildings from the
OSM export, and the four `entrance` points. They were already there before this task and this branch does
not touch them — note in particular that **no invented entrance was added**, because the repo's own export
already carries entrance points and a fifth invented one would only confuse routing.

## 4. Relationship to the earlier hand-drawn POIs

`tools/map/corrections.geojson` previously carried 16 hand-drawn rectangles (`stage-main`, `stage-garden`,
`tent-chill`, `tent-hype-play`, `bar-promenade`, `bar-beer-garden`, `food-north`, `food-promenade`,
`wc-north`, `wc-south`, `medical-central`, `info-central`, `charging-hub`, `exit-east`, `water-north`,
`water-south`). The generator now **owns that block**: `op: add` features of a managed kind are replaced on
every run, `replace`/`delete` housekeeping ops and other kinds (`fence`) are preserved verbatim. One of the
old names was the venue's own zone branding; it is gone, and a test keeps it out.

## 5. How one real GPS fix from inside replaces the assumed placement

The layer is anchored in metres off a repo origin, so a measurement moves it coherently instead of
invalidating it:

1. Take one fix while standing at a known point and run, for the venue you are in:
   `python3 tools/map/measure_venue_offset.py --fix <lat,lon> --venue <id> --at "main entrance"`.
   It prints the offset from the stored centre, whether the fix is inside the drawn sketch, and by how many
   metres it misses — the MAP-VENUE-OFFSET measurement this branch reuses rather than re-derives (§7).
2. Feed the corrected centre back:
   `python3 tools/map/build_poi_shapes.py --write --center-override <lon>,<lat>`
   Every one of the 20 shapes translates by the same vector, properties untouched — pinned by
   `test_t11_one_fix_translates_the_whole_layer`, which asserts a pure translation and that no shape
   property changed.
3. Regenerate and check: `python3 tools/map/build_poi_shapes.py --write && python3 tools/map/build_map.py`
   (then `build_venues.py --check` if a venue centre moved).

Guarantees and limits, honestly:

- a correction of **up to `reanchor_budget_m` = 15 m** in any direction is absorbed and every shape stays
  ≥ 30 m inside the venue — that is why the committed layout keeps 45 m of margin;
- a **larger** correction is **refused** by G7 with a clear message instead of being drawn outside the
  venue (`test_t11b_a_too_large_shift_is_refused_not_drawn_outside`). That is the signal that the plan's
  anchors need re-deriving, not that the layer should silently drift;
- what a fix **cannot** fix: which area really is backstage, which side the stage faces, whether there are
  two WCs or twelve. One fix corrects the *frame*; the *identities and sizes* in §3 stay invented until
  someone walks the site and replaces rows in `poi_plan.json`.

## 6. Contract notes (no SPEC change applied)

1. **`kind: "backstage"` does not exist in MAP-v1.** Per the task spec, a SPEC_CHANGE proposing it has been
   sent to `alex-claude` *before* use, and **nothing here uses it**: Backstage is `kind: "area"`,
   `name: "Backstage"`, height 4 m, as instructed. If the kind is approved, the change is one line in
   `poi_plan.json` plus a `build_map.py` entry.
2. **`entrance` / `exit` / `water` are Point-only in the frozen contract.** That is why the two exits and
   the two water points are flat markers while everything else extrudes, and why the spec's "coloured 3D
   shapes, not points" cannot be fully honoured for those three kinds without a contract change. Proposed
   together with (1), not applied.
3. **Additive provenance properties** (`source`, `confidence`, `assumed`, `assumed_fields`,
   `assumed_basis`, `plan_ref`, `note`) now travel from `corrections.geojson` into
   `fixtures/map/nibiru.geojson`. MAP-v1's *required* set is unchanged, so this is additive: iOS decodes
   `FestivalMapProperties` with an explicit `CodingKeys` set (unknown keys ignored) and re-sanitises the
   payload before handing it to MapLibre, and Android copies properties through without a whitelist.
   `build_map.validate_map_v1` validates the new keys only when present.

## 7. Alignment with the measured venue-offset work (MAP-VENUE-OFFSET, `d0ee0db8` / `c8dd1d3`)

This branch carries `tools/map/measure_venue_offset.py` and its 17 tests (cherry-picked from
`fix/map-venue-offset`, commit `c8dd1d3`) and **reuses** its measurement instead of re-deriving it:
the drawn `halo` sketch is 59.9 × 40.0 m with an area of 2,396 m² against a published 2,371 m², so a point
25 m north of the pin is *admitted* by the 1,058 × 1,040 m selection bbox yet *drawn outside* the sketch by
5.0 m. `test_t12_reuses_the_map_venue_offset_measurement` pins those numbers through the tool's own
functions, so if someone changes the halo sketch, this document's claim about invented geometry stops being
silently true.

Consequences for this layer, stated plainly:

- the POI layer is **not** rescaled or bent to fit a schematic sketch: it is drawn in the same WGS84 space
  as the venue area polygon, which is the same space as the OSM ground truth;
- the 59.9 × 40.0 m problem is a *shape* problem of an invented polygon. Correcting it needs one fix from
  inside the building, and the fix belongs to `measure_venue_offset.py` +
  `build_venues.py --halo-center`, **not** to a hand-edited coordinate in this branch. I did not move any
  venue polygon;
- therefore nothing here contradicts that measurement, and nothing here silently "fixes" it either.

## 8. Verification actually run

```
python3 tools/map/build_poi_shapes.py --check
  OK: corrections.geojson matches poi_plan.json v1 seed 20261213 - 20 generated POIs
      (16 polygons, 4 points), all marked assumed.
python3 tools/map/test_poi_shapes.py            -> Ran 17 tests ... OK
python3 tools/map/build_map.py --check
  OK: nibiru.geojson valid MAP-v1 & deterministic byte-match (141 features, 64387 bytes <= 307200 bytes).
python3 tools/map/test_build_map.py             -> Ran 13 tests ... OK
python3 tools/map/build_venues.py --check
  OK: halo.geojson (17 features, 9371 B) & venues.json (3 venues) valid and deterministic.
python3 tools/map/test_build_venues.py          -> Ran 9 tests ... OK
python3 tools/map/test_measure_venue_offset.py  -> Ran 17 tests ... OK
```

**Not done, and why:** the task's acceptance asks for a screenshot from the iOS Simulator or an iPhone.
This host is Fedora with no Xcode and no simulator, so it could not be produced here; the geometry is
verified by the suites above instead. The app-side rendering of these shapes is therefore **unverified by
me**.

## 9. What a reviewer should look at first

1. `poi_plan.json` — is the invented arrangement acceptable, and are the size estimates sane?
2. The ASSUMED table in §3 — 20/20, no exceptions.
3. `test_poi_shapes.py` — especially T11/T11b (re-anchoring) and T10 (the beach_please attribution rule
   that this layer had to be moved to respect).
4. The one pre-existing test this branch edited: `test_build_venues.py` hard-coded the *old* invented Main
   Stage coordinates to prove the P2.11 rule; it now derives the box from whatever stage the fixture holds,
   so it cannot rot when the plan moves a stage.

*© OpenStreetMap contributors (ODbL 1.0) for the frame geometry. No NIBIRU or Beach Please! asset of any
kind is used, copied, traced or cited in this layer.*
