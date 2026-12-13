# LinkUp judge showcase

From the repository root, run `python3 -m http.server 4173 --bind 127.0.0.1` and open [the showcase](http://127.0.0.1:4173/judges-showcase/). You can also open `judges-showcase/index.html` directly from the checkout. The page uses local assets and system fonts and needs no install or internet access.

Use the page’s judge checklist with two prepared demo phones. The detailed stage setup and the optional relay scenario are in [the demo runbook](../docs/DEMO.md).

## Evidence and assets

The copy was checked against main at `c7d5a49` (code and docs; physical demo still required). Status labels are deliberate: **VERIFIED** means implemented and demonstrated, **IMPLEMENTED** means in the current build but the cross-platform physical test is still being completed, and **FUTURE IDEA / PLACEHOLDER** means a design mockup with fictional data, not a shipped feature.

Desktop and mobile renders used for review are in [`screenshots/`](screenshots/): `desktop.png`, `mobile-top.png`, `mobile-verified.png`, `mobile-future.png`, plus the packaged web-demo views `web-desktop.png`, `web-mobile-top.png`, `web-mobile-future.png`. Organizer-page renders are in [`../web-demo/screenshots/`](../web-demo/screenshots/).

The map card uses our own map, `assets/venue-map.svg`, and so does the organizer demo (`../web-demo/assets/venue-map.svg`). Both files are generated from `fixtures/map/nibiru.geojson` — the MAP-v1 data the app itself draws — by `python3 tools/showcase/render_venue_map.py`; the two copies are byte-identical and `python3 tools/showcase/render_venue_map.py --check` fails if either is stale. Colors come from the shared app palette (`MapPalette.kt` / `FestivalMapData.swift`) and the projection is the one the report map uses for `project()`, so report markers in the organizer demo sit on the right building instead of only approximately. No official festival poster is bundled: the venue geometry is OpenStreetMap-derived ODbL data, credited in the image footer and in the page footer.

The two-scan QR instructions follow the main-branch flow documented in the runbook. The offline map meeting preview is on main for both platforms (`53a4d4c`, `5d7367c`; iOS follow-up `bd687c2`). The radar and messaging assets come from [physical iPhone 15 Pro Max captures](../docs/ui-ref/ios/README.md) at iOS 26, using `docs/ui-ref/ios/radar.png` and `messages_compose.png`. They are earlier app captures, so wording on demo phones can differ.
