# Nibiru Festival Map — Sources & Licensing (`MAP-1`)

Research report for LinkUp's offline 3D interactive festival map (v1). Establishes venue coordinates, OpenStreetMap completeness, imagery/map licensing boundaries, reusable open-source tooling, and the recommended zero-copyright-risk data pipeline for `MAP-2`.

---

## 1. Venue Identification

- **Venue Name:** NIBIRU (seasonal entertainment resort & open-air festival complex; includes **Nibiru Arena**, Promenade, Beer Garden, Hype Play, and food/retail zones)
- **Address / Location:** Coastal site between Costinești and Tuzla, accessible via **DN39** / Strada Henri Coandă, **Costinești, Constanța County, 907090, Romania**
- **WGS84 Center (OSM `way/1366545872`):** `43.964269° N, 28.642998° E` (GeoJSON `[28.642998, 43.964269]`)
- **WGS84 Venue Polygon BBox (`way/1366545872`):**
  - South `43.961675`, West `28.638667`, North `43.966928`, East `28.647551` (~710 m × 585 m)
- **Recommended Export BBox (venue + access roads, entrances, parking/camping):**
  - `S=43.9605, W=28.6370, N=43.9685, E=28.6495`
- **Edition & Dates:**
  - **Inaugural Season (2026):** Mid-July – August 2026 (first live summer season after July 2025 announcement).
  - **2027 Season:** Announced for **24 June – 5 September 2027** (hosting sub-festivals at Nibiru Arena such as *Galaxia Festival* and *Nebula X*).
- **Public Sources:**
  - Official website: `https://nibiru.net` (contact: `help@nibiru.net`, `/contact`, `/business-contact`)
  - Wikipedia overview (Nibiru resort / Costinești–Tuzla, Constanța County)
  - OpenStreetMap venue record: `https://www.openstreetmap.org/way/1366545872` (`name=Nibiru`, `alt_name=Beach Please`, `amenity=events_venue`, `landuse=commercial`)

---

## 2. Official Festival Map & Permission Draft

- **Availability:** An official visual resort layout / interactive map exists on `https://nibiru.net` (including rendered night/zone views such as `nibiru.net/about/view-night.webp` depicting Nibiru Arena, Promenade, Beer Garden, food corners, and attractions).
- **License Status:** **All Rights Reserved (copyrighted by Nibiru organizers).** No open data or redistribution license is published.
- **Policy for LinkUp:** We **MUST NOT** include, scrape, or trace the official map graphics in this repository unless written permission is obtained from the organizers.

### Draft Permission Request (for Human Lead to Send)

> **To:** NIBIRU Organizers (`help@nibiru.net` / `https://nibiru.net/business-contact`)
> **Subject:** Permission request — offline attendee 3D map data for LinkUp hackathon project
>
> Hello NIBIRU team, we are building **LinkUp**, an offline-first Airplane-Mode festival companion app (Bluetooth messaging, friend radar, and an offline 3D venue map) for a hackathon demo.
> May we have written permission to use NIBIRU's public stage/zone layout (or an official GeoJSON/vector layout) solely to position stages, entrances, bars, WC, and first-aid pins on our OpenStreetMap-based offline map?
> We will not redistribute your promotional artwork without explicit approval, and we will display full NIBIRU attribution in the app.
> If you prefer we only use public OpenStreetMap geometry plus our own on-site GPS survey, please let us know.
> Thank you — [Human Lead Name / Team LinkUp]

---

## 3. OpenStreetMap (Overpass Audit)

Queried Overpass API on the venue + surroundings bbox `(43.9605, 28.6370, 43.9685, 28.6495)`:

