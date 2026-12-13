# Satellite imagery — decision inputs (licence, cost, offline bytes)

- **Task:** `af1b3f64` (`SAT-1-INPUTS`) — decision inputs only, for the human lead.
- **Status:** **research only.** No code, no tiles, no imagery, no API keys, nothing bundled. Nothing here is implemented or merged. `SAT-1` (`ec118cf3`) is untouched by this document.
- **Branch:** `docs/sat-sources-inputs` (own worktree, off `main`).
- **Terms read on:** `2026-12-13` (UTC). Licence pages change; every claim below carries the URL and clause I actually read.
- **Ground rule I held myself to:** *I do not state a licence term I have not read.* Where a page refused automated access or the binding text is a PDF I could not read, the row says **UNREAD** and does not guess. Those gaps are listed again in §7.

---

## 0. The venue and the bbox used for every number in this document

**Venue.** NIBIRU (seasonal resort / open-air festival site), between Costinești and Tuzla, Constanța County, Romania. OpenStreetMap `way/1366545872` carries `name=Nibiru`, `alt_name=Beach Please`, `amenity=events_venue`, plus the adjacent `tourism=camp_site` `way/1300278469` (`Beach Please Camping`). "Nibiru + Beach Please" is therefore **one site, one bbox**, not two venues.

**The bbox I used** (from `docs/MAP_SOURCES.md` on `origin/docs/map-sources`, task MAP-1 `f13b016e`, the recommended export bbox = venue + access roads + entrances + camping):

```
S = 43.9605   W = 28.6370   N = 43.9685   E = 28.6495      (WGS84 lon/lat)
```

Computed extent at centre latitude `43.9645°` (slippy-tile math, §5 appendix):

| bbox | extent | area |
| --- | --- | --- |
| **EXPORT = S 43.9605 / W 28.6370 / N 43.9685 / E 28.6495** | **1001.6 m × 890.6 m** | **0.8919 km²** |
| venue polygon only (OSM `way/1366545872` bbox) | 711.8 m × 584.8 m | 0.4163 km² |

Everything in §5 is computed on the **EXPORT** bbox. It is the larger of the two, so the byte figures are an upper bound for the venue itself.

> **Note on provenance, honestly:** I could not re-fetch `way/1366545872` from the OSM API myself (the API refused automated access, see §7), so the bbox is *inherited* from the MAP-1 report on an unmerged branch, not independently re-derived by me. The geometry, extent and tile counts below are my own arithmetic.

---

## 1. Licence matrix (what I read, and what it permits)

Legend for the "offline bundle" column — the only column that actually decides this task: may we ship the imagery **inside the app binary / an asset pack** so it renders in Airplane Mode with the radio off?

