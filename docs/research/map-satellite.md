# Offline Satellite Imagery Research for Nibiru / Beach Please (`SAT-1`)

Research report for task `ec118cf3` (`SAT-1`), feeding `0e926666` (`SAT-2`). Evaluates licensed, **100% offline-bundleable** satellite and aerial imagery candidates for LinkUp's festival map under the existing 3D `fill-extrusion` shapes (Apple Find My-style look) at **NIBIRU / Costinești–Tuzla, Constanța County, Romania** (`43.964269° N, 28.642998° E`).

> **Scope guardrail:** Research and licensing documentation only. Zero tiles, imagery, or API keys are downloaded or committed in this branch.

---

## 1. Candidate Comparison Matrix

| Candidate | Offline App Bundling Legal? | License / Terms | Resolution at Costinești | Imagery Date / 2026 Venue Visible? | Cost / Account | Verdict for `SAT-2` |
| --- | :---: | --- | --- | --- | --- | --- |
| **Copernicus Sentinel-2 L2A** (ESA / EU) | **YES** | EU Open Data (Reg. (EU) 2021/696 + Copernicus Legal Notice); commercial & offline redistribution allowed | **10 m/px** (RGB B04/B03/B02; useful to `z14–15`) | **5-day revisit (2025–2026 cloud-free scenes)**; macro site clearing & coastline visible, tents/stages not resolvable | **Free** (free CDSE account or public AWS/Element84 STAC COGs; no key in app) | **Recommended (Free, Current, Commercial-Safe)** — best for `z13–15` hybrid base |
| **MApN / AIGA Orthophoto (Romania 1:5,000)** *(open sister dataset to ANCPI)* | **YES** | **CC BY 4.0** (commercial, adaptation & offline bundling explicitly permitted) | **1.5 m/px** (crisp to `z16–17`, 6.7× sharper than Sentinel-2) | **2017–2020** flight campaign; coastline, beach & DN39 crisp, **predates 2025–2026 Nibiru build** | **Free** (public Romanian defense geospatial open GeoTIFF download) | **Recommended (Free, Sharpest Legal Open Base)** — pair with 2026 3D OSM/corrections extrusions |
| **EOX Sentinel-2 Cloudless** (2023 / 2024) | **NO (Commercial)** / Demo-only | **CC BY-NC-SA 4.0** (2018–2024 releases); commercial apps require paid EOX Commercial License; ShareAlike risk | **10 m/px** (same Sentinel-2 ceiling) | Annual mosaic (2023/2024 **predates** 2025–2026 Nibiru build) | Free non-commercial only; paid commercial license | **Skip** — direct Copernicus Sentinel-2 L2A is fresher and commercial-safe |
| **ANCPI Geoportal Orthophoto** (`geoportal.ancpi.ro`, 1:5,000) | **NO** | Proprietary (Romanian State / ANCPI / CNC copyright); public portal & INSPIRE WMTS viewing only; bulk tile scraping prohibited | **~0.25–0.5 m/px** | Multi-year county refresh (typically 2019–2023; verify 2025/2026 refresh before any institutional request) | Paid ANCPI tariff order / institutional license required | **Reject (without institutional license)** |
| **Esri World Imagery** (ArcGIS Online / Location Platform) | **NO (for MapLibre)** | Esri Master Agreement (E204); no tile scraping; offline `.tpkx` / `OfflineMapTask` restricted to licensed **ArcGIS Maps SDKs** only | **~0.3–0.6 m/px** (Maxar / Airbus / Earthstar) | Varies (typically 1–3 yrs old along Black Sea coast) | Paid ArcGIS Location Platform + ArcGIS SDK lock-in | **Reject** — incompatible with MapLibre Native binary bundling |
| **MapTiler Satellite** | **Paid Enterprise Only** | Free/Flex plans forbid bundling proprietary satellite tiles in public app binaries; requires **On-Premise** enterprise contract | Mixed (~0.5–1 m/px commercial mosaic where available; Sentinel-2 fallback) | Varies (verify Costinești preview before purchase) | **\$2,500/yr** On-Premise Standard (≤ 500 MAU, single internal/R&D app) or **Custom Enterprise** quote for public B2C | **Human Decision Only** (expensive for hackathon) |
| **Mapbox Satellite** | **NO** | Mapbox Product/Service Terms forbid pre-bundling tiles in app binaries and forbid third-party SDKs (**MapLibre**) accessing Mapbox Satellite | **~0.3–0.6 m/px** | Varies (Maxar/Airbus refresh) | Paid + Mapbox proprietary SDK lock-in | **Reject** |
| **Bing Maps / Azure Maps Aerial** | **NO** | Bing Maps Basic retired **2025-06-30** (Enterprise sunsets **2028-06-30**); Azure Maps TOU bans bulk offline bundling & caps latency cache at ≤ 6 mo (no multi-user redistribution) | **~0.3–0.6 m/px** | Varies | Paid Azure account; offline bundling still barred | **Reject** |
| **Commercial Archive AOI** (Airbus Pléiades / Maxar via UP42 / SkyFi) *(bonus)* | **VAS Upgrade Only** | Standard EULA is internal-only; public mobile app bundling requires a **Redistribution / Value-Added Service (VAS)** license | **0.3–0.5 m/px** | Recent 2025–2026 summer archive selectable | Raw archive ~\$10–\$15/km² (1–25 km² min), **plus custom VAS redistribution fee** | **Human Decision Only** (post-hackathon production option) |
| **NIBIRU Organizer Drone Orthomosaic** *(bonus)* | **YES (with written permission)** | Direct permission / license from NIBIRU organizers (extend draft in `docs/MAP_SOURCES.md`) | **0.05–0.15 m/px** | **Current 2026 venue layout** | **\$0** (organizer partnership) | **Best Long-Term Visual Quality** — requires human lead outreach |

