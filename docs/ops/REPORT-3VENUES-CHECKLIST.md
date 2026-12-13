# REPORT-3VENUES (4a5e5911) — Per-Venue 2-Phone Field Checklist

Proves the human lead's sentence — *"the report button must work at Nibiru, Halo and Beach Please"* — with
two real phones, **once per venue**, plus one negative run outside all three.

One section per venue, numbered steps, and for every step what the human taps and what **each** phone must
show. A run that stops halfway is not a pass: each section ends with the two phones agreeing on the same
report.

Automated equivalent (no phones): `node --test core/reports/*.test.mjs`, `node core/reports/gen_reports.mjs
--check`, `python3 tools/map/build_venues.py --check`. The vectors `report_inside_nibiru_ok`,
`report_inside_halo_ok`, `report_inside_beach_please_ok`, `report_outside_all_three_rejected` in
`core/reports/traces/report_vectors.json` are the same four cases this checklist walks through by hand.

> **Reviewer note — two mobile suites are RED on this branch, on purpose.** Adding a third venue to
> `fixtures/map/venues.json` makes two pinned mobile expectations fail until the mobile halves of
> `4a5e5911` land (they need build slots, queued behind `android/rename/organdroid`):
> - `ios/LinkUpTests/VenueSelectionTests.swift:88` — `XCTAssertEqual(catalog.venues.count, 2)`;
> - `android/app/src/test/java/org/linkup/app/protocol/FieldReportEndToEndTest.kt:152` —
>   `venueBoundsMatchFixturesVenuesJsonSelectionBboxes` (fixture-derived expectation vs the two hardcoded
>   `ReportConstants.VENUE_BOUNDS` literals).
>
> Both are owned by the mobile halves, not by the core branch, and both are tracked by NEED messages on the
> task thread. Nothing in the fixtures/core half is being relaxed to hide them, and no test in this branch
> is skipped: everything I own runs green. Do not read either red as a regression in the report bounds.

## 0. Preconditions (check before leaving the desk)

1. **Venue registry is the three-venue one.** `fixtures/map/venues.json` lists `nibiru`, `halo`,
   `beach_please` in that order; `default_venue_id` is `nibiru`. On each phone open **Map → venue pill**
   (top-left, e.g. `Nibiru · Auto ▾`) and confirm the menu lists **Auto (GPS)**, **Nibiru**, **Sala Halo**,
   **Beach Please**.
2. **Both phones are the same build** and both have the fixture asset installed: the venue pill menu in
   step 1 is the proof (a build that still hardcodes two venues, or a build missing the asset, shows only
   Nibiru + Sala Halo).
3. **Location permission granted on both phones** (`While using the app`, precise location ON). Without a
   fix the Report button stays disabled and every venue section would "fail" for the wrong reason.
4. **Bluetooth ON on both phones**, LinkUp open in the foreground on both.
5. **Phone A = reporter** (needs a GPS fix inside the venue; internet not required for reports).
   **Phone B = receiver**: **Airplane Mode ON, then Bluetooth ON** (Wi-Fi and cellular stay off). Phone B is
   the one that proves the report left Phone A over BLE.
6. **Report rate limit is 3 per 10 minutes per phone.** Do not fire more than three report sends on Phone A
   inside 10 minutes; the fourth shows `Try again in a few minutes.` and is not a bug.
7. **Fresh fix rule:** the fix must be ≤ 2 minutes old. If a phone sat in a pocket, open Map and wait for the
   blue dot before tapping Report.

## 1. Venue: Nibiru (Costinești resort, parcel OSM `way/1366545872`)

Admission box (`selection_bbox`, inclusive): **lat 43.945 … 43.985, lon 28.610 … 28.665**.
Probe: the venue centre, **43.964269 N, 28.642998 E** (promenade between the two stages).

1. **Both phones:** stand in the venue centre, open **Map**, tap the venue pill → **Auto (GPS)**.
   - Phone A must show pill `Nibiru · Auto`.
   - Phone B must show pill `Nibiru · Auto`.
2. **Phone A:** tap the **Report** button (warning triangle in the map toolbar).
   - Expected: the sheet **"Report an issue here"** opens; the button is enabled (not greyed). If it is
     greyed, read the footnote under it (`Waiting for your GPS position.` = no fix yet, `Reports work only
     inside the festival area.` = the fix is outside every venue — see section 4).