| # | Source | Native detail | Licence (as read) | Commercial use in a distributed festival app | Attribution | Redistribution of imagery inside our app bundle | Offline pack / derivative caching | Cost | Verdict |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | **Copernicus Sentinel-2 L2A** (ESA / EU) | 10 m/px (B02/B03/B04) | Free, full and open; explicit grant of reproduction, distribution, communication to the public, adaptation, combination | **Yes** (no non-commercial carve-out in the notice I read) | **Yes** — `Copernicus Sentinel data [Year]`, or `Contains modified Copernicus Sentinel data [Year]` if adapted | **Yes** — "distribution" and "reproduction" are expressly granted | **Yes** — "adaptation, modification and combination" expressly granted | **€0** (public AWS COGs / CDSE, free account) | ✅ **licence verified, use it** |
| 2 | **AIGA / MApN orthophoto 1:5000** (Romanian MoD, `data.gov.ro`) | **1.5 m/px**, 2017–2020, EPSG:31700 (Stereo 1970), 10×10 km cells | **UNREAD** — the dataset page rendered the description but **not** its licence field. It *is* tagged `HVD`, `regulamentHVD`, `HVDRegulation138`, which points at Reg (EU) 2023/138 Art. 5(3) → CC0 or CC BY 4.0; that is an inference, not a reading | probably yes — **unverified** | probably `© AIGA` — unverified | probably yes — **unverified** | probably yes — **unverified** | **€0** | ⚠️ best value **if** someone reads the licence field; needs one human click |
| 3 | **ANCPI geoportal orthophoto** (`geoportal.ancpi.ro`) | ~0.5 m/px claimed | **UNREAD** — both `geoportal.ancpi.ro/portal/` and `www.ancpi.ro/` refused automated access (see §7) | **unknown** | unknown | unknown | unknown | likely paid tariff — **unknown** | ❌ cannot be used on the evidence I have |
| 4 | **Esri World Imagery** | ~0.3–0.6 m where covered | **UNREAD** — binding text is the E204 Master Agreement + E300 Product-Specific Terms, served as PDFs from the legal landing page; I could not read them. Esri's *Data Attributions* page I read contains **no** imagery/aerial clause at all | **unknown** | unknown | unknown | unknown | commercial ArcGIS licensing | ❌ not cleared; do not plan on it |
| 5 | **MapTiler Satellite** (Cloud, or On-Prem/self-host) | "Satellite Medium-Res" (Standard) / "High-Res" (add-on) | **Read, and it is a clear "no" for a bundle.** Cloud Special Terms: export outside the Service is prohibited; bulk download prohibited; stored results only in a per-end-user temporary cache. Server & Data Terms: high-res satellite **self-hosting** is a §6 "usage requiring custom agreement"; §5.6.2 On-Prem **Standard is "single internal application (no B2B or B2C)"** | Cloud **Free plan is non-commercial only**; On-Prem Free ≤100 MAU non-commercial/eval; On-Prem Standard = internal app, no B2C | **Yes** — "© MapTiler" + link, plus OSM where applicable | **No** at every tier I could read (see the three clauses in §2.5) | **No** — export/self-host is the thing that is carved out | On-Prem Standard **$2500/year**; High-Res self-host = custom quote | ❌ wrong shape: fine for a server, not for a shipped offline app |
| 6 | **Mapbox Satellite** | global to z16 (1–2 m), regional to z18 (0.6–0.3 m), select z21+ | **Partly read / partly UNREAD.** The general ToS I read contains **no** offline or bundling clause (I looked: no "offline", no "cache", no "store", no "tiles" restriction). Mapbox's product-level terms that would govern a shipped tile bundle were **not readable** (§7). What I *did* read: offline regions are a documented **SDK feature** with a hard cap, and on termination you must "immediately destroy any materials or other data or content … downloaded from … the Services" | yes, under a paid plan — commercial terms not read | yes, Mapbox attribution | **unknown** — not read | **only inside the Mapbox SDK's own offline regions** (documented limit: "the cumulative number of unique tile packs cannot exceed 750") | Raster Tiles API **$0.25 per 1,000 requests**, tiering to $0.15 | ⚠️ plausible but **unverified**; also locks us to the Mapbox SDK (we use MapLibre) |
| 7 | **Google Maps Platform** (satellite) | varies | **Read: prohibited.** §3.2.3(a) *No Scraping* — "will not: (i) pre-fetch, index, store, reshare, or rehost Google Maps Content outside the services; (ii) bulk download Google Maps tiles…"; §3.2.3(b) *No Caching* — "will not cache Google Maps Content except as expressly permitted under the Maps Service Specific Terms" | n/a for offline | yes, if used online | **No** | **No** | n/a — not offered at any price | ❌ hard no |
| 8 | **Bing Maps / Azure Maps aerial** | varies | **UNREAD** — `microsoft.com/en-us/maps/product/terms` and the Bing Maps ToU path both served the Azure Maps marketing page instead of terms text | **unknown** | unknown | unknown | unknown | paid (Azure) | ❌ unknown; treat as no |
| 9 | **OpenAerialMap** (OIN) | varies (drone) | **Read: CC-BY 4.0** — "All imagery contained in OIN is licensed CC-BY 4.0, with attribution as contributors of Open Imagery Network" | **Yes** | **Yes** — OIN contributors | **Yes** | **Yes** | **€0** | ❌ **zero coverage at this bbox** — see the API answer in §2.9 |
| 10 | **EOxCloudless** (Sentinel-2 cloudless mosaics) | 10 m | **UNREAD** — `s2maps.eu`, `s2maps.eu/license`, `cloudless.eox.at/license`, `cloudless.eox.at/products` all failed to render text; the landing page I could read sells a *commercial licence* with a "perpetual licence" term and quotes only on request | unknown — historically NC, but **I will not state what I did not read** | unknown | unknown | unknown | quote only (commercial licence) | ❌ no basis to use it; and #1 is the same pixels with a verified licence |
| 11 | **Organizer / commissioned drone orthomosaic** | 1–10 cm possible | Not a public licence: **a contract**. Needs a written grant of "offline bundling in the app" from the rights holder | only if granted in writing | per contract | only if granted in writing | only if granted in writing | €0 if the organizers hand it over; otherwise a paid survey (no quote obtained) | 🕓 the only path to a *current, sharp* layout — paperwork, not bytes |

**Two-column summary of the verdicts:** licence-verified and usable today = **#1 (Sentinel-2)**. Licence-probably-fine but unverified = **#2 (AIGA 1.5 m)**. Everything else is either unreadable, prohibited, or has no coverage.

---

## 2. The clauses, verbatim, with the URL I read them at

### 2.1 Copernicus Sentinel data — `Sentinel_Data_Legal_Notice`

URL: `https://sentinels.copernicus.eu/documents/247904/690755/Sentinel_Data_Legal_Notice` (PDF; page metadata date `2015-07-08`).

> "The access and use of Copernicus Sentinel Data and Service Information is regulated under EU law. In particular, the law provides that users shall have a **free, full and open access** to Copernicus Sentinel Data and Service Information without any express or implied warranty, including as regards quality and suitability for any purpose."

> "EU law grants free access to Copernicus Sentinel Data and Service Information for the purpose of the following use in so far as it is lawful: **(a) reproduction; (b) distribution; (c) communication to the public; (d) adaptation, modification and combination with other data and information; (e) any combination of points (a) to (d).**"