---

## 2. Detailed Candidate Notes & Acquisition Paths

### 2.1 Copernicus Sentinel-2 L2A (ESA / EU) — **Legally Clear, Free, Current**
- **License & Redistribution:** Free, full, and open under Regulation (EU) 2021/696 and the *Legal Notice on the use of Copernicus Sentinel Data and Service Information*. Commercial use, modification, local storage, and offline app bundling are explicitly permitted.
- **Required Attribution (always visible on map / credits):**
  `Contains modified Copernicus Sentinel data [Year]`
- **Resolution & Venue Visibility:** True-color bands `B04` (Red), `B03` (Green), `B02` (Blue) have **10 m/px** native GSD. Revisit cadence is 5 days, so a cloud-free 2025–2026 summer scene captures the actual coastal terrain, beach, roads, and macro Nibiru site footprint. However, 10 m pixels cannot resolve individual stages, tents, or walkways; upsampling beyond `z15` produces visible blocks.
- **How to Acquire (build-time only, no keys in app):**
  1. Query a cloud-free (< 5% cloud) Sentinel-2 L2A tile covering Costinești (`MGRS 35TPJ`) via Copernicus Data Space Ecosystem (`dataspace.copernicus.eu`) or public Earth Search STAC COGs (`sentinel-s2-l2a-cogs`).
  2. Clip to the target bbox, stretch 16-bit reflectance to 8-bit sRGB (`gdal_translate` / `rio`), warp to `EPSG:3857`, and generate `z13–15` WebP tiles via `gdal2tiles.py` → `pmtiles convert` (or export a single georeferenced WebP for `ImageSource`).

### 2.2 MApN / AIGA Orthophoto (Romania 1:5,000) — **Sharpest Free Open Dataset**
- **License & Redistribution:** Published by Romania's Defense Geospatial Information Agency (*Ministerul Apărării Naționale – AIGA*) under **CC BY 4.0**. Permits commercial use, adaptation, and offline redistribution in mobile apps.
- **Required Attribution:**
  `© MApN – AIGA (CC BY 4.0)`
- **Resolution & Venue Visibility:** **1.5 m/px** native GSD — matches `z16` (`1.72 m/px`) cleanly and remains crisp through `z17` (`0.86 m/px`). Flight period is **2017–2020**, so Costinești blocks, coastline, beach, and DN39 are sharp, while the 2025–2026 Nibiru complex does not yet exist on the raster (making our semi-transparent 3D OSM + corrections extrusions essential on top).
- **How to Acquire (build-time only):** Download the Costinești GeoTIFF sheet covering `43.9497..43.9778° N, 28.6141..28.6586° E` from the public AIGA open dataset portal, reproject (`EPSG:3844` Stereo 70 → `EPSG:3857`), clip to bbox, and tile `z14–16` (or `z14–17`) into WebP PMTiles.

