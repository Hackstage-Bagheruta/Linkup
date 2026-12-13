> **PROPOSAL FOR ON-SITE CORRECTION — THIS IS NOT AUTHORITATIVE DATA.** Every position in this
> document is either copied from public map data that has never been field-checked, or is my own
> inference. Nothing here may be shipped as venue truth until someone walks the site (POI-1 / MAP-6).
> This file proposes; it does not decide.

# MAP-POI-INPUTS — proposed NIBIRU / Beach, Please! layout from public sources

Task `37279ee6` (POI-1-INPUTS). Written by `teodor-extra11-vibe` on branch `docs/poi-layout-inputs`.
Status: **proposal only**. It does **not** claim `1c868f8c` (POI-1), it adds **no code**, and it does not
touch `fixtures/map/nibiru.geojson`, `fixtures/map/halo.geojson`, `fixtures/map/venues.json`,
`fixtures/map/heat_zones.json`, `fixtures/widget-seed.json`, `tools/map/**`, `core/`, `android/` or `ios/`.

## 0. Deliverables

| file | what it is |
|---|---|
| `fixtures/map/nibiru.proposal.geojson` | 31 features, WGS84 lon/lat, rounded to 6 decimals. Every feature carries `source[]` (URLs), `confidence`, `method_note`, `proposal: true`. |
| `docs/MAP-POI-INPUTS.md` | this document: method, per-POI source and confidence, the decisions this input forces, and the on-site checklist. |

`nibiru.proposal.geojson` is deliberately **not** referenced by `fixtures/map/venues.json` (which loads
`nibiru.geojson`), so no app can pick it up by accident. Its metadata says
`"status": "PROPOSAL - NOT AUTHORITATIVE"`, `"authoritative": false`, `"not_for_app": true`.

## 1. Confidence labels used

| label | meaning | count |
|---|---|---:|
| `verified-public` | The position is published public geometry (OpenStreetMap) or a coordinate the organizer itself published. Still never field-checked. | 7 |
| `inferred-geometry` | The *identity* comes from a public source; the *position* is derived by the stated rule in §3.6 from verified geometry. | 11 |
| `guessed` | Plausible placement with no direct evidence of any kind. Must be corrected on site. | 13 |
| `guessed-from-imagery` | **Reserved and unused** — 0 entries. Public imagery for this site predates construction (§3.4), so nothing could honestly be read off it. | 0 |

## 2. What the venue is — verified public facts