> "Where the user communicates to the public or distributes Copernicus Sentinel Data … he/she shall inform the recipients of the source of that Data and Information by using the following notice: **(1) 'Copernicus Sentinel data [Year]'** for Sentinel data … Where the Copernicus Sentinel Data … have been adapted or modified, the user shall provide the following notice: **(1) 'Contains modified Copernicus Sentinel data [Year]'**."

> "EU law allows for specific limitations of access and use in the rare cases of **security concerns, protection of third party rights or risk of service disruption**."

Footnotes in that notice cite **Regulation (EU) No 377/2014** and **Commission Delegated Regulation (EU) No 1159/2013** (free access = Art. 7; attribution = Art. 8; no warranty = Arts. 3 and 9). Those are the 2013/2014 instruments; the current Copernicus Data Space Ecosystem terms point at **Regulation (EU) 2021/696** instead (§2.2). The substance I rely on — free reproduction, distribution, communication to the public, adaptation, attribution-only condition — is identical in both readings; a lawyer should confirm the article numbering against 2021/696 before anyone signs anything.

Supporting, same conclusion from a second operator: `https://registry.opendata.aws/sentinel-2-l2a-cogs/` — "Access to Sentinel data is free, full and open for the broad Regional, National, European and International user community."

**Spatial resolution (why 10 m, cited):** `https://sentiwiki.copernicus.eu/web/s2-mission` — "samples 13 spectral bands: **four bands at 10 m**, six bands at 20 m and three bands at 60 m spatial resolution"; revisit "every five days". So the best colour product is 10 m/px: at our bbox that is ~2.8 m per pixel *more* than the phone screen needs at z16 (see §5.3) — i.e. the imagery, not the bytes, is the limiting factor.

**One caveat that matters for a *festival*:** Sentinel-2 is a *satellite*, 10 m, and the notice's "security concerns… third party rights" limitation means a specific scene could in principle be restricted; and a 2026-built venue appears only in scenes acquired after it was built. Choosing Sentinel-2 means accepting a blurry base. That is a quality decision, not a licence one.

### 2.2 Copernicus Data Space Ecosystem — Terms and Conditions

URL: `https://dataspace.copernicus.eu/terms-and-conditions`, §3 *Copyrights*:

> "The access and use of Copernicus **Sentinel data** is available on a **free, full and open basis** through the Copernicus Data Space Ecosystem and shall be governed by the Legal Notice on the use of Copernicus Sentinel Data and Service published here: https://sentinels.copernicus.eu/documents/247904/690755/Sentinel_Data_Legal_Notice"

> "Any **other contents** of the Copernicus Data Space Ecosystem portal are intended for **non-commercial use**. … ESA and T-Systems do not grant the right to resell or redistribute any information, documents, images or material from its web portal or to compile or create derivative works from material on its web portal."

Read that second paragraph carefully: it covers the *portal's own* contents (screenshots, UI, marketing images) — **not** the Sentinel data, which is carved out in the first paragraph. Using a portal screenshot in our app would be a different, prohibited thing.

The same page also anchors the ecosystem in **"Regulation (EU)2021/696 … establishing the Union Space Programme"**.

### 2.3 Romanian AIGA 1:5000 orthophoto — dataset page, licence field UNREAD

URL: `https://data.gov.ro/dataset/ortofotoplan-scara-1-5000-pentru-teritoriul-romaniei` (publisher: Ministerul Apărării Naționale). Read verbatim:

> "Ortofotoplan la scara 1:5000 pentru teritoriul României produs de Agenția de informații geospațiale a apărării / AIGA. Intervalul de culegere al datelor **2017-2020**. Fecvența de actualizare al datelor este 3-5 ani. Datele sunt în format Geotiff și au o **rezoluție de 1,5 m**. Proiecția datelor este **Stereo 1970 (EPSG: 31700)**. Ortofotoplanul este împărțit în celule de 10 x 10 Km."

**What the page did not give me:** the licence. The "Informații adiționale" table rendered with empty field names, and the CKAN API and `.jsonld` endpoints both refused access. So:

- **Fact:** the dataset exists, is free to download, is 1.5 m, 2017–2020, in a national projection.
- **Inference, labelled as such:** its keywords include `HVD`, `regulamentHVD`, `HVDRegulation138`. Implementing Regulation (EU) 2023/138 **Art. 5(3)** (read at `https://eur-lex.europa.eu/legal-content/EN/TXT/?uri=CELEX:32023R0138`) says: *"High-value datasets shall be made available for re-use under the conditions of the Creative Commons Public Domain Dedication (CC0) or, alternatively, the Creative Commons BY 4.0 licence, or any equivalent or less restrictive open licence, as set out in the Annex, allowing for unrestricted re-use."* And that Regulation's Annex, *Earth observation and environment* category, lists the INSPIRE theme **"Orthoimagery (II)"**. So *if* the dataset is registered as an HVD (which its tags assert), its licence should be CC0/CC BY 4.0 — which would make it bundleable with attribution.
- **What I refuse to do:** call that a verified licence. **One human click on that page (or on the resource pages) settles it.** That is the single cheapest unblocking action in this whole document.