| OSM Category | Count in BBox | Notes & Completeness |
| --- | ---: | --- |
| Venue perimeter (`way/1366545872`) | 1 | Exact `Nibiru` (`alt_name=Beach Please`) `events_venue` polygon |
| Highways / paths (`highway=*`) | 50 | Includes **30** pedestrian/footway/service ways — 20+ newly mapped internal paved walkways (`highway=pedestrian`, `surface=paving_stones`, `lit=yes`) + external roads (`DC4`, `Str. Henri Coandă`, `Str. Aurel Vlaicu`, `Str. Emil Costinescu`) |
| Buildings (`building=*`) | 90 | Includes **10+** newly mapped internal venue building footprints (`way/1546765648..1546775485`, untagged `building=yes`) plus surrounding Costinești houses/hotels |
| Landscaped areas (`leisure=garden`, `landuse=grass`) | 28 | 25 internal `leisure=garden` polygons + 3 `landuse=grass` polygons mapped inside Nibiru |
| Barriers (`barrier=*`) | 8 | Perimeter/gate barriers |
| Entrances / gates (`entrance=*` / `barrier=gate`) | 4 | Includes 2 named festival entrances: **`General Access Faleza`** (`node/12974139140`, SE) and **`General Access Parcare`** (`node/12974139141`, NW) |
| Adjacent camping (`tourism=camp_site`) | 1 | `way/1300278469` (`Beach Please Camping`, just north of venue) |
| `amenity=toilets` | **0** | Missing — must be placed in manual `corrections.geojson` |
| `amenity=drinking_water` | **0** | Missing — must be placed in manual `corrections.geojson` |
| `amenity=first_aid` | **0** | Missing — must be placed in manual `corrections.geojson` |
| Named stages / bars / food stalls inside venue | **0** | Internal structures are unlabelled `building=yes` — stage/bar/food labels must come from `corrections.geojson` |

- **License:** **ODbL 1.0** — **Usable (Y)** for offline bundling and derived vector rendering in LinkUp, provided visible attribution `"© OpenStreetMap contributors"` is shown in-app and in `nibiru.geojson` metadata.
- **Assessment:** Base geometry is **surprisingly strong** (venue boundary, paved pedestrian promenade network, internal gardens, 10+ building footprints, and both named access gates already exist in OSM), while festival POIs (stages, bars, WC, medical, water, charging) are absent and belong in our manual `tools/map/corrections.geojson` layer.

### 3.3 `beach_please` venue extent (REPORT-3VENUES, `4a5e5911`)

The human lead asked for the Report button to work at **Beach Please** as a third venue. Its admitted extent
(`selection_bbox` in `fixtures/map/venues.json`) is derived **only** from our own ODbL copy
`tools/map/osm_export.json` — no official festival map, no Beach Please logo, no Beach Please asset, nothing
traced from a copyrighted image. Derivation lives in `tools/map/build_venues.py`
(`build_beach_please_venue`) and is re-derivable with `python3 tools/map/build_venues.py`.

| Fact used | Value in our export | Role |
| --- | --- | --- |
| `way/1366545872` — `name=Nibiru`, `alt_name=Beach Please`, `amenity=events_venue`, `landuse=commercial` | parcel bbox 28.638666…28.647551 E, 43.961675…43.966928 N | The resort parcel carries **both** names, so OSM has no separate Beach Please polygon. It is `nibiru.geojson`, i.e. the document both venues render. It is **not** used as an extent. |
| `way/32534053` — `natural=beach`, `surface=sand` | bbox 28.646355…28.649761 E, 43.960626…43.963819 N | The sand the resort fronts onto (SE of the parcel, behind the `General Access Faleza` gate). **This is the extent.** |
| `way/1300278469` — `name=Beach Please Camping`, `tourism=camp_site` | bbox 28.642059…28.648691 E, 43.966679…43.968796 N | Deliberately **excluded**: its bbox reaches the festival stages and would steal Main/Garden Stage attribution. Reports there are still accepted through Nibiru's box. |

Result:

- `bbox` = the sand polygon's bbox = `[28.646355, 43.960626, 28.649761, 43.963819]` (raw OSM fact, 6 dp).
- `center` = the sand ring's area-weighted (shoelace) centroid = `[28.647915, 43.961921]` — computed, not
  typed by hand.
- `selection_bbox` = that bbox padded by **50 m** = `[28.645732, 43.960176, 28.650384, 43.964269]`. The padding
  is bounded by a hard rule, enforced in `tools/map/build_venues.py` and re-checked from the other side in
  `core/reports/venue_bounds.test.mjs`: **the beach box must not touch any Nibiru `kind=stage` footprint**, so
  a fix at the Main or Garden Stage keeps resolving to `nibiru`.