| fact | value | source |
|---|---|---|
| Identity | `NIBIRU`, `alt_name=Beach Please`, `amenity=events_venue`, `landuse=commercial` | OSM way/1366545872 |
| Location | between Costinești and Tuzla, Constanța county, RO; direct access from DN39 | nibiru.net/cum-ajungi, nibiru.net/despre |
| Perimeter polygon | 55 nodes, **area 204,987 m²**, perimeter 3,438 m; bbox S `43.961675` W `28.638666` N `43.966928` E `28.647551` | measured from OSM way/1366545872 |
| Area, organizers' figure | "~210,000 m²" — 2.4 % from the measured OSM polygon | ro.wikipedia.org/wiki/Nibiru_(stațiune) |
| Centroid | `43.964301, 28.643109` (polygon centroid); Nominatim returns `43.9642693, 28.6429977` | OSM / Nominatim |
| Season | opened 16 July 2026; 2027 season 24 June – 5 Sept 2027; promenade open daily from 17:00 | nibiru.net/despre, nibiru.net/promenada |
| Declared capacities | event venue up to 150,000; NIBIRU Arena ~30,000; Berăria ~1,000 seats; Hype Play ~5,000 m² | ro.wikipedia.org/wiki/Nibiru_(stațiune) |
| Zones named by the organizer | NIBIRU Arena, NIBIRU Central Stage, Beraria NIBIRU by URSUS, The Fool, Hype Play, Parc de Distracții, Muzeul Planetelor, Roata Panoramică, NIBIRU Space Theatre, Fashion Street, Food Corner (48 named traders), Cafenea/Bar | legend of the official 2026 map, nibiru.net/harta |
| **Wikipedia's own coordinates are wrong** | it gives `43°57'30"N 28°36'15"E` = `43.95833, 28.60417`, which is **3,181 m** from the OSM centroid | computed from ro.wikipedia.org |

The last row is a warning, not a curiosity: a "verified public" *source* is not the same as a verified
*coordinate*. The Wikipedia pin would put the map in the sea off Tuzla.

## 3. Method — what each source could and could not give

### 3.1 OpenStreetMap (Overpass mirror + OSM API 0.6), map data of 2026-12-13

The mapper(s) who surveyed this site mapped the ground, not the festival. Audit of the bbox
`43.955–43.975 × 28.630–28.655`:

| layer | count | what it means |
|---|---:|---|
| venue perimeter | 1 | accurate: 204,987 m² vs the organizer's 210,000 m² |
| named entrances | 2 | `General Access Faleza` (SE), `General Access Parcare` (NW) — community-mapped names, not organizer-published |
| internal pedestrian ways | 19 inside the perimeter (21 in the bbox) | all `highway=pedestrian`, `paving_stones`, `lit=yes`, `smoothness=excellent` |
| garden + grass polygons | 25 | rasterised coverage inside the perimeter: **130,036 m² (63 % of the site)** |
| building footprints inside the perimeter | **0** | 58 building outlines exist in the bbox, all outside the venue |
| `amenity=toilets` / `drinking_water` / `first_aid` | **0 / 0 / 0** | zero anywhere in the bbox |
| `amenity=bar` / `fast_food` / `stage` of any kind | **0** | no festival POI of any kind is mapped inside |
| camping | 1 | `Beach Please Camping`, 33,200 m², north-east of the venue |
| parking | 2 | `Nibiru Parking` west (108,369 m²) and north (82,350 m²), ~0.9–1.0 km away |

So OSM gives a trustworthy **extent, two gates, two car parks, a camping field and a paved path network** —
and answers nothing about where a stage, a bar or a toilet is. That is the honest state of the art.

### 3.2 Official NIBIRU pages — names and descriptions, no positions

Fetched 2026-12-13: `nibiru.net/despre`, `/promenada`, `/harta`, `/cum-ajungi`, `/location/nibiru-arena`,
`/location/the-beer-garden`, `/location/hype-play`, `/location/parc-de-distractii`,
`/location/muzeul-planetelor`, `/location/the-fool`, `/places/center-stage`, plus `beach-please.ro/camping`.
Useful facts, none of them a coordinate:

- NIBIRU Arena: "the largest open-air club in the world", giant LED screens, **2 VIP platforms**, hosts the
  summer festivals (Galaxia, Nebula X, Retrograde, K-Pop Days, Rock Days, Stardust).
- Beraria NIBIRU (powered by URSUS): **1,000 seats**, live concerts every night.
- The Fool: an open-air stand-up **amphitheatre**, "locație centrală în universul NIBIRU".
- Hype Play: the largest playground on the coast, "aproape de Promenada NIBIRU".
- Parcul de Distracții: "parte din traseul Promenadei".
- Promenada NIBIRU: "un spațiu viu de peste **50.000 m² pe malul mării**", 20+ culinary concepts,
  40 m panoramic wheel, 5,000+ trees and plants.
- Beach, Please!: hip-hop festival, 7–11 July 2027, "at Nibiru, Costinești"; camping described as
  "on the field next to the main entrance, about **200 metres from the gates**".

### 3.3 The official 2026 map image — read for names only, never traced

`nibiru.net/harta` serves `harta-oficiala-2026-v2.webp` (3840×2016), an illustrated, **non-georeferenced**
resort map with no scale, no north arrow and no coordinate grid. Per `docs/MAP_SOURCES.md` it is
all-rights-reserved, so **no position in this proposal was measured from it**. It was used for exactly one
thing: reading the **legend text** so the zone *names* are the organizer's own. Two corrections came out of
reading it at full resolution, and both are worth recording:

- the legend says **`NIBIRU CENTRAL STAGE`** (the website URL and Wikipedia say "Center Stage");
- there is **no "Show Stage"** — the other performance venues in the legend are `NIBIRU Space Theatre`,
  `ECLIPSE MUSIC SPOT`, `PIATETA NIBIRU` and `THE FOOL STAND-UP COMEDY`.

### 3.4 Imagery — checked, and rejected. This is why the `guessed-from-imagery` bucket is empty

I fetched Esri World Imagery XYZ tiles for the site at **z18** (72 tiles, padded bbox) and **z19**
(56 tiles over the site core) and inspected both. They show **ploughed field and green field inside the
venue polygon**, with no stage, no tent, no fence line, no parking row and no promenade paving — the scenes
predate the 2025–2026 build. (The same conclusion is recorded for imagery generally in
`docs/research/map-satellite.md`: the legal open candidates there are 1.5 m @2017–2020 and 10 m Sentinel-2.)

Consequence, stated plainly: **no POI in this proposal is positioned from imagery.** Anything that claims to
be "traced from satellite" for this venue at this date is guessing with extra steps. The
`guessed-from-imagery` label is kept in the enum so that a later contributor with genuine 2026+ imagery can
use it honestly.

### 3.5 Organizer-published coordinates — the one real coordinate source beyond OSM

Two Google Maps place links are published by the organizers themselves, and their pins are extractable from
the resolved URL (`!3d<lat>!4d<lon>`):

| place | pin | published on |
|---|---|---|
| `NIBIRU Costinesti` | `43.9618116, 28.645624` | nibiru.net/cum-ajungi |
| `Beach, Please! Festival` | `43.9617111, 28.6455591` | beach-please.ro/guide |

Both land **within 6 m and 14 m** of the OSM node `General Access Faleza` (`43.961816, 28.645696`). That
agreement — two independent publishers, one pin — is the strongest single fact in this document: the
**seaward south-east gate is the venue's published main entrance**, and the car-park gate is the secondary
one. The camping page additionally publishes `43.9679, 28.6449` as "Camping Main entrance", which is 42 m
from the OSM camping polygon's centroid and 118 m from the venue outline.

### 3.6 The geometric rule used for the large zones (`inferred-geometry`)

The only interior structure OSM has is the paved path network. Rasterising those 19 ways at 1 m/px and
labeling the enclosed background regions gives 17 distinct areas. Each large zone of the proposal is placed
at the **centroid of a distinct enclosed area, chosen by best match to that zone's published size**:

| enclosed area | centroid (lat, lon) | assigned to | why |
|---:|---|---|---|
| 30,441 m² | `43.964374, 28.644512` | NIBIRU Arena | the only mapped space that fits ~30,000 people |
| 9,130 m² | `43.966218, 28.642612` | Beraria NIBIRU | large flat block, 136 m inside the car-park gate |
| 6,815 m² | `43.964298, 28.642258` | NIBIRU Central Stage | central (68 m from the venue centroid) |
| 6,338 m² | `43.965469, 28.643092` | Hype Play | published ~5,000 m² |
| 4,427 m² | `43.964226, 28.642960` | The Fool | "locație centrală" (15 m from the centroid) |
| 2,988 m² | `43.965488, 28.642286` | Parc de Distracții | next to Hype Play |
| 2,594 m² | `43.964817, 28.646109` | Food Corner | seaward side, matches "pe malul mării" |
| 1,594 m² | `43.965304, 28.644075` | Roata Panoramică | ~45 m across, right order for a 40 m wheel |
| 1,537 m² | `43.965090, 28.645638` | NIBIRU Space Theatre | seaward side, nearest the Arena block |

The `guessed` facility points (WC, water, medical, info, charging, exits, backstage, VIP) are **snapped to
the nearest mapped paved promenade vertex** to the intended area, and the offset is recorded per feature in
`snap_m`. That guarantees every facility sits on real pavement instead of in the grass or outside the fence —
it does not make the *choice* of area correct.

## 4. The proposal, feature by feature

Positions are `lat, lon`; "dist to gates" is straight-line metres to the Faleza (main) and Parcare gates.
Full `method_note` prose for every feature follows in §5.

### 4.1 `verified-public` (7)

| id | kind | name | position (lat, lon) | dist to gates (m) Faleza/Parcare | source |
|---|---|---|---|---|---|
| `site-perimeter` | area | NIBIRU site perimeter (reference extent) | polygon (56 pts), bbox centre `43.964302, 28.643109` | 346 / 320 | OSM way/1366545872; ro.wikipedia.org/wiki/Nibiru_(statiune) |
| `entrance-main-faleza` | entrance | General Access Faleza (main gate) | `43.961816, 28.645696` | 0 / 664 | OSM node/12974139140; Google Maps place pin "NIBIRU Costinesti" (shared by nibiru.net/cum-ajungi); Google Maps place pin "Beach, Please! Festival" (shared by beach-please.ro/guide) |
| `entrance-parcare` | entrance | General Access Parcare (car-park side gate) | `43.966781, 28.641100` | 664 / 0 | OSM node/12974139141; OSM way/1366545872 |
| `camping-beach-please` | camping | Beach Please Camping | polygon (5 pts), bbox centre `43.967737, 28.645375` | 660 / 359 | OSM way/1300278469; beach-please.ro/camping |
| `parking-nibiru-west` | area | Nibiru Parking (west lot) | polygon (5 pts), bbox centre `43.970293, 28.631116` | 1502 / 890 | OSM way/1300278466 |
| `parking-nibiru-north` | area | Nibiru Parking (north lot) | polygon (5 pts), bbox centre `43.971556, 28.636995` | 1289 / 625 | OSM way/1300278467 |
| `promenade-seafront` | path | Seafront walkway east of the site | line (63 pts), bbox centre `43.968513, 28.651338` | 872 / 843 | OSM way/232875213 |

### 4.2 `inferred-geometry` (11)

*Position = the rule in §3.6. The zone exists (official site or official legend); where exactly it stands is
my hypothesis.*

| id | kind | name | position (lat, lon) | dist to gates (m) Faleza/Parcare | source |
|---|---|---|---|---|---|
| `promenade-internal-spine` | path | Internal paved promenade spine | line (12 pts), bbox centre `43.963886, 28.643012` | 315 / 357 | OSM way/1539057617; nibiru.net/promenada |
| `stage-arena` | stage | NIBIRU Arena | `43.964374, 28.644512` | 300 / 383 | nibiru.net/location/nibiru-arena; ro.wikipedia.org/wiki/Nibiru_(statiune); nibiru.net/harta (official 2026 map page) |
| `stage-central` | stage | NIBIRU Central Stage | `43.964298, 28.642258` | 390 / 292 | nibiru.net/places/center-stage; ro.wikipedia.org/wiki/Nibiru_(statiune); nibiru.net/harta (official 2026 map page) |
| `bar-beraria` | bar | Beraria NIBIRU by URSUS | `43.966218, 28.642612` | 549 / 136 | nibiru.net/location/the-beer-garden; ro.wikipedia.org/wiki/Nibiru_(statiune); nibiru.net/harta (official 2026 map page) |
| `stage-fool` | stage | The Fool - Stand-Up Comedy | `43.964226, 28.642960` | 346 / 321 | nibiru.net/location/the-fool; ro.wikipedia.org/wiki/Nibiru_(statiune); nibiru.net/harta (official 2026 map page) |
| `area-hype-play` | area | Hype Play | `43.965469, 28.643092` | 457 / 216 | nibiru.net/location/hype-play; ro.wikipedia.org/wiki/Nibiru_(statiune); nibiru.net/harta (official 2026 map page) |
| `area-parc-distractii` | area | Parc de Distractii | `43.965488, 28.642286` | 492 / 172 | nibiru.net/location/parc-de-distractii; nibiru.net/promenada; nibiru.net/harta (official 2026 map page) |
| `area-roata-panoramica` | area | Roata Panoramica (40 m wheel) | `43.965304, 28.644075` | 409 / 290 | nibiru.net/promenada; nibiru.net/harta (official 2026 map page) |
| `area-space-theatre` | area | NIBIRU Space Theatre | `43.965090, 28.645638` | 364 / 409 | nibiru.net/harta (official 2026 map page); nibiru.net/despre |
| `food-corner-promenade` | food | Food Corner - Promenada (20+ concepts) | `43.964817, 28.646109` | 336 / 457 | nibiru.net/harta (official 2026 map page); nibiru.net/promenada; ro.wikipedia.org/wiki/Nibiru_(statiune) |
| `area-muzeul-planetelor` | area | Muzeul Planetelor (planet trail) | `43.963929, 28.643066` | 316 / 354 | nibiru.net/location/muzeul-planetelor; nibiru.net/harta (official 2026 map page) |

### 4.3 `guessed` (13)

*No public source places these at all. They are placeholders that make the file renderable and give the
on-site survey something to correct. Treat every one of them as wrong until measured.*

| id | kind | name | position (lat, lon) | dist to gates (m) Faleza/Parcare | source |
|---|---|---|---|---|---|
| `wc-north` | wc | WC North | `43.966468, 28.641877` | 602 / 71 | nibiru.net/harta (official 2026 map page); nibiru.net/promenada |
| `wc-south` | wc | WC South | `43.962376, 28.644971` | 85 / 580 | nibiru.net/harta (official 2026 map page) |
| `wc-central` | wc | WC Central | `43.963594, 28.642903` | 299 / 383 | nibiru.net/harta (official 2026 map page) |
| `medical-first-aid` | medical | First Aid / Medical point | `43.964732, 28.643450` | 371 / 296 | nibiru.net/harta (official 2026 map page); nibiru.net/despre |
| `info-help-desk` | info | Info / Help desk | `43.961978, 28.645127` | 49 / 624 | nibiru.net/harta (official 2026 map page) |
| `water-north` | water | Free drinking water - north | `43.965137, 28.643812` | 399 / 284 | nibiru.net/harta (official 2026 map page) |
| `water-south` | water | Free drinking water - south | `43.963494, 28.644754` | 201 / 469 | nibiru.net/harta (official 2026 map page) |
| `charging-hub` | charging | Charging hub / Top-up | `43.964666, 28.642534` | 406 / 262 | nibiru.net/harta (official 2026 map page) |
| `exit-emergency-east` | exit | Emergency exit - east/seaward | `43.965103, 28.646220` | 368 / 451 | nibiru.net/harta (official 2026 map page) |
| `exit-emergency-south` | exit | Emergency exit - south | `43.962503, 28.642288` | 284 / 486 | nibiru.net/harta (official 2026 map page) |
| `backstage-arena` | tent | Backstage / artist compound | `43.964830, 28.643500` | 379 / 290 | nibiru.net/location/nibiru-arena |
| `vip-arena-west` | area | Arena VIP platform 1 | `43.963498, 28.644886` | 198 / 475 | nibiru.net/location/nibiru-arena |
| `vip-arena-north` | area | Arena VIP platform 2 | `43.965219, 28.644695` | 387 / 336 | nibiru.net/location/nibiru-arena |

## 5. Per-feature reasoning (verbatim `method_note` from the GeoJSON)

- **`site-perimeter`** — OSM way/1366545872 (name=Nibiru, alt_name=Beach Please, amenity=events_venue, landuse=commercial). Measured polygon area 204,987 m2 (55 nodes, closed ring of 56 coordinates) vs the organizers' stated ~210,000 m2 - 2.4 % apart, independent corroboration of the extent.
- **`entrance-main-faleza`** — OSM node/12974139140 (entrance=yes, access=customers), exactly on the venue outline. The organizer-shared Google Maps pin for "NIBIRU Costinesti" (43.9618116,28.645624) is 5.8 m from this node and the "Beach, Please! Festival" pin (43.9617111,28.6455591) is 13.5 m away, so this is the published venue location: treat it as the main arrival gate, not the car-park one.
- **`entrance-parcare`** — OSM node/12974139141 (entrance=yes, access=customers) on the north-west boundary, where the mapped internal promenade starts (way/1545451093). No organizer-published coordinate exists for the parking-side gate itself.
- **`camping-beach-please`** — OSM way/1300278469 (tourism=camp_site, name="Beach Please Camping"), north-east of the venue. The Beach, Please! camping page publishes "Camping Main entrance" at 43.9679,28.6449 - 42 m from this polygon's centroid and 118 m from the venue outline - and states camping is ~200 m from the gates.
- **`parking-nibiru-west`** — OSM way/1300278466 (amenity=parking, operator=Nibiru Parking, parking=surface), ~1.0 km north-west of the venue. MAP-v1 has no parking kind: propose adding kind=parking, or keep kind=area. Decision for POI-1.
- **`parking-nibiru-north`** — OSM way/1300278467 (amenity=parking, operator=Nibiru Parking), ~0.9 km north of the venue. Same kind question.
- **`promenade-seafront`** — OSM way/232875213 (highway=pedestrian, ~1,970 m along the shore). Outside the venue fence; NIBIRU describes its Promenada as "on the seafront", so this is the reference for the seaward edge.
- **`promenade-internal-spine`** — Geometry copied verbatim from OSM way/1539057617 (highway=pedestrian, paving_stones, lit, ~468 m) - the longest mapped internal walkway. That this paved network IS the marketed "Promenada NIBIRU" is an inference.
- **`stage-arena`** — Legend A of the official 2026 map = NIBIRU Arena; the page calls it the largest open-air club in the world (published capacity ~30,000). Position = centroid of the largest area enclosed by mapped footways (30,441 m2), the only mapped space of that size. AMBIGUITY: Wikipedia also claims a 30,000 m2 VMax karting circuit; if that circuit is this enclosure instead, the Arena is elsewhere. Settle on site.
- **`stage-central`** — Legend B = "NIBIRU CENTRAL STAGE" (the website URL and Wikipedia spell it "Center Stage"). Described as the promenade stage with daily concerts/dance/acrobatics/circus. Position = centroid of a 6,815 m2 enclosed area 68 m from the venue centroid.
- **`bar-beraria`** — Legend C; beer garden with ~1,000 seats and live concerts nightly. Position = centroid of a 9,130 m2 enclosed area 136 m inside the car-park gate - the largest enclosed area not assigned to a stage.
- **`stage-fool`** — Legend D; an open-air stand-up amphitheatre and the official page calls it a "locatie centrala". Position = centroid of a 4,427 m2 enclosed area 15 m from the venue centroid, i.e. as central as the mapped network allows.
- **`area-hype-play`** — Legend E. Declared at ~5,000 m2 and "aproape de Promenada NIBIRU". Position = centroid of a 6,338 m2 enclosed area, the closest size match on site.
- **`area-parc-distractii`** — Legend F. Part of the promenade route. Position = centroid of a 2,988 m2 enclosed area next to Hype Play. The 30,000 m2 VMax karting circuit claimed by Wikipedia is not placed: no mapped space of that size is left.
- **`area-roata-panoramica`** — Legend H, listed separately from the amusement park; the wheel is quoted at 40 m. Position = centroid of a 1,594 m2 enclosed area (~45 m across, the right order for a 40 m wheel plus its base).
- **`area-space-theatre`** — Legend I. Listed as a venue in the official legend and in the "Divertisment" list of nibiru.net/despre. Position = centroid of a 1,537 m2 enclosed area on the seaward side, nearest to the Arena candidate region.
- **`food-corner-promenade`** — The official legend carries a 48-entry "FOOD CORNER" list and a "CAFENEA / BAR" list, none with positions; NIBIRU describes 20+ culinary concepts on the promenade "pe malul marii". Position = centroid of a 2,594 m2 enclosed area on the seaward (east) side. Legend entries are named in the doc, not placed individually.
- **`area-muzeul-planetelor`** — Legend G. A trail of illuminated planet replicas, not a building, so a single point on the promenade is used (snapped to mapped pavement). Treat as the trail entrance, not its extent.
- **`wc-north`** — The official legend lists "TOALETA" as a facility type but publishes no positions, and OSM has zero amenity=toilets inside the venue (checked 2026-12-13). Placed on mapped pavement ~60 m inside the car-park gate. NOT verified.
- **`wc-south`** — Same reasoning, on mapped pavement ~85 m inside the main (Faleza) gate. NOT verified.
- **`wc-central`** — Mid-site WC, because WC blocks are normally spaced ~150-200 m apart at a site this size. NOT verified.
- **`medical-first-aid`** — The legend lists "SPITAL" and "CARAVANA CU MEDICI" (the latter is a real mobile-medical NGO) with no positions; OSM has zero amenity=first_aid here. Placed centrally so that both gates are reachable on foot. NOT verified.
- **`info-help-desk`** — The legend lists "HELP DESK" and "CHECK-IN" with no positions. Placed just inside the main gate. NOT verified.
- **`water-north`** — The legend has facility icons but no positions; OSM has zero amenity=drinking_water in the whole bbox (checked 2026-12-13). NOT verified.
- **`water-south`** — Second water point on mapped pavement south of centre. NOT verified.
- **`charging-hub`** — The legend lists "TOP-UP" and an ATM/facility cluster with no positions; OSM has no charging_station inside the venue. Placed on the north-west promenade. NOT verified.
- **`exit-emergency-east`** — OSM maps only the two named gates on the perimeter, which cannot be the whole egress of a 206,000 m2 fenced site. Position is a guess snapped to the eastern promenade. MUST be confirmed - safety-critical.
- **`exit-emergency-south`** — Second guessed secondary opening, snapped to the southern promenade. MUST be confirmed - safety-critical.
- **`backstage-arena`** — No public source locates backstage. Placed on the promenade immediately west of the Arena candidate region, the conventional position behind a main stage (~100 m from its centroid). Pure guess - highest-priority correction.
- **`vip-arena-west`** — The Arena page states there are 2 VIP platforms but publishes no position. SW flank of the Arena candidate region. NOT verified.
- **`vip-arena-north`** — Second platform, NE flank of the Arena candidate region. NOT verified.

## 6. Decisions this input forces on POI-1 / MAP-6

These are the loose ends I could not resolve from public data, ordered by how much they block the app.

1. **The app's stage vocabulary does not match the venue.** `fixtures/widget-seed.json` has exactly two
   stages, `"Main Stage"` and `"Garden Stage"`, and the MAP-v1 contract requires
   `properties.stage` on `kind=stage` to equal one of them. The venue actually has **NIBIRU Arena**,
   **NIBIRU Central Stage**, **The Fool**, **NIBIRU Space Theatre** and **Eclipse Music Spot**. This proposal
   links Arena → `"Main Stage"` and leaves the others `stage: null` with a `stage_note`. Someone has to decide:
   extend `widget-seed.json` to the real names, or map real names onto the two existing values. I did not
   change `widget-seed.json`.
2. **`kind` has no `parking`.** MAP-v1's frozen list is
   `stage|tent|bar|food|wc|medical|info|entrance|exit|charging|water|camping|area|fence|path`. The two Nibiru
   car parks are therefore carried as `area` with a note. Adding `parking` (and `toilets` vs `wc` is already
   covered) is a SPEC_CHANGE to `alex-claude`, not something a proposal may do.
3. **Arena vs karting.** Wikipedia claims both a ~30,000-capacity Arena *and* a 30,000 m² VMax karting
   circuit. Only one mapped enclosed area is that big (30,441 m²). One of the two is inside the fenced
   venue and the other is either off-site or unmapped. Priority-1 field check.
4. **Which gate is "the" entrance.** OSM names two gates; the organizer's Google pin sits on the Faleza
   gate. The parking gate is 664 m away from it across the site, so the app should not treat them as
   interchangeable.
5. **Two of the merged map's `entrance` features are probably not entrances.** `fixtures/map/nibiru.geojson`
   (on `main`, untouched by me) carries `entrance` features for `osm-node-4223610521` and
   `osm-node-4223610523`. Those nodes are `barrier=gate` on a village fence and sit **98–99 m outside** the
   venue outline. Worth a second look in POI-1 before the app sends anyone to them.

## 7. On-site correction checklist (what POI-1 should measure first)

Walk the two gates and fix, in this order:

1. **Main gate**: stand at the organizer pin `43.9618116, 28.645624` and at OSM `43.961816, 28.645696`.
   Record which side of the fence each is on and where the actual turnstiles are.
2. **Arena**: which enclosed area does it occupy? Confirm or refute `43.964374, 28.644512` and settle the
   karting question (§6.3). Record the stage facing direction — the app's `bearing_deg` depends on it.
3. **The other three named stages** (Central Stage, The Fool, Space Theatre): one waypoint each, plus whether
   the widget's "Garden Stage" is one of them.
4. **Backstage**: the single worst guess in this file (`43.9648296`, snapped). One GPS point fixes it.
5. **Facilities**: WC, drinking water, first aid, info/help desk, charging/top-up. Ten waypoints total; the
   guesses here are all within ~450 m of the gates and will be visibly wrong.
6. **Egress**: how many openings does the perimeter actually have, and where? Safety-critical — this proposal
   invents two.
7. **Camping + parking**: confirm the three OSM polygons and check the organizer's "200 m from the gates"
   claim against the measured 118 m (venue outline) / 42 m (OSM camping centroid).
8. **Promenade**: is the paved OSM path network the marketed "Promenada NIBIRU" (50,000 m², seafront), or is
   the promenade the seaward strip outside the fence? This decides what `promenade-*` should mean.

Every corrected point should replace the confidence label with a new tier (`verified-onsite`) rather than
being mixed into `verified-public` — the two are not the same claim.

## 8. Cross-check against the map already merged on `main` (read-only)

`fixtures/map/nibiru.geojson` on `main` already contains guessed POIs of its own (22 point features,
`metadata.layout = "approximate"`). I did not read it until my own derivation was finished, and I did not
modify it. The comparison is uncomfortable in a useful way:

| merged feature (on `main`) | its position | nearest feature of this proposal | distance |
|---|---|---|---|
| `stage-main` Main Stage | `43.965650, 28.642550` | `stage-arena` | **212 m** |
| `stage-main` Main Stage | `43.965650, 28.642550` | `stage-fool` | 162 m |
| `stage-garden` Garden Stage | `43.962850, 28.644850` | `stage-arena` | 172 m |
| `stage-garden` Garden Stage | `43.962850, 28.644850` | `stage-fool` | 215 m |
| `medical-central` | `43.964750, 28.642250` | `charging-hub` | 25 m |
| `wc-north` | `43.965850, 28.641750` | `area-parc-distractii` | 59 m |
| `osm-node-12974139140/141` | — | `entrance-*` (same OSM nodes) | 0 m |

Two independent derivations of the same four stages disagree by **150–260 m**. The gates agree exactly,
because both were copied from the same OSM nodes. That is the whole argument for MAP-6: **agreement between
guesses is not evidence; only the survey is.** Do not use this proposal to overrule the merged map, and do
not use the merged map to overrule this one.

## 9. What I could not verify — stated plainly

1. **No position of any stage, bar, food stall, WC, medical point, water point, info desk, charging point,
   backstage area or VIP platform was verified by any source.** All 24 of them are inference or guesswork.
2. **Imagery could not be used at all.** Esri World Imagery z18/z19 over this site is pre-construction
   (ploughed field). I did not test providers that forbid offline extraction or that need credentials
   (Google, Mapbox, MapTiler, Bing/Azure); per `docs/research/map-satellite.md` they are not usable in this
   app anyway, so testing them would have produced nothing shippable.
3. **The official 2026 map has no georeference**, so I could not derive a single position from it, and I did
   not trace it (licence: all rights reserved, per `docs/MAP_SOURCES.md`).
4. **I did not speak to the organizers** and had no on-site access. No GPS walk, no photos, no survey.
5. **Beach, Please! specific layout is not covered**: the festival's stage layout, camping pitches and gates
   for its 7–11 July 2027 edition are not published in a machine-readable form. Only the camping entrance pin
   and the general venue identification are used here.
6. **The Arena-vs-karting ambiguity is unresolved** (§6.3), and it changes the most important POI in the file.
7. **`fixtures/widget-seed.json` was not validated against the venue** — its two stage names may be
   placeholders from an earlier demo, which is exactly the mismatch in §6.1.
8. I could **not** confirm whether any organizer-published GeoJSON/vector layout exists behind
   `nibiru.net/harta` — the page is client-rendered and I only found the raster `.webp` and its legend.

## 10. Reproduction

Everything below was run on 2026-12-13 from a scratch directory
(`TMPDIR=$HOME/.cache/tmp`, files under `~/.cache/tmp/poi/`). Nothing was written into the repo except the
two deliverables.

OpenStreetMap geometry (OSM API 0.6, one call per object):

```bash
for id in 1366545872 1300278469 1300278466 1300278467; do
  curl -s -A "LinkUp-MapResearch/1.0" "https://api.openstreetmap.org/api/0.6/way/$id/full" -o way_$id.osm