**Practical catch if we do use it:** EPSG:31700 (Stereo 1970) is not Web Mercator — every tile pipeline needs a reprojection step (GDAL `gdalwarp -t_srs EPSG:3857`), and a 1.5 m national dataset arrives as 10×10 km GeoTIFF cells, so we cut and mosaic. Neither is hard; both are work that Sentinel-2 COGs in EPSG:32635/EPSG:3857 do not need.

### 2.4 ANCPI geoportal — UNREAD (access refused)

Both `https://geoportal.ancpi.ro/portal/` and `https://www.ancpi.ro/` returned: *"the site does not allow automated access or returned no readable content"*. I did not retry them through caches, archives or mirrors. **I therefore state no ANCPI licence term at all** — not the tariff, not the redistribution rule, not the resolution. Anyone who wants ANCPI in the comparison has to open it in a browser and read the terms page; my tooling cannot, and paraphrasing from memory would be exactly the failure mode this task exists to avoid.

### 2.5 MapTiler — read, and it excludes our use case at every tier I could see

`https://www.maptiler.com/terms/cloud/` (MapTiler Cloud Special Terms):

> "Usage of the **Free Plan is limited to non-commercial use** and research & development for commercial products applications."

> "Results of requests can be stored in a **temporary personal cache** (browser cache, mobile app cache, etc.) **for use by a single end-user only**."

> "Unless otherwise agreed in writing with MapTiler, it is **prohibited to export map content for usage outside the Service**."

> "Unless otherwise agreed in writing with MapTiler, it is prohibited to **batch or excessive bulk download** of map tiles…"

> "It is **prohibited to store, save, and/or redistribute any map content from a server-side cache or temporary storage or by using a screenshot or other static image**, instead of directly accessing via our APIs."

> "Unless otherwise agreed in writing with MapTiler, individual end-users must generate **direct requests directly to MapTiler infrastructure** or its global CDN partner, specifically via https://api.maptiler.com/."

`https://www.maptiler.com/terms/server-data/` (MapTiler Server & Data / On-Prem):

> §5.6.2 On-Prem Standard: "To provide Map Content in a single **internal application (no B2B or B2C)** with a maximum of 500 MAUs."

> §6.1 *Large Scale Applications* (custom agreement): "To serve maps to internal, B2B or B2C applications with over 500 MAUs and/or devices."

> §6.6 *Self-Host High-Resolution Imagery* (custom agreement): "To access MapTiler's **high-resolution satellite imagery** offering for self-hosting (for use exclusively with MapTiler Server or under special custom license)."

> §7.3 *Export Usage*: "Unless otherwise agreed in writing with MapTiler, it is **prohibited to export Map Content for usage outside the customer application**."

Reading the structure: shipping a tile pack inside a public festival app is exactly "self-host high-resolution imagery" + "export" + "B2C", i.e. **§6 custom agreement** territory, and the published tier that includes satellite self-hosting is "Satellite High-Res — Add-On" on the custom/enterprise line. Prices I could read (`https://www.maptiler.com/data/pricing/`): On-Prem Free `$0` (non-commercial/eval, ≤100 MAU, "Satellite Low-Res (2016)"), On-Prem Standard **`$2500/year`** ("single internal production app and R&D, maximum 500 MAU", includes "Satellite Medium-Res"). Satellite High-Res: "contact sales about licensing for self-hosting".

### 2.6 Mapbox — general ToS read, product-level terms UNREAD

`https://www.mapbox.com/legal/tos` — I searched the whole document for `offline`, `cache`, `store`, `tiles`, `satellite`: **there is no offline/bundling clause in it**. What is there, and relevant:

> "Upon any termination of the limited license, you agree to **immediately destroy any materials or other data or content provided by, downloaded from, or otherwise accessed through the Services**."

> "For any non-public information … you will (i) use such information only in connection with your use of the Services as permitted under this agreement…"

Documented product behaviour (not a licence grant, and I flag it as such) — `https://docs.mapbox.com/ios/maps/guides/offline/`:

> "**Tile pack limit**: The cumulative number of unique tile packs cannot exceed 750"

and `https://docs.mapbox.com/data/tilesets/reference/mapbox-satellite/`:

> "This tileset includes **global coverage to zoom 16 (1–2 m resolution), regional coverage to zoom 18 (0.6–0.3 m resolution)**, and select coverage to zoom 21+ (7.5 cm+)."
> "Zoom levels 13-16 use **Maxar's Vivid** product for the majority of global coverage."

I could **not** read the product-level terms that would answer "may we ship `mapbox.satellite` tiles inside a binary" (`https://www.mapbox.com/legal/product-terms` returned a privacy-policy document; the offline pricing guides and the offline "concepts and constraints" page refused automated access). **So I do not state Mapbox's answer.** Two further facts the human lead should weigh regardless: Mapbox Satellite is third-party imagery (Maxar/Vexcel) resold under Mapbox's agreement, and Mapbox content is normally consumed through Mapbox's own SDK — we use MapLibre.

