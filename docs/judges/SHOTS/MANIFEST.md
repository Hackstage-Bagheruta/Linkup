# Screenshot manifest

Every image in this folder is **generated**, never hand-collected. One command
reproduces all of them from this checkout:

```sh
python3 docs/judges/SHOTS/generate.py          # regenerate the PNGs and this manifest
python3 docs/judges/SHOTS/generate.py --check   # verify files, manifest and page references agree
```

Generated against commit `6a23b0bc789ee0c617e248869601966e987cfb55` with Playwright `1.66.0` (bundled Chromium,
headless, device scale factor 1). The organizer desk runs on its deterministic seed
(`organizer-web/fixtures/seed.json`, checked by `node organizer-web/generate_seed.mjs --check`),
so the counters, report cards and map pins are identical on every run.

| File | Shows | Surface | Steps | Commit |
|---|---|---|---|---|
| [`organizer-desk-1600x900.png`](organizer-desk-1600x900.png) | Organizer desk at 1600x900: seeded sample reports on the local festival map, the incoming report list and summary counters. | `organizer-web/` | Load the desk on its seeded sample data, nothing clicked. | `6a23b0b` |
| [`organizer-desk-1920x1080.png`](organizer-desk-1920x1080.png) | The same desk at projector resolution 1920x1080. | `organizer-web/` | Load the desk on its seeded sample data, nothing clicked. | `6a23b0b` |
| [`organizer-desk-report-detail-1600x900.png`](organizer-desk-report-detail-1600x900.png) | One report opened: status, aggregate submission count, approximate area (~m) and the 'approximate location' caveat. | `organizer-web/` | Load the desk, select the first report card, scroll the detail card into view. | `6a23b0b` |
| [`organizer-desk-announcement-1600x900.png`](organizer-desk-announcement-1600x900.png) | Announcement preview built under the MOCK GATEWAY label, with the byte counter and the 'Ready for organizer review' status — nothing is sent. | `organizer-web/` | Type a 50-byte alert, submit 'Preview announcement' (page clock frozen so the mock stamp is stable). | `6a23b0b` |
| [`showcase-1600x900.png`](showcase-1600x900.png) | The judges page above the fold at 1600x900. | `judges-showcase/` | Load the page, viewport screenshot. | `6a23b0b` |
| [`showcase-full-1600.png`](showcase-full-1600.png) | The whole judges page in one image: verified cards, the organizer desk section, and the clearly labelled future mockups. | `judges-showcase/` | Load the page, full-page screenshot. | `6a23b0b` |
| [`showcase-390x844.png`](showcase-390x844.png) | The judges page on a phone-sized viewport (390x844). | `judges-showcase/` | Load the page at phone width, viewport screenshot. | `6a23b0b` |

The whole folder is byte-reproducible: the seed is fixed, the browser is bundled Chromium at scale 1,
and the page clock is frozen (`page.clock.set_fixed_time`), so even the desk's mock-gateway stamp is
identical on every run. Verified by running the generator twice and comparing `md5sum`:
all seven PNGs matched.

No screenshot of an unmerged feature and no forward-looking mockup lives here. The future
ideas on the judges page are drawn in CSS inside the page on purpose — a marked mockup should
never be mistakable for a capture of a shipped screen.