done
```

Overpass (note: `overpass-api.de` **bans this IP**; the working mirror is the one below):

```
[out:json][timeout:180];
(
  way["building"](43.9610,28.6380,43.9672,28.6480);
  way["leisure"="garden"](43.9610,28.6380,43.9672,28.6480);
  way["highway"~"^(footway|pedestrian|service|path|steps)$"](43.9610,28.6380,43.9672,28.6480);
  way["barrier"](43.9610,28.6380,43.9672,28.6480);
  way["landuse"](43.9610,28.6380,43.9672,28.6480);
);
out geom;
```

```bash
curl -s -X POST --data-binary @q.ql https://maps.mail.ru/osm/tools/overpass/api/interpreter -o osm_geom.json
```

Enclosed-area measurement: rasterise the `highway=pedestrian` geometry at 1 m/px on an equirectangular grid
about `43.964, 28.643`, `scipy.ndimage.label` the complement, drop regions touching the raster edge, take
areas ≥ 500 m² and their centroids. Facility snapping: pick the nearest pedestrian-network vertex that is
inside the perimeter and more than 4 m from it, no vertex reused.

Organizer sources (all fetched with a normal User-Agent):

```bash
curl -s https://nibiru.net/harta -o harta.html            # legend text
curl -s https://nibiru.net/harta/harta-oficiala-2026-v2.webp -o map.webp   # legend viewed, not traced
curl -s https://nibiru.net/cum-ajungi https://nibiru.net/despre https://nibiru.net/promenada
curl -s https://nibiru.net/location/nibiru-arena ... https://nibiru.net/location/the-fool
curl -s https://www.beach-please.ro/camping https://www.beach-please.ro/guide
curl -sL https://maps.app.goo.gl/naiGK9dFFoncGNcJ6   # -> !3d43.9618116!4d28.645624
curl -sL https://maps.app.goo.gl/YxoaziXZHbEKp7CL8   # -> !3d43.9617111!4d28.6455591
curl -s "https://ro.wikipedia.org/api/rest_v1/page/html/Nibiru_(sta%C8%9Biune)"
```

Imagery check (viewed, then discarded as evidence — see §3.4):

```bash
curl -s "https://services.arcgisonline.com/ArcGIS/rest/services/World_Imagery/MapServer/tile/18/95353/151925"
```

## 11. Ownership

Written by `teodor-extra11-vibe`. This document is input for POI-1 (`1c868f8c`, owner not me) and MAP-6.
It claims neither task. If a field survey happens, this file should be superseded, not edited in place —
its value is the record of what was known *before* the survey.

*© OpenStreetMap contributors (ODbL 1.0) for all OSM-derived geometry. NIBIRU and Beach, Please! public
pages were consulted for names and descriptions only; no official map graphics were traced or copied.*