3. **Phone A:** tap **Medical emergency nearby**, then **Send** / **Report** (top-right).
   - Expected on Phone A: the sheet closes, an inline confirmation appears
     (`Reported: Medical emergency nearby`), and an **orange dot** appears at your position on the map.
4. **Phone B:** keep Airplane Mode ON, bring it within ~5 m of Phone A, watch the map for up to **60 s**.
   - Expected on Phone B: the **same orange dot** appears at the same place (lat/lon identical to Phone A's
     position). No internet was involved.
5. **Phone B:** tap the orange dot.
   - Expected on Phone B: detail sheet with the category label, the age (`reported just now`), the
     confirmation count, and the prompt **"Is this still valid?"** with **Yes** / **No**.
6. **Phone B:** tap **Yes**.
   - Expected on Phone B: `Thanks, you answered.`
   - Expected on Phone A (within ~60 s): the dot's confirmation count goes to **1 confirmed**
     (`Confirmed` badge appears).
7. **Record the venue id** from the phone's exported log if available (`Settings → Export logs`, look for the
   report send entry): it must be `nibiru` for this fix — that is the attribution decision from
   `resolveVenueId` (tightest containing `selection_bbox`).

## 2. Venue: Sala Halo (Bucharest, HALO Events Center inside ROMEXPO — real location; the indoor layout in `halo.geojson` is schematic, hence `is_placeholder_location: true`)

Admission box: **lat 44.472118 … 44.481478, lon 26.056182 … 26.069504** (the 500 m selection margin around
the hall). Probe: **44.476798 N, 26.062843 E** (hall centre).

> Sala Halo has `has_heatmap: false`, so no heatmap layer and no legend here. That is expected: this section
> tests the Report path only.

1. **Both phones:** open **Map**, tap the venue pill → **Sala Halo** (manual pick, not Auto).
   - Phone A and Phone B must both show pill `Sala Halo`.
2. **Phone A:** tap **Report**.
   - Expected: **"Report an issue here"** opens and the button is enabled. The map of the hall
     (`halo.geojson` schematic layout) is behind the sheet.
3. **Phone A:** tap **Blocked exit / path**, then **Send** / **Report**.
   - Expected on Phone A: inline `Reported: Blocked exit / path` + an orange dot inside the hall outline.