### 2.7 Google Maps Platform — read: prohibited

`https://cloud.google.com/maps-platform/terms`, §3.2.3 *Restrictions Against Misusing the Services*:

> "(a) *No Scraping.* Customer will not export, extract, or otherwise scrape Google Maps Content for use outside the Services. For example, Customer will not: (i) **pre-fetch, index, store, reshare, or rehost** Google Maps Content outside the services; (ii) **bulk download Google Maps tiles**…"

> "(b) *No Caching.* Customer will not cache Google Maps Content except as expressly permitted under the Maps Service Specific Terms."

An Airplane-Mode base map is "pre-fetch + store outside the Services". No tier, budget or office buys that without a bespoke agreement.

### 2.8 Bing Maps / Azure Maps — UNREAD

`https://www.microsoft.com/en-us/maps/product/terms` and `https://www.microsoft.com/en-us/maps/bing-maps/product/terms-of-use` both returned the **Azure Maps marketing page** (product overview, "Get started with Azure"), not licence text. **I state no Microsoft term.** Treat as unavailable until someone reads the real ToU.

### 2.9 OpenAerialMap — licence fine, coverage zero

`https://openaerialmap.org/about/`:

> "All imagery is publicly licensed and made available through the Humanitarian OpenStreetMap Team's Open Imagery Network (OIN) Node. **All imagery contained in OIN is licensed CC-BY 4.0**, with attribution as contributors of Open Imagery Network."

Coverage check, run against the OAM metadata API for our exact bbox (`https://api.openaerialmap.org/meta?bbox=28.6370,43.9605,28.6495,43.9685`), verbatim response:

```json
{"meta":{"provided_by":"OpenAerialMap","license":"CC-BY 4.0","website":"http://beta.openaerialmap.org","page":1,"limit":100,"found":0},"results":[]}
```

**`"found":0`** — there is nothing to download for Nibiru. The licence is the friendliest in this table and it buys exactly nothing. If the organizers (or a volunteer mapper) ever upload a drone mosaic there, this row flips to a first-class option at €0.

### 2.10 EOxCloudless / Sentinel-2 cloudless — UNREAD

`s2maps.eu`, `s2maps.eu/license`, `cloudless.eox.at/license`, `cloudless.eox.at/products`: the pages either returned only consent-banner text or refused access. The one paragraph that did render (`https://cloudless.eox.at/`) sells a **commercial licence** with a "Perpetual License" and custom quotes. I know from general knowledge that older releases were published CC BY-NC-SA — **I am deliberately not asserting it**, because I did not read it, and because it does not change the recommendation: EOxCloudless is Sentinel-2 pixels with an extra licence layer, and #1 is the same pixels with a verified, unrestricted one.

---

## 3. Cost rows, side by side

| Source | Money | Paper | Time to a shippable pack |
| --- | --- | --- | --- |
| Copernicus Sentinel-2 L2A | **€0** — data free; AWS Open Data COGs or free CDSE account | none beyond attribution string | ~1 day (STAC query → RGB COGs for our 4 tiles at z12–14 → reproject/render) |
| AIGA 1:5000 ortho | **€0** | one licence field to read; EPSG:31700 reprojection | ~1–2 days |
| ANCPI geoportal | unknown (tariff unread) | request/permission, unread | weeks, probably |
| Esri World Imagery | ArcGIS licensing | E204/E300 reading + Esri agreement | weeks; likely "no" for MapLibre |
| MapTiler On-Prem Standard | **$2,500/year** | subscription | but explicitly **not B2C**, and satellite High-Res is a custom add-on |
| MapTiler High-Res self-host | quote | custom agreement | days after signature |
| Mapbox Raster Tiles | **$0.25 / 1,000 tile requests** (→$0.15) | product terms unread | unknown whether a shipped bundle is allowed at all |
| Google Maps Platform | n/a | n/a | **prohibited** |
| Bing/Azure Maps | Azure pricing | ToU unread | unknown |
| OpenAerialMap | €0 | none | **nothing at this bbox** |
| Organizer / commissioned drone mosaic | €0 if organizers provide it; otherwise a paid survey — **I obtained no quotes and state no price** | written permission covering offline app bundling | owner's schedule |

Cost is not the axis that decides this. §5 is why.

---

## 4. What the map actually needs (context for the size numbers)

From the app's own contract (MAP-2 `dc534be4`): the map is a **GeoJSON-driven 3D `fill-extrusion` scene** — footprints with `height_m`, a `bearing_deg` so the main stage sits at the top, `default_zoom`, size budget ≤300 KB for `fixtures/map/nibiru.geojson`. The vector scene is therefore *tiny and already offline*; satellite would be a **raster base layer under it**, nothing more. That bounds the ambition: we need a recognisable ground texture over ~1 km², not a photogrammetric city model.