### 2.3 EOX Sentinel-2 Cloudless (2023 / 2024)
- **License:** **CC BY-NC-SA 4.0** for all releases from 2018 onward (including 2023 and 2024). Non-commercial only unless a paid *EOX Commercial Attribution-RestrictedUse License* is purchased; the ShareAlike clause also adds friction if combined into derivative map packages. *(The 2016 release was CC BY 4.0, far too old.)*
- **Required Attribution (if ever used non-commercially):**
  `EOX::Maps - Sentinel-2 cloudless https://cloudless.eox.at by EOX IT Services GmbH (Contains modified Copernicus Sentinel data [Year])`
- **Assessment:** No resolution advantage over direct Copernicus Sentinel-2 L2A (both are 10 m/px), older than a fresh 2025–2026 L2A scene, and legally narrower. **Do not use.**

### 2.4 ANCPI Geoportal Orthophoto (`geoportal.ancpi.ro`)
- **License:** Proprietary state cartography owned by ANCPI / CNC. Free viewing on `geoportal.ancpi.ro` and INSPIRE WMS/WMTS endpoints does **not** grant offline app bundling or scraping rights; redistribution requires a formal ANCPI tariff order or institutional protocol.
- **Resolution:** ~0.25–0.5 m/px (1:5,000 national orthophotoplan), multi-year regional refresh cycles.
- **Assessment:** **Do not bundle** unless the human lead secures a written ANCPI reuse license.

### 2.5 Esri World Imagery, Mapbox Satellite, Bing / Azure Maps
- **Esri World Imagery:** High-res (~0.3–0.6 m/px), but Esri Master Agreement (E204) forbids raw tile harvesting and restricts offline `.tpkx` / `OfflineMapTask` caches to licensed **ArcGIS Maps SDKs** (not MapLibre Native).
- **Mapbox Satellite:** High-res (~0.3–0.6 m/px), but Mapbox Terms explicitly forbid pre-bundling tiles in app binaries and prohibit third-party SDKs (MapLibre) from consuming Mapbox Satellite tiles.
- **Bing Maps / Azure Maps:** Bing Maps Basic was shut down on **2025-06-30** (Enterprise sunsets **2028-06-30**). Azure Maps TOU forbids bulk downloading and multi-user offline redistribution, capping client-side latency caching at ≤ 6 months.
- **Assessment:** All three are **legally unusable** for an offline MapLibre asset bundle.

### 2.6 MapTiler Satellite
- **License & Cost:** Free and Cloud Flex (\$30/mo) tiers cover online tile streaming or non-commercial testing only. Pre-bundling MapTiler Satellite `.mbtiles`/`.pmtiles` into a mobile app requires **MapTiler On-Premise Standard (\$2,500/yr, capped at ~500 MAU for a single internal/R&D app)** or a **MapTiler On-Premise Custom** enterprise contract for a public festival app.
- **Attribution:** `© MapTiler © OpenStreetMap contributors` (plus upstream imagery provider credits).
- **Assessment:** Technically compatible with MapLibre Native PMTiles/MBTiles, but **requires human lead budget approval and enterprise sales sign-off**.

---

## 3. Exact BBox & Offline Archive Size Estimates (Budget `<= 25 MB`)

All bounding boxes below are derived directly from `fixtures/map/nibiru.geojson` (137 features, `center: [28.642998, 43.964269]`) and `docs/MAP_SOURCES.md`, expanded by **+200 m** on all four edges (`~0.001800°` lat, `~0.002492°` lon at `43.964° N`).

### 3.1 Candidate Bounding Boxes (+200 m Margin)

| BBox Scope | Exact Coordinates (`S, W, N, E`) | Dimensions & Area | Purpose |
| --- | --- | --- | --- |
| **A. Full `fixtures/map/nibiru.geojson` + 200 m** | `43.949719, 28.614083, 43.977842, 28.658552` | `3,569 m × 3,125 m` (`11.15 km²`) | Covers entire Costinești GeoJSON extent + beach + access roads |
| **B. `MAP-1` Export BBox + 200 m** *(recommended)* | `43.958700, 28.634508, 43.970300, 28.651992` | `1,403 m × 1,289 m` (`1.81 km²`) | Covers Nibiru venue, entrances (`Faleza`/`Parcare`), camping, parking & DN39 approach |
| **C. Core Venue (`way/1366545872`) + 200 m** | `43.959875, 28.636175, 43.968728, 28.650043` | `1,113 m × 984 m` (`1.09 km²`) | Tightest footprint around Nibiru perimeter |