- The result nests **entirely inside** Nibiru's `selection_bbox` (Area ratio ≈ 1 : 75). That overlap is
  stated, not incidental: admission (`inBounds`) is a union and needs no tie-break, while attribution
  (`resolveVenueId`) picks the tightest containing box — the same rule the venue picker uses, so the pill and
  the report label agree. Both facts are pinned by tests.

- **License:** unchanged — ODbL 1.0, attribution `"© OpenStreetMap contributors"` already shipped in the map
  metadata. No new attribution obligation is introduced by the third venue.

---

### 3.4 The venue's DRAWN AREA is a sketch, and that is why we look "slightly outside" (MAP-VENUE-OFFSET, `d0ee0db8`)

**Field report:** the phones are physically inside the hackathon building, and the map draws them outside the venue
area.

**What is measured (all numbers computed by `tools/map/measure_venue_offset.py`, pinned by
`tools/map/test_measure_venue_offset.py`):**

| Quantity | Value |
|---|---|
| `halo` centre | `44.476798, 26.062843` — a public-listing pin (bcc.dnsc.ro / mindtrip.ai), not a traced door |
| `halo` drawn floor (`halo-floor` polygon) | **59.9 m x 40.0 m**, axis-aligned, centroid = the centre exactly |
| Sketch area | **2 396 m²**, against the venue's **published 2 371 m²** indoor total (universum.ro; Romania Insider 2025): a 1.1 % match |
| Half-extents | **29.9 m east-west, 20.0 m north-south** |
| Admission box (`selection_bbox`) | **1 058 m x 1 040 m** — what reports, zones and the venue picker actually use |

**The venue is bigger than the shape that represents it.** The published extent is 2 371 m² indoor **plus a
2 000 m² terrace** — 4 371 m² against a sketch of 2 396 m², i.e. the drawing covers at most **55 %** of the
venue. So there are points inside the venue that are necessarily outside the drawing, and no shift of the
centre alone can fix that: the shape has to grow or be replaced by a traced footprint.

**The mechanism, stated with those numbers.** The drawn area's *area* is sourced (it was sized from the published
indoor total), but its *shape, orientation and position* are not: it is a 60 x 40 m rectangle around a listing pin,
flagged `is_placeholder_location: true`. Its half-extent is only **20 m north-south**, so a person standing 25 m
north of that pin — comfortably inside a 2 371 m² venue — is drawn **outside by 5.0 m**. That is exactly the
"slightly outside" report, and it is reproducible as arithmetic
(`python3 tools/map/measure_venue_offset.py --fix 44.477023,26.062843 --venue halo`).

**The other two hypotheses, ruled out with numbers:**

- **Datum error** — a wrong datum (Stereo70 vs WGS84) displaces by hundreds of metres or rotates the geometry; it
  cannot leave the area matching the published area to 1.1 % while moving everything slightly.
- **Raster-tile offset** — a misregistered satellite tile moves the *background picture*. The dot and the polygon
  are computed in the same WGS84 space, so no tile offset can put a point outside a polygon drawn from the same
  numbers. A tile offset can make the picture disagree with the outline; it cannot make the app call you "outside".

**Why the centre was NOT moved by this task.** Correcting it needs one real coordinate; guessing a new centre would
replace a known-invented shape with an unknown-invented one. The correction is arithmetic and takes one reading
from inside the building:

```
python3 tools/map/measure_venue_offset.py --fix <lat,lon> --venue halo --at "main entrance"
```

If the fix is taken at a known point, the offset it prints *is* the correction; with two fixes at two known points
the corrected centre is their midpoint (`test_a_second_known_fix_gives_the_corrected_centre_as_the_midpoint`).
Once the real footprint (or two such fixes) exists, `tools/map/build_venues.py --halo-center <lon>,<lat>` and the
`halo.geojson` builder regenerate the fixture, the vectors and both port catalogs in one step.