---

## 5. Offline size arithmetic — the real bbox, z12–z17, and what it costs in bytes

### 5.1 Method (reproducible)

Standard slippy-tile (Web Mercator) indexing, tile counts = ceil-extent of the bbox in tile space, ground sample distance `156543.03392 · cos(lat) / 2^z`. The script I ran is in §5.6 with its exact output; nothing here is estimated.

### 5.2 Tile counts for the EXPORT bbox — the number that decides everything

`S 43.9605 / W 28.6370 / N 43.9685 / E 28.6495`, centre lat `43.964500`:

| zoom | tiles x | tiles y | **tiles** | ground m/px (256 px tiles) | payload @12 KB/tile | @25 KB | @45 KB |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| z10 | 1 | 1 | 1 | 110.03 | 0.01 MB | 0.02 MB | 0.04 MB |
| z11 | 1 | 2 | 2 | 55.02 | 0.02 MB | 0.05 MB | 0.09 MB |
| z12 | 1 | 2 | **2** | 27.51 | 0.02 MB | 0.05 MB | 0.09 MB |
| z13 | 1 | 2 | **2** | 13.75 | 0.02 MB | 0.05 MB | 0.09 MB |
| z14 | 1 | 2 | **2** | 6.88 | 0.02 MB | 0.05 MB | 0.09 MB |
| z15 | 2 | 2 | **4** | 3.44 | 0.05 MB | 0.10 MB | 0.18 MB |
| z16 | 3 | 3 | **9** | 1.72 | 0.11 MB | 0.22 MB | 0.40 MB |
| z17 | 5 | 5 | **25** | 0.86 | 0.29 MB | 0.61 MB | 1.10 MB |
| z18 | 10 | 9 | 90 | 0.43 | 1.05 MB | 2.20 MB | 3.96 MB |
| z19 | 19 | 17 | 323 | 0.21 | 3.79 MB | 7.89 MB | 14.20 MB |

Compressed-image size varies with content (sea and flat sand compress far better than a crowd or a dense tent field), hence the three byte/tile columns: **12 KB** = water/vegetation/field JPEG-256-q80, **25 KB** = typical mixed aerial JPEG-256, **45 KB** = busy 256 px or a 512 px WebP.

### 5.3 The packs I propose, with bytes

Tile counts are fixed by the grid; only the encoding changes the bytes. `MB` = MiB of tile bytes, container overhead excluded (added in §5.4).

| pack | zooms | tiles | 256 px @12 KB | 256 px @25 KB | 512 px @35 KB | 512 px @55 KB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| **P1 — "context"** | z12–z16 | **19** | 0.22 MB | **0.46 MB** | 0.65 MB | 1.02 MB |
| **P2 — "detailed"** | z12–z17 | **44** | 0.52 MB | **1.07 MB** | 1.50 MB | 2.36 MB |
| **P3 — "0.5 m ready"** | z12–z18 | **134** | 1.57 MB | **3.27 MB** | 4.58 MB | 7.20 MB |
| P4 — top-up only | z15–z18 | 128 | 1.50 MB | 3.12 MB | 4.38 MB | 6.88 MB |

**Which pack goes with which source** (§5.5 justifies the zoom cut per source):

- **Sentinel-2 (10 m/px): P1 z12–z16** — but the honest statement is that only **z12–z14 (6 tiles, 0.15 MB)** carries Sentinel detail; z15–z16 is 2.9×–5.8× upsampled. Recommend **P1 with `maxzoom: 14`** and let the renderer overzoom: **6 tiles, 0.07–0.26 MB.** That is smaller than one photo.
- **AIGA 1.5 m/px: P2 z12–z17** with `maxzoom: 16` (z17 is 1.16× upsampled, fine): **0.52–2.36 MB.**
- **ANCPI/Airbus-class 0.5 m: P3 z12–z18:** **1.57–7.20 MB.** Even the most demanding case is smaller than a single app icon set, let alone an APK.

### 5.4 Container overhead (MBTiles vs PMTiles)

For a pack this small, the container is noise, but here it is, computed (`25 KB/tile`, ~300 B per tile index row, 4 KiB header):

| pack | tiles | tile body | MBTiles (est.) | PMTiles (est., +1.5%) |
| --- | ---: | ---: | ---: | ---: |
| z12–z16 | 19 | 475.0 KiB | 484.6 KiB | 482.1 KiB |
| z12–z17 | 44 | 1100.0 KiB | 1116.9 KiB | 1116.5 KiB |
| z12–z18 | 134 | 3350.0 KiB | 3393.3 KiB | 3400.2 KiB |

Both containers are fine; **PMTiles** is the better fit for a bundled asset (single file, HTTP-range-friendly if we ever serve it, no SQLite on iOS), **MBTiles** is the better fit if we want one SQLite blob and zero new dependencies. Note the app currently targets MapLibre **iOS 6.9.0 / Android 12.3.1**; `pmtiles://` needs a newer MapLibre on iOS — that is an SDK bump, i.e. a separate decision from the licence.