4. **Phone B:** Airplane Mode ON, within ~5 m of Phone A.
   - Expected on Phone B: the same orange dot appears inside the hall outline, with **Sala Halo** still the
     selected venue (the report must not switch Phone B's venue).
5. **Phone B:** tap the dot → **"Is this still valid?"** → **Yes**.
   - Expected on Phone B: `Thanks, you answered.`
   - Expected on Phone A: `1 confirmed`.
6. **Negative check inside the venue:** on Phone A tap **Report** four times within 3 minutes.
   - Expected: the 4th send shows `Try again in a few minutes.` (rate limit 3 / 600 s). Nothing else changes.

## 3. Venue: Beach Please (Costinești beach frontage, OSM `way/32534053` sand + 50 m)

Admission box: **lat 43.960176 … 43.964269, lon 28.645732 … 28.650384**.
Probe: the middle of the sand, **43.961921 N, 28.647915 E** (the sand polygon's own area centroid).

> **This box sits entirely inside Nibiru's** — Beach Please is the beach frontage of the same resort.
> A tester must not report this as a bug:
> - Reports on the sand would be accepted by Nibiru's box anyway; what this section proves is that the fix is
>   attributed to **Beach Please**, i.e. the tighter box wins (see `resolveVenueId`).
> - The venue *pill* uses the SAME rule, so the pill and the report label cannot disagree: inside this box —
>   including at its north-west corner (43.964259 N, 28.645742 E), where the old nearest-centre picker answered
>   `Nibiru` — both must say **Beach Please**. If a phone shows `Nibiru` anywhere on the sand, the mobile half
>   has not ported `pickVenueForFix` yet; file it against that half, not against the box.

1. **Both phones:** open **Map**, tap the venue pill → **Beach Please**.
   - Phone A must show pill `Beach Please`; same on Phone B. The map framed on the sand (default zoom 17.5).
2. **Both phones:** tap the venue pill → **Auto (GPS)**, then walk to the probe (middle of the sand).
   - Expected on both phones: the pill reads `Beach Please · Auto` within ~15 s of the fix updating.
     If it still reads `Nibiru · Auto`, walk closer to the water line (south-east) — the sand, not the
     promenade, is the admitted box.
3. **Phone A:** tap **Report**.
   - Expected: **"Report an issue here"** opens, send enabled. This is the assertion the whole task exists
     for: with the old two-venue build the Report button is dead here because only the literals were known.
4. **Phone A:** tap **Spill / flooding / slippery ground**, then **Send** / **Report**.
   - Expected on Phone A: inline `Reported: Spill / flooding / slippery ground` + an orange dot on the sand.
5. **Phone B:** Airplane Mode ON, within ~5 m of Phone A.
   - Expected on Phone B: the same orange dot on the sand, `Beach Please · Auto` still in the pill.
6. **Phone B:** tap the dot → **"Is this still valid?"** → **Yes**.
   - Expected on Phone B: `Thanks, you answered.`
   - Expected on Phone A: `1 confirmed`.
7. **Attribution spot-check (optional, needs a debug build with logs):** export both logs.
   - Expected: the report's venue is `beach_please`, and the report's `lat_e6`/`lon_e6` are inside
     `[43.960176 … 43.964269] × [28.645732 … 28.650384]`.

## 4. Negative: outside all three venues

Probe: **43.9900 N, 28.6400 E** (roughly 700 m north of the resort's north gate — the closest point to the
festival that is outside every box), or **44.4268 N, 26.1025 E** (Bucharest city centre) if you are testing
from the desk with a simulated location.

1. **Phone A:** open **Map**, put the phone (or the simulator's location) at the probe, wait for the blue dot.
   - Expected: the venue pill falls back to `Nibiru` (no venue contains the fix), and the **Report** button is
     **disabled**.
2. **Phone A:** tap **Report** anyway.
   - Expected: no category sheet. The app explains itself inline instead:
     - Android: toast **`Outside the event area`**.
     - iOS: footnote under the disabled button, **`Reports work only inside the festival area.`**
3. **Phone A:** force-close and reopen the app, still at the probe, tap **Report**.
   - Expected: identical message (the state is derived from the fix, not left over from the last venue).
4. **Phone B:** while Phone A stays outside, have Phone A walk back onto the sand (section 3 probe).
   - Expected on Phone A: within ~15 s the button becomes enabled again and the pill reads
     `Beach Please · Auto`; sending then works as in section 3.

## 5. Fail signs → what to file

| Symptom | Most likely cause | File against |
| --- | --- | --- |
| Report enabled at the sand but dot never reaches Phone B | BLE relay, not bounds | relay/transport, not this task |
| Report disabled at the sand, message `Reports work only inside the festival area.` | app read only Nibiru + Halo literals (Android) / `VenueBounds` not reading the asset (iOS) | the queued mobile half of this task |
| Report enabled everywhere, including Bucharest | mobile port widened the box instead of reading `selection_bbox` | the queued mobile half of this task |
| Pill says `Nibiru` anywhere on the sand (e.g. 43.961921, 28.647915) | mobile `selectVenue` still uses nearest centre instead of `pickVenueForFix` | the queued mobile half of this task |
| Category sheet opens but `Send` stays disabled | no fresh fix (≤ 2 min) | phones, not code |

## 6. Provenance of the three boxes (for whoever reads a failure)

| Venue | `selection_bbox` [W, S, E, N] | Where it comes from |
| --- | --- | --- |
| `nibiru` | 28.610000, 43.945000, 28.665000, 43.985000 | MEET-1 / LOW-6 legacy festival bound, pinned in the vectors (unchanged by this task) |
| `halo` | 26.056182, 44.472118, 26.069504, 44.481478 | schematic hall bbox + 500 m selection margin (`tools/map/build_venues.py`) |
| `beach_please` | 28.645732, 43.960176, 28.650384, 43.964269 | ODbL sand polygon `way/32534053` bbox + 50 m; see `docs/MAP_SOURCES.md` §3.3 |

No official festival map, no Beach Please logo, no Beach Please asset is used anywhere in this chain: only our
own `tools/map/osm_export.json` copy and geometry derived from it.

Both the pill and the report use one rule on every surface — the tightest containing `selection_bbox`
(`core/map/venues.mjs` `pickVenueForFix`), exact-area tie to the earlier `venues.json` row.