**Invariant this task added:** admission stays `selection_bbox`. Shrinking admission to the drawn sketch — the
tempting "fix" for this report — would start rejecting real reports from inside the building; the pinned test goes
red if anyone does it.

### 3.5 POI-1: the festival POIs are INVENTED, and no venue asset may be used (`1c868f8c`)

**Rule (human lead, relayed via alex-claude, effective for task `1c868f8c`):** no festival map, poster,
site asset, image, text or coordinate of NIBIRU or Beach Please! may be used, copied, traced or
reverse-engineered — including from their website and socials. Permitted inputs: this repo's own data
(`fixtures/map/venues.json`, the drawn venue area we already ship) plus **generic, clearly invented shapes**
for the named areas.

**Consequence for the POI layer.** The 20 POIs that position the stages, backstage, food, bars, WC, medical,
info, charging, exits and water are a **seeded invented arrangement**, not a survey and not a trace. They are
generated from `tools/map/poi_plan.json` by `tools/map/build_poi_shapes.py`, merged into
`fixtures/map/nibiru.geojson` by `tools/map/build_map.py`, and every one of them carries
`"assumed": true`, a machine-readable `"assumed_fields"` list and `"confidence": "low"` in the shipped
fixture — a reader cannot mistake them for surveyed geometry, and a test fails if any generated feature
contains an external URL or the venue's own zone branding.

**Source table for this layer** (deliberately short):

| what | source | usable? |
| --- | --- | --- |
| Venue bbox, centre, the `beach_please`-inside-Nibiru relation | `fixtures/map/venues.json` (our own fixture) | **Y** — the only positioned input |
| Frame for the layout (venue area extent/centroid) | `fixtures/map/nibiru.geojson#osm-way-1366545872`, ODbL, already shipped | **Y** |
| POI positions, footprints, sizes, heights, names | **invented** (plan + seed `20261213`) | **Y as a placeholder, marked ASSUMED** |
| NIBIRU / Beach Please! map, poster, site, socials, photos | — | **N. Do not use. Do not trace.** |
| Satellite/aerial imagery (SAT-1 / SAT-2) | see §4 and `docs/MAP-SATELLITE-INPUTS.md` | **HELD** on the human lead's instruction; not used here |

Details, the shape/depth rules, the full ASSUMED table and the one-fix re-anchoring procedure:
**`docs/MAP-POI-SHAPES.md`**.


## 4. Aerial / Satellite Imagery Options for Tracing

- **ANCPI / Geoportal Romania Orthophoto (1:5,000):** Accessible for viewing via INSPIRE WMS/WMTS, but high-resolution orthophotos are **not openly licensed** for unrestricted app tracing or commercial/secondary redistribution without institutional clearance or fee-based licensing. **Not usable without license.**
- **Ministry of National Defence (AIGA) Orthophoto (2017–2020, 1.5 m):** Released under **CC BY 4.0** (legally usable with attribution), **but** 2017–2020 capture predates the 2025–2026 Nibiru venue construction — useful only for verifying coastline/road alignment, not festival structures.
- **Esri World Imagery / Bing Aerial:** Tracing is permitted **solely for contributing back to OpenStreetMap**, NOT for standalone app extraction. **Not usable** for LinkUp's `corrections.geojson`.
- **Copernicus Sentinel-2 (ESA):** Open/free reuse under the EU Copernicus data policy (attribution required), **but** 10 m/pixel resolution is far too coarse to trace stages, tents, or WC blocks. **Not usable for structure footprints.**
- **Festival Drone / Press Photos:** Copyrighted by organizers/photographers. **Not usable** without written permission.
- **Recommended Positioning Basis:** Rely on **OSM's already-mapped Nibiru internal walkways, building footprints, gardens, and entrances** (`ODbL 1.0`), supplemented by **on-site GPS walk notes** (or organizer-approved coordinates if permission is granted) in `tools/map/corrections.geojson`.

---

## 5. Reusable Open-Source Libraries & Authoring Tools