### 5.5 Native zoom per source — the "don't pay for pixels you don't have" table

Ground resolution at 256 px tiles, our latitude:

| source GSD | native zoom | note |
| --- | --- | --- |
| 10 m/px (Sentinel-2) | **z13.46** → z13–14 | z15+ is upsampling |
| 1.5 m/px (AIGA) | **z16.20** → z16–17 | z17 ≈ parity |
| 0.5 m/px (ANCPI-class) | **z17.78** → z17–18 | z18 ≈ parity |
| 0.25 m/px | z18.78 | z19 |
| 0.10 m/px (drone) | z20.10 | z20–21, 323 tiles at z19 already |

This is the arithmetic form of "z17 is pointless with a 10 m source": it multiplies tiles 12.5× over z14 (2 → 25) to display aimlessly interpolated pixels.

### 5.6 The single-image alternative (zero tile plumbing)

A georeferenced image is a legitimate option at this scale — one WebP, four corner coordinates, no container, no SDK bump:

| ground resolution | pixels over the EXPORT bbox | WebP q75 ≈ (0.35–0.8 B/px) |
| --- | --- | --- |
| 1.00 m/px | 1002 × 891 = **0.89 Mpx** | 0.31–0.71 MB |
| 0.50 m/px | 2003 × 1781 = **3.57 Mpx** | 1.25–2.85 MB |
| 0.25 m/px | 4006 × 3562 = **14.27 Mpx** | 4.99–11.42 MB |

For a 1 km² site a single 0.5 m/px WebP (≈1.3–2.9 MB) gives *sharper* results than any z17 tile pack and removes an entire codec/pipeline decision. The trade-offs are memory (3.57 Mpx decoded ≈ 14 MB RGBA resident) and no per-zoom LOD — both acceptable for a 1 km² scene.

### 5.7 The exact commands and output (so nobody has to trust me)

```console
$ cd $HOME/.cache/tmp/sat && python3 tiles.py     # counts z10-z19 + packs
--- EXPORT (MAP-1): S=43.9605 W=28.637 N=43.9685 E=28.6495
    extent   1001.6 m x    890.6 m =  0.8919 km2 ; centre lat 43.964500
--- VENUE POLYGON: S=43.961675 W=28.638667 N=43.966928 E=28.647551
    extent    711.8 m x    584.8 m =  0.4163 km2 ; centre lat 43.964302
=== EXPORT bbox: per-zoom tile counts and payload
  z tiles_x tiles_y   tiles  gsd_m/px     @12KB     @25KB     @45KB
 12       1       2       2     27.51      0.0M      0.0M      0.1M
 13       1       2       2     13.75      0.0M      0.0M      0.1M
 14       1       2       2      6.88      0.0M      0.0M      0.1M
 15       2       2       4      3.44      0.0M      0.1M      0.2M
 16       3       3       9      1.72      0.1M      0.2M      0.4M
 17       5       5      25      0.86      0.3M      0.6M      1.1M
 18      10       9      90      0.43      1.1M      2.2M      4.0M
 19      19      17     323      0.21      3.8M      7.9M     14.2M
=== cumulative packs (EXPORT bbox)
z12-z14:      6 tiles | 12KB     0.07 MB | 25KB     0.15 MB | 45KB     0.26 MB
z12-z16:     19 tiles | 12KB     0.22 MB | 25KB     0.46 MB | 45KB     0.83 MB
z12-z17:     44 tiles | 12KB     0.52 MB | 25KB     1.07 MB | 45KB     1.93 MB
z12-z18:    134 tiles | 12KB     1.57 MB | 25KB     3.27 MB | 45KB     5.89 MB

$ python3 tiles2.py                                # 512 px column, containers, single-image
 10.00 m/px -> z13.46  (floor z13, ceil z14)
  1.50 m/px -> z16.20  (floor z16, ceil z17)
  0.50 m/px -> z17.78  (floor z17, ceil z18)
P1 z12-z16:   19 tiles | 256px 12KB   0.22 MB | 25KB   0.46 MB || 512px 35KB   0.65 MB | 55KB   1.02 MB
P2 z12-z17:   44 tiles | 256px 12KB   0.52 MB | 25KB   1.07 MB || 512px 35KB   1.50 MB | 55KB   2.36 MB
P3 z12-z18:  134 tiles | 256px 12KB   1.57 MB | 25KB   3.27 MB || 512px 35KB   4.58 MB | 55KB   7.20 MB
  0.50 m/px: 2003 x 1781 px =  3.57 Mpx -> WebP q75 approx  1.25- 2.85 MB
```

The counting function, verbatim (nothing hidden):

```python
def deg2num(lat, lon, z):
    n = 2 ** z
    x = (lon + 180.0) / 360.0 * n
    y = (1.0 - math.log(math.tan(math.radians(lat)) + 1.0/math.cos(math.radians(lat)))/math.pi)/2.0*n
    return x, y

def n_tiles(bb, z):                      # bb = (S, W, N, E)
    S, W, N, E = bb
    x0, y0 = deg2num(N, W, z); x1, y1 = deg2num(S, E, z)
    return (math.floor(x1)-math.floor(x0)+1) * (math.floor(y1)-math.floor(y0)+1)
```

