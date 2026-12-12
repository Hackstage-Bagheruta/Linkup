# LinkUp offline web demo

A single self-contained file for judges and organizers: **`index.html`**. Everything (CSS, JS, app
captures, the NIBIRU 2026 venue map, report data) is inlined. No build, server, dependency or network
connection is needed.

## Open it

1. Download or copy `index.html` (and keep the `screenshots/` folder only if you want the reference
   renders).
2. Double-click `index.html`, or drag it into any modern browser. It also works from a USB stick or
   an Airplane-Mode laptop.
3. Switch views with the two top tabs: **Judge showcase** and **Organizer prototype**
   (`index.html#organizer` opens the second directly).

## What the two views are

- **Judge showcase** — the festival problem, the three-step flow, what is verified in the current
  build, what is implemented, and which ideas are future research. It includes physical iPhone
  captures, the offline map, and a judge checklist.
- **Organizer prototype** — interactive mock reports over the official venue map: search, status and
  category filters, resolve/reopen with undo/reset, approximate pins, and an announcement preview
  (mock gateway; nothing is sent).

## Judge checklist (2 minutes)

- [ ] Turn off Wi-Fi and mobile data (or use Airplane Mode): the page still loads, images and the map
      still render.
- [ ] In the organizer view, click a report, then **Mark resolved** and **Reopen report**.
- [ ] Filter by **Status** and **Category**, then use the search box; the list and pin count update.
- [ ] Preview an announcement; confirm the “not sent / mock gateway” label.
- [ ] Press the ↻ button to reset the sample data.

## Verified

- Works from `file://` with no network requests; no external fonts, scripts, tiles or APIs.
- Desktop (1440×900) and Pixel 5 widths, no horizontal overflow.
- Report select, resolve/reopen, reset, filters, search, map zoom and announcement preview tested in a
  browser with no console errors.
- Reporting, confirmations, heatmaps and announcements are **mock/illustrative**; the BLE app itself
  is native and unchanged.

## Provenance

- Radar/chat screenshots are physical iPhone 15 Pro Max captures from `docs/ui-ref/ios` (optimized
  and inlined).
- The venue map is the NIBIRU 2026 official map supplied by the human lead; report pins are
  approximate because the poster is not a georeferenced tile layer.
- Map attribution: © OpenStreetMap contributors (ODbL).
