# LinkUp judge showcase

The page a presenter opens first: what LinkUp is, what you can try on the demo phones, what the
organiser desk does, and — clearly separated — what is still only a drawing.

## Open it

From the repository root:

```sh
python3 -m http.server 4173 --bind 127.0.0.1
# http://127.0.0.1:4173/judges-showcase/
```

The page fetches nothing from the internet: local stylesheet, local map asset, local phone captures
from [`../docs/ui-ref/ios/`](../docs/ui-ref/ios/README.md), and the generated organiser-desk
screenshot. It also opens straight from the checkout, because every path is relative.

## The rest of the pack

| File | What it is |
|---|---|
| [`../docs/judges/PACK.md`](../docs/judges/PACK.md) | one page: what LinkUp is and, per judge question, the file and command that prove it |
| [`../docs/judges/RUNBOOK.md`](../docs/judges/RUNBOOK.md) | demo order, the second phone, Bluetooth rescue, fallback path |
| [`../docs/judges/STATUS.md`](../docs/judges/STATUS.md) | feature-by-feature truth: merged?, proven how?, caveat — including that no backend is hosted |
| [`../docs/judges/SHOTS/`](../docs/judges/SHOTS/) | every screenshot in this pack, plus its manifest |
| [`../docs/DEMO.md`](../docs/DEMO.md) | the timed 3-minute stage script the runbook defers to |

## Labels on the page

* **VERIFIED · in the current build** — implemented and demonstrated on a physical phone.
* **IMPLEMENTED · merged, not built here** — code and tests are merged; this pack did not build the app.
* **LOCAL PROTOTYPE · sample seed** — real merged code, run from this checkout, sample data, no service.
* **FUTURE IDEA / PLACEHOLDER · NOT LIVE** — a design mockup drawn inside the page with fictional
  data. Never a screenshot, so it can never be mistaken for a shipped screen.

## Regenerating the screenshots

```sh
python3 docs/judges/SHOTS/generate.py          # rewrite the PNGs, MANIFEST.md, provenance.json
python3 docs/judges/SHOTS/generate.py --check   # assert files, manifest and page references agree
```

Requires Playwright with its bundled Chromium (`python3 -m pip install --user playwright` then
`python3 -m playwright install chromium`). The organiser desk screenshots use the deterministic seed
in [`../organizer-web/fixtures/seed.json`](../organizer-web/fixtures/seed.json), verified by
`node organizer-web/generate_seed.mjs --check`.

`generate.py --check` compares files, not sentences. What a judge *reads* is asserted separately, at
phone, laptop and projector sizes:

```sh
python3 tools/showcase/check_judges_page.py                           # assert the page's claims
python3 tools/showcase/check_judges_page.py --shots /tmp/shots        # and write the screenshots
```

It fails if a label family stops appearing, if the crowd heatmap loses its `NOT LIVE` marking, its
four-step legend or its map credit, if the page fetches anything that is not on loopback, if it
overflows sideways on a phone, or if the official festival poster's branding comes back.

## Assets and credit

* `assets/venue-map.svg` — our own map, generated from `fixtures/map/nibiru.geojson` (the MAP-v1 data the
  app itself draws) by `python3 tools/showcase/render_venue_map.py`. Colours come from the shared app palette
  (`MapPalette.kt` / `FestivalMapData.swift`) and the projection is the one `organizer-web/app.js` uses for
  `project()`, so the desk's report pins sit on the right building. No official festival poster is bundled:
  the venue geometry is OpenStreetMap-derived ODbL data, credited in the image footer and on the page.
  `python3 tools/showcase/test_render_venue_map.py` fails if the file is stale or drifts from either palette.
* `../docs/ui-ref/ios/*.png` — physical iPhone 15 Pro Max captures taken at `main @ 13f652f`, which
  is older than this page; the captions say so.
* Map data © OpenStreetMap contributors (ODbL) for the vector fixture used by the desk.