### 3.2 Web Mercator Tile Counts & Archive Sizes (256×256 Tiles)

At `43.964° N`, Web Mercator 256 px tile GSD is: `z13 = 13.75 m/px`, `z14 = 6.88 m/px`, `z15 = 3.44 m/px`, `z16 = 1.72 m/px`, `z17 = 0.86 m/px`, `z18 = 0.43 m/px`, `z19 = 0.21 m/px`.

| BBox Scope | `z14` | `z15` | `z16` | `z17` | `z18` | **Total `z14–18`** | **WebP q75 (~12 KB/tile)** | **JPEG q80 (~20 KB/tile)** | **Total `z14–17` (WebP / JPEG)** |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| **A. Full `nibiru.geojson` + 200 m** | 9 | 25 | 72 | 255 | 957 | **1,318** | **15.5 MB** ✅ | 25.7 MB ⚠️ | **4.2 MB** / **7.1 MB** ✅ |
| **B. `MAP-1` Export + 200 m** | 2 | 6 | 16 | 49 | 169 | **242** | **2.8 MB** ✅ | **4.7 MB** ✅ | **0.9 MB** / **1.4 MB** ✅ |
| **C. Core Venue + 200 m** | 2 | 4 | 9 | 30 | 110 | **155** | **1.8 MB** ✅ | **3.0 MB** ✅ | **0.5 MB** / **0.9 MB** ✅ |

*Notes on sizing:*
- PMTiles adds negligible header/directory overhead (< 50 KB for < 2,000 tiles), slightly smaller than SQLite-backed MBTiles (~1–5% overhead).
- **Never upsample past native resolution:**
  - **Copernicus Sentinel-2 (10 m/px):** store only **`z13–15`** → **38 tiles** over full BBox A (**~0.5 MB** WebP) or **10 tiles** over BBox B (**~0.12 MB** WebP).
  - **MApN / AIGA (1.5 m/px):** store **`z14–16`** (106 tiles on BBox A → **~1.3 MB** WebP; 24 tiles on BBox B → **~0.3 MB** WebP) or **`z14–17`** (361 tiles on BBox A → **~4.2 MB** WebP; 73 tiles on BBox B → **~0.9 MB** WebP).
  - **Future 0.2–0.5 m/px source (organizer drone or licensed commercial):** `z14–18` fits well under 25 MB on **both** BBox B (**2.8–4.7 MB**) and BBox A (**15.5 MB** WebP); even `z14–19` fits on BBox B (892 tiles → **10.5 MB** WebP / **17.4 MB** JPEG).

---

## 4. MapLibre Native Offline Container Notes (Critical for `SAT-2`)

Current SDK versions pinned on `main`:
- **Android (`android/app/build.gradle.kts`):** `org.maplibre.gl:android-sdk:12.3.1` → **natively supports `pmtiles://file://...`** (added in Android 11.7.0+).
- **iOS (`ios/project.yml`):** `maplibre-gl-native-distribution` **`6.9.0`** → **one minor version below** native `pmtiles://file://...` support (introduced in **MapLibre iOS `6.10.0+`**).
- **MBTiles warning:** Neither MapLibre iOS nor MapLibre Android reads raw `.mbtiles` files directly as a `RasterSource` URL without an embedded local HTTP tile server (e.g., NanoHTTPD / GCDWebServer) — which violates our zero-complexity offline architecture.

**Recommended offline raster integration for `SAT-2`:**
1. **Option 1 — PMTiles (`pmtiles://file://...`) [Preferred for tiled multi-zoom rasters]:**
   - Bump iOS `maplibre-gl-native-distribution` from `6.9.0` → `6.10.0+` (single-line `ios/project.yml` change; zero Android SDK change needed).
   - Ship one `.pmtiles` asset (WebP tiles) copied to local storage on first launch and load via `pmtiles://file://<local-path>/nibiru-sat.pmtiles` with `maxzoom` set to the archive's native max zoom so MapLibre overzooms smoothly with zero HTTP traffic.