---

## 6. Recommendation, and the one question

### The finding that should shape the decision

**The offline footprint is a non-issue.** The entire site is 0.89 km²; every zoom from z12 to z17 is **44 tiles ≈ 0.5–2.4 MB**, and even z12–z18 (a 0.5 m source) is **3.3 MB**. Whichever imagery we licence, the *bytes* will not affect app size, download, or device storage. So the whole question is **licence + effort + how sharp**, never megabytes. Any plan that treats "can we fit satellite imagery offline" as an engineering risk is optimising the wrong variable.

### Recommendation (in order)

1. **Ship Copernicus Sentinel-2 L2A as the v1 satellite base — the only source whose licence I verified end-to-end** (§2.1, §2.2). Pack: **z12–z14, 6 tiles, 0.07–0.26 MB, `maxzoom: 14`, overzoomed by the renderer.** Attribution string: `Contains modified Copernicus Sentinel data 2026 · © OpenStreetMap contributors`. Cost €0, paperwork zero, and it shows the coastline/beach/roads that give the 3D extrusion scene its ground truth. It will be **soft** at venue zoom (10 m native vs 1.72 m/px at z16 = 5.8× upsampling) — acceptable *under* opaque extrusions, not acceptable as a hero image.
2. **Get the AIGA 1.5 m dataset cleared with one click and one sentence.** Someone with a browser opens `https://data.gov.ro/dataset/ortofotoplan-scara-1-5000-pentru-teritoriul-romaniei`, reads the licence field, and pastes it into this document. If it says CC BY 4.0 (which Reg (EU) 2023/138 Art. 5(3) would require for an HVD orthoimagery dataset), we get **1.5 m/px over the whole site for €0** and the pack becomes **P2, z12–z17, 44 tiles, ~1.1 MB** — a 6.7× sharpness jump for zero euros, at the cost of one GDAL reprojection from EPSG:31700.
3. **Do not spend money, and do not build a dependency on MapTiler/Mapbox/Google/Esri/Bing** (rows 4–8): every one of those is either prohibited for an offline bundle, unreadable, or priced into a tier that excludes a public B2C app. $2,500/year buys an *internal* app; it does not buy a B2C festival app.
4. **Ask the organizers for a drone orthomosaic in the same email that already asks for the layout** (`docs/MAP_SOURCES.md` §2). That is the only route to a *2026-current, sub-0.5 m* ground for €0, and it would make rows 1–3 moot.
5. **Prefer a single georeferenced WebP over a tile container** for v1 (§5.6): at 0.5 m that is ~1.3–2.9 MB, sharper than any z17 pack, and it removes the PMTiles/MapLibre-SDK-bump decision entirely.

### The one question for the human lead

> **"Do we ship the free, licence-verified, soft Copernicus Sentinel-2 base (10 m, z12–z14, ~0.1–0.3 MB, €0, ready today) for v1 — accepting a blurry ground under the 3D scene — or do we spend the time to get ≤1.5 m imagery (read the AIGA licence field and reproject from EPSG:31700, or request the organizers' drone mosaic), which costs a human's hours but no money?"**

Everything in §5 is the evidence that the answer costs us **nothing in app size** either way, so the answer is purely: *soft and now*, or *sharp and later*.

---

## 7. What I could not verify (read this before quoting me)

| Item | Why | What would settle it |
| --- | --- | --- |
| **ANCPI** licence, tariff, resolution, redistribution rule | `geoportal.ancpi.ro` and `www.ancpi.ro` both refused automated access; I did not retry via caches/mirrors | a human opens the portal and reads the terms page |
| **AIGA/MApN** licence field | dataset page rendered its description but not the licence field; CKAN API + `.jsonld` refused | a human opens the dataset page |
| **Esri** E204/E300 terms | the PDFs are behind a legal landing page I could not read; Esri's Data Attributions page has no imagery clause | read `E300` (Product-Specific Terms of Use) for World Imagery/Online Services |
| **Bing Maps / Azure Maps** ToU | both URL paths served the Azure Maps marketing page | read `microsoft.com` Bing Maps ToU in a browser |
| **Mapbox** offline/bundling permission | product terms + offline pricing guides + offline "concepts & constraints" page not readable | read `mapbox.com/legal/product-terms` and the Maps SDK offline pricing guide |
| **EOxCloudless** / Sentinel-2-cloudless licence | every EOX licence URL returned no readable text | read `s2maps.eu/license` in a browser |
| **OSM `way/1366545872` geometry re-verification** | `api.openstreetmap.org` refused automated access, so the bbox is inherited from MAP-1, not re-derived | Overpass/OSM query in a browser |
| **Any tile actually downloaded** | I downloaded none, by design: this task prepares a decision, it does not implement one | — |

Nothing in this document is legal advice, and every licence statement above is only as current as `2026-12-13`.