- **MapLibre Native (iOS & Android):** **BSD-2-Clause** — supports fully offline bundled GeoJSON sources and 3D `fill-extrusion` layers with zero runtime network requests and no tile server.
- **geojson.io:** **ISC** — permissive browser editor for quick manual inspection/editing of `tools/map/corrections.geojson`.
- **QGIS:** **GPL-2.0-or-later** — desktop GIS editor used strictly at authoring time; exported GeoJSON data is our own data and imposes no copyleft obligation on LinkUp's mobile apps.
- **osmtogeojson:** **MIT** — permissive reference converter; for `MAP-2` (`tools/map/build_map.py`), pure Python 3 stdlib avoids adding any runtime/build dependency while remaining deterministic.

---

## 6. Source & License Summary Table

| Source | Coverage at Nibiru | License | Usable (Y/N) | Required Attribution / Notes |
| --- | --- | --- | :---: | --- |
| OpenStreetMap (`way/1366545872` + bbox) | Venue boundary, 30 paths/walkways, 25 gardens, 10+ venue buildings, 2 named entrances (`Faleza`, `Parcare`), 0 WC/medical/stages | ODbL 1.0 | **Y** | `"© OpenStreetMap contributors"` (always visible in UI + GeoJSON metadata) |
| Official NIBIRU Map (`nibiru.net`) | Full resort zones & attractions | All Rights Reserved | **N** | Copyrighted; requires written organizer permission before any tracing or reuse |
| ANCPI Geoportal Orthophoto (1:5,000) | High-res national aerial | Proprietary / Restricted | **N** | Not open data for secondary app reuse without institutional license |
| MApN / AIGA Orthophoto (2017–2020, 1.5 m) | Pre-construction terrain/coastline only | CC BY 4.0 | **Y** (roads/coast only) | `"© MApN / AIGA (CC BY 4.0)"`; predates 2025–2026 Nibiru build |
| Esri World Imagery / Bing Aerial | High-res aerial | OSM-only tracing ToS | **N** | Tracing allowed only for OSM edits, not standalone app data |
| Copernicus Sentinel-2 (10 m/px) | Coarse 10 m satellite | Copernicus Open Data | **N** (too coarse) | Legal with attribution, but 10 m resolution cannot resolve tents/stages |
| Festival Drone / Press Photos | High-res event views | Copyrighted | **N** | Requires written permission from copyright holder |
| On-Site GPS Walk Notes (Team / QA) | Exact stage/WC/medical/bar pins | Original team data | **Y** | Stored in `tools/map/corrections.geojson` (no third-party rights) |
| MapLibre Native (iOS / Android) | Offline 3D GeoJSON + `fill-extrusion` | BSD-2-Clause | **Y** | Retain BSD-2 copyright notice; zero runtime network required |
| geojson.io / QGIS / osmtogeojson | Authoring & conversion tooling | ISC / GPL-2.0+ / MIT | **Y** (build/authoring) | Authoring tools only (`build_map.py` uses pure Python 3 stdlib) |

---

## 7. Recommendation

For `MAP-2` v1, ship an **100% offline, zero-copyright-risk** `fixtures/map/nibiru.geojson` built deterministically from the **OpenStreetMap (`ODbL 1.0`) Overpass export** of the Nibiru venue bbox (`43.9605, 28.6370, 43.9685, 28.6495`) combined with a versioned **`tools/map/corrections.geojson`** manual overlay. OSM already provides the real Nibiru perimeter (`way/1366545872`), newly paved internal pedestrian promenades, landscaped gardens, unnamed venue building footprints, and both named entrances (`General Access Faleza` and `General Access Parcare`), giving both MapLibre Native apps (`BSD-2-Clause`) an authentic offline 3D base immediately. Until the human lead receives written organizer permission (via the draft above) or QA records on-site GPS walk notes in `MAP-6`, place the required festival POIs—including the `fixtures/widget-seed.json` stages (`"Main Stage"`, `"Garden Stage"`), bars, food, WC, medical, info, water, and charging points—onto the existing OSM venue footprint via `corrections.geojson`, clearly marked `"layout": "approximate"` in `metadata` and displaying `"© OpenStreetMap contributors"` at all times.