2. **Option 2 — Single Georeferenced `ImageSource` / `MLNImageSource` [Zero-SDK-Bump Fast Path]:**
   - For Sentinel-2 (`z13–15`) or MApN/AIGA (`1.5 m/px` over BBox B = ~935×860 px single WebP, < 400 KB!), MapLibre's built-in `ImageSource` (Android) / `MLNImageSource` (iOS) renders a local georeferenced raster image with 4 WGS84 corner coordinates directly on **existing** iOS `6.9.0` + Android `12.3.1` with zero dependency bump, zero SQLite/PMTiles parsing, and 0 network calls.

---

## 5. Recommendation & Plan B

### Primary Recommendation (Zero Cost, Zero Legal Risk, Ready for `SAT-2`)
1. **Bundle MApN / AIGA Orthophoto (CC BY 4.0, 1.5 m/px, 2017–2020) over BBox A (`nibiru.geojson` + 200 m) at `z14–17` in WebP (~4.2 MB)** — OR over BBox B (`MAP-1` export + 200 m, ~0.9 MB) — as the offline `Satellite` basemap under semi-transparent 3D extrusions (`fill-extrusion-opacity: 0.78`), with mandatory attribution `"© MApN – AIGA (CC BY 4.0) · © OpenStreetMap contributors"`.
   - Gives a crisp coastal/road/beach aerial backdrop (6.7× sharper than Sentinel-2) legally cleared for commercial & offline redistribution at **\$0**, while our 2026 OSM + `corrections.geojson` 3D extrusions accurately represent the new Nibiru venue structures on top.
2. **If showing the 2025–2026 venue clearing is prioritized over 1.5 m sharpness:** use **Copernicus Sentinel-2 L2A (2025–2026 cloud-free summer scene, 10 m/px)** at `z13–15` (**~0.5 MB** WebP) with attribution `"Contains modified Copernicus Sentinel data 2026 · © OpenStreetMap contributors"`.

### Plan B — Hybrid Zoom-Blended Fallback (Prevents Blocky Ground at Street Zoom)
If `SAT-2` uses 10 m Sentinel-2 (or finds 2017–2020 AIGA ground visually inconsistent inside the 2026 venue polygon at `z17–19`):
- Keep the open raster (`Sentinel-2 z13–15` or `MApN/AIGA z14–16`) at **`raster-opacity: 1.0`** for overview zooms (`z13–15.5`), and interpolate `raster-opacity` down to **`0.35–0.45`** across `z16–18` (or mask inside the venue polygon `way/1366545872` with our clean dark festival ground fill + glowing walkways + semi-transparent 3D extrusions).
- Preserves the Apple Find My aerial context when zoomed out and guarantees crisp, legible venue geometry when zoomed in — 100% offline, < 5 MB total, zero licensing ambiguity.

### Long-Term Production Upgrade (Requires Human Lead Action)
- **Best 0.1 m/px current-layout path (\$0):** Extend the organizer outreach email in `docs/MAP_SOURCES.md` to request a single georeferenced **2026 NIBIRU drone orthomosaic** with written offline app bundling permission (`~2.8–10.5 MB` WebP PMTiles `z14–18/19` over BBox B).
- **Commercial fallback (paid):** Only if organizer imagery is unavailable and high-res commercial imagery is funded, request a quote for **MapTiler On-Premise Custom** (or an **Airbus Pléiades / Maxar VAS redistribution license** via UP42/SkyFi) covering the `1.81 km²` BBox B polygon.

---

## 6. Decisions Needed from Human Lead Before `SAT-2` Implementation

1. **Source Selection:** Approve **(a) MApN / AIGA 1.5 m/px (CC BY 4.0, free, 2017–2020)**, **(b) Copernicus Sentinel-2 10 m/px (EU Open Data, free, 2025–2026) + Plan B zoom fade**, **(c) Organizer drone orthomosaic request**, or **(d) Paid commercial budget** (MapTiler On-Premise / Airbus VAS).
2. **Tile Footprint:** Confirm **BBox A** (full `nibiru.geojson` + 200 m, `11.15 km²`, ~4.2 MB AIGA / ~0.5 MB Sentinel-2) vs **BBox B** (`MAP-1` export + 200 m, `1.81 km²`, ~0.9 MB AIGA / ~0.12 MB Sentinel-2).
3. **Container Strategy:** Approve **PMTiles** (`pmtiles://file://...` + bumping iOS MapLibre `6.9.0` → `6.10.0+`) vs single georeferenced **`ImageSource` / `MLNImageSource`** (zero SDK bump on iOS `6.9.0` + Android `12.3.1`).
